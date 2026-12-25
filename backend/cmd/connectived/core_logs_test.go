package main

import (
	"fmt"
	"strings"
	"sync"
	"testing"
	"testing/synctest"
	"time"

	"connective/backend/internal/logging"
)

func TestCoreTrafficBurst(t *testing.T) {
	d := testDaemon(t)
	d.logFile = newDaemonLogFile(t.TempDir())
	d.wireLogSink()
	d.log.Info("session started")
	var wg sync.WaitGroup
	for i := range 4 {
		wg.Go(func() {
			for j := range 250 {
				d.logCoreLine(fmt.Sprintf("\x1b[31mERROR\x1b[0m[0123] [%d 100ms] dns: exchange failed for host-%d.example IN A: dial tcp 192.0.2.1:443: i/o timeout", i, j))
			}
		})
	}
	wg.Wait()
	d.logCoreLine("ERROR[0123] connection: open connection to example: i/o timeout")
	d.logCoreLine("ERROR[0123] dns: exchange failed: connection refused")
	d.logCoreLine("ERROR[0123] router: bad rule set")
	d.logCoreLine("FATAL[0000] starting TUN interface: set routes: add route 32: no route to host")
	d.flushCoreLogs()
	for _, entries := range [][]logging.Entry{d.log.Recent(0, logging.DEBUG), d.logFile.load()} {
		if len(entries) != 7 || entries[0].Message != "session started" || !strings.Contains(entries[6].Message, "999 additional DNS (i/o timeout)") {
			t.Fatalf("unexpected retained burst: %+v", entries)
		}
		for _, entry := range entries[1:6] {
			if entry.Level != logging.ERROR || strings.Contains(entry.Message, "\x1b") {
				t.Fatalf("unexpected event: %+v", entry)
			}
		}
	}
}

func TestCoreLogWindowAndClear(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		d := testDaemon(t)
		line := "ERROR[0000] connection: open connection to example: connection refused"
		d.logCoreLine(line)
		d.logCoreLine(line)
		time.Sleep(time.Minute)
		synctest.Wait()
		if got := d.log.Recent(0, logging.WARN); len(got) != 2 || !strings.Contains(got[1].Message, "1 additional") {
			t.Fatalf("expected a timed summary: %+v", got)
		}
		d.logCoreLine(line)
		d.logCoreLine(line)
		call(t, d, d.hClearLogs, nil)
		time.Sleep(2 * time.Minute)
		synctest.Wait()
		if len(d.log.Recent(0, logging.DEBUG)) != 0 {
			t.Fatal("cleared logs resurrected")
		}
		d.logCoreLine(line)
		d.stopCore()
		d.logCoreLine(line)
		d.flushCoreLogs()
		if len(d.log.Recent(0, logging.ERROR)) != 2 {
			t.Fatal("clear or restart suppressed a new session's first error")
		}
	})
}

func TestCoreShutdownNoise(t *testing.T) {
	d := testDaemon(t)
	d.coreLogs.stopping.Store(true)
	d.logCoreLine("ERROR[0099] connection: open connection to example: context canceled")
	d.logCoreLine("ERROR[0099] dns: exchange failed for example: operation was canceled")
	d.logCoreLine("FATAL[0099] cleanup: context canceled")
	d.logCoreLine("ERROR[0099] failed to restore routes")
	if got := d.log.Recent(0, logging.DEBUG); len(got) != 2 || !strings.Contains(got[0].Message, "FATAL") {
		t.Fatalf("unexpected shutdown diagnostics: %+v", got)
	}
}
