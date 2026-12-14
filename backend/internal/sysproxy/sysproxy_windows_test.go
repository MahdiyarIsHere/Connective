//go:build windows

package sysproxy

import (
	"errors"
	"maps"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"connective/backend/internal/platform"
)

const (
	queryValue  = "reg query " + regKey + " /v "
	addValue    = "reg add " + regKey + " /v "
	deleteValue = "reg delete " + regKey + " /v "
)

func proxyFixture() *platform.FakeRunner {
	fake := &platform.FakeRunner{}
	fake.On(queryValue+valEnable, "    ProxyEnable    REG_DWORD    0x0\r\n", nil)
	fake.On(queryValue+valServer, "    ProxyServer    REG_SZ    old:80\r\n", nil)
	fake.On(queryValue+valOverride, "    ProxyOverride    REG_SZ    <local>\r\n", nil)
	fake.On(addValue+"ProxyServer /t REG_SZ /d 127.0.0.1:10808 /f", "", nil)
	fake.On(addValue+"ProxyOverride /t REG_SZ /d <local> /f", "", nil)
	fake.On(addValue+"ProxyEnable /t REG_DWORD /d 1 /f", "", nil)
	return fake
}

func TestWindowsReapplyAfterPartialRestoreSurvivesCrash(t *testing.T) {
	state := filepath.Join(t.TempDir(), "state.json")
	fake := proxyFixture()
	fake.On(addValue+"ProxyEnable /t REG_DWORD /d 0x0 /f", "", nil)
	restoreServer := addValue + "ProxyServer /t REG_SZ /d old:80 /f"
	fake.On(restoreServer, "", errors.New("denied"))
	m := &WindowsManager{runner: fake, StatePath: state}
	cfg := Config{Enabled: true, Host: "127.0.0.1", Port: 10808}
	if err := m.Apply(cfg); err != nil {
		t.Fatal(err)
	}
	if err := m.Restore(); err == nil {
		t.Fatal("expected partial restore")
	}
	// Only the server is still ours. The user edited the restored bypass list.
	fake.On(queryValue+valServer, "    ProxyServer    REG_SZ    127.0.0.1:10808\r\n", nil)
	fake.On(queryValue+valOverride, "    ProxyOverride    REG_SZ    edited\r\n", nil)
	if err := m.Apply(cfg); err != nil {
		t.Fatal(err)
	}
	fake.On(restoreServer, "", nil)
	fake.On(addValue+"ProxyOverride /t REG_SZ /d edited /f", "", nil)
	before := len(fake.Calls)
	restarted := &WindowsManager{runner: fake, StatePath: state}
	if err := restarted.Restore(); err != nil {
		t.Fatal(err)
	}
	if calls := fake.Calls[before:]; len(calls) != 3 {
		t.Fatalf("expected all three originals restored after restart, got %v", calls)
	}
}

func TestWindowsUncertainReadAbortsApply(t *testing.T) {
	for _, tc := range []struct {
		name, out string
		err       error
	}{
		{"denied", "", errors.New("access denied")},
		{"malformed", "unexpected output", nil},
	} {
		t.Run(tc.name, func(t *testing.T) {
			fake := proxyFixture()
			fake.On(queryValue+valServer, tc.out, tc.err)
			m := &WindowsManager{runner: fake, StatePath: filepath.Join(t.TempDir(), "state.json")}
			if err := m.Apply(Config{Enabled: true, Host: "127.0.0.1", Port: 10808}); err == nil {
				t.Fatal("applied without a reliable snapshot")
			}
			if err := m.Restore(); err != nil {
				t.Fatal(err)
			}
			for _, call := range fake.Calls {
				if !strings.HasPrefix(call, "reg query ") {
					t.Fatalf("unexpected registry change: %s", call)
				}
			}
		})
	}
}

