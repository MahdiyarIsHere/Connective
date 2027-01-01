//go:build linux

package configgen

import (
	"bufio"
	"bytes"
	"context"
	"crypto/tls"
	"encoding/pem"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"testing"
	"time"

	"connective/backend/internal/servers"
	"connective/backend/internal/stats"
)

// Run with CONNECTIVE_TEST_TUN=/absolute/path/to/sing-box. Always start a
// fresh network namespace before enabling auto_route, even on a dev host.
func TestLiveAppRoutes(t *testing.T) {
	bin := os.Getenv("CONNECTIVE_TEST_TUN")
	if bin == "" {
		t.Skip("requires Linux user namespaces, TUN, curl and sing-box")
	}
	ctx, cancel := context.WithTimeout(t.Context(), 20*time.Second)
	defer cancel()
	if os.Getpid() != 1 || os.Getenv("CONNECTIVE_TUN_CHILD") != "yes" {
		cmd := exec.CommandContext(ctx, "unshare", "-Urnm", "--mount-proc", "--pid", "--fork", os.Args[0], "-test.run=^TestLiveAppRoutes$", "-test.v")
		cmd.Env = append(os.Environ(), "CONNECTIVE_TUN_CHILD=yes")
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("isolated tunnel: %v\n%s", err, out)
		}
		return
	}
	if interfaces, err := net.Interfaces(); err != nil || len(interfaces) != 1 || interfaces[0].Name != "lo" {
		t.Fatal("expected an isolated loopback-only network")
	}
	for _, args := range [][]string{
		{"mount", "-t", "sysfs", "sysfs", "/sys"},
		{"ip", "link", "set", "lo", "up"},
		{"ip", "link", "add", "lab0", "type", "dummy"},
		{"ip", "addr", "add", "192.168.77.2/24", "dev", "lab0"},
		{"ip", "link", "set", "lab0", "up"},
		{"ip", "route", "add", "default", "dev", "lab0"},
	} {
		if out, err := exec.CommandContext(ctx, args[0], args[1:]...).CombinedOutput(); err != nil {
			t.Fatalf("%v: %v %s", args, err, out)
		}
	}
	dir := t.TempDir()
	cert := httptest.NewTLSServer(nil)
	defer cert.Close()
	ca := filepath.Join(dir, "test.pem")
	if err := os.WriteFile(ca, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: cert.Certificate().Raw}), 0600); err != nil {
		t.Fatal(err)
	}
	// Each VLESS endpoint terminates HTTPS locally and replies with its own ID.
	// Hold the curl response open until the process attribution is sampled.
	arrived, release := make(chan struct{}), make(chan struct{})
	relay := func(id string) *servers.Server {
		ln, err := net.Listen("tcp", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { ln.Close() })
		go func() {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			defer c.Close()
			c.SetDeadline(time.Now().Add(8 * time.Second))
			var header [26]byte
			if _, err := io.ReadFull(c, header[:]); err != nil || header[21] != 1 {
				return
			}
			c.Write([]byte{0, 0})
			conn := tls.Server(c, cert.TLS)
			defer conn.Close()
			req, err := http.ReadRequest(bufio.NewReader(conn))
			if err != nil {
				return
			}
			if req.URL.Path == "/assigned" {
				close(arrived)
				select {
				case <-release:
				case <-ctx.Done():
					return
				}
			}
			fmt.Fprintf(conn, "HTTP/1.1 200 OK\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s", len(id), id)
		}()
		return &servers.Server{ID: id, Protocol: servers.ProtocolVLESS, UUID: "11111111-1111-1111-1111-111111111111", Address: "127.0.0.1", Port: ln.Addr().(*net.TCPAddr).Port}
	}
	opts := DefaultOptions()
	opts.TunEnabled, opts.MixedPort, opts.ClashPort, opts.ClashSecret = true, 0, 16756, "lab"
	opts.AppRoutes = []AppRoute{{"curl", relay("assigned")}}
	raw, err := Generate(relay("default"), opts)
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(dir, "core.json")
	if err := os.WriteFile(path, raw, 0600); err != nil {
		t.Fatal(err)
	}
	core := exec.CommandContext(ctx, bin, "run", "-c", path)
	var logs bytes.Buffer
	core.Stdout, core.Stderr = &logs, &logs
	if err := core.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() {
		core.Process.Kill()
		core.Wait()
		if t.Failed() {
			t.Log(logs.String())
		}
	}()
	api := stats.New(opts.ClashPort, opts.ClashSecret)
	for i := 0; ; i++ {
		if _, err := api.Totals(ctx); err == nil {
			break
		}
		if i == 100 {
			t.Fatal("core did not start")
		}
		time.Sleep(30 * time.Millisecond)
	}
	const address = "198.51.100.12:443"
	client := cert.Client()
	client.Transport.(*http.Transport).DialContext = func(ctx context.Context, _, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, "tcp", address)
	}
	client.Timeout = 5 * time.Second
	resp, err := client.Get("https://example.com/default")
	if err != nil {
		t.Fatal(err)
	}
	body, err := io.ReadAll(resp.Body)
	resp.Body.Close()
	if err != nil || string(body) != "default" {
		t.Fatalf("unexpected default route: %q, %v", body, err)
	}
	curl := exec.CommandContext(ctx, "curl", "-q", "--noproxy", "*", "--cacert", ca, "--resolve", "example.com:443:198.51.100.12", "-fsS", "--max-time", "6", "https://example.com/assigned")
	var output bytes.Buffer
	curl.Stdout, curl.Stderr = &output, &output
	if err := curl.Start(); err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() { done <- curl.Wait() }()
	select {
	case err := <-done:
		t.Fatalf("curl did not reach the second relay: %s %v", output.String(), err)
	case <-arrived:
	}
	hosts, err := api.AppHosts(ctx, "curl", false)
	other, otherErr := api.AppHosts(ctx, "another-app", false)
	close(release)
	if otherErr != nil || len(other) != 0 {
		t.Errorf("unrelated app saw curl hosts: %v %v", other, otherErr)
	}
	if err != nil || !slices.Equal(hosts, []string{"example.com"}) {
		t.Errorf("live curl hosts: %v %v", hosts, err)
	}
	if err := <-done; err != nil || output.String() != "assigned" {
		t.Fatalf("curl: %q %v", output.String(), err)
	}
}
