// Guest links (T3 "Share with guest"): a person without the app opens /g/<token> in a browser,
// types a name, watches one thread and proposes messages the owner approves one by one.
//
// The relay only serves the page and forwards each call to the owner's machine over its host
// socket ("guest_req" text frame, answered by "guest_res" frames). It stores nothing: the daemon
// checks the token (HMAC, expiry, revocation), the browser session and what the guest may read.
// Unlike device traffic, these calls are not end-to-end encrypted: the owner chose to show this
// one thread to a browser, and the relay sees that thread's filtered copy in transit, like any
// HTTPS reverse proxy. Tokens and bodies are never logged (the access log keeps the route
// pattern only).
package relay

import (
	"context"
	"crypto/rand"
	"embed"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"mime"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"fondation-ultra/services/account/internal/ratelimit"
)

//go:embed guestpage/*
var guestPage embed.FS

const (
	// guestMaxResponse bounds what one guest call may bring back (a file or a thread view).
	guestMaxResponse = 16 << 20
	// guestMaxRequest bounds a guest message with its files (base64 included).
	guestMaxRequest = 12 << 20
	// guestMaxPending bounds concurrent guest calls per host (long polls included).
	guestMaxPending = 64
	guestCallTimeout = 20 * time.Second
	guestViewWait    = 25 * time.Second
	guestCookie      = "fg"
)

var (
	// g1.<host_id>.<share_id>.<secret>.<mac>, as fondation-remote/src/guest_share.rs mints it.
	guestTokenRe = regexp.MustCompile(`^g1\.(host_[0-9a-f]{24})\.gs[0-9a-f]{16}\.[A-Za-z0-9_-]{32}\.[A-Za-z0-9_-]{22}$`)

	errGuestOffline = errors.New("host offline")
	errGuestBusy    = errors.New("too many guest calls")
	errGuestTimeout = errors.New("guest call timed out")
	errGuestTooBig  = errors.New("guest response too large")
)

// GuestResult is the owner's machine's answer to one guest call.
type GuestResult struct {
	Status      int
	ContentType string
	FileName    string
	Session     string
	Body        []byte
}

type guestCall struct {
	host    *hostSession
	res     GuestResult
	next    int
	done    chan struct{}
	err     error
	settled bool
}

// guestCalls holds the calls waiting for their "guest_res" frames. The zero value is ready.
type guestCalls struct {
	mu      sync.Mutex
	pending map[string]*guestCall
}

// deliver takes one "guest_res" frame from a host socket. It never blocks the host reader, and
// a frame only completes a call that this same host socket was asked.
func (g *guestCalls) deliver(hs *hostSession, data []byte) {
	var f struct {
		ID          string `json:"id"`
		Part        int    `json:"part"`
		Last        bool   `json:"last"`
		Status      int    `json:"status"`
		ContentType string `json:"content_type"`
		FileName    string `json:"file_name"`
		Session     string `json:"session"`
		Body        string `json:"body"`
	}
	if json.Unmarshal(data, &f) != nil {
		return
	}
	g.mu.Lock()
	defer g.mu.Unlock()
	c := g.pending[f.ID]
	if c == nil || c.host != hs || c.settled || f.Part != c.next {
		return
	}
	chunk, err := base64.StdEncoding.DecodeString(f.Body)
	if err != nil {
		c.err, c.settled = errGuestTooBig, true
		close(c.done)
		return
	}
	if f.Part == 0 {
		c.res.Status, c.res.ContentType, c.res.FileName, c.res.Session = f.Status, f.ContentType, f.FileName, f.Session
	}
	if len(c.res.Body)+len(chunk) > guestMaxResponse {
		c.err, c.settled = errGuestTooBig, true
		close(c.done)
		return
	}
	c.res.Body = append(c.res.Body, chunk...)
	c.next++
	if f.Last {
		c.settled = true
		close(c.done)
	}
}

