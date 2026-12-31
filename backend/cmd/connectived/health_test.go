package main

import (
	"context"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	"connective/backend/internal/connection"
	"connective/backend/internal/core"
	"connective/backend/internal/servers"
	"connective/backend/internal/subscriptions"
)

// The fake process and local HTTP listener can fail independently. No real
// proxy, firewall or TUN is configured and no public endpoints are probed.
func monitoredSession(t *testing.T, handler http.HandlerFunc) (*Daemon, *monSet) {
	t.Helper()
	d := testDaemon(t)
	proxy := httptest.NewServer(handler)
	t.Cleanup(proxy.Close)
	t.Setenv("CONNECTIVE_PROBE_URL", "http://probe.invalid/generate_204")
	t.Setenv("CONNECTIVE_ROUTE_TEST_CHILD", "ready")
	d.settings.HelperPath = filepath.Join(d.dataDir, "no-helper")
	d.settings.TunEnabled = false
	d.settings.MixedPort = proxy.Listener.Addr().(*net.TCPAddr).Port
	mgr := core.New(core.Config{
		Binary: os.Args[0], Args: []string{"-test.run=^TestRouteChild$"},
		Ready: func() bool { return true },
	})
	if err := mgr.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = mgr.Stop() })
	d.coreMgr = mgr
	d.machine.SetServer("active")
	d.sel.ServerID = "other"
	for _, step := range []connection.State{connection.StConnecting, connection.StStartingCore,
		connection.StInitializingTUN, connection.StApplyingRouting, connection.StConnected} {
		if err := d.machine.Transition(step, "test"); err != nil {
			t.Fatal(err)
		}
	}
	ctx, cancel := context.WithCancel(t.Context())
	t.Cleanup(cancel)
	d.mons = &monSet{core: mgr, settings: d.settings, ctx: ctx, cancel: cancel}
	return d, d.mons
}

func TestHealthRetriesOutboundInPlace(t *testing.T) {
	var healthy atomic.Bool
	d, m := monitoredSession(t, func(w http.ResponseWriter, _ *http.Request) {
		if healthy.Load() {
			w.WriteHeader(http.StatusNoContent)
		} else {
			w.WriteHeader(http.StatusBadGateway)
		}
	})
	d.setApplied(true, true)
	cfg := filepath.Join(d.dataDir, "core.json")
	if err := os.WriteFile(cfg, []byte("{}"), 0o600); err != nil {
		t.Fatal(err)
	}
	pid := m.core.Pid()
	d.checkHealth(m, m.settings)
	if !d.machine.Connected() {
		t.Fatal("single timeout changed state")
	}
	healthy.Store(true)
	d.checkHealth(m, m.settings)
	healthy.Store(false)
	d.checkHealth(m, m.settings)
	if !d.machine.Connected() {
		t.Fatal("success did not clear the previous failure")
	}
	before := len(d.machine.History())
	for range 5 {
		d.checkHealth(m, m.settings)
	}
	if d.machine.State() != connection.StReconnecting || len(d.machine.History()) != before+1 {
		t.Fatalf("expected a single transition into recovery: %v", d.machine.History())
	}
	d.serverList = []*servers.Server{{ID: "active"}}
	if callErr(t, d, d.hRemoveServer, map[string]string{"id": "active"}) == nil {
		t.Fatal("removed the active server during recovery")
	}
	d.serverList[0].SubscriptionID = "sub"
	d.subs = []*subscriptions.Subscription{{ID: "sub"}}
	if callErr(t, d, d.hRemoveSubscription, map[string]string{"id": "sub"}) == nil {
		t.Fatal("removed the active subscription during recovery")
	}
	healthy.Store(true)
	d.checkHealth(m, m.settings)
	if !d.machine.Connected() || d.machine.ServerID() != "active" || d.sel.ServerID != "other" || m.failCount != 0 {
		t.Fatalf("did not recover the same session: %v", d.machine.History())
	}
	if !d.monActive(m) || m.core.Pid() != pid || !m.core.Running() || !d.appliedKill || !d.appliedTun {
		t.Fatal("outage tore down or replaced the tunnel")
	}
	if _, err := os.Stat(cfg); err != nil {
		t.Fatal(err)
	}
}

func TestHealthDisconnectCancelsRetry(t *testing.T) {
	var count atomic.Int32
	blocked := make(chan struct{})
	d, m := monitoredSession(t, func(w http.ResponseWriter, r *http.Request) {
		if count.Add(1) == 3 {
			close(blocked)
			<-r.Context().Done()
			return
		}
		w.WriteHeader(http.StatusBadGateway)
	})
	d.checkHealth(m, m.settings)
	d.checkHealth(m, m.settings)
	done := make(chan struct{})
	go func() {
		d.checkHealth(m, m.settings)
		close(done)
	}()
	select {
	case <-blocked:
	case <-time.After(2 * time.Second):
		t.Fatal("retry did not run")
	}
	if err := d.Disconnect("user"); err != nil {
		t.Fatal(err)
	}
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("retry did not stop on disconnect")
	}
	if d.machine.State() != connection.StDisconnected || d.monActive(m) || m.core.Running() {
		t.Fatal("retry outlived disconnect")
	}
}

