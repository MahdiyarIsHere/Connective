package main

import (
	"bufio"
	"encoding/json"
	"os"
	"path/filepath"
	"sync"

	"connective/backend/internal/logging"
)

// daemonLogFile persists the daemon's own INFO+ entries as JSON lines so
// the Logs view survives a daemon restart (update, crash) instead of
// resetting to a lone "connectived listening" line. DEBUG entries (the
// supervised core's routine output) are deliberately excluded: at tens
// of lines per second they would evict every meaningful event from both
// the ring and the file within a minute. Core WARN/ERROR lines are
// classified up by logCoreLine and therefore do persist.
//
// The file is user-owned 0600 and size-capped: past the cap the oldest
// bytes are dropped at a line boundary. All methods are goroutine-safe;
// the logger sink may be called from any goroutine.
type daemonLogFile struct {
	mu         sync.Mutex
	path       string
	writes     int
	memoryOnly bool
	small      bool
}

const (
	daemonLogMaxBytes   = 1 << 20 // rotate when the file grows past ~1 MiB
	daemonLogKeep       = 512 << 10
	daemonLogCheckEvery = 64 // appends between size checks
)

func newDaemonLogFile(dataDir string) *daemonLogFile {
	return &daemonLogFile{path: filepath.Join(dataDir, "daemon.log.jsonl")}
}

// appendEntry is a Logger sink: persist one entry (INFO+ only).
func (f *daemonLogFile) retention(mode string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.memoryOnly = mode == "session"
	f.small = mode == "small"
	if f.memoryOnly {
		_ = os.Remove(f.path)
		return
	}
	f.rotateLocked()
}

func (f *daemonLogFile) appendEntry(e logging.Entry) {
	if e.Level < logging.INFO {
		return
	}
	raw, err := json.Marshal(e)
	if err != nil {
		return
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.memoryOnly {
		return
	}
	fh, err := os.OpenFile(f.path, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
	if err != nil {
		return
	}
	_, _ = fh.Write(append(raw, '\n'))
	_ = fh.Close()
	f.writes++
	if f.writes%daemonLogCheckEvery == 0 {
		f.rotateLocked()
	}
}

// rotateLocked drops the oldest lines once the file passes the cap,
// keeping roughly the newest half. Caller holds f.mu.
func (f *daemonLogFile) rotateLocked() {
	fi, err := os.Stat(f.path)
	limit := daemonLogMaxBytes
	if f.small {
		limit = 128 << 10
	}
	if err != nil || fi.Size() <= int64(limit) {
		return
	}
	raw, err := os.ReadFile(f.path)
	if err != nil {
		return
	}
	keep := limit / 2
	if keep > len(raw) {
		keep = len(raw)
	}
	tail := raw[len(raw)-keep:]
	// Align to a line boundary so no partial JSON line survives.
	if i := indexByte(tail, '\n'); i >= 0 {
		tail = tail[i+1:]
	}
	tmp := f.path + ".tmp"
	if err := os.WriteFile(tmp, tail, 0o600); err != nil {
		return
	}
	_ = os.Rename(tmp, f.path)
}

// load returns the persisted entries in chronological order. Unparseable
// lines (e.g. a crash mid-append) are skipped, never fatal.
func (f *daemonLogFile) load() []logging.Entry {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.memoryOnly {
		return nil
	}
	fh, err := os.Open(f.path)
	if err != nil {
		return nil
	}
	defer fh.Close()
	var out []logging.Entry
	sc := bufio.NewScanner(fh)
	sc.Buffer(make([]byte, 64*1024), 1024*1024)
	for sc.Scan() {
		line := sc.Bytes()
		if len(line) == 0 {
			continue
		}
		var e logging.Entry
		if err := json.Unmarshal(line, &e); err == nil && e.Message != "" {
			out = append(out, e)
		}
	}
	return out
}

// clear truncates the persisted history (Logs → Clear). A cleared log
// must not resurrect on the next boot.
func (f *daemonLogFile) clear() {
	f.mu.Lock()
	defer f.mu.Unlock()
	_ = os.Remove(f.path)
}

func indexByte(b []byte, c byte) int {
	for i, x := range b {
		if x == c {
			return i
		}
	}
	return -1
}
