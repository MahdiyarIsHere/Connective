package core

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/signal"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"
)

// Cross-platform child processes: the suite re-execs the test binary
// as its own supervised child (GO_CORE_HELPER_MODE selects behavior).
// The previous sh/sleep children silently depended on Git-Bash tools
// incidentally present on CI runners — stock Windows has neither.
func TestHelperProcess(t *testing.T) {
	mode := os.Getenv("GO_CORE_HELPER_MODE")
	if mode == "" {
		return // ordinary test-binary run
	}
	block := func() {
		// Sleep loop, not select{}: a bare select{} with no other
		// runnable goroutines trips the runtime deadlock detector.
		for {
			time.Sleep(time.Hour)
		}
	}
	switch mode {
	case "sleep":
		block()
	case "ignorant":
		signal.Ignore(syscall.SIGTERM, syscall.SIGINT)
		block()
	case "exit3":
		fmt.Fprint(os.Stderr, "FATAL final diagnostic")
		os.Exit(3)
	case "echo":
		fmt.Println("hello-from-core")
		block()
	}
	os.Exit(0)
}

func helperConfig(t *testing.T, mode string, mutate func(*Config)) Config {
	t.Helper()
	t.Setenv("GO_CORE_HELPER_MODE", mode)
	cfg := Config{
		Binary:          os.Args[0],
		Args:            []string{"-test.run=TestHelperProcess"},
		StartupTimeout:  3 * time.Second,
		ShutdownTimeout: 2 * time.Second,
		Ready:           func() bool { return true },
	}
	if mutate != nil {
		mutate(&cfg)
	}
	return cfg
}

func TestStartStopSleep(t *testing.T) {
	var mu sync.Mutex
	var lines []string
	cfg := helperConfig(t, "sleep", func(c *Config) {
		c.OnLog = func(l string) { mu.Lock(); lines = append(lines, l); mu.Unlock() }
	})
	m := New(cfg)
	if err := m.Start(); err != nil {
		t.Fatalf("start: %v", err)
	}
	if !m.Running() {
		t.Fatalf("should be running")
	}
	// Duplicate start must be a safe no-op.
	if err := m.Start(); err != nil {
		t.Fatalf("duplicate start: %v", err)
	}
	if err := m.Stop(); err != nil {
		t.Fatalf("stop: %v", err)
	}
	if m.Running() || m.GetStatus() != StatusStopped {
		t.Fatalf("should be stopped")
	}
	// No orphan: second stop is fine.
	if err := m.Stop(); err != nil {
		t.Fatalf("second stop: %v", err)
	}
}

// Regression (6.0.6 fake-connected root cause): the connect context
// is cancelled the moment a successful connect returns. The core
// child must OUTLIVE that context — at 6.0.6 the child was bound to
// it (exec.CommandContext(connectCtx)), so every successful connect
// killed its own core, the UI said "connected" over a dead inbound,
// and the health probe then failover-hopped every minute.
func TestCoreOutlivesStartContextCancel(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	m := New(helperConfig(t, "sleep", nil))
	if err := m.StartContext(ctx); err != nil {
		t.Fatalf("start: %v", err)
	}
	// This is the deferred cancel in connectLocked firing on return.
	cancel()
	time.Sleep(300 * time.Millisecond)
	if !m.Running() {
		t.Fatalf("core must still be running after the connect context is cancelled (status=%s)", m.GetStatus())
	}
	if m.Pid() <= 0 {
		t.Fatalf("core pid must survive connect-context cancel, got %d", m.Pid())
	}
	if err := m.Stop(); err != nil {
		t.Fatalf("stop: %v", err)
	}
	if m.Running() {
		t.Fatal("core must report stopped only after Stop")
	}
}

// Cancelling DURING the readiness wait still kills the half-started
// child and surfaces the context error (the other half of the fix).
func TestStartContextCancelDuringReadiness(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	go func() {
		time.Sleep(150 * time.Millisecond)
		cancel()
	}()
	cfg := helperConfig(t, "sleep", func(c *Config) { c.Ready = func() bool { return false } })
	m := New(cfg)
	err := m.StartContext(ctx)
	if err == nil || !strings.Contains(err.Error(), "cancelled") {
		t.Fatalf("expected start-cancelled error, got %v", err)
	}
	if m.Running() || m.Pid() != 0 {
		t.Fatalf("half-started core must be killed (running=%v pid=%d)", m.Running(), m.Pid())
	}
}

