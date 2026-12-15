package app

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"html/template"
	"math/big"
	"net/http"
	"net/mail"
	"net/url"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"fondation-ultra/services/account/internal/logging"
	mailer "fondation-ultra/services/account/internal/mail"
)

func normalizeEmail(raw string) (string, bool) {
	addr, err := mail.ParseAddress(strings.TrimSpace(raw))
	if err != nil || len(addr.Address) > 254 {
		return "", false
	}
	return strings.ToLower(addr.Address), true
}

func eightDigits() string {
	n, err := rand.Int(rand.Reader, big.NewInt(100_000_000))
	if err != nil {
		panic(err)
	}
	return fmt.Sprintf("%08d", n.Int64())
}

func codeHash(email, code string) string {
	return hex.EncodeToString(hashSecret(email + ":" + code))
}

// emailStart sends a magic link and a code. It always answers 202 so nobody can probe
// which addresses have an account.
func (s *Server) emailStart(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Email string `json:"email"`
	}
	if err := readJSON(r, &body); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_request", "Enter a valid e-mail address.")
		return
	}
	email, ok := normalizeEmail(body.Email)
	if !ok {
		writeErr(w, http.StatusBadRequest, "bad_email", "Enter a valid e-mail address.")
		return
	}
	ip := s.clientIP(r)
	if !s.limitEmailAddr.Allow(email) || !s.limitEmailIP.Allow(ip) {
		writeErr(w, http.StatusTooManyRequests, "rate_limited", "Too many e-mails were sent. Try again later.")
		return
	}
	ctx := r.Context()
	testAddr := s.isTestAddress(email)
	if !testAddr && len(s.cfg.MailAllowlist) > 0 && !contains(s.cfg.MailAllowlist, email) {
		logging.Ctx(ctx).Info().Msg("magic_link_skipped_not_allowlisted")
		writeJSON(w, http.StatusAccepted, map[string]any{"sent": true})
		return
	}
	token := "fml_" + randomToken(32)
	code := eightDigits()
	data, _ := json.Marshal(map[string]string{"code_hash": codeHash(email, code)})
	if _, err := s.db.Exec(ctx, `INSERT INTO auth_challenges (id, kind, secret_hash, email, data, expires_at) VALUES ($1, 'magic_link', $2, $3, $4, $5)`,
		uuid.New(), hashSecret(token), email, data, s.now().Add(s.cfg.MagicTTL)); err != nil {
		s.internalErr(w, r, err, "magic_link_store_failed")
		return
	}
	link := s.cfg.PublicURL + "/auth/email?token=" + url.QueryEscape(token)
	text := "Sign in to Fondation\n\n" +
		"Open this link on the device you are signing in on:\n" + link + "\n\n" +
		"Or enter this code: " + code[:4] + " " + code[4:] + "\n\n" +
		"The link and the code work once and expire in 15 minutes.\n" +
		"If you did not ask to sign in, ignore this e-mail.\n"
	sendCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 20*time.Second)
	defer cancel()
	msg := mailer.Message{To: email, Subject: "Your Fondation sign-in link", Text: text}
	if testAddr {
		s.testMail.Put(msg)
		logging.Ctx(ctx).Info().Msg("magic_link_kept_test_mailbox")
		writeJSON(w, http.StatusAccepted, map[string]any{"sent": true})
		return
	}
	if err := s.mail.Send(sendCtx, msg); err != nil {
		s.internalErr(w, r, err, "magic_link_send_failed")
		return
	}
	logging.Ctx(ctx).Info().Msg("magic_link_sent")
	writeJSON(w, http.StatusAccepted, map[string]any{"sent": true})
}

func contains(list []string, v string) bool {
	for _, x := range list {
		if strings.EqualFold(x, v) {
			return true
		}
	}
	return false
}

var errChallenge = errors.New("invalid or expired code")

// consumeMagic marks the link or code used and returns the e-mail. The credential is the
// string the device signed its proof of possession over.
func (s *Server) consumeMagic(ctx context.Context, token, rawEmail, code string) (email, credential string, err error) {
	tx, err := s.db.Begin(ctx)
	if err != nil {
		return "", "", err
	}
	defer func() { _ = tx.Rollback(ctx) }()
	if token != "" {
		err = tx.QueryRow(ctx, `UPDATE auth_challenges SET used_at = now() WHERE kind = 'magic_link' AND secret_hash = $1 AND used_at IS NULL AND expires_at > now() RETURNING email::text`,
			hashSecret(token)).Scan(&email)
		if errors.Is(err, pgx.ErrNoRows) {
			return "", "", errChallenge
		}
		if err != nil {
			return "", "", err
		}
		return email, token, tx.Commit(ctx)
	}
	email, ok := normalizeEmail(rawEmail)
	code = strings.ReplaceAll(strings.TrimSpace(code), " ", "")
	if !ok || len(code) != 8 {
		return "", "", errChallenge
	}
	var id uuid.UUID
	var data []byte
	var attempts int
	err = tx.QueryRow(ctx, `SELECT id, data, attempts FROM auth_challenges WHERE kind = 'magic_link' AND email = $1 AND used_at IS NULL AND expires_at > now()
		ORDER BY created_at DESC LIMIT 1 FOR UPDATE`, email).Scan(&id, &data, &attempts)
	if errors.Is(err, pgx.ErrNoRows) {
		return "", "", errChallenge
	}
	if err != nil {
		return "", "", err
	}
	var d struct {
		CodeHash string `json:"code_hash"`
	}
	_ = json.Unmarshal(data, &d)
	if attempts >= 5 || subtle.ConstantTimeCompare([]byte(d.CodeHash), []byte(codeHash(email, code))) != 1 {
		// Count the failed attempt; after five the code is burnt.
		if _, err := tx.Exec(ctx, `UPDATE auth_challenges SET attempts = attempts + 1, used_at = CASE WHEN attempts + 1 >= 5 THEN now() ELSE NULL END WHERE id = $1`, id); err != nil {
			return "", "", err
		}
		if err := tx.Commit(ctx); err != nil {
			return "", "", err
		}
		return "", "", errChallenge
	}
	if _, err := tx.Exec(ctx, `UPDATE auth_challenges SET used_at = now() WHERE id = $1`, id); err != nil {
		return "", "", err
	}
	return email, email + ":" + code, tx.Commit(ctx)
}

