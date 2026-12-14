package mobile

import (
	"context"
	"errors"
	"net"
	"testing"

	"connective/backend/internal/logging"
)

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
