package routing

import (
	"context"
	"fmt"
	"net"
	"strings"

	"connective/backend/internal/platform"
	"golang.org/x/sys/windows"
)

// runner executes OS tools; tests override it with fixtures.
var runner platform.Runner = platform.DefaultRunner

// Uplink selects the lowest metric physical default instead of the more
// specific routes installed by the active TUN.
func Uplink() (*net.Interface, error) {
	table, err := ipv4Table()
	if err != nil {
		return nil, err
	}
	interfaces, err := net.Interfaces()
	if err != nil {
		return nil, err
	}
	var best *net.Interface
	var metric int
	for _, iface := range interfaces {
		if strings.EqualFold(iface.Name, platform.OwnTunName) || iface.Flags&net.FlagUp == 0 {
			continue
		}
		addrs, _ := iface.Addrs()
		for _, addr := range addrs {
			ip, _, _ := net.ParseCIDR(addr.String())
			for _, r := range table {
				if r.Mask == 0 && r.Iface.Equal(ip) && (best == nil || r.Metric < metric) {
					best, metric = &iface, r.Metric
				}
			}
		}
	}
	if best == nil {
		return nil, fmt.Errorf("routing: no uplink for server tests")
	}
	return best, nil
}

// DefaultRoute returns the system default route's interface IP and
// gateway by parsing `route print -4` (unprivileged, always truthful).
func DefaultRoute() (iface, gateway string, err error) {
	entries, err := ipv4Table()
	if err != nil {
		return "", "", err
	}
	var best *routeEntry
	for i := range entries {
		r := &entries[i]
		if r.Dest == 0 && r.Mask == 0 && (best == nil || r.Metric < best.Metric) {
			best = r
		}
	}
	if best == nil {
		return "", "", fmt.Errorf("routing: no default route found")
	}
	return best.Iface.String(), best.Gateway.String(), nil
}

// EgressIface returns the interface IP the stack would use for ip, by
// longest-prefix match over the real IPv4 table. This honors
// sing-box auto_route additions the same way `route print` shows them.
func EgressIface(ip string) (string, error) {
	dst := net.ParseIP(strings.TrimSpace(ip))
	if dst == nil {
		return "", fmt.Errorf("routing: bad ip %q", ip)
	}
	entries, err := ipv4Table()
	if err != nil {
		return "", err
	}
	best, ok := longestMatch(entries, dst)
	if !ok {
		return "", fmt.Errorf("routing: no route to %q", ip)
	}
	return best.Iface.String(), nil
}

// VerifyTUNDefault checks the stack's choice for a public IPv4 destination.
// Compare interface indices because multiple VPNs can use the same address
// and an adapter can have multiple addresses during startup.
func VerifyTUNDefault(tun string, expectTUN bool) error {
	if addr := net.ParseIP(tun); addr != nil {
		// Preserve support for callers supplying an interface IP directly.
		iface, err := EgressIface("8.8.8.8")
		if err != nil {
			return err
		}
		if (iface == addr.String()) != expectTUN {
			return fmt.Errorf("routing: egress via %q, TUN %q expected=%t", iface, tun, expectTUN)
		}
		return nil
	}
	return verifyNamedTUN(tun, expectTUN, platform.ActiveTunIndex, bestInterface)
}

func bestInterface() (uint32, error) {
	var index uint32
	err := windows.GetBestInterfaceEx(&windows.SockaddrInet4{Addr: [4]byte{8, 8, 8, 8}}, &index)
	return index, err
}

func verifyNamedTUN(tun string, expectTUN bool, lookup func(string) (uint32, error), best func() (uint32, error)) error {
	idx, err := lookup(tun)
	if err != nil {
		return fmt.Errorf("routing: lookup %q: %w", tun, err)
	}
	if idx == 0 {
		if expectTUN {
			return fmt.Errorf("routing: TUN %q missing or down", tun)
		}
		return nil
	}
	egress, err := best()
	if err != nil {
		return fmt.Errorf("routing: GetBestInterfaceEx: %w", err)
	}
	if expectTUN && egress != idx {
		return fmt.Errorf("routing: egress via interface %d, expected TUN %q (%d)", egress, tun, idx)
	}
	if !expectTUN && egress == idx {
		return fmt.Errorf("routing: egress unexpectedly via TUN %q", tun)
	}
	return nil
}

// TunAddress returns the first IPv4 unicast address of the active adapter.
func TunAddress(name string) (string, error) {
	idx, err := platform.ActiveTunIndex(name)
	if err != nil {
		return "", err
	}
	if idx == 0 {
		return "", fmt.Errorf("routing: TUN %q missing or down", name)
	}
	iface, err := net.InterfaceByIndex(int(idx))
	if err != nil {
		return "", err
	}
	addrs, err := iface.Addrs()
	if err != nil {
		return "", err
	}
	for _, addr := range addrs {
		if ip, ok := addr.(*net.IPNet); ok && ip.IP.To4() != nil && !ip.IP.IsUnspecified() {
			return ip.IP.String(), nil
		}
	}
	return "", fmt.Errorf("routing: no address on %q", name)
}

// ipv4Table fetches `route print -4` and parses it (see routetable.go).
func ipv4Table() ([]routeEntry, error) {
	out, err := runner.Run(context.Background(),
		"route", "print", "-4")
	if err != nil {
		return nil, fmt.Errorf("routing: route print: %w", err)
	}
	return parseIPv4Table(out)
}
