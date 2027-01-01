package main

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"connective/backend/internal/connection"
	"connective/backend/internal/ipc"
	"connective/backend/internal/logging"
	"connective/backend/internal/persistence"
	"connective/backend/internal/platform"
	"connective/backend/internal/servers"
	"connective/backend/internal/settings"
	"connective/backend/internal/stats"
	"connective/backend/internal/subscriptions"
)

func testDaemon(t *testing.T) *Daemon {
	t.Helper()
	store, err := persistence.New(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	return &Daemon{
		log:      logging.New(logging.DEBUG, 100),
		store:    store,
		dataDir:  t.TempDir(),
		machine:  connection.NewMachine(),
		settings: settings.Defaults(),
		sel:      selection{},
		ipc:      ipc.NewServer(),
	}
}

func call(t *testing.T, d *Daemon, h func(json.RawMessage) (any, error), payload any) any {
	t.Helper()
	var raw json.RawMessage
	if payload != nil {
		b, err := json.Marshal(payload)
		if err != nil {
			t.Fatal(err)
		}
		raw = b
	}
	out, err := h(raw)
	if err != nil {
		t.Fatalf("handler error: %v", err)
	}
	return out
}

func callErr(t *testing.T, d *Daemon, h func(json.RawMessage) (any, error), payload any) error {
	t.Helper()
	var raw json.RawMessage
	if payload != nil {
		b, err := json.Marshal(payload)
		if err != nil {
			t.Fatal(err)
		}
		raw = b
	}
	_, err := h(raw)
	return err
}

const testVLESS = "vless://11111111-2222-4333-8444-555555555555@10.0.0.1:443?encryption=none#A"

func TestImportServers(t *testing.T) {
	d := testDaemon(t)
	selected := call(t, d, d.hAddServer, map[string]string{"link": testVLESS}).(*servers.Server)
	d.sel.ServerID = selected.ID
	result := call(t, d, d.hImportServers, map[string]string{"text": testVLESS + "\ntrojan://secret@example.com:443#Two\ninvalid"})
	if result != (servers.ImportResult{Added: 1, Duplicates: 1, Invalid: 1}) || d.sel.ServerID != selected.ID || len(d.subs) != 0 {
		t.Fatalf("unexpected import result: %+v", result)
	}
	var saved []*servers.Server
	if _, err := d.store.Load(persistence.DocServers, &saved); err != nil || len(saved) != 2 || saved[0].ID != selected.ID || saved[1].SubscriptionID != "" {
		t.Fatal("manual servers were not persisted correctly", err)
	}
}

func TestServerCRUD(t *testing.T) {
	d := testDaemon(t)
	added := call(t, d, d.hAddServer, map[string]string{"link": testVLESS}).(*servers.Server)
	if added.Address != "10.0.0.1" {
		t.Fatalf("bad add: %+v", added)
	}
	if err := callErr(t, d, d.hAddServer, map[string]string{"link": "http://x"}); err == nil {
		t.Fatalf("expected import rejection")
	}

	// Update preserves test results.
	added.LatencyMs = 42
	upd := *added
	upd.Name = "Renamed"
	got := call(t, d, d.hUpdateServer, map[string]any{"server": upd}).(*servers.Server)
	if got.Name != "Renamed" || got.LatencyMs != 42 {
		t.Fatalf("bad update: %+v", got)
	}

	// Duplicate.
	dup := call(t, d, d.hDuplicateServer, map[string]string{"id": added.ID}).(*servers.Server)
	if dup.ID == added.ID || !strings.Contains(dup.Name, "copy") {
		t.Fatalf("bad duplicate: %+v", dup)
	}

	// Export round-trips.
	exp := call(t, d, d.hExportServer, map[string]string{"id": added.ID}).(map[string]string)
	if !strings.HasPrefix(exp["link"], "vless://") {
		t.Fatalf("bad export: %v", exp)
	}

	// Remove duplicate (local); removing the original while active fails.
	d.machine.SetServer(added.ID)
	_ = d.machine.Transition(connection.StSelecting, "t")
	_ = d.machine.Transition(connection.StConnecting, "t")
	_ = d.machine.Transition(connection.StStartingCore, "t")
	_ = d.machine.Transition(connection.StInitializingTUN, "t")
	_ = d.machine.Transition(connection.StApplyingRouting, "t")
	_ = d.machine.Transition(connection.StConnected, "t")
	if err := callErr(t, d, d.hRemoveServer, map[string]string{"id": added.ID}); err == nil {
		t.Fatalf("expected active-server guard")
	}
	call(t, d, d.hRemoveServer, map[string]string{"id": dup.ID})
	if len(d.serverList) != 1 {
		t.Fatalf("expected 1 server left, got %d", len(d.serverList))
	}
}

// servers.edit must be an exact alias of servers.update: dispatching the
// request by method name through the real IPC server renames an existing
// server, and the change is visible via servers.list. servers.update keeps
// working unchanged.
func TestServersEditAlias(t *testing.T) {
	d := testDaemon(t)
	d.registerHandlers()
	path := filepath.Join(t.TempDir(), "connectived.sock")
	l, err := net.Listen("unix", path)
	if err != nil {
		t.Fatal(err)
	}
	go d.ipc.Serve(l)
	t.Cleanup(func() { _ = d.ipc.Close() })

	c, err := ipc.Dial(path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = c.Close() })

	var added servers.Server
	if err := c.Call(ipc.MethodAddServer, map[string]string{"link": testVLESS}, &added); err != nil {
		t.Fatalf("servers.add: %v", err)
	}

	renamed := added
	renamed.Name = "EditedAlias"
	var edited servers.Server
	// Literal wire name: the regression is specifically that a client
	// asking for "servers.edit" is no longer rejected as unknown.
	if err := c.Call("servers.edit", map[string]any{"server": renamed}, &edited); err != nil {
		t.Fatalf("servers.edit: %v", err)
	}
	if edited.ID != added.ID || edited.Name != renamed.Name {
		t.Fatalf("servers.edit returned %+v, want id=%s name=%q", edited, added.ID, renamed.Name)
	}

	var list []*servers.Server
	if err := c.Call(ipc.MethodListServers, nil, &list); err != nil {
		t.Fatalf("servers.list: %v", err)
	}
	found := false
	for _, s := range list {
		if s.ID == added.ID {
			found = true
			if s.Name != renamed.Name {
				t.Fatalf("servers.edit did not persist name: got %q want %q", s.Name, renamed.Name)
			}
		}
	}
	if !found {
		t.Fatalf("edited server %s missing from servers.list", added.ID)
	}

	// The original name remains a working alias target.
	viaUpdate := added
	viaUpdate.Name = "UpdatedAlias"
	var updated servers.Server
	if err := c.Call(ipc.MethodUpdateServer, map[string]any{"server": viaUpdate}, &updated); err != nil {
		t.Fatalf("servers.update: %v", err)
	}
	if updated.ID != added.ID || updated.Name != viaUpdate.Name {
		t.Fatalf("servers.update returned %+v, want id=%s name=%q", updated, added.ID, viaUpdate.Name)
	}
}

