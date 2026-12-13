// Package configgen renders canonical sing-box configurations from
// Connective server records.
//
// sing-box is Connective's primary core (see ARCHITECTURE.md): a single
// mature core that owns proxying, TUN, routing and DNS in one process,
// which is exactly the combination Hiddify ships on desktop and v2rayN
// supports as its modern backend. The JSON schema below follows the
// public sing-box configuration format; field names are facts of the
// external format, not copied code.
package configgen

import (
	"encoding/json"
	"fmt"
	"runtime"
	"strings"
	"time"

	"connective/backend/internal/rulesets"
	"connective/backend/internal/servers"
)

// Mode selects the routing posture.
type Mode string

const (
	// ModeGlobal sends (almost) everything through the proxy.
	ModeGlobal Mode = "global"
	// ModeRules bypasses LAN/private addresses and routes the rest by rule.
	ModeRules Mode = "rules"
	// ModeIranDirect is the Iran split-tunnel preset
	// (docs/IRAN_DIRECT.md): geoip-ir/geosite-ir destinations go
	// direct, everything else through the proxy, with Iranian DNS
	// resolution for Iranian names. LAN/private stays direct like
	// ModeRules.
	ModeIranDirect Mode = "iran-direct"
)

// Options tunes generation.
type Options struct {
	MixedPort  int  // localhost SOCKS5+HTTP inbound; 0 disables
	AllowLan   bool // bind the mixed inbound on 0.0.0.0 instead of 127.0.0.1
	TunEnabled bool // include a TUN inbound (requires privilege at runtime)
	Mode       Mode
	LogLevel   string

	// ClashPort enables experimental.clash_api on 127.0.0.1 (0 disables).
	// The stats subsystem polls it for real traffic data.
	ClashPort   int
	ClashSecret string
	// URLTestURL is the probe fetched by urltest groups.
	URLTestURL string
	// URLTestInterval is the urltest re-check cadence (0 = core default).
	URLTestInterval time.Duration
	// MTU for the TUN inbound (0 = 1500; see settings.DefaultMTU).
	MTU int
	// ExcludeAddrs are IPs kept out of the TUN (route_exclude_address).
	// The daemon fills this with the VPN server endpoints: without it
	// the core's own server-bound sockets re-enter its TUN and loop
	// forever (observed as hung handshakes in the netns e2e).
	ExcludeAddrs []string
	// SplitMode/SplitApps implement per-app split tunneling via
	// process_name route rules (see routeConfig). SplitMode is
	// "off"|"bypass"|"only"; SplitApps are normalized exe basenames.
	// Applied on next connect; process matching needs the TUN inbound.
	SplitMode string
	SplitApps []string
	// DNSMode selects DNS posture: "proxy-aware" (default, DoT via the
	// proxy — anti-leak), "system" (leave lookups to the OS resolver,
	// no tunnel DNS), "custom" (falls back to proxy-aware until a
	// custom server is configurable). ModeIranDirect overrides it with
	// the Iran DNS profile unless DNSMode is "system".
	DNSMode string
	// RuleSetDir holds the Iran rule-set seed files
	// (geoip-ir.srs/geosite-ir.srs) referenced as initial_path in
	// ModeIranDirect. The daemon/mobile engine passes its data dir's
	// rule-sets directory and seeds it (rulesets.Ensure); without a
	// seed the core fetches the rule-sets via the proxy at startup,
	// and a failed fetch with no seed is fatal — so production
	// callers must set this. Empty omits initial_path (tests).
	RuleSetDir string
}

// DefaultOptions returns standard desktop options.
func DefaultOptions() Options {
	return Options{MixedPort: 10808, Mode: ModeGlobal, LogLevel: "info"}
}

