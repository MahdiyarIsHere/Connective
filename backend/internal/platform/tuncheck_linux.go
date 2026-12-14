//go:build !windows

package platform

import (
	"os"
	"strings"
)

// TunExists requires a TUN device and a usable link state. A healthy
// TUN device without a physical carrier may report "unknown".
func TunExists(name string) (bool, error) {
	if !hasTunFlags(name) {
		return false, nil
	}
	state, err := os.ReadFile(sysClassNetDir + "/" + name + "/operstate")
	if err != nil {
		return false, nil
	}
	s := strings.TrimSpace(string(state))
	return s == "up" || s == "unknown", nil
}

// hasTunFlags reports whether the kernel marks this interface as a
// TUN/TAP device (definitive, name-independent).
func hasTunFlags(name string) bool {
	if _, err := os.Stat(sysClassNetDir + "/" + name + "/tun_flags"); err == nil {
		return true
	}
	return false
}

// OtherTunInterfaces lists up network interfaces that look like someone
// else's tunnel (tun/tap/utun/wg, excluding our own device). Detection is
// advisory: callers warn about a possible routing conflict and then
// continue, never aborting the connect.
func OtherTunInterfaces() []string {
	entries, err := os.ReadDir(sysClassNetDir)
	if err != nil {
		return nil
	}
	var out []string
	for _, e := range entries {
		name := e.Name()
		if name == OwnTunName {
			continue
		}
		lower := strings.ToLower(name)
		if isVirtualNoise(lower) {
			continue
		}
		if !looksLikeTunnelName(lower) && !hasTunFlags(name) {
			continue
		}
		state, err := os.ReadFile(sysClassNetDir + "/" + name + "/operstate")
		if err != nil {
			continue
		}
		if strings.TrimSpace(string(state)) == "up" ||
			strings.TrimSpace(string(state)) == "unknown" {
			out = append(out, name)
		}
	}
	return out
}