// GuestCall forwards one guest call to a host and waits for its whole answer.
func (h *Hub) GuestCall(ctx context.Context, hostID, op, token, session string, body any, timeout time.Duration) (GuestResult, error) {
	h.mu.Lock()
	hs := h.hosts[hostID]
	h.mu.Unlock()
	if hs == nil {
		return GuestResult{}, errGuestOffline
	}
	raw := make([]byte, 12)
	if _, err := rand.Read(raw); err != nil {
		return GuestResult{}, err
	}
	id := hex.EncodeToString(raw)
	c := &guestCall{host: hs, done: make(chan struct{})}
	g := &h.guest
	g.mu.Lock()
	if g.pending == nil {
		g.pending = map[string]*guestCall{}
	}
	n := 0
	for _, p := range g.pending {
		if p.host == hs {
			n++
		}
	}
	if n >= guestMaxPending {
		g.mu.Unlock()
		return GuestResult{}, errGuestBusy
	}
	g.pending[id] = c
	g.mu.Unlock()
	defer func() {
		g.mu.Lock()
		delete(g.pending, id)
		g.mu.Unlock()
	}()
	if err := hs.c.writeJSON(map[string]any{"type": "guest_req", "id": id, "op": op, "token": token, "session": session, "body": body}); err != nil {
		return GuestResult{}, errGuestOffline
	}
	t := time.NewTimer(timeout)
	defer t.Stop()
	select {
	case <-c.done:
		g.mu.Lock()
		res, err := c.res, c.err
		g.mu.Unlock()
		return res, err
	case <-t.C:
		return GuestResult{}, errGuestTimeout
	case <-ctx.Done():
		return GuestResult{}, ctx.Err()
	}
}

// guestHTTP serves the guest page and its API.
type guestHTTP struct {
	hub      *Hub
	clientIP func(*http.Request) string
	// Every guest request, per IP and per link.
	perIP    *ratelimit.Limiter
	perToken *ratelimit.Limiter
	// Joining and posting a message, per IP.
	writes *ratelimit.Limiter
}

// RegisterGuestRoutes adds the guest page (/g/<token>) and its API to mux.
func RegisterGuestRoutes(mux *http.ServeMux, h *Hub, clientIP func(*http.Request) string) {
	g := &guestHTTP{
		hub:      h,
		clientIP: clientIP,
		perIP:    ratelimit.New(240, time.Minute),
		perToken: ratelimit.New(240, time.Minute),
		writes:   ratelimit.New(20, time.Minute),
	}
	mux.HandleFunc("GET /g/_/{file}", g.static)
	mux.HandleFunc("GET /g/{token}", g.page)
	mux.HandleFunc("GET /g/{token}/api/session", g.session)
	mux.HandleFunc("POST /g/{token}/api/redeem", g.redeem)
	mux.HandleFunc("GET /g/{token}/api/view", g.view)
	mux.HandleFunc("POST /g/{token}/api/messages", g.submit)
	mux.HandleFunc("GET /g/{token}/api/file/{id}", g.file)
}

func securityHeaders(w http.ResponseWriter) {
	hd := w.Header()
	hd.Set("Cache-Control", "no-store")
	hd.Set("X-Content-Type-Options", "nosniff")
	// The token is in the URL: never send it to another site.
	hd.Set("Referrer-Policy", "no-referrer")
	hd.Set("X-Robots-Tag", "noindex, nofollow")
	hd.Set("X-Frame-Options", "DENY")
}

const pageCSP = "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' blob:; connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"

func (g *guestHTTP) static(w http.ResponseWriter, r *http.Request) {
	name := r.PathValue("file")
	types := map[string]string{"guest.js": "text/javascript; charset=utf-8", "guest.css": "text/css; charset=utf-8"}
	ct, ok := types[name]
	if !ok {
		http.NotFound(w, r)
		return
	}
	b, err := guestPage.ReadFile("guestpage/" + name)
	if err != nil {
		http.NotFound(w, r)
		return
	}
	w.Header().Set("Content-Type", ct)
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Cache-Control", "public, max-age=300")
	_, _ = w.Write(b)
}

func (g *guestHTTP) page(w http.ResponseWriter, r *http.Request) {
	securityHeaders(w)
	w.Header().Set("Content-Security-Policy", pageCSP)
	b, _ := guestPage.ReadFile("guestpage/index.html")
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	_, _ = w.Write(b)
}

