// Command connectived is the Connective backend daemon: it owns the
// connection state machine, subscriptions, servers, core supervision,
// health monitoring and the IPC endpoint the Flutter UI talks to.
// There is no AUTO/best-server mode: the user picks a server and the
// daemon connects to exactly that server, and stays there. The UI and daemon run unprivileged; TUN/firewall syscalls execute
// in connective-helper, elevated by polkit, opt-in sudo or Windows UAC.
package main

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
	"net/url"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"connective/backend/internal/apps"
	"connective/backend/internal/backup"
	"connective/backend/internal/configgen"
	"connective/backend/internal/connection"
	"connective/backend/internal/core"
	"connective/backend/internal/dns"
	"connective/backend/internal/ipc"
	"connective/backend/internal/logging"
	"connective/backend/internal/monitor"
	"connective/backend/internal/persistence"
	"connective/backend/internal/platform"
	"connective/backend/internal/routing"
	"connective/backend/internal/rulesets"
	"connective/backend/internal/servers"
	"connective/backend/internal/settings"
	"connective/backend/internal/stats"
	"connective/backend/internal/subscriptions"
	"connective/backend/internal/sysproxy"
	"connective/backend/internal/tester"
	"connective/backend/internal/update"
	controlpkg "github.com/sagernet/sing/common/control"
)

// selection persists the user's single manual server choice. The old
// AUTO selection is gone: a legacy document {"auto":true} loads as an
// empty selection (connect then asks the user to pick a server), and
// {"auto":false,"serverId":"x"} keeps working as choice "x".
type selection struct {
	ServerID string `json:"serverId,omitempty"`
}

// Daemon aggregates backend state. connMu serializes connect/disconnect
// so duplicate simultaneous connections are impossible.
type Daemon struct {
	log *logging.Logger
	// logFile persists INFO+ entries across daemon restarts; seeded
	// into the ring at boot and appended via the log sink (see
	// log_persist.go). May be nil in tests.
	logFile  *daemonLogFile
	coreLogs coreLogWindow
	store    *persistence.Store
	sudo     *sudoPreference
	dataDir  string
	machine  *connection.Machine

	mu         sync.Mutex
	settings   settings.Settings
	subs       []*subscriptions.Subscription
	serverList []*servers.Server
	sel        selection
	upd        *update.Manager
	// appliedKill/appliedTun record what the daemon actually enforced
	// (kill switch table, TUN device) — never the current settings,
	// which the user may have edited mid-session. Persisted to
	// applied.json so an unclean shutdown is reconciled at next boot.
	appliedKill bool
	appliedTun  bool

	connMu sync.Mutex
	tests  tester.Runner
	// sysproxyMgr applies the OS system proxy in proxy-only mode
	// (TUN off); nil in tests that do not exercise it.
	sysproxyMgr sysproxy.Manager
	// connCancel cancels the in-flight connectLocked (overall budget
	// or a Disconnect request); guarded by connCancelMu because
	// Disconnect reads it BEFORE taking connMu (which the connect
	// holds for its whole duration).
	connCancelMu sync.Mutex
	connCancel   context.CancelFunc
	closing      bool // guarded by connCancelMu; reject late or queued connects
	coreMgr      *core.Manager
	// lastCorePid is the most recently stopped core's PID (connMu-held
	// paths only): disconnect verifies it is really gone instead of
	// reporting success over a still-running elevated core whose
	// helper stop failed (e.g. authorization declined).
	lastCorePid int
	// lastCorePidStart is lastCorePid's start-time identity captured
	// at stop: a recycled pid (different start time) must not read
	// as "our core still alive" (pid-reuse guard, bug44).
	lastCorePidStart int64
	clash            *stats.Client
	tracker          *stats.Tracker
	// Monitors are generational: stopMonitors never blocks the caller
	// (a health tick may itself trigger the recovery that stops them;
	// waiting would self-deadlock). Stale loops observe a closed stop
	// channel or a superseded generation and exit quietly.
	monMu sync.Mutex
	mons  *monSet
	// statsMu guards sessionUp/sessionDown + the baseline-pending
	// flag: bringUp (connMu) writes the baseline while the 1s stats
	// loop and stats.get handler read it concurrently.
	statsMu              sync.Mutex
	sessionUp            int64
	sessionDown          int64
	statsBaselinePending bool
	connectAt            time.Time
	resolvHash           string
	// lastRecovery gates network-change reconnects (cooldown).
	lastRecovery time.Time
	// lastTargets holds the previous session's single target so a
	// kill-switch re-apply across a same-server reconnect can allow
	// the dying session's endpoint too.
	lastTargets []*servers.Server

	ipc *ipc.Server

	// Shutdown coordination. shutdownCh closes exactly once (IPC
	// daemon.shutdown, signal, or last-client safety net); run() then
	// tears the tunnel down and exits. The client bookkeeping lets the
	// daemon outlive a crashed UI only by the short grace period.
	shutdownCh        chan struct{}
	subscriptionReady chan struct{}
	shutdownOnce      sync.Once
	clientMu          sync.Mutex
	hadClient         bool
	graceTimer        *time.Timer

	// settingsWriteMu serializes settings read-modify-write cycles
	// (see hUpdateSettings).
	settingsWriteMu sync.Mutex
}

func main() {
	if len(os.Args) == 2 && os.Args[1] == "--version" {
		fmt.Println("connectived", update.CurrentVersion)
		return
	}
	if err := run(); err != nil {
		fmt.Fprintln(os.Stderr, "connectived:", err)
		os.Exit(1)
	}
}

func run() error {
	// DEBUG so supervised-core output (piped at DEBUG) is retained;
	// the UI filters by level.
	log := logging.New(logging.DEBUG, 2000)
	dataDir, err := platform.DataDir()
	if err != nil {
		return err
	}
	store, err := persistence.New(dataDir)
	if err != nil {
		return err
	}
	d := &Daemon{
		log:         log,
		store:       store,
		dataDir:     dataDir,
		machine:     connection.NewMachine(),
		settings:    settings.Defaults(),
		sel:         selection{},
		sysproxyMgr: sysproxy.NewManagerAt(filepath.Join(dataDir, "sysproxy-state.json")),
	}
	// Durable log history: seed the ring with the previous run's INFO+
	// entries (so the Logs view doesn't reset to a lone "listening"
	// line on every daemon restart) and persist from now on. The sink
	// is replaced by wireLogSink once the IPC server exists; entries
	// logged before that are persisted here and reach the UI via its
	// boot-time logs.get pull.
	d.logFile = newDaemonLogFile(dataDir)
	// Single-instance guard FIRST — before loadState/reconcileApplied/
	// initUpdates: a duplicate daemon used to run the boot reconciler
	// (killswitch-off, tun-cleanup, stale-core stop) against the LIVE
	// daemon's session before being refused at Listen. The PID and
	// socket probes also cover older daemons without the lock.
	sockPath, err := platform.SocketPath()
	if err != nil {
		return err
	}
	// Windows AF_UNIX paths live in the ~108-byte sockaddr_un limit:
	// a long profile path or CONNECTIVE_DATA_DIR override would fail
	// Listen with a cryptic error. Name the fix instead.
	if len(sockPath) > 100 {
		return fmt.Errorf("socket path too long for this platform (%d bytes): %s — set CONNECTIVE_DATA_DIR to a shorter path", len(sockPath), sockPath)
	}
	// Windows byte-range locks prevent other handles (including the
	// UI) from reading the PID. Keep a stable, separate lock file and
	// acquire it before dialing: a duplicate's probe can otherwise arm
	// last-client shutdown on the running daemon.
	if lockFile, lerr := platform.AcquireInstanceLock(sockPath + ".lock"); lerr == nil {
		defer lockFile.Close()
	} else if errors.Is(lerr, platform.ErrInstanceRunning) {
		return fmt.Errorf("connectived already running (instance lock held); refusing to start a second instance")
	} else {
		log.Warn("could not take instance lock (%v); falling back to pidfile/dial checks", lerr)
	}
	if pid := liveDaemonPid(sockPath); pid > 0 {
		return fmt.Errorf("connectived already running (pid %d); refusing to start a second instance", pid)
	}
	if c, derr := net.DialTimeout("unix", sockPath, 300*time.Millisecond); derr == nil {
		c.Close()
		return fmt.Errorf("connectived already running (socket %s answers); refusing to start a second instance", sockPath)
	}
	pidPath := sockPath + ".pid"
	if err := d.store.RecoverRestore(); err != nil {
		return err
	}
	var logPrefs struct {
		LogRetention string `json:"logRetention"`
	}
	if _, err := d.store.Load(persistence.DocSettings, &logPrefs); err == nil {
		d.logFile.retention(logPrefs.LogRetention)
	}
	log.Seed(d.logFile.load())
	log.SetSink(d.logFile.appendEntry)
	if err := d.store.Unlock(false); err != nil {
		return err
	}
	if err := d.loadState(); err != nil {
		return err
	}
	if platform.IsLinux() {
		d.sudo = loadSudoPreference(store)
	}
	// Undo kill switch/TUN state left behind by a crash before anything
	// can connect (synchronous: no connect may race the cleanup).
	d.reconcileApplied()
	// The IPC server must exist before initUpdates: Manager.Init can
	// seed a boot announcement synchronously, and OnEvent broadcasts it
	// through d.ipc (a nil server panicked on the first boot after an
	// update — result.json present, no recover anywhere in the daemon).
	d.ipc = ipc.NewServer()
	d.shutdownCh = make(chan struct{})
	d.subscriptionReady = make(chan struct{}, 1)
	d.ipc.SetOnClientsChanged(d.onClientsChanged)
	d.wireLogSink()
	d.initUpdates()
	d.registerHandlers()

	// sockPath + single-instance guard already ran above (before any
	// reconcile/update work could touch a live daemon's state). A
	// stale socket file refuses the dial and is removed here.
	os.Remove(sockPath)
	l, err := net.Listen("unix", sockPath)
	if err != nil {
		return fmt.Errorf("listen %s: %w", sockPath, err)
	}
	os.Chmod(sockPath, 0o600)
	// A pid file next to the socket lets the UI force-stop an adopted
	// daemon (one it did not spawn) if the graceful IPC shutdown stalls.
	if err := os.WriteFile(pidPath, []byte(strconv.Itoa(os.Getpid())), 0o600); err != nil {
		log.Warn("could not write pid file %s: %v", pidPath, err)
	}
	go d.ipc.Serve(l)
	log.Info("connectived listening on %s", sockPath)
	d.machine.Subscribe(func(e connection.Event) {
		// Transitions and firewall mutations are serialized by connMu. This
		// synchronous callback holds the machine lock; never take d.mu here.
		d.ipc.Broadcast(ipc.EventStateChanged, map[string]any{
			"from": string(e.From), "to": string(e.To),
			"reason": e.Reason, "server": e.Server,
			"killSwitchActive": d.appliedKill,
		})
	})

	go d.subscriptionLoop(d.settingsSnapshot().UpdateOnStart)
	if m := d.updateManager(); m != nil {
		go m.MaybeCheckOnStartup()
	}
	// Hourly automatic checks for long-running installs (gated by
	// the auto-check setting + backoff inside the manager).
	go d.updateCheckLoop()

	sig := make(chan os.Signal, 1)
	signal.Notify(sig, syscall.SIGINT, syscall.SIGTERM, syscall.SIGHUP)
	select {
	case s := <-sig:
		log.Info("connectived shutting down (%s)", s)
	case <-d.shutdownCh:
		log.Info("connectived shutting down (ipc)")
	}
	d.shutdownTunnel()
	closeErr := d.ipc.Close()
	// Remove the endpoint last so a concurrent UI connect sees a closed
	// socket rather than a stale path that will never answer — but
	// ONLY if the pidfile still names us: a replacement daemon that
	// already took over must not lose its endpoint to our exit path.
	if raw, rerr := os.ReadFile(pidPath); rerr == nil &&
		strings.TrimSpace(string(raw)) == strconv.Itoa(os.Getpid()) {
		os.Remove(pidPath)
		os.Remove(sockPath)
	} else {
		log.Warn("pidfile no longer names us; leaving endpoint for its owner")
	}
	return closeErr
}

// liveDaemonPid returns the PID from the daemon pidfile when it names
// a live process whose command line is a connectived, else 0. It never
// connects to the socket (see the single-instance check in run).
func liveDaemonPid(sockPath string) int {
	raw, err := os.ReadFile(sockPath + ".pid")
	if err != nil {
		return 0
	}
	pid, err := strconv.Atoi(strings.TrimSpace(string(raw)))
	if err != nil || pid <= 0 || pid == os.Getpid() {
		return 0
	}
	if err := platform.ProcessGone(pid); err == nil {
		return 0 // no such process (or already reaped)
	}
	// /proc cmdline: argv[0] basename must be a connectived binary —
	// a reused PID belonging to an unrelated process must not make a
	// new daemon refuse to start forever. Platforms without /proc
	// fall through to the dial probe in run().
	cmdline, err := os.ReadFile(fmt.Sprintf("/proc/%d/cmdline", pid))
	if err != nil {
		return 0
	}
	fields := strings.Split(string(cmdline), "\x00")
	if len(fields) == 0 {
		return 0
	}
	base := strings.ToLower(filepath.Base(fields[0]))
	// Exact basename only: a substring match qualified lookalikes
	// ("malware-connectived", "connectived-evil") for the
	// already-running refusal (and, on the UI side, SIGTERM/SIGKILL
	// after PID reuse).
	if base == "connectived" || base == "connectived.exe" {
		return pid
	}
	return 0
}

// onClientsChanged is the IPC server's client-count callback. Once a UI
// has attached, the daemon exits shortly after the last client leaves:
// that covers a clean quit, a crash and `kill -9` without leaving an
// orphan tunnel behind. A daemon that never had a client (manual start)
// keeps running until a signal.
func (d *Daemon) onClientsChanged(n int) {
	d.clientMu.Lock()
	defer d.clientMu.Unlock()
	if n > 0 {
		d.hadClient = true
		if d.graceTimer != nil {
			d.graceTimer.Stop()
			d.graceTimer = nil
		}
		return
	}
	if !d.hadClient || d.graceTimer != nil {
		return
	}
	// Short grace: a UI restart may reconnect, and an in-flight
	// shutdown request still needs its response written.
	//
	// The callback MUST re-check under clientMu and clear the timer
	// pointer: the old version checked ClientCount() unlocked, so a
	// UI reconnecting in the gap still got its daemon shut down —
	// and when the check saw a client, the fired timer stayed
	// non-nil forever, so no later client-drop could ever re-arm
	// the grace (daemon never exits). Serializing callback vs
	// onClientsChanged under clientMu makes exactly one of them win.
	d.graceTimer = time.AfterFunc(lastClientGrace, func() {
		d.clientMu.Lock()
		if d.ipc.ClientCount() > 0 {
			d.graceTimer = nil
			d.clientMu.Unlock()
			return
		}
		d.graceTimer = nil
		d.clientMu.Unlock()
		d.log.Info("last IPC client disconnected; shutting down")
		d.requestShutdown()
	})
}

