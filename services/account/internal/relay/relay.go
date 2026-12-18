// Package relay pairs device WebSockets with host WebSockets and copies frames between
// them. Every frame after login is a Noise message the relay cannot read: it only sees
// lengths and timing. Nothing a frame carries is logged.
package relay

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/http"
	"sync"
	"sync/atomic"
	"time"

	"github.com/gorilla/websocket"
	"github.com/rs/zerolog"
)

const (
	// MaxFrame bounds one WebSocket message (a Noise message is at most 65535 bytes).
	MaxFrame     = 64*1024 + 64
	maxChannels  = 32
	maxPerDevice = 8
	pingEvery    = 30 * time.Second
	idleTimeout  = 90 * time.Second
	loginTimeout = 10 * time.Second
	writeTimeout = 10 * time.Second
	// A device socket is charged for what it sends. The host socket carries every device of
	// that machine (terminal, browser preview, uploads) and gets a larger budget: hitting it
	// closes the host socket, which disconnects all of them.
	deviceRate  = 8 << 20
	deviceBurst = 32 << 20
	hostRate    = 32 << 20
	hostBurst   = 128 << 20
	// Frames waiting for a slow device. A phone on a weak network must never stall the host
	// socket (and so every other device): past this queue the device is disconnected, and its
	// mux session resumes on the next socket with nothing lost.
	deviceQueue = 1024
)

// Metrics are process-wide counters exposed on /metrics and /healthz. Never per account.
type Metrics struct {
	HostConnects      atomic.Int64
	DeviceConnects    atomic.Int64
	HostOfflineRefuse atomic.Int64
	AuthRefused       atomic.Int64
	RateLimited       atomic.Int64
	SlowDeviceDrops   atomic.Int64
	BytesHostToDevice atomic.Int64
	BytesDeviceToHost atomic.Int64
}

// Principal is who logged in on a relay socket.
type Principal struct {
	AccountID string
	ID        string // dev_... or host_...
}

// Authenticator checks a login: the bearer token and an Ed25519 signature of the nonce.
type Authenticator interface {
	AuthHost(ctx context.Context, token string, nonce, sig []byte) (Principal, error)
	AuthDevice(ctx context.Context, token string, nonce, sig []byte, hostID string) (Principal, error)
	HostSeen(ctx context.Context, hostID string)
}

type conn struct {
	ws      *websocket.Conn
	writeMu sync.Mutex
	tokens  float64
	last    time.Time
	rate    float64
	burst   float64
}

func (c *conn) write(kind int, data []byte) error {
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	_ = c.ws.SetWriteDeadline(time.Now().Add(writeTimeout))
	return c.ws.WriteMessage(kind, data)
}

func (c *conn) writeJSON(v any) error {
	b, _ := json.Marshal(v)
	return c.write(websocket.TextMessage, b)
}

// allow charges n bytes to the connection's token bucket.
func (c *conn) allow(n int) bool {
	now := time.Now()
	if c.rate == 0 {
		c.rate, c.burst = deviceRate, deviceBurst
	}
	if c.last.IsZero() {
		c.tokens, c.last = c.burst, now
	}
	c.tokens += now.Sub(c.last).Seconds() * c.rate
	if c.tokens > c.burst {
		c.tokens = c.burst
	}
	c.last = now
	if c.tokens < float64(n) {
		return false
	}
	c.tokens -= float64(n)
	return true
}

type hostSession struct {
	p        Principal
	c        *conn
	mu       sync.Mutex
	channels map[[16]byte]*deviceSession
}

type deviceSession struct {
	p       Principal
	c       *conn
	channel [16]byte
	host    *hostSession
	// out feeds the device writer goroutine: the host reader never writes to a device socket.
	out  chan []byte
	once sync.Once
	gone chan struct{}
}

// enqueue hands a frame to the device writer without blocking. False when the device is too
// slow (its queue is full) or already gone.
func (d *deviceSession) enqueue(b []byte) bool {
	select {
	case <-d.gone:
		return false
	default:
	}
	select {
	case d.out <- b:
		return true
	default:
		return false
	}
}

func (d *deviceSession) close() {
	d.once.Do(func() {
		close(d.gone)
		_ = d.c.ws.Close()
	})
}

