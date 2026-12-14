//go:build linux

package main

import (
	"bytes"
	"context"
	"errors"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"connective/backend/internal/persistence"
)

func TestRememberSudoLifecycle(t *testing.T) {
	dir := t.TempDir()
	store, err := persistence.New(dir)
	if err != nil {
		t.Fatal(err)
	}
	const request = `{"password":" test value "}`
	var entry []byte
	var installation string
	var locked, changed bool
	run := func(_ context.Context, input []byte, bin string, args ...string) ([]byte, error) {
		if strings.Contains(strings.Join(args, " "), "test value") {
			t.Fatal("password in command arguments")
		}
		if bin == sudoBin {
			if !slices.Equal(args, []string{"-S", "-k", "-p", "", "-v"}) {
				t.Fatal(args)
			}
			if changed || string(input) != " test value \n" {
				return nil, errors.New("rejected")
			}
			return nil, nil
		}
		if bin != secretTool || !slices.Contains(args, "sudo") {
			t.Fatal("unexpected keyring operation")
		}
		if locked {
			return nil, errors.New("locked")
		}
		id := args[len(args)-1]
		if id == "" || installation != "" && id != installation {
			t.Fatal("ID changed across restart")
		}
		switch args[0] {
		case "store":
			installation = id
			entry = bytes.Clone(input)
		case "lookup":
			return append(bytes.Clone(entry), '\n'), nil
		case "clear":
			entry = nil
		default:
			t.Fatal(args)
		}
		return nil, nil
	}
	load := func() *sudoPreference { a := loadSudoPreference(store); a.run = run; return a }
	a := load()
	if a.input() != nil || a.stored.Load() {
		t.Fatal("enabled by default")
	}
	for _, p := range []string{`{"password":"wrong"}`, `{"password":"one\ntwo"}`, `{}`} {
		if _, err := a.remember([]byte(p)); err == nil || entry != nil {
			t.Fatal("saved invalid password")
		}
	}
	if _, err := a.remember([]byte(request)); err != nil {
		t.Fatal(err)
	}
	raw, err := os.ReadFile(filepath.Join(dir, "sudo.json"))
	if err != nil || bytes.Contains(raw, entry) {
		t.Fatal("expected non-secret marker only")
	}
	a = load()
	locked = true
	if a.input() != nil || !a.enabled.Load() {
		t.Fatal("locked keyring should allow retry")
	}
	locked = false
	input := a.input()
	if input == nil {
		t.Fatal("lost password on restart")
	}
	line, err := io.ReadAll(input)
	if err != nil || string(line) != " test value \n" {
		t.Fatal("password was altered")
	}
	if again, _ := io.ReadAll(input); len(again) != 0 {
		t.Fatal("input reusable")
	}
	changed = true
	if a.input() != nil || load().enabled.Load() || !a.stored.Load() {
		t.Fatal("changed password should disable automatic use")
	}
	changed = false
	if _, err := a.remember([]byte(request)); err != nil {
		t.Fatal(err)
	}
	locked = true
	if _, err := a.forget(nil); err == nil {
		t.Fatal("false success on failed delete")
	}
	a = load()
	if a.enabled.Load() || !a.stored.Load() {
		t.Fatal("failed delete must disable use and keep Delete available")
	}
	locked = false
	if _, err := a.forget(nil); err != nil {
		t.Fatal(err)
	}
	if entry != nil || load().stored.Load() || load().input() != nil {
		t.Fatal("password survived deletion")
	}
}

func TestRememberedSudoOnlyForBundle(t *testing.T) {
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	dir := filepath.Dir(exe)
	helper := filepath.Join(dir, "connective-helper")
	args := []string{"run-core", "--pidfile", "core.pid", "--", filepath.Join(dir, "sing-box"), "run", "-c", "config.json"}
	if !bundledCommand(helper, args) || !bundledCommand(helper, []string{"tun-cleanup"}) {
		t.Fatal("bundled command rejected")
	}
	if bundledCommand("/other/connective-helper", args) || bundledCommand(helper, []string{"other"}) {
		t.Fatal("non-bundle command accepted")
	}
	args[4] = "/other/sing-box"
	if bundledCommand(helper, args) {
		t.Fatal("non-bundle core accepted")
	}
}
