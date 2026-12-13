// Package mobile is Connective's Android library boundary.
//
// Desktop runs connectived as a separate OS process (unix-socket IPC,
// os/exec core supervision, privileged helper). None of that exists on
// Android, so this package exposes the SAME business logic — server
// models, subscriptions, connection state machine,
// Android config generation, health logic, persistence, logging,
// statistics — with manual server selection only (no AUTO mode) —
// as an in-process library driven by the Kotlin
// VpnService layer (gomobile/JNI) instead of a socket daemon.
//
// Deliberately NOT imported here (Android-incompatible by design):
//
//	core (os/exec child supervision — libbox runs in-process),
//	ipc (unix sockets — replaced by MethodChannel/EventChannel),
//	firewall/nftables, tun/routing/dns desktop backends,
//	platform privilege elevation, update engine (no self-update in
//	the APK prototype).
//
// The Kotlin side implements Controller (StartCore hands the generated
// sing-box JSON to libbox CommandServer.startOrReloadService, which
// drives PlatformInterface.openTun → VpnService.Builder.establish()).
// The engine never touches Android APIs; all OS interaction stays in
// Kotlin. All numbers shown in the UI (state, latency, traffic) come
// from real measurements — nothing is estimated or faked.
package mobile

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"runtime"
	"runtime/debug"
	"strconv"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"connective/backend/internal/apps"
	"connective/backend/internal/configgen"
	"connective/backend/internal/connection"
	"connective/backend/internal/logging"
	"connective/backend/internal/persistence"
	"connective/backend/internal/platform"
	"connective/backend/internal/rulesets"
	"connective/backend/internal/servers"
	"connective/backend/internal/settings"
	"connective/backend/internal/subscriptions"
	"connective/backend/internal/tester"
)

// Controller is implemented by the Kotlin VpnService layer. Every call
// performs a real side effect; errors abort the connect flow loudly.
type Controller interface {
	// StartCore hands configJSON to libbox
	// (CommandServer.startOrReloadService). It returns nil only after
	// libbox accepted the config and PlatformInterface.openTun
	// established the TUN (establish() failure throws inside libbox and
	// surfaces here as an error). No fake success.
	StartCore(configJSON string) error
	// StopCore stops the libbox service (CommandServer.closeService).
	StopCore() error
	// ProtectFd marks one socket fd as VPN-bypassed
	// (VpnService.protect). Used for control-plane dials that must not
	// loop back into the TUN while connected (subscription refresh,
	// connected-state re-tests).
	ProtectFd(fd int32) error
	// FetchStats returns live clash-API totals polled by Kotlin over
	// loopback (never routed into the TUN): JSON
	// {"up":..,"down":..,"upTotal":..,"downTotal":..}.
	FetchStats() (string, error)
}

// StatsSnapshot is one traffic sample.
type StatsSnapshot struct {
	Up        int64 `json:"up"`
	Down      int64 `json:"down"`
	UpTotal   int64 `json:"upTotal"`
	DownTotal int64 `json:"downTotal"`
}

// selection persists the user's single manual server choice (same
// shape as the daemon). Legacy AUTO documents load as no selection.
type selection struct {
	ServerID string `json:"serverId,omitempty"`
}

// Engine owns Android session state. connMu serializes
// connect/disconnect so duplicate simultaneous connections (double
// tap, activity recreation racing the service) are impossible.
type Engine struct {
	log        *logging.Logger
	store      *persistence.Store
	controller Controller
	machine    *connection.Machine
	// dataDir is the app-private files dir from Open; Iran Direct
	// rule-set seeds live under it (rulesets.Dir).
	dataDir string

	mu       sync.Mutex
	settings settings.Settings
	// probeOverride, when set (tests), replaces the diverse probe
	// set so a black-holed endpoint cannot be masked by fallbacks
	// reaching the real internet outside the tunnel.
	probeOverride []string
	subs          []*subscriptions.Subscription
	serverList    []*servers.Server
	sel           selection

	// statsMu guards the live-session counters below. The health loop
	// writes them while the foreground UI polls stats.get at 1 Hz, so
	// they need their own lock (e.mu models config/servers instead).
	statsMu   sync.Mutex
	connMu    sync.Mutex
	activeID  string
	activeCfg string
	connectAt time.Time
	// lastHandover debounces underlying-network handover recoveries.
	lastHandoverMu sync.Mutex
	lastHandover   time.Time
	lastUp         int64
	lastDown       int64
	lastStatsAt    time.Time
	sessionUp      int64
	sessionDown    int64
	stopHealth     chan struct{}
	healthGen      atomic.Int64
	// Test-run generation + cancel: overlapping bulk runs (manual
	// test racing connect's auto-test) applied results out of
	// order; a newer run cancels and invalidates the older one.
	testGen      atomic.Int64
	testCancelMu sync.Mutex
	testCancel   context.CancelFunc

	eventsMu sync.Mutex
	events   []map[string]any

	// Debug-prototype failure context (see failContext). Updated along
	// the lifecycle so every failure line records where the session
	// stood: TUN up? libbox alive? traffic ever verified?
	logCursor       int
	logCursorMu     sync.Mutex
	prevState       atomic.Value // connection.State
	tunEstablished  bool
	libboxRunning   bool
	verifySucceeded bool
}

// Open creates (or reopens) an engine rooted at dataDir — the
// app-private files directory supplied by Kotlin
// (Context.getFilesDir). Empty dataDir is a loud error, never a silent
// desktop fallback. Stored autoConnect is forced off: boot
// auto-connect is intentionally out of scope for the Android
// prototype (no boot receiver, no reconnect-after-reboot).
func Open(dataDir string, controller Controller) (*Engine, error) {
	if platform.AndroidDataDir(dataDir) == "" {
		return nil, fmt.Errorf("mobile: dataDir is required (pass Context.getFilesDir)")
	}
	if controller == nil {
		return nil, fmt.Errorf("mobile: controller is required")
	}
	dir, err := platform.DataDirFor(dataDir)
	if err != nil {
		return nil, err
	}
	store, err := persistence.New(dir)
	if err != nil {
		return nil, err
	}
	e := &Engine{
		log:        logging.New(logging.DEBUG, 2000),
		store:      store,
		controller: controller,
		machine:    connection.NewMachine(),
		dataDir:    dir,
		settings:   settings.Defaults(),
	}
	e.machine.Subscribe(func(ev connection.Event) {
		// The state machine is the single source of truth; every edge
		// is logged verbatim with timestamp (Entry.At) so the on-device
		// report can prove UI state == backend state.
		e.log.Info("%s", stateLine(ev))
		e.prevState.Store(ev.From)
		e.emit("event.state", map[string]any{
			"from":   string(ev.From),
			"to":     string(ev.To),
			"reason": ev.Reason,
			"server": ev.Server,
		})
	})
	e.prevState.Store(connection.StDisconnected)
	e.load()
	e.log.Info("mobile: engine opened version=%s flavor=%s commit=%s built=%s go=%s singbox=%s dataDir=%s servers=%d subs=%d",
		DebugAppVersion, DebugFlavor, DebugGitCommit, DebugBuildTime,
		runtime.Version(), DebugSingBox, dir, len(e.serverList), len(e.subs))
	// Boot auto-connect is out of scope: stored true is corrected to
	// false on every launch so a reinstall/upgrade can never resurrect
	// an auto-connecting document.
	if e.settings.AutoConnect {
		e.settings.AutoConnect = false
		_ = e.store.Save(persistence.DocSettings, &e.settings)
	}
	return e, nil
}

func (e *Engine) load() {
	var st settings.Settings
	if ok, _ := e.store.Load(persistence.DocSettings, &st); ok {
		if err := st.Conflict(); err != nil {
			e.log.Warn("mobile: persisted settings conflict (%v) — healed on load", err)
		}
		st.Validate()
		e.settings = st
	} else {
		e.settings = settings.Defaults()
	}
	var subs []*subscriptions.Subscription
	if ok, _ := e.store.Load(persistence.DocSubscriptions, &subs); ok {
		e.subs = subs
	}
	var srvs []*servers.Server
	if ok, _ := e.store.Load(persistence.DocServers, &srvs); ok {
		e.serverList = srvs
	}
	var sel selection
	if ok, _ := e.store.Load(persistence.DocSelection, &sel); ok {
		e.sel = sel
	}
	var tested map[string]map[string]any
	if ok, _ := e.store.Load(persistence.DocTestResults, &tested); ok {
		for _, s := range e.serverList {
			if r, found := tested[s.ID]; found {
				if lat, ok := r["latencyMs"].(float64); ok {
					s.LatencyMs = int64(lat)
				}
				if h, ok := r["health"].(string); ok {
					s.Health = servers.Health(h)
				}
			}
		}
	}
	// Legacy AUTO heal: {"auto":true} has no selection; a dangling or
	// literal-"auto" id clears to "no selection" (connect then asks
	// the user to pick a server). Never resurrect AUTO.
	if e.sel.ServerID == "auto" {
		e.sel = selection{}
	} else if e.sel.ServerID != "" {
		found := false
		for _, s := range e.serverList {
			if s.ID == e.sel.ServerID {
				found = true
				break
			}
		}
		if !found {
			e.sel = selection{}
		}
	}
}

