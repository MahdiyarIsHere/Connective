// Package core supervises the sing-box child process: start, stop,
// restart, startup timeout, unexpected-exit detection, log capture and
// guaranteed cleanup. No orphan processes are left behind: Stop always
// SIGTERMs and, after a grace period, SIGKILLs and reaps the child.
package core

import (
	"bufio"
	"context"
	"fmt"
	"io"
	"os/exec"
	"strings"
	"sync"
	"time"
)

// Status describes the supervised process.
type Status string

const (
	StatusStopped Status = "stopped"
	StatusRunning Status = "running"
	StatusFailed  Status = "failed"
)

// Config tunes one managed core process.
type Config struct {
	Binary          string        // core executable (sing-box)
	Args            []string      // e.g. {"run", "-c", configPath}
	StartupTimeout  time.Duration // max wait for Ready
	ShutdownTimeout time.Duration // grace between SIGTERM and SIGKILL
	Ready           func() bool   // readiness probe, polled until true
	OnLog           func(line string)
	// Stdin, when set, is the child's stdin. The elevated launch path
	// uses a single-use reader for `sudo -S` when explicitly enabled.
	Stdin io.Reader
	// HideWindow suppresses the child's console window (Windows
	// CREATE_NO_WINDOW). The elevated launch path goes through a
	// PowerShell UAC wrapper whose console would otherwise flash on
	// the desktop for the whole session.
	HideWindow bool
	// DirectCore identifies a proxy-only child without an elevation wrapper.
	DirectCore bool
}

// coreRun is one supervised process generation. The waiter goroutine
// owns err/exited: err is written before exited is closed, so readers
// that observe the close may read err safely. A stale generation's
// waiter can never touch the current generation's fields.
type coreRun struct {
	cmd    *exec.Cmd
	cancel context.CancelFunc
	exited chan struct{}
	err    error
	gen    int
}

// Manager supervises at most one core process at a time.
type Manager struct {
	// opMu serializes Start/Stop/Restart end to end. Without it two
	// concurrent Starts could both pass the not-running check, spawn,
	// and the second assignment orphaned the first process. internal
	// *Locked helpers assume opMu is held and never re-acquire it.
	opMu   sync.Mutex
	mu     sync.Mutex
	run    *coreRun
	gen    int
	status Status
	Config Config
}

// New creates a Manager.
func New(cfg Config) *Manager {
	if cfg.StartupTimeout <= 0 {
		cfg.StartupTimeout = 15 * time.Second
	}
	if cfg.ShutdownTimeout <= 0 {
		cfg.ShutdownTimeout = 5 * time.Second
	}
	return &Manager{Config: cfg, status: StatusStopped}
}

// Running reports whether the child is up.
func (m *Manager) Running() bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.run != nil && m.status == StatusRunning
}

// Status returns the current status.
func (m *Manager) GetStatus() Status {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.status
}

// Start launches the core and waits for readiness. A second Start while
// running is a no-op returning nil (duplicate prevention).
func (m *Manager) Start() error {
	return m.StartContext(context.Background())
}

// StartContext is Start bounded by ctx: cancellation or deadline during
// the readiness wait kills the half-started child and returns the
// context error (previously Start always ran on a background context,
// so a stuck connect could never be cancelled — Disconnect blocked on
// connMu behind it for minutes).
func (m *Manager) StartContext(ctx context.Context) error {
	m.opMu.Lock()
	defer m.opMu.Unlock()
	return m.startLocked(ctx)
}

func (m *Manager) startLocked(startCtx context.Context) error {
	m.mu.Lock()
	if m.run != nil && m.status == StatusRunning {
		m.mu.Unlock()
		return nil
	}
	m.mu.Unlock()

	// The child must OUTLIVE ctx: ctx bounds only the connect
	// attempt (its cancel fires when connectLocked returns), so
	// CommandContext(ctx) killed the core the moment a successful
	// connect returned — state said connected, mixed inbound dead.
	// Detach the process lifetime; ctx cancellation during the
	// readiness wait below still kills the half-started child.
	ctx, cancel := context.WithCancel(context.Background())
	cmd := exec.CommandContext(ctx, m.Config.Binary, m.Config.Args...)
	if attr := deathSignal(); attr != nil {
		cmd.SysProcAttr = attr
	}
	if m.Config.HideWindow {
		applyHideWindow(cmd)
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		cancel()
		return fmt.Errorf("core: %w", err)
	}
	stderr, err := cmd.StderrPipe()
	if err != nil {
		cancel()
		return fmt.Errorf("core: %w", err)
	}
	if m.Config.Stdin != nil {
		cmd.Stdin = m.Config.Stdin
	}
	if err := cmd.Start(); err != nil {
		cancel()
		return fmt.Errorf("core start %q: %w", m.Config.Binary, err)
	}
	var release func()
	if m.Config.DirectCore {
		release, err = superviseDirectChild(cmd.Process)
		if err != nil {
			cancel()
			_ = cmd.Wait()
			return fmt.Errorf("supervise core: %w", err)
		}
	}

	m.mu.Lock()
	m.gen++
	run := &coreRun{cmd: cmd, cancel: cancel, exited: make(chan struct{}), gen: m.gen}
	m.run = run
	m.status = StatusRunning
	m.mu.Unlock()

	go drainLogs(stdout, m.Config.OnLog)
	go drainLogs(stderr, m.Config.OnLog)
	go func() {
		// Capture this generation's run struct: a stale generation's
		// waiter must not mutate the current generation's status.
		run.err = cmd.Wait()
		if release != nil {
			release()
		}
		close(run.exited)
		m.mu.Lock()
		if m.gen == run.gen && m.status == StatusRunning {
			m.status = StatusFailed
		}
		m.mu.Unlock()
	}()

	deadline := time.Now().Add(m.Config.StartupTimeout)
	for {
		select {
		case <-startCtx.Done():
			m.killLocked(run)
			return fmt.Errorf("core start cancelled: %w", startCtx.Err())
		default:
		}
		// Exit check BEFORE the readiness probe: a stale/foreign
		// listener on the probed port must never mask this process
		// having already died (false-positive "ready").
		select {
		case <-run.exited:
			m.killLocked(run)
			return fmt.Errorf("core exited during startup: %v", run.err)
		default:
		}
		if m.Config.Ready == nil || m.Config.Ready() {
			select {
			case <-run.exited:
				m.killLocked(run)
				return fmt.Errorf("core exited during startup: %v", run.err)
			default:
			}
			return nil
		}
		if time.Now().After(deadline) {
			m.killLocked(run)
			return fmt.Errorf("core failed to become ready within %s", m.Config.StartupTimeout)
		}
		time.Sleep(100 * time.Millisecond)
	}
}

