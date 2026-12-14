// Android configuration generation.
//
// Desktop configgen emits a TUN inbound that sing-box itself owns
// (interface_name "connective0", auto_route/strict_route, privileged
// helper). None of that works on Android:
//
//   - The TUN interface is created by Android's VpnService.Builder and
//     handed to sing-box's libbox integration as a raw file descriptor
//     through PlatformInterface.openTun (verified against sing-box
//     1.14.1 experimental/libbox + the official sing-box-for-android
//     client: the VpnService subclass overrides openTun, builds the
//     Builder from TunOptions, calls establish(), returns pfd.fd).
//   - Outbound server generation (VLESS/VMess/Trojan/Shadowsocks, TLS,
//     Reality, ws/gRPC/h2) is platform-independent and reused verbatim
//     via outboundFor/tlsConfig/transportConfig.
//   - Per-app routing is NOT a process_name route rule on Android.
//     Package filtering rides on TunOptions include/exclude package
//     lists (libbox OverrideOptions) enforced by
//     VpnService.Builder.addAllowedApplication /
//     addDisallowedApplication in Kotlin. This file therefore never
//     emits process_name rules.
//
// The TUN inbound below keeps "type: tun" (libbox needs a tun inbound
// to trigger openTun), carries auto_route/include_package/
// exclude_package/route_exclude_address (all honored by the
// Android/libbox path, see androidInbounds), but omits interface_name
// and strict_route: the interface is owned by
// VpnService.Builder.establish(), not by the core.
package configgen

import (
	"encoding/json"
	"fmt"
	"net/netip"
	"strings"

	"connective/backend/internal/rulesets"
	"connective/backend/internal/servers"
)

// AndroidSplit describes Android per-app VPN membership. Mode is
// "off"|"bypass"|"only"; Packages are Android package names
// (see apps.NormalizePackageName). Enforcement happens in Kotlin via
// addAllowedApplication/addDisallowedApplication and libbox
// OverrideOptions; it never becomes a process_name route rule.
type AndroidSplit struct {
	Mode     string
	Packages []string
}

// AndroidOptions tunes generation for the Android/libbox path.
type AndroidOptions struct {
	// Mode selects the routing posture (ModeGlobal/ModeRules).
	Mode Mode
	// LogLevel for the sing-box log section.
	LogLevel string
	// ClashPort enables experimental.clash_api on 127.0.0.1 (0 disables).
	// The Kotlin service polls it for real traffic data; loopback is
	// never routed into the VPN TUN on Android, so this stays
	// reachable while connected.
	ClashPort   int
	ClashSecret string
	// MTU for the TUN inbound (0 = 1500; see settings.DefaultMTU).
	MTU int
	// ExcludeAddrs are IPs kept out of the VPN (route_exclude_address).
	// The engine fills this with the VPN server endpoints: without it
	// the core's own server-bound sockets re-enter the TUN and loop
	// forever (same rationale as desktop Options.ExcludeAddrs).
	ExcludeAddrs []string
	// ServerPins maps a server hostname to a pre-resolved IP that
	// replaces the outbound "server" field (TLS/Reality server_name
	// still carries the hostname). The engine fills this from its
	// pre-connect resolution pass: post-TUN, sing-box would otherwise
	// resolve the proxy hostname via platform local-dns on the
	// underlying network's DNS servers, whose answers prove
	// unreliable in the field (empty NOERROR on-device 2026-12-10,
	// stalling every proxy dial and proxy-DNS exchange with it).
	ServerPins map[string]string
	// DNSMode selects the DNS posture ("proxy-aware" default, "system").
	// ModeIranDirect overrides it with the Iran DNS profile unless
	// DNSMode is "system" (same as desktop).
	DNSMode string
	// RuleSetDir holds the Iran rule-set seed files referenced as
	// initial_path in ModeIranDirect (app-private files dir; the
	// engine seeds it via rulesets.Ensure). Empty omits initial_path.
	RuleSetDir string
	// Split records the Android per-app selection for auditability.
	// It is enforced natively, never rendered into route rules.
	Split       AndroidSplit
	DomainRules []string
}

// DefaultAndroidOptions returns standard Android options.
func DefaultAndroidOptions() AndroidOptions {
	return AndroidOptions{Mode: ModeGlobal, LogLevel: "info", DNSMode: "proxy-aware"}
}

