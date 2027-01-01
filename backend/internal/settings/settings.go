// Package settings owns Connective's organized configuration with
// progressive disclosure: a small set of safe basics plus namespaced
// advanced sections. Unknown JSON keys are ignored on load so older
// versions forward-tolerate newer documents.
package settings

import (
	"fmt"

	"connective/backend/internal/apps"
)

// Settings is the full application configuration.
type Settings struct {
	Advanced
	AutoConnect bool   `json:"autoConnect"`
	RoutingMode string `json:"routingMode"`
	DNSMode     string `json:"dnsMode"`
	TunEnabled  bool   `json:"tunEnabled"`
	KillSwitch  bool   `json:"killSwitch"`
	// AllowLan binds the mixed SOCKS5/HTTP inbound on 0.0.0.0
	// instead of 127.0.0.1 (devices on the LAN can then use this
	// machine's local proxy). Off by default.
	AllowLan  bool `json:"allowLan"`
	MixedPort int  `json:"mixedPort"`
	// AutoSyncSubs periodically refreshes due subscriptions
	// (per-subscription interval, default 24h). Distinct from the
	// app-update auto-check (UpdateAutoCheck).
	AutoSyncSubs  bool   `json:"autoSyncSubs"`
	TestTimeoutMs int    `json:"testTimeoutMs"`
	UpdateOnStart bool   `json:"updateOnStart"`
	Theme         string `json:"theme"`
	LogRetention  string `json:"logRetention,omitempty"`

	// Phase 2: values adopted from reference verification
	// (docs/PHASE2_VERIFICATION.md).
	ConnectionTestURL string `json:"connectionTestUrl"` // health probe fetched through the proxy
	ClashAPIPort      int    `json:"clashApiPort"`      // sing-box experimental clash-api controller
	CorePath          string `json:"corePath"`          // sing-box binary; empty = PATH lookup
	HelperPath        string `json:"helperPath"`        // connective-helper; empty = next to daemon
	MTU               int    `json:"mtu"`
	TestConcurrency   int    `json:"testConcurrency"`
	// HealthIntervalSec is the active-path probe cadence (default 30).
	HealthIntervalSec int `json:"healthIntervalSec"`
	// UpdateChannel selects the update stream (stable/beta/dev).
	UpdateChannel string `json:"updateChannel"`
	// UpdateAutoCheck enables the periodic background update check.
	UpdateAutoCheck bool `json:"updateAutoCheck"`

	// Split-tunnel (per-app routing). SplitMode is one of "off"
	// (everything via VPN), "bypass" (listed apps go direct), or "only"
	// (only listed apps use the VPN). SplitApps holds normalized
	// executable basenames (see internal/apps); applied on next connect.
	SplitMode     string     `json:"splitMode"`
	SplitApps     []string   `json:"splitApps"`
	DomainRules   []string   `json:"domainRules"`
	PerAppServers bool       `json:"perAppServers"`
	AppRoutes     []AppRoute `json:"appRoutes"`
}

type AppRoute struct {
	App      string `json:"app"`
	ServerID string `json:"serverId"`
}

func (s Settings) CheckAppRoutes() error {
	if len(s.AppRoutes) > 32 {
		return fmt.Errorf("use at most 32 per-app servers")
	}
	if !s.PerAppServers {
		return nil
	}
	if !s.TunEnabled || s.KillSwitch || s.SplitMode == SplitOnly {
		return fmt.Errorf("per-app servers require TUN, kill switch off and split mode off or bypass")
	}
	seen := map[string]bool{}
	if s.SplitMode == SplitBypass {
		for _, app := range s.SplitApps {
			seen[apps.NormalizeAppID(app)] = true
		}
	}
	for _, r := range s.AppRoutes {
		app := apps.NormalizeAppID(r.App)
		if app == "" || seen[app] || r.ServerID == "" || len(r.ServerID) > 256 {
			return fmt.Errorf("choose a valid app and server; remove duplicate or bypassed apps")
		}
		seen[app] = true
	}
	return nil
}

// Split tunnel modes.
const (
	SplitOff    = "off"
	SplitBypass = "bypass"
	SplitOnly   = "only"
)