func (e *Engine) saveServers() {
	_ = e.store.Save(persistence.DocServers, &e.serverList)
	tested := map[string]map[string]any{}
	for _, s := range e.serverList {
		tested[s.ID] = map[string]any{"latencyMs": s.LatencyMs, "health": string(s.Health)}
	}
	_ = e.store.Save(persistence.DocTestResults, &tested)
}

// emit queues one event for PollEvents (Kotlin forwards to the Flutter
// EventChannel). Slow UI never blocks the engine: the queue is capped.
func (e *Engine) emit(typ string, payload any) {
	e.eventsMu.Lock()
	defer e.eventsMu.Unlock()
	if len(e.events) >= 200 {
		e.events = e.events[1:]
	}
	e.events = append(e.events, map[string]any{"type": typ, "payload": payload})
}

// PollEvents drains queued events as a JSON array. Kotlin polls this
// while the Flutter EventChannel has a listener.
func (e *Engine) PollEvents() string {
	e.eventsMu.Lock()
	defer e.eventsMu.Unlock()
	if len(e.events) == 0 {
		return "[]"
	}
	raw, _ := json.Marshal(e.events)
	e.events = nil
	return string(raw)
}

func mustJSON(v any) string {
	raw, _ := json.Marshal(v)
	return string(raw)
}

// State returns the machine state name.
func (e *Engine) State() string { return string(e.machine.State()) }

// Handle dispatches one method call. The vocabulary mirrors
// docs/IPC_CONTRACT.md (minus desktop-only methods: update.*, apps.list
// is served by PackageManager in Kotlin, ui.* is Flutter-local).
// Payload and result are JSON objects.
//
// Debug build: panics are recovered into ERROR lines with stacks (a
// crashed engine would take the whole app process down silently
// otherwise), and every non-chatty call is logged with its payload size
// — never payload contents, which may carry share links or URLs.
func (e *Engine) Handle(method, payloadJSON string) (out string, err error) {
	defer func() {
		if r := recover(); r != nil {
			e.log.Error("mobile: PANIC in %s: %v\n%s", method, r, debug.Stack())
			if method == "connection.connect" || method == "connection.disconnect" {
				// A panic mid-connect must not leave a permanent busy
				// state (Disconnect would reject forever). connMu was
				// released by Connect's deferred unlock during unwind.
				e.connMu.Lock()
				e.cleanupCoreLocked()
				e.activeID, e.activeCfg = "", ""
				e.machine.Reset("panic in " + method)
				e.connMu.Unlock()
			}
			out, err = "", fmt.Errorf("mobile: internal error in %s", method)
		}
	}()
	switch method {
	case "ping", "stats.get", "state.get":
		// Too chatty to log per call (foreground stats poll).
	default:
		e.log.Debug("mobile: call %s payloadBytes=%d", method, len(payloadJSON))
	}
	var p map[string]any
	if payloadJSON != "" {
		if err := json.Unmarshal([]byte(payloadJSON), &p); err != nil {
			e.log.Warn("mobile: call %s bad payload: %v", method, err)
			return "", fmt.Errorf("mobile: bad payload: %w", err)
		}
	}
	if p == nil {
		p = map[string]any{}
	}
	str := func(k string) string {
		if v, ok := p[k].(string); ok {
			return v
		}
		return ""
	}
	switch method {
	case "ping":
		return `{"version":"1"}`, nil
	case "state.get":
		return e.stateGet(), nil
	case "connection.connect":
		return e.Connect(str("serverId"))
	case "connection.disconnect":
		return e.Disconnect()
	case "servers.list":
		return mustJSON(e.serversSnapshot()), nil
	case "servers.select":
		return e.selectServer(str("serverId"))
	case "servers.test":
		return e.testServers(stringList(p["serverIds"]))
	case "servers.add":
		return e.addServer(p)
	case "servers.update":
		return e.updateServer(p)
	case "servers.remove":
		return e.removeServer(str("id"))
	case "servers.duplicate":
		return e.duplicateServer(str("id"))
	case "servers.export":
		return e.exportServer(str("id"))
	case "subscriptions.list":
		return mustJSON(e.subsSnapshot()), nil
	case "subscriptions.add":
		return e.addSub(str("name"), str("url"))
	case "subscriptions.edit":
		return e.editSub(p)
	case "subscriptions.update":
		return e.updateSubs(str("id"))
	case "subscriptions.remove":
		return e.removeSub(str("id"))
	case "settings.get":
		e.mu.Lock()
		defer e.mu.Unlock()
		return mustJSON(e.settings), nil
	case "settings.update":
		return e.updateSettings(payloadJSON)
	case "logs.get":
		return mustJSON(e.log.Recent(500, logging.DEBUG)), nil
	case "logs.clear":
		e.log.Clear()
		return `{"ok":true}`, nil
	case "stats.get":
		return e.statsGet(), nil
	case "debug.info":
		return e.DebugInfo(), nil
	case "android.lockdown":
		// Honest lockdown status: the app cannot programmatically
		// enable Always-on/Block-without-VPN (OS-controlled). Report
		// what IS enforced so the UI never claims system lockdown it
		// did not enable.
		return e.lockdownStatus(), nil
	default:
		return "", fmt.Errorf("mobile: unknown method %q", method)
	}
}

func stringList(v any) []string {
	var out []string
	if l, ok := v.([]any); ok {
		for _, x := range l {
			if s, ok := x.(string); ok {
				out = append(out, s)
			}
		}
	}
	return out
}

func (e *Engine) stateGet() string {
	e.mu.Lock()
	defer e.mu.Unlock()
	return mustJSON(map[string]any{
		"state":          string(e.machine.State()),
		"server":         e.machine.ServerID(),
		"selectedServer": e.sel.ServerID,
		"settings":       e.settings,
	})
}

// serversSnapshot copies server values while holding the lock so the
// returned slice can be JSON-marshaled (now or later in PollEvents)
// without racing a concurrent test-result update.
func (e *Engine) serversSnapshot() []servers.Server {
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.serversSnapshotLocked()
}

func (e *Engine) serversSnapshotLocked() []servers.Server {
	out := make([]servers.Server, len(e.serverList))
	for i, s := range e.serverList {
		out[i] = *s
	}
	return out
}

