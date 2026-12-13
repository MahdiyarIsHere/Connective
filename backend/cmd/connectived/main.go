// Command connectived is the Connective backend daemon: it owns the
// connection state machine, subscriptions, servers, core supervision,
// health monitoring, failover and the IPC endpoint the Flutter UI talks
// to. The UI and daemon run unprivileged; TUN/firewall syscalls execute
// in connective-helper, elevated via the session sudo password the UI
// collects once per session (auth.* IPC methods; UAC per action on
// Windows).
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
	"syscall"
	"time"

	"connective/backend/internal/apps"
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
	"connective/backend/internal/selector"
	"connective/backend/internal/servers"
	"connective/backend/internal/settings"
	"connective/backend/internal/stats"
	"connective/backend/internal/subscriptions"
	"connective/backend/internal/sysproxy"
	"connective/backend/internal/tester"
	"connective/backend/internal/update"
)

// selection persists AUTO vs manual choice.
type selection struct {
	Auto     bool   `json:"auto"`
	ServerID string `json:"serverId,omitempty"`
}

// Daemon aggregates backend state. connMu serializes connect/disconnect
// so duplicate simultaneous connections are impossible.
type Daemon struct {
	log *logging.Logger
	// logFile persists INFO+ entries across daemon restarts; seeded
	// into the ring at boot and appended via the log sink (see
	// log_persist.go). May be nil in tests.
	logFile *daemonLogFile
	store   *persistence.Store
	dataDir string
	machine *connection.Machine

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
	// Test-run generation: overlapping bulk tests (manual hTestServer
	// goroutines racing quickTest in the connect path) used to apply
	// results out of order — a slower stale run overwrote fresher
	// Outcome/health. beginTestRun cancels + invalidates the old run.
	testRunMu  sync.Mutex
	testGen    int
	testCancel context.CancelFunc
	// sysproxyMgr applies the OS system proxy in proxy-only mode
	// (TUN off); nil in tests that do not exercise it.
	sysproxyMgr sysproxy.Manager
	// connCancel cancels the in-flight connectLocked (overall budget
	// or a Disconnect request); guarded by connCancelMu because
	// Disconnect reads it BEFORE taking connMu (which the connect
	// holds for its whole duration).
	connCancelMu sync.Mutex
	connCancel   context.CancelFunc
	coreMgr      *core.Manager
	// lastCorePid is the most recently stopped core's PID (connMu-held
	// paths only): disconnect verifies it is really gone instead of
	// reporting success over a still-running elevated core whose
	// helper stop failed (e.g. stale session password).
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
	monMu  sync.Mutex
	mons   *monSet
	monGen int
	// statsMu guards sessionUp/sessionDown + the baseline-pending
	// flag: bringUp (connMu) writes the baseline while the 1s stats
	// loop and stats.get handler read it concurrently.
	statsMu              sync.Mutex
	sessionUp            int64
	sessionDown          int64
	statsBaselinePending bool
	connectAt            time.Time
	failCount            int
	flapCount            int
	resolvHash           string
	// lastRecovery gates network-change reconnects (cooldown).
	lastRecovery time.Time
	// lastTargets preserves group-config ordering so failover can map a
	// server to its positional outbound tag (proxy-N).
	lastTargets []*servers.Server

	// auth is the session-scoped sudo password cache (Linux desktop).
	// The UI captures the password once per session in its own popup;
	// every privileged helper call then runs through `sudo -S` without
	// per-action polkit dialogs. Never persisted; dies with the daemon.
	auth *platform.SessionAuth

	ipc *ipc.Server

	// Shutdown coordination. shutdownCh closes exactly once (IPC
	// daemon.shutdown, signal, or last-client safety net); run() then
	// tears the tunnel down and exits. The client bookkeeping lets the
	// daemon outlive a crashed UI only by the short grace period.
	shutdownCh   chan struct{}
	shutdownOnce sync.Once
	clientMu     sync.Mutex
	hadClient    bool
	graceTimer   *time.Timer

	// instanceLock is the held flock/LockFileEx on the pidfile: the
	// atomic single-instance guard (the pidfile+dial probe remains
	// as the fallback for daemons started before locking existed).
	instanceLock *os.File

	// settingsWriteMu serializes settings read-modify-write cycles
	// (see hUpdateSettings).
	settingsWriteMu sync.Mutex
}

func main() {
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
		sel:         selection{Auto: true},
		auth:        &platform.SessionAuth{},
		sysproxyMgr: sysproxy.NewManagerAt(filepath.Join(dataDir, "sysproxy-state.json")),
	}
	// Durable log history: seed the ring with the previous run's INFO+
	// entries (so the Logs view doesn't reset to a lone "listening"
	// line on every daemon restart) and persist from now on. The sink
	// is replaced by wireLogSink once the IPC server exists; entries
	// logged before that are persisted here and reach the UI via its
	// boot-time logs.get pull.
	// Sudo ticket dies with the daemon (Clear runs `sudo -k` — bug44:
	// zeroing memory alone left a valid ticket behind).
	defer d.auth.Clear()
	d.logFile = newDaemonLogFile(dataDir)
	log.Seed(d.logFile.load())
	log.SetSink(d.logFile.appendEntry)
	// Single-instance guard FIRST — before loadState/reconcileApplied/
	// initUpdates: a duplicate daemon used to run the boot reconciler
	// (killswitch-off, tun-cleanup, stale-core stop) against the LIVE
	// daemon's session before being refused at Listen. The pidfile
	// check comes first (a bare dial registers a client and arms the
	// last-client self-shutdown); the flock closes the simultaneous-
	// starter window. A lock-infra failure other than "running" falls
	// back to the probes rather than refusing to start at all.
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
	if pid := liveDaemonPid(sockPath); pid > 0 {
		return fmt.Errorf("connectived already running (pid %d); refusing to start a second instance", pid)
	}
	if c, derr := net.DialTimeout("unix", sockPath, 300*time.Millisecond); derr == nil {
		c.Close()
		return fmt.Errorf("connectived already running (socket %s answers); refusing to start a second instance", sockPath)
	}
	pidPath := sockPath + ".pid"
	if lockFile, lerr := platform.AcquireInstanceLock(pidPath); lerr == nil {
		d.instanceLock = lockFile
		defer lockFile.Close()
	} else if errors.Is(lerr, platform.ErrInstanceRunning) {
		return fmt.Errorf("connectived already running (instance lock held); refusing to start a second instance")
	} else {
		log.Warn("could not take instance lock (%v); falling back to pidfile/dial checks", lerr)
	}
	d.loadState()
	// Undo kill switch/TUN state left behind by a crash before anything
	// can connect (synchronous: no connect may race the cleanup).
	d.reconcileApplied()
	// The IPC server must exist before initUpdates: Manager.Init can
	// seed a boot announcement synchronously, and OnEvent broadcasts it
	// through d.ipc (a nil server panicked on the first boot after an
	// update — result.json present, no recover anywhere in the daemon).
	d.ipc = ipc.NewServer()
	d.shutdownCh = make(chan struct{})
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
	// Written through the locked handle when we hold the lock.
	if d.instanceLock != nil {
		if _, werr := d.instanceLock.Seek(0, 0); werr == nil {
			_ = d.instanceLock.Truncate(0)
			_, _ = d.instanceLock.WriteString(strconv.Itoa(os.Getpid()))
		}
	} else if err := os.WriteFile(pidPath, []byte(strconv.Itoa(os.Getpid())), 0o600); err != nil {
		log.Warn("could not write pid file %s: %v", pidPath, err)
	}
	go d.ipc.Serve(l)
	log.Info("connectived listening on %s", sockPath)
	d.machine.Subscribe(func(e connection.Event) {
		d.ipc.Broadcast(ipc.EventStateChanged, map[string]any{
			"from": string(e.From), "to": string(e.To),
			"reason": e.Reason, "server": e.Server,
		})
	})

	if d.settings.UpdateOnStart {
		go d.startupUpdate()
	}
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

