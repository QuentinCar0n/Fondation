package app

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"

	"fondation-ultra/services/account/internal/certs"
	"fondation-ultra/services/account/internal/logging"
)

// execer is satisfied by the pool and by a transaction.
type execer interface {
	Exec(ctx context.Context, sql string, args ...any) (pgconn.CommandTag, error)
}

// audit writes one audit row. A failed audit write is logged, never fatal for the caller.
func (s *Server) audit(ctx context.Context, db execer, accountID, actor, action, target, ip string, meta map[string]any) {
	if meta == nil {
		meta = map[string]any{}
	}
	m, _ := json.Marshal(meta)
	var acc any
	if accountID != "" {
		acc = accountID
	}
	if _, err := db.Exec(ctx, `INSERT INTO audit_log (account_id, actor, action, target, ip, meta) VALUES ($1, $2, $3, $4, $5, $6)`,
		acc, actor, action, target, ip, m); err != nil {
		logging.Ctx(ctx).Error().Err(err).Str("action", action).Msg("audit_write_failed")
	}
}

// DeviceInput is the device part of every sign-in request.
type DeviceInput struct {
	Name        string `json:"name"`
	Platform    string `json:"platform"`
	NoisePub    string `json:"noise_pub"`
	SignPub     string `json:"sign_pub"`
	PopSig      string `json:"pop_sig"`       // signs certs.ProofOfPossession("signin", id, sha256(credential))
	RootCertSig string `json:"root_cert_sig"` // self-signed certificate, used when the account has no device yet
}

type parsedDevice struct {
	ID          string
	Name        string
	Platform    string
	NoisePub    []byte
	SignPub     []byte
	RootCertSig []byte
}

var errBadDevice = errors.New("bad device keys or proof")

// parseDevice checks the keys and the proof of possession bound to this sign-in.
func parseDevice(d DeviceInput, credential string) (parsedDevice, error) {
	noise, err1 := unb64(d.NoisePub)
	sign, err2 := unb64(d.SignPub)
	pop, err3 := unb64(d.PopSig)
	if err1 != nil || err2 != nil || err3 != nil || len(noise) != 32 || len(sign) != 32 {
		return parsedDevice{}, errBadDevice
	}
	id := certs.DeviceID(sign)
	if err := certs.Verify(sign, certs.ProofOfPossession("signin", id, hashSecret(credential)), pop); err != nil {
		return parsedDevice{}, errBadDevice
	}
	root, _ := unb64(d.RootCertSig)
	name := strings.TrimSpace(d.Name)
	if name == "" {
		name = "Unknown device"
	}
	return parsedDevice{ID: id, Name: truncate(name, 80), Platform: truncate(d.Platform, 20), NoisePub: noise, SignPub: sign, RootCertSig: root}, nil
}

// identityInput is what a verified sign-in method yields.
type identityInput struct {
	Provider string
	Subject  string
	Email    string
	Label    string
	Name     string
}

var errIdentityTaken = errors.New("identity linked to another account")

