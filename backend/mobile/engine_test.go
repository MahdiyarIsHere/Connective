package mobile

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"connective/backend/internal/connection"
	"connective/backend/internal/subscriptions"
)

type fakeController struct {
	mu        sync.Mutex
	starts    int
	stops     int
	lastCfg   string
	protects  int
	vpnBinds  int
	bindErr   error
	startErr  error
	statsJSON string
}

func (f *fakeController) StartCore(configJSON string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.starts++
	f.lastCfg = configJSON
	return f.startErr
}

func (f *fakeController) StopCore() error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.stops++
	return nil
}

func (f *fakeController) ProtectFd(fd int32) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.protects++
	return nil
}

func (f *fakeController) BindVPNFd(fd int32) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.vpnBinds++
	return f.bindErr
}

func (f *fakeController) FetchStats() (string, error) {
	if f.statsJSON != "" {
		return f.statsJSON, nil
	}
	return `{"up":0,"down":0,"upTotal":0,"downTotal":0}`, nil
}

func openTestEngine(t *testing.T, c *fakeController) *Engine {
	t.Helper()
	e, err := Open(t.TempDir(), c)
	if err != nil {
		t.Fatal(err)
	}
	return e
}

// addServer adds one server by share link and returns its id (manual
// selection is the only selection: tests must name the server).
func addServer(t *testing.T, e *Engine, link string) string {
	t.Helper()
	raw, err := e.Handle("servers.add", `{"link":`+quote(link)+`}`)
	if err != nil {
		t.Fatal(err)
	}
	var added map[string]any
	if err := json.Unmarshal([]byte(raw), &added); err != nil {
		t.Fatal(err)
	}
	id, _ := added["id"].(string)
	if id == "" {
		t.Fatalf("server add returned no id: %s", raw)
	}
	return id
}

func pointProbeAt(t *testing.T, e *Engine, url string) {
	t.Helper()
	raw, err := e.Handle("settings.get", "")
	if err != nil {
		t.Fatal(err)
	}
	var st map[string]any
	if err := json.Unmarshal([]byte(raw), &st); err != nil {
		t.Fatal(err)
	}
	st["connectionTestUrl"] = url
	e.mu.Lock()
	e.probeOverride = []string{url}
	e.mu.Unlock()
	buf, _ := json.Marshal(st)
	if _, err := e.Handle("settings.update", string(buf)); err != nil {
		t.Fatal(err)
	}
}

// Hold the first request open to reproduce network changes and user
// disconnects while the engine owns connMu during initial verification.
func startVerifying(t *testing.T) (*Engine, *fakeController, <-chan error) {
	t.Helper()
	started := make(chan struct{})
	var first atomic.Bool
	probe := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if first.CompareAndSwap(false, true) {
			close(started)
			<-r.Context().Done()
			return
		}
		w.WriteHeader(http.StatusNoContent)
	}))
	t.Cleanup(probe.Close)
	c := &fakeController{}
	e := openTestEngine(t, c)
	t.Cleanup(func() { _, _ = e.Disconnect() })
	pointProbeAt(t, e, probe.URL)
	id := addServer(t, e, "vless://11111111-1111-4111-8111-111111111111@127.0.0.1:1?security=none#local")
	done := make(chan error, 1)
	go func() {
		_, err := e.Connect(id)
		done <- err
	}()
	select {
	case <-started:
	case err := <-done:
		t.Fatalf("connect returned before reaching verification: %v", err)
	case <-time.After(3 * time.Second):
		t.Fatal("verification never started")
	}
	return e, c, done
}

