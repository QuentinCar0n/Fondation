// Package app is the HTTP API of the Fondation account service.
package app

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"regexp"
	"strings"
	"time"

	"github.com/go-webauthn/webauthn/webauthn"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/rs/zerolog"

	"fondation-ultra/services/account/internal/config"
	"fondation-ultra/services/account/internal/logging/httplog"
	"fondation-ultra/services/account/internal/mail"
	"fondation-ultra/services/account/internal/ratelimit"
	"fondation-ultra/services/account/internal/relay"
)

// Server holds the dependencies of every handler.
type Server struct {
	cfg      config.Config
	db       *pgxpool.Pool
	log      zerolog.Logger
	mail     mail.Sender
	testMail *mail.Mailbox
	apple    *AppleVerifier
	webauthn *webauthn.WebAuthn
	relay    *relay.Hub
	connect  *connectState
	http     *http.Client
	now      func() time.Time

	limitAuthIP    *ratelimit.Limiter
	limitEmailAddr *ratelimit.Limiter
	limitEmailIP   *ratelimit.Limiter
	limitAccount   *ratelimit.Limiter
}

// New builds the server.
func New(cfg config.Config, db *pgxpool.Pool, log zerolog.Logger, sender mail.Sender) (*Server, error) {
	wa, err := webauthn.New(&webauthn.Config{
		RPID:          cfg.WebAuthnRPID,
		RPDisplayName: "Fondation",
		RPOrigins:     cfg.WebAuthnOrigins,
	})
	if err != nil {
		return nil, err
	}
	s := &Server{
		cfg:            cfg,
		db:             db,
		log:            log,
		mail:           sender,
		testMail:       mail.NewMailbox(64),
		apple:          NewAppleVerifier(cfg.AppleJWKSURL, cfg.AppleAudience),
		webauthn:       wa,
		http:           &http.Client{Timeout: 10 * time.Second},
		now:            time.Now,
		limitAuthIP:    ratelimit.New(30, time.Minute),
		limitEmailAddr: ratelimit.New(5, time.Hour),
		limitEmailIP:   ratelimit.New(20, time.Hour),
		limitAccount:   ratelimit.New(300, time.Minute),
	}
	s.relay = relay.NewHub(relayAuth{s}, log)
	s.initConnect()
	return s, nil
}

// Relay exposes the relay hub (tests).
func (s *Server) Relay() *relay.Hub { return s.relay }