func TestServerExportAcceptsServerID(t *testing.T) {
	d := testDaemon(t)
	added := call(t, d, d.hAddServer, map[string]string{"link": testVLESS}).(*servers.Server)

	byID := call(t, d, d.hExportServer, map[string]string{"id": added.ID}).(map[string]string)
	byServerID := call(t, d, d.hExportServer, map[string]string{"serverId": added.ID}).(map[string]string)
	if byServerID["link"] != byID["link"] {
		t.Fatalf("serverId export link %q != id export link %q", byServerID["link"], byID["link"])
	}

	if err := callErr(t, d, d.hExportServer, map[string]string{}); err == nil || !strings.Contains(err.Error(), "bad export request") {
		t.Fatalf("expected bad export request for empty payload, got %v", err)
	}

	if err := callErr(t, d, d.hExportServer, map[string]string{"serverId": "bogus"}); err == nil || !strings.Contains(err.Error(), "not found") {
		t.Fatalf("expected not-found error for unknown serverId, got %v", err)
	}
}

func TestSubscriptionOwnedProtected(t *testing.T) {
	d := testDaemon(t)
	added := call(t, d, d.hAddServer, map[string]string{"link": testVLESS}).(*servers.Server)
	added.SubscriptionID = "sub1"
	if err := callErr(t, d, d.hRemoveServer, map[string]string{"id": added.ID}); err == nil {
		t.Fatalf("expected subscription-owned guard")
	}
}

func TestSubscriptionEditList(t *testing.T) {
	d := testDaemon(t)
	call(t, d, d.hAddSubscription, map[string]string{"name": "N", "url": "https://example.com/s"})
	list := call(t, d, d.hListSubscriptions, nil)
	raw, _ := json.Marshal(list)
	var items []map[string]any
	if err := json.Unmarshal(raw, &items); err != nil || len(items) != 1 {
		t.Fatalf("bad list: %v %v", items, err)
	}
	id := items[0]["id"].(string)
	off := false
	call(t, d, d.hEditSubscription, map[string]any{"id": id, "name": "R", "enabled": off})
	if d.subs[0].Name != "R" || d.subs[0].Enabled {
		t.Fatalf("bad edit: %+v", d.subs[0])
	}
	if err := callErr(t, d, d.hEditSubscription, map[string]any{"id": id, "url": "ftp://x"}); err == nil {
		t.Fatalf("expected url validation")
	}
}

func TestSubscriptionRemove(t *testing.T) {
	d := testDaemon(t)
	added := call(t, d, d.hAddSubscription, map[string]string{"name": "N", "url": "https://example.com/s"}).(*subscriptions.Subscription)

	// A bogus id is rejected as not found and changes nothing.
	if err := callErr(t, d, d.hRemoveSubscription, map[string]string{"id": "bogus"}); err == nil || !strings.Contains(err.Error(), "not found") {
		t.Fatalf("expected not-found error, got %v", err)
	}
	// An empty id is a bad request.
	if err := callErr(t, d, d.hRemoveSubscription, map[string]string{"id": ""}); err == nil {
		t.Fatalf("expected error for empty id")
	}
	if len(d.subs) != 1 {
		t.Fatalf("failed removes changed state: %d subscriptions", len(d.subs))
	}

	// Removing a real subscription succeeds and it disappears from the list.
	out := call(t, d, d.hRemoveSubscription, map[string]string{"id": added.ID}).(map[string]bool)
	if !out["removed"] {
		t.Fatalf("expected removed=true, got %v", out)
	}
	list := call(t, d, d.hListSubscriptions, nil).([]*subscriptions.Subscription)
	if len(list) != 0 {
		t.Fatalf("subscription still listed: %+v", list)
	}
}

