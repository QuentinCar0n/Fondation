package app

// Fondation Connect, second lot (`connect link|status|unlink`, host spaces,
// webhook requests kept while a machine is offline, activity push).
//
// - CLI link codes: a machine without an account asks for a code (`POST /v1/hosts/link`),
//   prints it, and an approved device types it, checks the keys behind it and signs the
//   machine certificate. The code is the approval code of the machine keys: 13 characters, or
//   the 8 that apps and machines before them use. Either form finds the machine.
// - Host spaces: an account links at most `MAX_HOSTS_PER_ACCOUNT` machines at once.
//   Deregistering a machine (from a device or from the machine itself) frees its space,
//   closes its relay socket and drops its held webhook requests.
// - Held webhooks: `POST /v1/hooks/{host}/{token}` is public. The request is sealed to the
//   machine's Noise key (package sealed), stored at most 24 h, then sent in order on the
//   machine's relay socket. The machine acknowledges each one; an acknowledged request is
//   deleted. The machine keeps the ids it already ran, so a replay never runs twice.
// - Push: see push.go (APNs, off until its key is configured).

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/rs/zerolog"

	"fondation-ultra/services/account/internal/apns"
	"fondation-ultra/services/account/internal/certs"
	"fondation-ultra/services/account/internal/ratelimit"
	"fondation-ultra/services/account/internal/sealed"
)

// hostLinkTTL is how long a code printed by `fondationd connect link` stays valid.
const hostLinkTTL = 10 * time.Minute

// hookBatch is how many held requests one pump pass sends.
const hookBatch = 50

type hookAck struct {
	Type   string `json:"type"`
	ID     int64  `json:"id"`
	Status string `json:"status"`
}

type hookPump struct {
	mu       sync.Mutex
	running  bool
	again    bool
	gen      int
	lastSent int64
}

type connectState struct {
	mu         sync.Mutex
	pumps      map[string]*hookPump
	waiters    map[int64]chan hookAck
	hookRate   *ratelimit.Limiter // per machine
	linkLookup *ratelimit.Limiter // per account: codes cannot be enumerated
	ackWait    time.Duration
	apns       *apns.Client
	pushRate   *ratelimit.Limiter // per machine
}

// initConnect wires the relay callbacks and the hourly cleanup.
func (s *Server) initConnect() {
	s.connect = &connectState{
		pumps:      map[string]*hookPump{},
		waiters:    map[int64]chan hookAck{},
		hookRate:   ratelimit.New(120, time.Minute),
		linkLookup: ratelimit.New(20, time.Minute),
		ackWait:    8 * time.Second,
		pushRate:   ratelimit.New(120, time.Minute),
	}
	s.initPush()
	s.relay.OnHostReady = func(hostID string) { s.kickWebhooks(hostID, true) }
	s.relay.OnHostText = s.onHostText
	go s.connectJanitor()
}

func (s *Server) connectRoutes(mux *http.ServeMux) {
	mux.HandleFunc("POST /v1/hosts/link", s.limited(s.createHostLink))
	mux.HandleFunc("GET /v1/host-links/{code}", s.authed(true, s.getHostLink))
	mux.HandleFunc("POST /v1/host-links/{code}/approve", s.authed(true, s.approveHostLink))
	mux.HandleFunc("DELETE /v1/hosts/me", s.unlinkSelf)
	mux.HandleFunc("GET /v1/hosts/me/connect", s.hostConnectInfo)
	mux.HandleFunc("POST /v1/hooks/{host}/{token}", s.receiveWebhook)
	s.pushRoutes(mux)
}

func (s *Server) connectJanitor() {
	t := time.NewTicker(10 * time.Minute)
	defer t.Stop()
	for range t.C {
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		_, _ = s.db.Exec(ctx, `DELETE FROM webhook_queue WHERE expires_at < now()`)
		_, _ = s.db.Exec(ctx, `DELETE FROM host_links WHERE expires_at < now()`)
		_, _ = s.db.Exec(ctx, `DELETE FROM live_activity_tokens WHERE expires_at < now()`)
		cancel()
	}
}

// ── Host spaces ──