// writer drains the device queue onto its socket. Ends with the device session.
func (d *deviceSession) writer(m *Metrics) {
	for {
		select {
		case b := <-d.out:
			if err := d.c.write(websocket.BinaryMessage, b); err != nil {
				d.close()
				return
			}
			m.BytesHostToDevice.Add(int64(len(b)))
		case <-d.gone:
			return
		}
	}
}

// Hub holds the live sockets.
type Hub struct {
	auth     Authenticator
	log      zerolog.Logger
	upgrader websocket.Upgrader
	mu       sync.Mutex
	hosts    map[string]*hostSession
	devices  map[string]map[*deviceSession]bool
	closing  atomic.Bool
	Metrics  Metrics

	// OnHostReady runs (in its own goroutine) once a host socket logged in: the account
	// service replays the webhook requests it kept while the machine was offline.
	OnHostReady func(hostID string)
	// OnHostText receives host text messages other than "close" (webhook acknowledgements).
	OnHostText func(hostID string, data []byte)

	guest guestCalls // guest link calls waiting for their host (guest.go)
}

// SendHost writes a text message to a host's live socket. False when it is offline.
func (h *Hub) SendHost(hostID string, data []byte) bool {
	h.mu.Lock()
	hs := h.hosts[hostID]
	h.mu.Unlock()
	if hs == nil {
		return false
	}
	return hs.c.write(websocket.TextMessage, data) == nil
}

// Stats is a snapshot for health and metrics endpoints.
type Stats struct {
	HostsOnline       int   `json:"hosts_online"`
	DevicesOnline     int   `json:"devices_online"`
	HostConnects      int64 `json:"host_connects"`
	DeviceConnects    int64 `json:"device_connects"`
	HostOfflineRefuse int64 `json:"host_offline_refused"`
	AuthRefused       int64 `json:"auth_refused"`
	RateLimited       int64 `json:"rate_limited"`
	SlowDeviceDrops   int64 `json:"slow_device_drops"`
	BytesHostToDevice int64 `json:"bytes_host_to_device"`
	BytesDeviceToHost int64 `json:"bytes_device_to_host"`
}

// Stats returns live counts and counters (no identifiers).
func (h *Hub) Stats() Stats {
	h.mu.Lock()
	hosts := len(h.hosts)
	devices := 0
	for _, set := range h.devices {
		devices += len(set)
	}
	h.mu.Unlock()
	m := &h.Metrics
	return Stats{
		HostsOnline: hosts, DevicesOnline: devices,
		HostConnects: m.HostConnects.Load(), DeviceConnects: m.DeviceConnects.Load(),
		HostOfflineRefuse: m.HostOfflineRefuse.Load(), AuthRefused: m.AuthRefused.Load(),
		RateLimited: m.RateLimited.Load(), SlowDeviceDrops: m.SlowDeviceDrops.Load(),
		BytesHostToDevice: m.BytesHostToDevice.Load(), BytesDeviceToHost: m.BytesDeviceToHost.Load(),
	}
}

// Draining reports whether Shutdown ran: the readiness probe then answers 503 so the ingress
// stops sending new sockets to this replica.
func (h *Hub) Draining() bool { return h.closing.Load() }

// Shutdown tells every socket the relay is going away (close code 1001), so hosts and
// devices reconnect at once to the next revision instead of waiting for a ping timeout.
func (h *Hub) Shutdown() {
	h.closing.Store(true)
	h.mu.Lock()
	var conns []*conn
	for _, hs := range h.hosts {
		conns = append(conns, hs.c)
	}
	for _, set := range h.devices {
		for d := range set {
			conns = append(conns, d.c)
		}
	}
	h.mu.Unlock()
	msg := websocket.FormatCloseMessage(websocket.CloseGoingAway, "relay restarting")
	// Every close frame first: closing a host socket also closes its devices' sockets.
	for _, c := range conns {
		_ = c.ws.WriteControl(websocket.CloseMessage, msg, time.Now().Add(time.Second))
	}
	for _, c := range conns {
		_ = c.ws.Close()
	}
}

// NewHub builds a relay hub.
func NewHub(auth Authenticator, log zerolog.Logger) *Hub {
	return &Hub{
		auth: auth,
		log:  log,
		upgrader: websocket.Upgrader{
			ReadBufferSize:  32 * 1024,
			WriteBufferSize: 32 * 1024,
			// Write buffers go back to a pool between writes: an idle socket (most of them)
			// then holds no 32 KiB write buffer (relay-operations.md, sizing).
			WriteBufferPool: &sync.Pool{},
			// Native apps and the daemon send no Origin; browsers are not clients.
			CheckOrigin: func(r *http.Request) bool { return r.Header.Get("Origin") == "" },
		},
		hosts:   map[string]*hostSession{},
		devices: map[string]map[*deviceSession]bool{},
	}
}