// lastClientGrace is how long the daemon survives without any IPC client.
var lastClientGrace = 3 * time.Second

// wireLogSink connects the logger to the IPC live log stream: every
// INFO+ entry is broadcast as event.log so an attached Logs view updates
// in real time instead of showing only its startup snapshot. DEBUG
// entries (the supervised core's routine output) stay pull-only via
// logs.get — broadcasting tens of lines per second would flood the
// socket and thrash the UI. Entries are also persisted to the daemon
// log file by the same sink. Broadcast itself never blocks (slow
// clients are dropped by the IPC server), and the logger releases its
// lock before invoking the sink, so logging from any goroutine is safe.
func (d *Daemon) wireLogSink() {
	logFile := d.logFile
	d.log.SetSink(func(e logging.Entry) {
		if logFile != nil {
			logFile.appendEntry(e)
		}
		if e.Level >= logging.INFO {
			d.ipc.Broadcast(ipc.EventLog, e)
		}
	})
}

func coreLineLevel(line string) logging.Level {
	upper := strings.ToUpper(line)
	if strings.Contains(upper, "ERROR") || strings.Contains(upper, "FATAL") {
		return logging.ERROR
	}
	if strings.Contains(upper, "WARN") {
		return logging.WARN
	}
	return logging.DEBUG
}

// requestShutdown closes the shutdown channel exactly once.
func (d *Daemon) requestShutdown() {
	d.beginShutdown()
	d.shutdownOnce.Do(func() {
		if d.shutdownCh == nil {
			d.shutdownCh = make(chan struct{})
		}
		close(d.shutdownCh)
	})
}

// shutdownTunnel tears down everything the daemon owns regardless of the
// state machine's current phase: monitors, core, TUN/routes, kill-switch
// nftables and DNS state. It is idempotent and safe to call from any
// state (disconnected, connecting, connected, error).
func (d *Daemon) shutdownTunnel() {
	d.beginShutdown()
	d.connMu.Lock()
	defer d.connMu.Unlock()
	d.cancelTests()
	d.stopMonitors()
	d.stopCore()
	err := errors.Join(d.cleanupApplied(), d.restoreSysProxy())
	d.removeCoreConfig()
	if incomplete := d.disconnectIncompleteErr(err); incomplete != nil {
		d.log.Error("shutdown cleanup incomplete: %v", incomplete)
		_ = d.machine.Transition(connection.StError, incomplete.Error())
		return
	}
	if d.machine.State() != connection.StDisconnected {
		d.machine.Reset("shutdown")
	}
}

func (d *Daemon) loadState() error {
	if ok, err := d.store.Load(persistence.DocSettings, &d.settings); err != nil {
		d.log.Warn("settings load failed, using defaults: %v", err)
		d.settings = settings.Defaults()
	} else if !ok {
		d.settings = settings.Defaults()
	}
	if err := d.settings.Conflict(); err != nil {
		// Legacy/foreign persisted combinations heal in Validate
		// below — say so in the log instead of silently changing
		// the user's routing/split/kill-switch posture.
		d.log.Warn("persisted settings conflict (%v) — healed on load", err)
	}
	d.settings.Validate()
	if ok, err := d.store.Load(persistence.DocSubscriptions, &d.subs); err != nil {
		if d.store.Protected() {
			return err
		}
		d.log.Warn("subscriptions load failed: %v", err)
	} else if !ok {
		d.subs = nil
	}
	if ok, err := d.store.Load(persistence.DocServers, &d.serverList); err != nil {
		if d.store.Protected() {
			return err
		}
		d.log.Warn("servers load failed: %v", err)
	} else if !ok {
		d.serverList = nil
	}
	tester.ResetLegacy(d.serverList)
	var sel selection
	if ok, err := d.store.Load(persistence.DocSelection, &sel); err == nil && ok {
		d.sel = sel
	}
	// Legacy AUTO documents ({"auto":true}, no serverId) heal to "no
	// selection": connecting then fails with a clear pick-a-server
	// error instead of silently hunting for a "best" server. A
	// persisted literal "auto" id is treated the same way.
	if d.sel.ServerID == "auto" {
		d.sel.ServerID = ""
	}
	return nil
}

func (d *Daemon) persistServers() {
	_ = d.store.Save(persistence.DocServers, &d.serverList)
	_ = d.store.Save(persistence.DocSubscriptions, &d.subs)
	_ = d.store.Save(persistence.DocSelection, &d.sel)
}

// --- core/sing-box resolution ---

func (d *Daemon) singBoxPath() (string, error) {
	if cp := d.settingsSnapshot().CorePath; cp != "" {
		return cp, nil
	}
	// Bundled layout (e.g. /opt/connective): prefer the sing-box next
	// to the daemon binary, mirroring helperPath. Without this a fresh
	// install can never connect until the user hand-configures a path,
	// because sing-box is not on PATH.
	if exe, err := os.Executable(); err == nil {
		if candidate := siblingBinary(exe, platform.CoreExeName()); candidate != "" {
			return candidate, nil
		}
	}
	if p, err := exec.LookPath(platform.CoreExeName()); err == nil {
		return p, nil
	}
	return "", fmt.Errorf("sing-box not found: set corePath in settings or install sing-box")
}

func (d *Daemon) helperPath() (string, error) {
	resolve := func() (string, error) {
		if hp := d.settingsSnapshot().HelperPath; hp != "" {
			return hp, nil
		}
		exe, err := os.Executable()
		if err != nil {
			return "", err
		}
		candidate := filepath.Join(filepath.Dir(exe), platform.HelperExeName())
		if _, err := os.Stat(candidate); err == nil {
			abs, err := filepath.Abs(candidate)
			if err != nil {
				return "", err
			}
			return abs, nil
		}
		if p, err := exec.LookPath(platform.HelperExeName()); err == nil {
			return p, nil
		}
		return "", fmt.Errorf("connective-helper not found next to daemon or on PATH")
	}
	p, err := resolve()
	if err != nil {
		return "", err
	}
	// The helper runs elevated: never execute an untrusted path.
	if err := platform.TrustedBinary(p); err != nil {
		return "", fmt.Errorf("untrusted helper: %w", err)
	}
	return p, nil
}

// siblingBinary returns the bundled binary next to exePath when present
// (fresh installs where the core is not on PATH), or "" otherwise.
func siblingBinary(exePath, name string) string {
	candidate := filepath.Join(filepath.Dir(exePath), name)
	if _, err := os.Stat(candidate); err == nil {
		return candidate
	}
	return ""
}

// --- connect / disconnect ---

// errPathDown marks a core that started but whose outbound path does
// not work. bringUp surfaces it as a normal connect error for the
// chosen server — the daemon never retries on a different server.
var errPathDown = errors.New("outbound path is not working")

// Connect establishes the connection for serverID ("" = the stored
// manual selection; "auto" is rejected — there is no AUTO mode).
func (d *Daemon) Connect(serverID string) error {
	d.connMu.Lock()
	defer d.connMu.Unlock()
	ctx, done := d.beginConnect()
	defer done()
	if ctx.Err() != nil {
		return errors.New("daemon shutting down")
	}
	if d.machine.Connected() {
		return fmt.Errorf("already connected")
	}
	st := d.machine.State()
	if st != connection.StDisconnected && st != connection.StError {
		return fmt.Errorf("busy: %s", st)
	}
	protectedRetry := st == connection.StError && d.appliedKill
	if protectedRetry {
		if !d.settingsSnapshot().KillSwitch {
			return errors.New("disconnect to release the active kill switch first")
		}
		// Do not open egress between a failed session and a manual retry.
		d.stopMonitors()
		d.stopCore()
		if err := d.disconnectIncompleteErr(errors.Join(d.cleanupNetwork(true), d.restoreSysProxy())); err != nil {
			return err
		}
	} else if st == connection.StError {
		if err := d.disconnect("retry pending disconnect"); err != nil {
			return err
		}
	}
	if err := d.connectLocked(ctx, serverID, "user"); err != nil {
		return d.failConnect(ctx, err, protectedRetry)
	}
	return nil
}

// Both initial connect and network recovery own connMu. Unwind exactly once
// here, so an intentional cancellation never emits a transient error event
// (the UI counts those against the server's reliability).
func (d *Daemon) failConnect(ctx context.Context, err error, reconnect bool) error {
	cancelled := ctx.Err() == context.Canceled && errors.Is(err, context.Canceled)
	if !cancelled {
		if reconnect {
			d.log.Error("network reconnect failed: %v", err)
		} else {
			d.log.Error("connect failed: %v", err)
		}
	}
	if d.machine.State() == connection.StDisconnected {
		return err // rejected request, no session was started
	}
	d.stopCore()
	cleanupErr := errors.Join(d.cleanupNetwork(reconnect && !cancelled), d.restoreSysProxy())
	d.removeCoreConfig()
	if incomplete := d.disconnectIncompleteErr(cleanupErr); incomplete != nil {
		d.log.Error("connect cleanup incomplete: %v", incomplete)
		_ = d.machine.Transition(connection.StError, incomplete.Error())
		return errors.Join(err, incomplete)
	}
	if cancelled {
		d.log.Info("connection attempt cancelled")
		d.machine.Reset("connect cancelled")
		return context.Canceled
	}
	_ = d.machine.Transition(connection.StError, err.Error())
	if !reconnect {
		d.machine.Reset("connect failed")
	}
	return err
}

func (d *Daemon) connectLocked(ctx context.Context, serverID, reason string) error {
	d.cancelTests()
	// Resolve the one manual target BEFORE touching the state
	// machine: an explicit id wins, "" means the stored selection,
	// and the removed AUTO spellings are a loud request error, never
	// a silent best-server hunt.
	if serverID == "auto" {
		return fmt.Errorf("AUTO selection removed: pick a specific server first")
	}
	d.mu.Lock()
	st := d.settings
	wanted := serverID
	if wanted == "" {
		wanted = d.sel.ServerID
	}
	var manual *servers.Server
	if wanted != "" && wanted != "auto" {
		for _, s := range d.serverList {
			if s.ID == wanted {
				copy := *s
				manual = &copy
				break
			}
		}
	}
	d.mu.Unlock()
	if wanted == "" || wanted == "auto" {
		return fmt.Errorf("no server selected: pick a server first")
	}
	if manual == nil {
		return fmt.Errorf("server %q not found", wanted)
	}
	// Foreign-TUN advisory: another VPN/TUN interface must never abort a
	// connect. Connective's TUN can coexist with it; warn and continue as
	// if no foreign tunnel existed. Proxy-only mode (TUN off) is unaffected.
	if st.TunEnabled {
		if others := platform.OtherTunInterfaces(); len(others) > 0 {
			d.log.Warn("%s", platform.ForeignTunWarning(others))
		}
	}
	_ = d.machine.Transition(connection.StSelecting, reason)
	_ = d.machine.Transition(connection.StConnecting, manual.DisplayName())
	d.machine.SetServer(manual.ID)

	cfgBytes, clashSecret, err := d.renderConfig(ctx, manual, st)
	if err != nil {
		return err
	}
	cfgPath := filepath.Join(d.dataDir, "core.json")
	if err := writeSecretFile(cfgPath, cfgBytes); err != nil {
		return err
	}
	if h, err := dns.ResolverSnapshot(); err == nil {
		d.resolvHash = h
	}

	if err := d.bringUp(ctx, manual, cfgPath, clashSecret, st); err != nil {
		return err
	}
	d.startMonitors(st)
	d.broadcastServers()
	return nil
}

func (d *Daemon) renderConfig(ctx context.Context, target *servers.Server, st settings.Settings) ([]byte, string, error) {
	mode := configgen.ModeGlobal
	switch st.RoutingMode {
	case settings.RoutingRules:
		mode = configgen.ModeRules
	case settings.RoutingIranDirect:
		mode = configgen.ModeIranDirect
	}
	// Iran Direct seeds its rule-set files before the core starts:
	// with a seed on disk a failed via-proxy refresh is non-fatal,
	// without one the core's startup fetch failure kills the connect
	// (see internal/rulesets). Best-effort — the core fetch is the
	// fallback when the direct download is filtered.
	ruleSetDir := ""
	if mode == configgen.ModeIranDirect {
		ruleSetDir = rulesets.Dir(d.dataDir)
		ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
		if err := rulesets.Ensure(ctx, ruleSetDir, rulesets.IranSources); err != nil && ctx.Err() != context.Canceled {
			d.log.Warn("iran rule-set seeds: %v", err)
		}
		cancel()
	}
	// Split tunneling matches on process_name, which sing-box can only
	// observe on TUN traffic: with TUN off the rules are silently dead.
	if st.SplitMode != settings.SplitOff && !st.TunEnabled {
		d.log.Warn("split tunneling (%s) requires TUN; per-app rules will not apply until TUN is enabled", st.SplitMode)
	}
	secret, err := randomSecret()
	if err != nil {
		return nil, "", err
	}
	var excludes []string
	d.mu.Lock()
	appRoutes, err := configgen.ResolveApps(st, d.serverList, false)
	d.mu.Unlock()
	if err != nil {
		return nil, "", err
	}
	if st.TunEnabled {
		targets := []*servers.Server{target}
		for _, r := range appRoutes {
			targets = append(targets, r.Server)
		}
		excludes = tunExcludes(ctx, targets)
	}
	if err := ctx.Err(); err != nil {
		return nil, "", err
	}
	// The core logs at warn: INFO emits a line per connection (router
	// process lookups alone run ~28/s on a busy TUN), which evicted
	// every real daemon entry from the bounded log ring within a
	// minute and buried the Logs view. Errors and warnings still flow
	// through logCoreLine at their own severity.
	if st.AutoMTU {
		if iface, err := routing.Uplink(); err == nil && iface.MTU >= settings.MinMTU {
			st.MTU = min(iface.MTU, settings.MaxMTU)
		} else {
			st.MTU = settings.DefaultMTU
		}
	}
	opts := configgen.Options{
		AppRoutes:    appRoutes,
		Network:      st.Advanced,
		LogLevel:     st.CoreLogLevel(),
		MixedPort:    st.MixedPort,
		AllowLan:     st.AllowLan,
		TunEnabled:   st.TunEnabled,
		Mode:         mode,
		ClashPort:    st.ClashAPIPort,
		ClashSecret:  secret,
		MTU:          st.MTU,
		ExcludeAddrs: excludes,
		SplitMode:    st.SplitMode,
		SplitApps:    st.SplitApps,
		DomainRules:  st.DomainRules,
		DNSMode:      st.DNSMode,
		RuleSetDir:   ruleSetDir,
	}
	// The default and all app overrides are explicit user choices.
	cfg, err := configgen.Generate(target, opts)
	return cfg, secret, err
}

