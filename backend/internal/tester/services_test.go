package tester

import (
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"strings"
	"sync"
	"testing"
	"time"

	"connective/backend/internal/servers"
	"connective/backend/internal/settings"
)

func TestServiceEvidence(t *testing.T) {
	verified := &tls.ConnectionState{VerifiedChains: [][]*x509.Certificate{{{}}}}
	for _, tc := range []struct {
		status             int
		tls                *tls.ConnectionState
		body, marker, want string
	}{
		{200, verified, "API: ready", "Ready", "matched"},
		{200, nil, "ready", "ready", "response"},
		{200, &tls.ConnectionState{}, "ready", "ready", "response"},
		{200, verified, "login page", "", "response"},
		{200, verified, "<title>Just a moment...</title>ready", "ready", "challenge"},
		{200, verified, "unrelated", "ready", "mismatch"},
		{200, verified, strings.Repeat("a", 128<<10) + "ready", "ready", "mismatch"},
		{200, verified, "", "ready", "empty"},
		{302, verified, "ready", "ready", "http"},
		{403, verified, "ready", "ready", "http"},
	} {
		resp := &http.Response{StatusCode: tc.status, TLS: tc.tls, Body: io.NopCloser(strings.NewReader(tc.body))}
		if got := inspectResponse(resp, tc.marker); got.State != tc.want || got.Status != tc.status {
			t.Errorf("want %s/%d, got %+v", tc.want, tc.status, got)
		}
	}
}

func TestServiceEndpointValidation(t *testing.T) {
	for _, url := range []string{"http://localhost/", "http://127.0.0.1/", "https://192.168.1.1", "file:///tmp/file", "https://example.com/#fragment", "https://token@example.com/", "http://[::1]", "https://device.local"} {
		if validateChecks([]Check{{URL: url}}) == nil {
			t.Errorf("unexpectedly accepted %s", url)
		}
	}
	if validateChecks(nil) == nil || validateChecks(make([]Check, 9)) == nil || validateChecks([]Check{{URL: "https://example.org/test?a=1"}}) != nil {
		t.Fatal("wrong check bounds or URL handling")
	}
}

func TestServiceRunnerThroughProxy(t *testing.T) {
	s := relay(t, func(c net.Conn, req *http.Request) {
		if req.URL.Path == "/generate_204" && req.URL.Query().Get("test") == "private" {
			fmt.Fprint(c, "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nready")
		}
	})
	s.LatencyMs, s.Health, s.DownloadBps = 38, servers.HealthHealthy, 42
	list := []*servers.Server{s}
	var mu sync.Mutex
	var runner Runner
	var event []byte
	done := make(chan struct{})
	req := Request{RunID: "run", Mode: Services, Checks: []Check{{URL: target + "?test=private", Marker: "ready"}}}
	mu.Lock()
	err := runner.Start(&mu, req, &list, settings.Defaults(), nil, func(name string, value any) {
		switch name {
		case "event.service":
			event, _ = json.Marshal(value)
		case "event.testsDone":
			close(done)
		case "event.health":
			t.Error("service test emitted health")
		}
	}, func() { t.Error("service test persisted health") })
	mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	select {
	case <-done:
	case <-time.After(6 * time.Second):
		t.Fatal("no completion")
	}
	text := string(event)
	if !strings.Contains(text, `"state":"response"`) || !strings.Contains(text, `"runId":"run"`) || strings.Contains(text, "private") || strings.Contains(text, "ready") || s.LatencyMs != 38 || s.Health != servers.HealthHealthy || s.DownloadBps != 42 {
		t.Fatalf("bad event or affected measurements: %s", text)
	}
}

func TestRapidRetestAndDelayedCancel(t *testing.T) {
	s := relay(t, func(c net.Conn, _ *http.Request) {
		fmt.Fprint(c, "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nready")
	})
	list := []*servers.Server{s}
	var mu sync.Mutex
	var runner Runner
	done := make(chan struct{})
	results := 0
	emit := func(name string, value any) {
		switch name {
		case "event.service":
			m := value.(map[string]any)
			if m["runId"] != "last" || m["checks"].([]Observation)[0].State != "response" {
				t.Error("stale or failed result")
			}
			results++
		case "event.testsDone":
			if value.(map[string]string)["runId"] != "last" {
				t.Error("stale completion")
				return
			}
			close(done)
		case "event.health":
			t.Error("retired test changed health")
		}
	}
	// Keep the result lock for the entire burst to force old callbacks to
	// contend with the replacement. A delayed stop must not cancel the last run.
	mu.Lock()
	for i := 0; i <= 100; i++ {
		req := Request{Mode: []string{Delay, Download, Services}[i%3], RunID: fmt.Sprint(i), Checks: []Check{{URL: target}}}
		if i == 100 {
			req.RunID = "last"
			req.Mode = Services
		}
		if err := runner.Start(&mu, req, &list, settings.Defaults(), nil, emit, func() { t.Error("unexpected write") }); err != nil {
			mu.Unlock()
			t.Fatal(err)
		}
		if i < 100 {
			runner.CancelRun(req.RunID)
		}
	}
	runner.CancelRun("99")
	mu.Unlock()
	select {
	case <-done:
		if results != 1 {
			t.Fatalf("got %d results", results)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("replacement never finished")
	}
}

func TestEditServerDuringProbe(t *testing.T) {
	for _, mode := range []string{Delay, Download, Services} {
		t.Run(mode, func(t *testing.T) {
			s := relay(t, func(c net.Conn, _ *http.Request) {
				fmt.Fprint(c, "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n")
			})
			list := []*servers.Server{s}
			var mu sync.Mutex
			var runner Runner
			done := make(chan struct{})
			st := settings.Defaults()
			st.ConnectionTestURL, st.DownloadURL = target, target
			mu.Lock()
			err := runner.Start(&mu, Request{Mode: mode, Checks: []Check{{URL: target}}}, &list, st, nil, func(name string, _ any) {
				if name != "event.testsDone" {
					t.Errorf("stale result: %s", name)
					return
				}
				close(done)
			}, func() { t.Error("persisted obsolete probe") })
			s.Address = "changed.example"
			mu.Unlock()
			if err != nil {
				t.Fatal(err)
			}
			select {
			case <-done:
			case <-time.After(3 * time.Second):
				t.Fatal("probe didn't finish")
			}
		})
	}
}

func TestCancelServiceRun(t *testing.T) {
	started, done := make(chan struct{}, 1), make(chan struct{})
	s := relay(t, func(c net.Conn, _ *http.Request) { started <- struct{}{}; io.Copy(io.Discard, c) })
	list := []*servers.Server{s}
	var mu sync.Mutex
	var runner Runner
	mu.Lock()
	err := runner.Start(&mu, Request{Mode: Services, Checks: []Check{{URL: target}, {URL: target}}}, &list, settings.Defaults(), nil, func(name string, _ any) {
		switch name {
		case "event.testsDone":
			close(done)
		case "event.service", "event.health":
			t.Error("reported canceled check")
		}
	}, func() { t.Error("persisted canceled check") })
	mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	select {
	case <-started:
	case <-time.After(2 * time.Second):
		t.Fatal("no tunneled request")
	}
	mu.Lock()
	runner.Cancel()
	mu.Unlock()
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("cancel did not interrupt the request")
	}
}
