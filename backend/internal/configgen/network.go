package configgen

import (
	"connective/backend/internal/settings"
	"net"
	"strconv"
)

// Keep the routing preset's DNS rules (including Iran Direct). When an
// explicit resolver is selected, never fall back to a different provider.
func applyNetwork(cfg map[string]any, opts settings.Advanced, mode string) error {
	for _, raw := range cfg["inbounds"].([]any) {
		in := raw.(map[string]any)
		if in["type"] == "tun" && opts.Stack != "" {
			in["stack"] = opts.Stack
		}
	}
	route := cfg["route"].(map[string]any)
	var rules []any
	for _, raw := range route["rules"].([]any) {
		rule := raw.(map[string]any)
		if opts.LANMode != "" && rule["ip_is_private"] == true {
			continue
		}
		rules = append(rules, raw)
		if rule["action"] == "hijack-dns" {
			// Preserve both bypass and only-app scoping of the DNS rule.
			insert := func(r map[string]any) {
				if apps, ok := rule["process_name"]; ok {
					r["process_name"] = apps
				}
				rules = append(rules, r)
			}
			if opts.BlockQUIC {
				insert(map[string]any{"network": "udp", "port": 443, "action": "reject"})
			}
			if opts.LANMode != "" {
				insert(map[string]any{"ip_is_private": true, "action": "route", "outbound": opts.LANMode})
			}
		}
	}
	route["rules"] = rules
	dns := cfg["dns"].(map[string]any)
	if opts.IPStrategy != "" {
		dns["strategy"] = opts.IPStrategy
	}
	if opts.DNSCacheSec > 0 {
		dns["rules"] = append([]any{map[string]any{"action": "route-options", "rewrite_ttl": opts.DNSCacheSec}}, dns["rules"].([]any)...)
	}
	if mode != "custom" {
		return nil
	}
	all := dns["servers"].([]any)
	for i, raw := range all {
		srv := raw.(map[string]any)
		tag := srv["tag"].(string)
		remote := srv["detour"] == ProxyTag
		addr := opts.LocalDNS
		if remote {
			addr = opts.RemoteDNS
		}
		if addr == "" {
			continue
		}
		u, err := settings.Resolver(addr)
		if err != nil {
			return err
		}
		next := map[string]any{"type": u.Scheme, "tag": tag, "server": u.Hostname()}
		if remote {
			next["detour"] = ProxyTag
		}
		if u.Scheme == "https" {
			next["path"] = firstNonEmpty(u.Path, "/dns-query")
		}
		if port, err := strconv.Atoi(u.Port()); err == nil {
			next["server_port"] = port
		}
		if net.ParseIP(u.Hostname()) == nil {
			// Break the bootstrap cycle for local DoH/DoT hostnames.
			if tag == "bootstrap-dns" {
				all = append(all, map[string]any{"type": "local", "tag": "system-bootstrap"})
				next["domain_resolver"] = "system-bootstrap"
			} else if !remote {
				next["domain_resolver"] = "bootstrap-dns"
			}
		}
		all[i] = next
	}
	dns["servers"] = all
	return nil
}