func TestUIClear(t *testing.T) {
	d := testDaemon(t)
	call(t, d, d.hUIUpdate, map[string]any{"expanded": map[string]bool{"a": true}})
	got := call(t, d, d.hUIGet, nil).(map[string]any)
	if got["expanded"] == nil {
		t.Fatalf("ui state not persisted: %v", got)
	}
	d.log.Info("x")
	call(t, d, d.hClearLogs, nil)
	if len(d.log.Recent(10, logging.DEBUG)) != 0 {
		t.Fatalf("logs not cleared")
	}
}

// TestRefreshWhileConnectedNoDeadlock is the regression test for the
// refreshSubscriptions self-deadlock (it called proxyURL while holding
// d.mu, wedging every later handler once connected). A subscription
// refresh while connected must complete, and concurrent state reads
// must answer.
func TestRefreshWhileConnectedNoDeadlock(t *testing.T) {
	d := testDaemon(t)
	// Fake a subscription served over HTTP.
	srv := newTestSubServer(t, testVLESS+"\n")
	sub := &subscriptions.Subscription{
		ID: "s1", Name: "S", URL: srv.URL, Enabled: true,
	}
	d.subs = []*subscriptions.Subscription{sub}
	// Drive the machine to connected (transitions only; no core).
	for _, st := range []connection.State{
		connection.StSelecting, connection.StConnecting,
		connection.StStartingCore, connection.StInitializingTUN,
		connection.StApplyingRouting, connection.StConnected,
	} {
		if err := d.machine.Transition(st, "test"); err != nil {
			t.Fatal(err)
		}
	}
	done := make(chan error, 2)
	go func() {
		_, err := d.refreshSubscriptions("")
		done <- err
	}()
	go func() {
		_, err := d.hGetState(nil)
		done <- err
	}()
	timeout := time.After(20 * time.Second)
	for i := 0; i < 2; i++ {
		select {
		case err := <-done:
			if err != nil {
				t.Fatalf("refresh/state failed: %v", err)
			}
		case <-timeout:
			t.Fatalf("deadlock: refreshSubscriptions/state did not return")
		}
	}
}

func newTestSubServer(t *testing.T, body string) *httptest.Server {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(200)
		_, _ = w.Write([]byte(body))
	}))
	t.Cleanup(srv.Close)
	return srv
}

// processGone classifies a core PID for the elevated-stop fallback: our
// own live pid is "alive but signalable" (needs the helper only if Stop
// somehow left it), a reaped child is gone.
func TestProcessGone(t *testing.T) {
	if err := processGone(os.Getpid()); err != errUnreachable {
		t.Fatalf("live pid must be errUnreachable, got %v", err)
	}
	cmd := exec.Command("true")
	if err := cmd.Start(); err != nil {
		t.Skip("no true binary")
	}
	pid := cmd.Process.Pid
	_ = cmd.Wait()
	if err := processGone(pid); err != nil {
		t.Fatalf("reaped pid must be gone, got %v", err)
	}
	// (pid <= 0 is rejected by ensureCoreGone before probing; pid 0
	// itself signals the process group and is not asserted here.)
}

// Explicit corePath always wins (fresh-install workaround must never
// override a deliberate user setting).
func TestSingBoxPathExplicit(t *testing.T) {
	d := testDaemon(t)
	d.settings.CorePath = "/opt/connective/sing-box"
	p, err := d.singBoxPath()
	if err != nil {
		t.Fatal(err)
	}
	if p != "/opt/connective/sing-box" {
		t.Fatalf("got %q", p)
	}
}

// With no corePath and no sing-box on PATH, the error must tell the
// user where to fix it (this is what fresh installs hit before the
// sibling-binary fallback existed).
func TestSingBoxPathMissing(t *testing.T) {
	d := testDaemon(t)
	t.Setenv("PATH", t.TempDir())
	if _, err := d.singBoxPath(); err == nil {
		t.Fatalf("expected not-found error")
	} else if !strings.Contains(err.Error(), "corePath") {
		t.Fatalf("error must mention corePath, got %q", err)
	}
}

// siblingBinary finds a bundled binary next to the daemon and ignores
// anything absent (fresh-install layout: /opt/connective/sing-box).
func TestSiblingBinary(t *testing.T) {
	dir := t.TempDir()
	fake := filepath.Join(dir, "sing-box")
	if err := os.WriteFile(fake, []byte("x"), 0o755); err != nil {
		t.Fatal(err)
	}
	if got := siblingBinary(filepath.Join(dir, "connectived"), "sing-box"); got != fake {
		t.Fatalf("got %q, want %q", got, fake)
	}
	if got := siblingBinary(filepath.Join(dir, "connectived"), "nope"); got != "" {
		t.Fatalf("absent binary must yield empty, got %q", got)
	}
}