func validateAndroidSplit(opts AndroidOptions) error {
	if err := validateDNSMode(opts.DNSMode); err != nil {
		return err
	}
	switch opts.Split.Mode {
	case "", "off", "bypass":
		return nil
	case "only":
		// Empty include_package captures EVERY app into the VPN —
		// the exact opposite of "only". Refuse loudly instead.
		if len(cleanAndroidPackages(opts.Split.Packages)) == 0 {
			return fmt.Errorf("configgen: android split \"only\" mode needs at least one package (empty list would capture everything)")
		}
		return nil
	default:
		return fmt.Errorf("configgen: unknown android split mode %q", opts.Split.Mode)
	}
}

// GenerateAndroid renders a complete sing-box config for one active
// server on the Android/libbox path.
func GenerateAndroid(s *servers.Server, opts AndroidOptions) ([]byte, error) {
	if err := validateAndroidSplit(opts); err != nil {
		return nil, err
	}
	outbound, err := outboundFor(s, "proxy")
	if err != nil {
		return nil, err
	}
	applyServerPin(outbound, opts, s)
	cfg := androidBase(opts)
	cfg["outbounds"] = append([]any{outbound}, systemOutbounds()...)
	cfg["route"] = androidRouteConfig(opts.Mode, "proxy", opts.RuleSetDir, opts.DNSMode, opts.DomainRules...)
	return json.MarshalIndent(cfg, "", "  ")
}

// applyServerPin replaces the outbound's "server" hostname with the
// pre-resolved IP from opts.ServerPins (no-op without a pin, or when
// the outbound type has no top-level "server" field to replace).
// TLS/Reality "server_name" is deliberately untouched: it keeps the
// hostname/SNI the handshake authenticates against.
func applyServerPin(outbound map[string]any, opts AndroidOptions, s *servers.Server) {
	if s == nil || len(opts.ServerPins) == 0 {
		return
	}
	pin := opts.ServerPins[s.Address]
	if pin == "" {
		return
	}
	if _, ok := outbound["server"]; ok {
		outbound["server"] = pin
	}
}

func androidBase(opts AndroidOptions) map[string]any {
	cfg := map[string]any{
		"log":      map[string]any{"level": firstNonEmpty(opts.LogLevel, "info")},
		"dns":      dnsConfigFor(opts.Mode, opts.DNSMode),
		"inbounds": androidInbounds(opts),
	}
	if opts.ClashPort > 0 {
		cfg["experimental"] = map[string]any{
			"clash_api": map[string]any{
				"external_controller": fmt.Sprintf("127.0.0.1:%d", opts.ClashPort),
				"secret":              opts.ClashSecret,
			},
		}
	}
	return cfg
}

// androidInbounds builds the Android TUN inbound.
//
// Verified against sing-box 1.14.1 experimental/libbox +
// sing-box-for-android:
//
//   - No interface_name: libbox queries the TUN name from the fd itself
//     (getTunnelName) after openTun returns.
//   - auto_route: true does NOT manipulate host routes on Android.
//     libbox intercepts TUN creation (UsePlatformInterface()=true) and
//     only reports the flag via TunOptions.GetAutoRoute; the Kotlin
//     openTun override adds 0.0.0.0/0 + ::/0 routes and DNS to the
//     VpnService.Builder when it is set. Without it the builder would
//     capture nothing.
//   - strict_route is omitted: the VPN builder routes already define
//     the capture set; the sing-box route section decides forwarding.
//   - include/exclude_package ride the tun inbound natively into
//     TunOptions and from there into addAllowedApplication /
//     addDisallowedApplication. Never process_name.
//   - dns_address is omitted: DNSServerAddress() derives the TUN
//     gateway, Kotlin registers it via addDnsServer, queries enter the
//     TUN and hit the hijack-dns rule (proxied or system per DNSMode).
func androidInbounds(opts AndroidOptions) []any {
	mtu := opts.MTU
	if mtu <= 0 {
		mtu = 1500
	}
	// Defense in depth: never render an out-of-range MTU verbatim.
	if mtu < 1280 {
		mtu = 1280
	}
	if mtu > 9000 {
		mtu = 9000
	}
	tun := map[string]any{
		"type":       "tun",
		"tag":        "tun-in",
		"mtu":        mtu,
		"stack":      "system",
		"address":    []string{"172.19.0.1/30", "fdfe:dcba:9876::1/126"},
		"auto_route": true,
	}
	if excl := cleanAndroidExcludeAddrs(opts.ExcludeAddrs); len(excl) > 0 {
		tun["route_exclude_address"] = excl
	}
	pkgs := cleanAndroidPackages(opts.Split.Packages)
	switch opts.Split.Mode {
	case "bypass":
		if len(pkgs) > 0 {
			tun["exclude_package"] = pkgs
		}
	case "only":
		if len(pkgs) > 0 {
			tun["include_package"] = pkgs
		}
	}
	return []any{tun}
}

