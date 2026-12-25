package app

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"strings"
	"time"

	"github.com/golang-jwt/jwt/v5"
	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"fondation-ultra/services/account/internal/logging"
	"fondation-ultra/services/account/internal/logging/httplog"
)

// accessClaims are the claims of a 10-minute access token.
type accessClaims struct {
	DeviceID  string `json:"did"`
	SessionID string `json:"sid"`
	jwt.RegisteredClaims
}

// Session is what a sign-in or a refresh returns to the app.
type Session struct {
	AccessToken    string `json:"access_token"`
	RefreshToken   string `json:"refresh_token"`
	ExpiresIn      int    `json:"expires_in"`
	AccountID      string `json:"account_id"`
	DeviceID       string `json:"device_id"`
	DeviceStatus   string `json:"device_status"`
	ApprovalCode   string `json:"approval_code,omitempty"`
	ApprovalCodeV2 string `json:"approval_code_v2,omitempty"`
}

func (s *Server) signAccess(accountID, deviceID, sessionID string) (string, error) {
	now := s.now()
	claims := accessClaims{
		DeviceID:  deviceID,
		SessionID: sessionID,
		RegisteredClaims: jwt.RegisteredClaims{
			Subject:   accountID,
			Issuer:    s.cfg.PublicURL,
			Audience:  jwt.ClaimStrings{"fondation-account"},
			IssuedAt:  jwt.NewNumericDate(now),
			ExpiresAt: jwt.NewNumericDate(now.Add(s.cfg.AccessTTL)),
		},
	}
	tok := jwt.NewWithClaims(jwt.SigningMethodEdDSA, claims)
	tok.Header["kid"] = s.cfg.TokenKeyID
	return tok.SignedString(s.cfg.TokenKey)
}

func (s *Server) parseAccess(raw string) (*accessClaims, error) {
	var c accessClaims
	_, err := jwt.ParseWithClaims(raw, &c, func(t *jwt.Token) (any, error) {
		if t.Method != jwt.SigningMethodEdDSA {
			return nil, errors.New("unexpected alg")
		}
		return s.cfg.TokenKey.Public(), nil
	}, jwt.WithIssuer(s.cfg.PublicURL), jwt.WithAudience("fondation-account"), jwt.WithTimeFunc(s.now), jwt.WithExpirationRequired())
	if err != nil {
		return nil, err
	}
	return &c, nil
}

// newSession creates a session row and returns fresh tokens. familyID and parentID are the
// family and the session a refresh replaces, uuid.Nil at sign-in.
func (s *Server) newSession(ctx context.Context, tx pgx.Tx, r *http.Request, accountID, deviceID, status string, familyID, parentID uuid.UUID) (Session, error) {
	sid := uuid.New()
	if familyID == uuid.Nil {
		familyID = uuid.New()
	}
	refresh := "frt_" + randomToken(32)
	_, err := tx.Exec(ctx, `INSERT INTO sessions (id, account_id, device_id, family_id, refresh_hash, expires_at, ip, user_agent, parent_id)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9)`,
		sid, accountID, deviceID, familyID, hashSecret(refresh), s.now().Add(s.cfg.RefreshTTL), s.clientIP(r), truncate(r.UserAgent(), 200),
		uuid.NullUUID{UUID: parentID, Valid: parentID != uuid.Nil})
	if err != nil {
		return Session{}, fmt.Errorf("insert session: %w", err)
	}
	access, err := s.signAccess(accountID, deviceID, sid.String())
	if err != nil {
		return Session{}, fmt.Errorf("sign access: %w", err)
	}
	return Session{
		AccessToken:  access,
		RefreshToken: refresh,
		ExpiresIn:    int(s.cfg.AccessTTL.Seconds()),
		AccountID:    accountID,
		DeviceID:     deviceID,
		DeviceStatus: status,
	}, nil
}

func truncate(s string, n int) string {
	if len(s) > n {
		return s[:n]
	}
	return s
}