// validateSplitMode rejects split configurations that would silently
// invert the user's intent: "only" with an empty app list (nothing
// would be proxied if honored literally, and everything was proxied
// when the empty list fell through to the global final) and unknown
// mode strings (previously rendered as global-proxied silently).
func validateSplitMode(mode string, appCount int) error {
	switch mode {
	case "", "off", "bypass":
		return nil
	case "only":
		if appCount == 0 {
			return fmt.Errorf("configgen: split tunneling \"only\" mode needs at least one app (empty list would proxy everything)")
		}
		return nil
	default:
		return fmt.Errorf("configgen: unknown split mode %q", mode)
	}
}

// validateDNSMode rejects unknown DNS postures instead of silently
// rendering the proxy-aware default for a typo'd value.
func validateDNSMode(mode string) error {
	switch mode {
	case "", "system", "custom", "proxy-aware":
		return nil
	default:
		return fmt.Errorf("configgen: unknown dns mode %q", mode)
	}
}

// Generate renders a complete sing-box config for one active server.
func Generate(s *servers.Server, opts Options) ([]byte, error) {
	if err := validateSplitMode(opts.SplitMode, len(cleanSplitApps(opts.SplitApps))); err != nil {
		return nil, err
	}
	if err := validateDNSMode(opts.DNSMode); err != nil {
		return nil, err
	}
	outbound, err := outboundFor(s, "proxy")
	if err != nil {
		return nil, err
	}
	cfg := baseConfig(opts)
	cfg["outbounds"] = append([]any{outbound}, systemOutbounds()...)
	cfg["route"] = routeConfig(opts.Mode, "proxy", opts.SplitMode, opts.SplitApps, opts.RuleSetDir, opts.DNSMode)
	return json.MarshalIndent(cfg, "", "  ")
}

// Group selection tags. The selector named ProxyTag is the routing
// target; ProxyAutoTag is the core-native urltest group (Hiddify/v2rayN
// parity: auto-pick inside the core, manual override via selector).
const (
	ProxyTag     = "proxy"
	ProxyAutoTag = "proxy-auto"
)

// GenerateGroup renders a multi-server config with core-native auto
// selection: one outbound per server, a urltest group over all of them,
// and a selector whose default is the urltest group (AUTO) unless
// defaultTag names a specific server outbound (manual mode).
func GenerateGroup(list []*servers.Server, defaultTag string, opts Options) ([]byte, error) {
	if err := validateSplitMode(opts.SplitMode, len(cleanSplitApps(opts.SplitApps))); err != nil {
		return nil, err
	}
	if err := validateDNSMode(opts.DNSMode); err != nil {
		return nil, err
	}
	if len(list) == 0 {
		return nil, fmt.Errorf("no servers for group config")
	}
	var outbounds []any
	var tags []string
	tagOf := map[string]string{}
	// Skip servers this core build cannot render (unsupported
	// protocol/transport, invalid Reality/SS/VLESS combo) instead of
	// failing the whole AUTO group on the first bad record — one
	// corrupt subscription entry must not brick every connect.
	// Tags stay positional (proxy-<list index>) so daemon clash
	// tag mapping by candidate index remains truthful; a skipped
	// index is simply absent from urltest/selector. Fails only when
	// NOTHING rendered.
	var firstErr error
	for i, s := range list {
		tag := fmt.Sprintf("proxy-%d", i)
		ob, err := outboundFor(s, tag)
		if err != nil {
			if firstErr == nil {
				firstErr = fmt.Errorf("server %q: %w", s.DisplayName(), err)
			}
			continue
		}
		outbounds = append(outbounds, ob)
		tags = append(tags, tag)
		tagOf[s.ID] = tag
	}
	if len(tags) == 0 {
		return nil, fmt.Errorf("no usable servers for group config: %w", firstErr)
	}
	urltest := map[string]any{
		"type":                        "urltest",
		"tag":                         ProxyAutoTag,
		"outbounds":                   tags,
		"url":                         firstNonEmpty(opts.URLTestURL, "https://www.gstatic.com/generate_204"),
		"interrupt_exist_connections": false,
		// Tolerance is a millisecond number (uint16): the challenger must
		// beat the incumbent by this margin to take over — anti-flap.
		// 50ms (sing-box's own default territory): 1000ms meant a
		// challenger almost never won, so AUTO effectively never
		// switched away from a degraded incumbent.
		"tolerance": 50,
	}
	if opts.URLTestInterval > 0 {
		urltest["interval"] = opts.URLTestInterval.String()
	}
	selectorList := append([]any{ProxyAutoTag}, toAny(tags)...)
	selector := map[string]any{
		"type":                        "selector",
		"tag":                         ProxyTag,
		"outbounds":                   selectorList,
		"interrupt_exist_connections": false,
	}
	if tag, ok := tagOf[defaultTag]; ok {
		selector["default"] = tag
	} else {
		selector["default"] = ProxyAutoTag
	}
	outbounds = append(outbounds, urltest, selector)
	outbounds = append(outbounds, systemOutbounds()...)
	cfg := baseConfig(opts)
	cfg["outbounds"] = outbounds
	cfg["route"] = routeConfig(opts.Mode, ProxyTag, opts.SplitMode, opts.SplitApps, opts.RuleSetDir, opts.DNSMode)
	return json.MarshalIndent(cfg, "", "  ")
}