// logCoreLine routes one supervised-core output line into the daemon
// log at its own severity: sing-box ERROR/FATAL lines surface as daemon
// errors, WARN as warnings, and everything else (INFO per-connection
// noise) as DEBUG so it can never evict or drown real daemon events.
func (d *Daemon) logCoreLine(line string) {
	switch coreLineLevel(line) {
	case logging.ERROR:
		d.log.Error("core: %s", line)
	case logging.WARN:
		d.log.Warn("core: %s", line)
	default:
		d.log.Debug("core: %s", line)
	}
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
	d.connMu.Lock()
	defer d.connMu.Unlock()
	d.stopMonitors()
	d.stopCore()
	_ = d.cleanupApplied()
	_ = d.restoreSysProxy()
	d.removeCoreConfig()
	if d.machine.State() != connection.StDisconnected {
		d.machine.Reset("shutdown")
	}
}

func (d *Daemon) loadState() {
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
		d.log.Warn("subscriptions load failed: %v", err)
	} else if !ok {
		d.subs = nil
	}
	if ok, err := d.store.Load(persistence.DocServers, &d.serverList); err != nil {
		d.log.Warn("servers load failed: %v", err)
	} else if !ok {
		d.serverList = nil
	}
	var sel selection
	if ok, err := d.store.Load(persistence.DocSelection, &sel); err == nil && ok {
		d.sel = sel
	}
	d.settings.AutoMode = d.sel.Auto
}

func (d *Daemon) persistServers() {
	_ = d.store.Save(persistence.DocServers, &d.serverList)
	_ = d.store.Save(persistence.DocSubscriptions, &d.subs)
	_ = d.store.Save(persistence.DocSelection, &d.sel)
}

