package tester

import (
	"context"
	"net"
	"syscall"

	"connective/backend/internal/configgen"
	"connective/backend/internal/servers"
	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/adapter/endpoint"
	"github.com/sagernet/sing-box/adapter/outbound"
	"github.com/sagernet/sing-box/log"
	"github.com/sagernet/sing-box/option"
	"github.com/sagernet/sing-box/protocol/shadowsocks"
	"github.com/sagernet/sing-box/protocol/trojan"
	"github.com/sagernet/sing-box/protocol/vless"
	"github.com/sagernet/sing-box/protocol/vmess"
	M "github.com/sagernet/sing/common/metadata"
	"github.com/sagernet/sing/service"
)

// Only the proxy server socket uses this dialer. The HTTP destination,
// including its DNS name, always goes through the candidate outbound.
type uplink struct {
	outbound.Adapter
	dialer net.Dialer
	probe  context.Context
}

func (u *uplink) DialContext(ctx context.Context, network string, addr M.Socksaddr) (net.Conn, error) {
	conn, err := u.dialer.DialContext(ctx, network, addr.String())
	if err != nil {
		return nil, err
	}
	// Some transports, including WebSocket upgrade, perform blocking I/O
	// before net/http owns the connection. Stop those on probe cancellation.
	context.AfterFunc(u.probe, func() { _ = conn.Close() })
	return conn, nil
}

func (*uplink) ListenPacket(context.Context, M.Socksaddr) (net.PacketConn, error) {
	return nil, net.UnknownNetworkError("UDP probe")
}

type Control func(string, string, syscall.RawConn) error

// Build just the two outbounds. No listener, TUN, routing rules, process,
// temporary credentials file or changes to the running core are needed.
func newOutbound(ctx context.Context, s *servers.Server, control Control) (adapter.Outbound, error) {
	raw, err := configgen.ProbeOutbound(s)
	if err != nil {
		return nil, err
	}
	registry := outbound.NewRegistry()
	vless.RegisterOutbound(registry)
	vmess.RegisterOutbound(registry)
	trojan.RegisterOutbound(registry)
	shadowsocks.RegisterOutbound(registry)
	outbound.Register(registry, "uplink", func(probe context.Context, _ adapter.Router, _ log.ContextLogger, tag string, _ struct{}) (adapter.Outbound, error) {
		return &uplink{outbound.NewAdapter("uplink", tag, []string{"tcp"}, nil), net.Dialer{Control: control}, probe}, nil
	})
	logger := log.NewNOPFactory().Logger()
	manager := outbound.NewManager(logger, registry, endpoint.NewManager(logger, nil), "uplink")
	ctx = service.ContextWithRegistry(ctx, service.NewRegistry())
	ctx = service.ContextWith[adapter.OutboundManager](ctx, manager)
	ctx = service.ContextWith[option.OutboundOptionsRegistry](ctx, registry)
	if err := manager.Create(ctx, nil, logger, "uplink", "uplink", nil); err != nil {
		return nil, err
	}
	var config option.Outbound
	if err := config.UnmarshalJSONContext(ctx, raw); err != nil {
		return nil, err
	}
	return registry.CreateOutbound(ctx, nil, logger, config.Tag, config.Type, config.Options)
}
