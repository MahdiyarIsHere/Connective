package mobile

import (
	"context"
	"net"
	"time"

	"connective/backend/internal/logging"
)

// Resolve only the selected proxy. Keep the hostname for TLS and let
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
