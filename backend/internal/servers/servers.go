// Package servers defines Connective's server data model and share-link
// parsing/generation.
//
// The model is informed by studying v2rayN's ProfileItem
// (Models/Entities/ProfileItem.cs plus ProtocolExtraItem and
// TransportExtraItem) and Hiddify's sing-box profile handling, but every
// line here is an independent implementation. No reference source is
// copied: both Hiddify (GPLv3 + additional conditions) and v2rayN (GPLv3)
// are inspected for behavior only. See REFERENCE_IMPLEMENTATION_NOTES.md.
package servers

import (
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"time"
)

// Protocol is a proxy protocol supported by the underlying core.
type Protocol string

const (
	ProtocolVLESS       Protocol = "vless"
	ProtocolVMess       Protocol = "vmess"
	ProtocolTrojan      Protocol = "trojan"
	ProtocolShadowsocks Protocol = "shadowsocks"
	ProtocolSocks       Protocol = "socks"
	ProtocolWireGuard   Protocol = "wireguard"
	ProtocolHysteria2   Protocol = "hysteria2"
	ProtocolTUIC        Protocol = "tuic"
)

// Transport is a stream transport.
type Transport string

const (
	TransportTCP  Transport = "tcp"
	TransportWS   Transport = "ws"
	TransportGRPC Transport = "grpc"
	TransportH2   Transport = "h2"
	TransportHTTP Transport = "http"
	TransportQUIC Transport = "quic"
)

// Security is the transport security layer.
type Security string

const (
	SecurityNone    Security = "none"
	SecurityTLS     Security = "tls"
	SecurityReality Security = "reality"
)

// Health describes the last known health of a server.
type Health string

const (
	HealthUnknown   Health = "unknown"
	HealthHealthy   Health = "healthy"
	HealthDegraded  Health = "degraded"
	HealthUnhealthy Health = "unhealthy"
)

// Server is the canonical Connective server record. Remote subscription
// data and local user metadata live in the same struct but are merged
// carefully on subscription refresh: local fields (Favorite, custom Name
// edits) are preserved. See subscriptions.Merge.
type Server struct {
	// Identity.
	ID   string `json:"id"`
	Name string `json:"name"`
	// Remark is the subscription link fragment (the provider's server
	// remark), preserved verbatim including flag/⭐/♾️ markers. Name keeps
	// the historical full label (custom remark or address fallback); the
	// UI prefers Remark so a hostname never replaces a real remark.
	Remark         string `json:"remark,omitempty"`
	SubscriptionID string `json:"subscriptionId,omitempty"`

	// Endpoint.
	Address string `json:"address"`
	Port    int    `json:"port"`

	// Protocol core.
	Protocol  Protocol  `json:"protocol"`
	Transport Transport `json:"transport"`
	Security  Security  `json:"security"`

	// Auth / crypto.
	UUID      string `json:"uuid,omitempty"`      // vless/vmess id
	Password  string `json:"password,omitempty"`  // trojan/ss password
	Method    string `json:"method,omitempty"`    // shadowsocks method
	Flow      string `json:"flow,omitempty"`      // vless flow (xtls-rprx-vision, ...)
	PublicKey string `json:"publicKey,omitempty"` // reality pbk
	ShortID   string `json:"shortId,omitempty"`   // reality sid

	// TLS / transport details.
	SNI         string `json:"sni,omitempty"`
	Fingerprint string `json:"fingerprint,omitempty"`
	ALPN        string `json:"alpn,omitempty"`
	Path        string `json:"path,omitempty"`        // ws/h2/http path
	Host        string `json:"host,omitempty"`        // ws host header
	ServiceName string `json:"serviceName,omitempty"` // grpc service name

	// Classification.
	Country string   `json:"country,omitempty"`
	Tags    []string `json:"tags,omitempty"`

	// Local user metadata (never overwritten by subscription refresh).
	Favorite   bool   `json:"favorite"`
	CustomName string `json:"customName,omitempty"`

	// Test results (updated by the tester, cached in persistence).
	LatencyMs   int64     `json:"latencyMs"`             // -1 means never tested
	RealDelay   bool      `json:"realDelay,omitempty"`   // identifies measurements made through the config
	DownloadBps int64     `json:"downloadBps,omitempty"` // bytes/sec, 0 untested, -1 failed
	LastTest    time.Time `json:"lastTest,omitempty"`
	Health      Health    `json:"health"`
}