// randomSecret never falls back to a predictable constant: a failed
// rand read must fail the connect, not silently ship a known clash-API
// secret to every local process.
func randomSecret() (string, error) {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", fmt.Errorf("clash secret: %w", err)
	}
	return hex.EncodeToString(b[:]), nil
}

// writeSecretFile writes credential-bearing files (core.json holds
// every server password/UUID plus the clash secret) with permissions
// enforced on EVERY write: os.WriteFile's 0600 only applies at create,
// so a pre-existing looser file stayed world-readable forever.
func writeSecretFile(path string, data []byte) error {
	fh, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		return err
	}
	if _, err := fh.Write(data); err != nil {
		_ = fh.Close()
		return err
	}
	if err := fh.Chmod(0o600); err != nil {
		_ = fh.Close()
		return err
	}
	return fh.Close()
}

func (d *Daemon) startCore(ctx context.Context, cfgPath, clashSecret string, st settings.Settings) (*core.Manager, int, error) {
	sb, err := d.singBoxPath()
	if err != nil {
		return nil, 0, err
	}
	ready := func() bool {
		if st.ClashAPIPort > 0 {
			// Prove it is OUR core: the clash API requires this
			// session's random secret. A stale previous core or any
			// foreign listener on the port accepts TCP just as
			// happily and previously produced a false "ready" even
			// when the new sing-box had already died.
			req, err := http.NewRequestWithContext(ctx, http.MethodGet,
				fmt.Sprintf("http://127.0.0.1:%d/version", st.ClashAPIPort), nil)
			if err != nil {
				return false
			}
			if clashSecret != "" {
				req.Header.Set("Authorization", "Bearer "+clashSecret)
			}
			resp, err := (&http.Client{Timeout: 300 * time.Millisecond}).Do(req)
			if err != nil {
				return false
			}
			io.Copy(io.Discard, resp.Body)
			resp.Body.Close()
			return resp.StatusCode == http.StatusOK
		}
		dialer := net.Dialer{Timeout: 300 * time.Millisecond}
		c, err := dialer.DialContext(ctx, "tcp", fmt.Sprintf("127.0.0.1:%d", st.MixedPort))
		if err != nil {
			return false
		}
		c.Close()
		return true
	}
	elevated := st.TunEnabled || st.KillSwitch
	if elevated {
		if _, err := d.helperPath(); err != nil {
			return nil, 0, err
		}
		// Windows TUN rides on wintun.dll beside sing-box.exe.
		if err := platform.RequireWintun(sb); err != nil && st.TunEnabled {
			return nil, 0, err
		}
		// Elevated launch: the core binary must be trusted too.
		if err := platform.TrustedBinary(sb); err != nil {
			return nil, 0, fmt.Errorf("untrusted core binary: %w", err)
		}
	}
	mgr, err := d.startWithRouteRetry(ctx, st.TunEnabled, func() (*core.Manager, error) {
		if !elevated {
			return core.New(core.Config{
				Binary: sb, Args: []string{"run", "-c", cfgPath},
				DirectCore:     true,
				StartupTimeout: 20 * time.Second, ShutdownTimeout: 5 * time.Second,
				Ready: ready, HideWindow: platform.IsWindows(),
			}), nil
		}
		// Rebuild the command for each attempt: sudo input is single use.
		bin, args, stdin, via, err := d.elevatedCoreCommand(sb, cfgPath)
		if err != nil {
			return nil, err
		}
		d.log.Info("starting core %s for TUN", via)
		return core.New(core.Config{
			Binary: bin, Args: args,
			StartupTimeout: 90 * time.Second, ShutdownTimeout: 5 * time.Second,
			Ready: ready, Stdin: stdin,
			HideWindow: platform.IsWindows(),
		}), nil
	})
	if err != nil {
		// Cancellation may have stopped the wrapper while an elevated
		// core was still starting. Keep it reachable for cleanup.
		if elevated {
			d.lastCorePid = d.corePidFromPidfile()
			d.lastCorePidStart = platform.ProcessStartTime(d.lastCorePid)
		}
		return nil, 0, err
	}
	return mgr, st.ClashAPIPort, nil
}

// Retry only a confirmed transient Linux route insertion failure. The
// same rendered config and pre-armed firewall stay in place. No retry for
// authorization, invalid configs, provider failures or generic exit codes.
func (d *Daemon) startWithRouteRetry(ctx context.Context, tun bool, build func() (*core.Manager, error)) (*core.Manager, error) {
	for attempt := 0; ; attempt++ {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		mgr, err := build()
		if err != nil {
			return nil, err
		}
		var routeFailure atomic.Bool
		mgr.Config.OnLog = func(line string) {
			if tun && platform.IsLinux() && strings.Contains(line, "FATAL") && tunRouteFailure.MatchString(stripCoreColor(line)) {
				routeFailure.Store(true)
			}
			d.logCoreLine(line)
		}
		err = mgr.StartContext(ctx)
		if err == nil {
			return mgr, nil
		}
		if !errors.Is(err, core.ErrStartupExit) || !routeFailure.Load() {
			return nil, err
		}
		if attempt != 0 {
			return nil, fmt.Errorf("TUN route setup failed after retry (no route to host): %w", err)
		}
		d.log.Warn("TUN route unavailable during startup; retrying once on the same server")
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(time.Second):
		}
		// The supervised child may have been a wrapper. Refuse a second
		// launch if the real core or its interface might still be around.
		if pid := d.corePidFromPidfile(); (pid > 0 && processGone(pid) != nil) || !platform.OwnTunAbsent() {
			return nil, fmt.Errorf("previous TUN not confirmed gone; skipping retry: %w", err)
		}
		d.flushCoreLogs()
	}
}

func (d *Daemon) verifyTUN(ctx context.Context) error {
	deadline := time.Now().Add(10 * time.Second)
	for {
		if err := ctx.Err(); err != nil {
			return err
		}
		if present, _ := platform.TunExists(platform.OwnTunName); present {
			return nil
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("TUN device connective0 did not appear")
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(200 * time.Millisecond):
		}
	}
}

func (d *Daemon) verifyRouting(ctx context.Context, tun bool) error {
	// Route application lags core start; poll briefly instead of
	// checking once (observed async on sing-box 1.14).
	deadline := time.Now().Add(10 * time.Second)
	for {
		if err := ctx.Err(); err != nil {
			return err
		}
		err := routing.VerifyTUNDefault("connective0", tun)
		if err == nil {
			return nil
		}
		if time.Now().After(deadline) {
			return err
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(300 * time.Millisecond):
		}
	}
}

// errUnreachable marks a core PID that is alive but beyond the
// daemon's own signals (root-owned elevated core: EPERM, or still
// alive despite SIGKILL). Only the privileged helper can end it.
var errUnreachable = errors.New("process alive but not signalable")

// processGone probes pid: nil when reaped, errUnreachable when alive
// (signalable or not — anything surviving Stop needs the helper),
// other errors pass through (treated as gone by the caller).
// The probe itself is platform-specific (see internal/platform/proc_*).
func processGone(pid int) error {
	if err := platform.ProcessGone(pid); err != nil {
		if platform.ErrUnreachable(err) {
			return errUnreachable
		}
		return err
	}
	return nil
}

func (d *Daemon) stopCore() {
	d.coreLogs.stopping.Store(true)
	defer d.coreLogs.stopping.Store(false)
	defer d.flushCoreLogs()
	if d.coreMgr != nil {
		// The supervised PID may be a PowerShell wrapper. Capture the
		// actual core's identity before stopping either process.
		d.lastCorePid = d.corePidFromPidfile()
		if d.lastCorePid == 0 {
			d.lastCorePid = d.coreMgr.Pid()
		}
		d.lastCorePidStart = platform.ProcessStartTime(d.lastCorePid)
		if err := d.coreMgr.Stop(); err != nil {
			d.log.Warn("unprivileged core stop incomplete: %v", err)
		}
		d.coreMgr = nil
	}
	// A failed elevated stop can outlive the wrapper. Keep the identity
	// for a subsequent Disconnect until the original process is gone.
	if d.lastCorePid > 0 {
		d.ensureCoreGone()
		if !d.coreStillAlive() {
			os.Remove(d.corePidPath())
			d.lastCorePid, d.lastCorePidStart = 0, 0
		}
	}
}

// coreStillAlive reports whether the last stopped core survived every
// stop attempt (unprivileged Stop + helper stop-core). Guarded by
// connMu at call sites, like lastCorePid.
func (d *Daemon) coreStillAlive() bool {
	if d.lastCorePid <= 0 {
		return false
	}
	// PID-reuse guard: same pid + different start time = a NEW
	// innocent process wearing our dead core's pid.
	if d.lastCorePidStart != 0 {
		if st := platform.ProcessStartTime(d.lastCorePid); st != 0 && st != d.lastCorePidStart {
			return false
		}
	}
	return processGone(d.lastCorePid) == errUnreachable
}

// removeCoreConfig deletes the rendered core.json (all server
// credentials + clash secret) at rest once the tunnel is down; it is
// rewritten on every connect. A crash can still leave it behind —
// writeSecretFile keeps it 0600 in a 0700 dir meanwhile.
func (d *Daemon) removeCoreConfig() {
	_ = os.Remove(filepath.Join(d.dataDir, "core.json"))
}

// corePidPath is where the elevated helper reports the real core PID
// (run-core --pidfile, both platforms: on Linux the helper writes its
// own PID pre-exec, which Exec preserves). Absent in proxy-only mode
// (no helper involved, the tracked PID is the core itself).
func (d *Daemon) corePidPath() string {
	return filepath.Join(d.dataDir, "core.pid")
}

func (d *Daemon) corePidFromPidfile() int {
	raw, err := os.ReadFile(d.corePidPath())
	if err != nil {
		return 0
	}
	fields := strings.Fields(string(raw))
	if len(fields) == 0 || len(fields) > 2 {
		return 0
	}
	pid, err := strconv.Atoi(fields[0])
	if err != nil || pid <= 0 {
		return 0
	}
	// Windows helpers also record the process creation time. File times
	// can lag process creation. Older helpers write just the PID.
	if len(fields) == 2 {
		created, err := strconv.ParseInt(fields[1], 10, 64)
		if err != nil || created < 0 {
			return 0
		}
		if current := platform.ProcessStartTime(pid); created != 0 && current != 0 && created != current {
			return 0
		}
	}
	return pid
}

// ensureCoreGone finishes a core that outlived the unprivileged stop:
// an elevated (root-owned) core ignores daemon signals, so Stop can
// only bound its wait and return. If the PID is still alive and beyond
// our reach, the privileged helper ends it (cmdline-verified, never a
// blind kill). Recheck the identity before each attempt.
func (d *Daemon) ensureCoreGone() {
	pid := d.lastCorePid
	// One retry: a single declined/flubbed UAC prompt (Windows) or a
	// transient helper failure must not orphan the elevated core —
	// an orphan holds the mixed port + TUN adapter and every later
	// connect fails on bind/route verification until reboot.
	for attempt := 1; attempt <= 2 && d.coreStillAlive(); attempt++ {
		if err := d.runHelper("stop-core", "--pid", fmt.Sprint(pid)); err != nil {
			d.log.Error("helper stop-core pid %d (attempt %d): %v", pid, attempt, err)
			if attempt == 1 {
				time.Sleep(500 * time.Millisecond)
				continue
			}
			return
		}
		return
	}
}

// Register while holding connMu. Shutdown and Disconnect cancel BEFORE
// waiting on connMu, including when the attempt is verifying the path.
func (d *Daemon) beginConnect() (context.Context, func()) {
	ctx, cancel := context.WithTimeout(context.Background(), d.settingsSnapshot().ConnectBudget())
	d.connCancelMu.Lock()
	if d.closing {
		cancel()
	} else {
		d.connCancel = cancel
	}
	d.connCancelMu.Unlock()
	return ctx, func() {
		d.connCancelMu.Lock()
		d.connCancel = nil
		d.connCancelMu.Unlock()
		cancel()
	}
}

func (d *Daemon) beginShutdown() {
	d.connCancelMu.Lock()
	d.closing = true
	cancel := d.connCancel
	d.connCancelMu.Unlock()
	if cancel != nil {
		cancel()
	}
}

func (d *Daemon) Disconnect(reason string) error {
	d.connCancelMu.Lock()
	cancel := d.connCancel
	d.connCancelMu.Unlock()
	if cancel != nil {
		d.log.Info("disconnect: cancelling in-flight connect (%s)", reason)
		cancel()
	}
	d.connMu.Lock()
	defer d.connMu.Unlock()
	return d.disconnect(reason)
}

// --- applied system state (kill switch / TUN) ---

// appliedState is persisted to <dataDir>/applied.json. It records which
// system mutations this daemon actually performed, so cleanup never
// guesses from current settings and a crash is reconcilable at boot.
type appliedState struct {
	KillSwitch bool `json:"killSwitch"`
	Tun        bool `json:"tun"`
}

func (d *Daemon) appliedPath() string {
	return filepath.Join(d.dataDir, "applied.json")
}

// setApplied merges one flag change into the persisted marker. Callers
// hold connMu (bringUp/disconnect) or run before IPC (reconcile).
func (d *Daemon) setApplied(kill, tun bool) {
	d.mu.Lock()
	if kill {
		d.appliedKill = true
	}
	if tun {
		d.appliedTun = true
	}
	st := appliedState{KillSwitch: d.appliedKill, Tun: d.appliedTun}
	d.mu.Unlock()
	if !st.KillSwitch && !st.Tun {
		os.Remove(d.appliedPath())
		return
	}
	raw, err := json.Marshal(st)
	if err != nil {
		return
	}
	_ = os.WriteFile(d.appliedPath(), raw, 0o600)
}

// clearApplied clears one flag after its cleanup succeeded and
// persists the remainder (removing the marker when nothing is left).
func (d *Daemon) clearApplied(kill, tun bool) {
	d.mu.Lock()
	if kill {
		d.appliedKill = false
	}
	if tun {
		d.appliedTun = false
	}
	st := appliedState{KillSwitch: d.appliedKill, Tun: d.appliedTun}
	d.mu.Unlock()
	if !st.KillSwitch && !st.Tun {
		os.Remove(d.appliedPath())
		return
	}
	raw, err := json.Marshal(st)
	if err != nil {
		return
	}
	_ = os.WriteFile(d.appliedPath(), raw, 0o600)
}