func (s *Server) hostsUsed(ctx context.Context, accountID, except string) (int, error) {
	var n int
	err := s.db.QueryRow(ctx, `SELECT count(*) FROM hosts WHERE account_id = $1 AND status = 'approved' AND id <> $2`, accountID, except).Scan(&n)
	return n, err
}

// hostSpaceFree answers false (and writes the error) when the account has no space left
// for machine hostID. A machine already linked to the account keeps its own space.
func (s *Server) hostSpaceFree(w http.ResponseWriter, r *http.Request, accountID, hostID string) bool {
	used, err := s.hostsUsed(r.Context(), accountID, hostID)
	if err != nil {
		s.internalErr(w, r, err, "host_quota_failed")
		return false
	}
	if limit := s.cfg.HostLimit(); used >= limit {
		writeErr(w, http.StatusConflict, "host_limit", fmt.Sprintf(
			"All %d host spaces of this account are in use. Deregister a machine in Settings > Fondation Connect to free one.", limit))
		return false
	}
	return true
}

// hostRemoved runs after a machine left the account: its held requests go, its socket closes.
func (s *Server) hostRemoved(ctx context.Context, hostID string) {
	_, _ = s.db.Exec(ctx, `DELETE FROM webhook_queue WHERE host_id = $1`, hostID)
	// Tell the machine first, so it stops at once instead of retrying a refused login.
	s.relay.SendHost(hostID, []byte(`{"type":"host_removed"}`))
	s.relay.DisconnectHost(hostID)
}

// ── `fondationd connect link` ──

func (s *Server) createHostLink(w http.ResponseWriter, r *http.Request) {
	var body hostKeys
	if err := readJSON(r, &body); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_request", "Malformed request.")
		return
	}
	id, noise, sign, err := body.parse("host-link", "link")
	if err != nil {
		writeErr(w, http.StatusBadRequest, "bad_host", "This machine's keys could not be verified.")
		return
	}
	ctx := r.Context()
	token := "fht_" + randomToken(32)
	code := certs.ApprovalCode(sign, noise)
	expires := s.now().Add(hostLinkTTL)
	_, err = s.db.Exec(ctx, `INSERT INTO host_links (code, host_id, name, os, arch, version, noise_pub, sign_pub, host_token_hash, requested_ip, expires_at)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11)
		ON CONFLICT (code) DO UPDATE SET name = EXCLUDED.name, os = EXCLUDED.os, arch = EXCLUDED.arch, version = EXCLUDED.version,
			host_token_hash = EXCLUDED.host_token_hash, requested_ip = EXCLUDED.requested_ip, created_at = now(), expires_at = EXCLUDED.expires_at`,
		code, id, truncate(strings.TrimSpace(body.Name), 80), truncate(body.OS, 20), truncate(body.Arch, 20), truncate(body.Version, 40),
		noise, sign, hashSecret(token), s.clientIP(r), expires)
	if err != nil {
		s.internalErr(w, r, err, "host_link_failed")
		return
	}
	writeJSON(w, http.StatusAccepted, map[string]any{"host_id": id, "host_token": token, "code": code, "code_v2": certs.ApprovalCodeV2(sign, noise), "expires_at": expires, "status": "pending"})
}

type hostLinkRow struct {
	HostID, Name, OS, Arch, Version, IP string
	Noise, Sign, TokenHash              []byte
	Created, Expires                    time.Time
}

// loadHostLink finds the machine that waits with a typed code, in either form (certs.ParseCode).
func (s *Server) loadHostLink(ctx context.Context, typed string) (hostLinkRow, error) {
	code := certs.ParseCode(typed)
	if code == "" {
		return hostLinkRow{}, pgx.ErrNoRows
	}
	where, arg, codeOf := "code = $1", any(code), certs.ApprovalCode
	if key, ok := certs.CodeKey(code); ok {
		where, arg, codeOf = "code_key = $1", key, certs.ApprovalCodeV2
	}
	rows, err := s.db.Query(ctx, `SELECT host_id, name, os, arch, version, requested_ip, noise_pub, sign_pub, host_token_hash, created_at, expires_at
		FROM host_links WHERE `+where+` AND expires_at > $2`, arg, s.now())
	if err != nil {
		return hostLinkRow{}, err
	}
	defer rows.Close()
	for rows.Next() {
		var l hostLinkRow
		if err := rows.Scan(&l.HostID, &l.Name, &l.OS, &l.Arch, &l.Version, &l.IP, &l.Noise, &l.Sign, &l.TokenHash, &l.Created, &l.Expires); err != nil {
			return hostLinkRow{}, err
		}
		if codeOf(l.Sign, l.Noise) == code {
			return l, nil
		}
	}
	if err := rows.Err(); err != nil {
		return hostLinkRow{}, err
	}
	return hostLinkRow{}, pgx.ErrNoRows
}