// HostOnline reports whether a host socket is connected.
func (h *Hub) HostOnline(hostID string) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	_, ok := h.hosts[hostID]
	return ok
}

// DisconnectDevice closes every socket of a device and tells hosts about the revocation.
func (h *Hub) DisconnectDevice(deviceID string) {
	h.mu.Lock()
	sessions := make([]*deviceSession, 0, len(h.devices[deviceID]))
	for d := range h.devices[deviceID] {
		sessions = append(sessions, d)
	}
	hosts := make([]*hostSession, 0, len(h.hosts))
	for _, hs := range h.hosts {
		hosts = append(hosts, hs)
	}
	h.mu.Unlock()
	for _, d := range sessions {
		d.close()
	}
	for _, hs := range hosts {
		_ = hs.c.writeJSON(map[string]string{"type": "revoked", "device": deviceID})
	}
}

// NotifyAccountHosts sends a control message to every online host of an account.
func (h *Hub) NotifyAccountHosts(accountID string, msg map[string]string) {
	h.mu.Lock()
	var targets []*hostSession
	for _, hs := range h.hosts {
		if hs.p.AccountID == accountID {
			targets = append(targets, hs)
		}
	}
	h.mu.Unlock()
	for _, hs := range targets {
		_ = hs.c.writeJSON(msg)
	}
}

// DisconnectHost closes a host socket (deregistered or revoked).
func (h *Hub) DisconnectHost(hostID string) {
	h.mu.Lock()
	hs := h.hosts[hostID]
	h.mu.Unlock()
	if hs != nil {
		_ = hs.c.ws.Close()
	}
}

type loginMsg struct {
	Type  string `json:"type"`
	Token string `json:"token"`
	Sig   string `json:"sig"`
}

var errLogin = errors.New("relay login failed")

func (h *Hub) login(ctx context.Context, c *conn) (loginMsg, []byte, error) {
	nonce := make([]byte, 32)
	if _, err := rand.Read(nonce); err != nil {
		return loginMsg{}, nil, err
	}
	if err := c.writeJSON(map[string]string{"type": "challenge", "nonce": base64.RawURLEncoding.EncodeToString(nonce)}); err != nil {
		return loginMsg{}, nil, err
	}
	_ = c.ws.SetReadDeadline(time.Now().Add(loginTimeout))
	kind, data, err := c.ws.ReadMessage()
	if err != nil {
		return loginMsg{}, nil, err
	}
	var m loginMsg
	if kind != websocket.TextMessage || json.Unmarshal(data, &m) != nil || m.Type != "auth" || m.Token == "" {
		return loginMsg{}, nil, errLogin
	}
	sig, err := base64.RawURLEncoding.DecodeString(m.Sig)
	if err != nil {
		return loginMsg{}, nil, errLogin
	}
	return m, append(nonce, sig...), nil
}

func (h *Hub) upgrade(w http.ResponseWriter, r *http.Request) (*conn, bool) {
	ws, err := h.upgrader.Upgrade(w, r, nil)
	if err != nil {
		return nil, false // the upgrader already wrote the HTTP error
	}
	ws.SetReadLimit(MaxFrame)
	return &conn{ws: ws}, true
}

func keepalive(c *conn, stop <-chan struct{}) {
	t := time.NewTicker(pingEvery)
	defer t.Stop()
	for {
		select {
		case <-t.C:
			c.writeMu.Lock()
			_ = c.ws.WriteControl(websocket.PingMessage, nil, time.Now().Add(writeTimeout))
			c.writeMu.Unlock()
		case <-stop:
			return
		}
	}
}

func armIdle(c *conn) {
	_ = c.ws.SetReadDeadline(time.Now().Add(idleTimeout))
	c.ws.SetPongHandler(func(string) error { return c.ws.SetReadDeadline(time.Now().Add(idleTimeout)) })
	// A client ping also proves the socket is alive; answer it like the default handler.
	c.ws.SetPingHandler(func(data string) error {
		_ = c.ws.SetReadDeadline(time.Now().Add(idleTimeout))
		_ = c.ws.WriteControl(websocket.PongMessage, []byte(data), time.Now().Add(writeTimeout))
		return nil
	})
}

