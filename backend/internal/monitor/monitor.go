// Package monitor watches connection health and the host network.
//
// Health: the active path is proven by fetching the connection-test URL
// through the mixed inbound (Hiddify's connectionTestUrl default) and by
// requiring the core process plus clash API to answer. Any failure means
// the path is down — "core process exists" is never equated with working
// Internet.
//
// Network changes: a poller snapshots interfaces + default route; on
// change the daemon re-verifies health and reconnects when broken
// (covers Wi-Fi↔Ethernet hops, sleep/wake, DHCP changes).
package monitor

import (
	"context"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"sort"
	"strings"
	"sync"
	"time"

	"connective/backend/internal/platform"
)

// ProbeURLs fetches each test URL through proxyURL concurrently and
// returns nil on the first success (cancelling the rest). Multiple
// URLs matter: a single probe target can be unreachable from a given
// network (IPv6-only hosts on IPv4-only upstreams, CDN blocks, slow
// cold DNS in TUN mode) without the tunnel being broken. Only
// all-failing means down. Probing in parallel keeps the wall-clock
// cost of a diverse URL set at ~one timeout instead of one timeout
// per URL (observed live: sequential 5s probes against two gstatic
// URLs timed out in TUN mode while the tunnel itself worked fine).
func ProbeURLs(ctx context.Context, proxyURL string, testURLs []string, timeout time.Duration) error {
	var urls []string
	for _, u := range testURLs {
		if u != "" {
			urls = append(urls, u)
		}
	}
	if len(urls) == 0 {
		return fmt.Errorf("no test url configured")
	}
	if len(urls) == 1 {
		return Probe(ctx, proxyURL, urls[0], timeout)
	}
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	type result struct {
		idx int
		err error
	}
	ch := make(chan result, len(urls))
	for i, u := range urls {
		go func(idx int, url string) {
			ch <- result{idx, Probe(ctx, proxyURL, url, timeout)}
		}(i, u)
	}
	errs := make([]string, len(urls))
	for range urls {
		r := <-ch
		if r.err == nil {
			return nil
		}
		errs[r.idx] = urls[r.idx] + ": " + r.err.Error()
	}
	return fmt.Errorf("all probes failed: %s", strings.Join(errs, "; "))
}

// Probe fetches testURL (directly or via proxyURL) and validates the
// answer: HTTP 204, or 2xx with a non-empty body. It is the same class
// of check both reference clients use (generate_204 / captive-portal
// URLs).
func Probe(ctx context.Context, proxyURL, testURL string, timeout time.Duration) error {
	if testURL == "" {
		return fmt.Errorf("no test url configured")
	}
	transport := http.DefaultTransport.(*http.Transport).Clone()
	if proxyURL != "" {
		proxy, err := url.Parse(proxyURL)
		if err != nil {
			return fmt.Errorf("bad proxy url: %w", err)
		}
		transport.Proxy = http.ProxyURL(proxy)
	} else {
		// Direct means direct: the cloned transport inherits
		// ProxyFromEnvironment from DefaultTransport, so an ambient
		// HTTP_PROXY would silently route a "direct" (TUN data-plane)
		// probe through the mixed inbound and prove nothing about
		// the TUN path. Force no proxy for the empty-proxyURL form.
		transport.Proxy = nil
	}
	client := &http.Client{Transport: transport, Timeout: timeout}
	// The cloned transport is per-probe: without this its idle
	// connections (and goroutines) pile up per health tick.
	defer transport.CloseIdleConnections()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, testURL, nil)
	if err != nil {
		return err
	}
	// Connectivity-check endpoints have a known response. Following a
	// portal redirect to its login page would turn a failed check into 200.
	expect204 := strings.HasSuffix(req.URL.Path, "/generate_204")
	if expect204 {
		client.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	}
	resp, err := client.Do(req)
	if err != nil {
		return fmt.Errorf("probe %s: %w", testURL, err)
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusNoContent {
		return nil
	}
	if !expect204 && resp.StatusCode >= 200 && resp.StatusCode < 300 {
		// Only the first byte is needed. Waiting for EOF delays healthy
		// streaming responses until the full timeout on every check.
		var first [1]byte
		if _, err := io.ReadFull(resp.Body, first[:]); err != nil {
			// An empty 2xx is how many captive portals answer
			// before auth: accepting it reads "healthy" with
			// no working path. (A portal serving an HTML login
			// page still passes — undetectable without an
			// expected-body config; 204 endpoints unaffected.)
			return fmt.Errorf("probe %s: empty %s body: %w", testURL, resp.Status, err)
		}
		return nil
	}
	return fmt.Errorf("probe %s: unexpected status %s", testURL, resp.Status)
}