func (s *Server) getHostLink(w http.ResponseWriter, r *http.Request) {
	p := principalFrom(r.Context())
	if !s.connect.linkLookup.Allow(p.AccountID) {
		writeErr(w, http.StatusTooManyRequests, "rate_limited", "Too many codes tried. Try again in a minute.")
		return
	}
	l, err := s.loadHostLink(r.Context(), r.PathValue("code"))
	if errors.Is(err, pgx.ErrNoRows) {
		writeErr(w, http.StatusNotFound, "not_found", "No machine is waiting with this code. Run `fondationd connect link` again on it.")
		return
	}
	if err != nil {
		s.internalErr(w, r, err, "host_link_lookup_failed")
		return
	}
	used, _ := s.hostsUsed(r.Context(), p.AccountID, l.HostID)
	writeJSON(w, http.StatusOK, map[string]any{
		"id": l.HostID, "name": l.Name, "os": l.OS, "arch": l.Arch, "version": l.Version,
		"noise_pub": b64(l.Noise), "sign_pub": b64(l.Sign), "code": certs.ApprovalCode(l.Sign, l.Noise), "code_v2": certs.ApprovalCodeV2(l.Sign, l.Noise), "requested_ip": l.IP,
		"online": false, "created_at": l.Created, "expires_at": l.Expires, "host_limit": s.cfg.HostLimit(), "hosts_used": used,
	})
}

func (s *Server) approveHostLink(w http.ResponseWriter, r *http.Request) {
	p := principalFrom(r.Context())
	ctx := r.Context()
	var body struct {
		CertSig string `json:"cert_sig"`
	}
	if err := readJSON(r, &body); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_request", "cert_sig is required.")
		return
	}
	approverPub, err := s.loadSignPub(ctx, p.AccountID, p.DeviceID)
	if err != nil {
		writeErr(w, http.StatusForbidden, "not_authorized", "Only an approved device can add a machine.")
		return
	}
	l, err := s.loadHostLink(ctx, r.PathValue("code"))
	if errors.Is(err, pgx.ErrNoRows) {
		writeErr(w, http.StatusNotFound, "not_found", "This code expired. Run `fondationd connect link` again on the machine.")
		return
	}
	if err != nil {
		s.internalErr(w, r, err, "approve_host_link_failed")
		return
	}
	sig, err := unb64(body.CertSig)
	if err != nil || certs.Verify(approverPub, certs.HostCert(l.HostID, l.Noise, l.Sign, p.DeviceID), sig) != nil {
		writeErr(w, http.StatusBadRequest, "bad_signature", "This machine's key does not match the code. Do not add it.")
		return
	}
	if !s.hostSpaceFree(w, r, p.AccountID, l.HostID) {
		return
	}
	tx, err := s.db.Begin(ctx)
	if err != nil {
		s.internalErr(w, r, err, "approve_host_link_failed")
		return
	}
	defer func() { _ = tx.Rollback(context.Background()) }()
	tag, err := tx.Exec(ctx, `INSERT INTO hosts (id, account_id, name, os, arch, version, noise_pub, sign_pub, status, host_token_hash, issuer_device_id, cert_sig, requested_ip, approved_at)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8, 'approved', $9, $10, $11, $12, now())
		ON CONFLICT (id) DO UPDATE SET account_id = EXCLUDED.account_id, name = EXCLUDED.name, os = EXCLUDED.os, arch = EXCLUDED.arch,
			version = EXCLUDED.version, noise_pub = EXCLUDED.noise_pub, host_token_hash = EXCLUDED.host_token_hash, status = 'approved',
			issuer_device_id = EXCLUDED.issuer_device_id, cert_sig = EXCLUDED.cert_sig, approved_at = now(), revoked_at = NULL
		WHERE hosts.account_id = EXCLUDED.account_id OR hosts.status <> 'approved'`,
		l.HostID, p.AccountID, l.Name, l.OS, l.Arch, l.Version, l.Noise, l.Sign, l.TokenHash, p.DeviceID, sig, l.IP)
	if err != nil {
		s.internalErr(w, r, err, "approve_host_link_failed")
		return
	}
	if tag.RowsAffected() == 0 {
		writeErr(w, http.StatusConflict, "already_registered", "This machine is linked to another account. Run `fondationd connect unlink` on it first.")
		return
	}
	if _, err := tx.Exec(ctx, `DELETE FROM host_links WHERE host_id = $1`, l.HostID); err != nil {
		s.internalErr(w, r, err, "approve_host_link_failed")
		return
	}
	if err := tx.Commit(ctx); err != nil {
		s.internalErr(w, r, err, "approve_host_link_failed")
		return
	}
	s.audit(ctx, s.db, p.AccountID, p.DeviceID, "host_added", l.HostID, s.clientIP(r), map[string]any{"via": "link_code"})
	writeJSON(w, http.StatusOK, map[string]any{"approved": true, "host_id": l.HostID})
}