// completeSignIn finds or creates the account of a verified identity, registers the
// device, and opens a session. The first device of a new account becomes its root.
func (s *Server) completeSignIn(ctx context.Context, r *http.Request, id identityInput, dev parsedDevice) (Session, error) {
	tx, err := s.db.Begin(ctx)
	if err != nil {
		return Session{}, err
	}
	defer func() { _ = tx.Rollback(ctx) }()

	var accountID string
	var known any
	if id.Email != "" {
		known = id.Email
	}
	// A sign-in that proves an address fills an identity stored without one; it never replaces one.
	err = tx.QueryRow(ctx, `UPDATE identities SET last_used_at = now(),
			label = CASE WHEN email IS NULL AND $3::citext IS NOT NULL THEN $4 ELSE label END,
			email = coalesce(email, $3::citext)
		WHERE provider = $1 AND subject = $2 RETURNING account_id::text`,
		id.Provider, id.Subject, known, truncate(id.Label, 120)).Scan(&accountID)
	created := false
	if errors.Is(err, pgx.ErrNoRows) {
		accountID = uuid.NewString()
		var email any
		if id.Email != "" {
			email = id.Email
		}
		if _, err := tx.Exec(ctx, `INSERT INTO accounts (id, display_name, email) VALUES ($1, $2, $3)`, accountID, truncate(id.Name, 80), email); err != nil {
			return Session{}, fmt.Errorf("insert account: %w", err)
		}
		if _, err := tx.Exec(ctx, `INSERT INTO identities (id, account_id, provider, subject, email, label, last_used_at) VALUES ($1, $2, $3, $4, $5, $6, now())`,
			uuid.New(), accountID, id.Provider, id.Subject, email, truncate(id.Label, 120)); err != nil {
			return Session{}, fmt.Errorf("insert identity: %w", err)
		}
		created = true
	} else if err != nil {
		return Session{}, fmt.Errorf("find identity: %w", err)
	}

	status, err := s.registerDevice(ctx, tx, accountID, dev)
	if err != nil {
		return Session{}, err
	}
	sess, err := s.newSession(ctx, tx, r, accountID, dev.ID, status, uuid.Nil, uuid.Nil)
	if err != nil {
		return Session{}, err
	}
	if status == "pending" {
		sess.ApprovalCode = certs.ApprovalCode(dev.SignPub, dev.NoisePub)
		sess.ApprovalCodeV2 = certs.ApprovalCodeV2(dev.SignPub, dev.NoisePub)
	}
	action := "signed_in"
	if created {
		action = "account_created"
	}
	s.audit(ctx, tx, accountID, dev.ID, action, id.Provider, s.clientIP(r), map[string]any{"device_status": status})
	if err := tx.Commit(ctx); err != nil {
		return Session{}, err
	}
	return sess, nil
}

// registerDevice inserts the device or refreshes it. It returns the device status.
func (s *Server) registerDevice(ctx context.Context, tx pgx.Tx, accountID string, dev parsedDevice) (string, error) {
	var owner, status string
	err := tx.QueryRow(ctx, `SELECT account_id::text, status FROM devices WHERE id = $1`, dev.ID).Scan(&owner, &status)
	if err == nil {
		if owner != accountID {
			return "", errIdentityTaken
		}
		if status == "revoked" || status == "denied" {
			return "", errDeviceRevoked
		}
		_, err = tx.Exec(ctx, `UPDATE devices SET name = $2, last_seen_at = now() WHERE id = $1`, dev.ID, dev.Name)
		return status, err
	}
	if !errors.Is(err, pgx.ErrNoRows) {
		return "", fmt.Errorf("find device: %w", err)
	}
	var root *string
	if err := tx.QueryRow(ctx, `SELECT root_device_id FROM accounts WHERE id = $1 FOR UPDATE`, accountID).Scan(&root); err != nil {
		return "", fmt.Errorf("lock account: %w", err)
	}
	if root == nil {
		// First device: it must present a valid self-signed certificate.
		if err := certs.Verify(dev.SignPub, certs.DeviceCert(dev.ID, dev.NoisePub, dev.SignPub, dev.ID), dev.RootCertSig); err != nil {
			return "", errBadDevice
		}
		if _, err := tx.Exec(ctx, `INSERT INTO devices (id, account_id, name, platform, noise_pub, sign_pub, status, issuer_device_id, cert_sig, approved_at, last_seen_at)
			VALUES ($1, $2, $3, $4, $5, $6, 'approved', $1, $7, now(), now())`, dev.ID, accountID, dev.Name, dev.Platform, dev.NoisePub, dev.SignPub, dev.RootCertSig); err != nil {
			return "", fmt.Errorf("insert root device: %w", err)
		}
		if _, err := tx.Exec(ctx, `UPDATE accounts SET root_device_id = $2 WHERE id = $1`, accountID, dev.ID); err != nil {
			return "", fmt.Errorf("set root: %w", err)
		}
		return "approved", nil
	}
	if _, err := tx.Exec(ctx, `INSERT INTO devices (id, account_id, name, platform, noise_pub, sign_pub, status, last_seen_at)
		VALUES ($1, $2, $3, $4, $5, $6, 'pending', now())`, dev.ID, accountID, dev.Name, dev.Platform, dev.NoisePub, dev.SignPub); err != nil {
		return "", fmt.Errorf("insert device: %w", err)
	}
	return "pending", nil
}

