//go:build windows

package main

import (
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"

	"connective/backend/internal/platform"
)

// Stub external tools including the fallback for inaccessible processes.
func withFakeRunner(t *testing.T) *platform.FakeRunner {
	t.Helper()
	oldWin, oldDef := winRunner, platform.DefaultRunner
	t.Cleanup(func() { winRunner = oldWin; platform.DefaultRunner = oldDef })
	fake := &platform.FakeRunner{}
	winRunner = fake
	platform.DefaultRunner = fake
	return fake
}

func TestStopCoreGonePidSucceedsWindows(t *testing.T) {
	fake := withFakeRunner(t)
	fake.On("tasklist /FI PID eq 999991 /FO CSV /NH",
		"INFO: No tasks are running which match the specified criteria.\n", nil)
	if err := stopCore([]string{"--pid", "999991"}); err != nil {
		t.Fatalf("gone pid must succeed, got %v", err)
	}
}

func TestStopCoreHeadlessWindows(t *testing.T) {
	fake := withFakeRunner(t)
	// A disposable child exercises real Windows handle operations. Only
	// the command line reported by the process inspector is simulated.
	child := exec.Command("ping", "-n", "30", "127.0.0.1")
	platform.ApplyHideWindow(child)
	if err := child.Start(); err != nil {
		t.Fatalf("spawn ping: %v", err)
	}
	defer func() { _ = child.Process.Kill(); _ = child.Wait() }()
	pid := strconv.Itoa(child.Process.Pid)
	if platform.ProcessStartTime(child.Process.Pid) == 0 {
		t.Fatal("missing process identity")
	}
	query := "wmic process where ProcessId=" + pid + " get CommandLine /value"
	fake.On(query, `CommandLine=C:\Windows\notepad.exe C:\Connective\core.json`, nil)
	if err := stopCore([]string{"--pid", pid}); err == nil || !strings.Contains(err.Error(), "does not look like") || gone(child.Process.Pid) {
		t.Fatalf("must refuse unrelated target: %v", err)
	}
	fake.On(query, `CommandLine="C:\Program Files\Connective\sing-box.exe" run -c "C:\Users\Test User\Connective\core.json"`, nil)
	if err := stopCore([]string{"--pid", pid}); err != nil || !gone(child.Process.Pid) {
		t.Fatalf("stop must confirm exit while the parent still holds a handle: %v", err)
	}
}

func TestKillswitchValidationWindows(t *testing.T) {
	_ = withFakeRunner(t)
	if err := killswitch(true, []string{"--tun", "connective0", "--allow", "bogus"}); err == nil {
		t.Fatal("bad --allow must fail without touching the firewall")
	}
	if err := killswitch(true, []string{"--tun", "connective0"}); err == nil {
		t.Fatal("missing --state must fail")
	}
	if err := killswitch(true, []string{"--bogus"}); err == nil {
		t.Fatal("unknown flag must fail")
	}
}

const winPolicyFixture = "Domain Profile Settings:\n" +
	"    Firewall Policy                                   BlockInbound,AllowOutbound\n" +
	"Private Profile Settings:\n" +
	"    Firewall Policy                                   AllowInbound,BlockOutbound\n" +
	"Public Profile Settings:\n" +
	"    Firewall Policy                                   BlockInbound,AllowOutbound\n"

