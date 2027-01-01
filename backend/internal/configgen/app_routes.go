package configgen

import (
	"fmt"
	"regexp"
	"strings"

	"connective/backend/internal/apps"
	"connective/backend/internal/servers"
	"connective/backend/internal/settings"
)

type AppRoute struct {
	App    string
	Server *servers.Server
}

// A subscription refresh can remove several assigned servers at once.
// Let users repair those rows one at a time and save unrelated settings.
// Every connection still resolves the complete set before starting the core.
func CheckAppUpdate(old, next settings.Settings, list []*servers.Server, android bool) error {
	if err := next.CheckAppRoutes(); err != nil || !next.PerAppServers {
		return err
	}
	existing := make(map[settings.AppRoute]bool)
	if old.PerAppServers {
		for _, r := range old.AppRoutes {
			existing[r] = true
		}
	}
	var changed []settings.AppRoute
	for _, r := range next.AppRoutes {
		if !existing[r] {
			changed = append(changed, r)
		}
	}
	if len(changed) == 0 {
		return nil
	}
	next.AppRoutes = changed
	_, err := ResolveApps(next, list, android)
	return err
}

// Take a snapshot under the engine's list lock. A deleted subscription must
// never silently move an assigned app onto a different server on reconnect.
func ResolveApps(st settings.Settings, list []*servers.Server, android bool) ([]AppRoute, error) {
	if !st.PerAppServers {
		return nil, nil
	}
	if err := st.CheckAppRoutes(); err != nil {
		return nil, err
	}
	byID := make(map[string]*servers.Server, len(list))
	for _, s := range list {
		byID[s.ID] = s
	}
	var routes []AppRoute
	for _, r := range st.AppRoutes {
		if android && (apps.NormalizePackageName(r.App) == "" || strings.TrimSpace(r.App) != r.App) || !android && apps.NormalizeAppID(r.App) != r.App {
			return nil, fmt.Errorf("invalid app identifier; review per-app servers")
		}
		if byID[r.ServerID] == nil {
			return nil, fmt.Errorf("missing server for %s; edit per-app servers in Settings", r.App)
		}
		copy := *byID[r.ServerID]
		routes = append(routes, AppRoute{r.App, &copy})
	}
	return routes, nil
}

// Existing bypass, DNS, LAN and explicit domain policies take precedence.
// Only traffic that would otherwise use the default proxy is reassigned.
func addAppRoutes(cfg map[string]any, active *servers.Server, routes []AppRoute, mobile *AndroidOptions) error {
	tags := map[string]string{active.ID: ProxyTag}
	route := cfg["route"].(map[string]any)
	for _, r := range routes {
		tag := tags[r.Server.ID]
		if tag == "" {
			tag = fmt.Sprintf("app-%d", len(tags))
			out, err := outboundFor(r.Server, tag)
			if err != nil {
				return fmt.Errorf("per-app server for %s: %w", r.App, err)
			}
			if mobile != nil {
				applyServerPin(out, *mobile, r.Server)
			}
			cfg["outbounds"] = append(cfg["outbounds"].([]any), out)
			tags[r.Server.ID] = tag
		}
		rule := map[string]any{"action": "route", "outbound": tag}
		if mobile != nil {
			rule["package_name"] = []string{r.App}
		} else {
			rule["process_path_regex"] = []string{`(?i)(^|[/\\])` + regexp.QuoteMeta(r.App) + `(\.exe)?( \(deleted\))?$`}
		}
		route["rules"] = append(route["rules"].([]any), rule)
	}
	return nil
}