func TestWindowsDeleteNeedsConfirmedAbsence(t *testing.T) {
	state := filepath.Join(t.TempDir(), "state.json")
	pending := map[string]string{valOverride: valMissing}
	if err := saveSnapshot(state, pending, true); err != nil {
		t.Fatal(err)
	}
	fake := &platform.FakeRunner{}
	fake.On(deleteValue+"ProxyOverride /f", "", errors.New("delete failed"))
	fake.On(queryValue+valOverride, "", errors.New("access denied"))
	m := &WindowsManager{runner: fake, StatePath: state}
	if err := m.Restore(); err == nil {
		t.Fatal("could not verify deletion")
	}
	if vals, complete, ok := loadSnapshotState(state); !ok || !complete || !maps.Equal(vals, pending) {
		t.Fatalf("lost pending deletion: %v", vals)
	}
	// A successful listing confirms the value is gone, regardless of the OS language.
	fake.On("reg query "+regKey, regQueryProxy, nil)
	restarted := &WindowsManager{runner: fake, StatePath: state}
	if err := restarted.Restore(); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(state); !os.IsNotExist(err) {
		t.Fatalf("snapshot still present: %v", err)
	}
}

func TestWindowsRestorePreservesEmptyAndSpacedValues(t *testing.T) {
	fake := proxyFixture()
	fake.On(queryValue+valServer, "    ProxyServer    REG_SZ    \r\n", nil)
	fake.On(queryValue+valOverride, "    ProxyOverride    REG_SZ    one;  two \r\n", nil)
	fake.On(addValue+"ProxyEnable /t REG_DWORD /d 0x0 /f", "", nil)
	fake.On(addValue+"ProxyServer /t REG_SZ /d  /f", "", nil)
	fake.On(addValue+"ProxyOverride /t REG_SZ /d one;  two  /f", "", nil)
	m := &WindowsManager{runner: fake}
	if err := m.Apply(Config{Enabled: true, Host: "127.0.0.1", Port: 10808}); err != nil {
		t.Fatal(err)
	}
	if err := m.Apply(Config{}); err != nil {
		t.Fatal(err)
	}
}

func TestWindowsFailedSnapshotWriteLeavesRestoreIdle(t *testing.T) {
	fake := proxyFixture()
	m := &WindowsManager{runner: fake, StatePath: filepath.Join(t.TempDir(), "missing", "state.json")}
	if err := m.Apply(Config{Enabled: true, Host: "127.0.0.1", Port: 10808}); err == nil {
		t.Fatal("expected snapshot write failure")
	}
	before := len(fake.Calls)
	if err := m.Restore(); err != nil || len(fake.Calls) != before {
		t.Fatalf("restore after failed snapshot: %v, calls %v", err, fake.Calls[before:])
	}
}

func TestWindowsPartialApplyRestoresOnlyChangedAndPendingValues(t *testing.T) {
	state := filepath.Join(t.TempDir(), "state.json")
	if err := saveSnapshot(state, map[string]string{valEnable: "0x0"}, true); err != nil {
		t.Fatal(err)
	}
	fake := proxyFixture()
	fake.On(addValue+"ProxyOverride /t REG_SZ /d <local> /f", "", errors.New("denied"))
	m := &WindowsManager{runner: fake, StatePath: state}
	if err := m.Apply(Config{Enabled: true, Host: "127.0.0.1", Port: 10808}); err == nil {
		t.Fatal("expected partial apply failure")
	}
	fake.On(addValue+"ProxyEnable /t REG_DWORD /d 0x0 /f", "", nil)
	fake.On(addValue+"ProxyServer /t REG_SZ /d old:80 /f", "", nil)
	before := len(fake.Calls)
	restarted := &WindowsManager{runner: fake, StatePath: state}
	if err := restarted.Restore(); err != nil || len(fake.Calls[before:]) != 2 {
		t.Fatalf("expected only enable and server restored, got %v, %v", fake.Calls[before:], err)
	}
}

func TestWindowsLegacyAllMissingSnapshot(t *testing.T) {
	state := filepath.Join(t.TempDir(), "state.json")
	if err := os.WriteFile(state, []byte(`{"values":{}}`), 0o600); err != nil {
		t.Fatal(err)
	}
	fake := &platform.FakeRunner{}
	for _, name := range []string{valEnable, valServer, valOverride} {
		fake.On(deleteValue+name+" /f", "", nil)
	}
	m := &WindowsManager{runner: fake, StatePath: state}
	if err := m.Restore(); err != nil || len(fake.Calls) != 3 {
		t.Fatalf("expected all three created values removed, got %v, %v", fake.Calls, err)
	}
}

