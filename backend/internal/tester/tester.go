// Package tester measures individual proxy configurations without changing
// the selected server or starting a second VPN.
package tester

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"strings"
	"sync"
	"time"

	"connective/backend/internal/servers"
	"connective/backend/internal/settings"
	"github.com/sagernet/sing/common"
	M "github.com/sagernet/sing/common/metadata"
)

const (
	Delay    = "delay"
	Download = "download"
	Services = "services"
	maxBytes = 10_000_000
)

var ErrUplink = errors.New("test uplink unavailable")

type Request struct {
	Cellular  bool     `json:"cellular"`
	ServerIDs []string `json:"serverIds"`
	Mode      string   `json:"mode"`
	RunID     string   `json:"runId"`
	Checks    []Check  `json:"checks"`
}

type Result struct {
	Server *servers.Server
	Mode   string
	Value  int64
	Err    error
	Checks []Observation
}

// Apply leaves the other measurement intact. A blocked local socket is
// inconclusive and says nothing about the remote configuration.
func (r Result) Apply(s *servers.Server) {
	if r.Mode == Services || errors.Is(r.Err, ErrUplink) || !s.SameOutbound(r.Server) {
		return
	}
	value := r.Value
	if r.Err != nil {
		value = -1
	}
	if r.Mode == Download {
		s.DownloadBps = value
		return
	}
	s.RealDelay, s.LatencyMs, s.LastTest = true, value, time.Now()
	switch {
	case value < 0:
		s.Health = servers.HealthUnhealthy
	case value > 2500:
		s.Health = servers.HealthDegraded
	default:
		s.Health = servers.HealthHealthy
	}
}

// Discard endpoint-only TCP measurements on upgrade.
func ResetLegacy(list []*servers.Server) {
	for _, s := range list {
		if !s.RealDelay {
			s.LatencyMs, s.Health, s.LastTest = -1, servers.HealthUnknown, time.Time{}
		}
	}
}

// Runner is owned by the engine. Start, Cancel and callbacks all use its
// server-list lock. A new request retires the previous generation before
// any more results can be applied.
type Runner struct {
	cancel     context.CancelFunc
	generation uint64
	runID      string
}

// CancelRun scopes a user stop to the run they saw. An empty ID keeps the
// legacy stop-all behavior. Callers hold the same lock used by Start.
func (b *Runner) CancelRun(id string) {
	if id == "" || id == b.runID {
		b.Cancel()
	}
}

func (b *Runner) Cancel() {
	if b.cancel != nil {
		b.cancel()
	}
}

func (req Request) effectiveSettings(st settings.Settings) settings.Settings {
	if req.Cellular {
		if st.MobileTimeout > 0 {
			st.TestTimeoutMs = st.MobileTimeout
		}
		if st.MobileWorkers > 0 {
			st.TestConcurrency = st.MobileWorkers
		}
		if st.MobileDownloadMB > 0 {
			st.DownloadMB = st.MobileDownloadMB
		}
	}
	return st
}

func (b *Runner) Start(mu *sync.Mutex, req Request, list *[]*servers.Server, st settings.Settings, control Control, emit func(string, any), save func()) error {
	st = req.effectiveSettings(st)
	if req.Mode == "" {
		req.Mode = Delay
	}
	if req.Mode == Services {
		if err := validateChecks(req.Checks); err != nil {
			return err
		}
	} else if req.Mode != Delay && req.Mode != Download {
		return fmt.Errorf("unknown test mode %q", req.Mode)
	}
	want := make(map[string]bool, len(req.ServerIDs))
	for _, id := range req.ServerIDs {
		want[id] = true
	}
	var targets []*servers.Server
	for _, s := range *list {
		if len(want) == 0 || want[s.ID] {
			copy := *s
			targets = append(targets, &copy)
		}
	}
	b.Cancel()
	b.generation++
	gen := b.generation
	ctx, cancel := context.WithCancel(context.Background())
	b.cancel = cancel
	b.runID = req.RunID
	go func() {
		defer cancel()
		changed := false
		for r := range run(ctx, targets, req.Mode, st, control, req.Checks...) {
			mu.Lock()
			if ctx.Err() == nil && gen == b.generation {
				for _, s := range *list {
					if s.ID != r.Server.ID {
						continue
					}
					if !s.SameOutbound(r.Server) {
						break // edited or replaced while the test was in flight
					}
					if req.Mode == Services {
						emit("event.service", map[string]any{"serverId": s.ID, "runId": req.RunID, "checks": r.Checks})
						break
					}
					r.Apply(s)
					changed = true
					emit("event.health", map[string]any{"serverId": s.ID, "latencyMs": s.LatencyMs, "health": s.Health, "downloadBps": s.DownloadBps, "runId": req.RunID})
					break
				}
			}
			mu.Unlock()
		}
		mu.Lock()
		defer mu.Unlock()
		if changed {
			save()
		}
		if gen != b.generation {
			return
		}
		b.cancel = nil
		b.runID = ""
		// Repair missed health events on a busy bridge, but never let a
		// queued snapshot from an old test overwrite a newer run.
		if changed {
			snapshot := make([]servers.Server, len(*list))
			for i, s := range *list {
				snapshot[i] = *s
			}
			emit("event.testSnapshot", map[string]any{"runId": req.RunID, "servers": snapshot})
		}
		emit("event.testsDone", map[string]string{"runId": req.RunID})
	}()
	return nil
}