// ── Machine-side routes (Authorization: Host <token>) ──

func hostToken(r *http.Request) string {
	t, _ := strings.CutPrefix(r.Header.Get("Authorization"), "Host ")
	return t
}

// unlinkSelf is `fondationd connect unlink`: the machine leaves the account and frees its
// host space. A code still waiting is dropped as well.
func (s *Server) unlinkSelf(w http.ResponseWriter, r *http.Request) {
	token := hostToken(r)
	if token == "" {
		writeErr(w, http.StatusUnauthorized, "auth_invalid", "Missing host credential.")
		return
	}
	ctx := r.Context()
	link, _ := s.db.Exec(ctx, `DELETE FROM host_links WHERE host_token_hash = $1`, hashSecret(token))
	h, err := s.hostByToken(ctx, token)
	if errors.Is(err, pgx.ErrNoRows) {
		if link.RowsAffected() > 0 {
			w.WriteHeader(http.StatusNoContent)
			return
		}
		writeErr(w, http.StatusNotFound, "not_found", "This machine is not on a Fondation Connect account.")
		return
	}
	if err != nil {
		s.internalErr(w, r, err, "unlink_host_failed")
		return
	}
	if _, err := s.db.Exec(ctx, `UPDATE hosts SET status = 'revoked', revoked_at = now() WHERE id = $1 AND status IN ('approved', 'pending')`, h.ID); err != nil {
		s.internalErr(w, r, err, "unlink_host_failed")
		return
	}
	s.audit(ctx, s.db, h.AccountID, h.ID, "host_unlinked", h.ID, s.clientIP(r), nil)
	s.hostRemoved(ctx, h.ID)
	w.WriteHeader(http.StatusNoContent)
}

// hostConnectInfo feeds `fondationd connect status`: webhook address, held requests, host
// spaces and push availability.
func (s *Server) hostConnectInfo(w http.ResponseWriter, r *http.Request) {
	ctx := r.Context()
	h, err := s.hostByToken(ctx, hostToken(r))
	if err != nil || h.Status != "approved" {
		writeErr(w, http.StatusUnauthorized, "auth_invalid", "This machine is not linked.")
		return
	}
	var queued int
	var oldest *time.Time
	if err := s.db.QueryRow(ctx, `SELECT count(*), min(created_at) FROM webhook_queue WHERE host_id = $1 AND expires_at > now()`, h.ID).Scan(&queued, &oldest); err != nil {
		s.internalErr(w, r, err, "host_connect_info_failed")
		return
	}
	used, _ := s.hostsUsed(ctx, h.AccountID, "")
	ttl, maxBody, maxQueued := s.cfg.WebhookLimits()
	writeJSON(w, http.StatusOK, map[string]any{
		"webhook_base":     s.cfg.PublicURL + "/v1/hooks/" + h.ID,
		"webhooks_queued":  queued,
		"webhooks_oldest":  oldest,
		"webhook_ttl_s":    int(ttl / time.Second),
		"webhook_max_body": maxBody,
		"webhook_max_held": maxQueued,
		"host_limit":       s.cfg.HostLimit(),
		"hosts_used":       used,
		"push_configured":  s.connect.apns != nil,
	})
}

