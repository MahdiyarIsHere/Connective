//go:build windows

package sysproxy

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"connective/backend/internal/platform"
)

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
