package mobile

import (
	"context"
	"errors"
	"net"
	"sync/atomic"
	"testing"
	"time"

	"connective/backend/internal/logging"
)

func TestAppServerPinBudget(t *testing.T) {
	var count atomic.Int32
	ready := make(chan struct{})
	lookup := func(ctx context.Context, _, host string) ([]net.IP, error) {
		if count.Add(1) == 2 {
			close(ready)
		}
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-ready:
			return []net.IP{net.ParseIP("192.0.2.1")}, nil
		}
	}
	ctx, cancel := context.WithTimeout(t.Context(), time.Second)
	defer cancel()
	pins := serverPins(ctx, []string{"a.test", "a.test", "b.test", "192.0.2.2"}, lookup, logging.New(logging.DEBUG, 100))
	if count.Load() != 2 || pins["a.test"] != "192.0.2.1" || pins["b.test"] != "192.0.2.1" {
		t.Fatalf("lookups=%d, pins=%v", count.Load(), pins)
	}
	cancel()
	if len(serverPins(ctx, []string{"a.test"}, lookup, nil)) != 0 || count.Load() != 2 {
		t.Fatal("lookup after cancel")
	}
}

func TestServerPin(t *testing.T) {
	log := logging.New(logging.DEBUG, 100)
	lookup := func(ctx context.Context, network, host string) ([]net.IP, error) {
		if _, ok := ctx.Deadline(); !ok {
			t.Fatal("missing lookup deadline")
		}
		switch host {
		case "edge.example":
			return []net.IP{net.ParseIP("2001:db8::5"), net.ParseIP("198.51.100.9")}, nil
		case "ipv6.example":
			return []net.IP{net.ParseIP("2001:db8::6")}, nil
		case "missing.example":
			return nil, errors.New("unavailable")
		default:
			t.Fatalf("unexpected DNS lookup for %q", host)
			return nil, nil
		}
	}
	for host, want := range map[string]string{
		"edge.example": "198.51.100.9", "ipv6.example": "2001:db8::6",
		"missing.example": "", "203.0.113.7": "", "2001:db8::1": "",
	} {
		if got := serverPin(context.Background(), host, lookup, log)[host]; got != want {
			t.Errorf("pin for %s = %q, want %q", host, got, want)
		}
	}
}