// Handler returns the full HTTP handler with the shared logging middleware.
func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", s.healthz)
	mux.HandleFunc("GET /livez", s.livez)
	mux.HandleFunc("GET /metrics", s.metrics)
	mux.HandleFunc("GET /v1/auth/providers", s.providers)
	mux.HandleFunc("GET /v1/test/mailbox", s.testMailbox)
	mux.HandleFunc("GET /.well-known/apple-app-site-association", s.aasa)
	mux.HandleFunc("GET /apple-app-site-association", s.aasa)
	mux.HandleFunc("GET /favicon.svg", serveStatic("image/svg+xml", faviconSVG))
	mux.HandleFunc("GET /apple-touch-icon.png", serveStatic("image/png", appleTouchIcon))
	mux.HandleFunc("GET /v1/updates/{channel}/{file}", s.updates)

	mux.HandleFunc("POST /v1/auth/email/start", s.limited(s.emailStart))
	mux.HandleFunc("POST /v1/auth/email/verify", s.limited(s.emailVerify))
	mux.HandleFunc("GET /auth/email", s.emailLanding)
	mux.HandleFunc("POST /v1/auth/apple", s.limited(s.appleSignIn))
	mux.HandleFunc("GET /v1/auth/github/start", s.limited(s.githubStart))
	mux.HandleFunc("GET /v1/auth/github/callback", s.limited(s.githubCallback))
	mux.HandleFunc("POST /v1/auth/exchange", s.limited(s.exchangeLoginCode))
	mux.HandleFunc("POST /v1/auth/passkey/login/begin", s.limited(s.passkeyLoginBegin))
	mux.HandleFunc("POST /v1/auth/passkey/login/finish", s.limited(s.passkeyLoginFinish))
	mux.HandleFunc("POST /v1/auth/refresh", s.limited(s.refresh))
	mux.HandleFunc("POST /v1/auth/logout", s.authed(false, s.logout))

	mux.HandleFunc("GET /v1/account", s.authed(false, s.getAccount))
	mux.HandleFunc("PATCH /v1/account", s.authed(true, s.patchAccount))
	mux.HandleFunc("POST /v1/account/link/email", s.authed(true, s.linkEmail))
	mux.HandleFunc("POST /v1/account/link/apple", s.authed(true, s.linkApple))
	mux.HandleFunc("POST /v1/account/link/github", s.authed(true, s.linkGitHub))
	mux.HandleFunc("POST /v1/account/passkeys/begin", s.authed(true, s.passkeyRegisterBegin))
	mux.HandleFunc("POST /v1/account/passkeys/finish", s.authed(true, s.passkeyRegisterFinish))
	mux.HandleFunc("DELETE /v1/account/identities/{id}", s.authed(true, s.deleteIdentity))
	mux.HandleFunc("GET /v1/account/audit", s.authed(true, s.listAudit))
	mux.HandleFunc("PUT /v1/account/avatar", s.authed(true, s.putAvatar))
	mux.HandleFunc("GET /v1/account/avatar", s.authed(false, s.getAvatar))
	mux.HandleFunc("DELETE /v1/account/avatar", s.authed(true, s.deleteAvatar))

	mux.HandleFunc("GET /v1/devices", s.authed(false, s.listDevices))
	mux.HandleFunc("POST /v1/devices/name", s.authed(false, s.renameOwnDevice))
	mux.HandleFunc("POST /v1/devices/{id}/approve", s.authed(true, s.approveDevice))
	mux.HandleFunc("POST /v1/devices/{id}/deny", s.authed(true, s.denyDevice))
	mux.HandleFunc("POST /v1/devices/{id}/revoke", s.authed(true, s.revokeDevice))

	mux.HandleFunc("GET /v1/hosts", s.authed(true, s.listHosts))
	mux.HandleFunc("DELETE /v1/hosts/{id}", s.authed(true, s.deregisterHost))
	mux.HandleFunc("GET /v1/host-requests", s.authed(true, s.listHostRequests))
	mux.HandleFunc("POST /v1/host-requests/{id}/approve", s.authed(true, s.approveHostRequest))
	mux.HandleFunc("POST /v1/host-requests/{id}/reject", s.authed(true, s.rejectHostRequest))
	mux.HandleFunc("POST /v1/hosts/requests", s.limited(s.createHostRequest))
	mux.HandleFunc("POST /v1/hosts/enroll", s.authed(true, s.enrollHost))
	mux.HandleFunc("GET /v1/hosts/me", s.hostMe)

	mux.HandleFunc("GET /v1/relay/host", s.relay.ServeHost)
	mux.HandleFunc("GET /v1/relay/connect", s.relay.ServeDevice)
	relay.RegisterGuestRoutes(mux, s.relay, s.clientIP) // guest links: /g/<token>
	s.connectRoutes(mux)

	return securityHeaders(httplog.Middleware(s.log, "account")(mux))
}

func securityHeaders(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		h := w.Header()
		h.Set("X-Content-Type-Options", "nosniff")
		h.Set("Referrer-Policy", "no-referrer")
		h.Set("Cache-Control", "no-store")
		h.Set("Strict-Transport-Security", "max-age=31536000")
		next.ServeHTTP(w, r)
	})
}

func (s *Server) healthz(w http.ResponseWriter, r *http.Request) {
	ctx, cancel := context.WithTimeout(r.Context(), 2*time.Second)
	defer cancel()
	if err := s.db.Ping(ctx); err != nil {
		writeErr(w, http.StatusServiceUnavailable, "db_unavailable", "Database unavailable.")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "version": s.cfg.Version, "relay": s.relay.Stats()})
}

// livez is the liveness probe: the process and the relay hub answer. It never touches the
// database, so a slow or restarting database never makes the platform restart the relay
// (which would drop every live socket).
func (s *Server) livez(w http.ResponseWriter, _ *http.Request) {
	st := s.relay.Stats()
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "version": s.cfg.Version, "hosts_online": st.HostsOnline, "devices_online": st.DevicesOnline})
}