// B14/B15: settings.update rejects oversized or unnormalizable split
// lists instead of silently truncating/dropping them.
func TestUpdateSettingsSplitValidation(t *testing.T) {
	d := testDaemon(t)
	base := settings.Defaults()
	// Cap exceeded.
	base.SplitMode = settings.SplitBypass
	for i := 0; i <= settings.MaxSplitApps; i++ {
		base.SplitApps = append(base.SplitApps, "app")
	}
	if err := callErr(t, d, d.hUpdateSettings, base); err == nil {
		t.Fatal("oversized split list must be rejected")
	}
	// Unnormalizable entry. (Spaces/non-ASCII are VALID since the
	// M5 charset widening — real exe names contain them; shell
	// metachars are the invalid shape.)
	base = settings.Defaults()
	base.SplitMode = settings.SplitBypass
	base.SplitApps = []string{"firefox", "evil;rm -rf"}
	err := callErr(t, d, d.hUpdateSettings, base)
	if err == nil || !strings.Contains(err.Error(), "invalid app entry") {
		t.Fatalf("invalid entry must be rejected, got %v", err)
	}
	// Valid list passes and stays normalized.
	base = settings.Defaults()
	base.SplitMode = settings.SplitBypass
	base.SplitApps = []string{"C:\\Program Files\\Mozilla Firefox\\firefox.exe"}
	out := call(t, d, d.hUpdateSettings, base)
	got := out.(settings.Settings)
	if len(got.SplitApps) != 1 || got.SplitApps[0] != "firefox" {
		t.Fatalf("split apps not normalized: %v", got.SplitApps)
	}
}

// B4: kill switch + split tunneling rejected by settings.update.
func TestUpdateSettingsConflict(t *testing.T) {
	d := testDaemon(t)
	s := settings.Defaults()
	s.KillSwitch = true
	s.SplitMode = settings.SplitOnly
	s.SplitApps = []string{"firefox"}
	err := callErr(t, d, d.hUpdateSettings, s)
	if err == nil || !strings.Contains(err.Error(), "kill switch") {
		t.Fatalf("conflict must be rejected with a clear error, got %v", err)
	}
	// Kill switch + Iran Direct conflicts the same way (direct
	// egress blocked either way); Iran Direct alone is accepted and
	// round-trips through persistence shape unchanged.
	s = settings.Defaults()
	s.KillSwitch = true
	s.RoutingMode = settings.RoutingIranDirect
	err = callErr(t, d, d.hUpdateSettings, s)
	if err == nil || !strings.Contains(err.Error(), "Iran Direct") {
		t.Fatalf("killswitch + iran-direct must be rejected by name, got %v", err)
	}
	s = settings.Defaults()
	s.RoutingMode = settings.RoutingIranDirect
	got := call(t, d, d.hUpdateSettings, s).(settings.Settings)
	if got.RoutingMode != settings.RoutingIranDirect {
		t.Fatalf("iran-direct update must persist, got %q", got.RoutingMode)
	}
}

func TestPerAppSettingsSurvivePartialAndRejectedWrites(t *testing.T) {
	d := testDaemon(t)
	s, err := servers.ParseShareLink("trojan://pw@server.example:443")
	if err != nil {
		t.Fatal(err)
	}
	d.serverList = []*servers.Server{s}
	route := settings.AppRoute{App: "browser", ServerID: s.ID}
	call(t, d, d.hUpdateSettings, map[string]any{"perAppServers": true, "appRoutes": []settings.AppRoute{route}})
	if callErr(t, d, d.hUpdateSettings, json.RawMessage(`{"appRoutes":[{"app":"browser","serverId":"missing"}]}`)) == nil {
		t.Fatal("accepted missing server")
	}
	got := call(t, d, d.hUpdateSettings, map[string]bool{"autoConnect": true}).(settings.Settings)
	var saved settings.Settings
	if ok, err := d.store.Load(persistence.DocSettings, &saved); err != nil || !ok {
		t.Fatal("settings not saved", err)
	}
	for _, st := range []settings.Settings{got, saved} {
		if !st.PerAppServers || !st.AutoConnect || len(st.AppRoutes) != 1 || st.AppRoutes[0] != route {
			t.Fatal("lost assignment")
		}
	}
}

// settings.update is a partial update: fields absent from the request
// keep their existing values instead of resetting to zero.
func TestUpdateSettingsPartial(t *testing.T) {
	d := testDaemon(t)
	full := settings.Defaults()
	full.MixedPort = 18080
	full.Theme = "light"
	got := call(t, d, d.hUpdateSettings, full).(settings.Settings)
	if got.MixedPort != 18080 || got.Theme != "light" {
		t.Fatalf("full update not applied: port=%d theme=%q", got.MixedPort, got.Theme)
	}

	partial := json.RawMessage(`{"autoConnect":true}`)
	got = call(t, d, d.hUpdateSettings, partial).(settings.Settings)
	if !got.AutoConnect {
		t.Fatal("partial update did not change autoConnect")
	}
	if got.MixedPort != 18080 {
		t.Fatalf("partial update reset mixedPort: got %d, want 18080", got.MixedPort)
	}
	if got.Theme != "light" {
		t.Fatalf("partial update reset theme: got %q, want %q", got.Theme, "light")
	}

	got = call(t, d, d.hGetSettings, nil).(settings.Settings)
	if got.MixedPort != 18080 || got.Theme != "light" || !got.AutoConnect {
		t.Fatalf("persisted settings wrong after partial update: port=%d theme=%q autoConnect=%v",
			got.MixedPort, got.Theme, got.AutoConnect)
	}
}