// revokeFamily closes every session of a family after a theft signal.
func (s *Server) revokeFamily(ctx context.Context, q execer, family uuid.UUID, accountID, deviceID, sessionID, ip string) error {
	if _, err := q.Exec(ctx, `UPDATE sessions SET revoked_at = now() WHERE family_id = $1 AND revoked_at IS NULL`, family); err != nil {
		return fmt.Errorf("revoke family: %w", err)
	}
	s.audit(ctx, q, accountID, deviceID, "refresh_token_reused", sessionID, ip, nil)
	logging.Ctx(ctx).Warn().Str("user_id", accountID).Msg("refresh_token_reused")
	return nil
}

// claimSession records the first request served by a session: from then on its app holds it,
// and the token before it can no longer be exchanged again. False when the session was
// superseded meanwhile: two holders, the family is revoked.
func (s *Server) claimSession(ctx context.Context, c *accessClaims, family uuid.UUID, ip string) (bool, error) {
	tag, err := s.db.Exec(ctx, `UPDATE sessions SET used_at = COALESCE(used_at, now()) WHERE id = $1 AND superseded_at IS NULL`, c.SessionID)
	if err != nil {
		return false, fmt.Errorf("claim session: %w", err)
	}
	if tag.RowsAffected() == 1 {
		return true, nil
	}
	return false, s.revokeFamily(ctx, s.db, family, c.Subject, c.DeviceID, c.SessionID, ip)
}

