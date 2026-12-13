package configgen

import (
	"bytes"
	"compress/zlib"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"connective/backend/internal/rulesets"
	"connective/backend/internal/servers"
)

// seedDirWithValidSeeds writes structurally valid .srs seeds for
// every Iran source into a temp dir and returns it (configgen now
// gates initial_path on ValidSeedFile).
func seedDirWithValidSeeds(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	payload := make([]byte, 4096)
	x := uint32(0x9e3779b9)
	for i := range payload {
		x ^= x << 13
		x ^= x >> 17
		x ^= x << 5
		payload[i] = byte(x >> 8)
	}
	var buf bytes.Buffer
	buf.WriteString("SRS\x01")
	zw := zlib.NewWriter(&buf)
	if _, err := zw.Write(payload); err != nil {
		t.Fatal(err)
	}
	if err := zw.Close(); err != nil {
		t.Fatal(err)
	}
	for _, s := range rulesets.IranSources {
		if err := os.WriteFile(filepath.Join(dir, s.File), buf.Bytes(), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	return dir
}

func mustParse(t *testing.T, link string) *servers.Server {
	t.Helper()
	s, err := servers.ParseShareLink(link)
	if err != nil {
		t.Fatalf("parse %q: %v", link, err)
	}
	return s
}

func genOutbound(t *testing.T, s *servers.Server, opts Options) map[string]any {
	t.Helper()
	raw, err := Generate(s, opts)
	if err != nil {
		t.Fatalf("generate: %v", err)
	}
	var cfg map[string]any
	if err := json.Unmarshal(raw, &cfg); err != nil {
		t.Fatalf("config is not valid JSON: %v", err)
	}
	for _, key := range []string{"log", "dns", "inbounds", "outbounds", "route"} {
		if _, ok := cfg[key]; !ok {
			t.Fatalf("config missing %q", key)
		}
	}
	outs := cfg["outbounds"].([]any)
	return outs[0].(map[string]any)
}

func TestVLESSWsTLS(t *testing.T) {
	s := mustParse(t, "vless://11111111-2222-4333-8444-555555555555@example.com:443?encryption=none&security=tls&sni=example.com&fp=chrome&type=ws&path=%2Fws&host=example.com#X")
	ob := genOutbound(t, s, DefaultOptions())
	if ob["type"] != "vless" || ob["uuid"] != "11111111-2222-4333-8444-555555555555" {
		t.Fatalf("bad outbound: %v", ob)
	}
	tls := ob["tls"].(map[string]any)
	if tls["enabled"] != true || tls["server_name"] != "example.com" {
		t.Fatalf("bad tls: %v", tls)
	}
	tr := ob["transport"].(map[string]any)
	if tr["type"] != "ws" || tr["path"] != "/ws" {
		t.Fatalf("bad transport: %v", tr)
	}
}

func TestVLESSReality(t *testing.T) {
	s := mustParse(t, "vless://11111111-2222-4333-8444-555555555555@198.51.100.7:443?encryption=none&security=reality&sni=cdn.example.net&fp=firefox&pbk=PUBKEY&sid=abcd&flow=xtls-rprx-vision#R")
	ob := genOutbound(t, s, DefaultOptions())
	tls := ob["tls"].(map[string]any)
	reality, ok := tls["reality"].(map[string]any)
	if !ok || reality["public_key"] != "PUBKEY" || reality["short_id"] != "abcd" {
		t.Fatalf("bad reality: %v", tls)
	}
	if ob["flow"] != "xtls-rprx-vision" {
		t.Fatalf("bad flow: %v", ob)
	}
}

func TestVMessGRPC(t *testing.T) {
	s := mustParse(t, "vless://11111111-2222-4333-8444-555555555555@example.com:443?encryption=none&type=grpc&serviceName=svc#G")
	ob := genOutbound(t, s, DefaultOptions())
	if _, hasTLS := ob["tls"]; hasTLS {
		t.Fatalf("plain grpc should have no tls block: %v", ob)
	}
	tr := ob["transport"].(map[string]any)
	if tr["type"] != "grpc" || tr["service_name"] != "svc" {
		t.Fatalf("bad transport: %v", tr)
	}
}

func TestTrojanAndShadowsocks(t *testing.T) {
	tr := genOutbound(t, mustParse(t, "trojan://pw@trojan.example.org:443?sni=trojan.example.org#T"), DefaultOptions())
	if tr["type"] != "trojan" || tr["password"] != "pw" {
		t.Fatalf("bad trojan: %v", tr)
	}
	ss := genOutbound(t, mustParse(t, "ss://YWVzLTEyOC1nY206dGVzdHB3@192.0.2.1:8388#S"), DefaultOptions())
	if ss["type"] != "shadowsocks" || ss["method"] != "aes-128-gcm" {
		t.Fatalf("bad ss: %v", ss)
	}
}

func TestTunExcludes(t *testing.T) {
	opts := DefaultOptions()
	opts.TunEnabled = true
	opts.ExcludeAddrs = []string{"10.200.1.1/32"}
	raw, err := Generate(mustParse(t, "trojan://pw@trojan.example.org:443#T"), opts)
	if err != nil {
		t.Fatal(err)
	}
	var cfg struct {
		Inbounds []struct {
			Type     string   `json:"type"`
			Excludes []string `json:"route_exclude_address"`
		} `json:"inbounds"`
	}
	if err := json.Unmarshal(raw, &cfg); err != nil {
		t.Fatal(err)
	}
	for _, in := range cfg.Inbounds {
		if in.Type == "tun" {
			if len(in.Excludes) != 1 || in.Excludes[0] != "10.200.1.1/32" {
				t.Fatalf("bad excludes: %v", in.Excludes)
			}
			return
		}
	}
	t.Fatalf("tun inbound missing")
}

func TestTunInbound(t *testing.T) {
	s := mustParse(t, "trojan://pw@trojan.example.org:443#T")
	opts := DefaultOptions()
	opts.TunEnabled = true
	raw, err := Generate(s, opts)
	if err != nil {
		t.Fatal(err)
	}
	var cfg struct {
		Inbounds []struct {
			Type string `json:"type"`
		} `json:"inbounds"`
	}
	if err := json.Unmarshal(raw, &cfg); err != nil {
		t.Fatal(err)
	}
	found := false
	for _, in := range cfg.Inbounds {
		if in.Type == "tun" {
			found = true
		}
	}
	if !found {
		t.Errorf("tun inbound missing")
	}
}

// Desktop TUN MTU must be clamped to 1280-9000 at render time (parity
// with androidInbounds), even if a caller bypassed settings
// validation: an out-of-range value must never reach sing-box verbatim.
func TestTunMTUClamped(t *testing.T) {
	s := mustParse(t, "trojan://pw@trojan.example.org:443#T")
	cases := []struct{ in, want int }{
		{0, 1500}, {-5, 1500}, {100, 1280}, {1279, 1280},
		{1280, 1280}, {1500, 1500}, {9000, 9000},
		{9001, 9000}, {1500000, 9000},
	}
	for _, tc := range cases {
		opts := DefaultOptions()
		opts.TunEnabled = true
		opts.MTU = tc.in
		raw, err := Generate(s, opts)
		if err != nil {
			t.Fatalf("MTU %d: %v", tc.in, err)
		}
		var cfg struct {
			Inbounds []struct {
				Type string `json:"type"`
				MTU  int    `json:"mtu"`
			} `json:"inbounds"`
		}
		if err := json.Unmarshal(raw, &cfg); err != nil {
			t.Fatal(err)
		}
		found := false
		for _, in := range cfg.Inbounds {
			if in.Type == "tun" {
				found = true
				if in.MTU != tc.want {
					t.Errorf("MTU %d rendered as %d, want %d", tc.in, in.MTU, tc.want)
				}
			}
		}
		if !found {
			t.Fatalf("MTU %d: tun inbound missing", tc.in)
		}
	}
}

func TestInvalidServerRejected(t *testing.T) {
	bad := &servers.Server{Name: "bad"}
	if _, err := Generate(bad, DefaultOptions()); err == nil {
		t.Errorf("expected error for invalid server")
	}
	wireguard := &servers.Server{Name: "w", Address: "h", Port: 1, Protocol: servers.ProtocolWireGuard}
	wireguard.Normalize()
	if _, err := Generate(wireguard, DefaultOptions()); err == nil {
		t.Errorf("expected not-implemented error for wireguard")
	}
}

// One unrenderable server (unsupported protocol, bad Reality/SS/VLESS
// combo) must not kill the whole AUTO group; the group fails only
// when nothing rendered.
func TestGroupSkipsBadServers(t *testing.T) {
	good := mustParse(t, "vless://11111111-2222-4333-8444-555555555555@10.0.0.1:443?encryption=none#A")
	good.ID = "good"
	wg := &servers.Server{ID: "wg", Name: "w", Address: "h", Port: 51820, Protocol: servers.ProtocolWireGuard}
	wg.Normalize()
	realityNoKey := mustParse(t, "vless://11111111-2222-4333-8444-555555555555@10.0.0.3:443?encryption=none&security=reality&sni=x#R")
	realityNoKey.ID = "reality"
	badSS := &servers.Server{ID: "ss", Name: "ss", Address: "h", Port: 8388, Protocol: servers.ProtocolShadowsocks, Method: "bogus-method", Password: "pw"}
	badSS.Normalize()

	raw, err := GenerateGroup([]*servers.Server{wg, good, realityNoKey, badSS}, "good", DefaultOptions())
	if err != nil {
		t.Fatalf("group with one good server must render: %v", err)
	}
	if !strings.Contains(string(raw), `"proxy-1"`) {
		t.Fatalf("good server keeps positional tag proxy-1:\n%s", raw)
	}
	if strings.Contains(string(raw), `"proxy-0"`) || strings.Contains(string(raw), `"proxy-2"`) || strings.Contains(string(raw), `"proxy-3"`) {
		t.Fatalf("skipped servers must not appear in group:\n%s", raw)
	}
	// Default pointing at a skipped server falls back to proxy-auto.
	raw2, err := GenerateGroup([]*servers.Server{wg, good}, "wg", DefaultOptions())
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(raw2), `"default": "proxy-auto"`) {
		t.Fatalf("skipped default must fall back to proxy-auto:\n%s", raw2)
	}
	// All-bad group fails, naming the first failure.
	if _, err := GenerateGroup([]*servers.Server{wg, realityNoKey}, "", DefaultOptions()); err == nil {
		t.Fatal("all-bad group must fail")
	}
	// Single-server paths still reject combos loudly.
	if _, err := Generate(realityNoKey, DefaultOptions()); err == nil {
		t.Fatal("reality without pbk must be rejected")
	}
	badFlow := mustParse(t, "vless://11111111-2222-4333-8444-555555555555@10.0.0.4:443?encryption=none&flow=bogus-flow#F")
	if _, err := Generate(badFlow, DefaultOptions()); err == nil {
		t.Fatal("unknown vless flow must be rejected")
	}
}

func groupServers(t *testing.T) []*servers.Server {
	t.Helper()
	return []*servers.Server{
		mustParse(t, "vless://11111111-2222-4333-8444-555555555555@10.0.0.1:443?encryption=none#A"),
		mustParse(t, "trojan://pw@10.0.0.2:443#B"),
	}
}

func TestGroupURLTestSelector(t *testing.T) {
	list := groupServers(t)
	list[0].ID, list[1].ID = "id-a", "id-b"
	raw, err := GenerateGroup(list, "", DefaultOptions())
	if err != nil {
		t.Fatal(err)
	}
	var cfg struct {
		Outbounds []struct {
			Type      string   `json:"type"`
			Tag       string   `json:"tag"`
			Outbounds []string `json:"outbounds"`
			Default   string   `json:"default"`
			Tolerance int      `json:"tolerance"`
			URL       string   `json:"url"`
		} `json:"outbounds"`
		Route struct {
			Final string `json:"final"`
		} `json:"route"`
	}
	if err := json.Unmarshal(raw, &cfg); err != nil {
		t.Fatal(err)
	}
	byTag := map[string]int{}
	for i, o := range cfg.Outbounds {
		byTag[o.Tag] = i
	}
	ut, ok := byTag[ProxyAutoTag]
	if !ok || cfg.Outbounds[ut].Type != "urltest" {
		t.Fatalf("urltest group missing: %+v", cfg.Outbounds)
	}
	if len(cfg.Outbounds[ut].Outbounds) != 2 || cfg.Outbounds[ut].URL == "" {
		t.Errorf("bad urltest: %+v", cfg.Outbounds[ut])
	}
	if cfg.Outbounds[ut].Tolerance != 50 {
		t.Errorf("urltest tolerance should be 50ms, got %d", cfg.Outbounds[ut].Tolerance)
	}
	sel, ok := byTag[ProxyTag]
	if !ok || cfg.Outbounds[sel].Type != "selector" {
		t.Fatalf("selector missing")
	}
	got := cfg.Outbounds[sel].Outbounds
	if len(got) != 3 || got[0] != ProxyAutoTag {
		t.Errorf("selector must lead with urltest group: %v", got)
	}
	if cfg.Outbounds[sel].Default != ProxyAutoTag {
		t.Errorf("AUTO default should be urltest, got %q", cfg.Outbounds[sel].Default)
	}
	if cfg.Route.Final != ProxyTag {
		t.Errorf("route final should be selector, got %q", cfg.Route.Final)
	}
}

func TestGroupManualDefault(t *testing.T) {
	list := groupServers(t)
	list[0].ID, list[1].ID = "id-a", "id-b"
	raw, err := GenerateGroup(list, "id-b", DefaultOptions())
	if err != nil {
		t.Fatal(err)
	}
	var cfg struct {
		Outbounds []struct {
			Type    string `json:"type"`
			Tag     string `json:"tag"`
			Default string `json:"default"`
		} `json:"outbounds"`
	}
	if err := json.Unmarshal(raw, &cfg); err != nil {
		t.Fatal(err)
	}
	for _, o := range cfg.Outbounds {
		if o.Type == "selector" && o.Default != "proxy-1" {
			t.Errorf("manual default should be proxy-1, got %q", o.Default)
		}
	}
}

func TestGroupClashAPI(t *testing.T) {
	opts := DefaultOptions()
	opts.ClashPort = 16756
	opts.ClashSecret = "s3cret"
	raw, err := GenerateGroup(groupServers(t), "", opts)
	if err != nil {
		t.Fatal(err)
	}
	var cfg struct {
		Experimental struct {
			ClashAPI struct {
				Controller string `json:"external_controller"`
				Secret     string `json:"secret"`
			} `json:"clash_api"`
		} `json:"experimental"`
	}
	if err := json.Unmarshal(raw, &cfg); err != nil {
		t.Fatal(err)
	}
	if cfg.Experimental.ClashAPI.Controller != "127.0.0.1:16756" ||
		cfg.Experimental.ClashAPI.Secret != "s3cret" {
		t.Errorf("bad clash api: %+v", cfg.Experimental)
	}
}

func TestGroupEmpty(t *testing.T) {
	if _, err := GenerateGroup(nil, "", DefaultOptions()); err == nil {
		t.Errorf("expected error for empty group")
	}
}

func routeOf(t *testing.T, opts Options) (string, []map[string]any) {
	t.Helper()
	raw, err := Generate(mustParse(t, "trojan://pw@trojan.example.org:443#T"), opts)
	if err != nil {
		t.Fatal(err)
	}
	var cfg struct {
		Route struct {
			Final string           `json:"final"`
			Rules []map[string]any `json:"rules"`
		} `json:"route"`
	}
	if err := json.Unmarshal(raw, &cfg); err != nil {
		t.Fatal(err)
	}
	return cfg.Route.Final, cfg.Route.Rules
}

func TestSplitOffNoProcessRules(t *testing.T) {
	final, rules := routeOf(t, DefaultOptions())
	if final != "proxy" {
		t.Fatalf("final = %q", final)
	}
	for _, r := range rules {
		if _, ok := r["process_name"]; ok {
			t.Fatalf("off mode must not emit process rules: %v", r)
		}
	}
}

func TestSplitBypassRoutesAppsDirect(t *testing.T) {
	opts := DefaultOptions()
	opts.SplitMode = "bypass"
	opts.SplitApps = []string{"firefox", "discord"}
	final, rules := routeOf(t, opts)
	if final != "proxy" {
		t.Fatalf("bypass keeps proxy final, got %q", final)
	}
	if len(rules) == 0 {
		t.Fatal("no rules")
	}
	first := rules[0]
	names, _ := first["process_name"].([]any)
	if len(names) != 2 || first["outbound"] != "direct" {
		t.Fatalf("bad bypass rule: %v", first)
	}
}

func TestSplitOnlyRoutesAppsProxyRestDirect(t *testing.T) {
	opts := DefaultOptions()
	opts.SplitMode = "only"
	opts.SplitApps = []string{"firefox"}
	final, rules := routeOf(t, opts)
	if final != "direct" {
		t.Fatalf("only mode flips final to direct, got %q", final)
	}
	var route, hijack map[string]any
	for _, r := range rules {
		if _, ok := r["process_name"]; !ok {
			continue
		}
		if r["action"] == "hijack-dns" {
			hijack = r
		} else {
			route = r
		}
	}
	if route == nil || route["outbound"] != "proxy" {
		t.Fatalf("missing listed-app route rule: %v", rules)
	}
	// B6: listed apps keep a process-scoped DNS hijack (sniff + hijack
	// precede the route rule) and there is NO global hijack, so
	// non-listed apps' DNS follows their direct traffic.
	if hijack == nil {
		t.Fatalf("only mode needs a process-scoped dns hijack: %v", rules)
	}
	if hijack["protocol"] != "dns" {
		t.Fatalf("hijack must match protocol dns: %v", hijack)
	}
	for _, r := range rules {
		if _, hasProc := r["process_name"]; hasProc {
			continue
		}
		if r["action"] == "hijack-dns" {
			t.Fatalf("only mode must not emit a global dns hijack: %v", r)
		}
	}
	// Sniff precedes the protocol matcher.
	sniffAt, hijackAt := -1, -1
	for i, r := range rules {
		if r["action"] == "sniff" && sniffAt < 0 {
			sniffAt = i
		}
		if r["action"] == "hijack-dns" && r["protocol"] == "dns" {
			hijackAt = i
		}
	}
	if sniffAt < 0 || sniffAt > hijackAt {
		t.Fatalf("sniff must precede the dns hijack (sniff=%d hijack=%d)", sniffAt, hijackAt)
	}
}

func TestSplitEmptyAppsNoChange(t *testing.T) {
	// bypass with no apps is a no-op (everything proxied, as before).
	opts := DefaultOptions()
	opts.SplitMode = "bypass"
	final, rules := routeOf(t, opts)
	if final != "proxy" {
		t.Fatalf("bypass with no apps must keep proxy final, got %q", final)
	}
	for _, r := range rules {
		if _, ok := r["process_name"]; ok {
			t.Fatalf("bypass with no apps must not emit process rules")
		}
	}
	// only with no apps must FAIL: falling through to the global
	// proxy final proxied everything — the opposite of "only".
	opts = DefaultOptions()
	opts.SplitMode = "only"
	if _, err := Generate(mustParse(t, "vless://11111111-2222-4333-8444-555555555555@10.0.0.1:443?encryption=none#A"), opts); err == nil {
		t.Fatal("only mode with no apps must error, not proxy everything")
	}
	// Unknown split/dns modes must fail loudly, not render global.
	opts = DefaultOptions()
	opts.SplitMode = "sideways"
	if _, err := Generate(mustParse(t, "vless://11111111-2222-4333-8444-555555555555@10.0.0.1:443?encryption=none#A"), opts); err == nil {
		t.Fatal("unknown split mode must error")
	}
	opts = DefaultOptions()
	opts.DNSMode = "smoke-signals"
	if _, err := Generate(mustParse(t, "vless://11111111-2222-4333-8444-555555555555@10.0.0.1:443?encryption=none#A"), opts); err == nil {
		t.Fatal("unknown dns mode must error")
	}
}

// B1: routeConfig honors the mode. Rules keeps private/LAN direct;
// Global proxies it — only loopback/link-local stay on the host.
func TestRouteRulesKeepsPrivateDirect(t *testing.T) {
	opts := DefaultOptions()
	opts.Mode = ModeRules
	final, rules := routeOf(t, opts)
	if final != "proxy" {
		t.Fatalf("final = %q", final)
	}
	found := false
	for _, r := range rules {
		if v, ok := r["ip_is_private"]; ok && v == true {
			if r["outbound"] != "direct" {
				t.Fatalf("private rule must route direct: %v", r)
			}
			found = true
		}
	}
	if !found {
		t.Fatal("rules mode must bypass private addresses")
	}
	for _, r := range rules {
		if _, ok := r["ip_cidr"]; ok {
			t.Fatalf("rules mode must not carry the global-mode cidr rule: %v", r)
		}
	}
}

func TestRouteGlobalProxiesPrivateExceptLoopback(t *testing.T) {
	opts := DefaultOptions() // ModeGlobal
	final, rules := routeOf(t, opts)
	if final != "proxy" {
		t.Fatalf("final = %q", final)
	}
	for _, r := range rules {
		if v, ok := r["ip_is_private"]; ok && v == true {
			t.Fatalf("global mode must proxy private addresses: %v", r)
		}
	}
	found := false
	for _, r := range rules {
		cidrs, ok := r["ip_cidr"].([]any)
		if !ok {
			continue
		}
		want := map[string]bool{"127.0.0.0/8": true, "::1/128": true, "fe80::/10": true}
		for _, c := range cidrs {
			s, _ := c.(string)
			delete(want, s)
		}
		if len(want) != 0 {
			t.Fatalf("loopback/link-local rule missing %v: %v", want, r)
		}
		if r["outbound"] != "direct" {
			t.Fatalf("loopback must route direct: %v", r)
		}
		found = true
	}
	if !found {
		t.Fatal("global mode must keep loopback/link-local direct")
	}
}

// B5: DNSMode reaches the generated config. proxy-aware/custom keep
// DoH-via-proxy resolvers with evaluate/respond failover to a second
// provider; system leaves lookups to the OS resolver.
func TestDNSModeWiring(t *testing.T) {
	s := mustParse(t, "trojan://pw@trojan.example.org:443#T")
	for _, mode := range []string{"proxy-aware", "custom", ""} {
		opts := DefaultOptions()
		opts.DNSMode = mode
		raw, err := Generate(s, opts)
		if err != nil {
			t.Fatal(err)
		}
		var cfg struct {
			DNS struct {
				Servers []struct {
					Tag string `json:"tag"`
				} `json:"servers"`
				Final string `json:"final"`
			} `json:"dns"`
		}
		if err := json.Unmarshal(raw, &cfg); err != nil {
			t.Fatal(err)
		}
		if cfg.DNS.Final != "proxy-dns-2" {
			t.Fatalf("mode %q: final = %q, want proxy-dns-2 (backup; primary via evaluate)", mode, cfg.DNS.Final)
		}
	}
	opts := DefaultOptions()
	opts.DNSMode = "system"
	raw, err := Generate(s, opts)
	if err != nil {
		t.Fatal(err)
	}
	var cfg struct {
		DNS struct {
			Servers []struct {
				Tag string `json:"tag"`
			} `json:"servers"`
			Final string `json:"final"`
		} `json:"dns"`
	}
	if err := json.Unmarshal(raw, &cfg); err != nil {
		t.Fatal(err)
	}
	if cfg.DNS.Final != "local-dns" {
		t.Fatalf("system mode final = %q, want local-dns", cfg.DNS.Final)
	}
	for _, srv := range cfg.DNS.Servers {
		if srv.Tag == "proxy-dns" {
			t.Fatalf("system mode must not configure a tunnel resolver: %+v", cfg.DNS.Servers)
		}
	}
}

// Split rules still win in both modes: a bypassed app's LAN traffic
// never reaches the proxy rules below it.
func TestSplitBypassPrecedesModeRule(t *testing.T) {
	for _, mode := range []Mode{ModeGlobal, ModeRules} {
		opts := DefaultOptions()
		opts.Mode = mode
		opts.SplitMode = "bypass"
		opts.SplitApps = []string{"firefox"}
		_, rules := routeOf(t, opts)
		if len(rules) == 0 {
			t.Fatal("no rules")
		}
		if _, ok := rules[0]["process_name"]; !ok {
			t.Fatalf("%s: split rule must come first: %v", mode, rules[0])
		}
	}
}

// Iran Direct (docs/IRAN_DIRECT.md): remote geoip-ir/geosite-ir
// rule-sets detouring via the proxy, direct rules for both after
// sniff (and after split rules), private/LAN direct, final still
// proxy; no rule_set leaks into global/rules configs.
func TestIranDirectRouteAndRuleSets(t *testing.T) {
	s := mustParse(t, "trojan://pw@trojan.example.org:443#T")
	opts := DefaultOptions()
	opts.Mode = ModeIranDirect
	seedDir := seedDirWithValidSeeds(t)
	opts.RuleSetDir = seedDir
	raw, err := Generate(s, opts)
	if err != nil {
		t.Fatal(err)
	}
	var cfg struct {
		Route struct {
			Final   string           `json:"final"`
			Rules   []map[string]any `json:"rules"`
			RuleSet []struct {
				Tag            string            `json:"tag"`
				Type           string            `json:"type"`
				Format         string            `json:"format"`
				URL            string            `json:"url"`
				UpdateInterval string            `json:"update_interval"`
				HTTPClient     map[string]string `json:"http_client"`
				InitialPath    string            `json:"initial_path"`
			} `json:"rule_set"`
		} `json:"route"`
	}
	if err := json.Unmarshal(raw, &cfg); err != nil {
		t.Fatal(err)
	}
	if cfg.Route.Final != "proxy" {
		t.Fatalf("iran final must stay proxy, got %q", cfg.Route.Final)
	}
	if len(cfg.Route.RuleSet) != 2 {
		t.Fatalf("want 2 rule-sets, got %+v", cfg.Route.RuleSet)
	}
	wantTags := []string{"geoip-ir", "geosite-ir"}
	wantFiles := []string{"geoip-ir.srs", "geosite-ir.srs"}
	for i, rs := range cfg.Route.RuleSet {
		if rs.Tag != wantTags[i] || rs.Type != "remote" || rs.Format != "binary" {
			t.Fatalf("rule-set %d shape: %+v", i, rs)
		}
		if rs.HTTPClient["detour"] != "proxy" {
			t.Fatalf("rule-set %d must download via proxy detour: %+v", i, rs)
		}
		if rs.InitialPath != filepath.ToSlash(filepath.Join(seedDir, wantFiles[i])) {
			t.Fatalf("rule-set %d initial_path = %q", i, rs.InitialPath)
		}
	}
	// Rule order: sniff ... geoip-ir direct, geosite-ir direct,
	// ip_is_private direct. Split rules (none here) precede via
	// existing code path; sniff must precede the domain matcher.
	geoipAt, geositeAt, privAt, sniffSeen := -1, -1, -1, false
	for i, r := range cfg.Route.Rules {
		if r["action"] == "sniff" {
			sniffSeen = true
		}
		if rs, ok := r["rule_set"].([]any); ok && len(rs) == 1 {
			switch rs[0] {
			case "geoip-ir":
				geoipAt = i
				if r["outbound"] != "direct" {
					t.Fatalf("geoip-ir must route direct: %v", r)
				}
			case "geosite-ir":
				geositeAt = i
				if r["outbound"] != "direct" {
					t.Fatalf("geosite-ir must route direct: %v", r)
				}
			}
		}
		if v, ok := r["ip_is_private"]; ok && v == true {
			privAt = i
		}
	}
	if !sniffSeen || geoipAt < 0 || geositeAt < 0 || privAt < 0 || !(geoipAt < geositeAt && geositeAt < privAt) {
		t.Fatalf("bad iran rule order sniff=%v geoip=%d geosite=%d private=%d: %v",
			sniffSeen, geoipAt, geositeAt, privAt, cfg.Route.Rules)
	}
	if _, deprecated := rawRuleSetField(t, s, opts, "download_detour"); deprecated {
		t.Fatal("deprecated download_detour must not be emitted (sing-box 1.14)")
	}
	// Without a RuleSetDir there is no initial_path (tests/embedders).
	opts.RuleSetDir = ""
	raw, err = Generate(s, opts)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(raw), "initial_path") {
		t.Fatal("empty RuleSetDir must omit initial_path")
	}
	// Global/rules configs carry no rule_set at all.
	for _, m := range []Mode{ModeGlobal, ModeRules} {
		o := DefaultOptions()
		o.Mode = m
		raw, _ := Generate(s, o)
		if strings.Contains(string(raw), "rule_set") {
			t.Fatalf("mode %s must not emit rule_set", m)
		}
	}
	// Split bypass still wins over the iran rules.
	o := DefaultOptions()
	o.Mode = ModeIranDirect
	o.SplitMode = "bypass"
	o.SplitApps = []string{"firefox"}
	_, rules := routeOf(t, o)
	if _, ok := rules[0]["process_name"]; !ok {
		t.Fatalf("split rule must precede iran rules: %v", rules[0])
	}
}

