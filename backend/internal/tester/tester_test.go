package tester

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"connective/backend/internal/servers"
	"connective/backend/internal/settings"
)

func TestCellularOverrides(t *testing.T) {
	s := settings.Defaults()
	s.MobileTimeout, s.MobileWorkers, s.MobileDownloadMB = 800, 1, 5
	s.DownloadMB = 50
	c := (Request{Cellular: true}).effectiveSettings(s)
	w := (Request{}).effectiveSettings(s)
	if c.TestTimeoutMs != 800 || c.TestConcurrency != 1 || c.DownloadMB != 5 || w.DownloadMB != 50 || w.TestTimeoutMs != s.TestTimeoutMs || w.TestConcurrency != s.TestConcurrency {
		t.Fatal("network-specific options leaked")
	}
}

// This relay accepts TCP for every config but only answers a VLESS request
// with the correct UUID, destination and HTTP path. No Internet required.
func relay(t *testing.T, respond func(net.Conn, *http.Request)) *servers.Server {
	t.Helper()
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { l.Close() })
	go func() {
		for {
			c, err := l.Accept()
			if err != nil {
				return
			}
			go func() {
				defer c.Close()
				c.SetDeadline(time.Now().Add(4 * time.Second))
				var head [26]byte
				if _, err := io.ReadFull(c, head[:]); err != nil {
					return
				}
				if !bytes.Equal(head[1:17], bytes.Repeat([]byte{0x11}, 16)) || !bytes.Equal(head[17:], []byte{0, 1, 0, 80, 1, 198, 51, 100, 12}) {
					return
				}
				r := bufio.NewReader(c)
				req, err := http.ReadRequest(r)
				if err != nil {
					return
				}
				c.Write([]byte{0, 0})
				respond(c, req)
			}()
		}
	}()
	return &servers.Server{ID: "lab", Protocol: servers.ProtocolVLESS, UUID: "11111111-1111-1111-1111-111111111111", Address: "127.0.0.1", Port: l.Addr().(*net.TCPAddr).Port}
}

const target = "http://198.51.100.12/generate_204"

func TestRealDelayThroughConfig(t *testing.T) {
	var hits, protected atomic.Int32
	s := relay(t, func(c net.Conn, r *http.Request) {
		if r.URL.Path != "/generate_204" {
			return
		}
		if hits.Add(1) == 1 {
			fmt.Fprint(c, "HTTP/1.1 503 Busy\r\nConnection: close\r\n\r\n")
			return
		}
		fmt.Fprint(c, "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n")
	})
	bad := *s
	bad.UUID = "22222222-2222-2222-2222-222222222222"
	bad.ID = "wrong-config"
	st := settings.Defaults()
	st.ConnectionTestURL = target
	results := map[string]Result{}
	for r := range run(t.Context(), []*servers.Server{s, &bad}, Delay, st, func(_, _ string, _ syscall.RawConn) error { protected.Add(1); return nil }) {
		results[r.Server.ID] = r
		r.Apply(r.Server)
	}
	if len(results) != 2 || s.Health != servers.HealthHealthy || !s.RealDelay || s.LatencyMs < 0 || hits.Load() != 2 || protected.Load() < 4 || bad.Health != servers.HealthUnhealthy {
		t.Fatalf("results=%+v hits=%d protected=%d", results, hits.Load(), protected.Load())
	}
}

func TestDownloadIndependentOfDelay(t *testing.T) {
	s := relay(t, func(c net.Conn, r *http.Request) {
		if r.URL.Path != "/file" {
			return
		}
		fmt.Fprint(c, "HTTP/1.1 200 OK\r\nContent-Length: 131072\r\n\r\n")
		c.Write(make([]byte, 65536))
		time.Sleep(30 * time.Millisecond)
		c.Write(make([]byte, 65536))
	})
	s.LatencyMs, s.Health = 17, servers.HealthHealthy
	value, err := measure(t.Context(), s, Download, "http://198.51.100.12/file", time.Second, nil)
	if err != nil || value < 131072 || value > 5_000_000 {
		t.Fatalf("download=%d err=%v", value, err)
	}
	Result{Server: s, Mode: Download, Value: value}.Apply(s)
	if s.DownloadBps != value || s.LatencyMs != 17 {
		t.Fatal("download replaced delay")
	}
	Result{Server: s, Mode: Download, Value: -1, Err: io.EOF}.Apply(s)
	if s.DownloadBps != -1 || s.Health != servers.HealthHealthy {
		t.Fatal("failed download changed health")
	}
}

func TestPortalAndCancelledProbe(t *testing.T) {
	s := relay(t, func(c net.Conn, _ *http.Request) { fmt.Fprint(c, "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nlogin") })
	if _, err := measure(t.Context(), s, Delay, target, time.Second, nil); err == nil {
		t.Fatal("accepted portal")
	}
	started := make(chan struct{}, 2)
	s = relay(t, func(c net.Conn, _ *http.Request) { started <- struct{}{}; io.Copy(io.Discard, c) })
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	done := make(chan error, 1)
	go func() { _, err := measure(ctx, s, Delay, target, 10*time.Second, nil); done <- err }()
	select {
	case <-started:
		cancel()
	case <-time.After(time.Second):
		t.Fatal("no tunneled request")
	}
	select {
	case err := <-done:
		if !errors.Is(err, context.Canceled) {
			t.Fatal(err)
		}
	case <-time.After(time.Second):
		t.Fatal("cancel did not stop request")
	}
}

func TestCancelClosesPendingWebSocketUpgrade(t *testing.T) {
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	l.(*net.TCPListener).SetDeadline(time.Now().Add(2 * time.Second))
	s := &servers.Server{Protocol: servers.ProtocolVLESS, Transport: servers.TransportWS,
		UUID: "11111111-1111-1111-1111-111111111111", Address: "127.0.0.1", Port: l.Addr().(*net.TCPAddr).Port}
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	go measure(ctx, s, Delay, target, 10*time.Second, nil)
	c, err := l.Accept()
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	c.SetReadDeadline(time.Now().Add(2 * time.Second))
	r := bufio.NewReader(c)
	if _, err := http.ReadRequest(r); err != nil {
		t.Fatal(err)
	}
	cancel()
	if _, err := r.ReadByte(); !errors.Is(err, io.EOF) {
		t.Fatalf("cancel did not close the pending WebSocket upgrade: %v", err)
	}
}