func TestPerAppSettingsReopen(t *testing.T) {
	dir := t.TempDir()
	e, err := Open(dir, &fakeController{})
	if err != nil {
		t.Fatal(err)
	}
	id := addServer(t, e, "trojan://pw@server.example:443")
	if _, err := e.Handle("settings.update", `{"perAppServers":true,"appRoutes":[{"app":"org.example.MyApp","serverId":`+quote(id)+`}]}`); err != nil {
		t.Fatal(err)
	}
	if _, err := e.Handle("settings.update", `{"appRoutes":[{"app":"org.example.Other","serverId":"missing"}]}`); err == nil {
		t.Fatal("accepted missing server")
	}
	if _, err := e.Handle("settings.update", `{"autoConnect":true}`); err != nil {
		t.Fatal(err)
	}
	reopened, err := Open(dir, &fakeController{})
	if err != nil {
		t.Fatal(err)
	}
	st := reopened.settings
	if !st.PerAppServers || !st.AutoConnect || len(st.AppRoutes) != 1 || st.AppRoutes[0].App != "org.example.MyApp" || st.AppRoutes[0].ServerID != id {
		t.Fatal("lost package or assignment on restart")
	}
}

func TestSwitchAfterInterruptedVerification(t *testing.T) {
	e, c, done := startVerifying(t)
	other := addServer(t, e, "trojan://pw@127.0.0.1:444#other")
	if _, err := e.Handle("servers.select", `{"serverId":`+quote(other)+`}`); err != nil {
		t.Fatal(err)
	}
	if e.machine.ServerID() == other || e.sel.ServerID != other {
		t.Fatal("selection moved the in-flight session")
	}
	if _, err := e.Disconnect(); err != nil {
		t.Fatal(err)
	}
	if !errors.Is(<-done, context.Canceled) {
		t.Fatal("old verification was not canceled")
	}
	if _, err := e.Connect(""); err != nil {
		t.Fatal(err)
	}
	var cfg struct {
		Outbounds []struct {
			Port int `json:"server_port"`
		} `json:"outbounds"`
	}
	if err := json.Unmarshal([]byte(c.lastCfg), &cfg); err != nil {
		t.Fatal(err)
	}
	if e.State() != "connected" || e.machine.ServerID() != other || c.starts != 2 || len(cfg.Outbounds) == 0 || cfg.Outbounds[0].Port != 444 {
		t.Fatalf("wrong core after switch: state=%s starts=%d", e.State(), c.starts)
	}
}

