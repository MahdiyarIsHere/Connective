package configgen

import (
	"encoding/json"
	"net/netip"
	"path/filepath"
	"strings"
	"testing"

	"connective/backend/internal/servers"
)

func testVLESSServer() *servers.Server {
	return &servers.Server{
		ID:        "s1",
		Address:   "203.0.113.7",
		Port:      443,
		Protocol:  servers.ProtocolVLESS,
		UUID:      "11111111-1111-4111-8111-111111111111",
		Security:  servers.SecurityTLS,
		SNI:       "example.com",
		Transport: servers.TransportWS,
		Path:      "/ws",
		Host:      "example.com",
	}
}

// The Android TUN inbound must be consumable by libbox openTun: no
// interface_name (fd-derived), auto_route set (builder adds routes),
// no strict_route, no process_name rules anywhere.
func TestGenerateAndroidTunShape(t *testing.T) {
	raw, err := GenerateAndroid(testVLESSServer(), DefaultAndroidOptions())
	if err != nil {
		t.Fatal(err)
	}
	var cfg map[string]any
	if err := json.Unmarshal(raw, &cfg); err != nil {
		t.Fatal(err)
	}
	inbounds := cfg["inbounds"].([]any)
	if len(inbounds) != 1 {
		t.Fatalf("want exactly the android tun inbound, got %d", len(inbounds))
	}
	tun := inbounds[0].(map[string]any)
	if tun["type"] != "tun" {
		t.Fatalf("want tun inbound, got %v", tun["type"])
	}
	for _, banned := range []string{"interface_name", "strict_route", "process_name"} {
		if _, ok := tun[banned]; ok {
			t.Fatalf("android tun must not set %q", banned)
		}
	}
	if tun["auto_route"] != true {
		t.Fatalf("android tun needs auto_route=true so libbox reports routes to openTun")
	}
	dump := string(raw)
	if strings.Contains(dump, "process_name") {
		t.Fatal("android config must never contain process_name rules")
	}
	if strings.Contains(dump, "connective0") {
		t.Fatal("android config must not reference the desktop interface name")
	}
}

// Server endpoints must be excluded from VPN routes (anti-loop), same
// rationale as desktop ExcludeAddrs. Entries must be IP prefixes:
// sing-box decodes route_exclude_address as []netip.Prefix and rejects
// bare IPs/hostnames at config load (2026-10-02 on-device failure).
func TestGenerateAndroidExcludesServerEndpoints(t *testing.T) {
	opts := DefaultAndroidOptions()
	opts.ExcludeAddrs = []string{"203.0.113.7/32"}
	raw, err := GenerateAndroid(testVLESSServer(), opts)
	if err != nil {
		t.Fatal(err)
	}
	var cfg map[string]any
	_ = json.Unmarshal(raw, &cfg)
	tun := cfg["inbounds"].([]any)[0].(map[string]any)
	excl, ok := tun["route_exclude_address"].([]any)
	if !ok || len(excl) != 1 || excl[0] != "203.0.113.7/32" {
		t.Fatalf("want route_exclude_address with server prefix, got %v", tun["route_exclude_address"])
	}
}

// Loopback exclusions must be dropped before they reach the Android
// Builder: addRoute/excludeRoute throw
// IllegalArgumentException("Bad address") for any loopback prefix
// address (127.0.0.0/8, ::1), which libbox surfaces bare as
// "configure tun interface: Bad address" (sing-box #2030; on-device
// 2026-12-09). Public exclusions pass through untouched.
func TestGenerateAndroidDropsLoopbackExcludes(t *testing.T) {
	opts := DefaultAndroidOptions()
	opts.ExcludeAddrs = []string{
		"203.0.113.7/32",
		"127.0.0.1/32",
		"127.0.0.0/16",
		"::1/128",
		"2001:db8::1/128",
	}
	raw, err := GenerateAndroid(testVLESSServer(), opts)
	if err != nil {
		t.Fatal(err)
	}
	var cfg map[string]any
	_ = json.Unmarshal(raw, &cfg)
	tun := cfg["inbounds"].([]any)[0].(map[string]any)
	excl, ok := tun["route_exclude_address"].([]any)
	if !ok {
		t.Fatalf("want route_exclude_address list, got %v", tun["route_exclude_address"])
	}
	got := make([]string, 0, len(excl))
	for _, e := range excl {
		s, _ := e.(string)
		got = append(got, s)
	}
	joined := strings.Join(got, ",")
	if !strings.Contains(joined, "203.0.113.7/32") || !strings.Contains(joined, "2001:db8::1/128") {
		t.Fatalf("public exclusions must pass through, got %v", got)
	}
	for _, s := range got {
		if p, err := netip.ParsePrefix(s); err == nil && p.Addr().IsLoopback() {
			t.Fatalf("loopback exclusion %q must be dropped (Android Builder: Bad address), got %v", s, got)
		}
	}

	// All-loopback input must omit the field entirely (no empty list
	// reaches sing-box / the Builder).
	opts.ExcludeAddrs = []string{"127.0.0.1/32", "::1/128"}
	raw, err = GenerateAndroid(testVLESSServer(), opts)
	if err != nil {
		t.Fatal(err)
	}
	var cfg2 map[string]any
	_ = json.Unmarshal(raw, &cfg2)
	tun2 := cfg2["inbounds"].([]any)[0].(map[string]any)
	if _, ok := tun2["route_exclude_address"]; ok {
		t.Fatalf("all-loopback exclusions must omit route_exclude_address, got %v", tun2["route_exclude_address"])
	}
}