func guestJSON(w http.ResponseWriter, status int, reason, message string) {
	securityHeaders(w)
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(map[string]string{"reason": reason, "message": message})
}

// admit checks the link's shape and the rate limits before anything reaches a host.
func (g *guestHTTP) admit(w http.ResponseWriter, r *http.Request, write bool) (token, hostID string, ok bool) {
	ip := g.clientIP(r)
	if !g.perIP.Allow(ip) || (write && !g.writes.Allow(ip)) {
		g.hub.Metrics.RateLimited.Add(1)
		guestJSON(w, http.StatusTooManyRequests, "rate_limited", "Too many requests. Try again in a moment.")
		return "", "", false
	}
	token = r.PathValue("token")
	m := guestTokenRe.FindStringSubmatch(token)
	if m == nil {
		guestJSON(w, http.StatusForbidden, "invalid", "This link has ended or is not valid")
		return "", "", false
	}
	if !g.perToken.Allow(token) {
		g.hub.Metrics.RateLimited.Add(1)
		guestJSON(w, http.StatusTooManyRequests, "rate_limited", "Too many requests. Try again in a moment.")
		return "", "", false
	}
	if write {
		// A cross-site page cannot post as the guest (the cookie is SameSite=Strict as well).
		if o := r.Header.Get("Origin"); o != "" {
			u, err := url.Parse(o)
			if err != nil || u.Host != r.Host {
				guestJSON(w, http.StatusForbidden, "invalid", "The request was not valid.")
				return "", "", false
			}
		}
		if !strings.HasPrefix(r.Header.Get("Content-Type"), "application/json") {
			guestJSON(w, http.StatusUnsupportedMediaType, "invalid", "The request was not valid.")
			return "", "", false
		}
	}
	return token, m[1], true
}

func sessionOf(r *http.Request) string {
	if c, err := r.Cookie(guestCookie); err == nil {
		return c.Value
	}
	return ""
}

func secureRequest(r *http.Request) bool {
	if r.TLS != nil || r.Header.Get("X-Forwarded-Proto") == "https" {
		return true
	}
	host := r.Host
	if h, _, ok := strings.Cut(host, ":"); ok {
		host = h
	}
	// Browsers accept Secure cookies on loopback over plain HTTP (local relay).
	return host == "localhost" || host == "127.0.0.1"
}

func (g *guestHTTP) forward(w http.ResponseWriter, r *http.Request, op, token, hostID string, body any, timeout time.Duration) (GuestResult, bool) {
	res, err := g.hub.GuestCall(r.Context(), hostID, op, token, sessionOf(r), body, timeout)
	switch {
	case errors.Is(err, errGuestOffline):
		guestJSON(w, http.StatusServiceUnavailable, "offline", "The owner's computer is offline.")
		return res, false
	case errors.Is(err, errGuestBusy):
		guestJSON(w, http.StatusServiceUnavailable, "busy", "Too many requests. Try again in a moment.")
		return res, false
	case errors.Is(err, context.Canceled):
		return res, false
	case err != nil:
		guestJSON(w, http.StatusGatewayTimeout, "timeout", "Could not reach the server.")
		return res, false
	}
	if res.Status < 200 || res.Status > 599 {
		res.Status = http.StatusBadGateway
	}
	return res, true
}

// writeJSONResult relays a JSON answer as is (the daemon writes only JSON on these routes).
func writeJSONResult(w http.ResponseWriter, res GuestResult) {
	securityHeaders(w)
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(res.Status)
	_, _ = w.Write(res.Body)
}

func (g *guestHTTP) session(w http.ResponseWriter, r *http.Request) {
	token, hostID, ok := g.admit(w, r, false)
	if !ok {
		return
	}
	if res, ok := g.forward(w, r, "session", token, hostID, map[string]any{}, guestCallTimeout); ok {
		writeJSONResult(w, res)
	}
}

func readGuestBody(w http.ResponseWriter, r *http.Request, limit int64) (map[string]any, bool) {
	var body map[string]any
	dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, limit))
	if err := dec.Decode(&body); err != nil || body == nil {
		var tooBig *http.MaxBytesError
		if errors.As(err, &tooBig) {
			guestJSON(w, http.StatusRequestEntityTooLarge, "too_large", "Files can total up to 8 MB.")
		} else {
			guestJSON(w, http.StatusBadRequest, "invalid", "The request was not valid.")
		}
		return nil, false
	}
	_, _ = io.Copy(io.Discard, r.Body)
	return body, true
}