func TestCancelPendingInterruptsVerification(t *testing.T) {
	e, _, done := startVerifying(t)
	if _, err := e.Handle("connection.cancelPending", "{}"); err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-done:
		if !errors.Is(err, context.Canceled) {
			t.Fatalf("connect returned %v", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("cancel waited for HTTP timeout")
	}
	if _, err := e.Disconnect(); err != nil || e.State() != "disconnected" || e.tunEstablished {
		t.Fatalf("disconnect: %v, state=%s tun=%v", err, e.State(), e.tunEstablished)
	}
}

func TestLossDuringVerificationWaitsForReplacement(t *testing.T) {
	e, c, done := startVerifying(t)
	id := e.machine.ServerID()
	e.OnNetworkChanged(false)
	select {
	case err := <-done:
		if err != nil || e.State() != "reconnecting" || !e.tunEstablished || c.stops != 0 {
			t.Fatalf("lost tunnel while offline: err=%v state=%s stops=%d", err, e.State(), c.stops)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("network loss failed to interrupt verification")
	}
	recovered := make(chan struct{}, 1)
	e.machine.Subscribe(func(ev connection.Event) {
		if ev.To == connection.StConnected {
			recovered <- struct{}{}
		}
	})
	e.OnNetworkChanged(true)
	e.OnNetworkChanged(false)
	e.OnNetworkChanged(true)
	select {
	case <-recovered:
	case <-time.After(3 * time.Second):
		t.Fatalf("handover stuck in %q", e.State())
	}
	// A separate StopCore would drop Android's default VPN routes before
	// the replacement can take over, exposing apps during the handover.
	if c.starts != 2 || c.stops != 0 || e.machine.ServerID() != id {
		t.Fatalf("handover starts=%d stops=%d server=%s", c.starts, c.stops, e.machine.ServerID())
	}
	e.OnNetworkChanged(false)
	e.OnNetworkChanged(true)
	if _, err := e.Disconnect(); err != nil {
		t.Fatal(err)
	}
	e.OnNetworkChanged(true)
	if e.State() != "disconnected" || c.starts != 2 || c.stops != 1 || e.session.Err() == nil {
		t.Fatalf("disconnect did not retire pending handover: %s", e.State())
	}
}

func TestReconnectOnDropKeepsTunThroughFailedReload(t *testing.T) {
	probe := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	}))
	defer probe.Close()
	c := &fakeController{}
	e := openTestEngine(t, c)
	defer e.Disconnect()
	pointProbeAt(t, e, probe.URL)
	if _, err := e.updateSettings(`{"killSwitch":true}`); err != nil {
		t.Fatal(err)
	}
	id := addServer(t, e, "vless://11111111-1111-4111-8111-111111111111@127.0.0.1:1?security=none#local")
	if _, err := e.Connect(id); err != nil {
		t.Fatal(err)
	}
	c.startErr = errors.New("link unavailable")
	if !e.applyHealthFailures(e.session, 3) {
		t.Fatal("old health loop still owns session")
	}
	deadline := time.Now().Add(3 * time.Second)
	for {
		e.connMu.Lock()
		attempted := c.starts == 2
		e.connMu.Unlock()
		if attempted {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("health failure did not trigger reload")
		}
		time.Sleep(10 * time.Millisecond)
	}
	if e.State() != "reconnecting" || c.stops != 0 || !e.tunEstablished || e.activeCfg == "" {
		t.Fatalf("lost VPN after failed reload: state=%s stops=%d", e.State(), c.stops)
	}
	c.startErr = nil
	recovered := make(chan struct{}, 1)
	e.machine.Subscribe(func(ev connection.Event) {
		if ev.To == connection.StConnected {
			recovered <- struct{}{}
		}
	})
	// A new link supersedes the delayed retry immediately.
	e.OnNetworkChanged(true)
	select {
	case <-recovered:
	case <-time.After(3 * time.Second):
		t.Fatal("replacement link did not recover")
	}
	if c.starts != 3 || c.stops != 0 || e.machine.ServerID() != id {
		t.Fatalf("unexpected recovery: starts=%d stops=%d server=%s", c.starts, c.stops, e.machine.ServerID())
	}
}

func TestMobileManualImport(t *testing.T) {
	e := openTestEngine(t, &fakeController{})
	e.PollEvents()
	const text = "trojan://first@example.com:443#First\ntrojan://second@example.com:443#Second\nss://"
	for _, added := range []int{2, 0} {
		raw, err := e.Handle("servers.import", `{"text":`+quote(text)+`}`)
		var result map[string]int
		if err != nil || json.Unmarshal([]byte(raw), &result) != nil || result["added"] != added || result["invalid"] != 1 || result["duplicates"] != 2-added {
			t.Fatalf("unexpected result: %s, %v", raw, err)
		}
		if len(e.serverList) != 2 || e.sel.ServerID != "" || strings.Count(e.PollEvents(), "event.servers") != added/2 {
			t.Fatal("expected one event per changed batch and no automatic selection")
		}
	}
}

