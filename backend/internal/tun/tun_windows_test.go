//go:build windows

package tun

import (
	"errors"
	"testing"
)

func TestWindowsManagerVerifiesAdapterState(t *testing.T) {
	mgr := NewWindowsManager("隧道  1")
	var index uint32 = 23
	var lookupErr error
	mgr.index = func(name string) (uint32, error) {
		if name != "隧道  1" {
			t.Fatalf("wrong alias %q", name)
		}
		return index, lookupErr
	}
	if err := mgr.Up(Config{}); err != nil {
		t.Fatal(err)
	}
	if mgr.Down() == nil {
		t.Fatal("active adapter must fail teardown verification")
	}
	index = 0
	if err := mgr.Down(); err != nil {
		t.Fatal(err)
	}
	lookupErr = errors.New("adapter enumeration failed")
	if err := mgr.Down(); !errors.Is(err, lookupErr) {
		t.Fatalf("failed lookup must not verify teardown: %v", err)
	}
}