// selectServer pins the one manual server. "auto"/"" are rejected:
// AUTO selection is removed, not hidden behind a flag.
func (e *Engine) selectServer(id string) (string, error) {
	if id == "" || id == "auto" {
		return "", fmt.Errorf("mobile: AUTO selection removed: pick a specific server")
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	found := false
	for _, s := range e.serverList {
		if s.ID == id {
			found = true
			break
		}
	}
	if !found {
		return "", fmt.Errorf("mobile: server %q not found", id)
	}
	e.sel = selection{ServerID: id}
	_ = e.store.Save(persistence.DocSelection, &e.sel)
	e.emit("event.servers", e.serversSnapshotLocked())
	return mustJSON(map[string]any{"serverId": e.sel.ServerID}), nil
}

// Connect runs the full lifecycle on the shared state machine:
// selecting -> connecting -> starting-core -> initializing-tun ->
// applying-routing -> connected, for exactly the manually chosen
// server. serverID "" means the stored selection; "auto" is rejected.
func (e *Engine) Connect(serverID string) (string, error) {
	e.connMu.Lock()
	defer e.connMu.Unlock()
	e.tunEstablished, e.verifySucceeded = false, false
	if e.machine.Connected() {
		return "", fmt.Errorf("mobile: already connected")
	}
	if busy(e.machine.State()) {
		return "", fmt.Errorf("mobile: busy: %s", e.machine.State())
	}
	e.log.Info("mobile: CONNECT requested serverId=%q state=%s", serverID, e.machine.State())
	if serverID == "auto" {
		return "", fmt.Errorf("mobile: AUTO selection removed: pick a specific server first")
	}
	e.mu.Lock()
	wanted := serverID
	if wanted == "" {
		wanted = e.sel.ServerID
	}
	var target *servers.Server
	if wanted != "" && wanted != "auto" {
		for _, s := range e.serverList {
			if s.ID == wanted {
				target = s
				break
			}
		}
	}
	e.mu.Unlock()
	if wanted == "" || wanted == "auto" {
		return "", fmt.Errorf("mobile: no server selected: pick a server first")
	}
	if target == nil {
		return "", fmt.Errorf("mobile: server %q not found", wanted)
	}
	e.mu.Lock()
	e.sel = selection{ServerID: wanted}
	_ = e.store.Save(persistence.DocSelection, &e.sel)
	e.mu.Unlock()
	if err := e.machine.Transition(connection.StSelecting, "manual connect"); err != nil {
		e.settleErrorLocked(err.Error())
		return "", err
	}
	if _, err := e.tryConnectCandidate(target); err != nil {
		return "", err
	}
	return e.stateGet(), nil
}

// tryConnectCandidate runs one full connect attempt for the manually
// chosen target: connecting -> starting-core -> initializing-tun ->
// applying-routing -> connected. On failure the machine is parked in
// error with the core cleaned up; no other server is attempted.
func (e *Engine) tryConnectCandidate(target *servers.Server) (string, error) {
	e.log.Info("mobile: connect attempt target %s", serverSummary(target))
	if err := e.machine.Transition(connection.StConnecting, target.DisplayName()); err != nil {
		e.settleErrorLocked(err.Error())
		return "", err
	}
	e.machine.SetServer(target.ID)
	e.activeID = target.ID

	cfg, err := e.buildConfig(target)
	if err != nil {
		_ = e.machine.Transition(connection.StError, err.Error())
		e.log.Error("mobile: CONNECT FAILED %s", e.failContext("configgen", err, false))
		return "", err
	}
	e.log.Info("mobile: config generated %s", configSummary(cfg))
	e.log.Debug("mobile: redacted config:\n%s", RedactConfigJSON(cfg))
	if err := e.machine.Transition(connection.StStartingCore, "start libbox service"); err != nil {
		e.settleErrorLocked(err.Error())
		return "", err
	}
	t0 := time.Now()
	e.log.Info("mobile: StartCore begin (libbox CommandServer.startOrReloadService)")
	if err := e.controller.StartCore(string(cfg)); err != nil {
		e.log.Error("mobile: start core: %v", logging.Redact(err.Error()))
		// Partial-start cleanup: libbox may have established the TUN
		// before failing — never leave a live core/TUN behind an
		// error state that claims nothing is running.
		e.cleanupCoreLocked()
		e.activeCfg = ""
		_ = e.machine.Transition(connection.StError, err.Error())
		derr := fmt.Errorf("mobile: core start failed: %w", err)
		e.log.Error("mobile: CONNECT FAILED %s", e.failContext("start-core", derr, false))
		return "", derr
	}
	e.libboxRunning = true
	e.log.Info("mobile: StartCore ok in %dms (libbox running, TUN handed over)", since(t0))
	e.activeCfg = string(cfg)
	if err := e.machine.Transition(connection.StInitializingTUN, "vpn interface established"); err != nil {
		e.cleanupCoreLocked()
		e.activeCfg = ""
		e.settleErrorLocked(err.Error())
		return "", err
	}
	e.tunEstablished = true
	// No fake "Connected": prove traffic actually flows through the
	// tunnel before reporting connected. This dial is deliberately
	// UNPROTECTED so it must traverse the VPN TUN into sing-box.
	if err := e.machine.Transition(connection.StApplyingRouting, "verify traffic"); err != nil {
		e.cleanupCoreLocked()
		e.activeCfg = ""
		e.settleErrorLocked(err.Error())
		return "", err
	}
	v0 := time.Now()
	e.log.Info("mobile: traffic verification begin url=%s (unprotected dial, must traverse TUN)", RedactURL(e.verifyURL()))
	if err := e.verifyTraffic(); err != nil {
		e.log.Error("mobile: traffic verification failed: %v", err)
		e.cleanupCoreLocked()
		e.activeCfg = ""
		_ = e.machine.Transition(connection.StError, "traffic verification failed")
		derr := fmt.Errorf("mobile: connected but no traffic flowed: %w", err)
		e.log.Error("mobile: CONNECT FAILED %s", e.failContext("verify-traffic", derr, false))
		return "", derr
	}
	e.verifySucceeded = true
	e.log.Info("mobile: traffic verification SUCCEEDED in %dms (real tunneled traffic)", since(v0))
	if err := e.machine.Transition(connection.StConnected, target.DisplayName()); err != nil {
		e.cleanupCoreLocked()
		e.activeCfg = ""
		e.settleErrorLocked(err.Error())
		return "", err
	}
	e.statsMu.Lock()
	e.connectAt = time.Now()
	e.sessionUp, e.sessionDown = 0, 0
	// lastUp/lastDown are Clash totals from the previous session; keep
	// them or the first stats.get reports a negative delta.
	e.lastUp, e.lastDown = 0, 0
	e.lastStatsAt = time.Time{}
	e.statsMu.Unlock()
	e.startHealth()
	e.emit("event.servers", e.serversSnapshot())
	return e.stateGet(), nil
}

// settleErrorLocked lands the machine in error, or force-resets it
// when even that edge is illegal, so a failed Connect can never
// leave a permanent busy state behind. Caller holds connMu.
func (e *Engine) settleErrorLocked(reason string) {
	if err := e.machine.Transition(connection.StError, reason); err != nil {
		e.machine.Reset(reason)
	}
}

func busy(s connection.State) bool {
	switch s {
	case connection.StDisconnected, connection.StConnected, connection.StError:
		return false
	default:
		return true
	}
}

// resolveTargetLocked returns the pinned manual server, or nil when
// none is selected (AUTO is removed: there is no best-server pick).
func (e *Engine) resolveTargetLocked() *servers.Server {
	if e.sel.ServerID == "" || e.sel.ServerID == "auto" {
		return nil
	}
	for _, s := range e.serverList {
		if s.ID == e.sel.ServerID {
			return s
		}
	}
	return nil
}

// buildConfig renders the sing-box JSON for the one manually chosen
// server: a single outbound, no urltest/selector group for the core
// to re-pick behind our back. The server endpoint is excluded from
// VPN routes so the core's own sockets cannot loop into the TUN.
func (e *Engine) buildConfig(target *servers.Server) ([]byte, error) {
	e.mu.Lock()
	st := e.settings
	e.mu.Unlock()
	mode := configgen.ModeGlobal
	switch st.RoutingMode {
	case settings.RoutingRules:
		mode = configgen.ModeRules
	case settings.RoutingIranDirect:
		mode = configgen.ModeIranDirect
	}
	// Iran Direct seeds its rule-set files under the app-private
	// data dir first (best-effort; the core's via-proxy fetch is the
	// fallback) — same rationale as the desktop daemon.
	ruleSetDir := ""
	if mode == configgen.ModeIranDirect {
		ruleSetDir = rulesets.Dir(e.dataDir)
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		if err := rulesets.Ensure(ctx, ruleSetDir, rulesets.IranSources); err != nil {
			e.log.Warn("mobile: iran rule-set seeds: %v", err)
		}
		cancel()
	}
	// Server endpoints are excluded from VPN routes so the core's own
	// sockets cannot loop into the TUN. Hostnames must be resolved to
	// IP prefixes first: sing-box rejects bare hostnames in
	// route_exclude_address at config decode. Manual connect renders
	// only the target outbound, so only its endpoint is resolved.
	exclude, pins := excludeAddrsAndPins([]*servers.Server{target}, e.log)
	// Pin pre-resolved server IPs into the outbound: post-TUN DNS
	// for the proxy hostname goes through platform local-dns on the
	// underlying network, whose answers proved unreliable on-device
	// (empty NOERROR -> every proxy dial stalls -> verify times out).
	var pkgs []string
	if st.SplitMode == settings.SplitBypass || st.SplitMode == settings.SplitOnly {
		// Desktop exe basenames are meaningless on Android; only real
		// package names are honored, the rest are dropped loudly.
		// (Kotlin appends its own package in "only" mode, SFA parity.)
		norm := apps.NormalizePackageList(st.SplitApps, settings.MaxSplitApps)
		if len(norm) != len(st.SplitApps) {
			e.log.Warn("mobile: %d split entries are not valid package names and are ignored", len(st.SplitApps)-len(norm))
		}
		pkgs = norm
	}
	// Fresh clash-API secret per generated config (desktop parity):
	// the loopback controller must not be callable by any local app
	// with no credential. Kotlin reads it back from activeConfig.
	clashSecret, serr := randomHexSecret()
	if serr != nil {
		return nil, serr
	}
	opts := configgen.AndroidOptions{
		Mode:         mode,
		LogLevel:     "info",
		ClashPort:    st.ClashAPIPort,
		ClashSecret:  clashSecret,
		MTU:          st.MTU,
		ExcludeAddrs: exclude,
		ServerPins:   pins,
		DNSMode:      st.DNSMode,
		RuleSetDir:   ruleSetDir,
		Split:        configgen.AndroidSplit{Mode: splitModeOrOff(st.SplitMode), Packages: pkgs},
	}
	return configgen.GenerateAndroid(target, opts)
}

// randomHexSecret returns a 32-char hex secret for the clash API.
func randomHexSecret() (string, error) {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", fmt.Errorf("mobile: clash secret: %w", err)
	}
	return hex.EncodeToString(b[:]), nil
}