func toAny(in []string) []any {
	out := make([]any, 0, len(in))
	for _, s := range in {
		out = append(out, s)
	}
	return out
}

func systemOutbounds() []any {
	// NOTE: the "dns" outbound type was removed in sing-box 1.13;
	// DNS interception uses the hijack-dns rule action instead.
	return []any{
		map[string]any{"type": "direct", "tag": "direct"},
		map[string]any{"type": "block", "tag": "block"},
	}
}

func baseConfig(opts Options) map[string]any {
	cfg := map[string]any{
		"log":      map[string]any{"level": firstNonEmpty(opts.LogLevel, "info")},
		"dns":      dnsConfigFor(opts.Mode, opts.DNSMode),
		"inbounds": inbounds(opts),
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

// ssMethods is the sing-box shadowsocks method allowlist: anything
// else renders a config the core rejects at startup.
var ssMethods = map[string]bool{
	"none": true, "aes-128-gcm": true, "aes-192-gcm": true, "aes-256-gcm": true,
	"aes-128-ctr": true, "aes-192-ctr": true, "aes-256-ctr": true,
	"aes-128-cfb": true, "aes-192-cfb": true, "aes-256-cfb": true,
	"chacha20-ietf-poly1305": true, "xchacha20-ietf-poly1305": true,
	"2022-blake3-aes-128-gcm": true, "2022-blake3-aes-256-gcm": true,
	"2022-blake3-chacha20-poly1305": true,
}

// vlessFlows is the sing-box VLESS flow allowlist ("" = no flow).
var vlessFlows = map[string]bool{
	"": true, "xtls-rprx-vision": true, "xtls-rprx-vision-udp443": true,
}

// validateOutboundCombo rejects protocol/security/transport
// combinations that structural Validate accepts but sing-box would
// reject (or silently mis-handle) at startup: Reality without a
// public key (or with a malformed short ID), unknown SS methods,
// unknown VLESS flows. Called by outboundFor — the single choke
// point every rendered outbound passes through.
func validateOutboundCombo(s *servers.Server) error {
	if s.Security == servers.SecurityReality {
		if s.PublicKey == "" {
			return fmt.Errorf("reality security needs a public key (pbk)")
		}
		if s.ShortID != "" {
			if len(s.ShortID) > 16 {
				return fmt.Errorf("reality short_id %q too long (max 16 hex chars)", s.ShortID)
			}
			for _, r := range s.ShortID {
				if !(r >= '0' && r <= '9' || r >= 'a' && r <= 'f' || r >= 'A' && r <= 'F') {
					return fmt.Errorf("reality short_id %q is not hex", s.ShortID)
				}
			}
		}
	}
	switch s.Protocol {
	case servers.ProtocolShadowsocks:
		if !ssMethods[s.Method] {
			return fmt.Errorf("shadowsocks method %q not supported", s.Method)
		}
	case servers.ProtocolVLESS:
		if !vlessFlows[s.Flow] {
			return fmt.Errorf("vless flow %q not supported", s.Flow)
		}
	}
	return nil
}

func outboundFor(s *servers.Server, tag string) (map[string]any, error) {
	if err := s.Validate(); err != nil {
		return nil, err
	}
	if err := validateOutboundCombo(s); err != nil {
		return nil, err
	}
	base := map[string]any{
		"tag":         tag,
		"server":      s.Address,
		"server_port": s.Port,
	}
	switch s.Protocol {
	case servers.ProtocolVLESS:
		if s.UUID == "" {
			return nil, fmt.Errorf("vless needs a uuid")
		}
		base["type"] = "vless"
		base["uuid"] = s.UUID
		if s.Flow != "" {
			base["flow"] = s.Flow
		}
		base["packet_encoding"] = "xudp"
	case servers.ProtocolVMess:
		if s.UUID == "" {
			return nil, fmt.Errorf("vmess needs a uuid")
		}
		base["type"] = "vmess"
		base["uuid"] = s.UUID
		base["security"] = "auto"
		base["packet_encoding"] = "xudp"
	case servers.ProtocolTrojan:
		if s.Password == "" {
			return nil, fmt.Errorf("trojan needs a password")
		}
		base["type"] = "trojan"
		base["password"] = s.Password
	case servers.ProtocolShadowsocks:
		if s.Method == "" || s.Password == "" {
			return nil, fmt.Errorf("shadowsocks needs method and password")
		}
		base["type"] = "shadowsocks"
		base["method"] = s.Method
		base["password"] = s.Password
	default:
		return nil, fmt.Errorf("config generation for %q not implemented yet", s.Protocol)
	}
	if tls, ok := tlsConfig(s); ok {
		base["tls"] = tls
	}
	tr, err := transportConfig(s)
	if err != nil {
		return nil, err
	}
	if tr != nil {
		base["transport"] = tr
	}
	return base, nil
}

// tlsConfig builds the sing-box TLS object. Reality is TLS + reality block.
func tlsConfig(s *servers.Server) (map[string]any, bool) {
	if s.Security != servers.SecurityTLS && s.Security != servers.SecurityReality {
		return nil, false
	}
	t := map[string]any{
		"enabled":     true,
		"server_name": firstNonEmpty(s.SNI, s.Address),
	}
	if s.ALPN != "" {
		// Share links carry ALPN as one comma-joined value
		// ("h2,http/1.1"); sing-box wants one list entry per protocol.
		// Emitting the raw string made a single bogus ALPN value.
		var alpn []string
		for _, p := range strings.Split(s.ALPN, ",") {
			if p = strings.TrimSpace(p); p != "" {
				alpn = append(alpn, p)
			}
		}
		if len(alpn) > 0 {
			t["alpn"] = alpn
		}
	}
	if s.Fingerprint != "" {
		t["utls"] = map[string]any{"enabled": true, "fingerprint": s.Fingerprint}
	}
	if s.Security == servers.SecurityReality {
		t["reality"] = map[string]any{
			"enabled":    true,
			"public_key": s.PublicKey,
			"short_id":   s.ShortID,
		}
	}
	return t, true
}

// transportConfig builds the sing-box transport object (nil for plain TCP).
// http and h2 are the same sing-box "http" transport; both carry the
// Host when the link provided one (h2 previously dropped it). quic is
// accepted by server validation (share links use it) but sing-box has
// no quic transport for these outbounds — fail loudly instead of
// silently rendering plain TCP against a QUIC endpoint.
func transportConfig(s *servers.Server) (map[string]any, error) {
	switch s.Transport {
	case "", servers.TransportTCP:
		return nil, nil
	case servers.TransportWS:
		t := map[string]any{"type": "ws", "path": firstNonEmpty(s.Path, "/")}
		if s.Host != "" {
			t["headers"] = map[string]any{"Host": s.Host}
		}
		return t, nil
	case servers.TransportGRPC:
		return map[string]any{
			"type":         "grpc",
			"service_name": firstNonEmpty(s.ServiceName, "grpc"),
		}, nil
	case servers.TransportH2, servers.TransportHTTP:
		t := map[string]any{"type": "http", "path": firstNonEmpty(s.Path, "/")}
		if s.Host != "" {
			t["host"] = []string{s.Host}
		}
		return t, nil
	case servers.TransportQUIC:
		return nil, fmt.Errorf("configgen: quic transport is not supported for %s outbounds (server %q)", s.Protocol, s.Address)
	default:
		return nil, fmt.Errorf("configgen: unsupported transport %q", s.Transport)
	}
}

func inbounds(opts Options) []any {
	var in []any
	if opts.MixedPort > 0 {
		listen := "127.0.0.1"
		if opts.AllowLan {
			listen = "0.0.0.0"
		}
		in = append(in, map[string]any{
			"type": "mixed", "tag": "mixed-in",
			"listen": listen, "listen_port": opts.MixedPort,
		})
	}
	if opts.TunEnabled {
		mtu := opts.MTU
		if mtu <= 0 {
			mtu = 1500
		}
		// Defense in depth (mirrors androidInbounds): never render an
		// out-of-range MTU verbatim, even if a caller bypassed
		// settings.ValidateMTU. Bounds match settings.MinMTU/MaxMTU
		// (1280-9000); literals keep configgen free of a settings import.
		if mtu < 1280 {
			mtu = 1280
		}
		if mtu > 9000 {
			mtu = 9000
		}
		tun := map[string]any{
			"type": "tun", "tag": "tun-in",
			"interface_name": "connective0",
			"mtu":            mtu,
			"auto_route":     true,
			"strict_route":   true,
			"stack":          "system",
			"address":        []string{"172.19.0.1/30", "fdfe:dcba:9876::1/126"},
		}
		if len(opts.ExcludeAddrs) > 0 {
			tun["route_exclude_address"] = opts.ExcludeAddrs
		}
		in = append(in, tun)
	}
	return in
}

// dnsConfigFor renders the DNS section for a routing mode + DNS
// posture. Iran Direct bundles its own DNS profile (Iranian names via
// Shecan, everything else via Cloudflare DoH through the proxy — the
// DNS half of docs/IRAN_DIRECT.md) unless the user explicitly picked
// "system" DNS, which always wins.
func dnsConfigFor(routeMode Mode, dnsMode string) map[string]any {
	if routeMode == ModeIranDirect && dnsMode != "system" {
		return dnsConfigIran()
	}
	return dnsConfig(dnsMode)
}

// dnsConfigIran is the Iran Direct DNS profile:
//
//   - geosite-ir names resolve via Shecan (178.22.122.100, direct —
//     it is an Iranian resolver and answers with Iranian CDN IPs);
//   - everything else resolves via Cloudflare DoH detoured through
//     the proxy (anti-leak, uncensored);
//   - local-dns (OS resolver) stays as bootstrap/default resolver:
//     sing-box uses it to resolve the DoH hostname and outbound
//     server names before the tunnel exists. The v2rayN guide pins a
//     router IP here; the OS resolver already points at the router
//     on a normal LAN, and a hardcoded 192.168.1.1 would be wrong on
//     any other network.
//
// evaluatedPairRules renders one corroborated primary/backup DNS
// failover (sing-box evaluate/respond, verified against 1.14.1):
//
//  1. evaluate the primary (bounded timeout);
//  2. respond with it ONLY on NOERROR carrying at least one address
//     (ip_accept_any) — an empty NOERROR is the classic poison/NODATA
//     spoof and must not win over the backup;
//  3. otherwise evaluate the backup and respond with ITS NOERROR
//     (including a legitimately empty NODATA both sides agree on);
//  4. NXDOMAIN is answered only from the backup (step 3 also covers
//     a spoofed primary NXDOMAIN: the backup's real answer wins).
//
// Anything else (timeout/SERVFAIL/REFUSED from both) falls off the
// end to the section `final`. cond (e.g. a rule_set gate) is merged
// into both evaluate rules so gated pairs never fire out of class.
func evaluatedPairRules(cond map[string]any, primary, backup, ptag, btag string) []any {
	ev := func(server, tag string) map[string]any {
		m := map[string]any{}
		for k, v := range cond {
			m[k] = v
		}
		m["action"] = "evaluate"
		m["server"] = server
		m["tag"] = tag
		m["timeout"] = "3s"
		return m
	}
	return []any{
		ev(primary, ptag),
		map[string]any{"match_response": ptag, "response_rcode": "NOERROR", "ip_accept_any": true, "action": "respond"},
		ev(backup, btag),
		map[string]any{"match_response": btag, "response_rcode": "NOERROR", "action": "respond"},
		map[string]any{"match_response": btag, "response_rcode": "NXDOMAIN", "action": "respond"},
	}
}

// bootstrapServer is the pinned bootstrap resolver: DoH hostnames and
// outbound server names resolve through it (route.default_domain_resolver),
// never through the ambient system/local resolver, whose answers may
// be poisoned, captive, or pointed into the tunnel itself. It is a
// plain direct UDP resolver by design — it only ever resolves
// infrastructure names (DoH providers, proxy endpoints), and only
// pre-/out-of-tunnel; user lookups go through the detoured DoH pair.
func bootstrapServer() map[string]any {
	return map[string]any{"tag": "bootstrap-dns", "type": "udp", "server": "1.1.1.1"}
}

func dnsConfigIran() map[string]any {
	irCond := map[string]any{"rule_set": []string{rulesets.GeoSiteIRTag}}
	rules := []any{
		map[string]any{"clash_mode": "direct", "server": "local-dns"},
	}
	rules = append(rules, evaluatedPairRules(irCond, "iran-dns", "iran-dns-2", "iran-primary", "iran-backup")...)
	rules = append(rules, evaluatedPairRules(nil, "remote-dns", "remote-dns-2", "remote-primary", "remote-backup")...)
	return map[string]any{
		"servers": []any{
			map[string]any{"tag": "iran-dns", "type": "udp", "server": "178.22.122.100"},
			map[string]any{"tag": "iran-dns-2", "type": "udp", "server": "185.51.200.2"},
			map[string]any{"tag": "remote-dns", "type": "https", "server": "1.1.1.1", "path": "/dns-query", "detour": ProxyTag},
			map[string]any{"tag": "remote-dns-2", "type": "https", "server": "8.8.8.8", "path": "/dns-query", "detour": ProxyTag},
			bootstrapServer(),
			map[string]any{"tag": "local-dns", "type": "local"},
		},
		// Corroborated failover (see evaluatedPairRules): primary
		// answers are trusted only with addresses attached, NXDOMAIN
		// only when the backup agrees, and neither pair ever falls
		// back to local-dns — that would leak lookups.
		"rules":   rules,
		"final":   "remote-dns-2",
		"timeout": "5s",
	}
}

// dnsConfig renders the DNS section for the requested mode. New-style
// server objects (sing-box >= 1.12; legacy string addresses were
// removed in 1.14 — verified by `sing-box check`).
//
//	proxy-aware/custom: DoH (443) detoured through the proxy so
//	lookups neither leak plaintext to the LAN nor bypass the tunnel.
//	DoH, not DoT: many proxy exits block/filter outbound 853 while
//	443 stays open, which made a healthy tunnel look dead.
//	system: no tunnel DNS at all — hijacked queries go to the OS
//	resolver directly (user asked for system DNS behavior).
func dnsConfig(mode string) map[string]any {
	if mode == "system" {
		return map[string]any{
			"servers": []any{
				map[string]any{"tag": "local-dns", "type": "local"},
			},
			"rules": []any{},
			"final": "local-dns",
		}
	}
	return map[string]any{
		"servers": []any{
			map[string]any{"tag": "proxy-dns", "type": "https", "server": "1.1.1.1", "path": "/dns-query", "detour": "proxy"},
			map[string]any{"tag": "proxy-dns-2", "type": "https", "server": "8.8.8.8", "path": "/dns-query", "detour": "proxy"},
			bootstrapServer(),
			// No detour on local-dns: sing-box 1.14 rejects a detour
			// to a direct outbound ("detour to an empty direct
			// outbound makes no sense"), which broke EVERY hostname
			// lookup — including resolving the VPN server itself —
			// on bare-metal Windows (masked in lab tests by
			// IP-literal servers). Type local already means the OS
			// resolver directly.
			map[string]any{"tag": "local-dns", "type": "local"},
		},
		// Same corroborated evaluate/respond failover as the Iran
		// profile (see evaluatedPairRules): empty/spoofed primary
		// answers never win, NXDOMAIN needs backup agreement. Both
		// detour via the proxy, so the backup cannot leak to the
		// LAN/carrier resolver.
		"rules": append([]any{
			map[string]any{"clash_mode": "direct", "server": "local-dns"},
		}, evaluatedPairRules(nil, "proxy-dns", "proxy-dns-2", "proxy-primary", "proxy-backup")...),
		"final":   "proxy-dns-2",
		"timeout": "5s",
	}
}

// iranRuleSets renders the remote rule-set definitions for ModeIranDirect.
// Downloads detour via the proxy outbound (http_client.detour — the
// sing-box 1.14 replacement for the deprecated download_detour field,
// verified by `sing-box check` on 1.14.1) so the fetch works even
// where github raw is filtered direct. initial_path seeds the set
// from <RuleSetDir> when present: with a seed, a failed update fetch
// is a non-fatal error and the seed carries the session; without one
// the startup fetch is fatal, which is why production callers seed
// the directory first (rulesets.Ensure).
func iranRuleSets(proxyTag string, ruleSetDir string) []any {
	var out []any
	for _, s := range rulesets.IranSources {
		rs := map[string]any{
			"tag":             s.Tag,
			"type":            "remote",
			"format":          "binary",
			"url":             s.URL,
			"update_interval": "24h",
			"http_client":     map[string]any{"detour": proxyTag},
		}
		if ruleSetDir != "" {
			// Gate on structural validity: a corrupt/truncated seed
			// fails sing-box decoding at startup and bricks the
			// connect; without a valid seed the core's own
			// via-proxy fetch is the fallback (non-fatal).
			if p := rulesets.Path(ruleSetDir, s); rulesets.ValidSeedFile(p) {
				rs["initial_path"] = p
			}
		}
		out = append(out, rs)
	}
	return out
}

// defaultDomainResolver names the bootstrap resolver for
// infrastructure-name resolution (proxy endpoints, DoH hostnames):
// the pinned bootstrap-dns in every mode except explicit system DNS,
// where the OS resolver (local-dns) is precisely what the user asked
// for — and the only DNS server that mode renders.
func defaultDomainResolver(dnsMode string) string {
	if dnsMode == "system" {
		return "local-dns"
	}
	return "bootstrap-dns"
}

func routeConfig(mode Mode, final string, splitMode string, splitApps []string, ruleSetDir string, dnsMode string) map[string]any {
	apps := cleanSplitApps(splitApps)
	rules := []any{}
	// The proxy outbound tag, kept before split-"only" flips final to
	// direct: rule-set downloads must detour via the proxy even then.
	proxyTag := final
	if proxyTag == "" {
		proxyTag = "proxy"
	}
	// Global hijack: every app's DNS goes to the DNS module (whose own
	// rules pick proxy-dns/local-dns). Split "only" mode replaces it
	// with a process-scoped hijack below so non-listed apps' DNS
	// follows their (direct) traffic instead of being forced through
	// the tunnel resolver.
	globalHijack := true
	// Per-app split rules win over everything below: a bypassed app's
	// traffic (including its DNS) must not hit the proxy intercepts.
	switch splitMode {
	case "bypass":
		if len(apps) > 0 {
			rules = append(rules, map[string]any{
				"process_name": apps,
				"action":       "route",
				"outbound":     "direct",
			})
		}
	case "only":
		if len(apps) > 0 {
			if final == "" {
				final = "proxy"
			}
			// Sniff must precede the protocol:dns matcher.
			rules = append(rules, map[string]any{"action": "sniff"})
			// Listed apps: hijack their DNS (to the DNS module) BEFORE
			// the process route rule, otherwise the route rule catches
			// the query first and it would ride the tunnel raw.
			rules = append(rules, map[string]any{
				"process_name": apps,
				"protocol":     "dns",
				"action":       "hijack-dns",
			})
			rules = append(rules, map[string]any{
				"process_name": apps,
				"action":       "route",
				"outbound":     final,
			})
			// Default flips: everything NOT listed (traffic and DNS)
			// goes direct — no global hijack to drag it into the
			// tunnel resolver.
			final = "direct"
			globalHijack = false
		}
	}
	if globalHijack {
		rules = append(rules,
			map[string]any{"action": "sniff"},
			map[string]any{"protocol": "dns", "action": "hijack-dns"},
		)
	}
	// Iran Direct: Iranian destinations bypass the proxy (the v2rayN
	// guide's Iran ips / Iran domains rules). After sniff so domain
	// matching works on TUN traffic, after the split rules so
	// per-app choices still win, before the mode rule/final. The
	// geoip rule also catches Iran-IP traffic whose name never
	// reaches a rule (hardcoded IPs, app-resolved DNS).
	if mode == ModeIranDirect {
		rules = append(rules,
			// Shecan resolvers must go direct explicitly, not only
			// when the geoip-ir set happens to contain them.
			map[string]any{"ip_cidr": []string{"178.22.122.100/32", "185.51.200.2/32"}, "action": "route", "outbound": "direct"},
			map[string]any{"rule_set": []string{rulesets.GeoIPIRTag}, "action": "route", "outbound": "direct"},
			map[string]any{"rule_set": []string{rulesets.GeoSiteIRTag}, "action": "route", "outbound": "direct"},
		)
	}
	// Mode decides what happens to LAN/private traffic. Rules mode is
	// the safe default posture (private stays direct); Global means
	// "proxy everything" — the user asked for it — so private/LAN is
	// proxied too, except the address classes no tunnel can carry
	// (loopback and link-local must never leave the host). Iran
	// Direct keeps the Rules posture for private traffic.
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
		route["rule_set"] = iranRuleSets(proxyTag, ruleSetDir)
	}
	return route
}

// cleanSplitApps normalizes process names for the core: trimmed,
// non-empty, capped (defense in depth — settings already normalizes).
// On Windows the stored canonical IDs are extension-less (the apps
// picker strips .exe), but sing-box's Windows process matcher
// compares against image names like "firefox.exe" — emit the .exe
// form there or per-app rules silently never match on Windows.
func cleanSplitApps(in []string) []string {
	out := make([]string, 0, len(in))
	for _, s := range in {
		if s = strings.TrimSpace(s); s == "" {
			continue
		}
		if runtime.GOOS == "windows" && !strings.HasSuffix(strings.ToLower(s), ".exe") {
			s += ".exe"
		}
		out = append(out, s)
		if len(out) >= 200 {
			break
		}
	}
	return out
}

func firstNonEmpty(vals ...string) string {
	for _, v := range vals {
		if v != "" {
			return v
		}
	}
	return ""
}
