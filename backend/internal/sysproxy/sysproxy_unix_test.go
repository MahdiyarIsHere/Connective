//go:build !windows

package sysproxy

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"connective/backend/internal/platform"
)

func TestGSettingsApplyRestore(t *testing.T) {
	fake := &platform.FakeRunner{}
	// Snapshot reads: previous manual proxy on http only.
	fake.On("gsettings get org.gnome.system.proxy mode", "'manual'\n", nil)
	fake.On("gsettings get org.gnome.system.proxy.http host", "'oldhost'\n", nil)
	fake.On("gsettings get org.gnome.system.proxy.http port", "8080\n", nil)
	fake.On("gsettings get org.gnome.system.proxy.https host", "''\n", nil)
	fake.On("gsettings get org.gnome.system.proxy.https port", "0\n", nil)
	fake.On("gsettings get org.gnome.system.proxy.socks host", "''\n", nil)
	fake.On("gsettings get org.gnome.system.proxy.socks port", "0\n", nil)
	for _, c := range []string{
		"gsettings set org.gnome.system.proxy mode 'manual'",
		"gsettings set org.gnome.system.proxy.http host '127.0.0.1'",
		"gsettings set org.gnome.system.proxy.http port 10808",
		"gsettings set org.gnome.system.proxy.https host '127.0.0.1'",
		"gsettings set org.gnome.system.proxy.https port 10808",
		"gsettings set org.gnome.system.proxy.socks host '127.0.0.1'",
		"gsettings set org.gnome.system.proxy.socks port 10808",
		// Restore writes the snapshot values back verbatim.
		"gsettings set org.gnome.system.proxy mode 'manual'",
		"gsettings set org.gnome.system.proxy.http host 'oldhost'",
		"gsettings set org.gnome.system.proxy.http port 8080",
		"gsettings set org.gnome.system.proxy.https host ''",
		"gsettings set org.gnome.system.proxy.https port 0",
		"gsettings set org.gnome.system.proxy.socks host ''",
		"gsettings set org.gnome.system.proxy.socks port 0",
	} {
		fake.On(c, "", nil)
	}

	state := filepath.Join(t.TempDir(), "sysproxy-state.json")
	mgr := &GSettingsManager{runner: fake, StatePath: state}
	if err := mgr.Apply(Config{Enabled: true, Host: "127.0.0.1", Port: 10808}); err != nil {
		t.Fatalf("apply: %v", err)
	}
	if ok, _ := mgr.Active(); !ok {
		t.Fatal("must report active after apply")
	}
	if _, ok := loadSnapshot(state); !ok {
		t.Fatal("snapshot must be persisted for crash recovery")
	}
	// Simulate a daemon crash: a fresh manager adopts the file.
	mgr2 := &GSettingsManager{runner: fake, StatePath: state}
	if err := mgr2.Restore(); err != nil {
		t.Fatalf("crash-recovery restore: %v", err)
	}
	if _, ok := loadSnapshot(state); ok {
		t.Fatal("snapshot file must be cleared after successful restore")
	}
	// Second restore is a no-op (no snapshot anywhere).
	calls := len(fake.Calls)
	if err := mgr2.Restore(); err != nil {
		t.Fatalf("second restore: %v", err)
	}
	if len(fake.Calls) != calls {
		t.Fatalf("second restore must not run gsettings: %v", fake.Calls[calls:])
	}
}

func TestGSettingsRestoreRetainsFailedKeys(t *testing.T) {
	fake := &platform.FakeRunner{}
	mgr := &GSettingsManager{runner: fake, prev: map[string]string{
		gsID(gsKeys[0]): "'manual'",
	}}
	// mode restore fails; every other key falls back to defaults.
	fake.On("gsettings set org.gnome.system.proxy mode 'manual'", "", errors.New("exit status 1"))
	for _, k := range gsKeys[1:] {
		fake.On("gsettings set "+k.schema+" "+k.key+" "+k.def, "", nil)
	}
	err := mgr.Restore()
	if err == nil {
		t.Fatal("failed restore must return error")
	}
	if _, retained := mgr.prev[gsID(gsKeys[0])]; !retained {
		t.Fatal("failed key must be retained for retry")
	}
	if !strings.Contains(err.Error(), "gsettings set") {
		t.Fatalf("error should name the failing op: %v", err)
	}
}

