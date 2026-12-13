//go:build !windows

package sysproxy

import (
	"context"
	"fmt"
	"strings"

	"connective/backend/internal/platform"
)

// GSettingsManager applies the system proxy via gsettings
// (org.gnome.system.proxy). This covers GNOME and gsettings-based
// desktops; other environments (raw KDE without gsettings, bare WMs)
// fail loudly from gsettings itself and the daemon logs it — the
// mixed inbound still serves manually-configured apps.
//
// Keys managed: mode + http/https/socks host+port (the mixed inbound
// speaks HTTP proxy and SOCKS5 on one port, so all three point at it).
// Pre-Apply values are snapshotted (in memory and, when StatePath is
// set, on disk for crash recovery) and restored exactly; keys with
// no previous value return to their schema defaults.
type GSettingsManager struct {
	runner    platform.Runner
	StatePath string
	prev      map[string]string
	// prevComplete: prev is the whole pending-restore set (see
	// snapshotFile.Complete); absent keys need no restore.
	prevComplete bool
	active       bool
}

const (
	gsSchemaProxy = "org.gnome.system.proxy"
	gsSchemaHTTP  = "org.gnome.system.proxy.http"
	gsSchemaHTTPS = "org.gnome.system.proxy.https"
	gsSchemaSOCKS = "org.gnome.system.proxy.socks"
)

type gsKey struct {
	schema, key, def string // def = gsettings-set form of the default
}

var gsKeys = []gsKey{
	{gsSchemaProxy, "mode", "'none'"},
	{gsSchemaHTTP, "host", "''"},
	{gsSchemaHTTP, "port", "0"},
	{gsSchemaHTTPS, "host", "''"},
	{gsSchemaHTTPS, "port", "0"},
	{gsSchemaSOCKS, "host", "''"},
	{gsSchemaSOCKS, "port", "0"},
}

func gsID(k gsKey) string { return k.schema + " " + k.key }

// NewGSettingsManager returns a Manager.
func NewGSettingsManager() *GSettingsManager {
	return &GSettingsManager{runner: platform.DefaultRunner, prev: map[string]string{}}
}

// NewManager returns the platform Manager.
func NewManager() Manager { return NewGSettingsManager() }

// NewManagerAt returns the platform Manager persisting its snapshot
// at statePath (crash recovery).
func NewManagerAt(statePath string) Manager {
	m := NewGSettingsManager()
	m.StatePath = statePath
	return m
}

func (m *GSettingsManager) run(args ...string) (string, error) {
	r := m.runner
	if r == nil {
		r = platform.DefaultRunner
	}
	return r.Run(context.Background(), "gsettings", args...)
}

func (m *GSettingsManager) get(k gsKey) (string, bool) {
	out, err := m.run("get", k.schema, k.key)
	if err != nil {
		return "", false
	}
	return strings.TrimSpace(out), true
}

func (m *GSettingsManager) set(k gsKey, value string) error {
	out, err := m.run("set", k.schema, k.key, value)
	_ = out
	if err != nil {
		return fmt.Errorf("sysproxy: gsettings set %s %s: %w", k.schema, k.key, err)
	}
	return nil
}

// Apply implements Manager.
func (m *GSettingsManager) Apply(c Config) error {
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
	// it holds the true originals, while the live gsettings values
	// are our own stranded applied values. Adopt it before reading
	// anything, or Restore would "restore" the applied values and
	// strand the proxy on disconnect.
	adopted := false
	if !wasActive && persisted {
		m.prev = persistedVals
		m.prevComplete = persistedComplete
		adopted = true
	}
	// Fill unseen keys from live values only for a fresh snapshot or
	// a complete pending-restore set (absent keys there were already
	// restored, so live == original). An incomplete legacy snapshot
	// must keep absent = default: live values may be our applied
	// ones, and recording them would strand the proxy.
	if (!adopted && (!hadPrev || m.prevComplete)) || (adopted && persistedComplete) {
		for _, k := range gsKeys {
			if _, seen := m.prev[gsID(k)]; seen {
				continue
			}
			if v, ok := m.get(k); ok {
				m.prev[gsID(k)] = v
			} else {
				// No readable previous value: the schema default
				// is what Restore must return this key to. Record
				// it explicitly so the snapshot is complete.
				m.prev[gsID(k)] = k.def
			}
		}
		m.prevComplete = true
	}
	// An adopted complete pending set was just expanded with the
	// live (already-restored) values of its absent keys, so the
	// file must be rewritten to match before we re-apply over them.
	if !persisted || (adopted && persistedComplete) {
		if err := saveSnapshot(m.StatePath, m.prev, m.prevComplete); err != nil {
			return fmt.Errorf("sysproxy: persist snapshot: %w", err)
		}
	}
	host := fmt.Sprintf("'%s'", c.Host)
	set := func(schema, key, value string) error {
		for _, k := range gsKeys {
			if k.schema == schema && k.key == key {
				return m.set(k, value)
			}
		}
		return fmt.Errorf("sysproxy: unknown key %s %s", schema, key)
	}
	steps := []struct {
		schema, key, value string
	}{
		{gsSchemaProxy, "mode", "'manual'"},
		{gsSchemaHTTP, "host", host},
		{gsSchemaHTTP, "port", fmt.Sprint(c.Port)},
		{gsSchemaHTTPS, "host", host},
		{gsSchemaHTTPS, "port", fmt.Sprint(c.Port)},
		{gsSchemaSOCKS, "host", host},
		{gsSchemaSOCKS, "port", fmt.Sprint(c.Port)},
	}
	applied := 0
	for _, s := range steps {
		if err := set(s.schema, s.key, s.value); err != nil {
			if applied == 0 && !wasActive && !hadPrev {
				// No backend at all (headless/CI, no gsettings
				// schema): nothing was changed by this Apply, so
				// no fresh snapshot may survive — Restore would
				// otherwise try to write defaults through the
				// same dead backend and fail disconnect cleanup.
				// A pre-existing persisted snapshot is NOT ours
				// to drop, though: it is crash recovery for a
				// session that really did change the proxy, so
				// keep the file and let Restore adopt it. An
				// already-active session likewise keeps its
				// snapshot (handled by wasActive above).
				m.prev = map[string]string{}
				m.prevComplete = false
				if !persisted {
					clearSnapshot(m.StatePath)
				}
			}
			return err
		}
		applied++
	}
	m.active = true
	return nil
}

// Restore implements Manager: writes back the snapshot (schema
// defaults for keys that had no previous value). Failed keys are
// retained for retry, mirroring the Windows manager.
func (m *GSettingsManager) Restore() error {
	if !m.active && len(m.prev) == 0 {
		if vals, complete, ok := loadSnapshotState(m.StatePath); ok {
			m.prev = vals
			m.prevComplete = complete
			m.active = true
		}
	}
	if !m.active && len(m.prev) == 0 {
		return nil
	}
	if m.prev == nil {
		m.prev = map[string]string{}
	}
	var firstErr error
	for _, k := range gsKeys {
		v, had := m.prev[gsID(k)]
		if !had {
			if m.prevComplete {
				continue // already restored / never pending
			}
			v = k.def
		}
		if err := m.set(k, v); err != nil {
			if firstErr == nil {
				firstErr = err
			}
			// Retain explicitly (incl. default resets) so the
			// trimmed snapshot below is the exact pending set.
			m.prev[gsID(k)] = v
			continue
		}
		delete(m.prev, gsID(k))
	}
	if firstErr != nil {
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
func (m *GSettingsManager) Active() (bool, error) { return m.active, nil }