// refresh rotates a refresh token. The answer can be lost (an app suspended while it waits):
// a rotated token is exchanged again as long as the session it gave never served anything.
// That session is then superseded. Any other reuse, of a rotated token whose session is in
// use or of a superseded session, revokes the whole family.
func (s *Server) refresh(w http.ResponseWriter, r *http.Request) {
	var body struct {
		RefreshToken string `json:"refresh_token"`
	}
	if err := readJSON(r, &body); err != nil || body.RefreshToken == "" {
		writeErr(w, http.StatusBadRequest, "bad_request", "refresh_token is required.")
		return
	}
	ctx := r.Context()
	tx, err := s.db.Begin(ctx)
	if err != nil {
		s.internalErr(w, r, err, "refresh_failed")
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()
	var (
		sid, family                  uuid.UUID
		accountID                    string
		deviceID                     *string
		expires                      time.Time
		rotated, revoked, superseded *time.Time
		devStatus                    *string
	)
	err = tx.QueryRow(ctx, `SELECT s.id, s.family_id, s.account_id::text, s.device_id, s.expires_at, s.rotated_at, s.revoked_at, s.superseded_at, d.status
		FROM sessions s LEFT JOIN devices d ON d.id = s.device_id WHERE s.refresh_hash = $1 FOR UPDATE OF s`, hashSecret(body.RefreshToken)).
		Scan(&sid, &family, &accountID, &deviceID, &expires, &rotated, &revoked, &superseded, &devStatus)
	if errors.Is(err, pgx.ErrNoRows) {
		writeErr(w, http.StatusUnauthorized, "auth_invalid", "Sign in again.")
		return
	}
	if err != nil {
		s.internalErr(w, r, err, "refresh_failed")
		return
	}
	refused := revoked != nil || s.now().After(expires) || devStatus == nil || *devStatus == "revoked" || *devStatus == "denied"
	if revoked == nil && (rotated != nil || superseded != nil) {
		reissue := false
		if !refused && superseded == nil {
			tag, err := tx.Exec(ctx, `UPDATE sessions SET superseded_at = now() WHERE family_id = $1 AND parent_id = $2
				AND used_at IS NULL AND rotated_at IS NULL AND superseded_at IS NULL AND revoked_at IS NULL`, family, sid)
			if err != nil {
				s.internalErr(w, r, err, "refresh_failed")
				return
			}
			reissue = tag.RowsAffected() == 1
		}
		if !reissue {
			// Theft signal: someone presents a token that was already exchanged.
			if err := s.revokeFamily(ctx, tx, family, accountID, deref(deviceID), sid.String(), s.clientIP(r)); err != nil {
				s.internalErr(w, r, err, "refresh_failed")
				return
			}
			if err := tx.Commit(ctx); err != nil {
				s.internalErr(w, r, err, "refresh_failed")
				return
			}
			writeErr(w, http.StatusUnauthorized, "auth_invalid", "Sign in again.")
			return
		}
		logging.Ctx(ctx).Info().Str("user_id", accountID).Msg("refresh_token_reissued")
	}
	if refused {
		writeErr(w, http.StatusUnauthorized, "auth_invalid", "Sign in again.")
		return
	}
	if _, err := tx.Exec(ctx, `UPDATE sessions SET rotated_at = now() WHERE id = $1`, sid); err != nil {
		s.internalErr(w, r, err, "refresh_failed")
		return
	}
	sess, err := s.newSession(ctx, tx, r, accountID, deref(deviceID), *devStatus, family, sid)
	if err != nil {
		s.internalErr(w, r, err, "refresh_failed")
		return
	}
	if err := tx.Commit(ctx); err != nil {
		s.internalErr(w, r, err, "refresh_failed")
		return
	}
	writeJSON(w, http.StatusOK, sess)
}

func deref(p *string) string {
	if p == nil {
		return ""
	}
	return *p
}

// principal is the authenticated caller of an API request.
type principal struct {
	AccountID    string
	DeviceID     string
	SessionID    string
	DeviceStatus string
}

type principalKey struct{}

func principalFrom(ctx context.Context) principal {
	p, _ := ctx.Value(principalKey{}).(principal)
	return p
}

// authed checks the access token, the session and the device on every call, so a
// revocation takes effect at once. approved=true also requires an approved device.
func (s *Server) authed(approved bool, h http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		raw, ok := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
		if !ok || raw == "" {
			writeErr(w, http.StatusUnauthorized, "auth_invalid", "Sign in to continue.")
			return
		}
		c, err := s.parseAccess(raw)
		if err != nil {
			writeErr(w, http.StatusUnauthorized, "auth_invalid", "Sign in to continue.")
			return
		}
		var status string
		var revoked, used *time.Time
		var family uuid.UUID
		err = s.db.QueryRow(r.Context(), `SELECT d.status, s.revoked_at, s.used_at, s.family_id FROM sessions s JOIN devices d ON d.id = s.device_id
			WHERE s.id = $1 AND s.account_id = $2`, c.SessionID, c.Subject).Scan(&status, &revoked, &used, &family)
		if err != nil || revoked != nil || status == "revoked" || status == "denied" {
			writeErr(w, http.StatusUnauthorized, "auth_invalid", "Sign in to continue.")
			return
		}
		if used == nil {
			held, err := s.claimSession(r.Context(), c, family, s.clientIP(r))
			if err != nil {
				s.internalErr(w, r, err, "session_claim_failed")
				return
			}
			if !held {
				writeErr(w, http.StatusUnauthorized, "auth_invalid", "Sign in to continue.")
				return
			}
		}
		if approved && status != "approved" {
			writeErr(w, http.StatusForbidden, "device_pending", "Approve this device from a device already signed in.")
			return
		}
		if !s.limitAccount.Allow(c.Subject) {
			writeErr(w, http.StatusTooManyRequests, "rate_limited", "Too many requests. Try again in a moment.")
			return
		}
		httplog.SetUserID(r.Context(), c.Subject)
		ctx := context.WithValue(r.Context(), principalKey{}, principal{AccountID: c.Subject, DeviceID: c.DeviceID, SessionID: c.SessionID, DeviceStatus: status})
		h(w, r.WithContext(ctx))
	}
}

func (s *Server) logout(w http.ResponseWriter, r *http.Request) {
	p := principalFrom(r.Context())
	if _, err := s.db.Exec(r.Context(), `UPDATE sessions SET revoked_at = now() WHERE id = $1`, p.SessionID); err != nil {
		s.internalErr(w, r, err, "logout_failed")
		return
	}
	// Signed out: this install stops receiving notifications until it signs in again.
	if err := s.clearPushTokens(r.Context(), p.DeviceID); err != nil {
		s.internalErr(w, r, err, "logout_failed")
		return
	}
	s.audit(r.Context(), s.db, p.AccountID, p.DeviceID, "signed_out", p.SessionID, s.clientIP(r), nil)
	w.WriteHeader(http.StatusNoContent)
}