// ServeHost handles GET /v1/relay/host.
func (h *Hub) ServeHost(w http.ResponseWriter, r *http.Request) {
	c, ok := h.upgrade(w, r)
	if !ok {
		return
	}
	defer c.ws.Close()
	m, ns, err := h.login(r.Context(), c)
	if err != nil {
		_ = c.writeJSON(map[string]string{"type": "error", "code": "auth_invalid"})
		return
	}
	p, err := h.auth.AuthHost(r.Context(), m.Token, ns[:32], ns[32:])
	if err != nil {
		h.Metrics.AuthRefused.Add(1)
		_ = c.writeJSON(map[string]string{"type": "error", "code": "auth_invalid"})
		h.log.Info().Str("reason", err.Error()).Msg("relay_host_refused")
		return
	}
	c.rate, c.burst = hostRate, hostBurst
	h.Metrics.HostConnects.Add(1)
	hs := &hostSession{p: p, c: c, channels: map[[16]byte]*deviceSession{}}
	h.mu.Lock()
	if old := h.hosts[p.ID]; old != nil {
		_ = old.c.ws.Close() // a newer socket of the same host wins
	}
	h.hosts[p.ID] = hs
	h.mu.Unlock()
	h.auth.HostSeen(r.Context(), p.ID)
	_ = c.writeJSON(map[string]string{"type": "ready"})
	h.log.Info().Str("host_id", p.ID).Msg("relay_host_connected")
	if h.OnHostReady != nil {
		go h.OnHostReady(p.ID)
	}
	start := time.Now()
	var bytesIn int64

	stop := make(chan struct{})
	go keepalive(c, stop)
	armIdle(c)
	defer func() {
		close(stop)
		h.mu.Lock()
		if h.hosts[p.ID] == hs {
			delete(h.hosts, p.ID)
		}
		h.mu.Unlock()
		hs.mu.Lock()
		devs := make([]*deviceSession, 0, len(hs.channels))
		for _, d := range hs.channels {
			devs = append(devs, d)
		}
		hs.mu.Unlock()
		for _, d := range devs {
			_ = d.c.writeJSON(map[string]string{"type": "host_offline"})
			d.close()
		}
		h.guest.dropHost(hs)
		h.log.Info().Str("host_id", p.ID).Int64("bytes", bytesIn).Int64("duration_ms", time.Since(start).Milliseconds()).Msg("relay_host_disconnected")
	}()
	for {
		kind, data, err := c.ws.ReadMessage()
		if err != nil {
			return
		}
		_ = c.ws.SetReadDeadline(time.Now().Add(idleTimeout))
		bytesIn += int64(len(data))
		if !c.allow(len(data)) {
			h.Metrics.RateLimited.Add(1)
			h.log.Warn().Str("host_id", p.ID).Msg("relay_host_rate_limited")
			_ = c.writeJSON(map[string]string{"type": "error", "code": "rate_limited"})
			return
		}
		switch kind {
		case websocket.BinaryMessage:
			if len(data) < 16 {
				continue
			}
			var ch [16]byte
			copy(ch[:], data[:16])
			hs.mu.Lock()
			d := hs.channels[ch]
			hs.mu.Unlock()
			// ReadMessage reuses nothing, so the slice can be queued as is.
			if d != nil && !d.enqueue(data[16:]) {
				select {
				case <-d.gone:
				default:
					h.Metrics.SlowDeviceDrops.Add(1)
					h.log.Info().Str("device_id", d.p.ID).Msg("relay_slow_device_dropped")
					d.close()
				}
			}
		case websocket.TextMessage:
			var ctl struct {
				Type    string `json:"type"`
				Channel string `json:"channel"`
			}
			if json.Unmarshal(data, &ctl) == nil && ctl.Type == "guest_res" {
				h.guest.deliver(hs, data)
				continue
			}
			if json.Unmarshal(data, &ctl) == nil && ctl.Type != "close" && h.OnHostText != nil {
				h.OnHostText(p.ID, data)
			}
			if json.Unmarshal(data, &ctl) == nil && ctl.Type == "close" {
				if raw, err := hex.DecodeString(ctl.Channel); err == nil && len(raw) == 16 {
					var ch [16]byte
					copy(ch[:], raw)
					hs.mu.Lock()
					d := hs.channels[ch]
					hs.mu.Unlock()
					if d != nil {
						d.close()
					}
				}
			}
		}
	}
}