// Stop terminates the child gracefully, then forcefully. It succeeds
// when nothing is running (idempotent cleanup) and when the child
// exits. It NEVER blocks forever: an elevated core (root, started via
// the helper) cannot be signaled by the unprivileged daemon, so after
// a bounded grace it returns an ERROR (and leaves the run registered
// as Failed so a retry can signal it again) instead of the previous
// unconditional nil + "Stopped" over a possibly-live core — callers
// must not report a clean disconnect on that basis; they finish via
// the privileged helper and verify the PID is gone.
func (m *Manager) Stop() error {
	m.opMu.Lock()
	defer m.opMu.Unlock()
	return m.stopLocked()
}

func (m *Manager) stopLocked() error {
	m.mu.Lock()
	run := m.run
	m.mu.Unlock()
	if run == nil || run.cmd == nil || run.cmd.Process == nil {
		return nil
	}
	exited := false
	_ = run.cmd.Process.Signal(terminatedSignal())
	select {
	case <-run.exited:
		exited = true
	case <-time.After(m.Config.ShutdownTimeout):
		_ = run.cmd.Process.Kill()
		select {
		case <-run.exited:
			exited = true
		case <-time.After(5 * time.Second):
			// Unreaped (e.g. EPERM on a root-owned core): the
			// daemon-level stopCore() follows up via the
			// privileged helper. Hanging here wedged disconnect
			// forever with the UI stuck on "Disconnecting...".
		}
	}
	if run.cancel != nil {
		run.cancel()
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if !exited {
		// Keep the run registered (status Failed): a retry Stop must
		// still be able to signal this generation, and Running()
		// already reports false via the Failed status.
		if m.run == run {
			m.status = StatusFailed
		}
		pid := 0
		if run.cmd.Process != nil {
			pid = run.cmd.Process.Pid
		}
		return fmt.Errorf("core: process %d did not exit after SIGTERM+SIGKILL", pid)
	}
	// Generation guard: only clear state still owned by this run. A
	// newer generation started in the meantime (possible only via a
	// direct internal call, since opMu serializes public ops) must
	// never be clobbered back to stopped/failed.
	if m.run == run {
		m.run = nil
		m.status = StatusStopped
	}
	return nil
}

// Pid returns the supervised child PID, or 0 when nothing is running.
// Used by the daemon to finish an unprivileged-unreachable (elevated)
// core via the helper.
func (m *Manager) Pid() int {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.run == nil || m.run.cmd == nil || m.run.cmd.Process == nil {
		return 0
	}
	return m.run.cmd.Process.Pid
}

// Restart is Stop followed by Start, serialized as one operation.
func (m *Manager) Restart() error {
	m.opMu.Lock()
	defer m.opMu.Unlock()
	if err := m.stopLocked(); err != nil {
		return err
	}
	return m.startLocked(context.Background())
}

// killLocked force-kills one generation (opMu held) and clears state
// only if that generation is still current.
func (m *Manager) killLocked(run *coreRun) {
	if run == nil {
		return
	}
	if run.cmd != nil && run.cmd.Process != nil {
		_ = run.cmd.Process.Kill()
	}
	if run.cancel != nil {
		run.cancel()
	}
	select {
	case <-run.exited:
	case <-time.After(2 * time.Second):
	}
	m.mu.Lock()
	if m.run == run {
		m.run = nil
		m.status = StatusFailed
	}
	m.mu.Unlock()
}

// maxLogLine caps one emitted log line. Longer core output is emitted
// in capped chunks instead of killing the drain loop: the previous
// bufio.Scanner stopped at its 64KiB token limit, after which nobody
// read the pipe and a chatty sing-box blocked writing to stdout
// forever (one scanner-flagged startup wedge).
const maxLogLine = 256 << 10

func drainLogs(r io.Reader, onLog func(string)) {
	if onLog == nil {
		io.Copy(io.Discard, r)
		return
	}
	br := bufio.NewReaderSize(r, 32*1024)
	var buf []byte
	for {
		frag, err := br.ReadSlice('\n')
		if len(frag) > 0 {
			buf = append(buf, frag...)
			if len(buf) >= maxLogLine {
				onLog(strings.TrimRight(string(buf), "\r\n"))
				buf = buf[:0]
			}
		}
		if err == bufio.ErrBufferFull {
			continue
		}
		if len(buf) > 0 {
			onLog(strings.TrimRight(string(buf), "\r\n"))
			buf = buf[:0]
		}
		if err != nil {
			return
		}
	}
}