// reconcileApplied undoes kill switch/TUN mutations left behind by an
// unclean shutdown (crash, power loss): the marker file survives the
// daemon, the nft table/TUN device may too (kernel state survives a
// process crash; only a reboot clears it, but the marker persists
// either way — cleanup is idempotent, so a no-op run is fine).
// Holds connMu so no connect can race it; runs synchronously before
// the IPC listener so nothing else exists yet. On cleanup failure the
// marker stays so the next boot retries.
func (d *Daemon) reconcileApplied() {
	// Only reconcile at boot. During a live session these markers
	// describe the current tunnel and firewall rules.
	if d.machine.Connected() || d.coreMgr != nil || d.recoveryUnderway() {
		d.log.Info("reconcile: skipping, live session in progress (state=%s)", d.machine.State())
		return
	}
	// System-proxy crash recovery runs regardless of the KS/TUN
	// marker: a proxy-only session that was killed left ProxyEnable
	// (or gsettings manual mode) pointing at a dead local port, and
	// applied.json only ever recorded kill switch/TUN state.
	if err := d.restoreSysProxy(); err != nil {
		d.log.Error("startup system proxy restore: %v (will retry next boot)", err)
	}
	// The helper writes its PID before the TUN marker is committed. A
	// daemon crash or cancellation in that gap can leave just core.pid.
	corePid := d.corePidFromPidfile()
	raw, err := os.ReadFile(d.appliedPath())
	var st appliedState
	if err == nil && json.Unmarshal(raw, &st) != nil {
		st = appliedState{}
	}
	d.removeCoreConfig()
	if !st.KillSwitch && !st.Tun && corePid == 0 {
		if err == nil {
			os.Remove(d.appliedPath())
		}
		return
	}
	d.connMu.Lock()
	defer d.connMu.Unlock()
	d.mu.Lock()
	d.appliedKill, d.appliedTun = st.KillSwitch, st.Tun
	d.mu.Unlock()
	d.log.Warn("stale system state from previous run (killSwitch=%v tun=%v), cleaning up",
		st.KillSwitch, st.Tun)
	// A crashed daemon can leave the elevated core itself running
	// (Windows has no PDEATHSIG): end it FIRST (pidfile PID from the
	// previous session, cmdline-verified by the helper), before
	// touching firewall/TUN state underneath it.
	if corePid > 0 {
		d.lastCorePid = corePid
		d.lastCorePidStart = platform.ProcessStartTime(corePid)
		d.stopCore()
	}
	if err := d.disconnectIncompleteErr(d.cleanupApplied()); err != nil {
		d.log.Error("startup cleanup: %v", err)
		_ = d.machine.Transition(connection.StError, err.Error())
	}
}

func (d *Daemon) disconnect(reason string) error {
	d.cancelTests()
	st := d.machine.State()
	if st == connection.StDisconnected {
		// Idempotent: a disconnect racing a failed connect (whose
		// cleanup already reset the machine) or a double-click in
		// the UI is a successful no-op, not an error to surface.
		d.log.Debug("disconnect ignored: already disconnected (%s)", reason)
		return nil
	}
	// A session retrying its outbound path still has a live tunnel and
	// follows the normal disconnecting edge. Reset wedged startup states
	// only after their cleanup has succeeded.
	if st == connection.StError || (st != connection.StReconnecting && d.recoveryUnderway()) {
		d.log.Warn("disconnect from %s: forcing cleanup", st)
		d.stopMonitors()
		d.stopCore()
		cerr := errors.Join(d.cleanupApplied(), d.restoreSysProxy())
		d.removeCoreConfig()
		if aliveErr := d.disconnectIncompleteErr(cerr); aliveErr != nil {
			// Stay in error (no Reset to disconnected): the core
			// may still be live and/or applied state remains, so
			// a retry disconnect must be able to re-run cleanup.
			_ = d.machine.Transition(connection.StError, aliveErr.Error())
			return aliveErr
		}
		d.machine.Reset(reason)
		return nil
	}
	_ = d.machine.Transition(connection.StDisconnecting, reason)
	d.stopMonitors()
	d.stopCore()
	cerr := errors.Join(d.cleanupApplied(), d.restoreSysProxy())
	d.removeCoreConfig()
	if h, err := dns.ResolverSnapshot(); err == nil && d.resolvHash != "" && h != d.resolvHash {
		d.log.Warn("system resolver changed during session (before=%s after=%s)", d.resolvHash, h)
	}
	if aliveErr := d.disconnectIncompleteErr(cerr); aliveErr != nil {
		// Never claim "disconnected" over a core that survived both
		// the unprivileged stop and the helper (authorization denied), or
		// over applied state whose teardown failed: the TUN/routes/
		// firewall may still be live. Park in error instead, so the
		// UI shows the failure and a retry can finish the job.
		_ = d.machine.Transition(connection.StError, aliveErr.Error())
		return aliveErr
	}
	_ = d.machine.Transition(connection.StDisconnected, reason)
	d.log.Info("disconnected")
	return nil
}

// disconnectIncompleteErr reports why a disconnect must not be
// presented as complete: the core is still running, or applied-state
// cleanup failed. nil means teardown really finished.
func (d *Daemon) disconnectIncompleteErr(cleanupErr error) error {
	if d.coreStillAlive() {
		return fmt.Errorf("core process %d is still running; the tunnel may still be up", d.lastCorePid)
	}
	if cleanupErr != nil {
		return fmt.Errorf("disconnect incomplete, applied-state cleanup failed: %w", cleanupErr)
	}
	return nil
}

// applySysProxy points the OS system proxy at the mixed inbound
// (proxy-only mode). The pre-Apply values are snapshotted inside the
// manager (persisted for crash recovery); failure is loud, not fatal.
func (d *Daemon) applySysProxy(st settings.Settings) {
	if d.sysproxyMgr == nil {
		return
	}
	err := d.sysproxyMgr.Apply(sysproxy.Config{
		Enabled: true,
		Host:    "127.0.0.1",
		Port:    st.MixedPort,
		Bypass:  []string{"127.0.0.0/8", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "::1", "localhost"},
	})
	if err != nil {
		d.log.Error("system proxy apply failed (apps without manual proxy config will egress direct): %v", err)
		return
	}
	d.log.Info("system proxy applied: 127.0.0.1:%d", st.MixedPort)
}

// restoreSysProxy restores the pre-Apply system proxy values.
// No-op when nothing was applied (incl. crash-recovery adoption of a
// persisted snapshot at boot).
func (d *Daemon) restoreSysProxy() error {
	if d.sysproxyMgr == nil {
		return nil
	}
	if err := d.sysproxyMgr.Restore(); err != nil {
		d.log.Error("system proxy restore: %v", err)
		return err
	}
	return nil
}

// cleanupApplied tears down whatever this daemon actually applied (kill
// switch table, TUN device) and clears each persisted flag only after
// its helper run succeeds, so a failed teardown is retried (by the next
// disconnect or, if the daemon dies first, at next boot via
// reconcileApplied). Uses the applied markers, not current settings:
// the user may have toggled killSwitch/TunEnabled mid-session and the
// old rules/device would otherwise leak.
func (d *Daemon) cleanupApplied() error {
	return d.cleanupNetwork(false)
}

// On an unexpected drop only explicit disconnect or shutdown may lift an
// installed firewall. Keep its persisted marker so cleanup can be retried.
func (d *Daemon) cleanupNetwork(keepFirewall bool) error {
	if d.coreStillAlive() {
		return fmt.Errorf("deferring cleanup while core %d is still running", d.lastCorePid)
	}
	d.mu.Lock()
	kill := d.appliedKill
	tun := d.appliedTun
	d.mu.Unlock()
	var errs []error
	if kill && !keepFirewall {
		if err := d.runHelper("killswitch-off", "--state", filepath.Join(d.dataDir, "killswitch.state")); err != nil {
			d.log.Error("kill switch cleanup: %v", err)
			errs = append(errs, fmt.Errorf("kill switch cleanup: %w", err))
		} else {
			d.clearApplied(true, false)
		}
	}
	if tun {
		if err := d.cleanupTun(); err != nil {
			d.log.Error("TUN cleanup: %v", err)
			errs = append(errs, fmt.Errorf("TUN cleanup: %w", err))
		}
	}
	return errors.Join(errs...)
}

// Linux normally destroys the non-persistent TUN when the core exits.
// Avoid an authorization prompt for a no-op, especially during logout.
func (d *Daemon) cleanupTun() error {
	if !platform.OwnTunAbsent() {
		err := d.runHelper("tun-cleanup", "--if", platform.OwnTunName)
		if err != nil && !platform.OwnTunAbsent() {
			return err
		}
	}
	d.clearApplied(false, true)
	return nil
}

// bringUp starts the core for an already-written config and enforces the
// full post-start verification — TUN device, effective routing, kill
// switch, and a real request through the proxy — before declaring the
// connection. Shared by initial connect and every reconnect so both
// offer identical guarantees. The caller must hold connMu with the
// machine in connecting state.
func (d *Daemon) bringUp(ctx context.Context, pick *servers.Server, cfgPath, clashSecret string, st settings.Settings) error {
	// Resolve kill-switch endpoint allows BEFORE the core/TUN starts:
	// resolving after TUN-up sends the lookups through the very
	// tunnel (and hijacked DNS) being built, where they can stall,
	// return tunnel-side answers, or silently yield an empty allow
	// list that blocks the tunnel's own endpoints.
	var ksAllows []string
	if st.KillSwitch {
		// Union with the PREVIOUS session's targets: on reconnect
		// the old lockdown stays in force across the core restart,
		// so allowances must cover endpoints the dying session was
		// still using until the new apply lands.
		ksAllows = d.resolveKillAllows(ctx, append([]*servers.Server{pick}, d.lastTargets...))
		if err := ctx.Err(); err != nil {
			return err
		}
		// Apply BEFORE the core starts: between TUN-up and a
		// post-start apply there was a fail-open window (traffic
		// egressing direct with no tunnel and no lockdown), and on
		// reconnect the previous lockdown was torn down first,
		// reopening egress for the whole quick-test + restart. The
		// helper re-apply is atomic (Linux single nft transaction;
		// Windows snapshot-preserving rule swap under a policy that
		// stays blocked), so keeping it in force has no gap.
		d.setApplied(true, false)
		if err := d.applyKillSwitch(ksAllows); err != nil {
			return fmt.Errorf("kill switch: %w", err)
		}
	}
	_ = d.machine.Transition(connection.StStartingCore, pick.DisplayName())
	mgr, clashPort, err := d.startCore(ctx, cfgPath, clashSecret, st)
	if err != nil {
		return fmt.Errorf("could not connect to %s: %w", pick.DisplayName(), err)
	}
	d.coreMgr = mgr
	d.clash = stats.New(clashPort, clashSecret)
	d.lastTargets = []*servers.Server{pick}
	// Both callers funnel every failed phase through failConnect.
	fail := func(err error) error {
		return fmt.Errorf("could not connect to %s: %w", pick.DisplayName(), err)
	}
	if st.TunEnabled {
		// Record before verification: the core may create the device
		// even if verifyTUN later fails, and cleanup must know.
		d.setApplied(false, true)
	}

	_ = d.machine.Transition(connection.StInitializingTUN, "")
	if err := ctx.Err(); err != nil {
		return fail(err)
	}
	if st.TunEnabled {
		if err := d.verifyTUN(ctx); err != nil {
			return fail(err)
		}
	}
	_ = d.machine.Transition(connection.StApplyingRouting, "")
	if err := ctx.Err(); err != nil {
		return fail(err)
	}
	if err := d.verifyRouting(ctx, st.TunEnabled); err != nil {
		return fail(err)
	}
	if err := ctx.Err(); err != nil {
		return fail(err)
	}
	if err := d.verifyOutbound(ctx, st); err != nil {
		return fail(err)
	}
	if err := ctx.Err(); err != nil {
		return fail(err)
	}
	d.statsMu.Lock()
	d.tracker = stats.NewTracker(d.clash)
	d.connectAt = time.Now()
	d.statsBaselinePending = true
	d.statsMu.Unlock()
	_ = d.machine.Transition(connection.StConnected, pick.DisplayName())
	d.log.Info("connected via %s (%s)", pick.DisplayName(), pick.ID)
	if !st.TunEnabled && st.MixedPort > 0 {
		// Proxy-only mode: point the OS at the mixed inbound, or
		// apps without manual proxy config egress direct (leak).
		// Failure is loud but non-fatal: manually configured apps
		// still work through the inbound.
		d.applySysProxy(st)
	}
	return nil
}

// sessionTotals converts a core-cumulative sample into session
// totals. Captures a pending baseline on first use and rebaselines
// (never negative) when a core restart resets the counters below
// the stored baseline.
func (d *Daemon) sessionTotals(tracker *stats.Tracker, snap stats.Snapshot) (int64, int64) {
	d.statsMu.Lock()
	defer d.statsMu.Unlock()
	if tracker != d.tracker {
		return 0, 0
	}
	if d.statsBaselinePending {
		d.sessionUp, d.sessionDown = snap.Up, snap.Down
		d.statsBaselinePending = false
	}
	if snap.Up < d.sessionUp {
		d.sessionUp = snap.Up
	}
	if snap.Down < d.sessionDown {
		d.sessionDown = snap.Down
	}
	return snap.Up - d.sessionUp, snap.Down - d.sessionDown
}

// elevatedCoreCommand builds the helper-mediated core launch. When the
// daemon itself is privileged (tests, netns lab) the helper runs
// directly; otherwise it goes through helperCommand.
// sb is the already-resolved, already-trusted core path from
// startCore: re-resolving it here unlocked both raced settings
// updates and could substitute a different binary between the trust
// check and the elevated launch.
func (d *Daemon) elevatedCoreCommand(sb, cfgPath string) (bin string, args []string, stdin io.Reader, via string, err error) {
	coreArgs := []string{"run-core"}
	// Both helpers report the real core PID here so stopCore can end
	// it via the helper instead of orphaning it behind the wrapper
	// PID. Windows: the helper stays parent of the core (no Exec
	// equivalent) and writes the child's PID. Linux: the helper
	// Execs sing-box, so its own PID becomes the core's — written
	// pre-exec — even when the daemon is tracking a wrapper process.
	coreArgs = append(coreArgs, "--pidfile", d.corePidPath())
	coreArgs = append(coreArgs, "--", sb, "run", "-c", cfgPath)
	bin, full, stdin, err := d.helperCommand(coreArgs)
	if err != nil {
		return "", nil, nil, "", err
	}
	return bin, full, stdin, fmt.Sprintf("elevated (%s)", bin), nil
}

