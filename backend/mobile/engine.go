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
	"connective/backend/internal/backup"
	"connective/backend/internal/configgen"
	"connective/backend/internal/connection"
	"connective/backend/internal/logging"
	"connective/backend/internal/monitor"
	"connective/backend/internal/persistence"
	"connective/backend/internal/platform"
	"connective/backend/internal/rulesets"
	"connective/backend/internal/servers"
	"connective/backend/internal/settings"
	"connective/backend/internal/stats"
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
	// (VpnService.protect) for server tests and direct refreshes.
	ProtectFd(fd int32) error
	// BindVPNFd pins subscription sockets to the active Android VPN. A
	// disappearing tunnel must fail the request rather than use the uplink.
	BindVPNFd(fd int32) error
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

	mu              sync.Mutex
	settingsWriteMu sync.Mutex
	settings        settings.Settings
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
	// Network callbacks and stop requests must be able to interrupt a
	// slow verification even while connect or recovery owns connMu.
	networkMu        sync.Mutex
	session          context.Context
	cancelSession    context.CancelFunc
	cancelHandover   context.CancelFunc
	cancelVerify     context.CancelFunc
	refreshes        map[context.Context]context.CancelFunc
	offline          bool
	recoveryAttempts int
	uplinkMTU        atomic.Int32
	lastUp           int64
	lastDown         int64
	lastStatsAt      time.Time
	sessionUp        int64
	sessionDown      int64
	stopHealth       context.CancelFunc
	healthGen        atomic.Int64
	tests            tester.Runner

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
// desktop fallback. Launch and reboot are managed separately by Android.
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
	if err := store.RecoverRestore(); err != nil {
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
	return e, nil
}

