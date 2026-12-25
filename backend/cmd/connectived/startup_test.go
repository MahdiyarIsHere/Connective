package main

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"connective/backend/internal/connection"
	"connective/backend/internal/core"
	"connective/backend/internal/logging"
	"connective/backend/internal/platform"
)

// Re-exec the test binary as a fake core. No real elevation, sockets or
// network changes are necessary to replay the startup diagnostic.
func TestRouteChild(t *testing.T) {
	switch os.Getenv("CONNECTIVE_ROUTE_TEST_CHILD") {
	case "route":
		fmt.Fprintln(os.Stderr, "\x1b[31mFATAL\x1b[0m[0000] start service: post-start inbound: post-start inbound/tun[tun-in]: starting TUN interface: set routes: add route 32: no route to host")
	case "other":
		fmt.Fprintln(os.Stderr, "FATAL[0000] fetch rule-set: no route to host")
	case "ready":
		time.Sleep(time.Minute)
	default:
		return
	}
	os.Exit(1)
}

func TestRouteStartupRetry(t *testing.T) {
	if !platform.OwnTunAbsent() {
		t.Skip("requires Linux with no live Connective interface")
	}
	for _, tc := range []struct {
		name  string
		first string
		tun   bool
		tries int
	}{
		{"recovered", "route", true, 2},
		{"persistent", "route", true, 2},
		{"other fatal", "other", true, 1},
		{"proxy only", "route", false, 1},
		{"cancel backoff", "route", true, 1},
		{"live PID", "route", true, 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			d := testDaemon(t)
			d.setApplied(true, false)
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			if tc.name == "cancel backoff" {
				d.log.SetSink(func(e logging.Entry) {
					if strings.Contains(e.Message, "retrying once") {
						cancel()
					}
				})
			}
			if tc.name == "live PID" {
				if err := os.WriteFile(d.corePidPath(), []byte(fmt.Sprint(os.Getpid())), 0o600); err != nil {
					t.Fatal(err)
				}
			}
			tries := 0
			mgr, err := d.startWithRouteRetry(ctx, tc.tun, func() (*core.Manager, error) {
				tries++
				if tries > 2 {
					t.Fatal("unbounded startup retries")
				}
				mode := tc.first
				if tries == 2 && tc.name == "recovered" {
					mode = "ready"
				}
				t.Setenv("CONNECTIVE_ROUTE_TEST_CHILD", mode)
				return core.New(core.Config{
					Binary: os.Args[0], Args: []string{"-test.run=^TestRouteChild$"},
					Ready: func() bool { return mode == "ready" }, StartupTimeout: 3 * time.Second,
				}), nil
			})
			if mgr != nil {
				defer mgr.Stop()
			}
			if tries != tc.tries || !d.appliedKill || (err == nil) != (tc.name == "recovered") {
				t.Fatalf("tries=%d kill switch=%v err=%v", tries, d.appliedKill, err)
			}
			if tc.name == "cancel backoff" && !errors.Is(err, context.Canceled) {
				t.Fatalf("expected cancellation: %v", err)
			}
		})
	}
}

func TestStopDuringVerification(t *testing.T) {
	for _, stop := range []string{"disconnect", "quit", "signal"} {
		t.Run(stop, func(t *testing.T) {
			d := testDaemon(t)
			d.shutdownCh = make(chan struct{})
			var requests atomic.Int32
			blocked := make(chan struct{})
			proxy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				switch requests.Add(1) {
				case 1:
					w.WriteHeader(http.StatusBadGateway)
				case 2:
					close(blocked)
					<-r.Context().Done()
				}
			}))
			defer proxy.Close()
			defer proxy.CloseClientConnections()
			t.Setenv("CONNECTIVE_PROBE_URL", "http://probe.invalid/generate_204")
			d.settings.TunEnabled = false
			d.settings.MixedPort = proxy.Listener.Addr().(*net.TCPAddr).Port
			if err := d.machine.Transition(connection.StConnecting, "test"); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(d.dataDir, "core.json"), []byte("{}"), 0o600); err != nil {
				t.Fatal(err)
			}
			finished := make(chan error, 1)
			go func() {
				d.connMu.Lock()
				defer d.connMu.Unlock()
				ctx, done := d.beginConnect()
				defer done()
				err := d.verifyOutbound(ctx, d.settings)
				if err != nil {
					err = d.failConnect(ctx, fmt.Errorf("verification: %w", err), false)
				}
				finished <- err
			}()
			select {
			case <-blocked:
			case <-time.After(4 * time.Second):
				t.Fatal("second verification round did not start")
			}
			stopped := make(chan error, 1)
			go func() {
				switch stop {
				case "disconnect":
					stopped <- d.Disconnect("user")
				case "quit":
					_, err := d.hShutdown(nil)
					stopped <- err
				case "signal":
					d.shutdownTunnel()
					stopped <- nil
				}
			}()
			select {
			case err := <-finished:
				if err != context.Canceled {
					t.Fatalf("expected clean cancellation, got %v", err)
				}
			case <-time.After(time.Second):
				t.Fatal("stop queued behind the verification timeout")
			}
			if err := <-stopped; err != nil {
				t.Fatal(err)
			}
			if d.machine.State() != connection.StDisconnected || len(d.log.Recent(0, logging.WARN)) != 0 {
				t.Fatalf("cancellation treated as failure: %v", d.log.Recent(0, logging.DEBUG))
			}
			for _, event := range d.machine.History() {
				if event.To == connection.StError {
					t.Fatal("spurious error event on cancel")
				}
			}
			if _, err := os.Stat(filepath.Join(d.dataDir, "core.json")); !os.IsNotExist(err) {
				t.Fatal("cancel left core config behind")
			}
			if stop != "disconnect" {
				if err := d.Connect("late"); err == nil || !strings.Contains(err.Error(), "shutting down") {
					t.Fatalf("late connect not refused during shutdown: %v", err)
				}
			}
		})
	}
}

func TestCancelDoesNotHideCleanupFailure(t *testing.T) {
	d := testDaemon(t)
	d.settings.HelperPath = filepath.Join(t.TempDir(), "no-helper")
	d.setApplied(true, false)
	_ = d.machine.Transition(connection.StConnecting, "test")
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	err := d.failConnect(ctx, ctx.Err(), false)
	if err == nil || err == context.Canceled || d.machine.State() != connection.StError || !d.appliedKill {
		t.Fatalf("lost cleanup failure: state=%s err=%v", d.machine.State(), err)
	}
}

func TestLogoutWithVanishedTun(t *testing.T) {
	if !platform.OwnTunAbsent() {
		t.Skip("requires Linux with no live Connective interface")
	}
	d := testDaemon(t)
	d.settings.HelperPath = filepath.Join(t.TempDir(), "no-helper")
	d.setApplied(false, true)
	d.shutdownTunnel()
	if d.appliedTun || len(d.log.Recent(0, logging.ERROR)) != 0 {
		t.Fatal("logout requested elevation for an absent device")
	}
	if _, err := os.Stat(d.appliedPath()); !os.IsNotExist(err) {
		t.Fatalf("stale marker after logout: %v", err)
	}
}