func splitModeOrOff(m string) string {
	switch m {
	case settings.SplitBypass, settings.SplitOnly:
		return m
	default:
		return settings.SplitOff
	}
}

// verifyURL returns the primary probe URL for traffic verification.
func (e *Engine) verifyURL() string {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.settings.ConnectionTestURL != "" {
		return e.settings.ConnectionTestURL
	}
	return "http://connectivitycheck.gstatic.com/generate_204"
}

// probeURLs is the diverse probe set: configured URL first, then
// fallbacks on other CDNs. One blocked/filtered/slow host must never
// declare a working tunnel dead (desktop learned this first; mobile
// never ported it).
func (e *Engine) probeURLs() []string {
	e.mu.Lock()
	if len(e.probeOverride) > 0 {
		out := append([]string(nil), e.probeOverride...)
		e.mu.Unlock()
		return out
	}
	e.mu.Unlock()
	seen := map[string]bool{}
	var out []string
	for _, u := range []string{
		e.verifyURL(),
		"http://www.gstatic.com/generate_204",
		"http://cp.cloudflare.com/generate_204",
		"https://example.com/",
	} {
		if u != "" && !seen[u] {
			seen[u] = true
			out = append(out, u)
		}
	}
	return out
}

// probeRound probes every URL in parallel; first success wins, only
// all-fail means the path is down.
func (e *Engine) probeRound(timeout time.Duration) error {
	urls := e.probeURLs()
	errs := make(chan error, len(urls))
	for _, u := range urls {
		go func(u string) { errs <- e.verifyOnce(u, timeout) }(u)
	}
	var last error
	for range urls {
		if err := <-errs; err == nil {
			return nil
		} else {
			last = err
		}
	}
	return last
}

// verifyTraffic proves the tunnel carries real traffic: a plain
// UNPROTECTED probe that must traverse VPN TUN → sing-box →
// proxy → origin. Fresh transport per attempt (no keep-alive reuse:
// a pooled pre-VPN direct connection would bypass the tunnel and
// prove nothing). Up to 3 attempts ~3s apart: immediately after
// establish() the OS may still route the first SYNs via the old
// table, and free relays flap — a single shot would fail a healthy
// tunnel for timing luck (2026-10-02 on-device: 1x connected, then
// 3x instant RST). Attempts are logged individually; only the last
// error surfaces.
func (e *Engine) verifyTraffic() error {
	var err error
	for attempt := 1; attempt <= 3; attempt++ {
		if attempt > 1 {
			time.Sleep(3 * time.Second)
		}
		if err = e.probeRound(10 * time.Second); err == nil {
			if attempt > 1 {
				e.log.Info("mobile: traffic verification SUCCEEDED on attempt %d", attempt)
			}
			return nil
		}
		e.log.Warn("mobile: traffic verification attempt %d/3 failed: %v", attempt, err)
	}
	return err
}

func (e *Engine) verifyOnce(url string, timeout time.Duration) error {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return err
	}
	client := &http.Client{
		Timeout: timeout,
		Transport: &http.Transport{
			DisableKeepAlives: true,
			DialContext: (&net.Dialer{
				Timeout: 10 * time.Second,
			}).DialContext,
		},
	}
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	// Desktop Probe semantics (monitor.Probe): 204 proves the path;
	// other 2xx must carry a body (an empty 2xx is how captive
	// portals answer — accepting it read "healthy" with no working
	// tunnel); redirects are followed by the client, so a final
	// 3xx is a portal/oddity, not proof. Any of these failing on ONE
	// origin is fine — probeRound tries the diverse set.
	if resp.StatusCode == http.StatusNoContent {
		return nil
	}
	if resp.StatusCode/100 == 2 {
		n, _ := io.Copy(io.Discard, io.LimitReader(resp.Body, 64<<10))
		if n == 0 {
			return fmt.Errorf("probe returned empty %s", resp.Status)
		}
		return nil
	}
	return fmt.Errorf("probe returned %s", resp.Status)
}

// cleanupCoreLocked stops a (possibly partially started) core and
// resets the session flags that describe it. Callers hold connMu.
// Every failure path after a StartCore attempt goes through here so
// state=error can never coexist with a live core/TUN, and
// tunEstablished/libboxRunning never claim a session that was torn
// down (they previously stayed true on the verify-failure path).
func (e *Engine) cleanupCoreLocked() {
	if err := e.controller.StopCore(); err != nil {
		e.log.Warn("mobile: cleanup StopCore: %v", err)
	}
	e.libboxRunning = false
	e.tunEstablished = false
}

// Disconnect stops the core and tears down the session. Idempotent:
// disconnecting while already disconnected is a no-op success.
func (e *Engine) Disconnect() (string, error) {
	e.connMu.Lock()
	defer e.connMu.Unlock()
	e.stopHealthLocked()
	st := e.machine.State()
	if st == connection.StDisconnected {
		e.log.Debug("mobile: disconnect requested while already disconnected")
		return e.stateGet(), nil
	}
	if busy(st) && st != connection.StError && !e.machine.Connected() {
		return "", fmt.Errorf("mobile: busy: %s", st)
	}
	e.log.Info("mobile: DISCONNECT requested by user state=%s", st)
	_ = e.machine.Transition(connection.StDisconnecting, "user disconnect")
	t0 := time.Now()
	if err := e.controller.StopCore(); err != nil {
		// Never report "disconnected" over a core whose stop FAILED
		// (Kotlin closeService threw): the TUN/libbox may still be
		// live. Park in error, keep the session identifiers so a
		// retry disconnect can finish the job, and surface the real
		// error to the caller instead of fake success.
		e.log.Error("mobile: stop core FAILED: %v (staying in error, retry disconnect)", err)
		_ = e.machine.Transition(connection.StError, "stop core failed")
		return "", fmt.Errorf("mobile: disconnect incomplete, stop core failed: %w", err)
	}
	e.libboxRunning = false
	e.tunEstablished = false
	e.activeID, e.activeCfg = "", ""
	_ = e.machine.Transition(connection.StDisconnected, "disconnected")
	e.statsMu.Lock()
	up, down := e.sessionUp, e.sessionDown
	e.statsMu.Unlock()
	e.log.Info("mobile: disconnected clean in %dms sessionUp=%d sessionDown=%d",
		since(t0), up, down)
	return e.stateGet(), nil
}

// OnVpnRevoked handles Android revoking VPN consent (another VPN app,
// user toggling the system switch): the TUN is already gone, so stop
// the core and report disconnected with the real reason. Never claim
// connected after revoke.
func (e *Engine) OnVpnRevoked() string {
	e.connMu.Lock()
	defer e.connMu.Unlock()
	e.log.Error("mobile: VPN REVOKED by system (unexpected failure, not user action) state=%s tunEstablished=%v libboxRunning=%v verifySucceeded=%v",
		e.machine.State(), e.tunEstablished, e.libboxRunning, e.verifySucceeded)
	e.stopHealthLocked()
	_ = e.controller.StopCore()
	e.libboxRunning = false
	e.tunEstablished = false
	e.activeID, e.activeCfg = "", ""
	e.machine.Reset("vpn revoked by system")
	return e.stateGet()
}

// OnNetworkChanged handles ConnectivityManager callbacks: loss of the
// underlying network while connected moves to reconnecting and
// restarts the core once (bounded). A handover (available=true while
// already connected on a different underlying network) also recovers
// — the TUN pin set at establish() still names the OLD network, and
// recover() now REBUILDS the config (fresh server pins/excludes for
// the new underlying network) instead of reusing the stale one.
// Debounced: callback bursts during a single handover must not
// restart-loop. No aggressive polling, no boot auto-connect.
func (e *Engine) OnNetworkChanged(available bool) string {
	e.log.Info("mobile: underlying network changed available=%v state=%s", available, e.machine.State())
	if !available && e.machine.Connected() {
		e.log.Warn("mobile: underlying network lost")
		_ = e.machine.Transition(connection.StReconnecting, "network lost")
		go e.recover("network lost")
		return e.stateGet()
	}
	if available && e.machine.Connected() {
		e.lastHandoverMu.Lock()
		gap := time.Since(e.lastHandover)
		if gap >= 15*time.Second {
			e.lastHandover = time.Now()
			e.lastHandoverMu.Unlock()
			e.log.Warn("mobile: underlying network handover while connected, recovering onto the new network")
			_ = e.machine.Transition(connection.StReconnecting, "network handover")
			go e.recover("network handover")
			return e.stateGet()
		}
		e.lastHandoverMu.Unlock()
		e.log.Debug("mobile: underlying handover ignored (debounce %s)", gap)
	}
	return e.stateGet()
}

