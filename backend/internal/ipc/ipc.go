// Package ipc is the versioned communication boundary between the
// Flutter UI and the Go backend (spec §5).
//
// Transport: newline-delimited JSON frames over a unix-domain socket
// (Linux) — reliable, credential-friendly and dependency-free. Every
// frame carries a protocol version so mismatched UI/backend pairs fail
// loudly instead of misbehaving:
//
//	{"v":"1","id":"...","type":"<method|event>","payload":{...}}
//
// The UI never parses shell output; all state arrives as structured
// messages defined here.
package ipc

import (
	"bufio"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"sync"
	"time"
)

// Version is the IPC protocol version. Bump on any breaking change.
const Version = "1"

// Message is one protocol frame.
type Message struct {
	V       string          `json:"v"`
	ID      string          `json:"id,omitempty"`
	Type    string          `json:"type"`
	Payload json.RawMessage `json:"payload,omitempty"`
	Error   string          `json:"error,omitempty"`
}

// Method names (requests from UI to backend).
const (
	MethodPing               = "ping"
	MethodGetState           = "state.get"
	MethodConnect            = "connection.connect"
	MethodDisconnect         = "connection.disconnect"
	MethodSelectServer       = "servers.select"
	MethodListServers        = "servers.list"
	MethodTestServer         = "servers.test"
	MethodAddServer          = "servers.add"
	MethodImportServers      = "servers.import"
	MethodUpdateServer       = "servers.update"
	MethodEditServer         = "servers.edit"
	MethodRemoveServer       = "servers.remove"
	MethodDuplicateServer    = "servers.duplicate"
	MethodExportServer       = "servers.export"
	MethodListSubscriptions  = "subscriptions.list"
	MethodEditSubscription   = "subscriptions.edit"
	MethodAddSubscription    = "subscriptions.add"
	MethodUpdateSubscription = "subscriptions.update"
	MethodRemoveSubscription = "subscriptions.remove"
	MethodGetSettings        = "settings.get"
	MethodUpdateSettings     = "settings.update"
	MethodGetLogs            = "logs.get"
	MethodClearLogs          = "logs.clear"
	MethodGetStats           = "stats.get"
	MethodAppsList           = "apps.list"
	MethodUIGet              = "ui.get"
	MethodUIUpdate           = "ui.update"
	MethodUpdateCheck        = "update.check"
	MethodUpdateStatus       = "update.status"
	MethodUpdateDownload     = "update.download"
	MethodUpdateCancel       = "update.cancel"
	MethodUpdateInstall      = "update.install"
	MethodUpdateDismiss      = "update.dismiss"

	// Compatibility methods. Persistent Linux credentials are managed
	// explicitly with auth.remember and auth.forget.
	MethodAuthStatus = "auth.status"
	MethodAuthSet    = "auth.set"
	MethodAuthClear  = "auth.clear"

	// MethodShutdown asks the daemon to tear down the tunnel and exit.
	// Used by the desktop quit routine; the last-client safety net is
	// the fallback when the UI crashes or is killed.
	MethodShutdown = "daemon.shutdown"
)

// Event names (backend to UI broadcasts).
const (
	EventStateChanged  = "event.state"
	EventServers       = "event.servers"
	EventStats         = "event.stats"
	EventLog           = "event.log"
	EventHealth        = "event.health"
	EventSubscriptions = "event.subscriptions"
	EventUpdate        = "event.update"
)

// Handler answers one request. The returned value is marshaled as the
// response payload; a non-nil error becomes an error frame.
type Handler func(payload json.RawMessage) (any, error)

// Server is a unix-socket JSON-RPC-style endpoint with event broadcast.
//
// Handlers run concurrently (one goroutine per request) so a slow call
// such as connection.connect (core startup + TUN/routing verification,
// tens of seconds) or subscriptions.update (minutes) never blocks fast
// calls like ping or state.get behind it. The UI times a stalled call
// out and reports "Backend unavailable" — serial handling therefore
// turned every connect into a false backend-death report. Responses
// funnel through the single per-connection writer, so frames never
// interleave; clients match responses by id and already tolerate
// out-of-order arrival.
type Server struct {
	mu       sync.Mutex
	handlers map[string]Handler
	subs     map[*conn]struct{}
	// onClients reports the live client count after every connect or
	// disconnect. The daemon uses it to shut down after its last client
	// leaves (frontend quit, crash or kill -9), so no tunnel survives a
	// dead UI.
	onClients func(int)

	listener net.Listener
	quit     chan struct{}
	closeMu  sync.Mutex
	closed   bool
	wg       sync.WaitGroup
}

// NewServer creates an unbound server.
func NewServer() *Server {
	return &Server{handlers: map[string]Handler{}, subs: map[*conn]struct{}{}}
}

// Handle registers a method handler.
func (s *Server) Handle(method string, h Handler) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.handlers[method] = h
}