// cleanAndroidExcludeAddrs drops route_exclude_address entries the
// Android VpnService.Builder cannot accept. Builder.addRoute /
// excludeRoute (via its private addRoute(IpPrefix, type)) calls
// check(address, prefixLength), which throws
// IllegalArgumentException("Bad address") whenever the prefix address
// isLoopbackAddress() — any 127.0.0.0/8 host/network address or ::1.
// Through gomobile that bare message is exactly what libbox surfaces
// as "start inbound/tun[tun-in]: configure tun interface: Bad
// address", killing the whole connect before establish() is reached
// (sing-box issue #2030; on-device 2026-12-09 with a loopback server
// endpoint in the exclusion list). Excluding loopback is meaningless
// on Android anyway: loopback traffic never enters the TUN and the
// route rules already send 127.0.0.0/8 + ::1/128 direct. Unparsable
// entries are dropped too — sing-box would reject the whole config
// at decode with them (see tunExcludeAddrs in backend/mobile, which
// guarantees valid prefixes upstream; this is defense in depth).
func cleanAndroidExcludeAddrs(in []string) []string {
	out := make([]string, 0, len(in))
	for _, s := range in {
		p, err := netip.ParsePrefix(strings.TrimSpace(s))
		if err != nil {
			continue
		}
		if p.Addr().IsLoopback() {
			continue
		}
		out = append(out, p.String())
	}
	return out
}

// cleanAndroidPackages normalizes package names for the tun inbound:
// trimmed, non-empty, capped (settings validation already normalizes,
// this is defense in depth).
func cleanAndroidPackages(in []string) []string {
	out := make([]string, 0, len(in))
	for _, s := range in {
		if s = strings.TrimSpace(s); s == "" {
			continue
		}
		out = append(out, s)
		if len(out) >= 200 {
			break
		}
	}
	return out
}

// androidRouteConfig renders routing without any process_name rules:
// Android per-app membership is enforced by the VPN builder, never by
// the core. Mode still decides LAN/private handling, exactly like the
// desktop posture. Iran Direct adds the geoip-ir/geosite-ir direct
// rules after the DNS hijack (destination-based, so per-app VPN
// membership above still decides who enters the TUN at all).
func androidRouteConfig(mode Mode, final string, ruleSetDir string, dnsMode string, domains ...string) map[string]any {
	rules := []any{
		map[string]any{"action": "sniff"},
		map[string]any{"protocol": "dns", "action": "hijack-dns"},
	}
	rules = withDomains(rules, domains)
	if mode == ModeIranDirect {
		rules = append(rules,
			map[string]any{"ip_cidr": []string{"178.22.122.100/32", "185.51.200.2/32"}, "action": "route", "outbound": "direct"},
			map[string]any{"rule_set": []string{rulesets.GeoIPIRTag}, "action": "route", "outbound": "direct"},
			map[string]any{"rule_set": []string{rulesets.GeoSiteIRTag}, "action": "route", "outbound": "direct"},
		)
	}
	if mode == ModeRules || mode == ModeIranDirect {
		rules = append(rules, map[string]any{"ip_is_private": true, "action": "route", "outbound": "direct"})
	} else {
		rules = append(rules, map[string]any{
			"ip_cidr":  []string{"127.0.0.0/8", "::1/128", "fe80::/10"},
			"action":   "route",
			"outbound": "direct",
		})
	}
	if final == "" {
		final = "proxy"
	}
	route := map[string]any{
		"rules":                   rules,
		"final":                   final,
		"auto_detect_interface":   true,
		"default_domain_resolver": defaultDomainResolver(dnsMode),
	}
	if mode == ModeIranDirect {
		route["rule_set"] = iranRuleSets(final, ruleSetDir)
	}
	return route
}
