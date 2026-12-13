//go:build windows

package sysproxy

import (
	"context"
	"fmt"
	"strings"

	"connective/backend/internal/platform"
)

// Windows system proxy lives in HKCU (per-user, no elevation needed):
// HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings
//
//	ProxyEnable (DWORD), ProxyServer, ProxyOverride.
//
// reg.exe is used over any registry library to stay stdlib-only.
// Values are snapshotted before Apply so Restore returns exactly.
const (
	regKey      = `HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings`
	valEnable   = "ProxyEnable"
	valServer   = "ProxyServer"
	valOverride = "ProxyOverride"
	// valMissing marks "value did not exist before Apply" inside a
	// complete snapshot, so Restore deletes it — and a retry after
	// a partial Restore does not delete values already restored.
	// The NUL byte cannot appear in reg.exe query output.
	valMissing = "\x00connective-missing"
)

// WindowsManager applies/restores the system proxy. Same interface as
// the desktop backends; used in proxy routing modes.
type WindowsManager struct {
	runner platform.Runner
	prev   map[string]string
	// prevComplete: prev is the whole pending-restore set (see
	// snapshotFile.Complete); absent values need no restore.
	prevComplete bool
	active       bool
	// StatePath, when set, persists the pre-Apply snapshot so a
	// crashed/killed daemon's proxy can still be restored at boot.
	StatePath string
}

// NewWindowsManager returns a Manager.
func NewWindowsManager() *WindowsManager {
	return &WindowsManager{runner: platform.DefaultRunner, prev: map[string]string{}}
}

// NewManager returns the platform Manager.
func NewManager() Manager { return NewWindowsManager() }

// NewManagerAt returns the platform Manager persisting its snapshot
// at statePath (crash recovery).
func NewManagerAt(statePath string) Manager {
	m := NewWindowsManager()
	m.StatePath = statePath
	return m
}

func (m *WindowsManager) run(args ...string) (string, error) {
	r := m.runner
	if r == nil {
		r = platform.DefaultRunner
	}
	return r.Run(context.Background(), "reg", args...)
}

func (m *WindowsManager) query(name string) (string, bool) {
	out, err := m.run("query", regKey, "/v", name)
	if err != nil {
		return "", false
	}
	// "    ProxyEnable    REG_DWORD    0x1"
	for _, line := range strings.Split(out, "\n") {
		f := strings.Fields(line)
		if len(f) >= 3 && strings.EqualFold(f[0], name) {
			return strings.Join(f[2:], " "), true
		}
	}
	return "", false
}

// Apply implements Manager: snapshots current values, then enables the
// proxy to host:port with LAN/loopback bypass preserved.
func (m *WindowsManager) Apply(c Config) error {
	if !c.Enabled {
		return m.Restore()
	}
	if m.prev == nil {
		m.prev = map[string]string{}
	}
	wasActive := m.active
	hadPrev := len(m.prev) > 0
	persistedVals, persistedComplete, persisted := loadSnapshotState(m.StatePath)
	// A persisted snapshot while inactive is crash recovery pending:
	// it holds the true originals, while the live registry values
	// are our own stranded applied values. Adopt it before reading
	// anything, or Restore would "restore" the applied values and
	// strand the proxy on disconnect.
	adopted := false
	if !wasActive && persisted {
		m.prev = persistedVals
		m.prevComplete = persistedComplete
		adopted = true
	}
	// Fill unseen values from the registry only for a fresh snapshot
	// or a complete pending-restore set (absent values there were
	// already restored, so live == original). An incomplete legacy
	// snapshot must keep absent = delete-on-restore: live values may
	// be our applied ones.
	if (!adopted && (!hadPrev || m.prevComplete)) || (adopted && persistedComplete) {
		for _, v := range []string{valEnable, valServer, valOverride} {
			if _, seen := m.prev[v]; seen {
				continue
			}
			if val, ok := m.query(v); ok {
				m.prev[v] = val
			} else {
				m.prev[v] = valMissing
			}
		}
		m.prevComplete = true
	}
	// Persist BEFORE touching the registry: a crash between the
	// first reg add and process exit must still be recoverable.
	// A previously persisted snapshot (crash recovery pending) is
	// kept as-is: it must keep representing the true originals.
	// An adopted complete pending set was just expanded with the
	// live (already-restored) values of its absent keys, so the
	// file must be rewritten to match before we re-apply over them.
	if !persisted || (adopted && persistedComplete) {
		if err := saveSnapshot(m.StatePath, m.prev, m.prevComplete); err != nil {
			return fmt.Errorf("sysproxy: persist snapshot: %w", err)
		}
	}
	bypass := "<local>"
	if len(c.Bypass) > 0 {
		bypass = "<local>;" + strings.Join(c.Bypass, ";")
	}
	server := fmt.Sprintf("%s:%d", c.Host, c.Port)
	steps := []struct {
		what string
		args []string
	}{
		{"set server", []string{"add", regKey, "/v", valServer, "/t", "REG_SZ", "/d", server, "/f"}},
		{"set bypass", []string{"add", regKey, "/v", valOverride, "/t", "REG_SZ", "/d", bypass, "/f"}},
		{"enable", []string{"add", regKey, "/v", valEnable, "/t", "REG_DWORD", "/d", "1", "/f"}},
	}
	applied := 0
	for _, s := range steps {
		if _, err := m.run(s.args...); err != nil {
			if applied == 0 && !wasActive && !hadPrev {
				// Dead backend, nothing changed by this Apply:
				// no fresh snapshot may survive, or Restore
				// would write/delete through the same dead
				// backend and fail disconnect cleanup. A
				// pre-existing persisted snapshot is crash
				// recovery for a session that really did
				// change the proxy — keep the file and let
				// Restore adopt it.
				m.prev = map[string]string{}
				m.prevComplete = false
				if !persisted {
					clearSnapshot(m.StatePath)
				}
			}
			return fmt.Errorf("sysproxy: %s: %w", s.what, err)
		}
		applied++
	}
	m.active = true
	return nil
}