func TestAdvancedSettingsPersistence(t *testing.T) {
	d := testDaemon(t)
	call(t, d, d.hUpdateSettings, map[string]any{"reconnectSec": 10, "retryLimit": 4, "remoteDns": "tls://dns.google", "stack": "mixed", "autoMtu": true, "downloadMB": 50, "subRoute": "vpn", "logLevel": "info"})
	call(t, d, d.hUpdateSettings, map[string]any{"connectTimeoutSec": 30})
	for _, bad := range []map[string]any{{"localDns": "http://host"}, {"downloadUrl": "https://user:pass@host"}, {"connectionTestUrl": "https://host:99999"}, {"clashApiPort": d.settings.MixedPort}, {"lanMode": "direct", "killSwitch": true}} {
		if callErr(t, d, d.hUpdateSettings, bad) == nil {
			t.Fatalf("accepted %v", bad)
		}
	}
	var saved settings.Settings
	if ok, err := d.store.Load(persistence.DocSettings, &saved); !ok || err != nil {
		t.Fatal(err)
	}
	if saved.RetryDelay(0) != 10*time.Second || saved.RetryLimit != 4 || saved.ConnectBudget() != 30*time.Second || saved.RemoteDNS != "tls://dns.google" || saved.Stack != "mixed" || !saved.AutoMTU || saved.DownloadMB != 50 || saved.SubRoute != "vpn" || saved.CoreLogLevel() != "info" || saved.Advanced != d.settings.Advanced {
		t.Fatalf("lost settings: %+v", saved.Advanced)
	}
}

// B2: applied markers persist and clear per-flag.
func TestAppliedStateLifecycle(t *testing.T) {
	d := testDaemon(t)
	d.setApplied(true, false)
	d.setApplied(false, true)
	d.mu.Lock()
	if !d.appliedKill || !d.appliedTun {
		d.mu.Unlock()
		t.Fatal("both flags must be set")
	}
	d.mu.Unlock()
	raw, err := os.ReadFile(d.appliedPath())
	if err != nil {
		t.Fatalf("marker must exist: %v", err)
	}
	var st struct {
		KillSwitch bool `json:"killSwitch"`
		Tun        bool `json:"tun"`
	}
	if err := json.Unmarshal(raw, &st); err != nil || !st.KillSwitch || !st.Tun {
		t.Fatalf("bad marker %q: %v", raw, err)
	}
	d.clearApplied(true, false)
	if _, err := os.Stat(d.appliedPath()); err != nil {
		t.Fatalf("marker must survive while tun still applied: %v", err)
	}
	d.clearApplied(false, true)
	if _, err := os.Stat(d.appliedPath()); !os.IsNotExist(err) {
		t.Fatalf("marker must be removed when nothing is applied: %v", err)
	}
}

// B3: a crash marker is reconciled (cleared) when the helper succeeds;
// no marker = no helper runs.
func TestReconcileApplied(t *testing.T) {
	d := testDaemon(t)
	// Point the helper at a path that fails TrustedBinary immediately:
	// cleanup must fail fast, never resolve a real elevated helper in
	// tests.
	d.settings.HelperPath = filepath.Join(t.TempDir(), "no-such-helper")
	// No marker: nothing happens, no error.
	d.reconcileApplied()
	// The kill switch still requires the helper. A vanished Linux TUN
	// can be reconciled independently even with no helper on PATH.
	d.setApplied(true, true)
	d.reconcileApplied()
	if _, err := os.Stat(d.appliedPath()); err != nil {
		t.Fatalf("marker must survive a failed cleanup: %v", err)
	}
	d.mu.Lock()
	kill, tun := d.appliedKill, d.appliedTun
	d.mu.Unlock()
	if !kill || tun != !platform.OwnTunAbsent() {
		t.Fatalf("incorrect pending cleanup: kill=%v tun=%v", kill, tun)
	}
}

func TestReconcileSurvivingCoreBeforeTunMarker(t *testing.T) {
	d := testDaemon(t)
	d.settings.HelperPath = filepath.Join(t.TempDir(), "no-such-helper")
	if err := os.WriteFile(d.corePidPath(), []byte(strconv.Itoa(os.Getpid())), 0o600); err != nil {
		t.Fatal(err)
	}
	d.reconcileApplied()
	if d.machine.State() != connection.StError || d.corePidFromPidfile() != os.Getpid() {
		t.Fatalf("lost pending startup cleanup: state=%s pid=%d", d.machine.State(), d.corePidFromPidfile())
	}
	if err := d.Connect("missing"); err == nil || !strings.Contains(err.Error(), "still running") {
		t.Fatalf("new connect did not retry pending cleanup: %v", err)
	}
	if created := platform.ProcessStartTime(os.Getpid()); created > 0 {
		writeIdentity := func(start int64) {
			t.Helper()
			id := strconv.Itoa(os.Getpid()) + "\n" + strconv.FormatInt(start, 10)
			if err := os.WriteFile(d.corePidPath(), []byte(id), 0o600); err != nil {
				t.Fatal(err)
			}
		}
		writeIdentity(created)
		old := time.Now().Add(-24 * time.Hour)
		if err := os.Chtimes(d.corePidPath(), old, old); err != nil {
			t.Fatal(err)
		}
		if d.corePidFromPidfile() != os.Getpid() {
			t.Fatal("file timestamp obscured the live core identity")
		}
		writeIdentity(created + 1)
		if pid := d.corePidFromPidfile(); pid != 0 {
			t.Fatalf("adopted stale PID %d from an older process", pid)
		}
	}
}

