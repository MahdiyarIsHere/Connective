//go:build windows

package tun

import (
	"fmt"
	"time"

	"connective/backend/internal/platform"
)

// WindowsManager verifies the wintun device owned by the core. Same
// division as Linux: sing-box creates and addresses the adapter
// (interface_name + auto_route in generated config); this manager
// ensures it appears, verifies absence on teardown, and never touches
// foreign adapters. Creation itself is the core's job — there is no
// supported user-space "create wintun adapter" command to shell out
// to; the driver instantiates on first open by our core process.
type WindowsManager struct {
	name  string
	index func(string) (uint32, error)
}

// NewWindowsManager returns a Manager for name (usually connective0).
func NewWindowsManager(name string) *WindowsManager {
	return &WindowsManager{name: name, index: platform.ActiveTunIndex}
}

// NewManager returns the platform Manager.
func NewManager(name string) Manager { return NewWindowsManager(name) }

// Name implements Manager.
func (m *WindowsManager) Name() string { return m.name }

// Up implements Manager: waits for the core-created adapter to appear
// (bounded), then verifies it is enabled. A missing adapter after the
// timeout is a startup failure, reported loudly.
func (m *WindowsManager) Up(Config) error {
	deadline := time.Now().Add(30 * time.Second)
	for {
		present, err := m.Exists()
		if err != nil {
			return err
		}
		if present {
			return nil
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("tun: interface %q did not appear (core failed to create it?)", m.name)
		}
		time.Sleep(500 * time.Millisecond)
	}
}

// Down verifies that the helper has removed or deactivated the adapter.
func (m *WindowsManager) Down() error {
	present, err := m.Exists()
	if err != nil {
		return err
	}
	if !present {
		return nil
	}
	return fmt.Errorf("tun: interface %q still present: stop the core and run tun-cleanup", m.name)
}

// Exists requires an enabled, operational adapter with the exact alias.
func (m *WindowsManager) Exists() (bool, error) {
	idx, err := m.index(m.name)
	return idx != 0, err
}