func run(ctx context.Context, list []*servers.Server, mode string, st settings.Settings, control Control, checks ...Check) <-chan Result {
	out := make(chan Result)
	workers := min(max(st.TestConcurrency, 1), 50, len(list))
	timeout := time.Duration(st.TestTimeoutMs) * time.Millisecond
	if timeout <= 0 {
		timeout = 5 * time.Second
	}
	url := st.ConnectionTestURL
	limit := int64(maxBytes)
	if mode == Download {
		if st.DownloadMB > 0 {
			limit = int64(st.DownloadMB) * 1_000_000
		}
		workers, timeout, url = 1, max(timeout, 10*time.Second), st.DownloadURL
		if url == "" {
			url = fmt.Sprintf("https://speed.cloudflare.com/__down?bytes=%d", limit)
		}
	}
	jobs := make(chan *servers.Server)
	var wg sync.WaitGroup
	for range workers {
		wg.Go(func() {
			for s := range jobs {
				if ctx.Err() != nil {
					return
				}
				result := Result{Server: s, Mode: mode}
				if mode == Services {
					for _, check := range checks {
						if ctx.Err() != nil {
							return
						}
						result.Checks = append(result.Checks, observe(ctx, s, check, timeout, control))
					}
				} else {
					for attempt := 0; ; attempt++ {
						result.Value, result.Err = measureLimited(ctx, s, mode, url, timeout, control, limit)
						if attempt >= st.TestRetries || result.Err == nil || ctx.Err() != nil || errors.Is(result.Err, ErrUplink) {
							break
						}
					}
				}
				select {
				case out <- result:
				case <-ctx.Done():
					return
				}
			}
		})
	}
	go func() {
		defer close(out)
		defer wg.Wait()
		defer close(jobs)
		for _, s := range list {
			select {
			case jobs <- s:
			case <-ctx.Done():
				return
			}
		}
	}()
	return out
}

func measure(parent context.Context, s *servers.Server, mode, url string, timeout time.Duration, control Control) (int64, error) {
	return measureLimited(parent, s, mode, url, timeout, control, maxBytes)
}

func proxyClient(ctx context.Context, s *servers.Server, control Control) (*http.Client, func(), error) {
	proxy, err := newOutbound(ctx, s, control)
	if err != nil {
		return nil, nil, err
	}
	tr := &http.Transport{
		MaxResponseHeaderBytes: 64 << 10,
		DisableCompression:     true,
		DialContext: func(_ context.Context, network, addr string) (net.Conn, error) {
			// net/http detaches its dial context from cancellation. Use the
			// shared deadline for the entire probe, including TLS and DNS.
			return proxy.DialContext(ctx, network, M.ParseSocksaddr(addr))
		},
	}
	client := &http.Client{Transport: tr, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	return client, func() { tr.CloseIdleConnections(); common.Close(proxy) }, nil
}

func measureLimited(parent context.Context, s *servers.Server, mode, url string, timeout time.Duration, control Control, limit int64) (int64, error) {
	ctx, cancel := context.WithTimeout(parent, timeout)
	defer cancel()
	client, closeProxy, err := proxyClient(ctx, s, control)
	if err != nil {
		return -1, err
	}
	defer closeProxy()
	if mode == Download {
		return download(ctx, client, url, limit)
	}
	// v2rayNG's MeasureOutboundDelay keeps the fastest of two GETs on
	// the same transport, including a warm connection when available.
	best := int64(-1)
	for range 2 {
		if ctx.Err() != nil {
			break
		}
		start := time.Now()
		err = probe(ctx, client, url)
		if err == nil {
			ms := time.Since(start).Milliseconds()
			if best < 0 || ms < best {
				best = ms
			}
		}
	}
	if parent.Err() != nil {
		return -1, parent.Err()
	}
	if best >= 0 {
		return best, nil
	}
	if err == nil {
		err = ctx.Err()
	}
	return -1, err
}

func probe(ctx context.Context, client *http.Client, url string) error {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return err
	}
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusNoContent {
		return nil
	}
	if resp.StatusCode != http.StatusOK || strings.HasSuffix(req.URL.Path, "/generate_204") {
		return fmt.Errorf("unexpected probe response %s", resp.Status)
	}
	n, err := io.Copy(io.Discard, io.LimitReader(resp.Body, 64<<10))
	if err == nil && n == 0 {
		return io.ErrUnexpectedEOF
	}
	return err
}

func download(ctx context.Context, client *http.Client, url string, limit int64) (int64, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return -1, err
	}
	req.Header.Set("Cache-Control", "no-cache")
	resp, err := client.Do(req)
	if err != nil {
		return -1, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK || strings.HasPrefix(strings.ToLower(resp.Header.Get("Content-Type")), "text/html") {
		return -1, fmt.Errorf("unexpected download response %s", resp.Status)
	}
	start := time.Now()
	n, err := io.Copy(io.Discard, io.LimitReader(resp.Body, limit))
	elapsed := time.Since(start)
	// A slow but sustained transfer can reach the time cap before 10 MB.
	if err != nil && !errors.Is(ctx.Err(), context.DeadlineExceeded) {
		return -1, err
	}
	if n < 32<<10 || elapsed <= 0 {
		return -1, io.ErrUnexpectedEOF
	}
	return int64(float64(n) / elapsed.Seconds()), nil
}