func TestWindowsDamagedSnapshotPreserved(t *testing.T) {
	state := filepath.Join(t.TempDir(), "state.json")
	const damaged = `{"values":{"ProxyEnable":"0x0"`
	if err := os.WriteFile(state, []byte(damaged), 0o600); err != nil {
		t.Fatal(err)
	}
	fake := proxyFixture()
	m := &WindowsManager{runner: fake, StatePath: state}
	if err := m.Restore(); err == nil {
		t.Fatal("reported a successful restore from damaged state")
	}
	if err := m.Apply(Config{Enabled: true, Host: "127.0.0.1", Port: 10808}); err == nil {
		t.Fatal("replaced damaged snapshot with live values")
	}
	if got, err := os.ReadFile(state); err != nil || string(got) != damaged || len(fake.Calls) != 0 {
		t.Fatalf("state %q, error %v, calls %v", got, err, fake.Calls)
	}
}

const regQueryProxy = "HKEY_CURRENT_USER\\Software\\Microsoft\\Windows\\CurrentVersion\\Internet Settings\n" +
	"    ProxyEnable    REG_DWORD    0x0\n" +
	"    ProxyServer    REG_SZ    old-proxy:8080\n"

func TestWindowsProxyApplyRestore(t *testing.T) {
	fake := &platform.FakeRunner{}
	fake.On(`reg query HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings /v ProxyEnable`,
		"    ProxyEnable    REG_DWORD    0x0\n", nil)
	fake.On(`reg query HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings /v ProxyServer`,
		"    ProxyServer    REG_SZ    old-proxy:8080\n", nil)
	fake.On(`reg query HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings /v ProxyOverride`,
		"ERROR: The system was unable to find the specified registry key or value.\n", errors.New("exit status 1"))
	fake.On(`reg add HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings /v ProxyServer /t REG_SZ /d 127.0.0.1:10808 /f`,
		"The operation completed successfully.\n", nil)
	fake.On(`reg add HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings /v ProxyOverride /t REG_SZ /d <local>;192.168.0.0/16 /f`,
		"The operation completed successfully.\n", nil)
	fake.On(`reg add HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings /v ProxyEnable /t REG_DWORD /d 1 /f`,
		"The operation completed successfully.\n", nil)
	// Restore: values that existed come back, created ones are deleted.
	fake.On(`reg add HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings /v ProxyEnable /t REG_DWORD /d 0x0 /f`,
		"The operation completed successfully.\n", nil)
	fake.On(`reg add HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings /v ProxyServer /t REG_SZ /d old-proxy:8080 /f`,
		"The operation completed successfully.\n", nil)
	fake.On(`reg delete HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings /v ProxyOverride /f`,
		"The operation completed successfully.\n", nil)

	mgr := &WindowsManager{}
	mgr.runner = fake
	if err := mgr.Apply(Config{Enabled: true, Host: "127.0.0.1", Port: 10808, Bypass: []string{"192.168.0.0/16"}}); err != nil {
		t.Fatalf("apply: %v", err)
	}
	if ok, _ := mgr.Active(); !ok {
		t.Fatal("must report active after apply")
	}
	if err := mgr.Restore(); err != nil {
		t.Fatalf("restore: %v", err)
	}
	if ok, _ := mgr.Active(); ok {
		t.Fatal("must report inactive after restore")
	}
	seen := strings.Join(fake.Calls, "\n")
	if !strings.Contains(seen, "ProxyEnable") || !strings.Contains(seen, "/d 127.0.0.1:10808") {
		t.Fatalf("proxy not programmed:\n%s", seen)
	}
	// A second Restore must be a no-op: the stale snapshot is gone,
	// so it can never overwrite proxy changes made after our restore.
	callsBefore := len(fake.Calls)
	if err := mgr.Restore(); err != nil {
		t.Fatalf("second restore: %v", err)
	}
	if len(fake.Calls) != callsBefore {
		t.Fatalf("second restore touched the registry: %v", fake.Calls[callsBefore:])
	}
}