// SetOnClientsChanged registers a callback invoked with the live client
// count whenever a connection is accepted or torn down. The callback runs
// outside the server lock, so it may call ClientCount.
func (s *Server) SetOnClientsChanged(fn func(int)) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.onClients = fn
}

// ClientCount reports the number of live IPC connections.
func (s *Server) ClientCount() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return len(s.subs)
}

func (s *Server) notifyClients() {
	s.mu.Lock()
	n := len(s.subs)
	fn := s.onClients
	s.mu.Unlock()
	if fn != nil {
		fn(n)
	}
}

// Serve accepts connections on l until Close.
func (s *Server) Serve(l net.Listener) {
	s.closeMu.Lock()
	s.listener = l
	s.quit = make(chan struct{})
	quit := s.quit
	s.closeMu.Unlock()
	for {
		c, err := l.Accept()
		if err != nil {
			select {
			case <-quit:
				return
			default:
				continue
			}
		}
		// Peer-uid gate (Linux SO_PEERCRED): only same-uid processes
		// may speak IPC at all. Other users' processes cannot use the
		// daemon as a confused deputy even if they reach the socket.
		if uid, ok := peerUID(c); ok && uid != os.Geteuid() {
			c.Close()
			continue
		}
		s.wg.Add(1)
		go s.serveConn(c)
	}
}

// Close stops the server and all connections. It is idempotent: the
// daemon calls it once on shutdown, and tests may defer it alongside
// error paths.
func (s *Server) Close() error {
	s.closeMu.Lock()
	if s.closed {
		s.closeMu.Unlock()
		return nil
	}
	s.closed = true
	quit := s.quit
	l := s.listener
	s.closeMu.Unlock()

	if quit != nil {
		close(quit)
	}
	var err error
	if l != nil {
		err = l.Close()
	}
	s.mu.Lock()
	for c := range s.subs {
		c.net.Close()
	}
	s.mu.Unlock()
	// Bounded wait: a handler goroutine stuck in a long operation
	// (connect/refresh ignoring teardown) must not hang Close —
	// and with it daemon shutdown — forever. Process exit reaps
	// any stragglers.
	done := make(chan struct{})
	go func() {
		s.wg.Wait()
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(10 * time.Second):
	}
	return err
}

