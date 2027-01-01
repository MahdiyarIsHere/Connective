// Package stats reads live traffic data from the core's experimental
// clash API (enabled by configgen when ClashPort > 0, on by default like
// Hiddify's enable-clash-api). All numbers come from the core; nothing
// is estimated or faked.
package stats

import (
	"connective/backend/internal/apps"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"regexp"
	"strings"
	"sync"
	"time"
)

// Totals is cumulative core traffic.
type Totals struct {
	Up   int64 `json:"uploadTotal"`
	Down int64 `json:"downloadTotal"`
}

// Snapshot is one traffic sample with session deltas computed by the caller.
type Snapshot struct {
	Up       int64
	Down     int64
	UpRate   int64 // bytes/s since last snapshot
	DownRate int64
	At       time.Time
}

// Client talks to the clash API controller.
type Client struct {
	BaseURL string // e.g. http://127.0.0.1:16756
	Secret  string
	http    *http.Client
}

// New creates a Client for 127.0.0.1:port.
func New(port int, secret string) *Client {
	return &Client{
		BaseURL: fmt.Sprintf("http://127.0.0.1:%d", port),
		Secret:  secret,
		http:    &http.Client{Timeout: 5 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }},
	}
}

var serviceHost = regexp.MustCompile(`^([a-z0-9][a-z0-9-]*\.)+[a-z][a-z0-9-]*$`)

// AppHosts returns only live HTTPS origins attributed to the requested app.
// The core's connection snapshot stays local. No URL paths or history.
func (c *Client) AppHosts(ctx context.Context, app string, android bool) ([]string, error) {
	raw, err := c.get(ctx, "/connections")
	if err != nil {
		return nil, err
	}
	var snapshot struct {
		Connections []struct {
			Metadata struct{ Host, ProcessPath, DestinationPort string }
		}
	}
	if err := json.Unmarshal(raw, &snapshot); err != nil {
		return nil, err
	}
	hosts := []string{}
	seen := map[string]bool{}
	for _, conn := range snapshot.Connections {
		m := conn.Metadata
		name := m.ProcessPath
		if i := strings.LastIndex(name, " ("); i >= 0 && strings.HasSuffix(name, ")") {
			name = name[:i]
		}
		if !android {
			name = apps.NormalizeAppID(name)
		}
		host := strings.TrimSuffix(strings.ToLower(m.Host), ".")
		if app == "" || name != app || m.DestinationPort != "443" || seen[host] || len(host) > 253 || !serviceHost.MatchString(host) || net.ParseIP(host) != nil || strings.HasSuffix(host, ".local") || strings.HasSuffix(host, ".localhost") {
			continue
		}
		seen[host] = true
		hosts = append(hosts, host)
		if len(hosts) == 32 {
			break
		}
	}
	return hosts, nil
}

func (c *Client) get(ctx context.Context, path string) ([]byte, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, c.BaseURL+path, nil)
	if err != nil {
		return nil, err
	}
	if c.Secret != "" {
		req.Header.Set("Authorization", "Bearer "+c.Secret)
	}
	resp, err := c.http.Do(req)
	if err != nil {
		return nil, fmt.Errorf("clash api %s: %w", path, err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("clash api %s: %s", path, resp.Status)
	}
	return io.ReadAll(io.LimitReader(resp.Body, 8<<20))
}

// Totals returns cumulative upload/download from GET /connections.
func (c *Client) Totals(ctx context.Context) (Totals, error) {
	raw, err := c.get(ctx, "/connections")
	if err != nil {
		return Totals{}, err
	}
	var body struct {
		Totals
	}
	if err := json.Unmarshal(raw, &body); err != nil {
		return Totals{}, fmt.Errorf("clash api /connections: %w", err)
	}
	return body.Totals, nil
}

// Tracker turns Totals polls into per-second snapshots. Sample is
// called concurrently (1s stats loop + stats.get handler): the
// last/lastAt pair is mutex-guarded so concurrent samples cannot
// interleave into negative or double-counted deltas.
type Tracker struct {
	mu     sync.Mutex
	client *Client
	last   Totals
	lastAt time.Time
}

// NewTracker creates a Tracker.
func NewTracker(client *Client) *Tracker { return &Tracker{client: client} }

// Sample polls once and returns rates since the previous sample.
func (t *Tracker) Sample(ctx context.Context) (Snapshot, error) {
	now := time.Now()
	tot, err := t.client.Totals(ctx)
	if err != nil {
		return Snapshot{}, err
	}
	t.mu.Lock()
	defer t.mu.Unlock()
	snap := Snapshot{Up: tot.Up, Down: tot.Down, At: now}
	if !t.lastAt.IsZero() {
		dt := now.Sub(t.lastAt).Seconds()
		if dt > 0 {
			// Counter reset (core restart): negative deltas clamp
			// to a 0 rate instead of reporting backwards traffic;
			// the new totals become the baseline below.
			if tot.Up >= t.last.Up {
				snap.UpRate = int64(float64(tot.Up-t.last.Up) / dt)
			}
			if tot.Down >= t.last.Down {
				snap.DownRate = int64(float64(tot.Down-t.last.Down) / dt)
			}
		}
	}
	t.last, t.lastAt = tot, now
	return snap, nil
}