func TestMobileSubscriptionSockets(t *testing.T) {
	const link = "vless://11111111-1111-4111-8111-111111111111@127.0.0.1:1?security=none#local"
	var fetches atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/feed" {
			w.WriteHeader(http.StatusNoContent)
			return
		}
		fetches.Add(1)
		_, _ = w.Write([]byte(link))
	}))
	defer server.Close()
	c := &fakeController{}
	e := openTestEngine(t, c)
	defer e.Disconnect()
	e.subs = []*subscriptions.Subscription{{ID: "s", Name: "feed", URL: server.URL + "/feed", Enabled: true}}
	pointProbeAt(t, e, server.URL)
	if _, err := e.updateSettings(`{"subRoute":"vpn"}`); err != nil {
		t.Fatal(err)
	}
	if _, err := e.updateSubs("s"); err == nil || fetches.Load() != 0 {
		t.Fatal("disconnected VPN-only request")
	}
	id := addServer(t, e, link)
	if _, err := e.Connect(id); err != nil {
		t.Fatal(err)
	}
	if _, err := e.updateSubs("s"); err != nil || c.vpnBinds != 1 || fetches.Load() != 1 {
		t.Fatalf("VPN bind: %v", err)
	}
	c.bindErr = errors.New("VPN disappeared")
	if _, err := e.updateSubs("s"); err == nil || fetches.Load() != 1 {
		t.Fatal("VPN bind failure fell back to direct")
	}
	if _, err := e.updateSettings(`{"subRoute":"direct"}`); err != nil {
		t.Fatal(err)
	}
	before := c.protects
	if _, err := e.updateSubs("s"); err != nil || c.protects != before+1 || fetches.Load() != 2 {
		t.Fatalf("direct refresh: %v", err)
	}
	if !e.applyHealthFailures(e.session, 3) {
		t.Fatal("missing drop")
	}
	if _, err := e.updateSubs("s"); err != nil || c.protects != before+1 || fetches.Load() != 3 {
		t.Fatalf("direct after drop: %v", err)
	}
}

func TestInterruptVPNRefresh(t *testing.T) {
	started := make(chan struct{}, 2)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/feed" {
			started <- struct{}{}
			<-r.Context().Done()
			return
		}
		w.WriteHeader(http.StatusNoContent)
	}))
	defer server.Close()
	e := openTestEngine(t, &fakeController{})
	defer e.Disconnect()
	e.subs = []*subscriptions.Subscription{{ID: "s", URL: server.URL + "/feed", Enabled: true}}
	pointProbeAt(t, e, server.URL)
	if _, err := e.updateSettings(`{"subRoute":"vpn"}`); err != nil {
		t.Fatal(err)
	}
	id := addServer(t, e, "trojan://test@127.0.0.1:443#selected")
	if _, err := e.Connect(id); err != nil {
		t.Fatal(err)
	}
	for _, handover := range []bool{false, true} {
		done := make(chan error, 1)
		go func() { _, err := e.updateSubs("s"); done <- err }()
		select {
		case <-started:
		case <-time.After(2 * time.Second):
			t.Fatal("refresh never reached test server")
		}
		if handover {
			e.OnNetworkChanged(false)
		} else if _, err := e.Handle("connection.cancelPending", "{}"); err != nil {
			t.Fatal(err)
		}
		select {
		case err := <-done:
			if !errors.Is(err, context.Canceled) || e.session.Err() != nil || e.subs[0].LastError != "" {
				t.Fatalf("unexpected cancellation: %v", err)
			}
		case <-time.After(2 * time.Second):
			t.Fatal("refresh blocked after cancellation")
		}
	}
}