// Broadcast sends an event to every connected client. Slow clients are
// dropped rather than allowed to stall the backend.
func (s *Server) Broadcast(event string, payload any) {
	raw, err := json.Marshal(payload)
	if err != nil {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	for c := range s.subs {
		select {
		case c.send <- Message{V: Version, Type: event, Payload: raw}:
		default:
			c.net.Close()
			delete(s.subs, c)
		}
	}
}

type conn struct {
	net  net.Conn
	send chan Message
	// done closes when the connection tears down; in-flight handler
	// goroutines stop waiting on a dead writer via done instead of
	// leaking. wg tracks those goroutines so teardown closes send
	// only after the last response was queued (never send-on-closed).
	done chan struct{}
	wg   sync.WaitGroup
	// sem bounds concurrently running handlers on this connection
	// (a flooding client previously spawned unbounded goroutines).
	sem chan struct{}
}

// maxHandlersPerConn bounds in-flight handler goroutines per client.
const maxHandlersPerConn = 64

// enqueue queues m for the writer without ever stalling the read
// loop indefinitely: direct sends used to block the loop (and
// thus all later requests on the connection) behind a full buffer
// and a slow/dead writer. On timeout the connection is dropped.
func (c *conn) enqueue(m Message) bool {
	select {
	case c.send <- m:
		return true
	case <-c.done:
		return false
	case <-time.After(5 * time.Second):
		c.net.Close()
		return false
	}
}

func (s *Server) serveConn(nc net.Conn) {
	defer s.wg.Done()
	c := &conn{net: nc, send: make(chan Message, 256), done: make(chan struct{}), sem: make(chan struct{}, maxHandlersPerConn)}
	// Multiple clients may be attached at once (the UI plus a short-lived
	// probe/driver). Superseding the existing client here was load-bearing
	// harm: any new connection — a duplicate-daemon probe, a health
	// check, a scripted CLI call — closed the real UI's socket, and when
	// the newcomer disconnected the daemon's last-client safety net then
	// shut the whole daemon (and tunnel) down seconds later. Stale
	// registrations still clear themselves: a dead client's writer fails
	// and serveConn's cleanup unregisters it, and Broadcast drops any
	// client whose send buffer fills.
	// Registration is DEFERRED until the first valid frame (below):
	// a bare connect-and-close probe (launcher socketAlive polls,
	// duplicate-daemon dial checks) must never register as a
	// client — registering announced a client attach+detach, which
	// armed the daemon's last-client self-shutdown seconds later.
	registered := false
	defer func() {
		if registered {
			s.mu.Lock()
			delete(s.subs, c)
			s.mu.Unlock()
		}
		close(c.done)
		c.wg.Wait()
		close(c.send)
		nc.Close()
		if registered {
			s.notifyClients()
		}
	}()

	go func() {
		w := bufio.NewWriter(nc)
		for m := range c.send {
			raw, err := json.Marshal(m)
			if err != nil {
				continue
			}
			raw = append(raw, '\n')
			nc.SetWriteDeadline(time.Now().Add(5 * time.Second))
			if _, err := w.Write(raw); err != nil {
				return
			}
			w.Flush()
		}
	}()

	sc := bufio.NewScanner(nc)
	// A portable restore carries up to 32 MiB of authenticated records.
	sc.Buffer(make([]byte, 64*1024), 33*1024*1024)
	for sc.Scan() {
		var req Message
		if err := json.Unmarshal(sc.Bytes(), &req); err != nil {
			if !c.enqueue(Message{V: Version, ID: req.ID, Error: "bad frame"}) {
				return
			}
			continue
		}
		if req.Type == "auth.remember" {
			// RawMessage owns a copy. Don't retain the original in the scanner.
			clear(sc.Bytes())
		}
		if req.V != Version {
			if !c.enqueue(Message{V: Version, ID: req.ID, Error: fmt.Sprintf("ipc version mismatch: got %q want %q", req.V, Version)}) {
				return
			}
			continue
		}
		if !registered {
			// First valid frame: this connection is a real client.
			s.mu.Lock()
			s.subs[c] = struct{}{}
			s.mu.Unlock()
			registered = true
			s.notifyClients()
		}
		s.mu.Lock()
		h := s.handlers[req.Type]
		s.mu.Unlock()
		if h == nil {
			if !c.enqueue(Message{V: Version, ID: req.ID, Type: req.Type, Error: "unknown method " + req.Type}) {
				return
			}
			continue
		}
		// Bound concurrent handlers per connection (sem acquire
		// blocks the read loop only under saturation — intended
		// backpressure, and the writer keeps draining meanwhile).
		select {
		case c.sem <- struct{}{}:
		case <-c.done:
			return
		}
		// Slow handlers must not stall the read loop: ping/state.get
		// arriving during a connect or subscription refresh are
		// answered by their own goroutine. Responses carry the
		// request id, so out-of-order arrival is fine. Lifetime is
		// scoped to this connection (c.wg): teardown waits for
		// in-flight handlers before closing send, so a response can
		// never land on a closed channel.
		c.wg.Add(1)
		go func(req Message, h Handler) {
			defer c.wg.Done()
			defer func() { <-c.sem }()
			// A panicking handler must never kill the daemon: recover,
			// answer this request with an error frame, keep serving.
			defer func() {
				if r := recover(); r != nil {
					resp := Message{V: Version, ID: req.ID, Type: req.Type,
						Error: fmt.Sprintf("internal error in %s", req.Type)}
					select {
					case c.send <- resp:
					case <-c.done:
					}
				}
			}()
			out, err := h(req.Payload)
			resp := Message{V: Version, ID: req.ID, Type: req.Type}
			if err != nil {
				resp.Error = err.Error()
			} else if out != nil {
				raw, merr := json.Marshal(out)
				if merr != nil {
					resp.Error = merr.Error()
				} else {
					resp.Payload = raw
				}
			}
			select {
			case c.send <- resp:
			case <-c.done:
			}
		}(req, h)
	}
}

// Client is a blocking unix-socket client for tests and the daemon CLI.
type Client struct {
	mu   sync.Mutex
	conn net.Conn
	rd   *bufio.Scanner
	next int
}

// Dial connects to path.
func Dial(path string) (*Client, error) {
	c, err := net.Dial("unix", path)
	if err != nil {
		return nil, err
	}
	sc := bufio.NewScanner(c)
	sc.Buffer(make([]byte, 1024*1024), 1024*1024)
	return &Client{conn: c, rd: sc}, nil
}

// Close the client connection.
func (c *Client) Close() error { return c.conn.Close() }

// Call performs one request/response round trip.
func (c *Client) Call(method string, payload, result any) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	var raw json.RawMessage
	if payload != nil {
		b, err := json.Marshal(payload)
		if err != nil {
			return err
		}
		raw = b
	}
	c.next++
	req := Message{V: Version, ID: fmt.Sprint(c.next), Type: method, Payload: raw}
	frame, err := json.Marshal(req)
	if err != nil {
		return err
	}
	c.conn.SetDeadline(time.Now().Add(10 * time.Second))
	if _, err := c.conn.Write(append(frame, '\n')); err != nil {
		return err
	}
	for c.rd.Scan() {
		var resp Message
		if err := json.Unmarshal(c.rd.Bytes(), &resp); err != nil {
			return err
		}
		if resp.ID != req.ID {
			// An event frame raced the response; ignore and keep waiting.
			continue
		}
		if resp.Error != "" {
			return fmt.Errorf("ipc %s: %s", method, resp.Error)
		}
		if result != nil && len(resp.Payload) > 0 {
			return json.Unmarshal(resp.Payload, result)
		}
		return nil
	}
	return fmt.Errorf("ipc %s: connection closed", method)
}
