package tester

import (
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"
	"time"

	"connective/backend/internal/servers"
)

// Never echo a destination, its query or the response body into events/logs.
type Check struct {
	URL    string `json:"url"`
	Marker string `json:"marker,omitempty"`
}
type Observation struct {
	State  string `json:"state"`
	Status int    `json:"status,omitempty"`
	Ms     int64  `json:"ms"`
}

func validateChecks(checks []Check) error {
	if len(checks) == 0 || len(checks) > 8 {
		return fmt.Errorf("pick 1–8 service endpoints")
	}
	for _, check := range checks {
		u, err := url.ParseRequestURI(check.URL)
		if err != nil || len(check.URL) > 2048 || len(check.Marker) > 128 || u.User != nil || (u.Scheme != "https" && u.Scheme != "http") || u.Hostname() == "" || strings.Contains(check.URL, "#") {
			return fmt.Errorf("enter an HTTP or HTTPS URL without credentials or a fragment")
		}
		host := strings.ToLower(strings.TrimSuffix(u.Hostname(), "."))
		ip := net.ParseIP(host)
		if !strings.Contains(host, ".") && ip == nil || strings.HasSuffix(host, ".local") || strings.HasSuffix(host, ".localhost") || strings.Contains(host, "%") || ip != nil && (!ip.IsGlobalUnicast() || ip.IsPrivate()) {
			return fmt.Errorf("use a public service address")
		}
	}
	return nil
}

func observe(parent context.Context, s *servers.Server, check Check, timeout time.Duration, control Control) (obs Observation) {
	start := time.Now()
	defer func() { obs.Ms = time.Since(start).Milliseconds() }()
	ctx, cancel := context.WithTimeout(parent, timeout)
	defer cancel()
	client, closeProxy, err := proxyClient(ctx, s, control)
	if err != nil {
		obs.State = "config"
		return
	}
	defer closeProxy()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, check.URL, nil)
	if err != nil {
		obs.State = "invalid"
		return
	}
	req.Header.Set("Cache-Control", "no-cache")
	resp, err := client.Do(req)
	if err != nil {
		var cert *tls.CertificateVerificationError
		switch {
		case errors.Is(err, ErrUplink):
			obs.State = "uplink"
		case ctx.Err() != nil:
			obs.State = "timeout"
		case errors.As(err, &cert):
			obs.State = "certificate"
		default:
			obs.State = "failed"
		}
		return
	}
	defer resp.Body.Close()
	return inspectResponse(resp, check.Marker)
}

func inspectResponse(resp *http.Response, marker string) Observation {
	obs := Observation{Status: resp.StatusCode, State: "http"}
	if resp.StatusCode != http.StatusOK {
		return obs
	}
	data, err := io.ReadAll(io.LimitReader(resp.Body, 128<<10))
	body := strings.ToLower(strings.TrimSpace(string(data)))
	switch {
	case err != nil || len(body) == 0:
		obs.State = "empty"
	case strings.Contains(body, "<title>just a moment") || strings.Contains(body, "<title>access denied") || strings.Contains(body, "<title>attention required") || strings.Contains(body, "cf-chl-"):
		obs.State = "challenge"
	case strings.TrimSpace(marker) == "":
		obs.State = "response"
	case !strings.Contains(body, strings.ToLower(strings.TrimSpace(marker))):
		obs.State = "mismatch"
	case resp.TLS == nil || len(resp.TLS.VerifiedChains) == 0:
		obs.State = "response"
	default:
		obs.State = "matched"
	}
	return obs
}