func TestConnectDisconnectLifecycle(t *testing.T) {
	// Local 204 probe: deterministic traffic verification without internet.
	probe := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	}))
	defer probe.Close()

	c := &fakeController{}
	e := openTestEngine(t, c)
	pointProbeAt(t, e, probe.URL)

	if got := e.State(); got != "disconnected" {
		t.Fatalf("fresh engine must be disconnected (no boot auto-connect), got %q", got)
	}

	// Closed-port endpoint: manual connect still attempts the chosen
	// server (the fake controller + local probe prove the lifecycle).
	link := "vless://11111111-1111-4111-8111-111111111111@127.0.0.1:1?security=none#local"
	raw, err := e.Handle("servers.add", `{"link":`+quote(link)+`}`)
	if err != nil {
		t.Fatal(err)
	}
	var added map[string]any
	_ = json.Unmarshal([]byte(raw), &added)
	id, _ := added["id"].(string)
	if id == "" {
		t.Fatalf("server add returned no id: %s", raw)
	}

	stateRaw, err := e.Handle("connection.connect", `{"serverId":`+quote(id)+`}`)
	if err != nil {
		t.Fatal(err)
	}
	var st map[string]any
	_ = json.Unmarshal([]byte(stateRaw), &st)
	if st["state"] != "connected" {
		t.Fatalf("want connected, got %v", st["state"])
	}
	if c.starts != 1 {
		t.Fatalf("want exactly one core start, got %d", c.starts)
	}
	// The config handed to libbox must be Android-shaped.
	for _, banned := range []string{"process_name", "connective0", "interface_name", "strict_route", "route_exclude_address"} {
		if strings.Contains(c.lastCfg, banned) {
			t.Fatalf("android config must not contain %q", banned)
		}
	}
	if !strings.Contains(c.lastCfg, `"auto_route": true`) {
		t.Fatal("android config must set auto_route so libbox reports routes to openTun")
	}
	// Event stream must show the real lifecycle, ending connected.
	events := e.PollEvents()
	if !strings.Contains(events, `"to":"connected"`) {
		t.Fatalf("event stream missing connected edge: %s", events)
	}

	// Stats come from the controller (clash API), not thin air.
	statsRaw, err := e.Handle("stats.get", "")
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(statsRaw, "durationMs") {
		t.Fatalf("stats.get missing duration: %s", statsRaw)
	}

	// A refresh must follow the VPN even when the session is already up.
	sub := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte("vless://11111111-1111-4111-8111-111111111111@192.0.2.1:443?security=none#refresh"))
	}))
	defer sub.Close()
	if _, err := e.addSub("refresh", sub.URL, "", 0, true); err != nil {
		t.Fatal(err)
	}
	if c.protects != 0 {
		t.Fatal("subscription refresh requested VPN bypass")
	}

	if _, err := e.Handle("connection.disconnect", ""); err != nil {
		t.Fatal(err)
	}
	if got := e.State(); got != "disconnected" {
		t.Fatalf("want disconnected, got %q", got)
	}
	if c.stops < 1 {
		t.Fatal("disconnect must stop the core")
	}
}

// TestStatsGetConcurrentWithHealthTick exercises the two writers/readers
// of the session counters: the 1 Hz UI poll and the background health
// loop. Run with -race; totals must also never go negative when the
// previous session's clash counters are reset.
func TestStatsGetConcurrentWithHealthTick(t *testing.T) {
	probe := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	}))
	defer probe.Close()

	c := &fakeController{statsJSON: `{"up":10,"down":20,"upTotal":100,"downTotal":200}`}
	e := openTestEngine(t, c)
	pointProbeAt(t, e, probe.URL)
	link := "vless://11111111-1111-4111-8111-111111111111@127.0.0.1:1?security=none#local"
	id := addServer(t, e, link)
	if _, err := e.Handle("connection.connect", `{"serverId":`+quote(id)+`}`); err != nil {
		t.Fatal(err)
	}
	defer func() { _, _ = e.Disconnect() }()

	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		for i := 0; i < 25; i++ {
			_ = e.statsGet()
		}
	}()
	go func() {
		defer wg.Done()
		for i := 0; i < 25; i++ {
			_ = e.healthTick(context.Background())
		}
	}()
	wg.Wait()

	var st struct {
		UpTotal   int64 `json:"upTotal"`
		DownTotal int64 `json:"downTotal"`
	}
	if err := json.Unmarshal([]byte(e.statsGet()), &st); err != nil {
		t.Fatal(err)
	}
	if st.UpTotal < 0 || st.DownTotal < 0 {
		t.Fatalf("session totals went negative: up=%d down=%d", st.UpTotal, st.DownTotal)
	}
}