// metrics exposes relay counters in the Prometheus text format. Aggregates only: no
// account, host or device identifier.
func (s *Server) metrics(w http.ResponseWriter, _ *http.Request) {
	st := s.relay.Stats()
	w.Header().Set("Content-Type", "text/plain; version=0.0.4")
	w.Header().Set("Cache-Control", "no-store")
	rows := []struct {
		name, kind string
		v          int64
	}{
		{"fondation_relay_hosts_online", "gauge", int64(st.HostsOnline)},
		{"fondation_relay_devices_online", "gauge", int64(st.DevicesOnline)},
		{"fondation_relay_host_connects_total", "counter", st.HostConnects},
		{"fondation_relay_device_connects_total", "counter", st.DeviceConnects},
		{"fondation_relay_host_offline_refused_total", "counter", st.HostOfflineRefuse},
		{"fondation_relay_auth_refused_total", "counter", st.AuthRefused},
		{"fondation_relay_rate_limited_total", "counter", st.RateLimited},
		{"fondation_relay_slow_device_drops_total", "counter", st.SlowDeviceDrops},
		{"fondation_relay_bytes_host_to_device_total", "counter", st.BytesHostToDevice},
		{"fondation_relay_bytes_device_to_host_total", "counter", st.BytesDeviceToHost},
	}
	for _, r := range rows {
		_, _ = fmt.Fprintf(w, "# TYPE %s %s\n%s %d\n", r.name, r.kind, r.name, r.v)
	}
}

// providers tells the apps which sign-in buttons to show.
func (s *Server) providers(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, map[string]bool{
		"email":   true,
		"apple":   len(s.cfg.AppleAudience) > 0,
		"github":  s.cfg.GitHubEnabled(),
		"passkey": s.cfg.WebAuthnRPID != "",
	})
}

// aasa serves the Associated Domains file for passkeys and universal links.
func (s *Server) aasa(w http.ResponseWriter, _ *http.Request) {
	var apps []string
	for _, id := range s.cfg.AppleAppIDs {
		apps = append(apps, id)
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"webcredentials": map[string]any{"apps": apps},
		"applinks": map[string]any{"details": []map[string]any{{
			"appIDs":     apps,
			"components": []map[string]string{{"/": "/auth/*"}},
		}}},
	})
}

// apiError is the JSON error body: {"error": {"code", "message"}}.
type apiError struct {
	Code    string `json:"code"`
	Message string `json:"message"`
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

func writeErr(w http.ResponseWriter, status int, code, msg string) {
	writeJSON(w, status, map[string]apiError{"error": {Code: code, Message: msg}})
}

func (s *Server) internalErr(w http.ResponseWriter, r *http.Request, err error, event string) {
	if errors.Is(err, context.Canceled) {
		zerolog.Ctx(r.Context()).Debug().Err(err).Msg(event)
		return
	}
	zerolog.Ctx(r.Context()).Error().Err(err).Msg(event)
	writeErr(w, http.StatusInternalServerError, "internal", "Try again in a moment.")
}

func readJSON(r *http.Request, v any) error {
	dec := json.NewDecoder(io.LimitReader(r.Body, 256*1024))
	return dec.Decode(v)
}

func (s *Server) clientIP(r *http.Request) string {
	if s.cfg.TrustProxy {
		if xff := r.Header.Get("X-Forwarded-For"); xff != "" {
			return strings.TrimSpace(strings.Split(xff, ",")[0])
		}
	}
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return r.RemoteAddr
	}
	return host
}

func (s *Server) limited(h http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if !s.limitAuthIP.Allow(s.clientIP(r)) {
			writeErr(w, http.StatusTooManyRequests, "rate_limited", "Too many attempts. Try again in a moment.")
			return
		}
		h(w, r)
	}
}

func randomToken(n int) string {
	b := make([]byte, n)
	if _, err := rand.Read(b); err != nil {
		panic(err) // crypto/rand never fails on supported platforms
	}
	return base64.RawURLEncoding.EncodeToString(b)
}

func hashSecret(s string) []byte {
	h := sha256.Sum256([]byte(s))
	return h[:]
}

func b64(b []byte) string { return base64.RawURLEncoding.EncodeToString(b) }

func unb64(s string) ([]byte, error) { return base64.RawURLEncoding.DecodeString(s) }

// updates reserves the address of the fondationd update channel. The signed manifest and the
// artifacts live in a public Blob container (UPDATES_BASE_URL); this route only redirects to
// it, so the daemon can keep one stable URL. Nothing calls it yet.
func (s *Server) updates(w http.ResponseWriter, r *http.Request) {
	channel, file := r.PathValue("channel"), r.PathValue("file")
	if s.cfg.UpdatesBaseURL == "" {
		writeErr(w, http.StatusNotFound, "not_configured", "The update channel is not configured.")
		return
	}
	if !updateName.MatchString(channel) || !updateName.MatchString(file) {
		writeErr(w, http.StatusBadRequest, "bad_request", "Unknown update file.")
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	http.Redirect(w, r, s.cfg.UpdatesBaseURL+"/"+channel+"/"+file, http.StatusFound)
}

var updateName = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$`)