// rawRuleSetField reports whether any route.rule_set object carries
// the named JSON field (used to pin the deprecated-field ban).
func rawRuleSetField(t *testing.T, s *servers.Server, opts Options, field string) (any, bool) {
	t.Helper()
	raw, err := Generate(s, opts)
	if err != nil {
		t.Fatal(err)
	}
	var cfg struct {
		Route struct {
			RuleSet []map[string]any `json:"rule_set"`
		} `json:"route"`
	}
	if err := json.Unmarshal(raw, &cfg); err != nil {
		t.Fatal(err)
	}
	for _, rs := range cfg.Route.RuleSet {
		if v, ok := rs[field]; ok {
			return v, true
		}
	}
	return nil, false
}

// Iran Direct DNS: geosite-ir names via Shecan, rest via Cloudflare
// DoH through the proxy, local resolver as bootstrap. Explicit
// "system" DNS still wins over the bundled profile.
func TestIranDirectDNS(t *testing.T) {
	s := mustParse(t, "trojan://pw@trojan.example.org:443#T")
	type dnsShape struct {
		Servers []struct {
			Tag    string `json:"tag"`
			Type   string `json:"type"`
			Server string `json:"server"`
			Path   string `json:"path"`
			Detour string `json:"detour"`
		} `json:"servers"`
		Rules []map[string]any `json:"rules"`
		Final string           `json:"final"`
	}
	gen := func(dnsMode string) dnsShape {
		opts := DefaultOptions()
		opts.Mode = ModeIranDirect
		opts.DNSMode = dnsMode
		raw, err := Generate(s, opts)
		if err != nil {
			t.Fatal(err)
		}
		var cfg struct {
			DNS dnsShape `json:"dns"`
		}
		if err := json.Unmarshal(raw, &cfg); err != nil {
			t.Fatal(err)
		}
		return cfg.DNS
	}
	d := gen("proxy-aware")
	if d.Final != "remote-dns-2" {
		t.Fatalf("iran final dns = %q", d.Final)
	}
	byTag := map[string]int{}
	for i, srv := range d.Servers {
		byTag[srv.Tag] = i
	}
	ir := d.Servers[byTag["iran-dns"]]
	if ir.Type != "udp" || ir.Server != "178.22.122.100" {
		t.Fatalf("iran-dns must be Shecan UDP: %+v", ir)
	}
	rem := d.Servers[byTag["remote-dns"]]
	if rem.Type != "https" || rem.Server != "1.1.1.1" || rem.Path != "/dns-query" || rem.Detour != "proxy" {
		t.Fatalf("remote-dns must be Cloudflare DoH via proxy: %+v", rem)
	}
	found := false
	for _, r := range d.Rules {
		if rs, ok := r["rule_set"].([]any); ok && len(rs) == 1 && rs[0] == "geosite-ir" && r["server"] == "iran-dns" {
			found = true
		}
	}
	if !found {
		t.Fatalf("dns rule geosite-ir -> iran-dns missing: %v", d.Rules)
	}
	// Group config: detours resolve to the selector tag (same
	// "proxy" name), rule-sets present identically.
	opts := DefaultOptions()
	opts.Mode = ModeIranDirect
	raw, err := GenerateGroup(groupServers(t), "", opts)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(raw), `"tag": "geosite-ir"`) || !strings.Contains(string(raw), `"detour": "proxy"`) {
		t.Fatal("group iran config missing rule-set/proxy detour")
	}
	// Explicit system DNS overrides the bundled iran profile.
	d = gen("system")
	if d.Final != "local-dns" {
		t.Fatalf("system override: final = %q", d.Final)
	}
	for _, srv := range d.Servers {
		if srv.Tag == "iran-dns" || srv.Tag == "remote-dns" {
			t.Fatalf("system mode must not carry iran dns servers: %+v", d.Servers)
		}
	}
}

