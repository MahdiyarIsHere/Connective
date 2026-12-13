package mobile

import (
	"context"
	"fmt"
	"net"
	"net/netip"
	"strings"
	"testing"

	"connective/backend/internal/logging"
	"connective/backend/internal/servers"
)

// fakeLookup installs a deterministic resolver for the test:
// name -> IPs from table; unknown names NXDOMAIN. No real DNS.
func fakeLookup(t *testing.T, table map[string][]net.IP) {
	t.Helper()
	old := lookupIP
	lookupIP = func(ctx context.Context, network, host string) ([]net.IP, error) {
		if ips, ok := table[host]; ok {
			return ips, nil
		}
		return nil, fmt.Errorf("no such host: %s", host)
	}
	t.Cleanup(func() { lookupIP = old })
}

// Server pins: literal IPs need no pin (already dial-by-IP),
// unresolvable names get no pin (hostname fallback).
func TestServerIPPinsSkipLiteralsAndUnresolvable(t *testing.T) {
	fakeLookup(t, nil)
	log := logging.New(logging.DEBUG, 100)
	list := []*servers.Server{
		{Address: "203.0.113.7"},
		{Address: "2001:db8::1"},
		{Address: "nonexistent-host.invalid"},
		{Address: ""},
		nil,
	}
	pins := serverIPPins(list, log)
	if len(pins) != 0 {
		t.Errorf("want no pins for literals/unresolvable, got %v", pins)
	}
}

// Bare hostnames must never reach route_exclude_address: sing-box
// decodes it as []netip.Prefix and rejects names at config load
// (2026-10-02 on-device CONNECT FAILED with www.gov.ua). Loopback
// endpoints must never reach it either: Android's VpnService.Builder
// throws IllegalArgumentException("Bad address") for loopback
// prefixes, surfacing as "configure tun interface: Bad address"
// (2026-12-09 on-device).
func TestTunExcludeAddrsShapes(t *testing.T) {
	fakeLookup(t, map[string][]net.IP{
		"loopback.example": {net.ParseIP("127.0.0.1")},
	})
	log := logging.New(logging.DEBUG, 100)
	list := []*servers.Server{
		{Address: "203.0.113.7"},
		{Address: "2001:db8::1"},
		{Address: "127.0.0.1"},
		{Address: "127.5.0.9"},
		{Address: "::1"},
		{Address: "loopback.example"},
		{Address: "nonexistent-host.invalid"},
		{Address: ""},
		nil,
	}
	got := tunExcludeAddrs(list, log)
	joined := strings.Join(got, ",")
	if !strings.Contains(joined, "203.0.113.7/32") {
		t.Errorf("want v4 /32 exclusion, got %v", got)
	}
	if !strings.Contains(joined, "2001:db8::1/128") {
		t.Errorf("want v6 /128 exclusion, got %v", got)
	}
	for _, e := range got {
		if !strings.Contains(e, "/") {
			t.Errorf("bare non-prefix exclusion %q must never be emitted", e)
		}
		// Loopback endpoints must be dropped: Android's
		// VpnService.Builder rejects loopback routes with
		// IllegalArgumentException("Bad address"), aborting connect.
		if p, err := netip.ParsePrefix(e); err == nil && p.Addr().IsLoopback() {
			t.Errorf("loopback exclusion %q must never be emitted (Android Builder: Bad address)", e)
		}
		if strings.Contains(e, "nonexistent-host") {
			t.Errorf("unresolvable hostname must be skipped, got %v", got)
		}
	}
}

// The PRODUCTION path (buildConfig -> excludeAddrsAndPins, one
// parallel resolution pass): deduped /32+/128 exclusions, loopback
// resolutions dropped, pins prefer the first IPv4, literals unpinned,
// unresolvable skipped. Previously only the legacy sequential
// helpers were tested and this path had no coverage at all.
func TestExcludeAddrsAndPinsProductionPath(t *testing.T) {
	fakeLookup(t, map[string][]net.IP{
		"edge.example":   {net.ParseIP("2001:db8::5"), net.ParseIP("198.51.100.9")},
		"v6only.example": {net.ParseIP("2001:db8::6")},
		"wild.example":   {net.ParseIP("203.0.113.99"), net.ParseIP("127.0.0.1")},
	})
	log := logging.New(logging.DEBUG, 100)
	list := []*servers.Server{
		{Address: "edge.example"},
		{Address: "edge.example"}, // duplicate: deduped
		{Address: "v6only.example"},
		{Address: "wild.example"},
		{Address: "203.0.113.7"},
		{Address: "gone.example"},
		nil,
	}
	exclude, pins := excludeAddrsAndPins(context.Background(), list, log)
	joined := strings.Join(exclude, ",")
	for _, want := range []string{"198.51.100.9/32", "2001:db8::5/128", "2001:db8::6/128", "203.0.113.99/32", "203.0.113.7/32"} {
		if !strings.Contains(joined, want) {
			t.Errorf("want exclusion %s, got %v", want, exclude)
		}
	}
	for _, e := range exclude {
		if p, err := netip.ParsePrefix(e); err == nil && p.Addr().IsLoopback() {
			t.Errorf("loopback exclusion %q must be dropped (wildcard-DNS loopback)", e)
		}
		if strings.Count(joined, e) > 1 {
			t.Errorf("duplicate exclusion %q in %v", e, exclude)
		}
	}
	wantPins := map[string]string{
		"edge.example":   "198.51.100.9", // first IPv4 preferred over leading IPv6
		"v6only.example": "2001:db8::6",
		"wild.example":   "203.0.113.99",
	}
	if len(pins) != len(wantPins) {
		t.Fatalf("pins = %v, want %v", pins, wantPins)
	}
	for h, ip := range wantPins {
		if pins[h] != ip {
			t.Errorf("pin[%s] = %q, want %q", h, pins[h], ip)
		}
	}
	if _, ok := pins["203.0.113.7"]; ok {
		t.Error("literal IP must not be pinned")
	}
	if _, ok := pins["gone.example"]; ok {
		t.Error("unresolvable must not be pinned")
	}
}