// docs/IPC_CONTRACT.md promises logs.get {n?, level?}; the handler must
// honor both instead of always returning the same hardcoded tail.
func TestGetLogsHonorsPayload(t *testing.T) {
	d := testDaemon(t)
	d.log.Debug("debug-line")
	d.log.Info("info-line")
	d.log.Warn("warn-line")

	out := call(t, d, d.hGetLogs, map[string]any{"n": 1})
	entries, ok := out.([]logging.Entry)
	if !ok || len(entries) != 1 || entries[0].Message != "warn-line" {
		t.Fatalf("n=1 must return the newest line, got %#v", out)
	}

	out = call(t, d, d.hGetLogs, map[string]any{"level": "warn"})
	entries, ok = out.([]logging.Entry)
	if !ok || len(entries) != 1 || entries[0].Message != "warn-line" {
		t.Fatalf("level=warn must filter debug/info, got %#v", out)
	}

	out = call(t, d, d.hGetLogs, map[string]any{"n": 2, "level": "info"})
	entries, ok = out.([]logging.Entry)
	if !ok || len(entries) != 2 || entries[0].Message != "info-line" || entries[1].Message != "warn-line" {
		t.Fatalf("n=2 level=info got %#v", out)
	}

	out = call(t, d, d.hGetLogs, map[string]any{"n": 0})
	entries, ok = out.([]logging.Entry)
	if !ok || len(entries) != 0 {
		t.Fatalf("explicit n=0 must return no entries, got %#v", out)
	}

	if err := callErr(t, d, d.hGetLogs, map[string]any{"n": -1}); err == nil {
		t.Fatal("negative log count must be rejected")
	}
	if err := callErr(t, d, d.hGetLogs, map[string]any{"level": "verbose"}); err == nil {
		t.Fatal("unknown level must be rejected, not silently ignored")
	}
}

// The contract shape must not change when disconnected: the UI reads
// all counters without probing for their presence.
func TestStatsGetDisconnectedShape(t *testing.T) {
	d := testDaemon(t)
	out := call(t, d, d.hGetStats, nil).(map[string]any)
	if out["connected"] != false {
		t.Fatalf("connected = %v, want false", out["connected"])
	}
	for _, key := range []string{"upRate", "downRate", "upTotal", "downTotal", "durationMs"} {
		v, ok := out[key]
		if !ok {
			t.Fatalf("disconnected stats missing %q: %#v", key, out)
		}
		if n, ok := v.(int64); !ok || n != 0 {
			t.Fatalf("%s = %#v, want int64(0)", key, v)
		}
	}
}

// A bad server ID is a request error, not a connection attempt: it must
// not move the machine to selecting/error.
func TestConnectUnknownServerLeavesStateDisconnected(t *testing.T) {
	d := testDaemon(t)
	call(t, d, d.hAddServer, map[string]string{"link": testVLESS})
	if err := d.Connect("no-such-id"); err == nil {
		t.Fatal("expected unknown server error")
	}
	if got := d.machine.State(); got != connection.StDisconnected {
		t.Fatalf("state after rejected connect = %s, want disconnected", got)
	}
}

// A core can be running with an open mixed port while its upstream is
// dead. verifyOutbound must reject that path so bringUp never declares
// the connection.
func TestVerifyOutboundRejectsDeadPath(t *testing.T) {
	var dead atomic.Bool
	proxy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if dead.Load() {
			w.WriteHeader(http.StatusBadGateway)
			return
		}
		w.WriteHeader(http.StatusNoContent)
	}))
	defer proxy.Close()

	d := testDaemon(t)
	d.settings.MixedPort = proxy.Listener.Addr().(*net.TCPAddr).Port
	d.settings.ConnectionTestURL = "http://probe.invalid/generate_204"

	d.settings.TunEnabled = false
	if err := d.verifyOutbound(context.Background(), d.settings); err != nil {
		t.Fatalf("working path rejected: %v", err)
	}
	dead.Store(true)
	err := d.verifyOutbound(context.Background(), d.settings)
	if err == nil || !errors.Is(err, errPathDown) {
		t.Fatalf("dead path error = %v, want errPathDown", err)
	}
}