func (e *Engine) recover(reason string) {
	e.connMu.Lock()
	defer e.connMu.Unlock()
	if e.machine.State() != connection.StReconnecting {
		return
	}
	e.log.Info("mobile: RECOVER begin reason=%q", reason)
	_ = e.controller.StopCore()
	e.libboxRunning = false
	e.tunEstablished = false
	time.Sleep(2 * time.Second)
	if e.activeCfg == "" {
		e.machine.Reset("no session to recover")
		return
	}
	// Rebuild the config for the CURRENT underlying network (fresh
	// server pins + route exclusions): reusing activeCfg verbatim
	// kept pins resolved against the previous network after a
	// handover. Fall back to the stored config if the target
	// vanished or the rebuild fails.
	cfg := e.activeCfg
	e.mu.Lock()
	var target *servers.Server
	for _, s := range e.serverList {
		if s.ID == e.activeID {
			target = s
		}
	}
	e.mu.Unlock()
	if target != nil {
		if rebuilt, berr := e.buildConfig(target); berr == nil {
			cfg = string(rebuilt)
		} else {
			e.log.Warn("mobile: recover config rebuild failed (%v), reusing previous config", berr)
		}
	}
	t0 := time.Now()
	if err := e.controller.StartCore(cfg); err != nil {
		e.log.Error("mobile: recovery restart failed: %v", err)
		e.cleanupCoreLocked()
		e.activeCfg = ""
		_ = e.machine.Transition(connection.StError, reason)
		e.log.Error("mobile: RECOVER FAILED %s", e.failContext("recover-restart", err, false))
		return
	}
	e.libboxRunning = true
	e.activeCfg = cfg
	e.log.Info("mobile: recovery core restarted in %dms", since(t0))
	e.rebaselineStats()
	e.tunEstablished = true
	if err := e.verifyTraffic(); err != nil {
		e.log.Error("mobile: recovery verification failed: %v", err)
		e.cleanupCoreLocked()
		e.activeCfg = ""
		_ = e.machine.Transition(connection.StError, reason)
		e.log.Error("mobile: RECOVER FAILED %s", e.failContext("recover-verify", err, false))
		return
	}
	e.verifySucceeded = true
	_ = e.machine.Transition(connection.StConnected, "recovered: "+reason)
	e.log.Info("mobile: RECOVER SUCCEEDED in %dms", since(t0))
	e.startHealth()
}

// --- health ---

// startHealth launches the background health loops: a proxy probe
// each HealthIntervalSec (default 30s) plus a decoupled 2s stats
// ticker emitting event.stats (the UI renders live rates from those
// events; at the 30s probe cadence rates were useless). Stats
// fetching lives ONLY in the ticker so session totals are mutated
// exactly once per sample.
func (e *Engine) startHealth() {
	gen := e.healthGen.Add(1)
	e.stopHealthLocked()
	stop := make(chan struct{})
	e.stopHealth = stop
	interval := e.healthInterval()
	go func() {
		t := time.NewTicker(2 * time.Second)
		defer t.Stop()
		for {
			select {
			case <-stop:
				return
			case <-t.C:
				if gen != e.healthGen.Load() {
					return
				}
				if !e.machine.Connected() {
					return
				}
				if snap, ok := e.fetchStatsSample(); ok {
					e.applyStatsSample(snap)
				}
			}
		}
	}()
	go func() {
		t := time.NewTicker(interval)
		defer t.Stop()
		fail := 0
		for {
			select {
			case <-stop:
				return
			case <-t.C:
				if gen != e.healthGen.Load() {
					return
				}
				if !e.machine.Connected() {
					return
				}
				if err := e.healthTick(); err != nil {
					fail++
					e.log.Warn("mobile: health tick failed (%d): %v", fail, err)
					if e.applyHealthFailures(fail) {
						return
					}
				} else {
					fail = 0
				}
			}
		}
	}()
}

func (e *Engine) healthInterval() time.Duration {
	e.mu.Lock()
	sec := e.settings.HealthIntervalSec
	e.mu.Unlock()
	if sec < 5 || sec > 600 {
		sec = 30
	}
	return time.Duration(sec) * time.Second
}

func (e *Engine) stopHealthLocked() {
	if e.stopHealth != nil {
		close(e.stopHealth)
		e.stopHealth = nil
	}
}

// fetchStatsSample fetches + parses one stats sample. ok=false on
// ANY failure: callers must not mutate session totals then — the
// previous code ran the delta arithmetic on a zero Snapshot after a
// failed fetch, subtracting the whole accumulated baseline and
// corrupting (often zeroing/negating) the session totals.
func (e *Engine) fetchStatsSample() (StatsSnapshot, bool) {
	raw, err := e.controller.FetchStats()
	if err != nil {
		e.log.Warn("mobile: stats fetch failed (not fatal): %v", err)
		return StatsSnapshot{}, false
	}
	var snap StatsSnapshot
	if err := json.Unmarshal([]byte(raw), &snap); err != nil {
		e.log.Warn("mobile: stats parse failed (not fatal): %v", err)
		return StatsSnapshot{}, false
	}
	return snap, true
}

// applyStatsSample folds one SUCCESSFUL sample into the session
// totals and emits event.stats. Counter resets (core restart below
// the previous totals) add 0 and rebaseline — never negative.
func (e *Engine) applyStatsSample(snap StatsSnapshot) {
	now := time.Now()
	e.statsMu.Lock()
	if !e.lastStatsAt.IsZero() {
		if snap.UpTotal >= e.lastUp {
			e.sessionUp += snap.UpTotal - e.lastUp
		}
		if snap.DownTotal >= e.lastDown {
			e.sessionDown += snap.DownTotal - e.lastDown
		}
	}
	e.lastUp, e.lastDown, e.lastStatsAt = snap.UpTotal, snap.DownTotal, now
	upTotal, downTotal := e.sessionUp, e.sessionDown
	var durMs int64
	if !e.connectAt.IsZero() {
		durMs = now.Sub(e.connectAt).Milliseconds()
	}
	e.statsMu.Unlock()
	e.log.Debug("mobile: stats upRate=%d downRate=%d upTotal=%d downTotal=%d",
		snap.Up, snap.Down, upTotal, downTotal)
	e.emit("event.stats", map[string]any{
		"connected": true,
		"upRate":    snap.Up, "downRate": snap.Down,
		"upTotal": upTotal, "downTotal": downTotal,
		"durationMs": durMs,
	})
}

// rebaselineStats forgets the previous core's last totals after a
// core restart (recover): the new core's counters start at
// zero, so deltas against the old baseline would go negative.
func (e *Engine) rebaselineStats() {
	e.statsMu.Lock()
	e.lastUp, e.lastDown = 0, 0
	e.lastStatsAt = time.Time{}
	e.statsMu.Unlock()
}

// healthTick probes the proxy path. Stats staleness alone is not
// failure (idle tunnel is healthy); a failed probe is. Stats
// themselves refresh on the separate 2s stats ticker (startHealth).
func (e *Engine) healthTick() error {
	t0 := time.Now()
	err := e.verifyTrafficQuick()
	if err != nil {
		e.log.Warn("mobile: health probe failed after %dms: %v", since(t0), err)
		return err
	}
	e.log.Debug("mobile: health probe ok in %dms", since(t0))
	return nil
}

func (e *Engine) verifyTrafficQuick() error {
	// Same diverse GET probe as connect verification: a HEAD-only
	// single-host check killed healthy tunnels (405/403/blocked).
	return e.probeRound(8 * time.Second)
}

// applyHealthFailures is the terminal health handler: below the
// threshold it does nothing (return false, keep probing the same
// server); at a confirmed failure it stops the core and parks the
// machine in Error on the SAME server. It never switches servers and
// never reconnects on its own. Returns true when the health loop
// must exit (terminal handled, or another flow owns the machine).
func (e *Engine) applyHealthFailures(fail int) bool {
	if fail < 3 {
		return false
	}
	e.connMu.Lock()
	defer e.connMu.Unlock()
	if !e.machine.Connected() {
		// Someone else (recover, disconnect) owns the machine now;
		// stand down.
		return true
	}
	e.log.Error("mobile: health confirmed dead on %s, moving to error on the same server; no failover, reconnect manually", e.activeID)
	_ = e.machine.Transition(connection.StError, "health probe failed: connection dead")
	e.cleanupCoreLocked()
	e.activeID, e.activeCfg = "", ""
	e.stopHealthLocked()
	return true
}

