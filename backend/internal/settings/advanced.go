package settings

import (
	"fmt"
	"net"
	"net/url"
	"strconv"
	"strings"
	"time"
)

// Zero values preserve the behavior of installations predating these options.
type Advanced struct {
	DisableRecovery   bool   `json:"disableRecovery"`
	ReconnectOnDrop   bool   `json:"reconnectOnDrop"`
	ReconnectSec      int    `json:"reconnectSec"`
	RetryLimit        int    `json:"retryLimit"`
	FailureThreshold  int    `json:"failureThreshold"`
	ConnectTimeoutSec int    `json:"connectTimeoutSec"`
	ResumeAfterSleep  bool   `json:"resumeAfterSleep"`
	TestRetries       int    `json:"testRetries"`
	DownloadMB        int    `json:"downloadMB"`
	DownloadURL       string `json:"downloadUrl"`
	MobileTimeout     int    `json:"mobileTimeout"`
	MobileWorkers     int    `json:"mobileWorkers"`
	MobileDownloadMB  int    `json:"mobileDownloadMB"`
	RemoteDNS         string `json:"remoteDns"`
	LocalDNS          string `json:"localDns"`
	IPStrategy        string `json:"ipStrategy"`
	DNSCacheSec       int    `json:"dnsCacheSec"`
	Stack             string `json:"stack"`
	AutoMTU           bool   `json:"autoMtu"`
	LANMode           string `json:"lanMode"`
	BlockQUIC         bool   `json:"blockQuic"`
	SubRoute          string `json:"subRoute"`
	KeepDuplicates    bool   `json:"keepDuplicates"`
	LogLevel          string `json:"logLevel"`
}

func (a Advanced) Threshold(fallback int) int {
	if a.FailureThreshold > 0 {
		return a.FailureThreshold
	}
	return fallback
}
func (a Advanced) RetryDelay(fallback time.Duration) time.Duration {
	if a.ReconnectSec > 0 {
		return time.Duration(a.ReconnectSec) * time.Second
	}
	return fallback
}
func (a Advanced) ConnectBudget() time.Duration {
	if a.ConnectTimeoutSec > 0 {
		return time.Duration(a.ConnectTimeoutSec) * time.Second
	}
	return 3 * time.Minute
}
func (a Advanced) CoreLogLevel() string {
	if a.LogLevel == "" {
		return "warn"
	}
	return a.LogLevel
}

// Resolver accepts a literal address or an explicit encrypted resolver URI.
func Resolver(raw string) (*url.URL, error) {
	if ip := net.ParseIP(raw); ip != nil {
		return &url.URL{Scheme: "udp", Host: net.JoinHostPort(raw, "53")}, nil
	}
	u, err := url.Parse(raw)
	if err != nil || u.Hostname() == "" || u.User != nil || u.RawQuery != "" || u.Fragment != "" || len(raw) > 512 ||
		(u.Scheme != "https" && u.Scheme != "tls") || (u.Scheme == "tls" && u.Path != "") {
		return nil, fmt.Errorf("use a DNS IP address, https://host/dns-query or tls://host")
	}
	if u.Port() != "" {
		if port, _ := strconv.Atoi(u.Port()); port < 1 || port > 65535 {
			return nil, fmt.Errorf("invalid DNS port")
		}
	}
	return u, nil
}

func validTestURL(raw string) bool {
	if raw == "" {
		return true
	}
	u, err := url.Parse(raw)
	if err != nil || len(raw) > 2048 || u.User != nil || u.Hostname() == "" || (u.Scheme != "http" && u.Scheme != "https") || strings.ContainsAny(raw, " \r\n") {
		return false
	}
	if u.Port() != "" {
		port, _ := strconv.Atoi(u.Port())
		return port > 0 && port <= 65535
	}
	return true
}

func (s Settings) CheckAdvanced() error {
	for _, raw := range []string{s.RemoteDNS, s.LocalDNS} {
		if raw != "" {
			if _, err := Resolver(raw); err != nil {
				return err
			}
		}
	}
	for _, raw := range []string{s.ConnectionTestURL, s.DownloadURL} {
		if !validTestURL(raw) {
			return fmt.Errorf("use an HTTP or HTTPS test URL without credentials")
		}
	}
	if s.KillSwitch && s.LANMode == "direct" {
		return fmt.Errorf("LAN bypass conflicts with the kill switch")
	}
	if s.ClashAPIPort != 0 && s.ClashAPIPort == s.MixedPort {
		return fmt.Errorf("controller and proxy ports must differ")
	}
	return nil
}

func (s *Settings) validateAdvanced() {
	for _, raw := range []*string{&s.ConnectionTestURL, &s.DownloadURL} {
		if !validTestURL(*raw) {
			*raw = ""
		}
	}
	limit := func(n *int, lo, hi int) {
		if *n < lo || *n > hi {
			*n = 0
		}
	}
	limit(&s.ReconnectSec, 1, 600)
	limit(&s.RetryLimit, 0, 100)
	limit(&s.FailureThreshold, 1, 10)
	limit(&s.ConnectTimeoutSec, 5, 180)
	limit(&s.TestRetries, 0, 5)
	limit(&s.DownloadMB, 1, 50)
	limit(&s.MobileTimeout, 500, 60000)
	limit(&s.MobileWorkers, 1, 50)
	limit(&s.MobileDownloadMB, 1, 50)
	limit(&s.DNSCacheSec, 1, 86400)
	choice := func(v *string, options ...string) {
		for _, o := range options {
			if *v == o {
				return
			}
		}
		*v = ""
	}
	choice(&s.IPStrategy, "ipv4_only", "ipv6_only", "prefer_ipv4", "prefer_ipv6")
	choice(&s.Stack, "system", "gvisor", "mixed")
	choice(&s.LANMode, "direct", "proxy")
	choice(&s.SubRoute, "vpn", "direct")
	choice(&s.LogLevel, "debug", "info", "warn", "error")
	if s.KillSwitch && s.LANMode == "direct" {
		s.LANMode = ""
	}
	for _, v := range []*string{&s.LocalDNS, &s.RemoteDNS} {
		if _, err := Resolver(*v); err != nil {
			*v = ""
		}
	}
}