func TestTrafficVerificationFailureIsNotConnected(t *testing.T) {
	// Probe endpoint that refuses connections: connect must fail loudly
	// instead of showing fake "Connected".
	c := &fakeController{}
	e := openTestEngine(t, c)
	pointProbeAt(t, e, "http://127.0.0.1:1/nope")

	link := "vless://11111111-1111-4111-8111-111111111111@127.0.0.1:1?security=none#local"
	id := addServer(t, e, link)
	if _, err := e.Handle("connection.connect", `{"serverId":`+quote(id)+`}`); err == nil {
		t.Fatal("connect with black-holed probe must fail")
	}
	if got := e.State(); got == "connected" {
		t.Fatal("must never report connected when no traffic flowed")
	}
}

func TestSettingsGuardrails(t *testing.T) {
	c := &fakeController{}
	e := openTestEngine(t, c)
	raw, err := e.Handle("settings.get", "")
	if err != nil {
		t.Fatal(err)
	}
	var st map[string]any
	_ = json.Unmarshal([]byte(raw), &st)
	st["autoConnect"] = true
	st["corePath"] = "/usr/bin/sing-box"
	st["helperPath"] = "/usr/bin/helper"
	st["splitMode"] = "bypass"
	st["splitApps"] = []string{"org.mozilla.firefox", "firefox"}
	buf, _ := json.Marshal(st)
	out, err := e.Handle("settings.update", string(buf))
	if err != nil {
		t.Fatal(err)
	}
	var back map[string]any
	_ = json.Unmarshal([]byte(out), &back)
	if back["autoConnect"] != true {
		t.Fatal("Android must retain the user's launch preference")
	}
	if back["corePath"] != "" || back["helperPath"] != "" {
		t.Fatal("Android must strip desktop core/helper paths")
	}
	gotApps, _ := back["splitApps"].([]any)
	if len(gotApps) != 1 || gotApps[0] != "org.mozilla.firefox" {
		t.Fatalf("desktop exe basenames must be dropped from split apps, got %v", gotApps)
	}
}

func TestRevokeAndLockdownHonesty(t *testing.T) {
	probe := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	}))
	defer probe.Close()
	c := &fakeController{}
	e := openTestEngine(t, c)
	pointProbeAt(t, e, probe.URL)
	link := "vless://11111111-1111-4111-8111-111111111111@127.0.0.1:1?security=none#local"
	id := addServer(t, e, link)
	if _, err := e.Handle("connection.connect", `{"serverId":`+quote(id)+`}`); err != nil {
		t.Fatal(err)
	}
	e.OnVpnRevoked()
	if got := e.State(); got != "connected" && got != "disconnected" {
		t.Fatalf("unexpected post-revoke state %q", got)
	}
	if got := e.State(); got != "disconnected" {
		t.Fatalf("revoke must leave disconnected, got %q", got)
	}
	raw, err := e.Handle("android.lockdown", "")
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(raw, "os-controlled") {
		t.Fatalf("lockdown must be honest about OS control: %s", raw)
	}
	if strings.Contains(raw, `"bypassAllowed":true`) {
		t.Fatalf("bypass must never be allowed: %s", raw)
	}
}

// Iran Direct mode round-trips through settings.update on Android
// and conflicts with the kill switch by name (shared settings rules).
func TestEngineIranDirectSettings(t *testing.T) {
	e := openTestEngine(t, &fakeController{})
	raw, err := e.Handle("settings.get", "")
	if err != nil {
		t.Fatal(err)
	}
	var st map[string]any
	if err := json.Unmarshal([]byte(raw), &st); err != nil {
		t.Fatal(err)
	}
	st["routingMode"] = "iran-direct"
	buf, _ := json.Marshal(st)
	out, err := e.Handle("settings.update", string(buf))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(out, `"routingMode":"iran-direct"`) {
		t.Fatalf("iran-direct must persist on Android: %s", out)
	}
	if err := json.Unmarshal([]byte(out), &st); err != nil {
		t.Fatal(err)
	}
	st["killSwitch"] = true
	buf, _ = json.Marshal(st)
	out, err = e.Handle("settings.update", string(buf))
	if err != nil || !strings.Contains(out, `"reconnectOnDrop":true`) || !strings.Contains(out, `"killSwitch":false`) || !strings.Contains(out, `"routingMode":"iran-direct"`) {
		t.Fatalf("legacy reconnect must be independent of Iran Direct: %s %v", out, err)
	}
}