func TestKillswitchOnOffWindows(t *testing.T) {
	fake := withFakeRunner(t)
	fake.On("netsh advfirewall show allprofiles", winPolicyFixture, nil)
	fake.On("netsh advfirewall firewall show rule name=all",
		"No rules match the specified criteria.\n", nil)
	add := func(key string) {
		fake.On("netsh advfirewall firewall add rule "+key, "Ok.\n", nil)
	}
	add("name=Connective Allow 127.0.0.0/8 dir=out action=allow enable=yes remoteip=127.0.0.0/8")
	add("name=Connective Allow 10.0.0.0/8 dir=out action=allow enable=yes remoteip=10.0.0.0/8")
	add("name=Connective Allow 172.16.0.0/12 dir=out action=allow enable=yes remoteip=172.16.0.0/12")
	add("name=Connective Allow 192.168.0.0/16 dir=out action=allow enable=yes remoteip=192.168.0.0/16")
	add("name=Connective Allow 169.254.0.0/16 dir=out action=allow enable=yes remoteip=169.254.0.0/16")
	add("name=Connective Allow 100.64.0.0/10 dir=out action=allow enable=yes remoteip=100.64.0.0/10")
	add("name=Connective Allow 224.0.0.0/4 dir=out action=allow enable=yes remoteip=224.0.0.0/4")
	add("name=Connective Allow fe80::/10 dir=out action=allow enable=yes remoteip=fe80::/10")
	add("name=Connective Allow fc00::/7 dir=out action=allow enable=yes remoteip=fc00::/7")
	add("name=Connective Allow ff00::/8 dir=out action=allow enable=yes remoteip=ff00::/8")
	add("name=Connective Allow DHCP dir=out action=allow enable=yes remoteip=255.255.255.255 protocol=UDP remoteport=67")
	add("name=Connective Allow DHCPv6 dir=out action=allow enable=yes remoteip=ff02::1 protocol=UDP remoteport=546")
	// TUN-egress allows resolved from the live adapter (--tun): traffic
	// sourced from a TUN address may leave toward any remote. Without
	// these, blockoutbound stops all tunnel-bound internet traffic.
	fake.On("netsh interface ip show addresses name=connective0",
		"Configuration for interface \"connective0\"\n    DHCP enabled:                         No\n    IP Address:                           172.19.0.1\n    Subnet Prefix:                        172.19.0.0/30 (mask 255.255.255.252)\n    IP Address:                           fdfe:dcba:9876::1\n", nil)
	add("name=Connective Allow TUN 172.19.0.1 dir=out action=allow enable=yes remoteip=any localip=172.19.0.1")
	add("name=Connective Allow TUN fdfe:dcba:9876::1 dir=out action=allow enable=yes remoteip=any localip=fdfe:dcba:9876::1")
	fake.On("netsh advfirewall firewall delete rule name=Connective Allow 127.0.0.0/8", "Ok.\n", nil)
	fake.On("netsh advfirewall set allprofiles firewallpolicy blockinbound,blockoutbound", "Ok.\n", nil)

	state := filepath.Join(t.TempDir(), "ks.state")
	if err := killswitch(true, []string{"--tun", "connective0", "--state", state}); err != nil {
		t.Fatalf("killswitch-on: %v", err)
	}
	if raw, err := os.ReadFile(state); err != nil ||
		!strings.Contains(string(raw), "domain=BlockInbound,AllowOutbound") ||
		!strings.Contains(string(raw), "private=AllowInbound,BlockOutbound") {
		t.Fatalf("per-profile snapshot wrong: %q %v", raw, err)
	}

	// OFF restores each profile's snapshot policy, then deletes only
	// owned rules.
	fake.On("netsh advfirewall firewall show rule name=all",
		"Rule Name:                            Connective Allow 127.0.0.0/8\n\nRule Name:                            Windows Defender\n", nil)
	fake.On("netsh advfirewall set domainprofile firewallpolicy BlockInbound,AllowOutbound", "Ok.\n", nil)
	fake.On("netsh advfirewall set privateprofile firewallpolicy AllowInbound,BlockOutbound", "Ok.\n", nil)
	fake.On("netsh advfirewall set publicprofile firewallpolicy BlockInbound,AllowOutbound", "Ok.\n", nil)
	if err := killswitch(false, []string{"--state", state}); err != nil {
		t.Fatalf("killswitch-off: %v", err)
	}
	for _, c := range fake.Calls {
		if strings.Contains(c, "Windows Defender") && strings.Contains(c, "delete") {
			t.Fatalf("foreign rule must never be deleted: %q", c)
		}
	}
}

func TestTunCleanupWindows(t *testing.T) {
	fake := withFakeRunner(t)
	if err := tunCleanup([]string{"--if", "Ethernet0"}); err == nil {
		t.Fatal("foreign interface must be refused")
	}
	// tunCleanup passes name=connective0 unquoted (embedded quotes
	// break Go-exec'd netsh parsing): fixture key must match exactly
	// or FakeRunner errors and the absent-path passes for the wrong
	// reason.
	fake.On("netsh interface show interface name=connective0",
		"There is no such interface.\n", nil)
	if err := tunCleanup([]string{"--if", "connective0"}); err != nil {
		t.Fatalf("absent own interface must succeed: %v", err)
	}

	// Present adapter whose delete fails must converge to DISABLED,
	// never re-enabled: an enabled stale adapter with no core behind
	// it black-holes traffic and falsely verifies at next connect.
	fake.On("netsh interface show interface name=connective0",
		"Admin State    State          Type             Interface Name\nEnabled        Connected      Dedicated        connective0\n", nil)
	fake.On("netsh interface delete interface name=connective0", "", errors.New("exit status 1"))
	fake.On("netsh interface set interface name=connective0 admin=disable", "Ok.\n", nil)
	if err := tunCleanup([]string{"--if", "connective0"}); err != nil {
		t.Fatalf("delete-failed cleanup must disable and succeed: %v", err)
	}
	for _, c := range fake.Calls {
		if strings.Contains(c, "admin=enable") {
			t.Fatalf("tun-cleanup must never enable a stale adapter: %q", c)
		}
	}
}