func (e *Engine) load() {
	var st settings.Settings
	if ok, _ := e.store.Load(persistence.DocSettings, &st); ok {
		if st.KillSwitch {
			st.KillSwitch = false
			st.ReconnectOnDrop = true
			_ = e.store.Save(persistence.DocSettings, &st)
		}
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
	tester.ResetLegacy(e.serverList)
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
	case "connection.probe":
		if !e.machine.Connected() {
			return "false", nil
		}
		ctx, cancel := context.WithTimeout(context.Background(), 7*time.Second)
		defer cancel()
		return mustJSON(monitor.ProbeURLs(ctx, "", e.probeURLs(), 7*time.Second) == nil && e.machine.Connected()), nil
	case "backup.snapshot":
		e.mu.Lock()
		defer e.mu.Unlock()
		return mustJSON(backup.Records{Servers: e.serverList, Subs: e.subs, Selected: e.sel.ServerID, Settings: e.settings}), nil
	case "backup.restore":
		if !e.connMu.TryLock() {
			return "", fmt.Errorf("connection change in progress")
		}
		defer e.connMu.Unlock()
		e.settingsWriteMu.Lock()
		defer e.settingsWriteMu.Unlock()
		e.mu.Lock()
		defer e.mu.Unlock()
		current := backup.Records{Servers: e.serverList, Subs: e.subs, Selected: e.sel.ServerID, Settings: e.settings}
		next, err := backup.Restore(e.store, current, []byte(payloadJSON), true)
		if err != nil {
			return "", err
		}
		e.serverList, e.subs, e.sel.ServerID, e.settings = next.Servers, next.Subs, next.Selected, next.Settings
		e.emit("event.servers", e.serversSnapshotLocked())
		e.emit("event.subscriptions", e.subsSnapshotLocked())
		return "true", nil
	case "connection.connect":
		return e.Connect(str("serverId"))
	case "connection.disconnect":
		return e.Disconnect()
	case "connection.cancelPending":
		e.networkMu.Lock()
		e.cancelRefreshesLocked()
		if busy(e.machine.State()) && e.cancelSession != nil {
			e.cancelSession()
		}
		e.networkMu.Unlock()
		return `{}`, nil
	case "servers.list":
		return mustJSON(e.serversSnapshot()), nil
	case "apps.hosts":
		e.connMu.Lock()
		cfg := e.activeCfg
		e.connMu.Unlock()
		var active struct {
			Experimental struct {
				Clash struct {
					Address string `json:"external_controller"`
					Secret  string
				} `json:"clash_api"`
			}
		}
		if !e.machine.Connected() || json.Unmarshal([]byte(cfg), &active) != nil {
			return "", fmt.Errorf("connect first")
		}
		api := active.Experimental.Clash
		_, port, _ := net.SplitHostPort(api.Address)
		n, err := strconv.Atoi(port)
		if err != nil || api.Secret == "" {
			return "", fmt.Errorf("connection data unavailable")
		}
		hosts, err := stats.New(n, api.Secret).AppHosts(context.Background(), str("app"), true)
		return mustJSON(hosts), err
	case "servers.select":
		return e.selectServer(str("serverId"))
	case "servers.test":
		var req tester.Request
		if err := json.Unmarshal([]byte(payloadJSON), &req); err != nil {
			return "", err
		}
		return e.testServers(req)
	case "servers.cancelTest":
		e.mu.Lock()
		e.tests.CancelRun(str("runId"))
		e.mu.Unlock()
		return `{}`, nil
	case "servers.add":
		return e.addServer(p)
	case "servers.import":
		return e.importServers(str("text"))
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
		var req struct {
			Interval int   `json:"updateIntervalMin"`
			Enabled  *bool `json:"enabled"`
		}
		if json.Unmarshal([]byte(payloadJSON), &req) != nil || req.Interval < 0 || req.Interval > 525600 {
			return "", fmt.Errorf("invalid refresh interval")
		}
		return e.addSub(str("name"), str("url"), str("userAgent"), req.Interval, req.Enabled == nil || *req.Enabled)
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
	if e.machine.Connected() {
		return "", fmt.Errorf("mobile: already connected")
	}
	if busy(e.machine.State()) {
		return "", fmt.Errorf("mobile: busy: %s", e.machine.State())
	}
	e.cancelTests()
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
				copy := *s
				target = &copy
				break
			}
		}
	}
	if target != nil {
		e.sel = selection{ServerID: wanted}
		_ = e.store.Save(persistence.DocSelection, &e.sel)
	}
	e.mu.Unlock()
	if wanted == "" || wanted == "auto" {
		return "", fmt.Errorf("mobile: no server selected: pick a server first")
	}
	if target == nil {
		return "", fmt.Errorf("mobile: server %q not found", wanted)
	}
	e.tunEstablished, e.verifySucceeded = false, false
	e.cancelConnection()
	ctx, cancel := context.WithCancel(context.Background())
	e.networkMu.Lock()
	e.session, e.cancelSession = ctx, cancel
	e.offline = false
	e.recoveryAttempts = 0
	e.cancelHandover = nil
	e.networkMu.Unlock()
	if err := e.machine.Transition(connection.StSelecting, "manual connect"); err != nil {
		cancel()
		e.settleErrorLocked(err.Error())
		return "", err
	}
	e.mu.Lock()
	budget := e.settings.ConnectBudget()
	e.mu.Unlock()
	attempt, done := context.WithTimeout(ctx, budget)
	defer done()
	if _, err := e.tryConnectCandidate(attempt, target); err != nil {
		cancel()
		return "", err
	}
	return e.stateGet(), nil
}

