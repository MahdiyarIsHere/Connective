package mobile

import (
	"context"
	"net"
	"sync"
	"time"

	"connective/backend/internal/logging"
)

// Share a single DNS budget across the selected server and all app routes.
// A slow resolver must not add five seconds per assignment to a connect.
func serverPins(ctx context.Context, hosts []string, lookup func(context.Context, string, string) ([]net.IP, error), log *logging.Logger) map[string]string {
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	seen := make(map[string]bool)
	pins := make(map[string]string)
	var wg sync.WaitGroup
	var mu sync.Mutex
	jobs := make(chan string, len(hosts))
	for _, host := range hosts {
		if !seen[host] {
			seen[host] = true
			jobs <- host
		}
	}
	close(jobs)
	for range min(6, len(seen)) {
		wg.Go(func() {
			for host := range jobs {
				if ctx.Err() != nil {
					return
				}
				if ip := serverPin(ctx, host, lookup, log)[host]; ip != "" {
					mu.Lock()
					pins[host] = ip
					mu.Unlock()
				}
			}
		})
	}
	wg.Wait()
	return pins
}

// Keep the hostname for TLS and let
// sing-box use its bootstrap resolver if the pre-connect lookup fails.
func serverPin(ctx context.Context, host string, lookup func(context.Context, string, string) ([]net.IP, error), log *logging.Logger) map[string]string {
	if host == "" || net.ParseIP(host) != nil {
		return nil
	}
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	ips, err := lookup(ctx, "ip", host)
	if err != nil || len(ips) == 0 {
		log.Warn("mobile: cannot resolve %q, keeping hostname: %v", logging.Redact(host), err)
		return nil
	}
	pick := ips[0]
	for _, ip := range ips {
		if v4 := ip.To4(); v4 != nil {
			pick = v4
			break
		}
	}
	return map[string]string{host: pick.String()}
}