// Regression: a dead gsettings backend (headless/CI) fails Apply at
// the first set, changing nothing — disconnect cleanup (Restore)
// must then be a successful no-op, not a second failure through the
// same dead backend.
func TestGSettingsDeadBackendApplyLeavesRestoreNoOp(t *testing.T) {
	fake := &platform.FakeRunner{}
	// Reads work and snapshot a real previous proxy...
	fake.On("gsettings get org.gnome.system.proxy mode", "'manual'\n", nil)
	fake.On("gsettings get org.gnome.system.proxy.http host", "'oldhost'\n", nil)
	fake.On("gsettings get org.gnome.system.proxy.http port", "8080\n", nil)
	fake.On("gsettings get org.gnome.system.proxy.https host", "''\n", nil)
	fake.On("gsettings get org.gnome.system.proxy.https port", "0\n", nil)
	fake.On("gsettings get org.gnome.system.proxy.socks host", "''\n", nil)
	fake.On("gsettings get org.gnome.system.proxy.socks port", "0\n", nil)
	// ...but every set fails.
	for _, c := range []string{
		"gsettings set org.gnome.system.proxy mode 'manual'",
		"gsettings set org.gnome.system.proxy.http host '127.0.0.1'",
		"gsettings set org.gnome.system.proxy.http port 10808",
		"gsettings set org.gnome.system.proxy.https host '127.0.0.1'",
		"gsettings set org.gnome.system.proxy.https port 10808",
		"gsettings set org.gnome.system.proxy.socks host '127.0.0.1'",
		"gsettings set org.gnome.system.proxy.socks port 10808",
	} {
		fake.On(c, "", errors.New("exit status 1"))
	}
	state := filepath.Join(t.TempDir(), "sysproxy-state.json")
	mgr := &GSettingsManager{runner: fake, StatePath: state}
	if err := mgr.Apply(Config{Enabled: true, Host: "127.0.0.1", Port: 10808}); err == nil {
		t.Fatal("apply through dead backend must fail")
	}
	if _, err := os.Stat(state); !os.IsNotExist(err) {
		t.Fatalf("fresh snapshot must not survive a no-change apply (stat err=%v)", err)
	}
	calls := len(fake.Calls)
	if err := mgr.Restore(); err != nil {
		t.Fatalf("restore after no-change apply must succeed: %v", err)
	}
	if len(fake.Calls) != calls {
		t.Fatalf("restore after no-change apply must not run gsettings: %v", fake.Calls[calls:])
	}
}

// A persisted snapshot from a crashed session must survive a new
// Apply that fails at the first set, and Restore must write the
// persisted originals — not the stranded applied values a live read
// would return.
func TestGSettingsFailedApplyKeepsCrashSnapshot(t *testing.T) {
	state := filepath.Join(t.TempDir(), "sysproxy-state.json")
	// Legacy snapshot format (no complete field): originals were
	// proxy-off defaults.
	legacy := `{"values":{"org.gnome.system.proxy mode":"'none'",` +
		`"org.gnome.system.proxy.http host":"''","org.gnome.system.proxy.http port":"0",` +
		`"org.gnome.system.proxy.https host":"''","org.gnome.system.proxy.https port":"0",` +
		`"org.gnome.system.proxy.socks host":"''","org.gnome.system.proxy.socks port":"0"}}`
	if err := os.WriteFile(state, []byte(legacy), 0o600); err != nil {
		t.Fatal(err)
	}
	fake := &platform.FakeRunner{}
	// Live values are the stranded applied proxy.
	fake.On("gsettings get org.gnome.system.proxy mode", "'manual'\n", nil)
	fake.On("gsettings get org.gnome.system.proxy.http host", "'127.0.0.1'\n", nil)
	fake.On("gsettings set org.gnome.system.proxy mode 'manual'", "", errors.New("exit status 1"))
	mgr := &GSettingsManager{runner: fake, StatePath: state}
	if err := mgr.Apply(Config{Enabled: true, Host: "127.0.0.1", Port: 10808}); err == nil {
		t.Fatal("apply must fail at first set")
	}
	if _, ok := loadSnapshot(state); !ok {
		t.Fatal("crash-recovery snapshot must survive a failed apply")
	}
	// Backend recovers: restore writes the persisted originals.
	for _, k := range gsKeys {
		fake.On("gsettings set "+k.schema+" "+k.key+" "+k.def, "", nil)
	}
	if err := mgr.Restore(); err != nil {
		t.Fatalf("restore of crash snapshot: %v", err)
	}
	seen := strings.Join(fake.Calls, "\n")
	if !strings.Contains(seen, "gsettings set org.gnome.system.proxy mode 'none'") {
		t.Fatalf("restore must write original mode 'none':\n%s", seen)
	}
	if strings.Contains(seen, "gsettings set org.gnome.system.proxy.http host '127.0.0.1'") {
		t.Fatalf("restore must not write stranded applied values:\n%s", seen)
	}
}