// A pinned server IP replaces only the outbound "server" field:
// TLS/Reality server_name must keep the hostname/SNI, and unpinned
// servers keep their hostname (post-TUN local-dns cannot be trusted
// to resolve proxy hostnames — on-device 2026-12-10).
func TestGenerateAndroidServerPin(t *testing.T) {
	s := testVLESSServer() // hostname-less fixture uses an IP literal; pin key is by Address.
	s.Address = "tr3.example.com"
	opts := DefaultAndroidOptions()
	opts.ServerPins = map[string]string{"tr3.example.com": "87.120.106.17"}
	raw, err := GenerateAndroid(s, opts)
	if err != nil {
		t.Fatal(err)
	}
	var cfg map[string]any
	_ = json.Unmarshal(raw, &cfg)
	ob := cfg["outbounds"].([]any)[0].(map[string]any)
	if ob["server"] != "87.120.106.17" {
		t.Fatalf("pin must replace outbound server, got %v", ob["server"])
	}
	tlsCfg, _ := ob["tls"].(map[string]any)
	if tlsCfg["server_name"] != "example.com" {
		t.Fatalf("pin must not touch TLS server_name, got %v", tlsCfg["server_name"])
	}
	if strings.Contains(string(raw), `"server": "tr3.example.com"`) {
		t.Fatalf("hostname must not remain as dial target: %s", raw)
	}

	// No pin: hostname stays the dial target (old behavior).
	raw, err = GenerateAndroid(s, DefaultAndroidOptions())
	if err != nil {
		t.Fatal(err)
	}
	_ = json.Unmarshal(raw, &cfg)
	ob = cfg["outbounds"].([]any)[0].(map[string]any)
	if ob["server"] != "tr3.example.com" {
		t.Fatalf("unpinned server must keep hostname, got %v", ob["server"])
	}
}

// Per-app split rides include/exclude_package (VPN builder), never
// process_name.
func TestGenerateAndroidSplitPackages(t *testing.T) {
	opts := DefaultAndroidOptions()
	opts.Split = AndroidSplit{Mode: "bypass", Packages: []string{"org.mozilla.firefox"}}
	raw, err := GenerateAndroid(testVLESSServer(), opts)
	if err != nil {
		t.Fatal(err)
	}
	var cfg map[string]any
	_ = json.Unmarshal(raw, &cfg)
	tun := cfg["inbounds"].([]any)[0].(map[string]any)
	excl, ok := tun["exclude_package"].([]string)
	if !ok {
		// JSON round-trip gives []any; accept both.
		anyList, ok2 := tun["exclude_package"].([]any)
		if !ok2 || len(anyList) != 1 || anyList[0] != "org.mozilla.firefox" {
			t.Fatalf("want exclude_package list, got %v", tun["exclude_package"])
		}
	} else if len(excl) != 1 {
		t.Fatalf("want one excluded package, got %v", excl)
	}
	if strings.Contains(string(raw), "process_name") {
		t.Fatal("split must not emit process_name rules")
	}

	opts.Split = AndroidSplit{Mode: "only", Packages: []string{"org.mozilla.firefox"}}
	raw, err = GenerateAndroid(testVLESSServer(), opts)
	if err != nil {
		t.Fatal(err)
	}
	var cfg2 map[string]any
	_ = json.Unmarshal(raw, &cfg2)
	tun2 := cfg2["inbounds"].([]any)[0].(map[string]any)
	if _, ok := tun2["include_package"]; !ok {
		t.Fatalf("only-mode needs include_package, got %v", tun2)
	}
}

