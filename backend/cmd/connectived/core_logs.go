package main

import (
	"regexp"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"connective/backend/internal/logging"
)

var (
	coreColor       = regexp.MustCompile(`\x1b\[[0-9;]*m`)
	tunRouteFailure = regexp.MustCompile(`^FATAL\b.*starting TUN interface: set routes: add route [0-9]+: no route to host$`)
)

func stripCoreColor(line string) string {
	if strings.Contains(line, "\x1b[") {
		return coreColor.ReplaceAllString(line, "")
	}
	return line
}

// Group only known traffic errors. Neither request IDs nor destinations
// belong in the grouping key: a DNS outage can produce thousands of both.
func trafficError(line string) (string, string) {
	if !strings.HasPrefix(line, "ERROR") {
		return "", ""
	}
	var source string
	switch {
	case strings.Contains(line, "dns: exchange failed"), strings.Contains(line, "router: process DNS packet"):
		source = "DNS"
	case strings.Contains(line, "connection: open connection"), strings.Contains(line, "connection: listen packet connection"):
		source = "connection"
	default:
		return "", ""
	}
	for _, reason := range []string{
		"connection refused", "i/o timeout", "context deadline exceeded", "connection reset by peer",
		"context canceled", "operation was canceled", "use of closed network connection",
	} {
		if strings.HasSuffix(line, ": "+reason) {
			return source, reason
		}
	}
	return "", ""
}

// One full sample per traffic error class per minute reaches the ring,
// persistent file and live stream. Lifecycle and fatal errors bypass this.
type coreLogWindow struct {
	mu       sync.Mutex
	stopping atomic.Bool
	repeats  map[string]int
	timer    *time.Timer
}

func (w *coreLogWindow) reset() {
	if w.timer != nil {
		w.timer.Stop()
	}
	w.timer = nil
	w.repeats = nil
}

func (d *Daemon) flushCoreLogs() {
	w := &d.coreLogs
	w.mu.Lock()
	defer w.mu.Unlock()
	w.flush(d.log)
}

func (w *coreLogWindow) flush(log *logging.Logger) {
	for key, count := range w.repeats {
		if count > 0 {
			log.Warn("core: %d additional %s errors", count, key)
		}
	}
	w.reset()
}

func (d *Daemon) logCoreLine(line string) {
	line = stripCoreColor(line)
	w := &d.coreLogs
	if source, reason := trafficError(line); source != "" {
		if w.stopping.Load() && (reason == "context canceled" || reason == "operation was canceled" || reason == "use of closed network connection") {
			return
		}
		w.mu.Lock()
		defer w.mu.Unlock()
		if w.timer == nil {
			w.repeats = make(map[string]int)
			var timer *time.Timer
			timer = time.AfterFunc(time.Minute, func() {
				w.mu.Lock()
				defer w.mu.Unlock()
				if w.timer == timer { // a clear or core restart retires this window
					w.flush(d.log)
				}
			})
			w.timer = timer
		}
		key := source + " (" + reason + ")"
		if _, seen := w.repeats[key]; seen {
			w.repeats[key]++
			return
		}
		w.repeats[key] = 0
	}
	switch coreLineLevel(line) {
	case logging.ERROR:
		d.log.Error("core: %s", line)
	case logging.WARN:
		d.log.Warn("core: %s", line)
	default:
		d.log.Debug("core: %s", line)
	}
}
