package main

import (
	"encoding/json"
	"strings"
	"testing"

	"connective/backend/internal/connection"
	"connective/backend/internal/persistence"
	"connective/backend/internal/servers"
)

// Regression: AUTO selection is removed, not hidden. "auto"/"" can
// never select a server or trigger best-server picking; with no
// manual selection, connect fails loudly and touches nothing.
func TestAutoSelectionRejected(t *testing.T) {
	d := testDaemon(t)
	call(t, d, d.hAddServer, map[string]string{"link": testVLESS})

	if err := callErr(t, d, d.hSelectServer, map[string]string{"serverId": "auto"}); err == nil {
		t.Fatal("select auto must be rejected")
	}
	if err := callErr(t, d, d.hSelectServer, map[string]string{"serverId": ""}); err == nil {
		t.Fatal("select empty must be rejected (no AUTO fallback)")
	}
	if err := callErr(t, d, d.hConnect, map[string]string{"serverId": "auto"}); err == nil ||
		!strings.Contains(err.Error(), "AUTO selection removed") {
		t.Fatalf("connect auto must be rejected by name, got %v", err)
	}
	if err := callErr(t, d, d.hConnect, map[string]string{}); err == nil ||
		!strings.Contains(err.Error(), "no server selected") {
		t.Fatalf("connect with no selection must fail, got %v", err)
	}
	if got := d.machine.State(); got != connection.StDisconnected {
		t.Fatalf("rejected connects must not move the machine, got %q", got)
	}
}

// The manual selection round-trips, state.get carries no "auto" key,
// and legacy persisted AUTO documents heal to "no selection" (or keep
// their manual id) instead of resurrecting best-server picking.
func TestManualSelectionAndLegacyAutoHeal(t *testing.T) {
	d := testDaemon(t)
	one := call(t, d, d.hAddServer, map[string]string{"link": testVLESS}).(*servers.Server)
	two := call(t, d, d.hAddServer, map[string]string{"link": "vless://11111111-2222-4333-8444-555555555555@10.0.0.2:8443?encryption=none#B"}).(*servers.Server)

	got := call(t, d, d.hSelectServer, map[string]string{"serverId": two.ID}).(selection)
	if got.ServerID != two.ID {
		t.Fatalf("select must persist the chosen server, got %+v", got)
	}
	state := call(t, d, d.hGetState, nil).(map[string]any)
	if _, hasAuto := state["auto"]; hasAuto {
		t.Fatal("state.get must not carry an auto flag (AUTO removed)")
	}
	if state["selectedServer"] != two.ID {
		t.Fatalf("selectedServer = %v, want %s", state["selectedServer"], two.ID)
	}

	// Legacy {"auto":true} (no serverId) heals to no selection.
	if err := d.store.Save(persistence.DocSelection, map[string]any{"auto": true}); err != nil {
		t.Fatal(err)
	}
	d.loadState()
	if d.sel.ServerID != "" {
		t.Fatalf("legacy AUTO must heal to no selection, got %q", d.sel.ServerID)
	}
	// Legacy {"auto":false,"serverId":one} keeps the manual choice.
	if err := d.store.Save(persistence.DocSelection, map[string]any{"auto": false, "serverId": one.ID}); err != nil {
		t.Fatal(err)
	}
	d.loadState()
	if d.sel.ServerID != one.ID {
		t.Fatalf("legacy manual selection must survive, got %q want %q", d.sel.ServerID, one.ID)
	}
}

// Regression: a confirmed-dead path ends in Error on the SAME server.
// The watchdog must not mark the chosen server unhealthy (that fed
// best-server re-picking), must not switch, and must not report any
// degraded/connected state over a dead core.
func TestHealthFailureDoesNotSwitchServer(t *testing.T) {
	d := testDaemon(t)
	d.serverList = []*servers.Server{
		{ID: "s1", Name: "One", Address: "10.0.0.1", Port: 443, Protocol: servers.ProtocolVLESS, UUID: "11111111-2222-4333-8444-555555555555"},
		{ID: "s2", Name: "Two", Address: "10.0.0.2", Port: 443, Protocol: servers.ProtocolVLESS, UUID: "11111111-2222-4333-8444-555555555555"},
	}
	d.machine.SetServer("s1")
	for _, step := range []connection.State{
		connection.StSelecting, connection.StConnecting, connection.StStartingCore,
		connection.StInitializingTUN, connection.StApplyingRouting, connection.StConnected,
	} {
		if err := d.machine.Transition(step, "test"); err != nil {
			t.Fatalf("step %q: %v", step, err)
		}
	}
	// No coreMgr: the core is dead by construction, so each tick is a
	// failure — exactly the fake-connected case.
	m := &monSet{cancel: func() {}}
	d.mons = m
	// The old session's second failure may arrive after a new connect.
	old := &monSet{failCount: 1}
	d.checkHealth(old, d.settingsSnapshot())
	if !d.machine.Connected() || !d.monActive(m) || m.failCount != 0 {
		t.Fatal("stale health result affected the new session")
	}
	d.checkHealth(m, d.settingsSnapshot())
	if got := d.machine.State(); got != connection.StConnected {
		t.Fatalf("one failed probe must not degrade/switch the session, got %q", got)
	}
	d.checkHealth(m, d.settingsSnapshot())
	if got := d.machine.State(); got != connection.StError {
		t.Fatalf("confirmed dead path must land in error, got %q", got)
	}
	if d.machine.Connected() {
		t.Fatal("dead core must never report Connected")
	}
	if got := d.machine.ServerID(); got != "s1" {
		t.Fatalf("session must stay attributed to the chosen server s1, got %q", got)
	}
	if d.serverList[0].Health == servers.HealthUnhealthy {
		t.Fatal("health watchdog must not mark the chosen server unhealthy to steer a pick")
	}
	if d.coreMgr != nil {
		t.Fatal("health watchdog must not start a core on another server")
	}
}

// The daemon renders exactly the chosen server: one proxy outbound,
// no urltest/selector group for the core to re-pick on a timer.
func TestRenderConfigIsSingleManualServer(t *testing.T) {
	d := testDaemon(t)
	chosen := &servers.Server{ID: "chosen", Name: "Chosen", Address: "10.0.0.9", Port: 8443, Protocol: servers.ProtocolVLESS, UUID: "11111111-2222-4333-8444-555555555555"}
	other := &servers.Server{ID: "other", Name: "Other", Address: "10.0.0.10", Port: 443, Protocol: servers.ProtocolVLESS, UUID: "11111111-2222-4333-8444-555555555555"}
	raw, _, err := d.renderConfig(t.Context(), chosen, d.settingsSnapshot())
	if err != nil {
		t.Fatal(err)
	}
	dump := string(raw)
	for _, banned := range []string{`"type": "urltest"`, `"type": "selector"`, "proxy-auto", other.Address} {
		if strings.Contains(dump, banned) {
			t.Fatalf("manual config must not contain %q:\n%s", banned, dump)
		}
	}
	if !strings.Contains(dump, chosen.Address) {
		t.Fatalf("manual config must contain the chosen server:\n%s", dump)
	}
	var cfg struct {
		Outbounds []struct {
			Tag string `json:"tag"`
		} `json:"outbounds"`
	}
	if err := json.Unmarshal(raw, &cfg); err != nil {
		t.Fatal(err)
	}
	if len(cfg.Outbounds) != 3 || cfg.Outbounds[0].Tag != "proxy" {
		t.Fatalf("want exactly [chosen proxy, direct, block], got %+v", cfg.Outbounds)
	}
}