// resolveKillAllows resolves every target's endpoint to ip:port allow
// keys (both families: an IPv6-only endpoint would otherwise get no
// allow rule and the kill switch would block the tunnel). Callers run
// it BEFORE core start/TUN-up (see bringUp). Unresolvable names are
// skipped with a warning: without an IP there is nothing to allowlist,
// and failing closed (no rule) is safer than failing open; the TUN
// egress allow still carries the connection itself.
func (d *Daemon) resolveKillAllows(ctx context.Context, targets []*servers.Server) []string {
	seen := map[string]bool{}
	var out []string
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	for _, s := range targets {
		ips, err := net.DefaultResolver.LookupIP(ctx, "ip", s.Address)
		if ctx.Err() == context.Canceled {
			return nil
		}
		if err != nil || len(ips) == 0 {
			d.log.Warn("killswitch: cannot resolve %q, no allow rule", s.Address)
			continue
		}
		for _, ip := range ips {
			key := ip.String() + ":" + fmt.Sprint(s.Port)
			if !seen[key] {
				seen[key] = true
				out = append(out, key)
			}
		}
	}
	return out
}

// applyKillSwitch enforces egress lockdown: only the tunnel device,
// loopback/LAN/established flows and the VPN server endpoints may pass.
// allows are pre-resolved by resolveKillAllows before TUN-up.
func (d *Daemon) applyKillSwitch(allows []string) error {
	// --state snapshots/restores the previous firewall policy. The
	// Linux helper accepts and ignores it (nft needs no snapshot);
	// Windows requires it.
	args := []string{
		"--tun", "connective0",
		"--state", filepath.Join(d.dataDir, "killswitch.state"),
	}
	for _, a := range allows {
		args = append(args, "--allow", a)
	}
	return d.runHelper(append([]string{"killswitch-on"}, args...)...)
}

func (d *Daemon) runHelper(args ...string) error {
	// Every helper invocation is bounded: an unbounded wait once
	// wedged disconnect forever on cancel/rejection. run-core is never
	// launched here (it goes through core.Manager with its own startup
	// timeout); these are all short syscalls. The one exception is a
	// Windows UAC prompt, which needs a human: 20s killed the wrapper
	// before the user could approve (observed live), so the
	// interactive-elevation path gets a realistic approval window.
	timeout := 20 * time.Second
	if !platform.IsElevated() && len(platform.HelperRunnerOverride()) == 0 {
		timeout = 120 * time.Second
	}
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	bin, full, stdin, err := d.helperCommand(args)
	if err != nil {
		return err
	}
	cmd := exec.CommandContext(ctx, bin, full...)
	// The PowerShell UAC wrapper must not flash a console window on
	// the desktop for every privileged action.
	platform.ApplyHideWindow(cmd)
	if stdin != nil {
		cmd.Stdin = stdin
	}
	if out, err := cmd.CombinedOutput(); err != nil {
		if strings.TrimSpace(string(out)) == "" {
			// No output at all usually means the elevation layer
			// itself failed (UAC prompt declined / never approved),
			// not the helper — say so instead of logging an empty
			// mystery failure.
			return fmt.Errorf("helper %v: no output (elevation prompt declined?): %w", args, err)
		}
		return fmt.Errorf("helper %v: %s: %w", args, string(out), err)
	}
	return nil
}

// helperCommand builds the command for one privileged helper
// invocation: direct when already privileged (tests, netns lab), the
// CONNECTIVE_HELPER_RUNNER override when set (tests/CI), per-action
// UAC on Windows and polkit or explicitly remembered sudo on Linux.
func (d *Daemon) helperCommand(args []string) (bin string, full []string, stdin io.Reader, err error) {
	helper, err := d.helperPath()
	if err != nil {
		return "", nil, nil, err
	}
	if platform.IsElevated() {
		return helper, args, nil, nil
	}
	if r := platform.HelperRunnerOverride(); len(r) > 0 {
		out := append([]string{}, r[1:]...)
		out = append(out, helper)
		return r[0], append(out, args...), nil, nil
	}
	if d.sudo != nil {
		if command, input := d.sudo.command(helper, args); input != nil {
			return sudoBin, command, input, nil
		}
	}
	b, f := platform.ElevatedCommand(helper, args)
	return b, f, nil, nil
}

// monSet is one generation of monitor loops.
type monSet struct {
	clash     *stats.Client
	settings  settings.Settings
	ctx       context.Context
	cancel    context.CancelFunc
	core      *core.Manager
	tracker   *stats.Tracker
	connectAt time.Time
	// Serialize the watcher and periodic checks, never the user's Disconnect.
	probeMu    sync.Mutex
	failCount  int
	pathFailed bool
	retries    int
}

// monActive reports whether m is still the current generation.
func (d *Daemon) monActive(m *monSet) bool {
	d.monMu.Lock()
	defer d.monMu.Unlock()
	return d.mons == m
}

func (d *Daemon) startMonitors(st settings.Settings) {
	d.monMu.Lock()
	ctx, cancel := context.WithCancel(context.Background())
	m := &monSet{clash: d.clash, settings: st, ctx: ctx, cancel: cancel, core: d.coreMgr, tracker: d.tracker, connectAt: d.connectAt}
	d.mons = m
	d.monMu.Unlock()
	select {
	case d.subscriptionReady <- struct{}{}:
	default:
	}
	go d.statsLoop(m)
	go d.healthLoop(m, st)
	w := &monitor.Watcher{
		Interval: 5 * time.Second,
		Confirm:  2, // change must persist across polls: noisy hosts flap once
		OnChange: func(before, after string) {
			d.log.Warn("network change detected: %s => %s", trunc(before, 160), trunc(after, 160))
			d.onNetworkChange(m, st)
		},
	}
	w.Start()
	context.AfterFunc(ctx, w.Stop)
}

// stopMonitors signals the current generation to exit and reaps it in
// the background. It never blocks: recovery paths (network-change
// reconnect, health-watchdog teardown) run on the very goroutine a
// monitor tick arrived on.
func (d *Daemon) stopMonitors() {
	d.monMu.Lock()
	m := d.mons
	d.mons = nil
	d.monMu.Unlock()
	if m != nil {
		m.cancel()
	}
}

func (d *Daemon) statsLoop(m *monSet) {
	tick := time.NewTicker(time.Second)
	defer tick.Stop()
	// Capture the baseline immediately without holding up connect or
	// disconnect if the stats API is slow. A missed sample retries on tick.
	first := true
	for {
		if !first {
			select {
			case <-m.ctx.Done():
				return
			case <-tick.C:
			}
		}
		first = false
		ctx, cancel := context.WithTimeout(m.ctx, 4*time.Second)
		snap, err := m.tracker.Sample(ctx)
		cancel()
		if !d.monActive(m) {
			return
		}
		if err != nil {
			continue
		}
		upTotal, downTotal := d.sessionTotals(m.tracker, snap)
		d.ipc.Broadcast(ipc.EventStats, map[string]any{
			"upRate": snap.UpRate, "downRate": snap.DownRate,
			"upTotal": upTotal, "downTotal": downTotal,
			"durationMs": time.Since(m.connectAt).Milliseconds(),
		})
	}
}

func (d *Daemon) healthLoop(m *monSet, st settings.Settings) {
	interval := time.Duration(st.HealthIntervalSec) * time.Second
	if interval <= 0 {
		interval = 30 * time.Second
	}
	tick := time.NewTimer(interval)
	defer tick.Stop()
	last := time.Now().Round(0)
	wake := time.NewTicker(5 * time.Second)
	defer wake.Stop()
	for {
		select {
		case <-m.ctx.Done():
			return
		case <-wake.C:
			now := time.Now().Round(0)
			if st.ResumeAfterSleep && now.Sub(last) > 15*time.Second {
				d.onNetworkChange(m, st)
			}
			last = now
		case <-tick.C:
			if !d.monActive(m) {
				return
			}
			d.checkHealth(m, st)
			next := interval
			if d.machine.State() == connection.StReconnecting {
				next = st.RetryDelay(interval)
			}
			tick.Reset(next)
		}
	}
}

func trunc(s string, n int) string {
	if len(s) <= n {
		return s
	}
	return s[:n] + "…"
}

// noteRecovery records a recovery start for the network-change cooldown.
func (d *Daemon) noteRecovery() {
	d.mu.Lock()
	d.lastRecovery = time.Now()
	d.mu.Unlock()
}

// Probe the active mixed listener and system TUN independently. Neither
// proves the other works. Use the session's ports even if settings change.
func (d *Daemon) probePaths(ctx context.Context, st settings.Settings) error {
	if st.MixedPort <= 0 && !st.TunEnabled {
		return fmt.Errorf("no mixed inbound configured and TUN disabled")
	}
	urls := d.probeURLs()
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	results := make(chan error, 2)
	probe := func(name, proxy string) {
		err := monitor.ProbeURLs(ctx, proxy, urls, 10*time.Second)
		if err != nil {
			err = fmt.Errorf("%s: %w", name, err)
		}
		results <- err
	}
	count := 0
	if st.MixedPort > 0 {
		count++
		go probe("mixed inbound", fmt.Sprintf("http://127.0.0.1:%d", st.MixedPort))
	}
	if st.TunEnabled {
		count++
		go probe("tun data plane", "")
	}
	for range count {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case err := <-results:
			if ctx.Err() != nil {
				return ctx.Err()
			}
			if err != nil {
				return err
			}
		}
	}
	return ctx.Err()
}

// A second round tolerates a newly bound core still warming up DNS.
func (d *Daemon) verifyOutbound(ctx context.Context, st settings.Settings) error {
	if err := d.probePaths(ctx, st); err == nil {
		return nil
	}
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-time.After(time.Second):
	}
	if err := d.probePaths(ctx, st); err != nil {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		return fmt.Errorf("%w: %w", errPathDown, err)
	}
	return nil
}

// A direct HTTP request can succeed over bare Wi-Fi if the TUN route fell out.
func verifyTunnel(m *monSet, st settings.Settings) error {
	if m.core == nil || !m.core.Running() {
		return errors.New("core stopped")
	}
	if st.TunEnabled {
		if err := routing.VerifyTUNDefault(platform.OwnTunName, true); err != nil {
			return err
		}
	}
	return nil
}

func (d *Daemon) probeSession(m *monSet, st settings.Settings) error {
	if err := verifyTunnel(m, st); err != nil {
		return err
	}
	err := d.probePaths(m.ctx, st)
	// A probe may take several seconds. Recheck before declaring recovery
	// or attributing a failure solely to the outbound path.
	if localErr := verifyTunnel(m, st); localErr != nil {
		return localErr
	}
	if err != nil {
		return fmt.Errorf("%w: %w", errPathDown, err)
	}
	return nil
}

// The active server and its system settings remain in use while retrying.
func (d *Daemon) hasSession() bool {
	st := d.machine.State()
	return st == connection.StConnected || st == connection.StReconnecting
}

func (d *Daemon) checkHealth(m *monSet, st settings.Settings) {
	m.probeMu.Lock()
	defer m.probeMu.Unlock()
	if !d.monActive(m) || !d.hasSession() {
		return
	}
	d.recordProbe(m, d.probeSession(m, st), false)
}

// Called with probeMu held. Never hold connMu over network I/O; a user
// disconnect cancels the probes and invalidates their generation instead.
func (d *Daemon) recordProbe(m *monSet, err error, networkChange bool) {
	d.connMu.Lock()
	defer d.connMu.Unlock()
	if !d.monActive(m) || !d.hasSession() {
		return
	}
	if err == nil {
		m.failCount = 0
		m.retries = 0
		if d.machine.State() == connection.StReconnecting {
			d.log.Info("health: outbound path recovered on the same server")
			_ = d.machine.Transition(connection.StConnected, "outbound path recovered")
		}
		return
	}
	// A previous HTTP timeout must not count as confirmation that the
	// local core or route has gone away.
	pathFailed := errors.Is(err, errPathDown)
	if m.pathFailed != pathFailed {
		m.pathFailed, m.failCount = pathFailed, 0
	}
	m.failCount++
	threshold := m.settings.Threshold(2)
	if m.failCount <= threshold {
		d.log.Warn("health probe failed (%d/%d): %v", m.failCount, threshold, err)
	}
	if m.failCount < threshold {
		return
	}
	if pathFailed && !m.settings.DisableRecovery && (m.settings.RetryLimit == 0 || m.retries < m.settings.RetryLimit) {
		m.retries++
		// Keep the same core, routes, proxy and kill switch. The next
		// successful probe of every enabled inbound ends the outage.
		if d.machine.Connected() {
			d.log.Warn("health: outbound path unavailable; keeping tunnel and retrying the same server")
			_ = d.machine.Transition(connection.StReconnecting, "retrying outbound path")
		}
		return
	}
	if networkChange && !pathFailed && !m.settings.DisableRecovery {
		d.mu.Lock()
		cool := time.Since(d.lastRecovery) < 90*time.Second
		d.mu.Unlock()
		if cool {
			d.log.Info("network change: within recovery cooldown")
			return
		}
		d.noteRecovery()
		if d.machine.Connected() {
			_ = d.machine.Transition(connection.StReconnecting, "network change")
		}
		d.reconnectLocked(m.settings)
		return
	}
	d.log.Error("health: recovery stopped; reconnect manually: %v", err)
	d.stopMonitors()
	d.stopCore()
	cleanup := errors.Join(d.cleanupNetwork(true), d.restoreSysProxy())
	d.removeCoreConfig()
	if incomplete := d.disconnectIncompleteErr(cleanup); incomplete != nil {
		d.log.Error("health: %v", incomplete)
		err = errors.Join(err, incomplete)
	}
	_ = d.machine.Transition(connection.StError, "health probe failed: "+err.Error())
}

// recoveryUnderway reports whether a connect/reconnect flow already owns
// the machine. Recovery triggers must stand down while it is true:
// double recovery kills the new core out from under the first flow and
// wedges the state machine.
func (d *Daemon) recoveryUnderway() bool {
	switch d.machine.State() {
	case connection.StTesting, connection.StSelecting, connection.StConnecting,
		connection.StStartingCore, connection.StInitializingTUN,
		connection.StApplyingRouting, connection.StReconnecting,
		connection.StDisconnecting:
		return true
	}
	return false
}

// settingsSnapshot returns a copy of current settings.
func (d *Daemon) settingsSnapshot() settings.Settings {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.settings
}