// Routing modes. "iran-direct" is the Iran split-tunnel preset
// (docs/IRAN_DIRECT.md): Iranian IPs/domains go direct, everything
// else through the proxy, with Shecan DNS for Iranian names and
// Cloudflare DoH (via proxy) for the rest.
const (
	RoutingGlobal     = "global"
	RoutingRules      = "rules"
	RoutingIranDirect = "iran-direct"
)

// MTU bounds enforced by the daemon. The TUN accepts 1280 (the IPv6
// minimum) through 9000; anything outside this range is rejected instead
// of silently normalized so a value like 1500000 can never reach the
// tunnel config. The default is 1500, not 9000: most physical paths
// (Ethernet/Wi-Fi/cellular) cap at 1500, and a 9000-byte TUN MTU over
// them silently black-holes large packets where ICMP fragmentation
// needed is filtered. 1500 is safe everywhere; jumbo remains opt-in.
const (
	MinMTU     = 1280
	MaxMTU     = 9000
	DefaultMTU = 1500
)

// MaxSplitApps caps the per-app list so a hostile document cannot bloat
// the generated core config.
const MaxSplitApps = 200

// Defaults returns first-run settings: manual server selection (the
// user picks a server; there is no AUTO/best-server mode), global
// routing, proxy-aware DNS, TUN on (Linux primary target).
func Defaults() Settings {
	return Settings{
		RoutingMode:   "global",
		DNSMode:       "proxy-aware",
		TunEnabled:    true,
		MixedPort:     10808,
		TestTimeoutMs: 5000,
		UpdateOnStart: true,
		Theme:         "dark",

		ConnectionTestURL: "http://connectivitycheck.gstatic.com/generate_204",
		ClashAPIPort:      16756,
		MTU:               DefaultMTU,
		TestConcurrency:   5,
		HealthIntervalSec: 30,
		UpdateChannel:     "stable",
		UpdateAutoCheck:   true,
		AutoSyncSubs:      true,
		SplitMode:         SplitOff,
		SplitApps:         []string{},
	}
}

// Conflict reports settings combinations the daemon must reject instead
// of silently normalizing: a kill switch blocks all non-tunnel egress,
// so split-tunneled (direct) apps could never reach the network — and
// Iran Direct, whose Iranian destinations leave via the core's direct
// outbound, would be rejected by the same firewall rules. The
// settings.update handler checks this BEFORE Validate (which resolves
// legacy combinations on load).
func (s Settings) Conflict() error {
	if err := s.CheckAppRoutes(); err != nil {
		return err
	}
	if err := s.CheckAdvanced(); err != nil {
		return err
	}
	if err := s.checkDomains(); err != nil {
		return err
	}
	// Split "only" with an empty list is the exact opposite of its
	// meaning in the core config (empty include_package captures
	// EVERYTHING) and configgen refuses it — reject it namedly on
	// every update path instead of letting Validate silently
	// downgrade the mode the user just picked (first-pick-doesn't-
	// stick bug). Load-time Validate still heals legacy documents.
	if s.SplitMode == SplitOnly && len(s.SplitApps) == 0 {
		return fmt.Errorf("split \"only\" mode needs at least one app; pick an app first or choose another mode")
	}
	// Split tunneling without TUN cannot be enforced anywhere:
	// process rules only see traffic entering the core, and in
	// proxy-only mode unlisted/non-proxied apps egress direct while
	// the UI claims per-app control. Reject namedly instead of the
	// old log-and-render-anyway path. (Android always tunnels when
	// connected, and its UI never clears TunEnabled.)
	if s.SplitMode != "" && s.SplitMode != SplitOff && !s.TunEnabled {
		return fmt.Errorf("split tunneling requires TUN mode; enable TUN or turn split tunneling off")
	}
	// Split "only" + Iran Direct silently voided each other: the
	// per-app process rule ran first and routed listed apps via the
	// proxy even to Iranian destinations (Iran rules unreachable),
	// while mobile applied Iran rules inside the TUN to included
	// apps — same settings, opposite behavior per platform. Reject
	// the pair namedly (like the kill-switch conflicts below) so the
	// user picks a coherent combination; bypass+Iran still composes.
	if s.SplitMode == SplitOnly && s.RoutingMode == RoutingIranDirect {
		return fmt.Errorf("split \"only\" mode conflicts with Iran Direct (listed apps would bypass the Iran rules); choose split bypass/off or another routing mode")
	}
	if s.KillSwitch && s.SplitMode != "" && s.SplitMode != SplitOff {
		return fmt.Errorf("kill switch blocks non-tunnel egress and conflicts with split tunneling; turn off split tunneling or the kill switch first")
	}
	if s.KillSwitch && s.RoutingMode == RoutingIranDirect {
		return fmt.Errorf("kill switch blocks non-tunnel egress and conflicts with Iran Direct (Iranian traffic intentionally bypasses the tunnel); turn off Iran Direct or the kill switch first")
	}
	return nil
}