// --- servers ---

// runTestsLocked TCP-tests candidates with bounded concurrency. While
// connected, dials are PROTECTED (VpnService.protect via Control) so
// probes measure the real endpoint instead of looping into the TUN.
// connMu must be held OR the caller guarantees no concurrent connect.
func (e *Engine) runTestsLocked(ctx context.Context, ids []string) error {
	gen := e.testGen.Add(1)
	e.mu.Lock()
	var list []*servers.Server
	if len(ids) == 0 {
		list = append([]*servers.Server(nil), e.serverList...)
	} else {
		want := map[string]bool{}
		for _, id := range ids {
			want[id] = true
		}
		for _, s := range e.serverList {
			if want[s.ID] {
				list = append(list, s)
			}
		}
	}
	timeout := e.settings.TestTimeoutMs
	conc := e.settings.TestConcurrency
	e.mu.Unlock()
	if len(list) == 0 {
		return fmt.Errorf("no servers to test")
	}
	if timeout < 500 || timeout > 60000 {
		timeout = 4000 // mobile-tuned default: faster failover on cell networks
	}
	if conc < 1 || conc > 50 {
		conc = 5
	}
	protected := e.machine.Connected()
	opts := tester.Options{Timeout: time.Duration(timeout) * time.Millisecond, Concurrency: conc, Retries: 1}
	testFn := tester.TCPTestFunc(opts)
	if protected {
		testFn = e.protectedTCPTestFunc(opts)
	}
	e.log.Info("mobile: testing %d servers timeout=%dms concurrency=%d protected=%v",
		len(list), timeout, conc, protected)
	t0 := time.Now()
	ok, fail := 0, 0
	// Deadline honours waves × (retries+1): the old formula ignored
	// Retries entirely and truncated large lists mid-retry.
	tctx, cancel := context.WithTimeout(ctx, tester.BulkTimeout(len(list), opts))
	defer cancel()
	for r := range tester.RunBulk(tctx, list, opts, testFn) {
		if gen != e.testGen.Load() {
			continue // superseded by a newer run; drain only
		}
		e.mu.Lock()
		for _, s := range e.serverList {
			if s.ID == r.ServerID {
				if errors.Is(r.Err, errProtectUnavailable) || errors.Is(r.Err, tester.ErrUnsupportedProtocol) {
					// Never reached the network / not TCP-testable:
					// inconclusive, do not mark the server unhealthy
					// or record a history sample for it.
					e.log.Warn("mobile: test %s inconclusive (%v), keeping prior health", serverSummary(s), r.Err)
					break
				}
				tester.Outcome(s, r)
				if r.Err != nil {
					fail++
					e.log.Debug("mobile: test %s fail err=%v", serverSummary(s), r.Err)
				} else {
					ok++
					e.log.Debug("mobile: test %s latency=%dms health=%s",
						serverSummary(s), s.LatencyMs, s.Health)
				}
				e.emit("event.health", map[string]any{
					"serverId": s.ID, "latencyMs": s.LatencyMs, "health": string(s.Health),
				})
			}
		}
		e.mu.Unlock()
	}
	// saveServers walks serverList: take the lock the locked callers
	// already hold when they persist (tests run concurrently with
	// server.edits from the UI).
	e.mu.Lock()
	e.saveServers()
	e.mu.Unlock()
	e.emit("event.servers", e.serversSnapshot())
	e.log.Info("mobile: testing done in %dms ok=%d fail=%d", since(t0), ok, fail)
	return nil
}

// errProtectUnavailable marks a probe that never reached the network
// because VpnService.protect refused the socket (service not ready /
// revoked). That is inconclusive about the SERVER: marking it
// unhealthy (the previous behavior) poisoned rankings whenever the
// service hiccuped, while dialing unprotected would loop into the
// TUN and measure nothing. The bulk runner skips Outcome for it.
var errProtectUnavailable = errors.New("mobile: socket protect unavailable")

// protectedTCPTestFunc is TCPTestFunc with VpnService.protect applied
// to every probe socket so connected-state tests measure the endpoint,
// not the tunnel loop.
func (e *Engine) protectedTCPTestFunc(opts tester.Options) func(context.Context, *servers.Server) tester.Result {
	return func(ctx context.Context, s *servers.Server) tester.Result {
		if tester.UDPOnlyProtocol(s) {
			return tester.Result{ServerID: s.ID, LatencyMs: -1,
				Err: fmt.Errorf("%w: %s", tester.ErrUnsupportedProtocol, s.Protocol), At: time.Now()}
		}
		var err error
		var latency int64 = -1
		retries := opts.Retries
		if retries < 0 {
			retries = 0
		}
		for i := 0; i <= retries; i++ {
			latency, err = e.protectedTCPing(ctx, s.Address, s.Port, opts.Timeout)
			if err == nil || ctx.Err() != nil || errors.Is(err, errProtectUnavailable) {
				break
			}
		}
		return tester.Result{ServerID: s.ID, LatencyMs: latency, Err: err, At: time.Now()}
	}
}

func (e *Engine) protectedTCPing(ctx context.Context, address string, port int, timeout time.Duration) (int64, error) {
	d := net.Dialer{
		Timeout: timeout,
		Control: func(_, _ string, c syscall.RawConn) error {
			var ctrlErr error
			_ = c.Control(func(fd uintptr) {
				ctrlErr = e.controller.ProtectFd(int32(fd))
			})
			if ctrlErr != nil {
				e.log.Warn("mobile: ProtectFd failed (probe inconclusive): %v", ctrlErr)
				return fmt.Errorf("%w: %v", errProtectUnavailable, ctrlErr)
			}
			e.log.Debug("mobile: protected dial fd marked VPN-bypassed")
			return nil
		},
	}
	start := time.Now()
	conn, err := d.DialContext(ctx, "tcp", net.JoinHostPort(address, itoa(port)))
	if err != nil {
		return -1, err
	}
	conn.Close()
	return time.Since(start).Milliseconds(), nil
}

func itoa(n int) string { return strconv.Itoa(n) }

func (e *Engine) testServers(ids []string) (string, error) {
	if busy(e.machine.State()) && !e.machine.Connected() {
		return "", fmt.Errorf("mobile: busy: %s", e.machine.State())
	}
	// Cancel any in-flight bulk run: the new run's generation
	// invalidates its remaining results.
	ctx, cancel := context.WithCancel(context.Background())
	e.testCancelMu.Lock()
	if e.testCancel != nil {
		e.testCancel()
	}
	e.testCancel = cancel
	e.testCancelMu.Unlock()
	go func() {
		defer cancel()
		_ = e.runTestsLocked(ctx, ids)
	}()
	return `{"ok":true}`, nil
}

func (e *Engine) addServer(p map[string]any) (string, error) {
	e.mu.Lock()
	defer e.mu.Unlock()
	var s *servers.Server
	if link, ok := p["link"].(string); ok && link != "" {
		var err error
		s, err = servers.ParseShareLink(link)
		if err != nil {
			return "", err
		}
	} else if raw, ok := p["server"].(map[string]any); ok {
		buf, _ := json.Marshal(raw)
		var v servers.Server
		if err := json.Unmarshal(buf, &v); err != nil {
			return "", err
		}
		s = &v
	} else {
		return "", fmt.Errorf("mobile: servers.add needs link or server")
	}
	if err := s.Validate(); err != nil {
		return "", err
	}
	s.Normalize()
	if s.ID == "" {
		s.ID = servers.NewID()
	}
	e.serverList = append(e.serverList, s)
	e.saveServers()
	e.emit("event.servers", e.serversSnapshotLocked())
	return mustJSON(s), nil
}

func (e *Engine) updateServer(p map[string]any) (string, error) {
	raw, ok := p["server"].(map[string]any)
	if !ok {
		return "", fmt.Errorf("mobile: servers.update needs server")
	}
	buf, _ := json.Marshal(raw)
	var v servers.Server
	if err := json.Unmarshal(buf, &v); err != nil {
		return "", err
	}
	if err := v.Validate(); err != nil {
		return "", err
	}
	v.Normalize()
	e.mu.Lock()
	defer e.mu.Unlock()
	for i, s := range e.serverList {
		if s.ID == v.ID {
			// Preserve test results across edits (subscription-merge parity).
			v.LatencyMs, v.Health, v.LastTest = s.LatencyMs, s.Health, s.LastTest
			e.serverList[i] = &v
			e.saveServers()
			e.emit("event.servers", e.serversSnapshotLocked())
			return mustJSON(&v), nil
		}
	}
	return "", fmt.Errorf("mobile: server %q not found", v.ID)
}