// ── Held webhooks ──

var hookTokenRe = regexp.MustCompile(`^[A-Za-z0-9_-]{8,128}$`)

// hookEnvelope is what the machine decrypts: the request as it reached the service.
type hookEnvelope struct {
	V          int               `json:"v"`
	Token      string            `json:"token"`
	Method     string            `json:"method"`
	Query      string            `json:"query"`
	Headers    map[string]string `json:"headers"`
	Body       []byte            `json:"body"`
	ReceivedMs int64             `json:"received_ms"`
}

// Headers that describe the hop to the service, not the request.
var hopHeaders = map[string]bool{
	"host": true, "connection": true, "content-length": true, "transfer-encoding": true, "upgrade": true,
	"keep-alive": true, "te": true, "trailer": true, "proxy-authorization": true, "proxy-connection": true,
	"x-forwarded-for": true, "x-forwarded-proto": true, "x-forwarded-host": true, "x-real-ip": true,
	"x-envoy-external-address": true, "x-request-id": true,
}

func (s *Server) receiveWebhook(w http.ResponseWriter, r *http.Request) {
	hostID, token := r.PathValue("host"), r.PathValue("token")
	if !strings.HasPrefix(hostID, "host_") || !hookTokenRe.MatchString(token) {
		writeErr(w, http.StatusNotFound, "unknown_environment", "No Fondation Connect environment answers at this address.")
		return
	}
	if !s.connect.hookRate.Allow(hostID) {
		writeErr(w, http.StatusTooManyRequests, "rate_limited", "Too many webhook requests for this environment. Try again in a minute.")
		return
	}
	ttl, maxBody, maxQueued := s.cfg.WebhookLimits()
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, int64(maxBody)))
	if err != nil {
		writeErr(w, http.StatusRequestEntityTooLarge, "too_large", fmt.Sprintf("Webhook bodies are limited to %d KiB.", maxBody/1024))
		return
	}
	ctx := r.Context()
	var status string
	var noise []byte
	err = s.db.QueryRow(ctx, `SELECT status, noise_pub FROM hosts WHERE id = $1`, hostID).Scan(&status, &noise)
	if errors.Is(err, pgx.ErrNoRows) || (err == nil && status != "approved") {
		writeErr(w, http.StatusNotFound, "unknown_environment", "No Fondation Connect environment answers at this address.")
		return
	}
	if err != nil {
		s.internalErr(w, r, err, "webhook_receive_failed")
		return
	}
	var queued int
	if err := s.db.QueryRow(ctx, `SELECT count(*) FROM webhook_queue WHERE host_id = $1 AND expires_at > now()`, hostID).Scan(&queued); err != nil {
		s.internalErr(w, r, err, "webhook_receive_failed")
		return
	}
	if queued >= maxQueued {
		writeErr(w, http.StatusTooManyRequests, "queue_full", fmt.Sprintf(
			"This environment already has %d webhook requests waiting. Fondation Connect keeps them for up to 24 hours while it is offline.", queued))
		return
	}
	headers := map[string]string{}
	for k, v := range r.Header {
		lk := strings.ToLower(k)
		if !hopHeaders[lk] {
			headers[lk] = strings.Join(v, ", ")
		}
	}
	plain, _ := json.Marshal(hookEnvelope{V: 1, Token: token, Method: r.Method, Query: r.URL.RawQuery, Headers: headers, Body: body, ReceivedMs: s.now().UnixMilli()})
	box, err := sealed.Seal(noise, sealed.Prologue(hostID), plain)
	if err != nil {
		s.internalErr(w, r, err, "webhook_seal_failed")
		return
	}
	expires := s.now().Add(ttl)
	var id int64
	if err := s.db.QueryRow(ctx, `INSERT INTO webhook_queue (host_id, sealed, size, expires_at) VALUES ($1, $2, $3, $4) RETURNING id`,
		hostID, box, len(body), expires).Scan(&id); err != nil {
		s.internalErr(w, r, err, "webhook_receive_failed")
		return
	}
	zerolog.Ctx(ctx).Info().Str("host_id", hostID).Int64("webhook_id", id).Int("bytes", len(body)).Msg("webhook_held")
	online := s.relay.HostOnline(hostID)
	var wait chan hookAck
	if online {
		wait = s.connect.waiter(id)
	}
	s.kickWebhooks(hostID, false)
	if online {
		select {
		case a := <-wait:
			writeJSON(w, http.StatusOK, map[string]any{"status": "delivered", "id": id, "result": a.Status})
			return
		case <-time.After(s.connect.ackWait):
		case <-ctx.Done():
		}
		s.connect.dropWaiter(id)
	}
	writeJSON(w, http.StatusAccepted, map[string]any{"status": "queued", "id": id, "expires_at": expires, "online": online})
}