// Bug 10: no profile may depend on a single resolver. Every primary
// must be queried via evaluate with a respond rule, and the backup
// must be reachable as final (or a scoped route rule for Iran names),
// on a different provider — a merely listed server never answers.
func TestDNSFailoverWiring(t *testing.T) {
	s := mustParse(t, "trojan://pw@trojan.example.org:443#T")
	type dnsShape struct {
		Servers []struct {
			Tag    string `json:"tag"`
			Type   string `json:"type"`
			Server string `json:"server"`
			Detour string `json:"detour"`
		} `json:"servers"`
		Rules []map[string]any `json:"rules"`
		Final string           `json:"final"`
	}
	gen := func(mode Mode) dnsShape {
		opts := DefaultOptions()
		opts.Mode = mode
		raw, err := Generate(s, opts)
		if err != nil {
			t.Fatal(err)
		}
		var cfg struct {
			DNS dnsShape `json:"dns"`
		}
		if err := json.Unmarshal(raw, &cfg); err != nil {
			t.Fatal(err)
		}
		return cfg.DNS
	}
	hasRule := func(d dnsShape, key, val string) bool {
		for _, r := range d.Rules {
			if r[key] == val {
				return true
			}
		}
		return false
	}

	d := gen(ModeGlobal)
	if d.Final != "proxy-dns-2" || !hasRule(d, "action", "evaluate") || !hasRule(d, "action", "respond") {
		t.Fatalf("proxy-aware must evaluate primary and fall through to backup: final=%q rules=%v", d.Final, d.Rules)
	}
	providers := map[string]bool{}
	for _, srv := range d.Servers {
		if srv.Tag == "proxy-dns" || srv.Tag == "proxy-dns-2" {
			if srv.Type != "https" || srv.Detour != "proxy" {
				t.Fatalf("tunnel resolver must be DoH via proxy, not DoT 853: %+v", srv)
			}
			providers[srv.Server] = true
		}
	}
	if len(providers) != 2 {
		t.Fatalf("want two distinct DoH providers, got %v", providers)
	}

	d = gen(ModeIranDirect)
	if d.Final != "remote-dns-2" || !hasRule(d, "server", "iran-dns-2") {
		t.Fatalf("iran profile must fall through to backup resolvers: final=%q rules=%v", d.Final, d.Rules)
	}
	servers := map[string]string{}
	for _, srv := range d.Servers {
		servers[srv.Tag] = srv.Server
	}
	if servers["iran-dns"] != "178.22.122.100" || servers["iran-dns-2"] != "185.51.200.2" {
		t.Fatalf("both Shecan resolvers required: %v", servers)
	}
	if servers["remote-dns"] == "" || servers["remote-dns"] == servers["remote-dns-2"] {
		t.Fatalf("remote resolvers must be distinct providers: %v", servers)
	}
}