func TestUnknownMethodIsError(t *testing.T) {
	e := openTestEngine(t, &fakeController{})
	if _, err := e.Handle("update.check", ""); err == nil {
		t.Fatal("desktop updater methods must not exist on Android")
	}
	if _, err := e.Handle("nope.nope", ""); err == nil {
		t.Fatal("unknown methods must error")
	}
}

func quote(s string) string {
	buf, _ := json.Marshal(s)
	return string(buf)
}

// Regression (manual-only): AUTO is rejected as 'auto' and with
// no selection, a manual connect renders and stays on the chosen
// server, and confirmed health failures end in error on that same
// server — no core start on any other server, no degraded state.
func TestAutoRejectedManualStaysAndHealthFailureDoesNotSwitch(t *testing.T) {
	probe := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	}))
	defer probe.Close()

	c := &fakeController{}
	e := openTestEngine(t, c)
	pointProbeAt(t, e, probe.URL)

	first := addServer(t, e, "vless://11111111-1111-4111-8111-111111111111@127.0.0.1:1?security=none#one")
	second := addServer(t, e, "vless://11111111-1111-4111-8111-111111111111@127.0.0.1:2?security=none#two")

	if _, err := e.Handle("servers.select", `{"serverId":"auto"}`); err == nil {
		t.Fatal("servers.select auto must be rejected (AUTO removed)")
	}
	if _, err := e.Handle("connection.connect", `{"serverId":"auto"}`); err == nil {
		t.Fatal("connection.connect auto must be rejected (AUTO removed)")
	}
	if _, err := e.Handle("connection.connect", `{}`); err == nil {
		t.Fatal("connect with no selection must fail, not pick a server")
	}
	if c.starts != 0 {
		t.Fatalf("no core may start for rejected connects, got %d starts", c.starts)
	}

	if _, err := e.Handle("servers.select", `{"serverId":`+quote(second)+`}`); err != nil {
		t.Fatal(err)
	}
	raw, err := e.Handle("connection.connect", `{}`)
	if err != nil {
		t.Fatal(err)
	}
	var st map[string]any
	_ = json.Unmarshal([]byte(raw), &st)
	if st["server"] != second {
		t.Fatalf("manual connect must stay on the chosen server %s, got %v", second, st["server"])
	}
	if c.starts != 1 {
		t.Fatalf("want exactly one core start, got %d", c.starts)
	}
	if !strings.Contains(c.lastCfg, `"server_port": 2`) || strings.Contains(c.lastCfg, `"server_port": 1`) {
		t.Fatalf("core config must contain only the chosen server (port 2):\n%s", c.lastCfg)
	}
	if strings.Contains(c.lastCfg, "urltest") || strings.Contains(c.lastCfg, "proxy-auto") {
		t.Fatalf("core config must have no auto group:\n%s", c.lastCfg)
	}
	_ = first

	if e.applyHealthFailures(e.session, 1) || e.applyHealthFailures(e.session, 2) {
		t.Fatal("sub-threshold health failures must keep probing the same server")
	}
	if e.State() != "connected" {
		t.Fatalf("transient health failures must not change state, got %q", e.State())
	}
	if !e.applyHealthFailures(e.session, 3) {
		t.Fatal("confirmed health failure must be terminal for the loop")
	}
	if e.State() != "error" {
		t.Fatalf("confirmed dead path must report error, got %q", e.State())
	}
	if c.starts != 1 {
		t.Fatalf("health failure must not start a core on another server, got %d starts", c.starts)
	}
	if e.activeID != "" {
		t.Fatalf("terminal health failure must clear the active session, got active %q", e.activeID)
	}
}
