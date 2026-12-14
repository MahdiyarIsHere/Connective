//go:build windows

package sysproxy

import (
	"context"
	"errors"
	"fmt"
	"maps"
	"strconv"
	"strings"
	"unicode/utf8"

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

func regType(name string) string {
	if name == valEnable {
		return "REG_DWORD"
	}
	return "REG_SZ"
}

func (m *WindowsManager) query(name string) (string, error) {
	out, err := m.run("query", regKey, "/v", name)
	if err != nil {
		// reg.exe uses exit code 1 for both missing values and access
		// failures. On localized systems confirm absence via the parent.
		if strings.TrimSpace(out) == "ERROR: The system was unable to find the specified registry key or value." {
			return valMissing, nil
		}
		listing, listErr := m.run("query", regKey)
		header := `HKEY_CURRENT_USER` + strings.TrimPrefix(regKey, "HKCU")
		first, _, _ := strings.Cut(strings.TrimSpace(listing), "\n")
		if listErr != nil || !strings.EqualFold(strings.TrimSpace(first), header) {
			return "", err
		}
		out = listing
	}
	// reg.exe separates columns with four spaces. Preserve empty strings
	// and whitespace in the data itself (including leading spaces).
	for _, line := range strings.Split(out, "\n") {
		line = strings.TrimLeft(strings.TrimSuffix(line, "\r"), " \t")
		key, rest, _ := strings.Cut(line, " ")
		if !strings.EqualFold(key, name) {
			continue
		}
		typ := regType(name)
		rest = strings.TrimLeft(rest, " \t")
		if rest == typ && name != valEnable {
			return "", nil
		}
		data, ok := strings.CutPrefix(rest, typ+"    ")
		if !ok || !utf8.ValidString(data) {
			return "", fmt.Errorf("unexpected registry data for %s", name)
		}
		if name == valEnable {
			if _, err := strconv.ParseUint(data, 0, 32); err != nil {
				return "", err
			}
		}
		return data, nil
	}
	if err != nil { // successful parent query with no matching value
		return valMissing, nil
	}
	return "", fmt.Errorf("missing %s in successful query", name)
}

// pending returns a copy so a failed read or write during Apply cannot
// change the set of values that a subsequent Restore must touch.
func (m *WindowsManager) pending() (map[string]string, error) {
	var f snapshotFile
	if m.active || len(m.prev) != 0 {
		f = snapshotFile{Values: maps.Clone(m.prev), Complete: m.prevComplete}
	} else {
		var err error
		f, err = readSnapshot(m.StatePath)
		if err != nil {
			return nil, fmt.Errorf("sysproxy: read snapshot: %w", err)
		}
	}
	for key := range f.Values {
		switch key {
		case valEnable, valServer, valOverride:
		default:
			return nil, fmt.Errorf("sysproxy: unknown snapshot key %q", key)
		}
	}
	// Legacy snapshots omitted absent values, even when all three were
	// absent. Expand those entries before considering any live reads.
	if f.Values != nil && !f.Complete {
		for _, name := range []string{valEnable, valServer, valOverride} {
			if _, ok := f.Values[name]; !ok {
				f.Values[name] = valMissing
			}
		}
	}
	return f.Values, nil
}

func (m *WindowsManager) storePending(values map[string]string) error {
	m.prev, m.prevComplete = values, true
	if len(values) == 0 {
		return clearSnapshot(m.StatePath)
	}
	return saveSnapshot(m.StatePath, values, true)
}

// Apply implements Manager: snapshots current values, then enables the
// proxy to host:port with LAN/loopback bypass preserved.
func (m *WindowsManager) Apply(c Config) error {
	if !c.Enabled {
		return m.Restore()
	}
	prior, err := m.pending()
	if err != nil {
		return err
	}
	// Only read values that have no pending restore. Other live values
	// may be our own stranded settings from a previous session.
	next := make(map[string]string, 3)
	maps.Copy(next, prior)
	for _, name := range []string{valEnable, valServer, valOverride} {
		if _, ok := next[name]; ok {
			continue
		}
		val, err := m.query(name)
		if err != nil {
			return fmt.Errorf("sysproxy: snapshot %s: %w", name, err)
		}
		next[name] = val
	}
	// Persist the expanded set even on same-process reconnects.
	if err := saveSnapshot(m.StatePath, next, true); err != nil {
		return fmt.Errorf("sysproxy: persist snapshot: %w", err)
	}
	bypass := "<local>"
	if len(c.Bypass) > 0 {
		bypass = "<local>;" + strings.Join(c.Bypass, ";")
	}
	server := fmt.Sprintf("%s:%d", c.Host, c.Port)
	steps := []struct{ what, name, data string }{
		{"set server", valServer, server},
		{"set bypass", valOverride, bypass},
		{"enable", valEnable, "1"},
	}
	for i, s := range steps {
		if _, err := m.run("add", regKey, "/v", s.name, "/t", regType(s.name), "/d", s.data, "/f"); err != nil {
			// Keep earlier pending entries and the writes that succeeded.
			for _, skipped := range steps[i:] {
				if _, pending := prior[skipped.name]; !pending {
					delete(next, skipped.name)
				}
			}
			return fmt.Errorf("sysproxy: %s: %w", s.what, errors.Join(err, m.storePending(next)))
		}
	}
	m.prev, m.prevComplete = next, true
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
	prior, err := m.pending()
	if err != nil || prior == nil {
		return err
	}
	var firstErr error
	for _, v := range []string{valEnable, valServer, valOverride} {
		prev, had := prior[v]
		if !had {
			continue
		}
		if prev == valMissing {
			if _, err := m.run("delete", regKey, "/v", v, "/f"); err != nil {
				// Already gone is success; still present is a
				// real cleanup failure to retain for retry —
				// silently ignoring it claimed a clean
				// disconnect over a value we created.
				if value, queryErr := m.query(v); queryErr != nil || value != valMissing {
					if firstErr == nil {
						firstErr = fmt.Errorf("sysproxy: restore %s: %w", v, errors.Join(err, queryErr))
					}
					continue
				}
			}
			delete(prior, v)
			continue
		}
		if _, err := m.run("add", regKey, "/v", v, "/t", regType(v), "/d", prev, "/f"); err != nil {
			if firstErr == nil {
				firstErr = fmt.Errorf("sysproxy: restore %s: %w", v, err)
			}
			continue
		}
		delete(prior, v)
	}
	m.active = len(prior) > 0
	return errors.Join(firstErr, m.storePending(prior))
}

// Active implements Manager.
func (m *WindowsManager) Active() (bool, error) { return m.active, nil }