func (d *Daemon) startupUpdate() {
	time.Sleep(3 * time.Second)
	d.mu.Lock()
	subs := d.subs
	enabled := d.settings.UpdateOnStart
	d.mu.Unlock()
	if !enabled || len(subs) == 0 {
		return
	}
	if _, err := d.refreshSubscriptions(""); err != nil {
		d.log.Warn("startup subscription update: %v", err)
	}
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

// Elevation lives in internal/platform (session sudo password on
// Linux — see SessionAuth, auth.* IPC methods; UAC PowerShell wrapper
// on Windows); tests override via CONNECTIVE_HELPER_RUNNER. See
// helperCommand.

// --- connect / disconnect ---

// errPathDown marks a core that started but whose outbound path does
// not work. connectLocked uses it to fail over in AUTO; user connects
// surface it as a normal error.
var errPathDown = errors.New("outbound path is not working")

// Connect establishes the connection for serverID ("" = AUTO).
func (d *Daemon) Connect(serverID string) error {
	d.connMu.Lock()
	defer d.connMu.Unlock()
	if d.machine.Connected() {
		return fmt.Errorf("already connected")
	}
	st := d.machine.State()
	if st != connection.StDisconnected && st != connection.StError {
		return fmt.Errorf("busy: %s", st)
	}
	err := d.connectLocked(serverID, "user")
	if err != nil {
		// Persist the reason: the IPC error reaches the UI
		// transiently, but the Logs tab reads this ring buffer —
		// a silent disconnect with no logged cause is
		// undiagnosable for the user (and support).
		d.log.Error("connect failed: %v", err)
	}
	if err != nil && d.machine.State() == connection.StError {
		// The error is returned to the caller; the machine must not be
		// left wedged in "error" after a failed user connect.
		d.stopCore()
		_ = d.cleanupApplied()
		d.machine.Reset("connect failed")
	}
	return err
}

// connectBudget bounds one whole connect attempt (all AUTO
// candidates): previously each candidate could burn its own
// startup/verify/helper timeouts with no overall bound and no way
// for Disconnect to interrupt except waiting out connMu.
const connectBudget = 3 * time.Minute

func (d *Daemon) connectLocked(serverID, reason string) error {
	d.mu.Lock()
	st := d.settings
	all := usableServers(d.serverList)
	explicit := serverID != "" && serverID != "auto"
	var manual *servers.Server
	if explicit {
		for _, s := range d.serverList {
			if s.ID == serverID {
				manual = s
				break
			}
		}
	}
	d.mu.Unlock()

	// Validate the explicit choice before touching the state machine: a
	// bad ID is a request error, not a failed connection attempt.
	if explicit && manual == nil {
		return fmt.Errorf("server %q not found", serverID)
	}
	if len(all) == 0 {
		_ = d.machine.Transition(connection.StError, "no servers available")
		return fmt.Errorf("no servers available: add a subscription first")
	}
	// Foreign-TUN advisory: another VPN/TUN interface must never abort a
	// connect. Connective's TUN can coexist with it; warn and continue as
	// if no foreign tunnel existed. Proxy-only mode (TUN off) is unaffected.
	if st.TunEnabled {
		if others := platform.OtherTunInterfaces(); len(others) > 0 {
			d.log.Warn("%s", platform.ForeignTunWarning(others))
		}
	}
	d.noteRecovery()
	_ = d.machine.Transition(connection.StSelecting, reason)

	d.quickTest(all)
	d.mu.Lock()
	all = usableServers(d.serverList)
	d.mu.Unlock()

	var targets []*servers.Server
	if explicit {
		// Manual selection honors the explicit choice even when the
		// server is currently marked unhealthy: the user asked for
		// THIS server (it may have recovered).
		targets = []*servers.Server{manual}
	} else {
		targets = all
	}

	// In AUTO, a candidate whose core starts but whose outbound path
	// fails verification is not a connection: drop it and try the next
	// one instead of reporting success on a dead server.
	auto := !explicit
	candidates := targets
	ctx, cancel := context.WithTimeout(context.Background(), connectBudget)
	d.setConnCancel(cancel)
	defer func() {
		d.setConnCancel(nil)
		cancel()
	}()
	for {
		hist := historiesOf(all)
		pick := selector.Select(candidates, hist, d.machine.ServerID(), selector.Defaults())
		if pick == nil {
			_ = d.machine.Transition(connection.StError, "no usable server")
			return fmt.Errorf("no usable server")
		}
		_ = d.machine.Transition(connection.StConnecting, pick.DisplayName())
		d.machine.SetServer(pick.ID)

		cfgBytes, clashSecret, err := d.renderConfig(candidates, pick.ID)
		if err != nil {
			_ = d.machine.Transition(connection.StError, err.Error())
			return err
		}
		cfgPath := filepath.Join(d.dataDir, "core.json")
		if err := writeSecretFile(cfgPath, cfgBytes); err != nil {
			_ = d.machine.Transition(connection.StError, err.Error())
			return err
		}
		if h, err := dns.ResolverSnapshot(); err == nil {
			d.resolvHash = h
		}

		if err := d.bringUp(ctx, candidates, pick, cfgPath, clashSecret, st); err != nil {
			if !auto || !errors.Is(err, errPathDown) {
				return err
			}
			if ctx.Err() != nil {
				return fmt.Errorf("connect cancelled or timed out: %w", ctx.Err())
			}
			d.log.Warn("AUTO server %s has no working path, trying the next one: %v",
				pick.DisplayName(), err)
			candidates = withoutServer(candidates, pick.ID)
			if len(candidates) == 0 {
				return fmt.Errorf("no working server: %w", err)
			}
			// bringUp stopped the failed core and parked the machine in
			// error; re-enter selecting for the next candidate.
			_ = d.machine.Transition(connection.StSelecting, "AUTO retry")
			continue
		}
		d.startMonitors(st)
		d.broadcastServers()
		return nil
	}
}

func withoutServer(list []*servers.Server, id string) []*servers.Server {
	out := make([]*servers.Server, 0, len(list))
	for _, s := range list {
		if s.ID != id {
			out = append(out, s)
		}
	}
	return out
}

func usableServers(list []*servers.Server) []*servers.Server {
	var out []*servers.Server
	for _, s := range list {
		if s.Health != servers.HealthUnhealthy {
			out = append(out, s)
		}
	}
	if len(out) > 0 {
		return out
	}
	return list
}

func historiesOf(list []*servers.Server) map[string][]int64 {
	h := map[string][]int64{}
	for _, s := range list {
		if s.Tested() {
			h[s.ID] = []int64{s.LatencyMs}
		}
	}
	return h
}

func (d *Daemon) renderConfig(targets []*servers.Server, activeID string) ([]byte, string, error) {
	d.mu.Lock()
	st := d.settings
	d.mu.Unlock()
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
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		if err := rulesets.Ensure(ctx, ruleSetDir, rulesets.IranSources); err != nil {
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
	excludes := tunExcludes(targets)
	// The core logs at warn: INFO emits a line per connection (router
	// process lookups alone run ~28/s on a busy TUN), which evicted
	// every real daemon entry from the bounded log ring within a
	// minute and buried the Logs view. Errors and warnings still flow
	// through logCoreLine at their own severity.
	opts := configgen.Options{
		LogLevel:        "warn",
		MixedPort:       st.MixedPort,
		AllowLan:        st.AllowLan,
		TunEnabled:      st.TunEnabled,
		Mode:            mode,
		ClashPort:       st.ClashAPIPort,
		ClashSecret:     secret,
		URLTestURL:      "https://www.gstatic.com/generate_204",
		URLTestInterval: time.Duration(st.URLTestIntervalMin) * time.Minute,
		MTU:             st.MTU,
		ExcludeAddrs:    excludes,
		SplitMode:       st.SplitMode,
		SplitApps:       st.SplitApps,
		DNSMode:         st.DNSMode,
		RuleSetDir:      ruleSetDir,
	}
	d.mu.Lock()
	d.mu.Unlock()
	if len(targets) == 1 {
		cfg, err := configgen.Generate(targets[0], opts)
		return cfg, secret, err
	}
	cfg, err := configgen.GenerateGroup(targets, activeID, opts)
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

func (d *Daemon) startCore(ctx context.Context, cfgPath, clashSecret string) (*core.Manager, int, error) {
	d.mu.Lock()
	st := d.settings
	d.mu.Unlock()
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
			req, err := http.NewRequest(http.MethodGet,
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
		c, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", st.MixedPort), 300*time.Millisecond)
		if err != nil {
			return false
		}
		c.Close()
		return true
	}
	var mgr *core.Manager
	if st.TunEnabled || st.KillSwitch {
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
		bin, args, stdin, via, err := d.elevatedCoreCommand(sb, cfgPath)
		if err != nil {
			return nil, 0, err
		}
		d.log.Info("starting core %s for TUN", via)
		mgr = core.New(core.Config{
			Binary: bin, Args: args,
			StartupTimeout: 20 * time.Second, ShutdownTimeout: 5 * time.Second,
			Ready: ready, Stdin: stdin,
			// Windows: the PowerShell UAC wrapper + helper + core
			// chain must not flash console windows on the desktop.
			HideWindow: platform.IsWindows(),
			OnLog:      func(l string) { d.logCoreLine(l) },
		})
	} else {
		mgr = core.New(core.Config{
			Binary: sb, Args: []string{"run", "-c", cfgPath},
			StartupTimeout: 20 * time.Second, ShutdownTimeout: 5 * time.Second,
			Ready: ready, OnLog: func(l string) { d.logCoreLine(l) },
			// Proxy-only mode spawns the core directly (no helper):
			// without this its console window sits on the desktop
			// for the whole session (observed live in the guest VM).
			HideWindow: platform.IsWindows(),
		})
	}
	if err := mgr.StartContext(ctx); err != nil {
		return nil, 0, err
	}
	return mgr, st.ClashAPIPort, nil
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
		time.Sleep(200 * time.Millisecond)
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
		time.Sleep(300 * time.Millisecond)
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
	if d.coreMgr == nil {
		return
	}
	pid := d.coreMgr.Pid()
	// Windows elevated path: the tracked PID is the PowerShell
	// wrapper; the real (elevated) core is the helper-reported PID
	// in core.pid. Killing only the wrapper would orphan the core
	// holding the TUN — stop-core the reported PID too (the helper
	// cmdline-verifies it before killing).
	corePid := d.corePidFromPidfile()
	os.Remove(d.corePidPath()) // consumed; helper rewrites it per launch
	if err := d.coreMgr.Stop(); err != nil {
		// Not fatal here: ensureCoreGone below finishes via the
		// helper and disconnect verifies the PID is really gone.
		d.log.Warn("unprivileged core stop incomplete: %v", err)
	}
	d.coreMgr = nil
	d.lastCorePid = pid
	if corePid > 0 {
		d.lastCorePid = corePid
	}
	d.lastCorePidStart = platform.ProcessStartTime(d.lastCorePid)
	// The tracked pid may be only the sudo/PowerShell wrapper (Linux
	// sudo forks; the helper execs afterwards): the pidfile PID is
	// the real core. End the REAL core first — its death makes the
	// wrapper exit on its own. Asking the helper to stop-core the
	// wrapper PID is refused by its cmdline guard (argv0 is sudo),
	// and if the wrapper already died that check mistook "wrapper
	// gone" for "core gone", orphaning a live root core on the TUN.
	if corePid > 0 && corePid != pid {
		d.ensureCoreGone(corePid)
	}
	d.ensureCoreGone(pid)
}

// coreStillAlive reports whether the last stopped core survived every
// stop attempt (unprivileged Stop + helper stop-core). Guarded by
// connMu at call sites, like lastCorePid.
func (d *Daemon) coreStillAlive() bool {
	if d.lastCorePid <= 0 {
		return false
	}
	// PID-reuse guard: same pid + different start time = a NEW
	// innocent process wearing our dead core's pid. A bare kill(0)
	// cannot tell them apart (Windows starttime unknown → skipped;
	// the helper's cmdline check remains the kill-side guard there).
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
	pid, err := strconv.Atoi(strings.TrimSpace(string(raw)))
	if err != nil || pid <= 0 {
		return 0
	}
	return pid
}

// ensureCoreGone finishes a core that outlived the unprivileged stop:
// an elevated (root-owned) core ignores daemon signals, so Stop can
// only bound its wait and return. If the PID is still alive and beyond
// our reach, the privileged helper ends it (cmdline-verified, never a
// blind kill). Already gone = success. This keeps disconnect, failover
// and reconnect from wedging on "Disconnecting..." forever.
func (d *Daemon) ensureCoreGone(pid int) {
	if pid <= 0 {
		return
	}
	if err := processGone(pid); err == nil {
		return // reaped by Stop
	} else if err != errUnreachable {
		d.log.Warn("core pid %d already gone: %v", pid, err)
		return
	}
	d.log.Warn("core pid %d survives unprivileged stop, using helper", pid)
	// One retry: a single declined/flubbed UAC prompt (Windows) or a
	// transient helper failure must not orphan the elevated core —
	// an orphan holds the mixed port + TUN adapter and every later
	// connect fails on bind/route verification until reboot.
	for attempt := 1; attempt <= 2; attempt++ {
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

// Disconnect tears everything down and restores system state.
// setConnCancel records (or clears, with nil) the in-flight connect's
// cancel func so Disconnect can abort it instead of queueing behind
// connMu for the whole bring-up (previously up to several minutes of
// "disconnecting" with no effect while AUTO tried candidates).
func (d *Daemon) setConnCancel(cancel context.CancelFunc) {
	d.connCancelMu.Lock()
	d.connCancel = cancel
	d.connCancelMu.Unlock()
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
	// Live-session guard: this also runs (in a goroutine) after every
	// auth.set. Mid-session the applied markers legitimately describe
	// the RUNNING session, and reconciling them tore down a live
	// tunnel/kill switch under a Connected machine (auth retry racing
	// its own reconnect). Boot reconcile (disconnected, no core) is
	// the only case that must proceed.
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
	raw, err := os.ReadFile(d.appliedPath())
	if err != nil {
		return // no marker: clean state
	}
	var st appliedState
	if json.Unmarshal(raw, &st) != nil {
		os.Remove(d.appliedPath())
		return
	}
	if !st.KillSwitch && !st.Tun {
		os.Remove(d.appliedPath())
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
	if corePid := d.corePidFromPidfile(); corePid > 0 {
		if err := d.runHelper("stop-core", "--pid", fmt.Sprint(corePid)); err != nil {
			d.log.Error("startup stale-core cleanup pid %d: %v (will retry next boot)", corePid, err)
		}
		os.Remove(d.corePidPath())
	}
	if st.KillSwitch {
		if err := d.runHelper("killswitch-off", "--state", filepath.Join(d.dataDir, "killswitch.state")); err != nil {
			d.log.Error("startup kill switch cleanup: %v (will retry next boot)", err)
		} else {
			d.clearApplied(true, false)
		}
	}
	if st.Tun {
		if err := d.runHelper("tun-cleanup", "--if", "connective0"); err != nil {
			d.log.Error("startup TUN cleanup: %v (will retry next boot)", err)
		} else {
			d.clearApplied(false, true)
		}
	}
}

func (d *Daemon) disconnect(reason string) error {
	st := d.machine.State()
	if st == connection.StDisconnected {
		// Idempotent: a disconnect racing a failed connect (whose
		// cleanup already reset the machine) or a double-click in
		// the UI is a successful no-op, not an error to surface.
		d.log.Debug("disconnect ignored: already disconnected (%s)", reason)
		return nil
	}
	// StError and wedged transients have no disconnecting edge; they
	// still need the same cleanup, then a forced reset — but only
	// once cleanup actually succeeded (see below).
	if st == connection.StError || d.recoveryUnderway() {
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
		// the unprivileged stop and the helper (stale password), or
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
	d.mu.Lock()
	kill := d.appliedKill
	tun := d.appliedTun
	d.mu.Unlock()
	var errs []error
	if kill {
		if err := d.runHelper("killswitch-off", "--state", filepath.Join(d.dataDir, "killswitch.state")); err != nil {
			d.log.Error("kill switch cleanup: %v", err)
			errs = append(errs, fmt.Errorf("kill switch cleanup: %w", err))
		} else {
			d.clearApplied(true, false)
		}
	}
	if tun {
		if err := d.runHelper("tun-cleanup", "--if", "connective0"); err != nil {
			d.log.Error("TUN cleanup: %v", err)
			errs = append(errs, fmt.Errorf("TUN cleanup: %w", err))
		} else {
			d.clearApplied(false, true)
		}
	}
	return errors.Join(errs...)
}

// bringUp starts the core for an already-written config and enforces the
// full post-start verification — TUN device, effective routing, kill
// switch, and a real request through the proxy — before declaring the
// connection. Shared by initial connect and every reconnect so both
// offer identical guarantees. The caller must hold connMu with the
// machine in connecting state.
func (d *Daemon) bringUp(ctx context.Context, targets []*servers.Server, pick *servers.Server, cfgPath, clashSecret string, st settings.Settings) error {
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
		ksAllows = d.resolveKillAllows(append(append([]*servers.Server{}, targets...), d.lastTargets...))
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
			_ = d.cleanupApplied()
			_ = d.machine.Transition(connection.StError, err.Error())
			return fmt.Errorf("kill switch: %w", err)
		}
	}
	_ = d.machine.Transition(connection.StStartingCore, pick.DisplayName())
	mgr, clashPort, err := d.startCore(ctx, cfgPath, clashSecret)
	if err != nil {
		_ = d.machine.Transition(connection.StError, err.Error())
		return fmt.Errorf("could not connect to %s: %w", pick.DisplayName(), err)
	}
	d.coreMgr = mgr
	d.clash = stats.New(clashPort, clashSecret)
	d.tracker = stats.NewTracker(d.clash)
	d.lastTargets = targets
	// fail tears down a half-brought-up session (core + applied
	// state) and parks the machine in error: every phase below goes
	// through it on failure/cancel so no path strands a live core,
	// an applied kill switch, or a busy machine behind an error.
	fail := func(err error) error {
		d.stopCore()
		_ = d.cleanupApplied()
		_ = d.machine.Transition(connection.StError, err.Error())
		return fmt.Errorf("could not connect to %s: %w", pick.DisplayName(), err)
	}
	if st.TunEnabled {
		// Record before verification: the core may create the device
		// even if verifyTUN later fails, and cleanup must know.
		d.setApplied(false, true)
	}

	_ = d.machine.Transition(connection.StInitializingTUN, "")
	// Every failure path below runs cleanupApplied: reconnect/failover
	// callers just return the error, so leaving an applied kill switch
	// or TUN marker behind (core stopped, no monitors) would strand
	// the host with egress blocked and nothing left to clean it up.
	if err := ctx.Err(); err != nil {
		return fail(err)
	}
	if st.TunEnabled {
		if err := d.verifyTUN(ctx); err != nil {
			d.stopCore()
			_ = d.cleanupApplied()
			_ = d.machine.Transition(connection.StError, err.Error())
			return err
		}
	}
	_ = d.machine.Transition(connection.StApplyingRouting, "")
	if err := ctx.Err(); err != nil {
		return fail(err)
	}
	if err := d.verifyRouting(ctx, st.TunEnabled); err != nil {
		d.stopCore()
		_ = d.cleanupApplied()
		_ = d.machine.Transition(connection.StError, err.Error())
		return err
	}
	if err := ctx.Err(); err != nil {
		return fail(err)
	}
	// Kill switch already applied pre-core (above); nothing to do here.
	// A live core is not a working tunnel. Prove the outbound path
	// through the mixed inbound before reporting "connected"; otherwise
	// a dead server would look successful until the first HTTP request.
	if err := ctx.Err(); err != nil {
		return fail(err)
	}
	if err := d.verifyOutbound(ctx); err != nil {
		d.log.Warn("connection verification failed for %s: %v", pick.DisplayName(), err)
		d.stopCore()
		_ = d.cleanupApplied()
		_ = d.machine.Transition(connection.StError, err.Error())
		return fmt.Errorf("could not connect to %s: %w", pick.DisplayName(), err)
	}
	if err := ctx.Err(); err != nil {
		return fail(err)
	}
	if st.TunEnabled {
		// verifyOutbound proves the proxy path via the loopback
		// mixed inbound — it never traverses the TUN adapter. An
		// adapter that merely exists (or a stale leftover enabling
		// instant false verification) with a dead data plane would
		// still declare "connected". Prove real system traffic
		// flows through the TUN (direct probe, no proxy) — under
		// the kill switch when one is applied, which also proves
		// TUN egress is allowed by it.
		if err := d.verifyTUNDataPlane(ctx); err != nil {
			d.log.Warn("TUN data-plane verification failed for %s: %v", pick.DisplayName(), err)
			d.stopCore()
			_ = d.cleanupApplied()
			_ = d.machine.Transition(connection.StError, err.Error())
			return fmt.Errorf("could not connect to %s: %w", pick.DisplayName(), err)
		}
	}
	_ = d.machine.Transition(connection.StConnected, pick.DisplayName())
	d.log.Info("connected via %s (%s)", pick.DisplayName(), pick.ID)
	if !st.TunEnabled && st.MixedPort > 0 {
		// Proxy-only mode: point the OS at the mixed inbound, or
		// apps without manual proxy config egress direct (leak).
		// Failure is loud but non-fatal: manually configured apps
		// still work through the inbound.
		d.applySysProxy(st)
	}
	d.connectAt = time.Now()
	d.failCount = 0
	d.flapCount = 0
	// Session baseline = the new core's counters NOW, so displayed
	// totals count only this session. The clash API can lag core
	// start by a beat: retry briefly, and if it still fails mark the
	// baseline pending (captured by the first successful Sample in
	// sessionTotals) instead of keeping the PREVIOUS core's baseline
	// — that produced negative totals all session.
	baselineOK := false
	for attempt := 0; attempt < 5; attempt++ {
		if tot, err := d.clash.Totals(context.Background()); err == nil {
			d.statsMu.Lock()
			d.sessionUp, d.sessionDown = tot.Up, tot.Down
			d.statsBaselinePending = false
			d.statsMu.Unlock()
			baselineOK = true
			break
		}
		time.Sleep(400 * time.Millisecond)
	}
	if !baselineOK {
		d.statsMu.Lock()
		d.statsBaselinePending = true
		d.statsMu.Unlock()
		d.log.Warn("stats: baseline capture deferred to first sample")
	}
	return nil
}

// sessionTotals converts a core-cumulative sample into session
// totals. Captures a pending baseline on first use and rebaselines
// (never negative) when a core restart resets the counters below
// the stored baseline.
func (d *Daemon) sessionTotals(snap stats.Snapshot) (int64, int64) {
	d.statsMu.Lock()
	defer d.statsMu.Unlock()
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
// directly; otherwise it goes through helperCommand (session sudo
// password on Linux, UAC on Windows).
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
	// pre-exec — because the daemon's tracked child is the sudo
	// wrapper (sudo forks), whose PID names no core at all.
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
func (d *Daemon) resolveKillAllows(targets []*servers.Server) []string {
	seen := map[string]bool{}
	var out []string
	for _, s := range targets {
		ips, err := net.LookupIP(s.Address)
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
	if platform.IsWindows() && !platform.IsElevated() && len(platform.HelperRunnerOverride()) == 0 {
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
		// A cached password rejected mid-session (changed system
		// password): drop it and report auth-required so the UI pops
		// the password dialog again instead of surfacing sudo stderr.
		// Only when this call actually went through sudo (stdin set):
		// an elevated/override helper can print the same words for an
		// unrelated failure, and clearing + claiming "auth required"
		// there would be false.
		if stdin != nil && platform.BadPasswordOutput(string(out)) {
			d.auth.Clear()
			return platform.ErrAuthRequired
		}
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
// UAC on Windows, and `sudo -S` with the session password on Linux.
// With no cached password on Linux it fails with
// platform.ErrAuthRequired — the UI maps that to its password popup
// and retries, so the user sees ONE prompt per session instead of a
// polkit dialog per action.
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
	if platform.IsWindows() {
		b, f := platform.ElevatedCommand(helper, args)
		return b, f, nil, nil
	}
	// Linux desktop: the session password is the elevation mechanism.
	if !d.auth.Has() {
		return "", nil, nil, platform.ErrAuthRequired
	}
	// Re-validate before every use: a password that went stale
	// mid-session (changed system password) must surface as
	// auth-required (the UI asks again), never as a cryptic
	// helper failure.
	vctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	verr := d.auth.Validate(vctx)
	cancel()
	if verr != nil {
		return "", nil, nil, verr
	}
	return platform.SudoBin(), platform.SudoArgs(helper, args), d.auth.Stdin(), nil
}

// monSet is one generation of monitor loops.
type monSet struct {
	gen  int
	stop chan struct{}
	wg   sync.WaitGroup
}

// monActive reports whether m is still the current generation.
func (d *Daemon) monActive(m *monSet) bool {
	d.monMu.Lock()
	defer d.monMu.Unlock()
	return d.mons == m
}

func (d *Daemon) startMonitors(st settings.Settings) {
	d.monMu.Lock()
	d.monGen++
	m := &monSet{gen: d.monGen, stop: make(chan struct{})}
	d.mons = m
	d.monMu.Unlock()
	m.wg.Add(3)
	go d.statsLoop(m)
	go d.healthLoop(m, st)
	w := &monitor.Watcher{
		Interval: 5 * time.Second,
		Confirm:  2, // change must persist across polls: noisy hosts flap once
		OnChange: func(before, after string) {
			d.log.Warn("network change detected: %s => %s", trunc(before, 160), trunc(after, 160))
			d.onNetworkChange()
		},
	}
	w.Start()
	go func() {
		defer m.wg.Done()
		<-m.stop
		w.Stop()
	}()
}

// stopMonitors signals the current generation to exit and reaps it in
// the background. It never blocks: recovery paths (failover,
// reconnect) run on the very goroutine a monitor tick arrived on.
func (d *Daemon) stopMonitors() {
	d.monMu.Lock()
	m := d.mons
	d.mons = nil
	d.monMu.Unlock()
	if m != nil {
		close(m.stop)
		go m.wg.Wait()
	}
}

func (d *Daemon) statsLoop(m *monSet) {
	defer m.wg.Done()
	tick := time.NewTicker(time.Second)
	defer tick.Stop()
	for {
		select {
		case <-m.stop:
			return
		case <-tick.C:
			if !d.monActive(m) {
				return
			}
			ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
			snap, err := d.tracker.Sample(ctx)
			cancel()
			if err != nil {
				continue
			}
			upTotal, downTotal := d.sessionTotals(snap)
			d.ipc.Broadcast(ipc.EventStats, map[string]any{
				"upRate": snap.UpRate, "downRate": snap.DownRate,
				"upTotal": upTotal, "downTotal": downTotal,
				"durationMs": time.Since(d.connectAt).Milliseconds(),
			})
		}
	}
}

func (d *Daemon) healthLoop(m *monSet, st settings.Settings) {
	defer m.wg.Done()
	interval := time.Duration(st.HealthIntervalSec) * time.Second
	if interval <= 0 {
		interval = 30 * time.Second
	}
	tick := time.NewTicker(interval)
	defer tick.Stop()
	for {
		select {
		case <-m.stop:
			return
		case <-tick.C:
			if !d.monActive(m) {
				return
			}
			d.checkHealth(st)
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

// probeVia resolves which transport a health/verify probe must use.
// With a mixed inbound configured it is the proxy. With NONE
// configured (MixedPort=0) a probe must NEVER silently go direct in
// proxy-only mode — that passes while the tunnel is dead (the
// "probe can pass direct" bug): usable=false then. In TUN mode a
// direct probe is legitimate: it can only reach the internet
// through the TUN (and verifyTUNDataPlane proves that path).
func (d *Daemon) probeVia(st settings.Settings) (string, bool) {
	if p := d.proxyURL(); p != "" {
		return p, true
	}
	if st.TunEnabled {
		return "", true
	}
	return "", false
}

func (d *Daemon) proxyURL() string {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.settings.MixedPort <= 0 {
		return ""
	}
	return fmt.Sprintf("http://127.0.0.1:%d", d.settings.MixedPort)
}

// verifyOutbound proves the active path carries traffic through the
// mixed inbound before the daemon claims "connected". A running core is
// not enough: a dead server still yields an open mixed port and a core
// process. Two rounds tolerate a core that has just bound its listener
// but has not finished bringing up its outbound/DNS yet; per-probe
// timeouts are generous because cold-start DNS through the tunnel can
// legitimately take several seconds (observed live in TUN mode).
func (d *Daemon) verifyOutbound(ctx context.Context) error {
	proxy, usable := d.probeVia(d.settingsSnapshot())
	if !usable {
		return fmt.Errorf("%w: no mixed inbound configured and TUN disabled — cannot prove a path", errPathDown)
	}
	var last error
	for attempt := 0; attempt < 2; attempt++ {
		if err := ctx.Err(); err != nil {
			return err
		}
		if attempt > 0 {
			time.Sleep(1 * time.Second)
		}
		pctx, cancel := context.WithTimeout(ctx, 30*time.Second)
		last = monitor.ProbeURLs(pctx, proxy, d.probeURLs(), 10*time.Second)
		cancel()
		if last == nil {
			return nil
		}
	}
	return fmt.Errorf("%w: %v", errPathDown, last)
}

// verifyTUNDataPlane proves the TUN data plane itself carries traffic:
// a DIRECT probe (no proxy) whose only path to the internet is the
// system default route — into the TUN, through the core, out the
// proxy. Adapter existence (verifyTUN) and the route table
// (verifyRouting) cannot prove this; a stale enabled adapter or a
// dead inbound stack passes both while forwarding nothing. Two
// rounds mirror verifyOutbound's cold-start tolerance.
func (d *Daemon) verifyTUNDataPlane(ctx context.Context) error {
	var last error
	for attempt := 0; attempt < 2; attempt++ {
		if err := ctx.Err(); err != nil {
			return err
		}
		if attempt > 0 {
			time.Sleep(1 * time.Second)
		}
		pctx, cancel := context.WithTimeout(ctx, 30*time.Second)
		last = monitor.ProbeURLs(pctx, "", d.probeURLs(), 10*time.Second)
		cancel()
		if last == nil {
			return nil
		}
	}
	return fmt.Errorf("%w: tun data plane: %v", errPathDown, last)
}

func (d *Daemon) checkHealth(st settings.Settings) {
	if !d.machine.Connected() {
		return
	}
	healthy := true
	if d.coreMgr == nil || !d.coreMgr.Running() {
		healthy = false
	} else if proxy, usable := d.probeVia(st); !usable {
		// No inbound and no TUN: a direct probe would pass around a
		// dead tunnel. Unhealthy by construction.
		d.log.Warn("health probe: no mixed inbound and TUN disabled")
		healthy = false
	} else {
		ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
		err := monitor.ProbeURLs(ctx, proxy, d.probeURLs(), 10*time.Second)
		cancel()
		if err != nil {
			d.log.Warn("health probe failed: %v", err)
			healthy = false
		} else if st.TunEnabled && proxy != "" {
			// The mixed-inbound probe cannot see a dead TUN data
			// plane (adapter up, core tun stack forwarding nothing).
			// In TUN mode health additionally requires a direct
			// probe — system traffic's only path is through the TUN.
			ctx2, cancel2 := context.WithTimeout(context.Background(), 15*time.Second)
			err2 := monitor.ProbeURLs(ctx2, "", d.probeURLs(), 10*time.Second)
			cancel2()
			if err2 != nil {
				d.log.Warn("TUN data-plane health probe failed: %v", err2)
				healthy = false
			}
		}
	}
	if healthy {
		d.failCount = 0
		d.flapCount = 0
		if d.machine.State() == connection.StDegraded {
			_ = d.machine.Transition(connection.StConnected, "recovered")
		}
		return
	}
	d.failCount++
	d.log.Warn("unhealthy (%d/2)", d.failCount)
	if d.machine.State() == connection.StConnected {
		_ = d.machine.Transition(connection.StDegraded, "probe failed")
	}
	if d.failCount >= 2 {
		// The current path is confirmed dead: record it so selection
		// never picks it back until a fresh test proves otherwise.
		// Without this, failover ping-pongs between stale "healthy"
		// records.
		d.markCurrentUnhealthy()
		d.failover()
	}
}

// markCurrentUnhealthy records the active server as unhealthy in the
// store (persisted + broadcast) after consecutive probe failures.
func (d *Daemon) markCurrentUnhealthy() {
	d.mu.Lock()
	defer d.mu.Unlock()
	id := d.machine.ServerID()
	for _, s := range d.serverList {
		if s.ID == id {
			s.Health = servers.HealthUnhealthy
			s.LastTest = time.Now()
			d.ipc.Broadcast(ipc.EventHealth, map[string]any{
				"serverId": s.ID, "latencyMs": s.LatencyMs,
				"health": string(s.Health),
			})
			break
		}
	}
	d.persistServers()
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
		connection.StSwitchingServer, connection.StDisconnecting:
		return true
	}
	return false
}

// failover picks the best surviving server and switches to it.
func (d *Daemon) failover() {
	d.connMu.Lock()
	defer d.connMu.Unlock()
	if !d.machine.Connected() {
		d.log.Info("failover: standing down, machine is %s", d.machine.State())
		d.failCount = 0
		return
	}
	d.noteRecovery()
	d.mu.Lock()
	all := usableServers(d.serverList)
	d.mu.Unlock()
	current := d.machine.ServerID()
	var candidates []*servers.Server
	for _, s := range all {
		if s.ID != current {
			candidates = append(candidates, s)
		}
	}
	if len(candidates) == 0 {
		if d.flapCount >= 2 {
			d.log.Warn("failover: no alternative and current failing, holding")
			d.failCount = 0
			return
		}
		d.flapCount++
		d.log.Error("failover: no alternative server, retrying current")
		d.failCount = 0
		_ = d.machine.Transition(connection.StReconnecting, "retry current")
		d.reconnectLocked()
		return
	}
	best := selector.Select(candidates, historiesOf(candidates), "", selector.Defaults())
	if best == nil {
		return
	}
	if d.flapCount >= 2 {
		// Every alternative has failed too. Before holding, re-test:
		// a dead server may have come back (or the outage was
		// transient). If anything is alive, resume switching.
		if d.reviveCheck() {
			d.log.Info("failover: revival detected, resuming")
			d.flapCount = 0
		} else {
			// Stop hopping, stay degraded and keep probing. Hopping
			// between dead servers helps nobody.
			d.log.Warn("failover: all alternatives failing, holding %s", d.machine.ServerID())
			d.failCount = 0
			return
		}
	}
	d.flapCount++
	d.log.Info("failover: %s -> %s", current, best.DisplayName())
	_ = d.machine.Transition(connection.StSwitchingServer, best.DisplayName())
	// Fast path: switch inside the running group config without restart.
	switched := false
	if d.clash != nil {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		err := d.clash.SwitchProxy(ctx, configgen.ProxyTag, d.groupTagFor(best))
		cancel()
		if err == nil {
			switched = true
		} else {
			d.log.Warn("in-place switch failed, restarting core: %v", err)
		}
	}
	if !switched {
		d.log.Info("failover: restarting core on %s", best.DisplayName())
		d.stopMonitors()
		d.stopCore()
		d.machine.SetServer(best.ID)
		serverID := best.ID
		_ = d.machine.Transition(connection.StReconnecting, best.DisplayName())
		if err := d.reconnectWith(serverID); err != nil {
			d.log.Error("failover reconnect failed: %v", err)
			return
		}
	} else {
		d.log.Info("failover: switched in place to %s", best.DisplayName())
		d.machine.SetServer(best.ID)
		d.failCount = 0
		// Never declare victory without proof: probe the new path
		// now. Success → connected; failure → stay degraded so the
		// next tick keeps recovering instead of lying to the UI.
		vctx, vcancel := context.WithTimeout(context.Background(), 25*time.Second)
		proxy, usable := d.probeVia(d.settingsSnapshot())
		var verr error
		if !usable {
			verr = fmt.Errorf("no mixed inbound configured and TUN disabled — cannot prove a path")
		} else {
			verr = monitor.ProbeURLs(vctx, proxy, d.probeURLs(), 10*time.Second)
		}
		vcancel()
		if verr == nil {
			d.flapCount = 0
			_ = d.machine.Transition(connection.StConnected, best.DisplayName())
		} else {
			d.log.Warn("failover: new path probe failed: %v", verr)
			d.failCount = 1
			_ = d.machine.Transition(connection.StDegraded, "new path bad")
		}
	}
	d.broadcastServers()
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
// (or the health/failover probes sharing this list) leaking requests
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

// reviveCheck quickly re-tests all servers after repeated failover
// failures. It returns true when at least one server answers, in which
// case records are updated (revived servers un-marked) and failover may
// resume. Bounded: single 3s-timeout round, never blocks the UI.
func (d *Daemon) reviveCheck() bool {
	d.mu.Lock()
	list := append([]*servers.Server(nil), d.serverList...)
	d.mu.Unlock()
	if len(list) == 0 {
		return false
	}
	d.quickTest(list)
	d.mu.Lock()
	defer d.mu.Unlock()
	for _, s := range d.serverList {
		if s.Health == servers.HealthHealthy || s.Health == servers.HealthDegraded {
			return true
		}
	}
	return false
}

// beginTestRun starts a new test generation, cancelling and
// invalidating any in-flight bulk run.
func (d *Daemon) beginTestRun() (int, context.Context, context.CancelFunc) {
	d.testRunMu.Lock()
	defer d.testRunMu.Unlock()
	if d.testCancel != nil {
		d.testCancel()
	}
	d.testGen++
	ctx, cancel := context.WithCancel(context.Background())
	d.testCancel = cancel
	return d.testGen, ctx, cancel
}

func (d *Daemon) testRunCurrent(gen int) bool {
	d.testRunMu.Lock()
	defer d.testRunMu.Unlock()
	return gen == d.testGen
}

// quickTest runs one fast TCP round over candidates so reconnect and
// failover decide on fresh data, not stale records.
func (d *Daemon) quickTest(list []*servers.Server) {
	if len(list) == 0 {
		return
	}
	gen, ctx0, cancel0 := d.beginTestRun()
	defer cancel0()
	opts := tester.Options{Timeout: 3 * time.Second, Concurrency: 5, Retries: 0}
	// Deadline honours the candidate count (the old fixed 15s silently
	// truncated lists past ~25 servers) but stays connect-path
	// bounded: quickTest runs synchronously inside connect.
	budget := tester.BulkTimeout(len(list), opts)
	if budget > 30*time.Second {
		budget = 30 * time.Second
	}
	ctx, cancel := context.WithTimeout(ctx0, budget)
	defer cancel()
	for r := range tester.RunBulk(ctx, list, opts, tester.TCPTestFunc(opts)) {
		if !d.testRunCurrent(gen) {
			break
		}
		d.mu.Lock()
		for _, s := range d.serverList {
			if s.ID == r.ServerID {
				tester.Outcome(s, r)
				break
			}
		}
		d.mu.Unlock()
	}
	d.mu.Lock()
	d.persistServers()
	d.mu.Unlock()
	d.broadcastServers()
}

// tunExcludes resolves VPN server endpoints to CIDR prefixes for TUN
// exclusion. Literals pass through (/32 appended); hostnames resolve
// best-effort (unresolvable names are skipped — the kill-switch layer
// documents that case).
func tunExcludes(targets []*servers.Server) []string {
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
		ips, err := net.LookupIP(s.Address)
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

// groupTagFor maps a server to its positional outbound tag (proxy-N) in
// the last rendered group config. Falls back to the urltest group, which
// re-picks the best member on its own.
func (d *Daemon) groupTagFor(best *servers.Server) string {
	for i, s := range d.lastTargets {
		if s.ID == best.ID {
			return fmt.Sprintf("proxy-%d", i)
		}
	}
	return configgen.ProxyAutoTag
}

func (d *Daemon) reconnectLocked() {
	id := d.machine.ServerID()
	d.stopMonitors()
	d.stopCore()
	_ = d.reconnectWith(id)
}

func (d *Daemon) reconnectWith(serverID string) error {
	// Applied-state handling across reconnect:
	//
	//   - Kill switch wanted again: KEEP it in force (fail-closed)
	//     through the quick test and core restart — tearing it down
	//     first reopened egress with no tunnel for the whole gap.
	//     Re-apply atomically with the union of old + candidate
	//     endpoint allows before testing (helpers preserve the
	//     pre-lockdown snapshot on re-apply, so a later OFF still
	//     restores the ORIGINAL policy).
	//   - Kill switch no longer wanted: full cleanupApplied (also
	//     re-opens egress for the quick test below).
	//
	// TUN cleanup runs either way (the device dies with the old
	// core; a stale leftover must not survive into the new session).
	d.mu.Lock()
	all := usableServers(d.serverList)
	tunApplied := d.appliedTun
	d.mu.Unlock()
	if d.settingsSnapshot().KillSwitch {
		if tunApplied {
			if err := d.runHelper("tun-cleanup", "--if", "connective0"); err == nil {
				d.clearApplied(false, true)
			} else {
				d.log.Error("reconnect TUN cleanup: %v", err)
			}
		}
		union := append(append([]*servers.Server{}, all...), d.lastTargets...)
		if err := d.applyKillSwitch(d.resolveKillAllows(union)); err != nil {
			d.log.Error("reconnect kill switch re-apply: %v", err)
		} else {
			d.setApplied(true, false)
		}
	} else {
		_ = d.cleanupApplied()
	}
	// Re-enter the connect path below the connected-state guard.
	// NOTE: the full candidate set is used (not just the previous
	// server): reconnecting to a dead server in a loop helps nobody.
	// serverID is a preference (selector default/incumbent), honored
	// when it is alive.
	d.quickTest(all)
	incumbent := ""
	if serverID != "" {
		for _, s := range all {
			if s.ID == serverID {
				incumbent = serverID
				break
			}
		}
	}
	targets := all
	pick := selector.Select(targets, historiesOf(targets), incumbent, selector.Defaults())
	if pick == nil {
		_ = d.machine.Transition(connection.StError, "no usable server")
		return fmt.Errorf("no usable server")
	}
	_ = d.machine.Transition(connection.StConnecting, pick.DisplayName())
	d.machine.SetServer(pick.ID)
	cfgBytes, clashSecret, err := d.renderConfig(targets, pick.ID)
	if err != nil {
		_ = d.machine.Transition(connection.StError, err.Error())
		return err
	}
	cfgPath := filepath.Join(d.dataDir, "core.json")
	if err := writeSecretFile(cfgPath, cfgBytes); err != nil {
		_ = d.machine.Transition(connection.StError, err.Error())
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), connectBudget)
	d.setConnCancel(cancel)
	defer func() {
		d.setConnCancel(nil)
		cancel()
	}()
	if err := d.bringUp(ctx, targets, pick, cfgPath, clashSecret, d.settingsSnapshot()); err != nil {
		return err
	}
	d.mu.Lock()
	st := d.settings
	d.mu.Unlock()
	d.startMonitors(st)
	return nil
}

func (d *Daemon) onNetworkChange() {
	if !d.machine.Connected() || d.recoveryUnderway() {
		d.log.Info("network change: standing down, machine is %s", d.machine.State())
		return
	}
	// Cooldown: never launch recoveries more often than this; noisy
	// hosts (DHCP churn, VPN peer activity) flap snapshots.
	d.mu.Lock()
	cool := time.Since(d.lastRecovery) < 90*time.Second
	d.mu.Unlock()
	if cool {
		d.log.Info("network change: within cooldown, re-verifying only")
	}
	// Double probe: a single failure can be transient; reconnect only
	// on two consecutive failures 5s apart.
	proxy, usable := d.probeVia(d.settingsSnapshot())
	bad := 0
	for i := 0; i < 2; i++ {
		ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
		var err error
		if !usable {
			err = fmt.Errorf("no mixed inbound configured and TUN disabled — cannot prove a path")
		} else {
			err = monitor.ProbeURLs(ctx, proxy, d.probeURLs(), 10*time.Second)
		}
		cancel()
		if err != nil {
			d.log.Warn("post-change probe %d failed: %v", i+1, err)
			bad++
			time.Sleep(5 * time.Second)
			continue
		}
		d.log.Info("post-change probe ok, keeping connection")
		return
	}
	if bad == 2 {
		if cool {
			d.log.Warn("post-change probes failed inside cooldown: holding")
			return
		}
		d.log.Warn("post-change probes failed, reconnecting")
		d.mu.Lock()
		d.lastRecovery = time.Now()
		d.mu.Unlock()
		d.connMu.Lock()
		defer d.connMu.Unlock()
		// The probes above ran for up to ~55s outside connMu: the user
		// may have explicitly disconnected meanwhile. Re-check under
		// the lock (as failover does) — reconnectLocked would happily
		// resurrect a tunnel the user just turned off.
		if !d.machine.Connected() {
			d.log.Info("network change: standing down after probes, machine is %s", d.machine.State())
			return
		}
		_ = d.machine.Transition(connection.StReconnecting, "network change")
		d.reconnectLocked()
	}
}

// --- subscriptions refresh ---

func (d *Daemon) refreshSubscriptions(onlyID string) (int, error) {
	d.mu.Lock()
	subs := d.subs
	// NOTE: do not call proxyURL() here — it takes d.mu, which we hold.
	// Inline the read instead (machine has its own lock).
	proxy := ""
	if d.machine.Connected() && d.settings.MixedPort > 0 {
		proxy = fmt.Sprintf("http://127.0.0.1:%d", d.settings.MixedPort)
	}
	timeout := time.Duration(d.settings.TestTimeoutMs) * time.Millisecond
	if timeout <= 0 {
		timeout = 30 * time.Second
	}
	d.mu.Unlock()

	f := subscriptions.NewHTTPFetcher(timeout)
	if proxy != "" {
		f.TryProxy, f.ProxyURL = true, proxy
	}
	var targets []*subscriptions.Subscription
	for _, s := range subs {
		if onlyID == "" || s.ID == onlyID {
			targets = append(targets, s)
		}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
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
		if !ok {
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
	d.ipc.Handle(ipc.MethodPing, d.hPing)
	d.ipc.Handle(ipc.MethodGetState, d.hGetState)
	d.ipc.Handle(ipc.MethodGetSettings, d.hGetSettings)
	d.ipc.Handle(ipc.MethodUpdateSettings, d.hUpdateSettings)
	d.ipc.Handle(ipc.MethodGetLogs, d.hGetLogs)
	d.ipc.Handle(ipc.MethodClearLogs, d.hClearLogs)
	d.ipc.Handle(ipc.MethodConnect, d.hConnect)
	d.ipc.Handle(ipc.MethodDisconnect, d.hDisconnect)
	d.ipc.Handle(ipc.MethodListServers, d.hListServers)
	d.ipc.Handle(ipc.MethodSelectServer, d.hSelectServer)
	d.ipc.Handle(ipc.MethodTestServer, d.hTestServer)
	d.ipc.Handle(ipc.MethodAddServer, d.hAddServer)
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
	d.ipc.Handle(ipc.MethodShutdown, d.hShutdown)
}

// hShutdown is the desktop quit path: acknowledge, then tear down the
// tunnel and exit from run(). Deferring by a moment lets this response
// reach the UI before the socket closes.
func (d *Daemon) hShutdown(json.RawMessage) (any, error) {
	d.log.Info("daemon.shutdown received")
	time.AfterFunc(150*time.Millisecond, d.requestShutdown)
	return map[string]any{"ok": true}, nil
}

// --- session elevation (auth.*) ---

func (d *Daemon) hAuthStatus(p json.RawMessage) (any, error) {
	mech := "none"
	switch {
	case platform.IsElevated():
		mech = "direct"
	case platform.HelperRunnerOverride() != nil:
		mech = "override"
	case platform.IsWindows():
		mech = "uac"
	default:
		mech = "sudo"
	}
	return map[string]any{
		// needed: a password prompt stands between the user and any
		// privileged operation. False when privileged already, when a
		// test override is set, or on Windows (UAC prompts per action).
		"needed":    !platform.IsElevated() && platform.HelperRunnerOverride() == nil && !platform.IsWindows(),
		"cached":    d.auth.Has(),
		"mechanism": mech,
	}, nil
}

func (d *Daemon) hAuthSet(p json.RawMessage) (any, error) {
	var req struct {
		Password string `json:"password"`
	}
	if err := json.Unmarshal(p, &req); err != nil {
		return nil, fmt.Errorf("bad auth request: %w", err)
	}
	if platform.IsWindows() {
		return nil, fmt.Errorf("auth: session passwords are not used on Windows (UAC elevates per action)")
	}
	// The password itself is never logged; only the outcome is.
	if err := d.auth.Set(req.Password); err != nil {
		// Never log the password or raw sudo diagnostics that could
		// embed it; distinguish "wrong password" from "cannot sudo".
		if errors.Is(err, platform.ErrBadPassword) {
			d.log.Warn("auth: password rejected")
		} else {
			d.log.Warn("auth: password validation failed: %v", err)
		}
		return nil, err
	}
	d.log.Info("auth: session password cached (sudo elevation unlocked for this session)")
	// Boot-time stale-state reconciliation cannot succeed before a
	// password exists (helperCommand hard-fails unauthenticated), so a
	// daemon that restarted over a crashed run's applied kill switch /
	// TUN marker retries the cleanup now that elevation is available.
	// reconcileApplied serializes on connMu and only fires when a
	// marker actually exists.
	if !platform.IsWindows() {
		go d.reconcileApplied()
	}
	return map[string]bool{"ok": true}, nil
}

func (d *Daemon) hAuthClear(p json.RawMessage) (any, error) {
	d.auth.Clear()
	return map[string]bool{"cleared": true}, nil
}

func (d *Daemon) hPing(p json.RawMessage) (any, error) {
	return map[string]string{"version": ipc.Version}, nil
}

func (d *Daemon) hGetState(p json.RawMessage) (any, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	return map[string]any{
		"state":  string(d.machine.State()),
		"server": d.machine.ServerID(),
		"auto":   d.sel.Auto,
		// Manual selection, distinct from the connected server above.
		// Lets the Dashboard show "connected X" vs "selected Y".
		// Additive: older UIs ignore it.
		"selectedServer": d.sel.ServerID,
		"settings":       d.settings,
		"foreignTun":     platform.OtherTunInterfaces(),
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
	if err := json.Unmarshal(p, &s); err != nil {
		return nil, fmt.Errorf("bad settings: %w", err)
	}
	// Conflict must run before Validate: Validate would silently
	// resolve the combination and the user would never learn why their
	// split apps stopped working.
	if err := s.Conflict(); err != nil {
		return nil, err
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
	oldCore, oldHelper := d.settings.CorePath, d.settings.HelperPath
	d.settings = s
	d.mu.Unlock()
	// The cached session password is a deputy for whatever binary the
	// settings name: changing corePath/helperPath (from any IPC client)
	// must drop it, forcing a fresh user unlock before any elevated
	// launch of a differently-named binary.
	if (s.CorePath != oldCore || s.HelperPath != oldHelper) && d.auth.Has() {
		d.auth.Clear()
		d.log.Warn("core/helper binary paths changed; session elevation cleared (re-authentication required)")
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
	if err := d.Connect(req.ServerID); err != nil {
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
	d.mu.Lock()
	if req.ServerID == "" || req.ServerID == "auto" {
		d.sel = selection{Auto: true}
	} else {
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
		d.sel = selection{Auto: false, ServerID: req.ServerID}
	}
	d.settings.AutoMode = d.sel.Auto
	d.persistServers()
	sel := d.sel
	d.mu.Unlock()
	return sel, nil
}

func (d *Daemon) hTestServer(p json.RawMessage) (any, error) {
	// No-body calls (empty payload, as ipcprobe and simple clients
	// send) mean "test everything", same as an empty serverIds list.
	if len(p) == 0 || string(p) == "null" {
		go d.testServers(nil)
		return map[string]bool{"started": true}, nil
	}
	var req struct {
		ServerIDs []string `json:"serverIds"`
	}
	if err := json.Unmarshal(p, &req); err != nil {
		return nil, fmt.Errorf("bad test request: %w", err)
	}
	go d.testServers(req.ServerIDs)
	return map[string]bool{"started": true}, nil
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
			upd.LatencyMs, upd.LastTest, upd.Health = s.LatencyMs, s.LastTest, s.Health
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
	if d.machine.Connected() && d.machine.ServerID() == req.ID {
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
				d.sel = selection{Auto: true}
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
		Name string `json:"name"`
		URL  string `json:"url"`
	}
	if err := json.Unmarshal(p, &req); err != nil {
		return nil, fmt.Errorf("bad subscription request: %w", err)
	}
	sub := &subscriptions.Subscription{
		ID:      servers.NewID(),
		Name:    req.Name,
		URL:     req.URL,
		Enabled: true,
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
		ID             string `json:"id"`
		Name           string `json:"name"`
		URL            string `json:"url"`
		Enabled        *bool  `json:"enabled"`
		UpdateInterval int    `json:"updateIntervalMin"`
		UserAgent      string `json:"userAgent"`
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
			if req.UpdateInterval >= 0 {
				cand.UpdateInterval = time.Duration(req.UpdateInterval) * time.Minute
			}
			if req.UserAgent != "" {
				cand.UserAgent = req.UserAgent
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
	if d.machine.Connected() {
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
			d.sel = selection{Auto: true}
			d.settings.AutoMode = true
		}
	}
	d.persistServers()
	d.mu.Unlock()
	d.broadcastServers()
	d.broadcastSubs()
	return map[string]bool{"removed": true}, nil
}

func (d *Daemon) hGetStats(p json.RawMessage) (any, error) {
	if !d.machine.Connected() || d.tracker == nil {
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
	snap, err := d.tracker.Sample(ctx)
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
			"durationMs": time.Since(d.connectAt).Milliseconds(),
		}, nil
	}
	upTotal, downTotal := d.sessionTotals(snap)
	return map[string]any{
		"connected":  true,
		"upRate":     snap.UpRate,
		"downRate":   snap.DownRate,
		"upTotal":    upTotal,
		"downTotal":  downTotal,
		"durationMs": time.Since(d.connectAt).Milliseconds(),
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

func (d *Daemon) testServers(ids []string) {
	d.mu.Lock()
	var targets []*servers.Server
	if len(ids) == 0 {
		targets = d.serverList
	} else {
		want := map[string]bool{}
		for _, id := range ids {
			want[id] = true
		}
		for _, s := range d.serverList {
			if want[s.ID] {
				targets = append(targets, s)
			}
		}
	}
	timeout := time.Duration(d.settings.TestTimeoutMs) * time.Millisecond
	concurrency := d.settings.TestConcurrency
	d.mu.Unlock()

	opts := tester.Options{Timeout: timeout, Concurrency: concurrency, Retries: 1}
	gen, ctx0, cancel0 := d.beginTestRun()
	defer cancel0()
	ctx, cancel := context.WithTimeout(ctx0, tester.BulkTimeout(len(targets), opts))
	defer cancel()
	for r := range tester.RunBulk(ctx, targets, opts, tester.TCPTestFunc(opts)) {
		if !d.testRunCurrent(gen) {
			return // superseded by a newer run; its results win
		}
		d.mu.Lock()
		for _, s := range d.serverList {
			if s.ID == r.ServerID {
				tester.Outcome(s, r)
				d.ipc.Broadcast(ipc.EventHealth, map[string]any{
					"serverId": s.ID, "latencyMs": s.LatencyMs,
					"health": string(s.Health),
				})
				break
			}
		}
		d.persistServers()
		d.mu.Unlock()
	}
	d.broadcastServers()
}