// Iran Direct on Android: same rule-sets/direct rules/DNS profile as
// desktop, still without any process_name rule (per-app membership is
// the VPN builder's job; destination rules are the core's).
func TestGenerateAndroidIranDirect(t *testing.T) {
	opts := DefaultAndroidOptions()
	opts.Mode = ModeIranDirect
	seedDir := seedDirWithValidSeeds(t)
	opts.RuleSetDir = seedDir
	raw, err := GenerateAndroid(testVLESSServer(), opts)
	if err != nil {
		t.Fatal(err)
	}
	dump := string(raw)
	if strings.Contains(dump, "process_name") {
		t.Fatal("android iran config must never contain process_name")
	}
	// initial_path is emitted with forward slashes on every OS
	// (rulesets.Path ToSlash — sing-box/Android paths), so the
	// expectation must be slashified too: on Windows seedDir is
	// C:\...\Temp\... and the raw string never appears in the JSON.
	for _, want := range []string{
		`"tag": "geoip-ir"`, `"tag": "geosite-ir"`,
		`"initial_path": "` + filepath.ToSlash(filepath.Join(seedDir, "geoip-ir.srs")) + `"`,
		`"initial_path": "` + filepath.ToSlash(filepath.Join(seedDir, "geosite-ir.srs")) + `"`,
		`"detour": "proxy"`,
		`"server": "178.22.122.100"`,
		`"server": "1.1.1.1"`,
	} {
		if !strings.Contains(dump, want) {
			t.Fatalf("android iran config missing %s", want)
		}
	}
	var cfg struct {
		Route struct {
			Final    string           `json:"final"`
			Rules    []map[string]any `json:"rules"`
			RuleSets []struct {
				Tag         string `json:"tag"`
				InitialPath string `json:"initial_path"`
			} `json:"rule_set"`
		} `json:"route"`
		DNS struct {
			Final string `json:"final"`
		} `json:"dns"`
	}
	if err := json.Unmarshal(raw, &cfg); err != nil {
		t.Fatal(err)
	}
	if cfg.Route.Final != "proxy" || cfg.DNS.Final != "remote-dns-2" {
		t.Fatalf("bad finals route=%q dns=%q", cfg.Route.Final, cfg.DNS.Final)
	}
	direct := 0
	for _, r := range cfg.Route.Rules {
		if _, ok := r["rule_set"]; ok && r["outbound"] == "direct" {
			direct++
		}
	}
	if direct != 2 {
		t.Fatalf("want 2 iran direct rules (geoip+geosite), got %d: %v", direct, cfg.Route.Rules)
	}
	// Regression (Windows): initial_path must never carry backslash
	// separators. On Windows filepath.Join(seedDir, ...) yields
	// C:\...\geoip-ir.srs; sing-box/Android paths are forward-slash,
	// so the parsed value itself — not just the substring searched
	// above — is pinned slash-only, independent of how the expected
	// string is constructed.
	if len(cfg.Route.RuleSets) != 2 {
		t.Fatalf("want 2 iran rule-sets, got %d: %+v", len(cfg.Route.RuleSets), cfg.Route.RuleSets)
	}
	wantInitialPath := map[string]string{
		"geoip-ir":   filepath.ToSlash(filepath.Join(seedDir, "geoip-ir.srs")),
		"geosite-ir": filepath.ToSlash(filepath.Join(seedDir, "geosite-ir.srs")),
	}
	for _, rs := range cfg.Route.RuleSets {
		if strings.Contains(rs.InitialPath, `\`) {
			t.Fatalf("rule-set %q initial_path must use forward slashes only, got %q", rs.Tag, rs.InitialPath)
		}
		if want, ok := wantInitialPath[rs.Tag]; !ok || rs.InitialPath != want {
			t.Fatalf("rule-set %q initial_path = %q, want %q", rs.Tag, rs.InitialPath, want)
		}
	}
	// Non-iran android configs stay rule_set-free.
	raw, err = GenerateAndroid(testVLESSServer(), DefaultAndroidOptions())
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(raw), "rule_set") {
		t.Fatal("default android config must not emit rule_set")
	}
}

// Outbound reuse + regression: Android renders exactly the chosen
// server — no urltest/selector group for the core to switch between.
func TestGenerateAndroidSingleOutboundOnly(t *testing.T) {
	vless := testVLESSServer()
	raw, err := GenerateAndroid(vless, DefaultAndroidOptions())
	if err != nil {
		t.Fatal(err)
	}
	dump := string(raw)
	if !strings.Contains(dump, `"type": "vless"`) || !strings.Contains(dump, `"tag": "proxy"`) {
		t.Fatalf("single android config must contain the chosen vless proxy:\n%s", dump)
	}
	for _, banned := range []string{`"type": "urltest"`, `"type": "selector"`, "proxy-auto"} {
		if strings.Contains(dump, banned) {
			t.Fatalf("single android config must not contain %q:\n%s", banned, dump)
		}
	}
}