// tryConnectCandidate runs one full connect attempt for the manually
// chosen target: connecting -> starting-core -> initializing-tun ->
// applying-routing -> connected. On failure the machine is parked in
// error with the core cleaned up; no other server is attempted.
func (e *Engine) tryConnectCandidate(ctx context.Context, target *servers.Server) (string, error) {
	e.log.Info("mobile: connect attempt target %s", serverSummary(target))
	if err := e.machine.Transition(connection.StConnecting, target.DisplayName()); err != nil {
		e.settleErrorLocked(err.Error())
		return "", err
	}
	e.machine.SetServer(target.ID)
	e.activeID = target.ID

	cfg, err := e.buildConfig(ctx, target)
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
	e.networkMu.Lock()
	verifyCtx, cancelVerify := context.WithCancel(ctx)
	e.cancelVerify = cancelVerify
	err = e.machine.Transition(connection.StApplyingRouting, "verify traffic")
	if err == nil && e.offline {
		_ = e.machine.Transition(connection.StReconnecting, "network lost")
		cancelVerify()
	}
	e.networkMu.Unlock()
	if err != nil {
		cancelVerify()
		e.cleanupCoreLocked()
		e.activeCfg = ""
		e.settleErrorLocked(err.Error())
		return "", err
	}
	v0 := time.Now()
	e.log.Info("mobile: traffic verification begin url=%s (unprotected dial, must traverse TUN)", RedactURL(e.verifyURL()))
	err = e.verifyTraffic(verifyCtx)
	cancelVerify()
	// A lost link during verification hands ownership of the established
	// TUN to recovery. Never publish a late success for the old link.
	e.networkMu.Lock()
	e.cancelVerify = nil
	handover := e.machine.State() == connection.StReconnecting
	if !handover && err == nil {
		err = ctx.Err()
		if err == nil {
			err = e.machine.Transition(connection.StConnected, target.DisplayName())
		}
	}
	if !handover && err != nil {
		// Retire the session before releasing the callback lock so a
		// late replacement cannot queue recovery during cleanup.
		e.cancelSession()
	}
	e.networkMu.Unlock()
	if !handover && err != nil {
		e.cleanupCoreLocked()
		e.activeCfg = ""
		if errors.Is(err, context.Canceled) {
			e.machine.Reset("connect cancelled")
			return "", context.Canceled
		}
		e.log.Error("mobile: traffic verification failed: %v", err)
		_ = e.machine.Transition(connection.StError, "traffic verification failed")
		derr := fmt.Errorf("mobile: connected but no traffic flowed: %w", err)
		e.log.Error("mobile: CONNECT FAILED %s", e.failContext("verify-traffic", derr, false))
		return "", derr
	}
	e.statsMu.Lock()
	e.connectAt = time.Now()
	e.sessionUp, e.sessionDown = 0, 0
	// Drop the previous core's counters before accepting a new sample.
	e.lastUp, e.lastDown = 0, 0
	e.lastStatsAt = time.Time{}
	e.statsMu.Unlock()
	if !handover {
		e.verifySucceeded = true
		e.log.Info("mobile: traffic verification SUCCEEDED in %dms (real tunneled traffic)", since(v0))
		e.startHealth()
	}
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

// SetUplinkMTU records the current physical network's LinkProperties MTU.
func (e *Engine) SetUplinkMTU(mtu int32) { e.uplinkMTU.Store(mtu) }

// buildConfig renders the manual default and optional app overrides.
func (e *Engine) buildConfig(ctx context.Context, target *servers.Server) ([]byte, error) {
	e.mu.Lock()
	st := e.settings
	appRoutes, err := configgen.ResolveApps(st, e.serverList, true)
	e.mu.Unlock()
	if err != nil {
		return nil, err
	}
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
		ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
		if err := rulesets.Ensure(ctx, ruleSetDir, rulesets.IranSources); err != nil {
			e.log.Warn("mobile: iran rule-set seeds: %v", err)
		}
		cancel()
	}
	hosts := []string{target.Address}
	for _, r := range appRoutes {
		hosts = append(hosts, r.Server.Address)
	}
	pins := serverPins(ctx, hosts, net.DefaultResolver.LookupIP, e.log)
	if err := ctx.Err(); err != nil {
		return nil, err
	}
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
	if st.AutoMTU {
		st.MTU = int(e.uplinkMTU.Load())
		if st.MTU < settings.MinMTU || st.MTU > settings.MaxMTU {
			st.MTU = settings.DefaultMTU
		}
	}
	opts := configgen.AndroidOptions{
		AppRoutes: appRoutes,
		Network:   st.Advanced,
		Mode:      mode,
		// Avoid a JNI callback and disk log for every routed connection.
		LogLevel:    st.CoreLogLevel(),
		ClashPort:   st.ClashAPIPort,
		ClashSecret: clashSecret,
		MTU:         st.MTU,
		ServerPins:  pins,
		DNSMode:     st.DNSMode,
		RuleSetDir:  ruleSetDir,
		Split:       configgen.AndroidSplit{Mode: splitModeOrOff(st.SplitMode), Packages: pkgs},
		DomainRules: st.DomainRules,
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
func (e *Engine) verifyTraffic(ctx context.Context) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	var err error
	for attempt := 1; attempt <= 3; attempt++ {
		if attempt > 1 {
			select {
			case <-ctx.Done():
				return ctx.Err()
			case <-time.After(3 * time.Second):
			}
		}
		err = monitor.ProbeURLs(ctx, "", e.probeURLs(), 10*time.Second)
		if ctx.Err() != nil {
			return ctx.Err()
		}
		if err == nil {
			if attempt > 1 {
				e.log.Info("mobile: traffic verification SUCCEEDED on attempt %d", attempt)
			}
			return nil
		}
		e.log.Warn("mobile: traffic verification attempt %d/3 failed: %v", attempt, err)
	}
	return err
}

func (e *Engine) cancelConnection() {
	e.networkMu.Lock()
	defer e.networkMu.Unlock()
	e.cancelRefreshesLocked()
	if e.cancelSession != nil {
		e.cancelSession()
	}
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
	e.cancelTests()
	e.cancelConnection()
	e.connMu.Lock()
	defer e.connMu.Unlock()
	e.cancelConnection()
	e.stopHealthLocked()
	st := e.machine.State()
	if st == connection.StDisconnected {
		e.log.Debug("mobile: disconnect requested while already disconnected")
		return e.stateGet(), nil
	}
	if busy(st) && st != connection.StReconnecting {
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
	e.cancelTests()
	e.cancelConnection()
	e.connMu.Lock()
	defer e.connMu.Unlock()
	e.cancelConnection()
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

// Keep the existing TUN while offline. Only an actual replacement
// network can establish a new one. A newer callback supersedes any
// pending restart, including one still verifying the previous link.
func (e *Engine) OnNetworkChanged(available bool) string {
	e.cancelTests()
	e.log.Info("mobile: underlying network changed available=%v state=%s", available, e.machine.State())
	e.networkMu.Lock()
	e.cancelRefreshesLocked()
	if e.session != nil && e.session.Err() == nil {
		e.offline = !available
		if e.machine.Connected() || e.machine.State() == connection.StApplyingRouting {
			if e.cancelVerify != nil {
				e.cancelVerify()
			}
			reason := "network lost"
			if available {
				reason = "network handover"
			}
			_ = e.machine.Transition(connection.StReconnecting, reason)
		}
		if e.machine.State() == connection.StReconnecting {
			e.scheduleRecoveryLocked(350 * time.Millisecond)
		}
	}
	e.networkMu.Unlock()
	return e.stateGet()
}

// Caller holds networkMu. A link change replaces any pending retry, and
// an offline session keeps its VPN routes until a new network appears.
func (e *Engine) scheduleRecoveryLocked(delay time.Duration) {
	if e.cancelHandover != nil {
		e.cancelHandover()
		e.cancelHandover = nil
	}
	if !e.offline {
		ctx, cancel := context.WithCancel(e.session)
		e.cancelHandover = cancel
		go e.recover(ctx, delay)
	}
}

func (e *Engine) recover(ctx context.Context, delay time.Duration) {
	select {
	case <-ctx.Done():
		return
	case <-time.After(delay):
	}
	e.connMu.Lock()
	defer e.connMu.Unlock()
	if ctx.Err() != nil || e.machine.State() != connection.StReconnecting {
		return
	}
	e.mu.Lock()
	budget := e.settings.ConnectBudget()
	e.mu.Unlock()
	attempt, done := context.WithTimeout(ctx, budget)
	defer done()
	e.recoveryAttempts++
	e.stopHealthLocked()
	e.verifySucceeded = false
	if e.activeCfg == "" {
		e.cleanupCoreLocked()
		e.machine.Reset("no session to recover")
		return
	}
	// Keep the Android TUN installed during resolution and reload. libbox
	// closes its duplicate fd, and openTun replaces the service's original
	// only after Android establishes the successor. StopCore would release
	// the routes and let apps use the physical network in the meantime.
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
		if rebuilt, berr := e.buildConfig(attempt, target); berr == nil {
			cfg = string(rebuilt)
		} else {
			e.log.Warn("mobile: recover config rebuild failed (%v), reusing previous config", berr)
		}
	}
	if ctx.Err() != nil {
		return
	}
	if attempt.Err() != nil {
		e.recoveryFailed(ctx, "configure", attempt.Err())
		return
	}
	t0 := time.Now()
	if err := e.controller.StartCore(cfg); err != nil {
		e.recoveryFailed(ctx, "restart", err)
		return
	}
	e.libboxRunning = true
	e.activeCfg = cfg
	e.log.Info("mobile: recovery core restarted in %dms", since(t0))
	e.rebaselineStats()
	e.tunEstablished = true
	if err := e.verifyTraffic(attempt); err != nil {
		e.recoveryFailed(ctx, "verify", err)
		return
	}
	e.networkMu.Lock()
	defer e.networkMu.Unlock()
	if ctx.Err() != nil {
		return
	}
	e.verifySucceeded = true
	e.recoveryAttempts = 0
	_ = e.machine.Transition(connection.StConnected, "recovered on new network")
	e.log.Info("mobile: RECOVER SUCCEEDED in %dms", since(t0))
	e.startHealth()
}

func (e *Engine) reconnectOnDrop() bool {
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.settings.ReconnectOnDrop
}

// A superseding handover or retry still needs the saved config and VPN fd.
func (e *Engine) recoveryFailed(ctx context.Context, phase string, err error) {
	e.mu.Lock()
	st := e.settings
	e.mu.Unlock()
	retry := st.ReconnectOnDrop && (st.RetryLimit == 0 || e.recoveryAttempts < st.RetryLimit)
	e.networkMu.Lock()
	if ctx.Err() != nil {
		e.networkMu.Unlock()
		return
	}
	if retry {
		delay := st.RetryDelay(15 * time.Second)
		e.scheduleRecoveryLocked(delay)
		e.networkMu.Unlock()
		e.log.Warn("mobile: recovery failed during %s, retaining VPN and retrying in %s: %v", phase, delay, err)
		return
	}
	e.cancelSession()
	e.activeCfg = ""
	_ = e.machine.Transition(connection.StError, "network recovery failed: "+phase)
	e.networkMu.Unlock()
	e.cleanupCoreLocked()
	e.log.Error("mobile: RECOVER FAILED %s", e.failContext("recover-"+phase, err, false))
}

// --- health ---

// startHealth launches the background health loops: a proxy probe
// each HealthIntervalSec (default 30s) plus a decoupled 2s stats
// ticker emitting event.stats (the UI renders live rates from those
// events; at the 30s probe cadence rates were useless). Stats
// fetching lives ONLY in the ticker so session totals are mutated
// exactly once per sample.
func (e *Engine) startHealth() {
	e.stopHealthLocked()
	gen := e.healthGen.Add(1)
	ctx, cancel := context.WithCancel(e.session)
	e.stopHealth = cancel
	stop := ctx.Done()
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
					e.connMu.Lock()
					if ctx.Err() == nil && e.machine.Connected() {
						e.applyStatsSample(snap)
					}
					e.connMu.Unlock()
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
				if err := e.healthTick(ctx); err != nil {
					fail++
					e.log.Warn("mobile: health tick failed (%d): %v", fail, err)
					if e.applyHealthFailures(ctx, fail) {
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
		e.stopHealth()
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
func (e *Engine) healthTick(ctx context.Context) error {
	t0 := time.Now()
	err := monitor.ProbeURLs(ctx, "", e.probeURLs(), 8*time.Second)
	if err != nil {
		e.log.Warn("mobile: health probe failed after %dms: %v", since(t0), err)
		return err
	}
	e.log.Debug("mobile: health probe ok in %dms", since(t0))
	return nil
}

// A confirmed drop ends this health loop. Reconnect on drop keeps the
// TUN installed and retries the same server. Otherwise report failure.
func (e *Engine) applyHealthFailures(ctx context.Context, fail int) bool {
	e.mu.Lock()
	threshold := e.settings.Threshold(3)
	e.mu.Unlock()
	if fail < threshold {
		return false
	}
	e.connMu.Lock()
	defer e.connMu.Unlock()
	retry := e.reconnectOnDrop()
	e.networkMu.Lock()
	if ctx.Err() != nil || !e.machine.Connected() {
		e.networkMu.Unlock()
		// Someone else (recover, disconnect) owns the machine now;
		// stand down.
		return true
	}
	e.cancelRefreshesLocked()
	if retry {
		e.stopHealthLocked()
		_ = e.machine.Transition(connection.StReconnecting, "health probe failed")
		e.scheduleRecoveryLocked(0)
		e.networkMu.Unlock()
		return true
	}
	e.log.Error("mobile: health confirmed dead on %s, moving to error on the same server; no failover, reconnect manually", e.activeID)
	e.cancelSession()
	_ = e.machine.Transition(connection.StError, "health probe failed: connection dead")
	e.networkMu.Unlock()
	e.cleanupCoreLocked()
	e.activeID, e.activeCfg = "", ""
	e.stopHealthLocked()
	return true
}

// --- servers ---

func (e *Engine) cancelTests() {
	e.mu.Lock()
	e.tests.Cancel()
	e.mu.Unlock()
}

func (e *Engine) testServers(req tester.Request) (string, error) {
	if !e.connMu.TryLock() {
		return "", fmt.Errorf("mobile: connection changing")
	}
	defer e.connMu.Unlock()
	if busy(e.machine.State()) {
		return "", fmt.Errorf("mobile: busy: %s", e.machine.State())
	}
	var control tester.Control
	if e.machine.Connected() {
		control = func(_, _ string, c syscall.RawConn) error {
			var protectErr error
			if err := c.Control(func(fd uintptr) { protectErr = e.controller.ProtectFd(int32(fd)) }); err != nil {
				return fmt.Errorf("%w: %v", tester.ErrUplink, err)
			}
			if protectErr != nil {
				return fmt.Errorf("%w: %v", tester.ErrUplink, protectErr)
			}
			return nil
		}
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	if err := e.tests.Start(&e.mu, req, &e.serverList, e.settings, control, e.emit, e.saveServers); err != nil {
		return "", err
	}
	return `{"started":true}`, nil
}

func (e *Engine) importServers(text string) (string, error) {
	batch, err := servers.ParseManualLinks(text)
	if err != nil {
		return "", err
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	rows, result := batch.AppendTo(e.serverList, e.settings.KeepDuplicates)
	if result.Added > 0 {
		if err := e.store.Save(persistence.DocServers, &rows); err != nil {
			return "", err
		}
		e.serverList = rows
		e.emit("event.servers", e.serversSnapshotLocked())
	}
	return mustJSON(result), nil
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
			v.CopyTestsFrom(s)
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

func (e *Engine) addSub(name, url, agent string, interval int, enabled bool) (string, error) {
	sub := &subscriptions.Subscription{ID: servers.NewID(), Name: name, URL: url, Enabled: enabled, UserAgent: agent, UpdateInterval: time.Duration(interval) * time.Minute}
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
				if v < 0 || v > 525600 {
					e.mu.Unlock()
					return "", fmt.Errorf("invalid subscription interval")
				}
				candidate.UpdateInterval = time.Duration(v) * time.Minute
			}
			if v, ok := p["userAgent"].(string); ok {
				candidate.UserAgent = v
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

// A handover can replace the VPN without ending the session. Also interrupt
// fetches before a queued disconnect on Android's serial backend executor.
func (e *Engine) cancelRefreshesLocked() {
	for _, cancel := range e.refreshes {
		cancel()
	}
}

func (e *Engine) refreshContext(vpn bool) (context.Context, context.CancelFunc, error) {
	e.networkMu.Lock()
	defer e.networkMu.Unlock()
	parent := context.Background()
	if vpn {
		if e.session == nil || e.session.Err() != nil || !e.machine.Connected() {
			return nil, nil, fmt.Errorf("subscription refresh requires a connected VPN")
		}
		parent = e.session
	}
	ctx, cancel := context.WithCancel(parent)
	if e.refreshes == nil {
		e.refreshes = make(map[context.Context]context.CancelFunc)
	}
	e.refreshes[ctx] = cancel
	return ctx, func() {
		cancel()
		e.networkMu.Lock()
		delete(e.refreshes, ctx)
		e.networkMu.Unlock()
	}, nil
}

// updateSubs refreshes one (or all, when id == "") subscription(s):
// HTTPS fetch with timeout + 10 MiB cap, plain/base64 parsing,
// userinfo traffic/expiry, merge preserving favorites/custom
// names/IDs/test results. Refreshes follow the same VPN policy as apps.
func (e *Engine) updateSubs(id string) (string, error) {
	// Snapshot subscription VALUES under the lock. The fetch runs
	// unlocked for minutes; the previous code carried live pointers
	// and mutated them unlocked, so a concurrent removeSub/editSub
	// raced the writes, and a subscription deleted mid-fetch had
	// its servers merged straight back (resurrected).
	e.mu.Lock()
	var targets []subscriptions.Subscription
	policy := e.settings.Advanced
	for _, s := range e.subs {
		if (id == "" || s.ID == id) && s.Enabled {
			targets = append(targets, *s)
		}
	}
	e.mu.Unlock()
	if len(targets) == 0 {
		return `{"updated":0}`, nil
	}
	fetcher := subscriptions.NewHTTPFetcher(30 * time.Second)
	fetcher.KeepDuplicates = policy.KeepDuplicates
	// A pooled connection from before VPN establishment could still be direct.
	fetcher.Client.Transport = &http.Transport{DisableKeepAlives: true}
	parent, finish, err := e.refreshContext(policy.SubRoute == "vpn")
	if err != nil {
		return "", err
	}
	defer finish()
	var bind func(int32) error
	if policy.SubRoute == "vpn" {
		bind = func(fd int32) error {
			if parent.Err() != nil || !e.machine.Connected() {
				return fmt.Errorf("VPN unavailable during subscription refresh")
			}
			return e.controller.BindVPNFd(fd)
		}
	} else if policy.SubRoute == "direct" {
		bind = func(fd int32) error {
			if st := e.machine.State(); st == connection.StDisconnected || st == connection.StError {
				return nil
			}
			return e.controller.ProtectFd(fd)
		}
	}
	if bind != nil {
		fetcher.BindSockets(func(_, _ string, c syscall.RawConn) error {
			var err error
			if outer := c.Control(func(fd uintptr) { err = bind(int32(fd)) }); outer != nil {
				return outer
			}
			return err
		})
	}
	updated := 0
	var firstErr error
	for i := range targets {
		sub := &targets[i]
		st0 := time.Now()
		e.log.Info("mobile: subscription fetch begin name=%q url=%s",
			logging.Redact(sub.Name), RedactURL(sub.URL))
		ctx, cancel := context.WithTimeout(parent, 5*time.Minute)
		res, err := subscriptions.UpdateOne(ctx, fetcher, sub)
		cancel()
		if parent.Err() != nil {
			firstErr = parent.Err()
			break // Keep the previous subscription and its last error intact.
		}
		if err != nil {
			if firstErr == nil {
				firstErr = err
			}
			e.log.Warn("mobile: subscription %s update failed: %v", sub.ID, logging.Redact(err.Error()))
			e.mu.Lock()
			if cur := e.findSubLocked(sub.ID); cur != nil && cur.Enabled && cur.URL == sub.URL && cur.UserAgent == sub.UserAgent {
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
			if cur := e.findSubLocked(sub.ID); cur != nil && cur.Enabled && cur.URL == sub.URL && cur.UserAgent == sub.UserAgent {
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
		if cur == nil || !cur.Enabled || cur.URL != sub.URL || cur.UserAgent != sub.UserAgent {
			// Deleted while the fetch was in flight: applying the
			// merge would resurrect the subscription's servers.
			e.log.Warn("mobile: subscription %s changed during refresh; discarding fetch result", sub.ID)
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
	e.emit("event.servers", e.serversSnapshot())
	e.emit("event.subscriptions", e.subsSnapshot())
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

// --- settings ---

func (e *Engine) updateSettings(payloadJSON string) (string, error) {
	e.settingsWriteMu.Lock()
	defer e.settingsWriteMu.Unlock()
	// Partial updates merge onto CURRENT settings (desktop parity):
	// unmarshaling into a zero Settings reset every absent field to
	// zero/defaults, silently discarding untouched values.
	e.mu.Lock()
	next := e.settings
	next.DomainRules = append([]string(nil), next.DomainRules...)
	next.SplitApps = append([]string(nil), next.SplitApps...)
	next.AppRoutes = append([]settings.AppRoute(nil), next.AppRoutes...)
	e.mu.Unlock()
	if err := json.Unmarshal([]byte(payloadJSON), &next); err != nil {
		return "", err
	}
	// Migrate clients that still send the old reconnect flag.
	if next.KillSwitch {
		next.ReconnectOnDrop = true
		next.KillSwitch = false
	}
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
	e.mu.Lock()
	routeErr := configgen.CheckAppUpdate(e.settings, next, e.serverList, true)
	e.mu.Unlock()
	if routeErr != nil {
		return "", routeErr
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
//   - bypassAllowed=false means Builder.allowBypass is never enabled.
//     Explicit per-app exclusions and direct routing rules still apply.
//   - systemLockdown is OS-controlled (Always-on VPN + "Block
//     connections without VPN" in system settings). The app cannot
//     enable it programmatically, so the UI must present it as a
//     user action, never as an app toggle that "just works".
//   - There is NO app-level firewall kill switch on Android
//     (killSwitchArmed is always false — the previous
//     ks&&Connected value claimed lockdown that does not exist).
//     Reconnect on drop keeps the existing TUN during retries. Only OS
//     lockdown can block traffic after revocation or process death.
func (e *Engine) lockdownStatus() string {
	return mustJSON(map[string]any{
		"bypassAllowed":     false,
		"systemLockdown":    "os-controlled",
		"reconnectOnDrop":   e.reconnectOnDrop(),
		"killSwitchArmed":   false,
		"appKillSwitch":     "not-enforced (reconnect-on-drop only; enable OS 'Block connections without VPN' for a real kill switch)",
		"setBlockingIsNotA": "kill switch (it only selects blocking TUN reads)",
	})
}
