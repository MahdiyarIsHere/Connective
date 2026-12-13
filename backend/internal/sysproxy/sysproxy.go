// Package sysproxy manages the OS-level system proxy settings
// (gsettings on Linux, registry on Windows). Applied on connect in
// proxy-only mode (TUN off), restored on disconnect. The pre-Apply
// values are persisted to a state file (StatePath) so a daemon crash
// or kill mid-session can still restore the user's original proxy
// settings at next boot instead of stranding them on a dead local
// proxy — the in-memory snapshot alone lost exactly that race.
package sysproxy

import (
	"encoding/json"
	"errors"
	"os"
)

// ErrNotImplemented is returned by backends this platform lacks.
var ErrNotImplemented = errors.New("sysproxy: no backend for this platform")

// Config is the desired system proxy state.
type Config struct {
	Enabled bool
	Host    string
	Port    int
	// Bypass are hosts that skip the proxy (LAN, loopback).
	Bypass []string
}

// Manager applies and restores system proxy settings.
type Manager interface {
	Apply(Config) error
	Restore() error
	Active() (bool, error)
}

// Stub is a placeholder Manager.
type Stub struct{ active bool }

// NewStub returns a Stub.
func NewStub() *Stub { return &Stub{} }

// Apply implements Manager.
func (s *Stub) Apply(Config) error { return ErrNotImplemented }

// Restore implements Manager.
func (s *Stub) Restore() error { return ErrNotImplemented }

// Active implements Manager.
func (s *Stub) Active() (bool, error) { return s.active, nil }

// --- persisted snapshot (crash recovery) ---

type snapshotFile struct {
	Values map[string]string `json:"values"`
	// Complete means Values is the whole pending set: a key absent
	// from Values needs no restore. Snapshots written before this
	// field existed (and a fresh Apply whose snapshot reads failed
	// for some keys) are incomplete — absent keys there mean "no
	// previous value", so Restore must reset them to defaults.
	// A partial Restore failure rewrites the snapshot Complete with
	// only the failed keys, so a retry can never reset a key it
	// already restored back to its default.
	Complete bool `json:"complete,omitempty"`
}

// saveSnapshot persists the pre-Apply values (0600; they are the
// user's proxy config, not secrets, but keep them owner-only like
// the rest of the daemon state).
func saveSnapshot(path string, values map[string]string, complete bool) error {
	if path == "" {
		return nil
	}
	raw, err := json.Marshal(snapshotFile{Values: values, Complete: complete})
	if err != nil {
		return err
	}
	return os.WriteFile(path, raw, 0o600)
}

func loadSnapshot(path string) (map[string]string, bool) {
	values, _, ok := loadSnapshotState(path)
	return values, ok
}

func loadSnapshotState(path string) (values map[string]string, complete bool, ok bool) {
	if path == "" {
		return nil, false, false
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, false, false
	}
	var f snapshotFile
	if err := json.Unmarshal(raw, &f); err != nil || len(f.Values) == 0 {
		return nil, false, false
	}
	return f.Values, f.Complete, true
}

func clearSnapshot(path string) {
	if path == "" {
		return
	}
	_ = os.Remove(path)
}