// Restore implements Manager: writes back the snapshot (deleting keys
// we created when nothing was there before). A failed value restore
// RETAINS that key in the snapshot (memory + file) so a retry can
// finish it — the previous defer-clear discarded the snapshot on
// first error, making retry a silent no-op over a half-restored
// registry.
func (m *WindowsManager) Restore() error {
	// Crash recovery: adopt the persisted snapshot when this
	// process never applied (daemon restarted after a kill).
	if !m.active && len(m.prev) == 0 {
		if vals, complete, ok := loadSnapshotState(m.StatePath); ok {
			m.prev = vals
			m.prevComplete = complete
			m.active = true
		}
	}
	// Never-applied (or already restored): touching the registry
	// would DELETE the user's own proxy values (empty snapshot) or
	// resurrect a stale snapshot over changes made after our
	// restore. Both happened on disconnect-after-disconnect paths.
	if !m.active && len(m.prev) == 0 {
		return nil
	}
	if m.prev == nil {
		m.prev = map[string]string{}
	}
	var firstErr error
	for _, v := range []string{valEnable, valServer, valOverride} {
		prev, had := m.prev[v]
		if !had {
			if m.prevComplete {
				continue // already restored / never pending
			}
			prev = valMissing
		}
		if prev == valMissing {
			if _, err := m.run("delete", regKey, "/v", v, "/f"); err != nil {
				// Already gone is success; still present is a
				// real cleanup failure to retain for retry —
				// silently ignoring it claimed a clean
				// disconnect over a value we created.
				if _, exists := m.query(v); exists {
					if firstErr == nil {
						firstErr = fmt.Errorf("sysproxy: restore %s: %w", v, err)
					}
					m.prev[v] = valMissing
					continue
				}
			}
			delete(m.prev, v)
			continue
		}
		typ := "REG_SZ"
		if v == valEnable {
			typ = "REG_DWORD"
		}
		if _, err := m.run("add", regKey, "/v", v, "/t", typ, "/d", prev, "/f"); err != nil {
			if firstErr == nil {
				firstErr = fmt.Errorf("sysproxy: restore %s: %w", v, err)
			}
			continue // retain m.prev[v] for retry
		}
		delete(m.prev, v)
	}
	if firstErr != nil {
		// Still active-ish: remaining values unrestored. Persist
		// exactly that pending set (Complete) so a retry — in this
		// process or after a crash — never deletes/resets a value
		// this attempt already restored.
		m.active = len(m.prev) > 0
		m.prevComplete = true
		_ = saveSnapshot(m.StatePath, m.prev, true)
		return firstErr
	}
	m.active = false
	m.prev = map[string]string{}
	m.prevComplete = false
	clearSnapshot(m.StatePath)
	return nil
}

// Active implements Manager.
func (m *WindowsManager) Active() (bool, error) { return m.active, nil }