// Snapshot captures the current network identity: up interfaces (name,
// MAC, addresses) plus the default-route table.
func Snapshot() (string, error) {
	ifaces, err := net.Interfaces()
	if err != nil {
		return "", err
	}
	var parts []string
	for _, iface := range ifaces {
		if iface.Flags&net.FlagUp == 0 {
			continue
		}
		// Exclude OUR tunnel interface: the watcher baseline is
		// taken post-connect, so the TUN appearing/flapping (or a
		// foreign VPN's adapter churning) altered the snapshot and
		// fired spurious network-change reconnects mid-session.
		// Underlying-network identity is what matters here.
		if iface.Name == platform.OwnTunName {
			continue
		}
		addrs, err := iface.Addrs()
		if err != nil {
			continue
		}
		var as []string
		for _, a := range addrs {
			as = append(as, a.String())
		}
		sort.Strings(as)
		parts = append(parts, iface.Name+"|"+iface.HardwareAddr.String()+"|"+strings.Join(as, ","))
	}
	sort.Strings(parts)
	routes, err := defaultRoutes()
	if err != nil {
		routes = "routes-unavailable"
	}
	return strings.Join(parts, ";") + "||" + routes, nil
}

// defaultRoutes is platform-specific (monitor_unix.go reads
// /proc/net/route; monitor_windows.go parses `route print -4`).
// It feeds change detection only: the exact string format differs
// per platform, but any default-route change must alter it.

// Watcher polls Snapshot and calls OnChange whenever it differs.
// Confirm sets how many consecutive differing polls are required before
// firing (default 1); 2+ debounces single-poll noise on busy machines.
type Watcher struct {
	Interval time.Duration
	Confirm  int
	Take     func() (string, error) // defaults to Snapshot
	OnChange func(before, after string)

	mu      sync.Mutex
	stop    chan struct{}
	stopped bool
}

// Start begins polling. The first snapshot is the baseline (no callback).
func (w *Watcher) Start() {
	w.mu.Lock()
	if w.stop != nil {
		w.mu.Unlock()
		return
	}
	w.stop = make(chan struct{})
	w.mu.Unlock()
	take := w.Take
	if take == nil {
		take = Snapshot
	}
	interval := w.Interval
	if interval <= 0 {
		interval = 5 * time.Second
	}
	confirm := w.Confirm
	if confirm <= 0 {
		confirm = 1
	}
	go func() {
		// Baseline must be a SUCCESSFUL snapshot: falling back to
		// "" on error made the first good snapshot look like a
		// network change and fired a spurious OnChange reconnect.
		var base string
		for {
			b, berr := take()
			if berr == nil {
				base = b
				break
			}
			select {
			case <-w.stop:
				return
			case <-time.After(interval):
			}
		}
		pending, rounds := "", 0
		tick := time.NewTicker(interval)
		defer tick.Stop()
		for {
			select {
			case <-w.stop:
				return
			case <-tick.C:
				cur, err := take()
				if err != nil {
					continue
				}
				if cur == base {
					pending, rounds = "", 0
					continue
				}
				if cur != pending {
					pending, rounds = cur, 1
				} else {
					rounds++
				}
				if rounds >= confirm {
					before := base
					base, pending, rounds = cur, "", 0
					if w.OnChange != nil {
						w.OnChange(before, cur)
					}
				}
			}
		}
	}()
}

// Stop halts polling (idempotent).
func (w *Watcher) Stop() {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.stopped || w.stop == nil {
		return
	}
	w.stopped = true
	close(w.stop)
}