type emailVerifyBody struct {
	Token  string      `json:"token"`
	Email  string      `json:"email"`
	Code   string      `json:"code"`
	Device DeviceInput `json:"device"`
}

func (s *Server) emailVerify(w http.ResponseWriter, r *http.Request) {
	var body emailVerifyBody
	if err := readJSON(r, &body); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_request", "Malformed request.")
		return
	}
	credential := body.Token
	if credential == "" {
		if e, ok := normalizeEmail(body.Email); ok {
			credential = e + ":" + strings.ReplaceAll(strings.TrimSpace(body.Code), " ", "")
		}
	}
	dev, err := parseDevice(body.Device, credential)
	if err != nil {
		s.signInError(w, r, err)
		return
	}
	email, _, err := s.consumeMagic(r.Context(), body.Token, body.Email, body.Code)
	if errors.Is(err, errChallenge) {
		writeErr(w, http.StatusUnauthorized, "code_invalid", "This link or code is invalid or expired. Ask for a new one.")
		return
	}
	if err != nil {
		s.internalErr(w, r, err, "magic_link_verify_failed")
		return
	}
	sess, err := s.completeSignIn(r.Context(), r, identityInput{Provider: "email", Subject: email, Email: email, Label: email}, dev)
	if err != nil {
		s.signInError(w, r, err)
		return
	}
	writeJSON(w, http.StatusOK, sess)
}

var landing = template.Must(template.New("l").Parse(`<!doctype html><html><head><meta name="viewport" content="width=device-width">
<title>Fondation</title><link rel="icon" href="/favicon.svg" type="image/svg+xml"><link rel="apple-touch-icon" href="/apple-touch-icon.png"></head><body style="font-family:-apple-system,system-ui;margin:48px auto;max-width:420px;text-align:center">
<h2>Sign in to Fondation</h2><p>Open this link on the device where Fondation is installed.</p>
<p><a href="{{.}}" style="display:inline-block;padding:12px 20px;background:#111;color:#fff;border-radius:10px;text-decoration:none">Open Fondation</a></p>
</body></html>`))

// emailLanding is the universal-link target. When the app is installed iOS opens it
// directly; otherwise this page offers the custom-scheme link.
func (s *Server) emailLanding(w http.ResponseWriter, r *http.Request) {
	token := r.URL.Query().Get("token")
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'; img-src 'self'")
	_ = landing.Execute(w, template.URL(s.cfg.AppScheme+"://auth/email?token="+url.QueryEscape(token)))
}

// linkEmail adds a verified e-mail to the signed-in account.
func (s *Server) linkEmail(w http.ResponseWriter, r *http.Request) {
	var body emailVerifyBody
	if err := readJSON(r, &body); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_request", "Malformed request.")
		return
	}
	email, _, err := s.consumeMagic(r.Context(), body.Token, body.Email, body.Code)
	if errors.Is(err, errChallenge) {
		writeErr(w, http.StatusUnauthorized, "code_invalid", "This link or code is invalid or expired. Ask for a new one.")
		return
	}
	if err != nil {
		s.internalErr(w, r, err, "link_email_failed")
		return
	}
	s.linkIdentity(w, r, identityInput{Provider: "email", Subject: email, Email: email, Label: email})
}

// linkIdentity attaches a verified identity to the caller's account.
func (s *Server) linkIdentity(w http.ResponseWriter, r *http.Request, id identityInput) {
	p := principalFrom(r.Context())
	var email any
	if id.Email != "" {
		email = id.Email
	}
	var owner string
	// Linking again keeps the row. When it has no address yet (Apple sends it only on the first
	// authorization of some flows), the one proven now fills it, but only for the same account.
	err := s.db.QueryRow(r.Context(), `INSERT INTO identities (id, account_id, provider, subject, email, label) VALUES ($1, $2, $3, $4, $5, $6)
		ON CONFLICT (provider, subject) DO UPDATE SET
			email = CASE WHEN identities.account_id = EXCLUDED.account_id THEN coalesce(identities.email, EXCLUDED.email) ELSE identities.email END,
			label = CASE WHEN identities.account_id = EXCLUDED.account_id AND identities.email IS NULL AND EXCLUDED.email IS NOT NULL THEN EXCLUDED.label ELSE identities.label END
		RETURNING account_id::text`,
		uuid.New(), p.AccountID, id.Provider, id.Subject, email, truncate(id.Label, 120)).Scan(&owner)
	if err != nil {
		s.internalErr(w, r, err, "link_identity_failed")
		return
	}
	if owner != p.AccountID {
		writeErr(w, http.StatusConflict, "identity_taken", "This sign-in method belongs to another account.")
		return
	}
	s.audit(r.Context(), s.db, p.AccountID, p.DeviceID, "identity_linked", id.Provider, s.clientIP(r), nil)
	writeJSON(w, http.StatusOK, map[string]any{"linked": true, "provider": id.Provider})
}