// probeURLs returns the health-probe targets: the configured URL plus
// diverse well-known fallbacks (see monitor.ProbeURLs). The set spans
// several CDNs/resolvers because any single target can be unreachable
// or slow (cold DNS under TUN was observed timing out both gstatic
// URLs at 5s while the tunnel carried traffic fine).
//
// Hermetic/local option: CONNECTIVE_PROBE_URL, when set, is the ONLY
// probe target — no public fallbacks are contacted. Labs, integration
// tests and offline/LAN setups use it to point verification at a local
// endpoint (e.g. a TEST-NET alias or LAN host) without verifyOutbound
// (or the health probes sharing this list) leaking requests
// to gstatic/cloudflare/example or passing on an external fallback
// while the chosen local path is dead. Likewise, a configured
// ConnectionTestURL that is itself local/non-routable is authoritative
// on its own: appending public fallbacks would defeat the locality
// the operator configured. The production default (public primary,
// no env override) is unchanged.
func (d *Daemon) probeURLs() []string {
	if override := strings.TrimSpace(os.Getenv("CONNECTIVE_PROBE_URL")); override != "" {
		return []string{override}
	}
	d.mu.Lock()
	primary := d.settings.ConnectionTestURL
	d.mu.Unlock()
	if isLocalProbeURL(primary) {
		return []string{primary}
	}
	fallbacks := []string{
		"http://connectivitycheck.gstatic.com/generate_204",
		"http://www.gstatic.com/generate_204",
		"http://cp.cloudflare.com/generate_204",
		"http://example.com/",
	}
	out := make([]string, 0, len(fallbacks)+1)
	seen := map[string]bool{}
	for _, u := range append([]string{primary}, fallbacks...) {
		if u == "" || seen[u] {
			continue
		}
		seen[u] = true
		out = append(out, u)
	}
	return out
}

// isLocalProbeURL reports whether rawURL targets a local or
// non-routable host: localhost/*.local, a loopback/private/link-local
// IP, or a documentation range (TEST-NET, as used by hermetic labs
// with a loopback alias). Such a probe is a deliberate local choice,
// so probeURLs must not dilute it with public fallbacks. Unparseable
// or public URLs return false and keep the default fallback set; a
// malformed primary still fails loudly in monitor.Probe.
func isLocalProbeURL(rawURL string) bool {
	u, err := url.Parse(strings.TrimSpace(rawURL))
	if err != nil || u.Host == "" {
		return false
	}
	host := strings.ToLower(u.Hostname())
	if host == "localhost" || strings.HasSuffix(host, ".local") {
		return true
	}
	ip := net.ParseIP(host)
	if ip == nil {
		return false
	}
	if ip.IsLoopback() || ip.IsPrivate() || ip.IsLinkLocalUnicast() ||
		ip.IsLinkLocalMulticast() || ip.IsUnspecified() {
		return true
	}
	for _, cidr := range []string{
		"192.0.2.0/24",    // TEST-NET-1
		"198.51.100.0/24", // TEST-NET-2
		"203.0.113.0/24",  // TEST-NET-3
		"2001:db8::/32",   // IPv6 documentation
	} {
		if _, network, err := net.ParseCIDR(cidr); err == nil && network.Contains(ip) {
			return true
		}
	}
	return false
}

// tunExcludes resolves VPN server endpoints to CIDR prefixes for TUN
// exclusion. Literals pass through (/32 appended); hostnames resolve
// best-effort (unresolvable names are skipped — the kill-switch layer
// documents that case).
func tunExcludes(ctx context.Context, targets []*servers.Server) []string {
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	seen := map[string]bool{}
	var out []string
	add := func(cidr string) {
		if !seen[cidr] {
			seen[cidr] = true
			out = append(out, cidr)
		}
	}
	for _, s := range targets {
		if ip := net.ParseIP(s.Address); ip != nil {
			if ip.To4() != nil {
				add(ip.String() + "/32")
			} else {
				add(ip.String() + "/128")
			}
			continue
		}
		ips, err := net.DefaultResolver.LookupIP(ctx, "ip", s.Address)
		if err != nil {
			continue
		}
		for _, ip := range ips {
			if v4 := ip.To4(); v4 != nil {
				add(v4.String() + "/32")
			} else {
				add(ip.String() + "/128")
			}
		}
	}
	return out
}

func (d *Daemon) reconnectLocked(st settings.Settings) {
	d.cancelTests()
	id := d.machine.ServerID()
	ctx, done := d.beginConnect()
	defer done()
	if ctx.Err() != nil {
		return // shutdown owns teardown
	}
	d.stopMonitors()
	d.stopCore()
	if err := d.disconnectIncompleteErr(nil); err != nil {
		_ = d.machine.Transition(connection.StError, err.Error())
		return
	}
	if err := d.reconnectWith(ctx, id, st); err != nil {
		_ = d.failConnect(ctx, err, true)
	}
}

// reconnectWith restarts the core on the SAME server (network-change
// recovery). It never re-picks: serverID (the active server) or, when
// empty, the stored manual selection is the only possible target.
func (d *Daemon) reconnectWith(ctx context.Context, serverID string, st settings.Settings) error {
	d.mu.Lock()
	wanted := serverID
	if wanted == "" {
		wanted = d.sel.ServerID
	}
	var target *servers.Server
	if wanted != "" && wanted != "auto" {
		for _, s := range d.serverList {
			if s.ID == wanted {
				copy := *s
				target = &copy
				break
			}
		}
	}
	tunApplied := d.appliedTun
	d.mu.Unlock()
	if target == nil {
		return fmt.Errorf("no server to reconnect to: pick a server first")
	}
	// Applied-state handling across reconnect:
	//
	//   - Kill switch wanted again: KEEP it in force (fail-closed)
	//     through the core restart — tearing it down first reopened
	//     egress with no tunnel for the whole gap. Re-apply
	//     atomically with the union of old + target endpoint allows
	//     before restarting (helpers preserve the pre-lockdown
	//     snapshot on re-apply, so a later OFF still restores the
	//     ORIGINAL policy).
	//   - Kill switch no longer wanted: full cleanupApplied (also
	//     re-opens egress for the restart below).
	//
	// TUN cleanup runs either way (the device dies with the old
	// core; a stale leftover must not survive into the new session).
	if st.KillSwitch {
		if tunApplied {
			if err := d.cleanupTun(); err != nil {
				return fmt.Errorf("reconnect TUN cleanup: %w", err)
			}
		}
		// bringUp atomically re-applies the union before core start.
	} else if err := d.cleanupApplied(); err != nil {
		return err
	}
	_ = d.machine.Transition(connection.StConnecting, target.DisplayName())
	d.machine.SetServer(target.ID)
	cfgBytes, clashSecret, err := d.renderConfig(ctx, target, st)
	if err != nil {
		return err
	}
	cfgPath := filepath.Join(d.dataDir, "core.json")
	if err := writeSecretFile(cfgPath, cfgBytes); err != nil {
		return err
	}
	if err := d.bringUp(ctx, target, cfgPath, clashSecret, st); err != nil {
		return err
	}
	d.startMonitors(st)
	return nil
}

func (d *Daemon) onNetworkChange(m *monSet, st settings.Settings) {
	m.probeMu.Lock()
	defer m.probeMu.Unlock()
	if !d.monActive(m) || !d.hasSession() {
		d.log.Info("network change: standing down, machine is %s", d.machine.State())
		return
	}
	// Confirm failures on the new network before rebuilding the TUN.
	m.failCount = 0
	for i := 0; i < st.Threshold(2); i++ {
		if i > 0 {
			select {
			case <-m.ctx.Done():
				return
			case <-time.After(5 * time.Second):
			}
		}
		err := d.probeSession(m, st)
		d.recordProbe(m, err, true)
		if err == nil || m.ctx.Err() != nil {
			return
		}
	}
}

// --- subscriptions refresh ---

func (d *Daemon) refreshSubscriptions(onlyID string) (int, error) {
	d.mu.Lock()
	subs := make([]*subscriptions.Subscription, len(d.subs))
	for i, s := range d.subs {
		cp := *s
		subs[i] = &cp
	}
	policy := d.settings.Advanced
	knownTun, kill := d.appliedTun, d.appliedKill
	d.mu.Unlock()

	f := subscriptions.NewHTTPFetcher(30 * time.Second)
	f.KeepDuplicates = policy.KeepDuplicates
	d.monMu.Lock()
	m := d.mons
	d.monMu.Unlock()
	if policy.SubRoute == "direct" {
		if kill {
			return 0, fmt.Errorf("direct subscription refresh blocked by kill switch")
		}
		if knownTun {
			iface, err := routing.Uplink()
			if err != nil {
				return 0, err
			}
			f.BindSockets(controlpkg.BindToInterface(controlpkg.NewDefaultInterfaceFinder(), iface.Name, iface.Index))
		} else {
			f.BindSockets(nil)
		}
	} else {
		f.ProxyOnly = policy.SubRoute == "vpn"
		if m != nil && d.hasSession() && m.settings.MixedPort > 0 {
			f.TryProxy = true
			f.ProxyURL = fmt.Sprintf("http://127.0.0.1:%d", m.settings.MixedPort)
		}
		if f.ProxyOnly && (f.ProxyURL == "" || !d.machine.Connected()) {
			return 0, fmt.Errorf("subscription refresh requires a connected mixed proxy")
		}
	}
	var targets []*subscriptions.Subscription
	for _, s := range subs {
		if onlyID == "" || s.ID == onlyID {
			targets = append(targets, s)
		}
	}
	parent := context.Background()
	if f.ProxyOnly {
		parent = m.ctx
	}
	ctx, cancel := context.WithTimeout(parent, 5*time.Minute)
	defer cancel()
	fresh, updated := subscriptions.UpdateAll(ctx, f, targets)

	d.mu.Lock()
	// Apply fetch results onto the CURRENT subscription records, in
	// their current order. The previous map-overlay rebuilt d.subs
	// from a Go map (random order every refresh), resurrected
	// subscriptions deleted while the fetch was in flight (their
	// stale copies were overlaid back into byID and their fresh
	// servers merged in), and clobbered edits made during the fetch
	// with the snapshot taken before it.
	updatedByID := map[string]*subscriptions.Subscription{}
	for _, u := range updated {
		updatedByID[u.ID] = u
	}
	// Membership: locals always survive; servers of successfully
	// refreshed subs are replaced by the merge; everything else
	// (untouched, failed, disabled, or deleted subs) is preserved
	// stale / kept out entirely.
	refreshed := map[string]bool{}
	for _, cur := range d.subs {
		u, ok := updatedByID[cur.ID]
		if !ok || !cur.Enabled || !u.Enabled || cur.URL != u.URL || cur.UserAgent != u.UserAgent {
			continue
		}
		// Only fetch metadata transfers; the current record keeps
		// any name/url/enabled edits made during the fetch.
		cur.LastError = u.LastError
		cur.LastUpdate = u.LastUpdate
		cur.Traffic = u.Traffic
		cur.ServerCount = u.ServerCount
		if u.LastError == "" && cur.Enabled {
			refreshed[cur.ID] = true
		}
	}
	merged := subscriptions.Merge(d.serverList, fresh)
	var next []*servers.Server
	for _, s := range d.serverList {
		if s.SubscriptionID == "" {
			next = append(next, s) // local
		} else if !refreshed[s.SubscriptionID] {
			next = append(next, s) // stale but preserved
		}
	}
	// Fresh servers only enter for subs still present and actually
	// refreshed (a mid-fetch delete/disable discards its fetch).
	for _, s := range merged {
		if refreshed[s.SubscriptionID] {
			next = append(next, s)
		}
	}
	d.serverList = next
	d.persistServers()
	d.mu.Unlock()
	d.broadcastServers()
	d.broadcastSubs()
	n := len(refreshed)
	if onlyID != "" && n == 0 {
		return 0, fmt.Errorf("subscription update failed")
	}
	return n, nil
}

func (d *Daemon) broadcastServers() {
	// Deep-copy under the lock: Broadcast marshals AFTER this
	// returns, concurrently with health/latency mutations of the
	// live records — marshaling the live slice raced those writes
	// (hListServers already copies for exactly this reason).
	d.mu.Lock()
	list := make([]servers.Server, len(d.serverList))
	for i, s := range d.serverList {
		list[i] = *s
	}
	d.mu.Unlock()
	d.ipc.Broadcast(ipc.EventServers, list)
}

func (d *Daemon) broadcastSubs() {
	d.mu.Lock()
	subs := make([]subscriptions.Subscription, len(d.subs))
	for i, s := range d.subs {
		subs[i] = *s
	}
	d.mu.Unlock()
	d.ipc.Broadcast(ipc.EventSubscriptions, subs)
}

// --- IPC handlers ---

