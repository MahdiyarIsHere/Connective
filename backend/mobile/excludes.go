package mobile

import (
	"context"
	"net"
	"net/netip"
	"sync"
	"time"

	"connective/backend/internal/logging"
	"connective/backend/internal/servers"
)

// tunExcludeAddrs renders route_exclude_address entries for the Android
// TUN inbound: one IP prefix per VPN server endpoint, so the core's own
// server-bound sockets cannot loop back into the TUN.
//
// Loopback endpoints (127.0.0.0/8, ::1 — a literal loopback server or a
// name resolving to one) are skipped loudly: Android's
// VpnService.Builder rejects every loopback route/exclusion with
// IllegalArgumentException("Bad address") (check() in VpnService.java),
// which gomobile surfaces bare as "configure tun interface: Bad
// address" and aborts the connect. Loopback never enters the TUN, so
// skipping loses nothing. The configgen and Kotlin layers filter
// again (defense in depth).
//
// sing-box types route_exclude_address as []netip.Prefix — hostnames
// are rejected at config decode (2026-10-02 on-device failure:
// ParsePrefix("www.gov.ua"): no '/'). This mirrors the desktop daemon
// (tunExcludes in cmd/connectived): literal IPs become /32 (v4) or
// /128 (v6); hostnames are resolved to A/AAAA records with a bounded
// timeout; unresolvable names are skipped loudly (the Kotlin
// autoDetectInterfaceControl protect() remains the primary anti-loop
// mechanism, so a skipped exclusion degrades protection, it never
// fails the connect).
func tunExcludeAddrs(list []*servers.Server, log *logging.Logger) []string {
	seen := map[string]bool{}
	var out []string
	add := func(cidr string) {
		if p, err := netip.ParsePrefix(cidr); err == nil && p.Addr().IsLoopback() {
			log.Warn("mobile: exclude addrs: skipping loopback endpoint %s (Android Builder rejects loopback routes)", cidr)
			return
		}
		if !seen[cidr] {
			seen[cidr] = true
			out = append(out, cidr)
		}
	}
	for _, s := range list {
		if s == nil || s.Address == "" {
			continue
		}
		ips, err := lookupServerIPs(context.Background(), s.Address)
		if err != nil {
			log.Warn("mobile: exclude addrs: cannot resolve %q, skipping server exclusion: %v",
				logging.Redact(s.Address), err)
			continue
		}
		for _, ip := range ips {
			if v4 := ip.To4(); v4 != nil {
				add(v4.String() + "/32")
			} else {
				add(ip.String() + "/128")
			}
		}
	}
	return out
}

// lookupIP is the injectable resolver seam: production uses the Go
// default resolver; tests substitute a fake so exclusion/pin logic
// is covered without real DNS (the old tests relied on a real
// NXDOMAIN for nonexistent-host.invalid — network-dependent).
var lookupIP = func(ctx context.Context, network, host string) ([]net.IP, error) {
	return net.DefaultResolver.LookupIP(ctx, network, host)
}

// lookupServerIPs resolves one server address to IPs: literals pass
// through as a single-element list, hostnames resolve with a bounded
// timeout (pre-connect, via the Go resolver on the underlying
// network — the same resolution the IP pins below rely on).
func lookupServerIPs(ctx context.Context, address string) ([]net.IP, error) {
	if ip := net.ParseIP(address); ip != nil {
		return []net.IP{ip}, nil
	}
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	return lookupIP(ctx, "ip", address)
}