func TestMissingBinary(t *testing.T) {
	m := New(Config{Binary: "connective-definitely-missing-binary", Ready: func() bool { return true }})
	if err := m.Start(); err == nil {
		m.Stop()
		t.Fatalf("expected error for missing binary")
	}
}

// Pid tracks the supervised child: nonzero while running (usable by the
// daemon's elevated-core fallback), zero before start and after stop.
func TestPidLifecycle(t *testing.T) {
	m := New(helperConfig(t, "sleep", nil))
	if m.Pid() != 0 {
		t.Fatalf("pid before start must be 0, got %d", m.Pid())
	}
	if err := m.Start(); err != nil {
		t.Fatalf("start: %v", err)
	}
	if m.Pid() <= 0 {
		t.Fatalf("pid while running must be positive, got %d", m.Pid())
	}
	if err := m.Stop(); err != nil {
		t.Fatalf("stop: %v", err)
	}
	if m.Pid() != 0 {
		t.Fatalf("pid after stop must be 0, got %d", m.Pid())
	}
}

// Stop must return promptly even for a child that ignores SIGTERM: the
// SIGKILL fallback plus a bounded reap wait. (The EPERM case — a
// root-owned elevated core — cannot be simulated unprivileged; it was
// verified live. This test pins the bound for the ignorant-child case.)
// On Windows the termination signal is TerminateProcess, which no
// child can ignore — the bound holds trivially there.
func TestStopBoundedOnIgnorantChild(t *testing.T) {
	cfg := helperConfig(t, "ignorant", func(c *Config) { c.ShutdownTimeout = 1 * time.Second })
	m := New(cfg)
	if err := m.Start(); err != nil {
		t.Fatalf("start: %v", err)
	}
	done := make(chan error, 1)
	go func() { done <- m.Stop() }()
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("stop: %v", err)
		}
	case <-time.After(15 * time.Second):
		t.Fatalf("Stop hung past its grace + reap bound")
	}
}

func TestEarlyExit(t *testing.T) {
	var output string
	cfg := helperConfig(t, "exit3", func(c *Config) {
		c.Ready = func() bool { return false }
		c.OnLog = func(line string) { output = line }
	})
	m := New(cfg)
	if err := m.Start(); !errors.Is(err, ErrStartupExit) {
		m.Stop()
		t.Fatalf("expected early exit, got %v", err)
	}
	if output != "FATAL final diagnostic" {
		t.Fatalf("lost final log before returning startup error: %q", output)
	}
	if m.GetStatus() == StatusRunning {
		t.Fatalf("must not report running")
	}
}

func TestReadinessTimeout(t *testing.T) {
	cfg := helperConfig(t, "sleep", func(c *Config) {
		c.StartupTimeout = 300 * time.Millisecond
		c.Ready = func() bool { return false }
	})
	m := New(cfg)
	defer m.Stop()
	if err := m.Start(); err == nil || !strings.Contains(err.Error(), "ready") {
		t.Fatalf("expected readiness timeout, got %v", err)
	}
}

// A line longer than the old 64KiB scanner limit must not stop the
// drain loop: lines after it still arrive (the pipe stays drained).
func TestDrainLogsLongLine(t *testing.T) {
	long := strings.Repeat("x", maxLogLine+3)
	input := long + "\nhello-after-long\n"
	var lines []string
	w := logWriter{onLog: func(l string) { lines = append(lines, l) }}
	_, _ = w.Write([]byte(input[:10]))
	_, _ = w.Write([]byte(input[10:]))
	if len(lines) != 3 || len(lines[0]) != maxLogLine {
		t.Fatalf("expected three bounded chunks, got %d", len(lines))
	}
	joined := strings.Join(lines, "")
	if !strings.Contains(joined, long) {
		t.Fatalf("long line lost (%d lines, %d bytes joined)", len(lines), len(joined))
	}
	if len(lines) == 0 || lines[len(lines)-1] != "hello-after-long" {
		t.Fatalf("line after long line missing: %d lines, last %q", len(lines), lines[len(lines)-1])
	}
}

func TestLogCapture(t *testing.T) {
	done := make(chan string, 10)
	cfg := helperConfig(t, "echo", func(c *Config) { c.OnLog = func(l string) { done <- l } })
	m := New(cfg)
	if err := m.Start(); err != nil {
		t.Fatal(err)
	}
	defer m.Stop()
	select {
	case line := <-done:
		if line != "hello-from-core" {
			t.Fatalf("bad log line %q", line)
		}
	case <-time.After(3 * time.Second):
		t.Fatalf("no log captured")
	}
}