// ServeDevice handles GET /v1/relay/connect?host=<host_id>.
func (h *Hub) ServeDevice(w http.ResponseWriter, r *http.Request) {
	hostID := r.URL.Query().Get("host")
	c, ok := h.upgrade(w, r)
	if !ok {
		return
	}
	defer c.ws.Close()
	m, ns, err := h.login(r.Context(), c)
	if err != nil {
		_ = c.writeJSON(map[string]string{"type": "error", "code": "auth_invalid"})
		return
	}
	p, err := h.auth.AuthDevice(r.Context(), m.Token, ns[:32], ns[32:], hostID)
	if err != nil {
		h.Metrics.AuthRefused.Add(1)
		_ = c.writeJSON(map[string]string{"type": "error", "code": "auth_invalid"})
		h.log.Info().Str("reason", err.Error()).Msg("relay_device_refused")
		return
	}
	h.mu.Lock()
	hs := h.hosts[hostID]
	if hs == nil || hs.p.AccountID != p.AccountID {
		h.mu.Unlock()
		h.Metrics.HostOfflineRefuse.Add(1)
		_ = c.writeJSON(map[string]string{"type": "error", "code": "host_offline"})
		return
	}
	if len(h.devices[p.ID]) >= maxPerDevice {
		h.mu.Unlock()
		_ = c.writeJSON(map[string]string{"type": "error", "code": "too_many_connections"})
		return
	}
	d := &deviceSession{p: p, c: c, host: hs, out: make(chan []byte, deviceQueue), gone: make(chan struct{})}
	if _, err := rand.Read(d.channel[:]); err != nil {
		h.mu.Unlock()
		return
	}
	hs.mu.Lock()
	if len(hs.channels) >= maxChannels {
		hs.mu.Unlock()
		h.mu.Unlock()
		_ = c.writeJSON(map[string]string{"type": "error", "code": "too_many_connections"})
		return
	}
	hs.channels[d.channel] = d
	hs.mu.Unlock()
	if h.devices[p.ID] == nil {
		h.devices[p.ID] = map[*deviceSession]bool{}
	}
	h.devices[p.ID][d] = true
	h.mu.Unlock()

	h.Metrics.DeviceConnects.Add(1)
	chHex := hex.EncodeToString(d.channel[:])
	_ = hs.c.writeJSON(map[string]string{"type": "open", "channel": chHex, "device": p.ID})
	_ = c.writeJSON(map[string]string{"type": "ready"})
	go d.writer(&h.Metrics)
	start := time.Now()
	var bytesIn int64
	stop := make(chan struct{})
	go keepalive(c, stop)
	armIdle(c)
	defer func() {
		close(stop)
		d.close()
		h.mu.Lock()
		delete(h.devices[p.ID], d)
		if len(h.devices[p.ID]) == 0 {
			delete(h.devices, p.ID)
		}
		h.mu.Unlock()
		hs.mu.Lock()
		delete(hs.channels, d.channel)
		hs.mu.Unlock()
		_ = hs.c.writeJSON(map[string]string{"type": "close", "channel": chHex})
		h.log.Debug().Str("device_id", p.ID).Str("host_id", hostID).Int64("bytes", bytesIn).Int64("duration_ms", time.Since(start).Milliseconds()).Msg("relay_device_disconnected")
	}()
	frame := make([]byte, 0, MaxFrame+16)
	for {
		kind, data, err := c.ws.ReadMessage()
		if err != nil {
			return
		}
		_ = c.ws.SetReadDeadline(time.Now().Add(idleTimeout))
		if kind != websocket.BinaryMessage {
			continue
		}
		bytesIn += int64(len(data))
		if !c.allow(len(data)) {
			h.Metrics.RateLimited.Add(1)
			_ = c.writeJSON(map[string]string{"type": "error", "code": "rate_limited"})
			return
		}
		frame = append(frame[:0], d.channel[:]...)
		frame = append(frame, data...)
		if err := hs.c.write(websocket.BinaryMessage, frame); err != nil {
			return
		}
		h.Metrics.BytesDeviceToHost.Add(int64(len(data)))
	}
}