var errDeviceRevoked = errors.New("device revoked")

// signInError maps sign-in failures to responses.
func (s *Server) signInError(w http.ResponseWriter, r *http.Request, err error) {
	switch {
	case errors.Is(err, errBadDevice):
		writeErr(w, http.StatusBadRequest, "bad_device", "This device's keys could not be verified.")
	case errors.Is(err, errIdentityTaken):
		writeErr(w, http.StatusConflict, "identity_taken", "This sign-in method or device belongs to another account.")
	case errors.Is(err, errDeviceRevoked):
		writeErr(w, http.StatusForbidden, "device_revoked", "This device was removed from the account. Reinstall the app to sign in again.")
	default:
		s.internalErr(w, r, err, "sign_in_failed")
	}
}

// DeviceView is a device as the apps and hosts see it.
type DeviceView struct {
	ID             string     `json:"id"`
	Name           string     `json:"name"`
	Platform       string     `json:"platform"`
	NoisePub       string     `json:"noise_pub"`
	SignPub        string     `json:"sign_pub"`
	Status         string     `json:"status"`
	Issuer         string     `json:"issuer,omitempty"`
	CertSig        string     `json:"cert_sig,omitempty"`
	ApprovalCode   string     `json:"approval_code"`    // 8 characters, read by apps before ApprovalCodeV2
	ApprovalCodeV2 string     `json:"approval_code_v2"` // 13 characters; the apps compute it from the keys
	CreatedAt      time.Time  `json:"created_at"`
	ApprovedAt     *time.Time `json:"approved_at,omitempty"`
	RevokedAt      *time.Time `json:"revoked_at,omitempty"`
	LastSeenAt     *time.Time `json:"last_seen_at,omitempty"`
	IsCurrent      bool       `json:"is_current"`
}

func (s *Server) accountDevices(ctx context.Context, accountID, current string) ([]DeviceView, string, error) {
	var root *string
	if err := s.db.QueryRow(ctx, `SELECT root_device_id FROM accounts WHERE id = $1`, accountID).Scan(&root); err != nil {
		return nil, "", err
	}
	rows, err := s.db.Query(ctx, `SELECT id, name, platform, noise_pub, sign_pub, status, issuer_device_id, cert_sig, created_at, approved_at, revoked_at, last_seen_at
		FROM devices WHERE account_id = $1 ORDER BY created_at`, accountID)
	if err != nil {
		return nil, "", err
	}
	defer rows.Close()
	var out []DeviceView
	for rows.Next() {
		var d DeviceView
		var noise, sign, sig []byte
		var issuer *string
		if err := rows.Scan(&d.ID, &d.Name, &d.Platform, &noise, &sign, &d.Status, &issuer, &sig, &d.CreatedAt, &d.ApprovedAt, &d.RevokedAt, &d.LastSeenAt); err != nil {
			return nil, "", err
		}
		d.NoisePub, d.SignPub, d.Issuer, d.CertSig = b64(noise), b64(sign), deref(issuer), b64(sig)
		d.ApprovalCode, d.ApprovalCodeV2 = certs.ApprovalCode(sign, noise), certs.ApprovalCodeV2(sign, noise)
		d.IsCurrent = d.ID == current
		out = append(out, d)
	}
	return out, deref(root), rows.Err()
}