func (e *Engine) removeServer(id string) (string, error) {
	e.mu.Lock()
	defer e.mu.Unlock()
	if id == e.machine.ServerID() && e.machine.Connected() {
		return "", fmt.Errorf("mobile: Disconnect first")
	}
	for i, s := range e.serverList {
		if s.ID == id {
			if s.SubscriptionID != "" {
				return "", fmt.Errorf("mobile: server belongs to a subscription")
			}
			e.serverList = append(e.serverList[:i], e.serverList[i+1:]...)
			e.saveServers()
			e.emit("event.servers", e.serversSnapshotLocked())
			return `{"ok":true}`, nil
		}
	}
	return "", fmt.Errorf("mobile: server %q not found", id)
}

func (e *Engine) duplicateServer(id string) (string, error) {
	e.mu.Lock()
	defer e.mu.Unlock()
	for _, s := range e.serverList {
		if s.ID == id {
			buf, _ := json.Marshal(s)
			var c servers.Server
			_ = json.Unmarshal(buf, &c)
			c.ID = servers.NewID()
			c.Name += " (copy)"
			e.serverList = append(e.serverList, &c)
			e.saveServers()
			e.emit("event.servers", e.serversSnapshotLocked())
			return mustJSON(&c), nil
		}
	}
	return "", fmt.Errorf("mobile: server %q not found", id)
}

func (e *Engine) exportServer(id string) (string, error) {
	e.mu.Lock()
	defer e.mu.Unlock()
	for _, s := range e.serverList {
		if s.ID == id {
			link, err := servers.ExportShareLink(s)
			if err != nil {
				return "", err
			}
			return mustJSON(map[string]any{"link": link}), nil
		}
	}
	return "", fmt.Errorf("mobile: server %q not found", id)
}

// --- subscriptions ---

func (e *Engine) addSub(name, url string) (string, error) {
	sub := &subscriptions.Subscription{ID: servers.NewID(), Name: name, URL: url, Enabled: true}
	if err := subscriptions.Validate(sub); err != nil {
		return "", err
	}
	e.mu.Lock()
	e.subs = append(e.subs, sub)
	_ = e.store.Save(persistence.DocSubscriptions, &e.subs)
	e.emit("event.subscriptions", e.subsSnapshotLocked())
	e.mu.Unlock()
	if _, err := e.updateSubs(sub.ID); err != nil {
		return mustJSON(sub), err
	}
	return mustJSON(sub), nil
}

func (e *Engine) editSub(p map[string]any) (string, error) {
	id, _ := p["id"].(string)
	e.mu.Lock()
	for _, s := range e.subs {
		if s.ID == id {
			// Validate a candidate copy first: mutating the live
			// subscription before validation left invalid values
			// in place (and persisted by the next unrelated save)
			// when validation rejected the edit.
			candidate := *s
			if v, ok := p["name"].(string); ok && v != "" {
				candidate.Name = v
			}
			if v, ok := p["url"].(string); ok && v != "" {
				candidate.URL = v
			}
			if v, ok := p["enabled"].(bool); ok {
				candidate.Enabled = v
			}
			if v, ok := p["updateIntervalMin"].(float64); ok {
				candidate.UpdateInterval = time.Duration(v) * time.Minute
			}
			if err := subscriptions.Validate(&candidate); err != nil {
				e.mu.Unlock()
				return "", err
			}
			*s = candidate
			_ = e.store.Save(persistence.DocSubscriptions, &e.subs)
			e.emit("event.subscriptions", e.subsSnapshotLocked())
			out := mustJSON(s)
			enabled := s.Enabled
			e.mu.Unlock()
			if enabled {
				if _, err := e.updateSubs(id); err != nil {
					return out, err
				}
			}
			return out, nil
		}
	}
	e.mu.Unlock()
	return "", fmt.Errorf("mobile: subscription %q not found", id)
}

// findSubLocked returns the live subscription with id (e.mu held).
func (e *Engine) findSubLocked(id string) *subscriptions.Subscription {
	for _, s := range e.subs {
		if s.ID == id {
			return s
		}
	}
	return nil
}

// repairSelectionLocked clears a dangling manual selection (e.mu
// held); persists when it changed the selection. AUTO is never
// restored: a cleared selection simply means "pick a server".
func (e *Engine) repairSelectionLocked() {
	if e.sel.ServerID == "" {
		return
	}
	for _, s := range e.serverList {
		if s.ID == e.sel.ServerID {
			return
		}
	}
	e.sel = selection{}
	_ = e.store.Save(persistence.DocSelection, &e.sel)
}

func (e *Engine) removeSub(id string) (string, error) {
	e.mu.Lock()
	defer e.mu.Unlock()
	for i, s := range e.subs {
		if s.ID == id {
			// Never delete the server the live tunnel is using:
			// the tunnel would keep running on a server record
			// that no longer exists (and a later refresh could
			// resurrect it under the same ID).
			if e.machine.Connected() {
				for _, srv := range e.serverList {
					if srv.SubscriptionID == id && srv.ID == e.activeID {
						return "", fmt.Errorf("mobile: subscription contains the connected server; Disconnect first")
					}
				}
			}
			e.subs = append(e.subs[:i], e.subs[i+1:]...)
			var kept []*servers.Server
			for _, srv := range e.serverList {
				if srv.SubscriptionID != id {
					kept = append(kept, srv)
				}
			}
			e.serverList = kept
			e.repairSelectionLocked()
			e.saveServers()
			_ = e.store.Save(persistence.DocSubscriptions, &e.subs)
			e.emit("event.subscriptions", e.subsSnapshotLocked())
			e.emit("event.servers", e.serversSnapshotLocked())
			return `{"ok":true}`, nil
		}
	}
	return "", fmt.Errorf("mobile: subscription %q not found", id)
}

// updateSubs refreshes one (or all, when id == "") subscription(s):
// HTTPS fetch with timeout + 10 MiB cap, plain/base64 parsing,
// userinfo traffic/expiry, merge preserving favorites/custom
// names/IDs/test results. Dials are protected while connected so the
// fetch does not loop into the TUN.
func (e *Engine) updateSubs(id string) (string, error) {
	// Snapshot subscription VALUES under the lock. The fetch runs
	// unlocked for minutes; the previous code carried live pointers
	// and mutated them unlocked, so a concurrent removeSub/editSub
	// raced the writes, and a subscription deleted mid-fetch had
	// its servers merged straight back (resurrected).
	e.mu.Lock()
	var targets []subscriptions.Subscription
	for _, s := range e.subs {
		if (id == "" || s.ID == id) && s.Enabled {
			targets = append(targets, *s)
		}
	}
	protected := e.machine.Connected()
	e.mu.Unlock()
	if len(targets) == 0 {
		return `{"updated":0}`, nil
	}
	fetcher := subscriptions.NewHTTPFetcher(30 * time.Second)
	if protected {
		// While the tunnel is up, subscription fetches must bypass
		// the TUN (control plane must not depend on the data plane it
		// refreshes). Protection is applied per-socket via Control,
		// exactly like SFA's autoDetectInterfaceControl → protect.
		fetcher.Client = protectedHTTPClient(30*time.Second, e.controller.ProtectFd)
	}
	updated := 0
	var firstErr error
	for i := range targets {
		sub := &targets[i]
		st0 := time.Now()
		e.log.Info("mobile: subscription fetch begin name=%q url=%s protected=%v",
			logging.Redact(sub.Name), RedactURL(sub.URL), protected)
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
		res, err := subscriptions.UpdateOne(ctx, fetcher, sub)
		cancel()
		if err != nil {
			if firstErr == nil {
				firstErr = err
			}
			e.log.Warn("mobile: subscription %s update failed: %v", sub.ID, logging.Redact(err.Error()))
			e.mu.Lock()
			if cur := e.findSubLocked(sub.ID); cur != nil {
				cur.LastError = logging.Redact(err.Error())
			}
			e.mu.Unlock()
			continue
		}
		if len(res.Servers) == 0 {
			err := fmt.Errorf("mobile: subscription %s returned no servers", sub.ID)
			if firstErr == nil {
				firstErr = err
			}
			e.mu.Lock()
			if cur := e.findSubLocked(sub.ID); cur != nil {
				cur.LastError = err.Error()
			}
			e.mu.Unlock()
			continue
		}
		for _, s := range res.Servers {
			s.SubscriptionID = sub.ID
		}
		e.mu.Lock()
		cur := e.findSubLocked(sub.ID)
		if cur == nil {
			// Deleted while the fetch was in flight: applying the
			// merge would resurrect the subscription's servers.
			e.log.Warn("mobile: subscription %q removed during refresh; discarding fetch result", logging.Redact(sub.Name))
			e.mu.Unlock()
			continue
		}
		// Apply only fetch metadata to the CURRENT record: user
		// edits made during the fetch (name/url/enabled) win.
		cur.LastError = ""
		cur.LastUpdate = time.Now()
		cur.Traffic = res.Traffic
		cur.ServerCount = len(res.Servers)
		// Membership-preserving merge (Merge alone returns only the
		// fresh servers — assigning it wholesale dropped every
		// other subscription's and all local servers).
		fresh := subscriptions.Merge(e.serverList, res.Servers)
		var next []*servers.Server
		for _, srv := range e.serverList {
			if srv.SubscriptionID != sub.ID {
				next = append(next, srv)
			}
		}
		e.serverList = append(next, fresh...)
		e.repairSelectionLocked()
		e.saveServers()
		e.mu.Unlock()
		updated++
		e.log.Info("mobile: subscription fetch ok name=%q servers=%d in %dms",
			logging.Redact(sub.Name), len(res.Servers), since(st0))
	}
	e.log.Info("mobile: subscription refresh done updated=%d/%d", updated, len(targets))
	e.mu.Lock()
	_ = e.store.Save(persistence.DocSubscriptions, &e.subs)
	e.mu.Unlock()
	e.emit("event.subscriptions", e.subsSnapshot())
	e.emit("event.servers", e.serversSnapshot())
	if updated == 0 && firstErr != nil {
		return mustJSON(map[string]any{"updated": updated}), firstErr
	}
	return mustJSON(map[string]any{"updated": updated}), nil
}