func TestProbePathsRequiresEveryEnabledInbound(t *testing.T) {
	d := testDaemon(t)
	var direct, mixed atomic.Int32
	var rejectDirect atomic.Bool
	endpoint := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		direct.Add(1)
		if rejectDirect.Load() {
			w.WriteHeader(http.StatusBadGateway)
			return
		}
		w.WriteHeader(http.StatusNoContent)
	}))
	defer endpoint.Close()
	proxy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mixed.Add(1)
		w.WriteHeader(http.StatusNoContent)
	}))
	defer proxy.Close()
	t.Setenv("CONNECTIVE_PROBE_URL", endpoint.URL)
	st := d.settingsSnapshot()
	st.MixedPort = proxy.Listener.Addr().(*net.TCPAddr).Port
	if err := d.probePaths(t.Context(), st); err != nil || direct.Load() != 1 || mixed.Load() != 1 {
		t.Fatalf("mixed=%d direct=%d err=%v", mixed.Load(), direct.Load(), err)
	}
	rejectDirect.Store(true)
	if err := d.probePaths(t.Context(), st); err == nil || !strings.Contains(err.Error(), "tun data plane") {
		t.Fatalf("healthy mixed listener hid a broken direct path: %v", err)
	}
	st.MixedPort = 0
	rejectDirect.Store(false)
	if err := d.verifyOutbound(t.Context(), st); err != nil || direct.Load() != 3 {
		t.Fatalf("TUN-only connect should probe once, direct=%d err=%v", direct.Load(), err)
	}
	st.TunEnabled = false
	if err := d.probePaths(t.Context(), st); err == nil {
		t.Fatal("proxy-only without an inbound accepted a direct connection")
	}
}

// Hermetic/local probe option: CONNECTIVE_PROBE_URL is authoritative
// and alone (no public fallbacks), and a local/non-routable configured
// ConnectionTestURL likewise stands alone. A public primary without
// the override keeps the diverse fallback set (production default).
func TestProbeURLsHermeticLocalOption(t *testing.T) {
	d := testDaemon(t)

	t.Run("env override wins alone", func(t *testing.T) {
		t.Setenv("CONNECTIVE_PROBE_URL", "  http://192.0.2.10/generate_204  ")
		d.settings.ConnectionTestURL = "http://connectivitycheck.gstatic.com/generate_204"
		if got := d.probeURLs(); len(got) != 1 || got[0] != "http://192.0.2.10/generate_204" {
			t.Fatalf("probeURLs = %v, want only the env override", got)
		}
	})

	t.Run("blank env falls through", func(t *testing.T) {
		t.Setenv("CONNECTIVE_PROBE_URL", "   ")
		d.settings.ConnectionTestURL = "http://connectivitycheck.gstatic.com/generate_204"
		if got := d.probeURLs(); len(got) < 2 {
			t.Fatalf("probeURLs = %v, want primary plus fallbacks", got)
		}
	})

	for _, local := range []string{
		"http://127.0.0.1:18080/generate_204",
		"http://[::1]:18080/generate_204",
		"http://192.168.1.10/generate_204",
		"http://10.0.0.5/generate_204",
		"http://169.254.1.5/generate_204",
		"http://localhost:18080/generate_204",
		"http://probe.local/generate_204",
		"http://192.0.2.10/generate_204", // TEST-NET lab alias
	} {
		t.Run("local primary alone "+local, func(t *testing.T) {
			t.Setenv("CONNECTIVE_PROBE_URL", "")
			d.settings.ConnectionTestURL = local
			if got := d.probeURLs(); len(got) != 1 || got[0] != local {
				t.Fatalf("probeURLs = %v, want only %s", got, local)
			}
		})
	}

	t.Run("public primary keeps fallbacks", func(t *testing.T) {
		t.Setenv("CONNECTIVE_PROBE_URL", "")
		d.settings.ConnectionTestURL = "http://probe.example.net/generate_204"
		got := d.probeURLs()
		if len(got) != 5 || got[0] != d.settings.ConnectionTestURL {
			t.Fatalf("probeURLs = %v, want primary plus 4 fallbacks", got)
		}
	})
}

// With the hermetic option set, verifyOutbound must contact ONLY the
// local target through the mixed inbound — never a public fallback —
// and that target alone decides up vs down.
func TestVerifyOutboundHermeticProbeOnlyContactsLocalTarget(t *testing.T) {
	t.Setenv("CONNECTIVE_PROBE_URL", "http://192.0.2.10/generate_204")
	var dead atomic.Bool
	hosts := make(chan string, 16)
	proxy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hosts <- r.Host
		if dead.Load() {
			w.WriteHeader(http.StatusBadGateway)
			return
		}
		w.WriteHeader(http.StatusNoContent)
	}))
	defer proxy.Close()

	d := testDaemon(t)
	d.settings.MixedPort = proxy.Listener.Addr().(*net.TCPAddr).Port
	// Public default primary: the env override must replace it, not
	// merely precede the public fallback set.
	d.settings.ConnectionTestURL = "http://connectivitycheck.gstatic.com/generate_204"

	d.settings.TunEnabled = false
	if err := d.verifyOutbound(context.Background(), d.settings); err != nil {
		t.Fatalf("working local path rejected: %v", err)
	}
	dead.Store(true)
	if err := d.verifyOutbound(context.Background(), d.settings); !errors.Is(err, errPathDown) {
		t.Fatalf("dead local path error = %v, want errPathDown", err)
	}
	close(hosts)
	n := 0
	for host := range hosts {
		n++
		if host != "192.0.2.10" {
			t.Fatalf("probe contacted %q, want only the hermetic local target", host)
		}
	}
	if n == 0 {
		t.Fatal("no probe requests recorded")
	}
}