func (s *Server) listDevices(w http.ResponseWriter, r *http.Request) {
	p := principalFrom(r.Context())
	devs, root, err := s.accountDevices(r.Context(), p.AccountID, p.DeviceID)
	if err != nil {
		s.internalErr(w, r, err, "list_devices_failed")
		return
	}
	if p.DeviceStatus != "approved" {
		// A pending device sees only itself until it is approved.
		var mine []DeviceView
		for _, d := range devs {
			if d.ID == p.DeviceID {
				mine = append(mine, d)
			}
		}
		devs = mine
	}
	writeJSON(w, http.StatusOK, map[string]any{"devices": devs, "root_device_id": root})
}

// loadSignPub returns an approved device's signing key within the account.
func (s *Server) loadSignPub(ctx context.Context, accountID, deviceID string) ([]byte, error) {
	var pub []byte
	err := s.db.QueryRow(ctx, `SELECT sign_pub FROM devices WHERE id = $1 AND account_id = $2 AND status = 'approved'`, deviceID, accountID).Scan(&pub)
	return pub, err
}

func (s *Server) approveDevice(w http.ResponseWriter, r *http.Request) {
	p := principalFrom(r.Context())
	target := r.PathValue("id")
	var body struct {
		CertSig string `json:"cert_sig"`
	}
	if err := readJSON(r, &body); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_request", "cert_sig is required.")
		return
	}
	sig, err := unb64(body.CertSig)
	if err != nil {
		writeErr(w, http.StatusBadRequest, "bad_request", "cert_sig is not base64url.")
		return
	}
	ctx := r.Context()
	approverPub, err := s.loadSignPub(ctx, p.AccountID, p.DeviceID)
	if err != nil {
		writeErr(w, http.StatusForbidden, "not_authorized", "Only an approved device can approve another one.")
		return
	}
	var noise, sign []byte
	var status string
	err = s.db.QueryRow(ctx, `SELECT noise_pub, sign_pub, status FROM devices WHERE id = $1 AND account_id = $2`, target, p.AccountID).Scan(&noise, &sign, &status)
	if errors.Is(err, pgx.ErrNoRows) {
		writeErr(w, http.StatusNotFound, "not_found", "Request no longer waiting.")
		return
	}
	if err != nil {
		s.internalErr(w, r, err, "approve_device_failed")
		return
	}
	if status != "pending" {
		writeErr(w, http.StatusConflict, "not_pending", "Request no longer waiting.")
		return
	}
	if err := certs.Verify(approverPub, certs.DeviceCert(target, noise, sign, p.DeviceID), sig); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_signature", "The approval signature does not match this device's keys.")
		return
	}
	tag, err := s.db.Exec(ctx, `UPDATE devices SET status = 'approved', issuer_device_id = $3, cert_sig = $4, approved_at = now()
		WHERE id = $1 AND account_id = $2 AND status = 'pending'`, target, p.AccountID, p.DeviceID, sig)
	if err != nil {
		s.internalErr(w, r, err, "approve_device_failed")
		return
	}
	if tag.RowsAffected() == 0 {
		writeErr(w, http.StatusConflict, "not_pending", "Request no longer waiting.")
		return
	}
	s.audit(ctx, s.db, p.AccountID, p.DeviceID, "device_approved", target, s.clientIP(r), nil)
	s.relay.NotifyAccountHosts(p.AccountID, map[string]string{"type": "devices_changed"})
	writeJSON(w, http.StatusOK, map[string]any{"approved": true})
}

