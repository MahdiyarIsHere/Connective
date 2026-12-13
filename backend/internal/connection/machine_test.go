package connection

import (
	"testing"
)

func connectPath(t *testing.T, m *Machine) {
	t.Helper()
	for _, step := range []State{
		StSelecting, StConnecting, StStartingCore,
		StInitializingTUN, StApplyingRouting, StConnected,
	} {
		if err := m.Transition(step, "test"); err != nil {
			t.Fatalf("step %q: %v", step, err)
		}
	}
}

func TestHappyPath(t *testing.T) {
	m := NewMachine()
	if m.State() != StDisconnected {
		t.Fatalf("initial state = %q", m.State())
	}
	connectPath(t, m)
	if !m.Connected() {
		t.Errorf("should be connected")
	}
	if err := m.Transition(StDisconnecting, "user"); err != nil {
		t.Fatalf("disconnect: %v", err)
	}
	if err := m.Transition(StDisconnected, "done"); err != nil {
		t.Fatalf("disconnected: %v", err)
	}
	if m.Connected() {
		t.Errorf("should not be connected")
	}
}

func TestIllegalTransition(t *testing.T) {
	m := NewMachine()
	if err := m.Transition(StConnected, "skip"); err == nil {
		t.Errorf("expected illegal-transition error")
	}
	if m.State() != StDisconnected {
		t.Errorf("state must not change on illegal transition")
	}
}

// Regression: there is no degraded/switching-server state anymore. A
// health failure must land on Error on the same server, never on a
// state that keeps claiming "connected" while another server is hunted.
func TestNoDegradedOrSwitchingServerStates(t *testing.T) {
	m := NewMachine()
	connectPath(t, m)
	for _, bogus := range []State{"degraded", "switching-server"} {
		if err := m.Transition(bogus, "probe failed"); err == nil {
			t.Fatalf("transition to %q must be illegal", bogus)
		}
		if m.State() != StConnected {
			t.Fatalf("illegal transition to %q must not move the machine, got %q", bogus, m.State())
		}
	}
	if err := m.Transition(StError, "health probe failed"); err != nil {
		t.Fatalf("connected->error (dead path, same server) must be legal: %v", err)
	}
	if m.Connected() {
		t.Fatal("error state must not report Connected")
	}
}

func TestReset(t *testing.T) {
	m := NewMachine()
	m.Reset("idle")
	if m.State() != StDisconnected {
		t.Fatalf("reset from disconnected should stay put")
	}
	connectPath(t, m)
	var got []Event
	m.Subscribe(func(e Event) { got = append(got, e) })
	m.Reset("operator")
	if m.State() != StDisconnected {
		t.Fatalf("reset should force disconnected, got %q", m.State())
	}
	if len(got) != 1 || got[0].From != StConnected || got[0].Reason != "operator" {
		t.Fatalf("bad reset event: %+v", got)
	}
}

func TestEvents(t *testing.T) {
	m := NewMachine()
	var got []Event
	m.Subscribe(func(e Event) { got = append(got, e) })
	m.SetServer("srv1")
	if err := m.Transition(StSelecting, "auto"); err != nil {
		t.Fatal(err)
	}
	if len(got) != 1 || got[0].From != StDisconnected || got[0].To != StSelecting {
		t.Fatalf("bad events: %+v", got)
	}
	if got[0].Server != "srv1" {
		t.Errorf("event should carry server id")
	}
	if len(m.History()) != 1 {
		t.Errorf("history should have 1 entry")
	}
}