// daemon.shutdown must request process exit; the UI's quit path depends
// on it, and the last-client safety net covers a crashed/killed UI.
func TestShutdownMethodRequestsExit(t *testing.T) {
	d := testDaemon(t)
	d.shutdownCh = make(chan struct{})
	if _, err := d.hShutdown(nil); err != nil {
		t.Fatal(err)
	}
	select {
	case <-d.shutdownCh:
	case <-time.After(2 * time.Second):
		t.Fatal("daemon.shutdown did not request exit")
	}
}

func TestLastClientSafetyNet(t *testing.T) {
	old := lastClientGrace
	lastClientGrace = 50 * time.Millisecond
	defer func() { lastClientGrace = old }()

	d := testDaemon(t)
	d.shutdownCh = make(chan struct{})
	d.onClientsChanged(1) // UI attaches
	d.onClientsChanged(0) // UI quits/crashes
	select {
	case <-d.shutdownCh:
	case <-time.After(2 * time.Second):
		t.Fatal("daemon did not shut down after the last client left")
	}
}

func TestNoClientDaemonStaysUp(t *testing.T) {
	old := lastClientGrace
	lastClientGrace = 30 * time.Millisecond
	defer func() { lastClientGrace = old }()

	d := testDaemon(t)
	d.shutdownCh = make(chan struct{})
	d.onClientsChanged(0) // manual start: never had a client
	select {
	case <-d.shutdownCh:
		t.Fatal("a daemon that never had a client must not exit")
	case <-time.After(150 * time.Millisecond):
	}
}

// servers.test with no body (ipcprobe/simple clients) means
// "test everything", not a JSON decode error.
func TestTestServerEmptyBody(t *testing.T) {
	d := testDaemon(t)
	out, err := d.hTestServer(nil)
	if err != nil {
		t.Fatalf("empty-body servers.test: %v", err)
	}
	if m, ok := out.(map[string]bool); !ok || !m["started"] {
		t.Fatalf("empty-body servers.test = %#v, want started", out)
	}
}

// Disconnect is idempotent: calling it while already disconnected
// (failed-connect cleanup already reset the machine, double-click,
// racing UI actions) is a no-op success, not "not connected".
func TestDisconnectIdempotentWhenDisconnected(t *testing.T) {
	d := testDaemon(t)
	if err := d.Disconnect("test"); err != nil {
		t.Fatalf("disconnect while disconnected: %v", err)
	}
	if got := d.machine.State(); got != connection.StDisconnected {
		t.Fatalf("state after idempotent disconnect = %s, want disconnected", got)
	}
}

func TestDisconnectRetriesSurvivingCoreAfterWrapperExit(t *testing.T) {
	d := testDaemon(t)
	// A nonexistent helper guarantees no elevation or termination occurs.
	d.settings.HelperPath = filepath.Join(t.TempDir(), "no-such-helper")
	d.lastCorePid = os.Getpid()
	d.lastCorePidStart = platform.ProcessStartTime(d.lastCorePid)
	if d.lastCorePidStart == 0 {
		t.Skip("process creation time unavailable")
	}
	for _, state := range []connection.State{connection.StConnecting, connection.StError} {
		if err := d.machine.Transition(state, "wrapper exited"); err != nil {
			t.Fatal(err)
		}
	}
	if err := d.Disconnect("retry"); err == nil || d.machine.State() != connection.StError {
		t.Fatalf("must report surviving core, got %v in %s", err, d.machine.State())
	}
	if entries := d.log.Recent(1, logging.ERROR); len(entries) == 0 || !strings.Contains(entries[0].Message, "helper stop-core") {
		t.Fatalf("retry did not invoke helper: %v", entries)
	}
	// The same PID with a different birth time belongs to a new process.
	d.lastCorePidStart--
	d.log.Clear()
	if err := d.Disconnect("retry"); err != nil || d.machine.State() != connection.StDisconnected {
		t.Fatalf("reused PID blocked cleanup: %v", err)
	}
	if entries := d.log.Recent(1, logging.ERROR); len(entries) != 0 {
		t.Fatalf("attempted to stop a reused PID: %v", entries)
	}
}

// stats.get while connected but clash API refusing must return the
// stable connected shape, not an IPC error into the UI.
func TestGetStatsClashRefusedReturnsShape(t *testing.T) {
	d := testDaemon(t)
	for _, st := range []connection.State{
		connection.StSelecting, connection.StConnecting,
		connection.StStartingCore, connection.StInitializingTUN,
		connection.StApplyingRouting, connection.StConnected,
	} {
		if err := d.machine.Transition(st, "t"); err != nil {
			t.Fatal(err)
		}
	}
	d.tracker = stats.NewTracker(stats.New(1, ""))
	d.connectAt = time.Now()
	out, err := d.hGetStats(nil)
	if err != nil {
		t.Fatalf("stats.get error: %v", err)
	}
	m := out.(map[string]any)
	if m["connected"] != true {
		t.Fatalf("connected = %v, want true: %v", m["connected"], m)
	}
}