func (s *Server) denyDevice(w http.ResponseWriter, r *http.Request) {
	p := principalFrom(r.Context())
	target := r.PathValue("id")
	tag, err := s.db.Exec(r.Context(), `UPDATE devices SET status = 'denied', revoked_at = now(), revoked_by = $3 WHERE id = $1 AND account_id = $2 AND status = 'pending'`,
		target, p.AccountID, p.DeviceID)
	if err != nil {
		s.internalErr(w, r, err, "deny_device_failed")
		return
	}
	if tag.RowsAffected() == 0 {
		writeErr(w, http.StatusConflict, "not_pending", "Request no longer waiting.")
		return
	}
	_, _ = s.db.Exec(r.Context(), `UPDATE sessions SET revoked_at = now() WHERE device_id = $1 AND revoked_at IS NULL`, target)
	s.audit(r.Context(), s.db, p.AccountID, p.DeviceID, "device_denied", target, s.clientIP(r), nil)
	s.relay.DisconnectDevice(target)
	writeJSON(w, http.StatusOK, map[string]any{"denied": true})
}

func (s *Server) revokeDevice(w http.ResponseWriter, r *http.Request) {
	p := principalFrom(r.Context())
	target := r.PathValue("id")
	var body struct {
		RevocationSig string `json:"revocation_sig"`
		At            int64  `json:"at"`
	}
	if err := readJSON(r, &body); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_request", "revocation_sig and at are required.")
		return
	}
	sig, err := unb64(body.RevocationSig)
	if err != nil || abs(s.now().Unix()-body.At) > 300 {
		writeErr(w, http.StatusBadRequest, "bad_request", "The revocation is malformed or too old.")
		return
	}
	ctx := r.Context()
	pub, err := s.loadSignPub(ctx, p.AccountID, p.DeviceID)
	if err != nil {
		writeErr(w, http.StatusForbidden, "not_authorized", "Only an approved device can revoke another one.")
		return
	}
	if err := certs.Verify(pub, certs.Revocation(target, p.DeviceID, body.At), sig); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_signature", "The revocation signature does not verify.")
		return
	}
	tag, err := s.db.Exec(ctx, `UPDATE devices SET status = 'revoked', revoked_at = now(), revoked_by = $3, revocation_sig = $4
		WHERE id = $1 AND account_id = $2 AND status IN ('approved', 'pending')`, target, p.AccountID, p.DeviceID, sig)
	if err != nil {
		s.internalErr(w, r, err, "revoke_device_failed")
		return
	}
	if tag.RowsAffected() == 0 {
		writeErr(w, http.StatusNotFound, "not_found", "This device is already removed.")
		return
	}
	_, _ = s.db.Exec(ctx, `UPDATE sessions SET revoked_at = now() WHERE device_id = $1 AND revoked_at IS NULL`, target)
	// A removed phone gets no more notifications.
	_ = s.clearPushTokens(ctx, target)
	s.audit(ctx, s.db, p.AccountID, p.DeviceID, "device_revoked", target, s.clientIP(r), nil)
	s.relay.DisconnectDevice(target)
	writeJSON(w, http.StatusOK, map[string]any{"revoked": true})
}

func abs(v int64) int64 {
	if v < 0 {
		return -v
	}
	return v
}

// renameOwnDevice sets the name of the calling device (`POST /v1/devices/name`): the apps send
// the name they show for themselves, so a device first registered under a generic name (an iPad
// that called itself "iPhone") is listed correctly on the account and on the Mac without signing
// in again. A pending device may rename itself too: its name is what the approver reads.
func (s *Server) renameOwnDevice(w http.ResponseWriter, r *http.Request) {
	p := principalFrom(r.Context())
	var body struct {
		Name string `json:"name"`
	}
	name := ""
	if err := readJSON(r, &body); err == nil {
		name = truncate(strings.TrimSpace(body.Name), 80)
	}
	if name == "" {
		writeErr(w, http.StatusBadRequest, "bad_request", "A device name is required.")
		return
	}
	if _, err := s.db.Exec(r.Context(), `UPDATE devices SET name = $3 WHERE id = $1 AND account_id = $2`,
		p.DeviceID, p.AccountID, name); err != nil {
		s.internalErr(w, r, err, "device_rename_failed")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"name": name})
}