func (d *Daemon) registerHandlers() {
	d.ipc.Handle("connection.probe", func(json.RawMessage) (any, error) {
		d.monMu.Lock()
		m := d.mons
		d.monMu.Unlock()
		if m == nil || !d.machine.Connected() {
			return false, nil
		}
		ctx, cancel := context.WithTimeout(m.ctx, 7*time.Second)
		defer cancel()
		return d.probePaths(ctx, m.settings) == nil && d.monActive(m), nil
	})
	d.ipc.Handle("backup.snapshot", func(json.RawMessage) (any, error) {
		d.mu.Lock()
		defer d.mu.Unlock()
		raw, err := json.Marshal(backup.Records{Servers: d.serverList, Subs: d.subs, Selected: d.sel.ServerID, Settings: d.settings})
		return json.RawMessage(raw), err
	})
	d.ipc.Handle("backup.restore", func(p json.RawMessage) (any, error) {
		if !d.connMu.TryLock() {
			return nil, errors.New("connection change in progress")
		}
		defer d.connMu.Unlock()
		d.settingsWriteMu.Lock()
		defer d.settingsWriteMu.Unlock()
		d.mu.Lock()
		current := backup.Records{Servers: d.serverList, Subs: d.subs, Selected: d.sel.ServerID, Settings: d.settings}
		next, err := backup.Restore(d.store, current, p, false)
		if err == nil {
			d.serverList, d.subs, d.sel.ServerID, d.settings = next.Servers, next.Subs, next.Selected, next.Settings
		}
		d.mu.Unlock()
		if err != nil {
			return nil, err
		}
		d.broadcastServers()
		d.broadcastSubs()
		return true, nil
	})
	d.ipc.Handle(ipc.MethodPing, d.hPing)
	d.ipc.Handle(ipc.MethodGetState, d.hGetState)
	d.ipc.Handle(ipc.MethodGetSettings, d.hGetSettings)
	d.ipc.Handle("apps.hosts", func(p json.RawMessage) (any, error) {
		var req struct{ App string }
		if err := json.Unmarshal(p, &req); err != nil {
			return nil, err
		}
		d.monMu.Lock()
		m := d.mons
		d.monMu.Unlock()
		if m == nil || m.clash == nil || !m.settings.TunEnabled {
			return nil, fmt.Errorf("connect with TUN first")
		}
		return m.clash.AppHosts(m.ctx, req.App, false)
	})
	d.ipc.Handle(ipc.MethodUpdateSettings, d.hUpdateSettings)
	d.ipc.Handle("keyring.enable", func(p json.RawMessage) (any, error) {
		if err := d.store.Unlock(true); err != nil {
			return nil, err
		}
		return true, nil
	})
	d.ipc.Handle(ipc.MethodGetLogs, d.hGetLogs)
	d.ipc.Handle(ipc.MethodClearLogs, d.hClearLogs)
	d.ipc.Handle(ipc.MethodConnect, d.hConnect)
	d.ipc.Handle(ipc.MethodDisconnect, d.hDisconnect)
	d.ipc.Handle(ipc.MethodListServers, d.hListServers)
	d.ipc.Handle(ipc.MethodSelectServer, d.hSelectServer)
	d.ipc.Handle(ipc.MethodTestServer, d.hTestServer)
	d.ipc.Handle("servers.cancelTest", d.hCancelTest)
	d.ipc.Handle(ipc.MethodAddServer, d.hAddServer)
	d.ipc.Handle(ipc.MethodImportServers, d.hImportServers)
	d.ipc.Handle(ipc.MethodUpdateServer, d.hUpdateServer)
	// servers.edit is an exact alias of servers.update (same handler,
	// same {server} -> Server contract), matching subscriptions.edit.
	d.ipc.Handle(ipc.MethodEditServer, d.hUpdateServer)
	d.ipc.Handle(ipc.MethodRemoveServer, d.hRemoveServer)
	d.ipc.Handle(ipc.MethodDuplicateServer, d.hDuplicateServer)
	d.ipc.Handle(ipc.MethodExportServer, d.hExportServer)
	d.ipc.Handle(ipc.MethodAddSubscription, d.hAddSubscription)
	d.ipc.Handle(ipc.MethodListSubscriptions, d.hListSubscriptions)
	d.ipc.Handle(ipc.MethodEditSubscription, d.hEditSubscription)
	d.ipc.Handle(ipc.MethodUpdateSubscription, d.hUpdateSubscription)
	d.ipc.Handle(ipc.MethodRemoveSubscription, d.hRemoveSubscription)
	d.ipc.Handle(ipc.MethodGetStats, d.hGetStats)
	d.ipc.Handle(ipc.MethodAppsList, d.hAppsList)
	d.ipc.Handle(ipc.MethodUIGet, d.hUIGet)
	d.ipc.Handle(ipc.MethodUIUpdate, d.hUIUpdate)
	d.ipc.Handle(ipc.MethodUpdateCheck, d.hUpdateCheck)
	d.ipc.Handle(ipc.MethodUpdateStatus, d.hUpdateStatus)
	d.ipc.Handle(ipc.MethodUpdateDownload, d.hUpdateDownload)
	d.ipc.Handle(ipc.MethodUpdateCancel, d.hUpdateCancel)
	d.ipc.Handle(ipc.MethodUpdateInstall, d.hUpdateInstall)
	d.ipc.Handle(ipc.MethodUpdateDismiss, d.hUpdateDismiss)
	d.ipc.Handle(ipc.MethodAuthStatus, d.hAuthStatus)
	d.ipc.Handle(ipc.MethodAuthSet, d.hAuthSet)
	d.ipc.Handle(ipc.MethodAuthClear, d.hAuthClear)
	if d.sudo != nil {
		d.ipc.Handle("auth.remember", d.sudo.remember)
		d.ipc.Handle("auth.forget", d.sudo.forget)
	}
	d.ipc.Handle(ipc.MethodShutdown, d.hShutdown)
}

// hShutdown is the desktop quit path: acknowledge, then tear down the
// tunnel and exit from run(). Deferring by a moment lets this response
// reach the UI before the socket closes.
func (d *Daemon) hShutdown(json.RawMessage) (any, error) {
	d.beginShutdown()
	d.log.Info("daemon.shutdown received")
	time.AfterFunc(150*time.Millisecond, d.requestShutdown)
	return map[string]any{"ok": true}, nil
}

// --- elevation (auth.*) ---

func (d *Daemon) hAuthStatus(p json.RawMessage) (any, error) {
	mech := "none"
	switch {
	case platform.IsElevated():
		mech = "direct"
	case platform.HelperRunnerOverride() != nil:
		mech = "override"
	case platform.IsWindows():
		mech = "uac"
	case d.sudo != nil && d.sudo.enabled.Load():
		mech = "sudo"
	default:
		mech = "polkit"
	}
	return map[string]any{
		"needed":    false,
		"cached":    false,
		"mechanism": mech,
	}, nil
}

func (d *Daemon) hAuthSet(p json.RawMessage) (any, error) {
	return nil, errors.New("authorization is handled by the operating system")
}

func (d *Daemon) hAuthClear(p json.RawMessage) (any, error) {
	return map[string]bool{"cleared": true}, nil
}

func (d *Daemon) hPing(p json.RawMessage) (any, error) {
	return map[string]string{"version": ipc.Version}, nil
}

func (d *Daemon) hGetState(p json.RawMessage) (any, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	return map[string]any{
		"state":            string(d.machine.State()),
		"killSwitchActive": d.appliedKill,
		"server":           d.machine.ServerID(),
		// Manual selection, distinct from the connected server above.
		// Lets the Dashboard show "connected X" vs "selected Y".
		// Additive: older UIs ignore it.
		"selectedServer":   d.sel.ServerID,
		"settings":         d.settings,
		"protectedRecords": d.store.Protected(),
		"sudoEnabled":      d.sudo != nil && d.sudo.enabled.Load(),
		"sudoStored":       d.sudo != nil && d.sudo.stored.Load(),
		"foreignTun":       platform.OtherTunInterfaces(),
	}, nil
}

func (d *Daemon) hGetSettings(p json.RawMessage) (any, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.settings, nil
}

func (d *Daemon) hUpdateSettings(p json.RawMessage) (any, error) {
	// Serialize the whole read-modify-write-save cycle: concurrent
	// partial updates built on the same base used to lose writes
	// (second overwrote first), and a save failure left the new
	// values applied in memory despite the caller seeing an error.
	d.settingsWriteMu.Lock()
	defer d.settingsWriteMu.Unlock()
	// Partial update: start from the current settings so fields absent
	// from the request keep their existing values.
	d.mu.Lock()
	s := d.settings
	d.mu.Unlock()
	s.DomainRules = append([]string(nil), s.DomainRules...)
	s.SplitApps = append([]string(nil), s.SplitApps...)
	s.AppRoutes = append([]settings.AppRoute(nil), s.AppRoutes...)
	if err := json.Unmarshal(p, &s); err != nil {
		return nil, fmt.Errorf("bad settings: %w", err)
	}
	// Conflict must run before Validate: Validate would silently
	// resolve the combination and the user would never learn why their
	// split apps stopped working.
	if err := s.Conflict(); err != nil {
		return nil, err
	}
	d.mu.Lock()
	routeErr := configgen.CheckAppUpdate(d.settings, s, d.serverList, false)
	d.mu.Unlock()
	if routeErr != nil {
		return nil, routeErr
	}
	// Reject an out-of-range MTU instead of silently normalizing it.
	if err := s.ValidateMTU(); err != nil {
		return nil, err
	}
	// Split-app input errors surface before Validate (which would
	// silently drop/truncate them and pretend the update succeeded).
	if err := checkSplitApps(s.SplitApps); err != nil {
		return nil, err
	}
	// Binary paths aim the ELEVATED helper/core launch: validate at
	// the door (root-owned or shipped-next-to-daemon only), not just
	// at launch time — a planted settings.json must be rejected
	// here with a clear error instead of stored for later elevation.
	if s.CorePath != "" {
		if err := platform.TrustedBinary(s.CorePath); err != nil {
			return nil, fmt.Errorf("corePath untrusted: %w", err)
		}
	}
	if s.HelperPath != "" {
		if err := platform.TrustedBinary(s.HelperPath); err != nil {
			return nil, fmt.Errorf("helperPath untrusted: %w", err)
		}
	}
	s.Validate()
	// Persist BEFORE applying: a failed save must leave the live
	// settings untouched (callers see the error and retry).
	if err := d.store.Save(persistence.DocSettings, &s); err != nil {
		return nil, err
	}
	d.mu.Lock()
	d.settings = s
	d.mu.Unlock()
	if d.logFile != nil {
		d.logFile.retention(s.LogRetention)
	}
	return s, nil
}

// checkSplitApps rejects split-tunnel lists the UI should not have sent:
// more than MaxSplitApps entries, or entries that normalize to nothing
// (invalid manual entry — Validate would silently drop them and the
// caller would think they were saved).
func checkSplitApps(list []string) error {
	if len(list) > settings.MaxSplitApps {
		return fmt.Errorf("split app list exceeds %d apps (got %d); remove some first",
			settings.MaxSplitApps, len(list))
	}
	for _, e := range list {
		if apps.NormalizeAppID(e) == "" {
			return fmt.Errorf("invalid app entry %q (expected an executable name like \"firefox\")", e)
		}
	}
	return nil
}

func (d *Daemon) hGetLogs(p json.RawMessage) (any, error) {
	// Contract: {n?, level?}. Older clients send no payload; keep the
	// 200/DEBUG defaults for them instead of rejecting the call.
	n := 200
	minLevel := logging.DEBUG
	if len(p) > 0 {
		var req struct {
			N     *int            `json:"n"`
			Level json.RawMessage `json:"level"`
		}
		if err := json.Unmarshal(p, &req); err != nil {
			return nil, fmt.Errorf("bad logs request: %w", err)
		}
		if req.N != nil {
			n = *req.N
			if n < 0 {
				return nil, fmt.Errorf("bad log count %d (want >= 0)", n)
			}
			if n > 2000 {
				n = 2000
			}
		}
		if len(req.Level) > 0 && string(req.Level) != "null" {
			var name string
			var num int
			switch {
			case json.Unmarshal(req.Level, &name) == nil:
				switch strings.ToLower(strings.TrimSpace(name)) {
				case "debug":
					minLevel = logging.DEBUG
				case "info":
					minLevel = logging.INFO
				case "warn", "warning":
					minLevel = logging.WARN
				case "error":
					minLevel = logging.ERROR
				default:
					return nil, fmt.Errorf("bad log level %q (want debug/info/warn/error)", name)
				}
			case json.Unmarshal(req.Level, &num) == nil:
				if num < int(logging.DEBUG) || num > int(logging.ERROR) {
					return nil, fmt.Errorf("bad log level %d (want 0..3)", num)
				}
				minLevel = logging.Level(num)
			default:
				return nil, fmt.Errorf("bad log level %s", string(req.Level))
			}
		}
	}
	if n == 0 {
		// Recent(0) means "all" internally; the IPC contract treats an
		// explicit n=0 as "none".
		return []logging.Entry{}, nil
	}
	return d.log.Recent(n, minLevel), nil
}

func (d *Daemon) hClearLogs(p json.RawMessage) (any, error) {
	d.coreLogs.mu.Lock()
	defer d.coreLogs.mu.Unlock()
	d.coreLogs.reset()
	d.log.Clear()
	if d.logFile != nil {
		d.logFile.clear()
	}
	return map[string]bool{"cleared": true}, nil
}

func (d *Daemon) hConnect(p json.RawMessage) (any, error) {
	var req struct {
		ServerID string `json:"serverId"`
	}
	if len(p) > 0 {
		if err := json.Unmarshal(p, &req); err != nil {
			return nil, fmt.Errorf("bad connect request: %w", err)
		}
	}
	// Only clean, intentional cancellation is a normal disconnected reply.
	// Joined errors include incomplete teardown and must reach the UI.
	if err := d.Connect(req.ServerID); err == context.Canceled {
		return map[string]string{"state": string(connection.StDisconnected)}, nil
	} else if err != nil {
		return nil, err
	}
	return map[string]string{"state": string(d.machine.State())}, nil
}

func (d *Daemon) hDisconnect(p json.RawMessage) (any, error) {
	if err := d.Disconnect("user"); err != nil {
		return nil, err
	}
	return map[string]string{"state": string(d.machine.State())}, nil
}

func (d *Daemon) hListServers(p json.RawMessage) (any, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.serverList == nil {
		return []*servers.Server{}, nil
	}
	// Deep-copy: handlers run on their own goroutine and marshal after
	// this lock is released; returning live pointers races concurrent
	// health/latency mutations (torn reads under the race detector).
	out := make([]*servers.Server, len(d.serverList))
	for i, s := range d.serverList {
		cp := *s
		out[i] = &cp
	}
	return out, nil
}

func (d *Daemon) hSelectServer(p json.RawMessage) (any, error) {
	var req struct {
		ServerID string `json:"serverId"`
	}
	if err := json.Unmarshal(p, &req); err != nil {
		return nil, fmt.Errorf("bad select request: %w", err)
	}
	// AUTO is removed, not hidden: ""/"auto" can never select a
	// server or trigger best-server picking anywhere in the daemon.
	if req.ServerID == "" || req.ServerID == "auto" {
		return nil, fmt.Errorf("AUTO selection removed: pick a specific server")
	}
	d.mu.Lock()
	found := false
	for _, s := range d.serverList {
		if s.ID == req.ServerID {
			found = true
			break
		}
	}
	if !found {
		d.mu.Unlock()
		return nil, fmt.Errorf("server %q not found", req.ServerID)
	}
	d.sel = selection{ServerID: req.ServerID}
	d.persistServers()
	sel := d.sel
	d.mu.Unlock()
	return sel, nil
}

func (d *Daemon) cancelTests() {
	d.mu.Lock()
	d.tests.Cancel()
	d.mu.Unlock()
}

func (d *Daemon) hCancelTest(p json.RawMessage) (any, error) {
	var req struct {
		RunID string `json:"runId"`
	}
	if len(p) != 0 {
		if err := json.Unmarshal(p, &req); err != nil {
			return nil, err
		}
	}
	d.mu.Lock()
	d.tests.CancelRun(req.RunID)
	d.mu.Unlock()
	return struct{}{}, nil
}