// A partial Restore failure retains only the failed keys: the retry
// (here by a fresh manager, as after a crash between attempts) must
// touch exactly those, never reset already-restored keys to schema
// defaults over the user's originals.
func TestGSettingsRestoreRetryTouchesOnlyFailedKeys(t *testing.T) {
	fake := &platform.FakeRunner{}
	state := filepath.Join(t.TempDir(), "sysproxy-state.json")
	mgr := &GSettingsManager{runner: fake, StatePath: state, active: true, prev: map[string]string{
		"org.gnome.system.proxy mode":       "'manual'",
		"org.gnome.system.proxy.http host":  "'oldhost'",
		"org.gnome.system.proxy.http port":  "8080",
		"org.gnome.system.proxy.https host": "''",
		"org.gnome.system.proxy.https port": "0",
		"org.gnome.system.proxy.socks host": "''",
		"org.gnome.system.proxy.socks port": "0",
	}}
	fake.On("gsettings set org.gnome.system.proxy mode 'manual'", "", nil)
	fake.On("gsettings set org.gnome.system.proxy.http host 'oldhost'", "", errors.New("exit status 1"))
	fake.On("gsettings set org.gnome.system.proxy.http port 8080", "", nil)
	fake.On("gsettings set org.gnome.system.proxy.https host ''", "", nil)
	fake.On("gsettings set org.gnome.system.proxy.https port 0", "", nil)
	fake.On("gsettings set org.gnome.system.proxy.socks host ''", "", nil)
	fake.On("gsettings set org.gnome.system.proxy.socks port 0", "", nil)
	// Script the clobbering defaults as succeeding, so only the
	// call list can catch a retry that resets restored keys.
	fake.On("gsettings set org.gnome.system.proxy mode 'none'", "", nil)
	fake.On("gsettings set org.gnome.system.proxy.http port 0", "", nil)
	if err := mgr.Restore(); err == nil {
		t.Fatal("partial restore must return error")
	}
	fake.On("gsettings set org.gnome.system.proxy.http host 'oldhost'", "", nil)
	calls := len(fake.Calls)
	mgr2 := &GSettingsManager{runner: fake, StatePath: state}
	if err := mgr2.Restore(); err != nil {
		t.Fatalf("retry restore: %v", err)
	}
	got := fake.Calls[calls:]
	want := []string{"gsettings set org.gnome.system.proxy.http host 'oldhost'"}
	if len(got) != len(want) || got[0] != want[0] {
		t.Fatalf("retry must touch only failed keys: got %v want %v", got, want)
	}
	if _, ok := loadSnapshot(state); ok {
		t.Fatal("snapshot must be cleared after successful retry")
	}
}

// Reconnecting over a complete pending-restore snapshot (partial
// Restore, then connect again instead of retrying disconnect) must
// expand the snapshot with the already-restored keys' live values
// before re-applying, or a crash would strand those keys applied.
func TestGSettingsReapplyOverPendingSnapshotExpandsIt(t *testing.T) {
	state := filepath.Join(t.TempDir(), "sysproxy-state.json")
	pending := `{"values":{"org.gnome.system.proxy.http host":"'oldhost'"},"complete":true}`
	if err := os.WriteFile(state, []byte(pending), 0o600); err != nil {
		t.Fatal(err)
	}
	fake := &platform.FakeRunner{}
	// Absent keys were already restored: live == original.
	fake.On("gsettings get org.gnome.system.proxy mode", "'manual'\n", nil)
	fake.On("gsettings get org.gnome.system.proxy.http port", "8080\n", nil)
	fake.On("gsettings get org.gnome.system.proxy.https host", "''\n", nil)
	fake.On("gsettings get org.gnome.system.proxy.https port", "0\n", nil)
	fake.On("gsettings get org.gnome.system.proxy.socks host", "''\n", nil)
	fake.On("gsettings get org.gnome.system.proxy.socks port", "0\n", nil)
	for _, c := range []string{
		"gsettings set org.gnome.system.proxy mode 'manual'",
		"gsettings set org.gnome.system.proxy.http host '127.0.0.1'",
		"gsettings set org.gnome.system.proxy.http port 10808",
		"gsettings set org.gnome.system.proxy.https host '127.0.0.1'",
		"gsettings set org.gnome.system.proxy.https port 10808",
		"gsettings set org.gnome.system.proxy.socks host '127.0.0.1'",
		"gsettings set org.gnome.system.proxy.socks port 10808",
		// Crash-recovery restore of the expanded snapshot.
		"gsettings set org.gnome.system.proxy.http host 'oldhost'",
		"gsettings set org.gnome.system.proxy.http port 8080",
		"gsettings set org.gnome.system.proxy.https host ''",
		"gsettings set org.gnome.system.proxy.https port 0",
		"gsettings set org.gnome.system.proxy.socks host ''",
		"gsettings set org.gnome.system.proxy.socks port 0",
	} {
		fake.On(c, "", nil)
	}
	mgr := &GSettingsManager{runner: fake, StatePath: state}
	if err := mgr.Apply(Config{Enabled: true, Host: "127.0.0.1", Port: 10808}); err != nil {
		t.Fatalf("re-apply: %v", err)
	}
	vals, ok := loadSnapshot(state)
	if !ok || vals["org.gnome.system.proxy mode"] != "'manual'" || vals["org.gnome.system.proxy.http host"] != "'oldhost'" {
		t.Fatalf("snapshot must be expanded to all originals, got %v", vals)
	}
	mgr2 := &GSettingsManager{runner: fake, StatePath: state}
	if err := mgr2.Restore(); err != nil {
		t.Fatalf("crash-recovery restore: %v", err)
	}
}