// ValidateMTU rejects an out-of-range interface MTU. Update paths call this
// before persisting; Validate still repairs legacy documents on load.
func (s Settings) ValidateMTU() error {
	if s.MTU < MinMTU || s.MTU > MaxMTU {
		return fmt.Errorf("MTU %d out of range: must be %d-%d", s.MTU, MinMTU, MaxMTU)
	}
	return nil
}

// Validate fixes out-of-range values in place.
func (s *Settings) Validate() {
	s.validateAdvanced()
	if s.checkDomains() != nil {
		s.DomainRules = nil
	}
	if s.MixedPort < 0 || s.MixedPort > 65535 {
		s.MixedPort = 10808
	}
	if s.TestTimeoutMs < 500 || s.TestTimeoutMs > 60000 {
		s.TestTimeoutMs = 5000
	}
	switch s.RoutingMode {
	case RoutingGlobal, RoutingRules, RoutingIranDirect:
	default:
		s.RoutingMode = RoutingGlobal
	}
	switch s.DNSMode {
	case "system", "custom", "proxy-aware":
	default:
		s.DNSMode = "proxy-aware"
	}
	if s.ConnectionTestURL == "" {
		// Dual-stack 204 endpoint: reachable from IPv4-only and
		// IPv6-capable networks alike (captive.apple.com is
		// IPv6-only in some regions and misdiagnoses v4 hosts).
		s.ConnectionTestURL = "http://connectivitycheck.gstatic.com/generate_204"
	}
	if s.ClashAPIPort < 0 || s.ClashAPIPort > 65535 {
		s.ClashAPIPort = 16756
	}
	if s.MTU < MinMTU || s.MTU > MaxMTU {
		s.MTU = DefaultMTU
	}
	if s.TestConcurrency < 1 || s.TestConcurrency > 50 {
		s.TestConcurrency = 5
	}
	if s.HealthIntervalSec < 5 || s.HealthIntervalSec > 600 {
		s.HealthIntervalSec = 30
	}
	switch s.UpdateChannel {
	case "stable", "beta", "dev":
	default:
		s.UpdateChannel = "stable"
	}
	switch s.SplitMode {
	case SplitOff, SplitBypass, SplitOnly:
	default:
		s.SplitMode = SplitOff
	}
	// Auto-resolve legacy/foreign combinations (e.g. an older document
	// written before the conflict existed): split tunneling and Iran
	// Direct lose, the kill switch is the stronger guarantee.
	if s.KillSwitch && s.SplitMode != SplitOff {
		s.SplitMode = SplitOff
	}
	if s.KillSwitch && s.RoutingMode == RoutingIranDirect {
		s.RoutingMode = RoutingGlobal
	}
	// Legacy only+iran documents heal to Global (split list kept):
	// the pair is rejected on update (Conflict), so a persisted
	// pre-rejection combination must not render either semantics.
	if s.SplitMode == SplitOnly && s.RoutingMode == RoutingIranDirect {
		s.RoutingMode = RoutingGlobal
	}
	// Legacy split-without-TUN documents heal to off (Conflict
	// rejects the pair on update; rendering it claimed per-app
	// control that proxy-only mode cannot enforce).
	if s.SplitMode != SplitOff && !s.TunEnabled {
		s.SplitMode = SplitOff
	}
	s.SplitApps = apps.NormalizeList(s.SplitApps, MaxSplitApps)
	// Heal legacy only+empty: it can never connect (configgen refuses
	// it), so downgrade to off instead of bricking every connect.
	if s.SplitMode == SplitOnly && len(s.SplitApps) == 0 {
		s.SplitMode = SplitOff
	}
}
