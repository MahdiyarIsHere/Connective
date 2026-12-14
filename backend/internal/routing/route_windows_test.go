//go:build windows

package routing

import (
	"errors"
	"testing"

	"connective/backend/internal/platform"
)

func withRunner(t *testing.T) *platform.FakeRunner {
	t.Helper()
	old := runner
	t.Cleanup(func() { runner = old })
	fake := &platform.FakeRunner{}
	runner = fake
	return fake
}

// Regression: proxy-only mode (no TUN adapter present) must verify
// cleanly. The first Windows implementation resolved the TUN name
// unconditionally and failed every proxy-mode connect.
func TestVerifyProxyWithoutTunDevice(t *testing.T) {
	const absent = "Connective test missing adapter 9a78b4ef"
	if err := VerifyTUNDefault(absent, false); err != nil {
		t.Fatalf("proxy mode without TUN device must pass: %v", err)
	}
	if err := VerifyTUNDefault(absent, true); err == nil {
		t.Fatal("TUN mode without TUN device must fail")
	}
}

func TestVerifyNamedTUN(t *testing.T) {
	failure := errors.New("IP Helper unavailable")
	for _, tc := range []struct {
		name                string
		idx, egress         uint32
		lookupErr, routeErr error
		wantTUN, wantProxy  bool
	}{
		{"TUN selected", 9, 9, nil, nil, true, false},
		{"different adapter", 9, 7, nil, nil, false, true},
		{"absent or down", 0, 0, nil, failure, false, true},
		{"enumeration failed", 0, 0, failure, nil, false, false},
		{"no route", 9, 0, nil, failure, false, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			lookup := func(string) (uint32, error) { return tc.idx, tc.lookupErr }
			best := func() (uint32, error) { return tc.egress, tc.routeErr }
			for tun, want := range map[bool]bool{true: tc.wantTUN, false: tc.wantProxy} {
				err := verifyNamedTUN("隧道  東京", tun, lookup, best)
				if (err == nil) != want {
					t.Errorf("tun=%t, want success=%t, got %v", tun, want, err)
				}
			}
		})
	}
}

func TestWindowsDefaultAndEffectiveRoute(t *testing.T) {
	fake := withRunner(t)
	const split = "0.0.0.0 128.0.0.0 Enlace en red 172.19.0.1 1\r\n"
	fake.On("route print -4", split+"0.0.0.0 0.0.0.0 10.0.0.1 10.0.0.2 50\r\n"+
		"0.0.0.0 0.0.0.0 192.168.1.1 192.168.1.50 20\r\n", nil)
	iface, gw, err := DefaultRoute()
	if err != nil || iface != "192.168.1.50" || gw != "192.168.1.1" {
		t.Fatalf("wrong default route %s via %s: %v", iface, gw, err)
	}
	if err := VerifyTUNDefault("172.19.0.1", true); err != nil {
		t.Fatalf("split route must win for public probe: %v", err)
	}
	fake.On("route print -4", split, nil)
	if _, _, err := DefaultRoute(); err == nil {
		t.Fatal("a split route alone is not a default route")
	}
}