// subsSnapshot copies subscription values under the lock, so JSON
// marshaling (now or later in PollEvents) can never observe a field
// being edited by another call.
func (e *Engine) subsSnapshot() []subscriptions.Subscription {
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.subsSnapshotLocked()
}

func (e *Engine) subsSnapshotLocked() []subscriptions.Subscription {
	out := make([]subscriptions.Subscription, len(e.subs))
	for i, s := range e.subs {
		out[i] = *s
	}
	return out
}

// protectedHTTPClient builds an HTTP client whose sockets bypass the
// VPN via Controller.ProtectFd (VpnService.protect). Used for
// control-plane fetches while the tunnel is up.
func protectedHTTPClient(timeout time.Duration, protect func(fd int32) error) *http.Client {
	transport := &http.Transport{
		DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
			d := net.Dialer{
				Timeout: 30 * time.Second,
				Control: func(_, _ string, c syscall.RawConn) error {
					var ctrlErr error
					_ = c.Control(func(fd uintptr) {
						ctrlErr = protect(int32(fd))
					})
					return ctrlErr
				},
			}
			return d.DialContext(ctx, network, addr)
		},
	}
	return &http.Client{Transport: transport, Timeout: timeout}
}

// --- settings ---

func (e *Engine) updateSettings(payloadJSON string) (string, error) {
	// Partial updates merge onto CURRENT settings (desktop parity):
	// unmarshaling into a zero Settings reset every absent field to
	// zero/defaults, silently discarding untouched values.
	e.mu.Lock()
	next := e.settings
	e.mu.Unlock()
	if err := json.Unmarshal([]byte(payloadJSON), &next); err != nil {
		return "", err
	}
	// Android guardrails (never silently accept desktop-only values):
	// no boot auto-connect, no desktop core/helper paths, no updater
	// channels. UI hides these; the engine enforces them.
	next.AutoConnect = false
	next.CorePath = ""
	next.HelperPath = ""
	next.UpdateChannel = "stable"
	next.UpdateAutoCheck = false
	// Normalize split entries to Android package names BEFORE
	// Conflict/Validate (validate-order bug): desktop exe basenames
	// are dropped (loudly) instead of corrupting the tun inbound,
	// and an all-invalid list must hit the only+empty Conflict
	// rejection below rather than persisting a bricked only+empty
	// that Validate (already ran) would no longer heal.
	if next.SplitMode == settings.SplitBypass || next.SplitMode == settings.SplitOnly {
		norm := apps.NormalizePackageList(next.SplitApps, settings.MaxSplitApps)
		if len(norm) != len(next.SplitApps) {
			e.log.Warn("mobile: dropping %d non-package split entries", len(next.SplitApps)-len(norm))
		}
		next.SplitApps = norm
	}
	if err := next.Conflict(); err != nil {
		return "", err
	}
	// Reject an out-of-range MTU instead of silently normalizing it: an
	// invalid value must never reach the generated tunnel config.
	if err := next.ValidateMTU(); err != nil {
		return "", err
	}
	next.Validate()
	// Persist BEFORE applying (desktop parity): a failed save must
	// leave live settings untouched and be REPORTED — the UI applies
	// the returned settings, so a swallowed failure showed a success
	// state a restart would silently revert (bug29 mobile half).
	if err := e.store.Save(persistence.DocSettings, &next); err != nil {
		return "", err
	}
	e.mu.Lock()
	e.settings = next
	e.mu.Unlock()
	return mustJSON(next), nil
}

// --- stats / lockdown ---

func (e *Engine) statsGet() string {
	// Shape matches TrafficStats.fromJson (upRate/downRate keys); the
	// desktop daemon speaks the same shape over IPC.
	raw, err := e.controller.FetchStats()
	connected := e.machine.Connected()
	// One consistent snapshot: the health loop updates these counters
	// concurrently with this 1 Hz poll.
	e.statsMu.Lock()
	sessionUp, sessionDown := e.sessionUp, e.sessionDown
	lastUp, lastDown := e.lastUp, e.lastDown
	var durMs int64
	if connected && !e.connectAt.IsZero() {
		durMs = time.Since(e.connectAt).Milliseconds()
	}
	e.statsMu.Unlock()
	if err != nil || !connected {
		return mustJSON(map[string]any{
			"connected": connected,
			"upRate":    0, "downRate": 0,
			"upTotal": sessionUp, "downTotal": sessionDown,
			"durationMs": durMs,
		})
	}
	var snap StatsSnapshot
	if err := json.Unmarshal([]byte(raw), &snap); err != nil {
		return mustJSON(map[string]any{"connected": connected, "upRate": 0, "downRate": 0, "upTotal": sessionUp, "downTotal": sessionDown, "durationMs": durMs})
	}
	// Clamp negative deltas (core restarted between samples): the
	// new core's counters legitimately sit below the old baseline.
	upDelta := snap.UpTotal - lastUp
	if upDelta < 0 {
		upDelta = 0
	}
	downDelta := snap.DownTotal - lastDown
	if downDelta < 0 {
		downDelta = 0
	}
	return mustJSON(map[string]any{
		"connected": connected,
		"upRate":    snap.Up, "downRate": snap.Down,
		"upTotal":    sessionUp + upDelta,
		"downTotal":  sessionDown + downDelta,
		"durationMs": durMs,
	})
}

// lockdownStatus reports the honest Android kill-switch posture:
//   - bypassAllowed=false always (VpnService.Builder.setAllowBypass is
//     never enabled — no app may route around the TUN while connected);
//   - systemLockdown is OS-controlled (Always-on VPN + "Block
//     connections without VPN" in system settings). The app cannot
//     enable it programmatically, so the UI must present it as a
//     user action, never as an app toggle that "just works".
//   - There is NO app-level firewall kill switch on Android
//     (killSwitchArmed is always false — the previous
//     ks&&Connected value claimed lockdown that does not exist).
//     When settings.killSwitch is on, the engine's only enforcement
//     is reconnect-on-drop: an unexpected drop goes to reconnecting
//     (never silently bare) until the user disconnects. Between the
//     drop and the next tunnel, traffic CAN egress direct — only
//     the OS lockdown above closes that gap.
func (e *Engine) lockdownStatus() string {
	e.mu.Lock()
	ks := e.settings.KillSwitch
	e.mu.Unlock()
	return mustJSON(map[string]any{
		"bypassAllowed":     false,
		"systemLockdown":    "os-controlled",
		"reconnectOnDrop":   ks,
		"killSwitchArmed":   false,
		"appKillSwitch":     "not-enforced (reconnect-on-drop only; enable OS 'Block connections without VPN' for a real kill switch)",
		"setBlockingIsNotA": "kill switch (it only selects blocking TUN reads)",
	})
}

// probeClient dials WITHOUT protection so health probes must traverse
// the VPN TUN into sing-box: a black-holed tunnel fails the probe
// instead of showing fake health.
func probeClient() *http.Client {
	return &http.Client{Timeout: 10 * time.Second}
}

// protectedClient returns an HTTP client whose dials bypass the VPN
// (for control-plane probes while connected).
