package configgen

import (
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"testing"

	"connective/backend/internal/servers"
	"connective/backend/internal/settings"
)

func TestAppRouteResolution(t *testing.T) {
	s := mustParse(t, "trojan://pass@server.example:443")
	list := []*servers.Server{s}
	st := settings.Defaults()
	st.AppRoutes = []settings.AppRoute{{App: "browser", ServerID: "deleted"}, {App: "music", ServerID: "deleted"}}
	if routes, err := ResolveApps(st, list, false); err != nil || len(routes) != 0 {
		t.Fatal("disabled overrides affected routing")
	}
	st.PerAppServers = true
	if _, err := ResolveApps(st, list, false); err == nil || !strings.Contains(err.Error(), "browser") {
		t.Fatal("missing assignment must identify the app")
	}
	partial := st
	partial.AppRoutes = st.AppRoutes[1:]
	if err := CheckAppUpdate(st, partial, list, false); err != nil {
		t.Fatal("could not remove one stale assignment", err)
	}
	if err := CheckAppUpdate(partial, st, list, false); err == nil {
		t.Fatal("added a stale assignment")
	}
	st.AppRoutes = []settings.AppRoute{{App: "browser", ServerID: s.ID}}
	for _, change := range []func(*settings.Settings){
		func(st *settings.Settings) { st.TunEnabled = false },
		func(st *settings.Settings) { st.KillSwitch = true },
		func(st *settings.Settings) { st.SplitMode, st.SplitApps = "only", []string{"browser"} },
		func(st *settings.Settings) { st.SplitMode, st.SplitApps = "bypass", []string{"Browser.exe"} },
		func(st *settings.Settings) { st.AppRoutes = append(st.AppRoutes, st.AppRoutes[0]) },
	} {
		bad := st
		change(&bad)
		if _, err := ResolveApps(bad, list, false); err == nil {
			t.Fatal("unsafe routing combination accepted")
		}
	}
	if _, err := ResolveApps(st, list, true); err == nil {
		t.Fatal("executable used as Android package")
	}
	routes, err := ResolveApps(st, list, false)
	if err != nil || routes[0].Server == s || routes[0].Server.ID != s.ID {
		t.Fatal("expected a snapshot", err)
	}
}

func TestAppRouteConfig(t *testing.T) {
	active := mustParse(t, "trojan://pass@default.example:443")
	other := mustParse(t, "trojan://pass@override.example:443")
	domains := []string{"direct local.example", "proxy always.example"}
	desktop := DefaultOptions()
	desktop.Mode, desktop.TunEnabled, desktop.DomainRules = ModeRules, true, domains
	desktop.SplitMode, desktop.SplitApps = "bypass", []string{"outside"}
	desktop.AppRoutes = []AppRoute{{"a+b", other}, {"browser", other}, {"editor", active}}
	raw, err := Generate(active, desktop)
	if err != nil {
		t.Fatal(err)
	}
	var cfg struct {
		Route struct {
			Final       string
			Rules       []map[string]any
			FindProcess bool `json:"find_process"`
		}
		Outbounds []struct{ Tag, Server string }
	}
	if err := json.Unmarshal(raw, &cfg); err != nil {
		t.Fatal(err)
	}
	rules := cfg.Route.Rules
	n := len(rules)
	if !cfg.Route.FindProcess || cfg.Route.Final != ProxyTag || len(cfg.Outbounds) != 4 || cfg.Outbounds[3].Tag != "app-1" || rules[0]["process_name"] == nil || rules[n-4]["ip_is_private"] != true || rules[n-3]["outbound"] != "app-1" || rules[n-2]["outbound"] != "app-1" || rules[n-1]["outbound"] != ProxyTag {
		t.Fatalf("unexpected desktop routing: %s", raw)
	}
	match := regexp.MustCompile(rules[n-3]["process_path_regex"].([]any)[0].(string))
	if !match.MatchString(`C:\Apps\A+B.exe`) || !match.MatchString("/opt/a+b") || match.MatchString("/opt/aaab") || match.MatchString("/opt/not-a+b") {
		t.Fatal("inexact executable match")
	}
	if bin := os.Getenv("CONNECTIVE_TEST_SING_BOX"); bin != "" {
		path := filepath.Join(t.TempDir(), "config.json")
		if err := os.WriteFile(path, raw, 0600); err != nil {
			t.Fatal(err)
		}
		if out, err := exec.Command(bin, "check", "-c", path).CombinedOutput(); err != nil {
			t.Fatalf("core rejected config: %v %s", err, out)
		}
	}
	mobile := DefaultAndroidOptions()
	mobile.Mode, mobile.DomainRules = ModeRules, domains
	mobile.AppRoutes = []AppRoute{{"org.Example.Browser", other}}
	mobile.ServerPins = map[string]string{"override.example": "192.0.2.5"}
	raw, err = GenerateAndroid(active, mobile)
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(raw, &cfg); err != nil {
		t.Fatal(err)
	}
	rules = cfg.Route.Rules
	last := rules[len(rules)-1]
	if cfg.Route.Final != ProxyTag || last["package_name"].([]any)[0] != "org.Example.Browser" || last["outbound"] != "app-1" || cfg.Outbounds[3].Server != "192.0.2.5" || rules[1]["action"] != "hijack-dns" || rules[2]["outbound"] != "direct" || rules[3]["outbound"] != ProxyTag || rules[4]["ip_is_private"] != true {
		t.Fatalf("unexpected Android routing: %s", raw)
	}
}