// CopyTestsFrom keeps measurements only for an unchanged outbound.
func (s *Server) CopyTestsFrom(old *Server) {
	if !s.SameOutbound(old) {
		s.LatencyMs, s.Health, s.LastTest = -1, HealthUnknown, time.Time{}
		s.RealDelay, s.DownloadBps = false, 0
		return
	}
	s.LatencyMs, s.Health, s.LastTest = old.LatencyMs, old.Health, old.LastTest
	s.RealDelay, s.DownloadBps = old.RealDelay, old.DownloadBps
}

func (s *Server) SameOutbound(old *Server) bool {
	return s.outboundKey() == old.outboundKey()
}

func (s *Server) outboundKey() [4]string {
	return [4]string{s.Key(), s.SNI, s.ALPN, s.Fingerprint}
}

// DisplayName returns the user-visible name: the local custom name, then
// the subscription remark exactly as the provider sent it, then the stored
// name, and finally the endpoint host when no remark exists.
func (s *Server) DisplayName() string {
	if s.CustomName != "" {
		return s.CustomName
	}
	if s.Remark != "" {
		return s.Remark
	}
	if s.Name != "" {
		return s.Name
	}
	return s.Address
}

// Tested reports whether the server has ever produced a test result.
func (s *Server) Tested() bool { return s.LatencyMs >= 0 }

// Validate checks structural invariants. It treats all imported data as
// untrusted input: addresses, ports and enum values are verified before
// the server is stored or rendered into a core configuration.
func (s *Server) Validate() error {
	if s.Address == "" {
		return fmt.Errorf("server %q: empty address", s.Name)
	}
	if s.Port < 1 || s.Port > 65535 {
		return fmt.Errorf("server %q: port %d out of range", s.Name, s.Port)
	}
	switch s.Protocol {
	case ProtocolVLESS, ProtocolVMess, ProtocolTrojan,
		ProtocolShadowsocks, ProtocolSocks, ProtocolWireGuard,
		ProtocolHysteria2, ProtocolTUIC:
	default:
		return fmt.Errorf("server %q: unsupported protocol %q", s.Name, s.Protocol)
	}
	switch s.Transport {
	case "", TransportTCP, TransportWS, TransportGRPC,
		TransportH2, TransportHTTP, TransportQUIC:
	default:
		return fmt.Errorf("server %q: unsupported transport %q", s.Name, s.Transport)
	}
	switch s.Security {
	case "", SecurityNone, SecurityTLS, SecurityReality:
		return nil
	default:
		return fmt.Errorf("server %q: unsupported security %q", s.Name, s.Security)
	}
}

// Key returns a stable dedup identity for a server: protocol,
// endpoint, authentication AND the wire-shape fields that make two
// records actually different servers (transport, security, path/host/
// serviceName, flow, Reality key material). The previous key
// (protocol|address|port|auth|method) conflated e.g. a ws+xhttp or
// reality-rotated record with its predecessor, so Merge preserved
// ID/favorite/custom-name/test-result onto a DIFFERENT server.
// Two records with the same key describe the same remote server,
// even if display names differ. Display-only fields (name, country,
// remark, SNI) are deliberately excluded: providers rotate them
// without changing the server itself.
func (s *Server) Key() string {
	auth := s.UUID
	if auth == "" {
		auth = s.Password
	}
	// Wire-shape discriminator: path/host/serviceName only matter for
	// the transports that use them, but including them always is
	// stable (they are empty for plain TCP records).
	return string(s.Protocol) + "|" + s.Address + "|" +
		fmt.Sprint(s.Port) + "|" + auth + "|" + s.Method + "|" +
		string(s.Transport) + "|" + string(s.Security) + "|" +
		s.Path + "|" + s.Host + "|" + s.ServiceName + "|" +
		s.Flow + "|" + s.PublicKey + "|" + s.ShortID
}

// NewID generates a random server ID.
func NewID() string {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		panic("crypto/rand failed: " + err.Error())
	}
	return hex.EncodeToString(b[:])
}

// Normalize fills defaults for a freshly parsed or created server.
func (s *Server) Normalize() {
	if s.ID == "" {
		s.ID = NewID()
	}
	if s.Transport == "" {
		s.Transport = TransportTCP
	}
	if s.Security == "" {
		s.Security = SecurityNone
	}
	if s.Health == "" {
		s.Health = HealthUnknown
	}
	if s.LatencyMs == 0 {
		s.LatencyMs = -1
	}
}