func TestRetryLimitKeepsFirewallUntilDisconnect(t *testing.T) {
	if _, err := os.Stat("/usr/bin/true"); err != nil {
		t.Skip("requires Unix fake helper")
	}
	t.Setenv("CONNECTIVE_HELPER_RUNNER", "/usr/bin/true")
	d, m := monitoredSession(t, func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(http.StatusBadGateway) })
	d.settings.HelperPath = "/usr/bin/true"
	d.setApplied(true, false)
	m.settings.FailureThreshold = 1
	m.settings.RetryLimit = 1
	d.checkHealth(m, m.settings)
	if d.machine.State() != connection.StReconnecting || !d.appliedKill {
		t.Fatal("first failure should enter protected recovery")
	}
	d.checkHealth(m, m.settings)
	if d.machine.State() != connection.StError || !d.appliedKill || d.monActive(m) || m.core.Running() {
		t.Fatal("retry limit did not leave a protected error")
	}
	if err := d.Connect("missing"); err == nil || !d.appliedKill {
		t.Fatal("unprotected retry released firewall")
	}
	d.settings.KillSwitch = true
	if err := d.Connect("missing"); err == nil || !d.appliedKill {
		t.Fatal("failed retry released firewall")
	}
	if err := d.Disconnect("user"); err != nil || d.appliedKill || d.machine.State() != connection.StDisconnected {
		t.Fatalf("explicit release: %v", err)
	}
}

func TestSubscriptionScheduleAndRoute(t *testing.T) {
	var requests atomic.Int32
	feed := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { requests.Add(1); w.WriteHeader(http.StatusBadGateway) }))
	defer feed.Close()
	d := testDaemon(t)
	d.subs = []*subscriptions.Subscription{
		{ID: "due", Name: "due", URL: feed.URL, Enabled: true, UpdateInterval: time.Minute, LastUpdate: time.Now().Add(-2 * time.Minute)},
		{ID: "fresh", Name: "fresh", URL: feed.URL, Enabled: true, LastUpdate: time.Now()},
		{ID: "off", Name: "off", URL: feed.URL},
	}
	attempts := map[string]time.Time{}
	d.settings.SubRoute = "vpn"
	if !d.syncSubscriptions(true, attempts) || len(attempts) != 0 {
		t.Fatal("lost startup refresh before VPN became ready")
	}
	d.settings.SubRoute = "direct"
	d.appliedKill = true
	if _, err := d.refreshSubscriptions("due"); err == nil || requests.Load() != 0 {
		t.Fatal("direct fetch with firewall")
	}
	d.appliedKill = false
	d.syncSubscriptions(false, attempts)
	d.syncSubscriptions(false, attempts)
	if requests.Load() != 1 || len(attempts) != 1 || attempts["due"].IsZero() {
		t.Fatalf("got %d requests, attempts: %v", requests.Load(), attempts)
	}
	if d.syncSubscriptions(true, attempts) || requests.Load() != 3 {
		t.Fatal("startup should refresh all enabled subscriptions once")
	}
}

func TestHealthCoreDeathDuringRetry(t *testing.T) {
	d, m := monitoredSession(t, func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusBadGateway)
	})
	d.checkHealth(m, m.settings)
	d.checkHealth(m, m.settings)
	if err := m.core.Stop(); err != nil {
		t.Fatal(err)
	}
	d.checkHealth(m, m.settings)
	if d.machine.State() != connection.StReconnecting {
		t.Fatal("outbound failure counted as a local failure")
	}
	d.checkHealth(m, m.settings)
	if d.machine.State() != connection.StError || d.monActive(m) {
		t.Fatal("confirmed dead core left recovery running")
	}
}

func TestHealthNetworkChangeKeepsWorkingTunnel(t *testing.T) {
	var healthy atomic.Bool
	d, m := monitoredSession(t, func(w http.ResponseWriter, _ *http.Request) {
		if healthy.Load() {
			w.WriteHeader(http.StatusNoContent)
		} else {
			w.WriteHeader(http.StatusBadGateway)
		}
	})
	d.onNetworkChange(m, m.settings)
	if d.machine.State() != connection.StReconnecting || !d.monActive(m) || !m.core.Running() {
		t.Fatal("network change restarted an intact tunnel after HTTP failures")
	}
	healthy.Store(true)
	d.onNetworkChange(m, m.settings)
	if !d.machine.Connected() || !d.monActive(m) {
		t.Fatal("network recovery did not verify the current session")
	}
}