// serverIPPins maps each hostname server address to one resolved IP
// (first IPv4 preferred, else first IPv6) for pinning into the
// generated outbound config (configgen AndroidOptions.ServerPins).
//
// Why: after the TUN is up, sing-box resolves the proxy server's
// hostname via the platform local-dns transport (route
// default_domain_resolver) on the underlying network's DNS servers.
// Those answers are not reliable in the field — on-device
// 2026-12-10 the router/carrier DNS returned NOERROR-with-SOA empty
// answers for tr3.amirmci.com, so every proxy dial failed at
// resolution, proxy-dns (DoT via proxy) stalled with it, and traffic
// verification died on DNS timeouts despite a healthy TUN. Pinning
// the IP resolved pre-connect (when the Go resolver demonstrably
// works — the same pass that fills route_exclude_address) removes
// that dependency; TLS/Reality server_name keeps the hostname.
// Unresolvable names get no pin (hostname stays, old behavior).
// Literal-IP servers need no pin and are skipped.
func serverIPPins(list []*servers.Server, log *logging.Logger) map[string]string {
	pins := map[string]string{}
	for _, s := range list {
		if s == nil || s.Address == "" || net.ParseIP(s.Address) != nil {
			continue
		}
		if _, done := pins[s.Address]; done {
			continue
		}
		ips, err := lookupServerIPs(context.Background(), s.Address)
		if err != nil {
			log.Warn("mobile: server pin: cannot resolve %q, keeping hostname: %v",
				logging.Redact(s.Address), err)
			continue
		}
		pick := ""
		for _, ip := range ips {
			if v4 := ip.To4(); v4 != nil {
				pick = v4.String()
				break
			}
		}
		if pick == "" && len(ips) > 0 {
			pick = ips[0].String()
		}
		if pick != "" {
			pins[s.Address] = pick
		}
	}
	return pins
}

// resolveAll resolves each unique server address once, in parallel,
// under one overall deadline, so connect time no longer scales
// linearly with the server count (sequential 5s lookups, twice:
// excludes then pins, could eat the whole 120s UI budget alone).
func resolveAll(ctx context.Context, list []*servers.Server, log *logging.Logger) map[string][]net.IP {
	uniq := map[string]bool{}
	var addrs []string
	for _, s := range list {
		if s == nil || s.Address == "" || uniq[s.Address] {
			continue
		}
		uniq[s.Address] = true
		addrs = append(addrs, s.Address)
	}
	out := make(map[string][]net.IP, len(addrs))
	var mu sync.Mutex
	var wg sync.WaitGroup
	sem := make(chan struct{}, 16)
	for _, addr := range addrs {
		wg.Add(1)
		go func(addr string) {
			defer wg.Done()
			sem <- struct{}{}
			defer func() { <-sem }()
			ips, err := lookupServerIPs(ctx, addr)
			if err != nil {
				log.Warn("mobile: cannot resolve %q, skipping exclusion/pin: %v",
					logging.Redact(addr), err)
				return
			}
			mu.Lock()
			out[addr] = ips
			mu.Unlock()
		}(addr)
	}
	wg.Wait()
	return out
}

// excludeAddrsAndPins computes route exclusions and IP pins from a
// single parallel resolution pass.
func excludeAddrsAndPins(ctx context.Context, list []*servers.Server, log *logging.Logger) ([]string, map[string]string) {
	resolved := resolveAll(ctx, list, log)
	seen := map[string]bool{}
	var exclude []string
	pins := map[string]string{}
	for _, s := range list {
		if s == nil || s.Address == "" {
			continue
		}
		ips := resolved[s.Address]
		for _, ip := range ips {
			cidr := ip.String() + "/128"
			if v4 := ip.To4(); v4 != nil {
				cidr = v4.String() + "/32"
			}
			if p, err := netip.ParsePrefix(cidr); err == nil && p.Addr().IsLoopback() {
				log.Warn("mobile: exclude addrs: skipping loopback endpoint %s (Android Builder rejects loopback routes)", cidr)
				continue
			}
			if !seen[cidr] {
				seen[cidr] = true
				exclude = append(exclude, cidr)
			}
		}
		if net.ParseIP(s.Address) != nil {
			continue
		}
		if _, done := pins[s.Address]; done {
			continue
		}
		pick := ""
		for _, ip := range ips {
			if v4 := ip.To4(); v4 != nil {
				pick = v4.String()
				break
			}
		}
		if pick == "" && len(ips) > 0 {
			pick = ips[0].String()
		}
		if pick != "" {
			pins[s.Address] = pick
		}
	}
	return exclude, pins
}