func TestWindowsProxyRestoreWithoutApplyIsNoOp(t *testing.T) {
	fake := &platform.FakeRunner{}
	mgr := &WindowsManager{runner: fake}
	if err := mgr.Restore(); err != nil {
		t.Fatalf("restore: %v", err)
	}
	if len(fake.Calls) != 0 {
		t.Fatalf("restore-without-apply must not touch the registry (user values deleted otherwise): %v", fake.Calls)
	}
}

// Regression (parity with gsettings): Apply failing at the first reg
// add changed nothing, so disconnect cleanup (Restore) must be a
// successful no-op instead of writing/deleting through the same
// dead backend.
func TestWindowsDeadBackendApplyLeavesRestoreNoOp(t *testing.T) {
	fake := &platform.FakeRunner{}
	fake.On(`reg query HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings /v ProxyEnable`,
		"    ProxyEnable    REG_DWORD    0x0\n", nil)
	fake.On(`reg query HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings /v ProxyServer`,
		"    ProxyServer    REG_SZ    old-proxy:8080\n", nil)
	fake.On(`reg query HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings /v ProxyOverride`,
		"ERROR: The system was unable to find the specified registry key or value.\n", errors.New("exit status 1"))
	fake.On(`reg add HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings /v ProxyServer /t REG_SZ /d 127.0.0.1:10808 /f`,
		"", errors.New("exit status 1"))
	state := filepath.Join(t.TempDir(), "sysproxy-state.json")
	mgr := &WindowsManager{runner: fake, StatePath: state}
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
		t.Fatalf("restore after no-change apply must not touch the registry: %v", fake.Calls[calls:])
	}
}

// A partial Restore failure retains only the failed values: the
// retry must touch exactly those, never delete values it already
// restored.
func TestWindowsRestoreRetryTouchesOnlyFailedValues(t *testing.T) {
	fake := &platform.FakeRunner{}
	state := filepath.Join(t.TempDir(), "sysproxy-state.json")
	mgr := &WindowsManager{runner: fake, StatePath: state, active: true, prev: map[string]string{
		valEnable:   "0x0",
		valServer:   "old-proxy:8080",
		valOverride: "<local>",
	}}
	fake.On(`reg add HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings /v ProxyEnable /t REG_DWORD /d 0x0 /f`,
		"The operation completed successfully.\n", nil)
	fake.On(`reg add HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings /v ProxyServer /t REG_SZ /d old-proxy:8080 /f`,
		"", errors.New("exit status 1"))
	fake.On(`reg add HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings /v ProxyOverride /t REG_SZ /d <local> /f`,
		"The operation completed successfully.\n", nil)
	// Script the clobbering deletes as succeeding, so only the call
	// list can catch a retry that deletes restored values.
	fake.On(`reg delete HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings /v ProxyEnable /f`,
		"The operation completed successfully.\n", nil)
	fake.On(`reg delete HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings /v ProxyOverride /f`,
		"The operation completed successfully.\n", nil)
	if err := mgr.Restore(); err == nil {
		t.Fatal("partial restore must return error")
	}
	fake.On(`reg add HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings /v ProxyServer /t REG_SZ /d old-proxy:8080 /f`,
		"The operation completed successfully.\n", nil)
	calls := len(fake.Calls)
	mgr2 := &WindowsManager{runner: fake, StatePath: state}
	if err := mgr2.Restore(); err != nil {
		t.Fatalf("retry restore: %v", err)
	}
	got := fake.Calls[calls:]
	want := `reg add HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings /v ProxyServer /t REG_SZ /d old-proxy:8080 /f`
	if len(got) != 1 || got[0] != want {
		t.Fatalf("retry must touch only failed values: got %v want [%s]", got, want)
	}
	if _, ok := loadSnapshot(state); ok {
		t.Fatal("snapshot must be cleared after successful retry")
	}
}
