package main

import (
	"bufio"
	"encoding/json"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"connective/backend/internal/ipc"
	"connective/backend/internal/logging"
)

func TestDaemonLogFileRoundTrip(t *testing.T) {
	f := newDaemonLogFile(t.TempDir())
	f.appendEntry(logging.Entry{Level: logging.DEBUG, Message: "core-noise"})
	f.appendEntry(logging.Entry{Level: logging.INFO, Message: "daemon started"})
	f.appendEntry(logging.Entry{Level: logging.ERROR, Message: "core: ERROR boom"})

	got := f.load()
	if len(got) != 2 {
		t.Fatalf("persisted %d entries, want 2 (DEBUG excluded): %+v", len(got), got)
	}
	if got[0].Message != "daemon started" || got[1].Message != "core: ERROR boom" {
		t.Fatalf("round trip wrong: %+v", got)
	}
	// Secrets must not sit world-readable on disk. (Windows reports
	// 0666-ish perms regardless of create mode, so this is POSIX-only.)
	if runtime.GOOS != "windows" {
		fi, err := os.Stat(f.path)
		if err != nil {
			t.Fatal(err)
		}
		if fi.Mode().Perm() != 0o600 {
			t.Fatalf("log file perm = %o, want 600", fi.Mode().Perm())
		}
	}
	// A crash mid-append leaves a partial last line: skipped, not fatal.
	fh, err := os.OpenFile(f.path, os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = fh.WriteString(`{"at":"2026-12-10T00:00:00Z","level":1,"mess`)
	_ = fh.Close()
	if got := f.load(); len(got) != 2 {
		t.Fatalf("corrupt tail must be skipped, got %d entries", len(got))
	}
	// Clear truncates history so it cannot resurrect next boot.
	f.clear()
	if got := f.load(); len(got) != 0 {
		t.Fatalf("after clear, load = %d entries, want 0", len(got))
	}
}

func TestLogSessionOnly(t *testing.T) {
	dir := t.TempDir()
	f := newDaemonLogFile(dir)
	e := logging.Entry{Level: logging.INFO, Message: "test"}
	f.appendEntry(e)
	f.retention("session")
	f.appendEntry(e)
	if len(newDaemonLogFile(dir).load()) != 0 {
		t.Fatal("session-only entries persisted")
	}
}

func TestCoreLineLevel(t *testing.T) {
	cases := map[string]logging.Level{
		"INFO[0001] inbound connection from 172.19.0.1": logging.DEBUG,
		"router: found process path: /usr/bin/adb":      logging.DEBUG,
		"WARN[0002] slow DNS":                           logging.WARN,
		"ERROR[0003] dial tcp: i/o timeout":             logging.ERROR,
		"FATAL[0004] config invalid":                    logging.ERROR,
		"\x1b[36mINFO\x1b[0m[0536] outbound connection": logging.DEBUG,
		"\x1b[31mERROR\x1b[0m[0536] handshake failed":   logging.ERROR,
	}
	for line, want := range cases {
		if got := coreLineLevel(line); got != want {
			t.Errorf("coreLineLevel(%q) = %v, want %v", line, got, want)
		}
	}
}

// The live sink must broadcast INFO+ as event.log to attached clients
// (this is what makes the Logs view update instead of freezing on its
// startup snapshot) and must not broadcast DEBUG core noise.
func TestWireLogSinkBroadcastsInfoNotDebug(t *testing.T) {
	d := testDaemon(t)
	d.logFile = newDaemonLogFile(t.TempDir())
	d.wireLogSink()

	sock := filepath.Join(t.TempDir(), "t.sock")
	l, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	go d.ipc.Serve(l)
	defer d.ipc.Close()

	conn, err := net.Dial("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	// Registration happens on the first valid frame (bare probes
	// must not register as clients): send a ping first.
	if _, err := conn.Write([]byte("{\"v\":\"1\",\"id\":\"x\",\"type\":\"ping\"}\n")); err != nil {
		t.Fatal(err)
	}
	// Let serveConn register the subscriber before logging.
	deadline := time.Now().Add(500 * time.Millisecond)
	for d.ipc.ClientCount() == 0 && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if d.ipc.ClientCount() == 0 {
		t.Fatal("client never registered as subscriber")
	}

	d.log.Debug("debug-core-noise")
	d.log.Info("live-marker-line")

	_ = conn.SetReadDeadline(time.Now().Add(3 * time.Second))
	r := bufio.NewReader(conn)
	var sawMarker, sawDebug bool
	for time.Now().Before(deadline.Add(3 * time.Second)) {
		line, err := r.ReadString('\n')
		if err != nil {
			break
		}
		if strings.Contains(line, "debug-core-noise") {
			sawDebug = true
		}
		if strings.Contains(line, "live-marker-line") {
			sawMarker = true
			// event.log frames carry the entry payload.
			var frame struct {
				Type    string          `json:"type"`
				Payload json.RawMessage `json:"payload"`
			}
			if err := json.Unmarshal([]byte(line), &frame); err == nil && frame.Type == ipc.EventLog {
				break
			}
		}
	}
	if !sawMarker {
		t.Fatal("INFO entry was not broadcast as event.log")
	}
	if sawDebug {
		t.Fatal("DEBUG entry must not be broadcast live")
	}
	// And the INFO line (only) landed in the persisted history.
	entries := d.logFile.load()
	if len(entries) != 1 || entries[0].Message != "live-marker-line" {
		t.Fatalf("persisted entries = %+v, want just the INFO line", entries)
	}
}