func (g *guestHTTP) redeem(w http.ResponseWriter, r *http.Request) {
	token, hostID, ok := g.admit(w, r, true)
	if !ok {
		return
	}
	body, ok := readGuestBody(w, r, 4<<10)
	if !ok {
		return
	}
	name, _ := body["name"].(string)
	res, ok := g.forward(w, r, "redeem", token, hostID, map[string]any{"name": name}, guestCallTimeout)
	if !ok {
		return
	}
	if res.Session != "" && res.Status == http.StatusOK {
		http.SetCookie(w, &http.Cookie{
			Name:     guestCookie,
			Value:    res.Session,
			Path:     "/g/" + token,
			MaxAge:   24 * 60 * 60,
			HttpOnly: true,
			Secure:   secureRequest(r),
			SameSite: http.SameSiteStrictMode,
		})
	}
	writeJSONResult(w, res)
}

func (g *guestHTTP) view(w http.ResponseWriter, r *http.Request) {
	token, hostID, ok := g.admit(w, r, false)
	if !ok {
		return
	}
	body := map[string]any{}
	if rev, err := strconv.ParseUint(r.URL.Query().Get("rev"), 10, 64); err == nil {
		body["rev"] = rev
		body["waitMs"] = guestViewWait.Milliseconds()
	}
	if res, ok := g.forward(w, r, "view", token, hostID, body, guestViewWait+10*time.Second); ok {
		writeJSONResult(w, res)
	}
}

func (g *guestHTTP) submit(w http.ResponseWriter, r *http.Request) {
	token, hostID, ok := g.admit(w, r, true)
	if !ok {
		return
	}
	body, ok := readGuestBody(w, r, guestMaxRequest)
	if !ok {
		return
	}
	clean := map[string]any{"shareId": body["shareId"], "text": body["text"], "files": body["files"]}
	if res, ok := g.forward(w, r, "submit", token, hostID, clean, guestCallTimeout+10*time.Second); ok {
		writeJSONResult(w, res)
	}
}

// inlineImages are the only types a guest browser renders from a file response.
var inlineImages = map[string]bool{"image/png": true, "image/jpeg": true, "image/gif": true, "image/webp": true}

func (g *guestHTTP) file(w http.ResponseWriter, r *http.Request) {
	token, hostID, ok := g.admit(w, r, false)
	if !ok {
		return
	}
	id := r.PathValue("id")
	if len(id) == 0 || len(id) > 128 {
		guestJSON(w, http.StatusNotFound, "not_found", "This file is not in the thread.")
		return
	}
	res, ok := g.forward(w, r, "file", token, hostID, map[string]any{"id": id}, guestCallTimeout+20*time.Second)
	if !ok {
		return
	}
	if res.Status != http.StatusOK || res.ContentType == "application/json" {
		writeJSONResult(w, res)
		return
	}
	securityHeaders(w)
	// A file never runs as a page on this origin, whatever its bytes.
	w.Header().Set("Content-Security-Policy", "default-src 'none'; sandbox")
	disposition := "attachment"
	ct := "application/octet-stream"
	if inlineImages[res.ContentType] {
		ct, disposition = res.ContentType, "inline"
	}
	name := res.FileName
	if name == "" {
		name = "file"
	}
	w.Header().Set("Content-Type", ct)
	w.Header().Set("Content-Disposition", mime.FormatMediaType(disposition, map[string]string{"filename": name}))
	w.Header().Set("Content-Length", strconv.Itoa(len(res.Body)))
	_, _ = w.Write(res.Body)
}

// dropHost fails at once every call waiting on a host socket that just closed.
func (g *guestCalls) dropHost(hs *hostSession) {
	g.mu.Lock()
	defer g.mu.Unlock()
	for _, c := range g.pending {
		if c.host == hs && !c.settled {
			c.err, c.settled = errGuestOffline, true
			close(c.done)
		}
	}
}
