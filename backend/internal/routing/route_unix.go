//go:build !windows

package routing

import (
	"fmt"
	"net"
	"os"
	"os/exec"
	"strconv"
	"strings"
)

// Uplink uses the main table, before sing-box policy routing.
func Uplink() (*net.Interface, error) {
	name, _, err := DefaultRoute()
	if err != nil {
		return nil, err
	}
	return net.InterfaceByName(name)
}

// DefaultRoute returns the system default route's interface and gateway
// by reading /proc/net/route (unprivileged, always truthful).
func DefaultRoute() (iface, gateway string, err error) {
	raw, err := os.ReadFile("/proc/net/route")
	if err != nil {
		return "", "", err
	}
	return parseDefaultRoute(string(raw))
}

// parseDefaultRoute picks the effective default route from
// /proc/net/route content: among dest-0 entries with a gateway, the
// LOWEST metric wins (kernel preference). Returning the first row
// picked the wrong gateway on multi-homed hosts (e.g. a high-metric
// backup link listed before the preferred one).
func parseDefaultRoute(raw string) (string, string, error) {
	bestMetric := -1
	var bestIface, bestGW string
	for _, line := range strings.Split(raw, "\n")[1:] {
		f := strings.Fields(line)
		if len(f) < 8 || f[1] != "00000000" || f[2] == "00000000" {
			continue
		}
		metric, err := strconv.Atoi(f[6])
		if err != nil {
			metric = 1 << 30 // malformed loses to every sane metric
		}
		if bestMetric < 0 || metric < bestMetric {
			bestMetric = metric
			bestIface = f[0]
			bestGW = hexIP(f[2])
		}
	}
	if bestMetric < 0 {
		return "", "", fmt.Errorf("routing: no default route found")
	}
	return bestIface, bestGW, nil
}

// EgressIface returns the interface the kernel would actually use for
// destination ip, equivalent to `ip route get` and therefore honoring
// policy rules. This is the only honest check under sing-box >= 1.14,
// whose auto_route installs table-2022 policy routing instead of
// replacing the main-table default.
// ipBinary locates iproute2's ip binary. PATH alone is not reliable:
// daemons launched from a desktop shell or a test runner often have
// a PATH without /usr/sbin, where ip lives on Debian/Ubuntu — every
// connect then failed routing verification with "executable file not
// found" even though ip was installed (observed in container CI
// repro). Fall back to the well-known absolute locations.
func ipBinary() (string, error) {
	if p, err := exec.LookPath("ip"); err == nil {
		return p, nil
	}
	for _, c := range []string{"/usr/sbin/ip", "/sbin/ip", "/usr/bin/ip", "/bin/ip"} {
		if _, err := os.Stat(c); err == nil {
			return c, nil
		}
	}
	return "", fmt.Errorf("routing: ip (iproute2) not found in PATH or /usr/sbin, /sbin, /usr/bin")
}

func EgressIface(ip string) (string, error) {
	bin, err := ipBinary()
	if err != nil {
		return "", err
	}
	out, err := exec.Command(bin, "route", "get", ip).Output()
	if err != nil {
		return "", fmt.Errorf("routing: ip route get: %w", err)
	}
	fields := strings.Fields(string(out))
	for i, f := range fields {
		if f == "dev" && i+1 < len(fields) {
			return fields[i+1], nil
		}
	}
	return "", fmt.Errorf("routing: no dev in %q", strings.TrimSpace(string(out)))
}

// VerifyTUNDefault confirms effective egress: via the TUN device when
// expectTUN, anywhere else otherwise. It probes a public IP so the check
// reflects the real forwarding decision, not table cosmetics.
func VerifyTUNDefault(tunName string, expectTUN bool) error {
	iface, err := EgressIface("8.8.8.8")
	if err != nil {
		return err
	}
	isTUN := iface == tunName
	if expectTUN && !isTUN {
		return fmt.Errorf("routing: egress via %q, expected TUN %q", iface, tunName)
	}
	if !expectTUN && isTUN {
		return fmt.Errorf("routing: egress unexpectedly via TUN %q", tunName)
	}
	return nil
}

// hexIP decodes the little-endian hex greed from /proc/net/route.
func hexIP(h string) string {
	if len(h) != 8 {
		return h
	}
	var b [4]byte
	for i := 0; i < 4; i++ {
		var v byte
		for j := 0; j < 2; j++ {
			c := h[i*2+j]
			var d byte
			switch {
			case c >= '0' && c <= '9':
				d = c - '0'
			case c >= 'a' && c <= 'f':
				d = c - 'a' + 10
			case c >= 'A' && c <= 'F':
				d = c - 'A' + 10
			default:
				return h
			}
			v = v*16 + d
		}
		b[3-i] = v
	}
	return fmt.Sprintf("%d.%d.%d.%d", b[0], b[1], b[2], b[3])
}
