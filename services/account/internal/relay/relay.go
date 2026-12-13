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
	"time"

	"github.com/gorilla/websocket"
	"github.com/rs/zerolog"
)

const (
	// MaxFrame bounds one WebSocket message (a Noise message is at most 65535 bytes).
	MaxFrame       = 64*1024 + 64
	maxChannels    = 32
	maxPerDevice   = 8
	pingEvery      = 30 * time.Second
	idleTimeout    = 90 * time.Second
	loginTimeout   = 10 * time.Second
	writeTimeout   = 10 * time.Second
	rateBytesPerS  = 4 << 20
	rateBurstBytes = 16 << 20
)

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
	if c.last.IsZero() {
		c.tokens, c.last = rateBurstBytes, now
	}
	c.tokens += now.Sub(c.last).Seconds() * rateBytesPerS
	if c.tokens > rateBurstBytes {
		c.tokens = rateBurstBytes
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
}

// Hub holds the live sockets.
type Hub struct {
	auth     Authenticator
	log      zerolog.Logger
	upgrader websocket.Upgrader
	mu       sync.Mutex
	hosts    map[string]*hostSession
	devices  map[string]map[*deviceSession]bool
}

// NewHub builds a relay hub.
func NewHub(auth Authenticator, log zerolog.Logger) *Hub {
	return &Hub{
		auth: auth,
		log:  log,
		upgrader: websocket.Upgrader{
			ReadBufferSize:  32 * 1024,
			WriteBufferSize: 32 * 1024,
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
		_ = d.c.ws.Close()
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
		_ = c.writeJSON(map[string]string{"type": "error", "code": "auth_invalid"})
		h.log.Info().Str("reason", err.Error()).Msg("relay_host_refused")
		return
	}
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
		for _, d := range hs.channels {
			_ = d.c.writeJSON(map[string]string{"type": "host_offline"})
			_ = d.c.ws.Close()
		}
		hs.mu.Unlock()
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
			if d != nil {
				_ = d.c.write(websocket.BinaryMessage, data[16:])
			}
		case websocket.TextMessage:
			var ctl struct {
				Type    string `json:"type"`
				Channel string `json:"channel"`
			}
			if json.Unmarshal(data, &ctl) == nil && ctl.Type == "close" {
				if raw, err := hex.DecodeString(ctl.Channel); err == nil && len(raw) == 16 {
					var ch [16]byte
					copy(ch[:], raw)
					hs.mu.Lock()
					d := hs.channels[ch]
					hs.mu.Unlock()
					if d != nil {
						_ = d.c.ws.Close()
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
		_ = c.writeJSON(map[string]string{"type": "error", "code": "auth_invalid"})
		h.log.Info().Str("reason", err.Error()).Msg("relay_device_refused")
		return
	}
	h.mu.Lock()
	hs := h.hosts[hostID]
	if hs == nil || hs.p.AccountID != p.AccountID {
		h.mu.Unlock()
		_ = c.writeJSON(map[string]string{"type": "error", "code": "host_offline"})
		return
	}
	if len(h.devices[p.ID]) >= maxPerDevice {
		h.mu.Unlock()
		_ = c.writeJSON(map[string]string{"type": "error", "code": "too_many_connections"})
		return
	}
	d := &deviceSession{p: p, c: c, host: hs}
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

	chHex := hex.EncodeToString(d.channel[:])
	_ = hs.c.writeJSON(map[string]string{"type": "open", "channel": chHex, "device": p.ID})
	_ = c.writeJSON(map[string]string{"type": "ready"})
	start := time.Now()
	var bytesIn int64
	stop := make(chan struct{})
	go keepalive(c, stop)
	armIdle(c)
	defer func() {
		close(stop)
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
			_ = c.writeJSON(map[string]string{"type": "error", "code": "rate_limited"})
			return
		}
		frame = append(frame[:0], d.channel[:]...)
		frame = append(frame, data...)
		if err := hs.c.write(websocket.BinaryMessage, frame); err != nil {
			return
		}
	}
}
