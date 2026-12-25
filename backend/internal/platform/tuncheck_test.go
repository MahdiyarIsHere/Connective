package platform

import (
	"os"
	"path/filepath"
	"reflect"
	"runtime"
	"strings"
	"testing"
)

func TestOtherTunInterfaces(t *testing.T) {
	// Must never crash and never report loopback or our own device.
	found := OtherTunInterfaces()
	for _, name := range found {
		if name == "lo" || name == OwnTunName {
			t.Fatalf("must not report %q", name)
		}
	}
	t.Logf("foreign tunnels visible here: %v", found)
}

func TestVirtualNoiseExcluded(t *testing.T) {
	for _, n := range []string{"docker0", "veth1234", "virbr0", "br-abc", "lo"} {
		if !isVirtualNoise(strings.ToLower(n)) {
			t.Fatalf("%q should be treated as virtual noise", n)
		}
	}
	for _, n := range []string{"tun0", "wg0", "proton0", "nordlynx", "tailscale0"} {
		if isVirtualNoise(strings.ToLower(n)) {
			t.Fatalf("%q must not be excluded as noise", n)
		}
	}
}

func TestLooksLikeTunnelName(t *testing.T) {
	for _, n := range []string{"tun0", "tap0", "utun3", "wg0", "tailscale0", "proton0", "nordlynx", "mytun0"} {
		if !looksLikeTunnelName(strings.ToLower(n)) {
			t.Fatalf("%q should look like a tunnel", n)
		}
	}
	if looksLikeTunnelName("eth0") || looksLikeTunnelName("wlan0") {
		t.Fatalf("plain NICs must not look like tunnels")
	}
}

func TestForeignTunWarning(t *testing.T) {
	msg := foreignTunWarning([]string{"tun0"})
	if !strings.Contains(msg, "Another VPN/TUN interface is active") {
		t.Fatalf("message must carry the stable user-facing prefix, got %q", msg)
	}
	if !strings.Contains(msg, "tun0") {
		t.Fatalf("message must name the interface, got %q", msg)
	}
}

func TestOtherTunInterfacesFakeSysfs(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("sysfs layout is Linux-specific")
	}

	base := t.TempDir()
	addInterface := func(name string, tunFlags bool, operstate string) {
		t.Helper()
		dir := filepath.Join(base, name)
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatalf("mkdir %s: %v", dir, err)
		}
		if tunFlags {
			if err := os.WriteFile(filepath.Join(dir, "tun_flags"), []byte("0x1001\n"), 0o644); err != nil {
				t.Fatalf("write tun_flags for %s: %v", name, err)
			}
		}
		if err := os.WriteFile(filepath.Join(dir, "operstate"), []byte(operstate+"\n"), 0o644); err != nil {
			t.Fatalf("write operstate for %s: %v", name, err)
		}
	}

	// A foreign TUN (singbox_tun) must be detected, while our own device
	// (connective0) and down/plain interfaces must be excluded.
	addInterface("singbox_tun", true, "up")
	addInterface("connective0", true, "up")
	addInterface("eth0", false, "up")
	addInterface("wg0", false, "down")

	old := sysClassNetDir
	sysClassNetDir = base
	defer func() { sysClassNetDir = old }()

	got := OtherTunInterfaces()
	want := []string{"singbox_tun"}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("OtherTunInterfaces() = %v, want %v", got, want)
	}
}

func TestOwnTunAbsentRequiresPositiveEvidence(t *testing.T) {
	old := sysClassNetDir
	defer func() { sysClassNetDir = old }()
	sysClassNetDir = filepath.Join(t.TempDir(), "net")
	if OwnTunAbsent() {
		t.Fatal("unavailable sysfs treated as proof of removal")
	}
	if err := os.MkdirAll(filepath.Join(sysClassNetDir, "lo"), 0o755); err != nil {
		t.Fatal(err)
	}
	if OwnTunAbsent() != IsLinux() {
		t.Fatal("only Linux can skip elevation when the device is gone")
	}
	if err := os.Mkdir(filepath.Join(sysClassNetDir, OwnTunName), 0o755); err != nil {
		t.Fatal(err)
	}
	if OwnTunAbsent() {
		t.Fatal("a link without operstate or tun_flags still exists")
	}
}

func TestTunExistsUnixRequiresTunFlagsAndOperstate(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("sysfs layout is Linux-specific")
	}
	base := t.TempDir()
	mk := func(name string, tunFlags bool, operstate string) {
		t.Helper()
		dir := filepath.Join(base, name)
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
		if tunFlags {
			if err := os.WriteFile(filepath.Join(dir, "tun_flags"), []byte("0x1001\n"), 0o644); err != nil {
				t.Fatal(err)
			}
		}
		if operstate != "" {
			if err := os.WriteFile(filepath.Join(dir, "operstate"), []byte(operstate+"\n"), 0o644); err != nil {
				t.Fatal(err)
			}
		}
	}
	mk("upTun", true, "up")
	mk("unknownTun", true, "unknown") // healthy TUN: no carrier
	mk("downTun", true, "down")       // dead leftover must not verify
	mk("plainIface", false, "up")     // same-named physical iface must not verify
	mk("noStateTun", true, "")

	old := sysClassNetDir
	sysClassNetDir = base
	defer func() { sysClassNetDir = old }()

	for name, want := range map[string]bool{
		"upTun": true, "unknownTun": true, "downTun": false,
		"plainIface": false, "noStateTun": false, "absentTun": false,
	} {
		got, err := TunExists(name)
		if err != nil || got != want {
			t.Fatalf("TunExists(%q) = %v, %v; want %v", name, got, err, want)
		}
	}
}