func (c *connectState) waiter(id int64) chan hookAck {
	ch := make(chan hookAck, 1)
	c.mu.Lock()
	c.waiters[id] = ch
	c.mu.Unlock()
	return ch
}

func (c *connectState) dropWaiter(id int64) {
	c.mu.Lock()
	delete(c.waiters, id)
	c.mu.Unlock()
}

// kickWebhooks sends what the machine has not received yet, in id order, from a single
// goroutine per machine. reset (a new socket) starts over from the oldest held request.
func (s *Server) kickWebhooks(hostID string, reset bool) {
	c := s.connect
	c.mu.Lock()
	p := c.pumps[hostID]
	if p == nil {
		p = &hookPump{}
		c.pumps[hostID] = p
	}
	c.mu.Unlock()
	p.mu.Lock()
	if reset {
		p.lastSent = 0
		p.gen++
	}
	if p.running {
		p.again = true
		p.mu.Unlock()
		return
	}
	p.running = true
	p.mu.Unlock()
	go s.pumpWebhooks(hostID, p)
}

func (s *Server) pumpWebhooks(hostID string, p *hookPump) {
	for {
		p.mu.Lock()
		after, gen := p.lastSent, p.gen
		p.again = false
		p.mu.Unlock()
		sent, more := s.sendHeldWebhooks(hostID, after, func(id int64) {
			p.mu.Lock()
			if p.gen == gen && id > p.lastSent {
				p.lastSent = id
			}
			p.mu.Unlock()
		})
		p.mu.Lock()
		if !p.again && !(sent && more) {
			p.running = false
			p.mu.Unlock()
			return
		}
		p.mu.Unlock()
	}
}

// sendHeldWebhooks sends one batch after id `after`. sent is false when the machine is
// offline; more is true when the batch was full.
func (s *Server) sendHeldWebhooks(hostID string, after int64, mark func(int64)) (sent, more bool) {
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	rows, err := s.db.Query(ctx, `SELECT id, sealed, created_at FROM webhook_queue WHERE host_id = $1 AND id > $2 AND expires_at > now() ORDER BY id LIMIT $3`,
		hostID, after, hookBatch)
	if err != nil {
		return false, false
	}
	type held struct {
		id  int64
		box []byte
		at  time.Time
	}
	var batch []held
	for rows.Next() {
		var h held
		if rows.Scan(&h.id, &h.box, &h.at) == nil {
			batch = append(batch, h)
		}
	}
	rows.Close()
	for _, h := range batch {
		msg, _ := json.Marshal(map[string]any{"type": "webhook", "id": h.id, "sealed": b64(h.box), "created_ms": h.at.UnixMilli()})
		if !s.relay.SendHost(hostID, msg) {
			return false, false
		}
		mark(h.id)
	}
	return true, len(batch) == hookBatch
}

// onHostText handles `{"type":"webhook_ack","id":N,"status":"triggered"}`.
func (s *Server) onHostText(hostID string, data []byte) {
	var a hookAck
	if json.Unmarshal(data, &a) != nil || a.Type != "webhook_ack" || a.ID <= 0 {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if _, err := s.db.Exec(ctx, `DELETE FROM webhook_queue WHERE id = $1 AND host_id = $2`, a.ID, hostID); err != nil {
		s.log.Warn().Err(err).Str("host_id", hostID).Msg("webhook_ack_failed")
		return
	}
	s.connect.mu.Lock()
	ch := s.connect.waiters[a.ID]
	delete(s.connect.waiters, a.ID)
	s.connect.mu.Unlock()
	if ch != nil {
		ch <- a
	}
}
