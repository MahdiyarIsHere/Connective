package configgen

import (
	"bytes"
	"connective/backend/internal/settings"
	"os"
	"os/exec"
	"testing"
)

func TestNetworkOverrides(t *testing.T) {
	s := mustParse(t, "vless://11111111-1111-4111-8111-111111111111@192.0.2.1:443?security=none#test")
	for _, mode := range []Mode{ModeGlobal, ModeRules, ModeIranDirect} {
		for _, dns := range []string{"custom", "system"} {
			for _, stack := range []string{"mixed", "system", "gvisor"} {
				a := settings.Advanced{Stack: stack, LANMode: "direct", BlockQUIC: true, DNSCacheSec: 120, IPStrategy: "prefer_ipv6", LocalDNS: "tls://dns.google", RemoteDNS: "https://dns.quad9.net/dns-query"}
				desktop, err := Generate(s, Options{Network: a, Mode: mode, DNSMode: dns, TunEnabled: true, LogLevel: "warn"})
				if err != nil {
					t.Fatal(err)
				}
				mobile, err := GenerateAndroid(s, AndroidOptions{Network: a, Mode: mode, DNSMode: dns, LogLevel: "warn"})
				if err != nil {
					t.Fatal(err)
				}
				for _, raw := range [][]byte{desktop, mobile} {
					for _, k := range []string{"prefer_ipv6", "rewrite_ttl", "reject", stack} {
						if !bytes.Contains(raw, []byte(k)) {
							t.Fatalf("missing %s: %s", k, raw)
						}
					}
					if dns == "custom" && (!bytes.Contains(raw, []byte("dns.quad9.net")) || bytes.Contains(raw, []byte("1.1.1.1")) || !bytes.Contains(raw, []byte("system-bootstrap"))) {
						t.Fatalf("unexpected resolver: %s", raw)
					}
					if bin := os.Getenv("CONNECTIVE_CHECK_SING_BOX"); bin != "" {
						cmd := exec.Command(bin, "check", "-c", "stdin")
						cmd.Stdin = bytes.NewReader(raw)
						if out, err := cmd.CombinedOutput(); err != nil {
							t.Fatalf("%s/%s/%s: %v %s", mode, dns, stack, err, out)
						}
					}
				}
			}
		}
	}
}