func (d *Daemon) hTestServer(p json.RawMessage) (any, error) {
	var req tester.Request
	if len(p) > 0 {
		if err := json.Unmarshal(p, &req); err != nil {
			return nil, fmt.Errorf("bad test request: %w", err)
		}
	}
	if !d.connMu.TryLock() {
		return nil, fmt.Errorf("connection changing")
	}
	defer d.connMu.Unlock()
	d.mu.Lock()
	tun, kill := d.appliedTun, d.appliedKill
	d.mu.Unlock()
	var control tester.Control
	if kill {
		return nil, fmt.Errorf("disconnect before testing other servers with the kill switch enabled")
	}
	if tun {
		iface, err := routing.Uplink()
		if err != nil {
			return nil, err
		}
		bind := controlpkg.BindToInterface(controlpkg.NewDefaultInterfaceFinder(), iface.Name, iface.Index)
		control = func(network, addr string, raw syscall.RawConn) error {
			if err := bind(network, addr, raw); err != nil {
				return fmt.Errorf("%w: %v", tester.ErrUplink, err)
			}
			return nil
		}
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	if err := d.tests.Start(&d.mu, req, &d.serverList, d.settings, control, d.ipc.Broadcast, d.persistServers); err != nil {
		return nil, err
	}
	return map[string]bool{"started": true}, nil
}

func (d *Daemon) hImportServers(p json.RawMessage) (any, error) {
	var req struct {
		Text string `json:"text"`
	}
	if err := json.Unmarshal(p, &req); err != nil {
		return nil, fmt.Errorf("invalid server import")
	}
	batch, err := servers.ParseManualLinks(req.Text)
	if err != nil {
		return nil, err
	}
	d.mu.Lock()
	rows, result := batch.AppendTo(d.serverList, d.settings.KeepDuplicates)
	if result.Added > 0 {
		err = d.store.Save(persistence.DocServers, &rows)
		if err == nil {
			d.serverList = rows
		}
	}
	d.mu.Unlock()
	if err != nil {
		return nil, err
	}
	if result.Added > 0 {
		d.broadcastServers()
	}
	return result, nil
}

// hAddServer imports one server from a share link ({link}) or stores a
// full record ({server}, ID assigned when empty).
func (d *Daemon) hAddServer(p json.RawMessage) (any, error) {
	var req struct {
		Link   string          `json:"link"`
		Server *servers.Server `json:"server"`
	}
	if err := json.Unmarshal(p, &req); err != nil {
		return nil, fmt.Errorf("bad add request: %w", err)
	}
	var s *servers.Server
	if req.Link != "" {
		parsed, err := servers.ParseShareLink(req.Link)
		if err != nil {
			return nil, fmt.Errorf("cannot import server: %w", err)
		}
		s = parsed
	} else if req.Server != nil {
		s = req.Server
	} else {
		return nil, fmt.Errorf("add needs a link or a server object")
	}
	s.Normalize()
	if err := s.Validate(); err != nil {
		return nil, err
	}
	d.mu.Lock()
	d.serverList = append(d.serverList, s)
	d.persistServers()
	d.mu.Unlock()
	d.broadcastServers()
	return s, nil
}

// hUpdateServer replaces the stored record with a new one (same ID).
// Test results survive the edit; subscription-owned servers keep their
// subscription tag.
func (d *Daemon) hUpdateServer(p json.RawMessage) (any, error) {
	var req struct {
		Server *servers.Server `json:"server"`
	}
	if err := json.Unmarshal(p, &req); err != nil || req.Server == nil {
		return nil, fmt.Errorf("bad update request")
	}
	upd := req.Server
	if upd.ID == "" {
		return nil, fmt.Errorf("update needs a server id")
	}
	upd.Normalize()
	if err := upd.Validate(); err != nil {
		return nil, err
	}
	d.mu.Lock()
	for i, s := range d.serverList {
		if s.ID == upd.ID {
			upd.CopyTestsFrom(s)
			if upd.SubscriptionID == "" {
				upd.SubscriptionID = s.SubscriptionID
			}
			d.serverList[i] = upd
			d.persistServers()
			d.mu.Unlock()
			d.broadcastServers()
			return upd, nil
		}
	}
	d.mu.Unlock()
	return nil, fmt.Errorf("server %q not found", upd.ID)
}

// hRemoveServer deletes a server. The active server and members of
// subscriptions are protected with friendly errors.
func (d *Daemon) hRemoveServer(p json.RawMessage) (any, error) {
	var req struct {
		ID string `json:"id"`
	}
	if err := json.Unmarshal(p, &req); err != nil || req.ID == "" {
		return nil, fmt.Errorf("bad remove request")
	}
	if d.hasSession() && d.machine.ServerID() == req.ID {
		return nil, fmt.Errorf("disconnect first: %s is the active connection", "this server")
	}
	d.mu.Lock()
	for i, s := range d.serverList {
		if s.ID == req.ID {
			if s.SubscriptionID != "" {
				d.mu.Unlock()
				return nil, fmt.Errorf("this server belongs to a subscription and returns on next update; remove the subscription instead")
			}
			d.serverList = append(d.serverList[:i], d.serverList[i+1:]...)
			if d.sel.ServerID == req.ID {
				d.sel = selection{}
			}
			d.persistServers()
			d.mu.Unlock()
			d.broadcastServers()
			return map[string]bool{"removed": true}, nil
		}
	}
	d.mu.Unlock()
	return nil, fmt.Errorf("server %q not found", req.ID)
}

// hDuplicateServer copies a server under a new ID.
func (d *Daemon) hDuplicateServer(p json.RawMessage) (any, error) {
	var req struct {
		ID string `json:"id"`
	}
	if err := json.Unmarshal(p, &req); err != nil || req.ID == "" {
		return nil, fmt.Errorf("bad duplicate request")
	}
	d.mu.Lock()
	for _, s := range d.serverList {
		if s.ID == req.ID {
			cp := *s
			cp.ID = servers.NewID()
			cp.Name = s.DisplayName() + " (copy)"
			cp.CustomName = ""
			cp.SubscriptionID = ""
			cp.LatencyMs, cp.Health = -1, servers.HealthUnknown
			cp.RealDelay, cp.DownloadBps, cp.LastTest = false, 0, time.Time{}
			d.serverList = append(d.serverList, &cp)
			d.persistServers()
			d.mu.Unlock()
			d.broadcastServers()
			return &cp, nil
		}
	}
	d.mu.Unlock()
	return nil, fmt.Errorf("server %q not found", req.ID)
}

// hExportServer renders a server back to its share link.
func (d *Daemon) hExportServer(p json.RawMessage) (any, error) {
	var req struct {
		ID       string `json:"id"`
		ServerID string `json:"serverId"`
	}
	if err := json.Unmarshal(p, &req); err != nil {
		return nil, fmt.Errorf("bad export request")
	}
	id := req.ID
	if id == "" {
		id = req.ServerID
	}
	if id == "" {
		return nil, fmt.Errorf("bad export request")
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	for _, s := range d.serverList {
		if s.ID == id {
			link, err := servers.ExportShareLink(s)
			if err != nil {
				return nil, err
			}
			return map[string]string{"link": link}, nil
		}
	}
	return nil, fmt.Errorf("server %q not found", id)
}

func (d *Daemon) hAddSubscription(p json.RawMessage) (any, error) {
	var req struct {
		Name      string `json:"name"`
		URL       string `json:"url"`
		UserAgent string `json:"userAgent"`
		Interval  int    `json:"updateIntervalMin"`
		Enabled   *bool  `json:"enabled"`
	}
	if err := json.Unmarshal(p, &req); err != nil {
		return nil, fmt.Errorf("bad subscription request: %w", err)
	}
	if req.Interval < 0 || req.Interval > 525600 {
		return nil, fmt.Errorf("invalid refresh interval")
	}
	sub := &subscriptions.Subscription{
		ID:        servers.NewID(),
		Name:      req.Name,
		URL:       req.URL,
		UserAgent: req.UserAgent, UpdateInterval: time.Duration(req.Interval) * time.Minute,
		Enabled: req.Enabled == nil || *req.Enabled,
	}
	if sub.Name == "" {
		sub.Name = sub.URL
	}
	if err := subscriptions.Validate(sub); err != nil {
		return nil, err
	}
	d.mu.Lock()
	d.subs = append(d.subs, sub)
	d.persistServers()
	d.mu.Unlock()
	d.broadcastSubs()
	// Fetch now (mobile parity): a just-added subscription with zero
	// servers until a manual Update reads as broken. A fetch failure
	// is recorded on the subscription (LastError, broadcast by
	// refreshSubscriptions) and does NOT fail the add — the record
	// exists and the UI shows the error on it.
	if _, err := d.refreshSubscriptions(sub.ID); err != nil {
		d.log.Warn("subscription %s initial fetch: %v", sub.ID, err)
	}
	d.mu.Lock()
	cp := *sub
	d.mu.Unlock()
	return &cp, nil
}

func (d *Daemon) hListSubscriptions(p json.RawMessage) (any, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.subs == nil {
		return []*subscriptions.Subscription{}, nil
	}
	// Copy-out like hListServers: marshaling happens after unlock.
	out := make([]*subscriptions.Subscription, len(d.subs))
	for i, s := range d.subs {
		cp := *s
		out[i] = &cp
	}
	return out, nil
}

// hEditSubscription updates subscription settings (rename, URL,
// enabled flag, auto-update interval in minutes, user agent).
func (d *Daemon) hEditSubscription(p json.RawMessage) (any, error) {
	var req struct {
		ID             string  `json:"id"`
		Name           string  `json:"name"`
		URL            string  `json:"url"`
		Enabled        *bool   `json:"enabled"`
		UpdateInterval *int    `json:"updateIntervalMin"`
		UserAgent      *string `json:"userAgent"`
	}
	if err := json.Unmarshal(p, &req); err != nil || req.ID == "" {
		return nil, fmt.Errorf("bad edit request")
	}
	d.mu.Lock()
	for _, s := range d.subs {
		if s.ID == req.ID {
			// Validate a candidate copy BEFORE mutating the live
			// record: the old order wrote s.URL first, so a
			// rejected edit still replaced the stored URL.
			cand := *s
			if req.Name != "" {
				cand.Name = req.Name
			}
			if req.URL != "" {
				cand.URL = req.URL
			}
			if req.Enabled != nil {
				cand.Enabled = *req.Enabled
			}
			if req.UpdateInterval != nil {
				if *req.UpdateInterval < 0 || *req.UpdateInterval > 525600 {
					d.mu.Unlock()
					return nil, fmt.Errorf("invalid subscription interval")
				}
				cand.UpdateInterval = time.Duration(*req.UpdateInterval) * time.Minute
			}
			if req.UserAgent != nil {
				cand.UserAgent = *req.UserAgent
			}
			if err := subscriptions.Validate(&cand); err != nil {
				d.mu.Unlock()
				return nil, err
			}
			*s = cand
			d.persistServers()
			enabled := cand.Enabled
			d.mu.Unlock()
			d.broadcastSubs()
			// Refresh after edit (mobile parity), especially on a
			// URL change: without it the server list kept showing
			// the OLD subscription's servers indefinitely. Failure
			// lands in the record's LastError, not the edit result.
			if enabled {
				if _, err := d.refreshSubscriptions(req.ID); err != nil {
					d.log.Warn("subscription %s post-edit fetch: %v", req.ID, err)
				}
			}
			d.mu.Lock()
			cp := *s
			d.mu.Unlock()
			return &cp, nil
		}
	}
	d.mu.Unlock()
	return nil, fmt.Errorf("subscription %q not found", req.ID)
}

func (d *Daemon) hUpdateSubscription(p json.RawMessage) (any, error) {
	var req struct {
		ID string `json:"id"`
	}
	if len(p) > 0 {
		_ = json.Unmarshal(p, &req)
	}
	n, err := d.refreshSubscriptions(req.ID)
	if err != nil {
		return nil, err
	}
	return map[string]int{"updated": n}, nil
}

func (d *Daemon) hRemoveSubscription(p json.RawMessage) (any, error) {
	var req struct {
		ID string `json:"id"`
	}
	if err := json.Unmarshal(p, &req); err != nil || req.ID == "" {
		return nil, fmt.Errorf("bad remove request")
	}
	d.mu.Lock()
	found := false
	for _, s := range d.subs {
		if s.ID == req.ID {
			found = true
			break
		}
	}
	if !found {
		d.mu.Unlock()
		return nil, fmt.Errorf("subscription %q not found", req.ID)
	}
	// Never delete the server the live tunnel is using (the tunnel
	// would keep running on a vanished record), and never leave
	// the manual selection pointing at a deleted server.
	activeID := d.machine.ServerID()
	if d.hasSession() {
		for _, s := range d.serverList {
			if s.SubscriptionID == req.ID && s.ID == activeID {
				d.mu.Unlock()
				return nil, fmt.Errorf("subscription contains the connected server; disconnect first")
			}
		}
	}
	var subs []*subscriptions.Subscription
	for _, s := range d.subs {
		if s.ID != req.ID {
			subs = append(subs, s)
		}
	}
	var list []*servers.Server
	for _, s := range d.serverList {
		if s.SubscriptionID != req.ID {
			list = append(list, s)
		}
	}
	d.subs, d.serverList = subs, list
	if d.sel.ServerID != "" {
		kept := false
		for _, s := range list {
			if s.ID == d.sel.ServerID {
				kept = true
				break
			}
		}
		if !kept {
			d.sel = selection{}
		}
	}
	d.persistServers()
	d.mu.Unlock()
	d.broadcastServers()
	d.broadcastSubs()
	return map[string]bool{"removed": true}, nil
}

func (d *Daemon) hGetStats(p json.RawMessage) (any, error) {
	d.statsMu.Lock()
	tracker, connectAt := d.tracker, d.connectAt
	d.statsMu.Unlock()
	if !d.machine.Connected() || tracker == nil {
		// Contract shape is stable in both states; the UI reads fields
		// without checking for presence.
		return map[string]any{
			"connected":  false,
			"upRate":     int64(0),
			"downRate":   int64(0),
			"upTotal":    int64(0),
			"downTotal":  int64(0),
			"durationMs": int64(0),
		}, nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	snap, err := tracker.Sample(ctx)
	cancel()
	if err != nil {
		// Clash API can lag/refuse transiently right after connect;
		// stats.get must keep its stable shape instead of throwing
		// into the UI. Totals/baseline stay untouched for next sample.
		return map[string]any{
			"connected":  true,
			"upRate":     int64(0),
			"downRate":   int64(0),
			"upTotal":    int64(0),
			"downTotal":  int64(0),
			"durationMs": time.Since(connectAt).Milliseconds(),
		}, nil
	}
	upTotal, downTotal := d.sessionTotals(tracker, snap)
	return map[string]any{
		"connected":  true,
		"upRate":     snap.UpRate,
		"downRate":   snap.DownRate,
		"upTotal":    upTotal,
		"downTotal":  downTotal,
		"durationMs": time.Since(connectAt).Milliseconds(),
	}, nil
}

// hAppsList returns distinct running programs for the split-tunnel
// picker (read-only process inventory, most instances first). Never
// fails: an unreadable table yields an empty list.
func (d *Daemon) hAppsList(p json.RawMessage) (any, error) {
	return apps.List(), nil
}

// hUIGet returns persisted UI state (collapse maps etc.).
func (d *Daemon) hUIGet(p json.RawMessage) (any, error) {
	var state map[string]any
	if ok, err := d.store.Load(persistence.DocUIState, &state); err != nil {
		return nil, err
	} else if !ok {
		return map[string]any{}, nil
	}
	return state, nil
}

// hUIUpdate persists UI state.
func (d *Daemon) hUIUpdate(p json.RawMessage) (any, error) {
	var state map[string]any
	if err := json.Unmarshal(p, &state); err != nil {
		return nil, fmt.Errorf("bad ui state: %w", err)
	}
	if err := d.store.Save(persistence.DocUIState, &state); err != nil {
		return nil, err
	}
	return map[string]bool{"saved": true}, nil
}
