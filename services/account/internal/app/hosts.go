package app

import (
	"context"
	"errors"
	"net/http"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"fondation-ultra/services/account/internal/certs"
	"fondation-ultra/services/account/internal/relay"
)

// hostRequestTTL is how long a machine waits in "Machines waiting to join".
const hostRequestTTL = time.Hour

type hostKeys struct {
	Name     string `json:"name"`
	OS       string `json:"os"`
	Arch     string `json:"arch"`
	Version  string `json:"version"`
	NoisePub string `json:"noise_pub"`
	SignPub  string `json:"sign_pub"`
	PopSig   string `json:"pop_sig"`
}

func (k hostKeys) parse(purpose string, bound string) (id string, noise, sign []byte, err error) {
	noise, err1 := unb64(k.NoisePub)
	sign, err2 := unb64(k.SignPub)
	pop, err3 := unb64(k.PopSig)
	if err1 != nil || err2 != nil || err3 != nil || len(noise) != 32 || len(sign) != 32 {
		return "", nil, nil, errBadDevice
	}
	id = certs.HostID(sign)
	if err := certs.Verify(sign, certs.ProofOfPossession(purpose, id, hashSecret(bound)), pop); err != nil {
		return "", nil, nil, errBadDevice
	}
	return id, noise, sign, nil
}

// createHostRequest is called by a machine (`fondationd connect --for <email>`). The answer
// never says whether the address has an account.
func (s *Server) createHostRequest(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Address string `json:"address"`
		hostKeys
	}
	if err := readJSON(r, &body); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_request", "Malformed request.")
		return
	}
	email, ok := normalizeEmail(body.Address)
	if !ok {
		writeErr(w, http.StatusBadRequest, "bad_email", "Enter a valid e-mail address.")
		return
	}
	id, noise, sign, err := body.hostKeys.parse("host-request", email)
	if err != nil {
		writeErr(w, http.StatusBadRequest, "bad_host", "This machine's keys could not be verified.")
		return
	}
	ctx := r.Context()
	token := "fht_" + randomToken(32)
	resp := map[string]any{
		"request_id": id,
		"host_token": token,
		"code":       certs.ApprovalCode(sign, noise),
		"code_v2":    certs.ApprovalCodeV2(sign, noise),
		"expires_at": s.now().Add(hostRequestTTL),
		"status":     "pending",
	}
	var accountID string
	err = s.db.QueryRow(ctx, `SELECT account_id::text FROM identities WHERE email = $1 ORDER BY created_at LIMIT 1`, email).Scan(&accountID)
	if errors.Is(err, pgx.ErrNoRows) {
		writeJSON(w, http.StatusAccepted, resp) // nothing stored, nothing revealed
		return
	}
	if err != nil {
		s.internalErr(w, r, err, "host_request_failed")
		return
	}
	tag, err := s.db.Exec(ctx, `INSERT INTO hosts (id, account_id, name, os, arch, version, noise_pub, sign_pub, status, host_token_hash, requested_ip)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8, 'pending', $9, $10)
		ON CONFLICT (id) DO UPDATE SET name = EXCLUDED.name, os = EXCLUDED.os, arch = EXCLUDED.arch, version = EXCLUDED.version,
			host_token_hash = EXCLUDED.host_token_hash, requested_ip = EXCLUDED.requested_ip, status = 'pending', created_at = now()
		WHERE hosts.status IN ('pending', 'rejected') AND hosts.account_id = EXCLUDED.account_id`,
		id, accountID, truncate(strings.TrimSpace(body.Name), 80), truncate(body.OS, 20), truncate(body.Arch, 20), truncate(body.Version, 40),
		noise, sign, hashSecret(token), s.clientIP(r))
	if err != nil {
		s.internalErr(w, r, err, "host_request_failed")
		return
	}
	if tag.RowsAffected() == 0 {
		writeErr(w, http.StatusConflict, "already_registered", "This machine is already on an account. Use its saved credential.")
		return
	}
	s.audit(ctx, s.db, accountID, id, "host_requested", id, s.clientIP(r), nil)
	writeJSON(w, http.StatusAccepted, resp)
}

// enrollHost lets an approved device (the Mac next to its own daemon) add a machine in
// one step: the device signs the host certificate itself.
func (s *Server) enrollHost(w http.ResponseWriter, r *http.Request) {
	p := principalFrom(r.Context())
	var body struct {
		hostKeys
		CertSig string `json:"cert_sig"`
	}
	if err := readJSON(r, &body); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_request", "Malformed request.")
		return
	}
	id, noise, sign, err := body.hostKeys.parse("enroll", p.DeviceID)
	if err != nil {
		writeErr(w, http.StatusBadRequest, "bad_host", "This machine's keys could not be verified.")
		return
	}
	ctx := r.Context()
	approverPub, err := s.loadSignPub(ctx, p.AccountID, p.DeviceID)
	if err != nil {
		writeErr(w, http.StatusForbidden, "not_authorized", "Only an approved device can add a machine.")
		return
	}
	sig, err := unb64(body.CertSig)
	if err != nil || certs.Verify(approverPub, certs.HostCert(id, noise, sign, p.DeviceID), sig) != nil {
		writeErr(w, http.StatusBadRequest, "bad_signature", "The machine certificate does not verify.")
		return
	}
	if !s.hostSpaceFree(w, r, p.AccountID, id) {
		return
	}
	token := "fht_" + randomToken(32)
	tag, err := s.db.Exec(ctx, `INSERT INTO hosts (id, account_id, name, os, arch, version, noise_pub, sign_pub, status, host_token_hash, issuer_device_id, cert_sig, requested_ip, approved_at)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8, 'approved', $9, $10, $11, $12, now())
		ON CONFLICT (id) DO UPDATE SET name = EXCLUDED.name, host_token_hash = EXCLUDED.host_token_hash, status = 'approved',
			issuer_device_id = EXCLUDED.issuer_device_id, cert_sig = EXCLUDED.cert_sig, approved_at = now(), revoked_at = NULL
		WHERE hosts.account_id = EXCLUDED.account_id`,
		id, p.AccountID, truncate(strings.TrimSpace(body.Name), 80), truncate(body.OS, 20), truncate(body.Arch, 20), truncate(body.Version, 40),
		noise, sign, hashSecret(token), p.DeviceID, sig, s.clientIP(r))
	if err != nil {
		s.internalErr(w, r, err, "enroll_host_failed")
		return
	}
	if tag.RowsAffected() == 0 {
		writeErr(w, http.StatusConflict, "already_registered", "This machine belongs to another account.")
		return
	}
	s.audit(ctx, s.db, p.AccountID, p.DeviceID, "host_added", id, s.clientIP(r), map[string]any{"via": "enroll"})
	writeJSON(w, http.StatusOK, map[string]any{"host_id": id, "host_token": token, "account_id": p.AccountID})
}

// hostView is a machine as the apps see it.
type hostView struct {
	ID          string     `json:"id"`
	Name        string     `json:"name"`
	OS          string     `json:"os"`
	Arch        string     `json:"arch"`
	Version     string     `json:"version"`
	NoisePub    string     `json:"noise_pub"`
	SignPub     string     `json:"sign_pub"`
	Issuer      string     `json:"issuer,omitempty"`
	CertSig     string     `json:"cert_sig,omitempty"`
	Code        string     `json:"code"`    // 8 characters, read by apps before CodeV2
	CodeV2      string     `json:"code_v2"` // 13 characters; the apps compute it from the keys
	Online      bool       `json:"online"`
	RequestedIP string     `json:"requested_ip,omitempty"`
	CreatedAt   time.Time  `json:"created_at"`
	ApprovedAt  *time.Time `json:"approved_at,omitempty"`
	LastSeenAt  *time.Time `json:"last_seen_at,omitempty"`
}

func (s *Server) hostsWhere(ctx context.Context, accountID, where string, args ...any) ([]hostView, error) {
	rows, err := s.db.Query(ctx, `SELECT id, name, os, arch, version, noise_pub, sign_pub, coalesce(issuer_device_id, ''), cert_sig, requested_ip, created_at, approved_at, last_seen_at
		FROM hosts WHERE account_id = $1 AND `+where+` ORDER BY created_at`, append([]any{accountID}, args...)...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []hostView{}
	for rows.Next() {
		var h hostView
		var noise, sign, sig []byte
		if err := rows.Scan(&h.ID, &h.Name, &h.OS, &h.Arch, &h.Version, &noise, &sign, &h.Issuer, &sig, &h.RequestedIP, &h.CreatedAt, &h.ApprovedAt, &h.LastSeenAt); err != nil {
			return nil, err
		}
		h.NoisePub, h.SignPub, h.CertSig = b64(noise), b64(sign), b64(sig)
		h.Code, h.CodeV2 = certs.ApprovalCode(sign, noise), certs.ApprovalCodeV2(sign, noise)
		h.Online = s.relay.HostOnline(h.ID)
		out = append(out, h)
	}
	return out, rows.Err()
}

func (s *Server) listHosts(w http.ResponseWriter, r *http.Request) {
	p := principalFrom(r.Context())
	hosts, err := s.hostsWhere(r.Context(), p.AccountID, "status = 'approved'")
	if err != nil {
		s.internalErr(w, r, err, "list_hosts_failed")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"hosts": hosts, "host_limit": s.cfg.HostLimit(), "hosts_used": len(hosts)})
}

func (s *Server) listHostRequests(w http.ResponseWriter, r *http.Request) {
	p := principalFrom(r.Context())
	reqs, err := s.hostsWhere(r.Context(), p.AccountID, "status = 'pending' AND created_at > $2", s.now().Add(-hostRequestTTL))
	if err != nil {
		s.internalErr(w, r, err, "list_host_requests_failed")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"requests": reqs})
}

func (s *Server) approveHostRequest(w http.ResponseWriter, r *http.Request) {
	p := principalFrom(r.Context())
	id := r.PathValue("id")
	var body struct {
		CertSig string `json:"cert_sig"`
	}
	if err := readJSON(r, &body); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_request", "cert_sig is required.")
		return
	}
	ctx := r.Context()
	approverPub, err := s.loadSignPub(ctx, p.AccountID, p.DeviceID)
	if err != nil {
		writeErr(w, http.StatusForbidden, "not_authorized", "Only an approved device can add a machine.")
		return
	}
	var noise, sign []byte
	err = s.db.QueryRow(ctx, `SELECT noise_pub, sign_pub FROM hosts WHERE id = $1 AND account_id = $2 AND status = 'pending' AND created_at > $3`,
		id, p.AccountID, s.now().Add(-hostRequestTTL)).Scan(&noise, &sign)
	if errors.Is(err, pgx.ErrNoRows) {
		writeErr(w, http.StatusNotFound, "not_found", "This request expired or was answered elsewhere.")
		return
	}
	if err != nil {
		s.internalErr(w, r, err, "approve_host_failed")
		return
	}
	sig, err := unb64(body.CertSig)
	if err != nil || certs.Verify(approverPub, certs.HostCert(id, noise, sign, p.DeviceID), sig) != nil {
		writeErr(w, http.StatusBadRequest, "bad_signature", "This request's key does not match. Reject it.")
		return
	}
	if !s.hostSpaceFree(w, r, p.AccountID, id) {
		return
	}
	if _, err := s.db.Exec(ctx, `UPDATE hosts SET status = 'approved', issuer_device_id = $3, cert_sig = $4, approved_at = now() WHERE id = $1 AND account_id = $2 AND status = 'pending'`,
		id, p.AccountID, p.DeviceID, sig); err != nil {
		s.internalErr(w, r, err, "approve_host_failed")
		return
	}
	s.audit(ctx, s.db, p.AccountID, p.DeviceID, "host_added", id, s.clientIP(r), map[string]any{"via": "request"})
	writeJSON(w, http.StatusOK, map[string]any{"approved": true})
}

func (s *Server) rejectHostRequest(w http.ResponseWriter, r *http.Request) {
	p := principalFrom(r.Context())
	tag, err := s.db.Exec(r.Context(), `UPDATE hosts SET status = 'rejected' WHERE id = $1 AND account_id = $2 AND status = 'pending'`, r.PathValue("id"), p.AccountID)
	if err != nil {
		s.internalErr(w, r, err, "reject_host_failed")
		return
	}
	if tag.RowsAffected() == 0 {
		writeErr(w, http.StatusNotFound, "not_found", "This request expired or was answered elsewhere.")
		return
	}
	s.audit(r.Context(), s.db, p.AccountID, p.DeviceID, "host_rejected", r.PathValue("id"), s.clientIP(r), nil)
	writeJSON(w, http.StatusOK, map[string]any{"rejected": true})
}

func (s *Server) deregisterHost(w http.ResponseWriter, r *http.Request) {
	p := principalFrom(r.Context())
	id := r.PathValue("id")
	tag, err := s.db.Exec(r.Context(), `UPDATE hosts SET status = 'revoked', revoked_at = now() WHERE id = $1 AND account_id = $2 AND status = 'approved'`, id, p.AccountID)
	if err != nil {
		s.internalErr(w, r, err, "deregister_host_failed")
		return
	}
	if tag.RowsAffected() == 0 {
		writeErr(w, http.StatusNotFound, "not_found", "Could not deregister the server.")
		return
	}
	s.audit(r.Context(), s.db, p.AccountID, p.DeviceID, "host_deregistered", id, s.clientIP(r), nil)
	s.hostRemoved(r.Context(), id)
	w.WriteHeader(http.StatusNoContent)
}

type hostRow struct {
	ID, AccountID, Status string
	SignPub               []byte
	Issuer                string
	CertSig               []byte
}

func (s *Server) hostByToken(ctx context.Context, token string) (hostRow, error) {
	var h hostRow
	err := s.db.QueryRow(ctx, `SELECT id, account_id::text, status, sign_pub, coalesce(issuer_device_id, ''), cert_sig FROM hosts WHERE host_token_hash = $1`, hashSecret(token)).
		Scan(&h.ID, &h.AccountID, &h.Status, &h.SignPub, &h.Issuer, &h.CertSig)
	return h, err
}

// hostMe is polled by a machine with its host token: status, certificate, account devices.
func (s *Server) hostMe(w http.ResponseWriter, r *http.Request) {
	token, ok := strings.CutPrefix(r.Header.Get("Authorization"), "Host ")
	if !ok || token == "" {
		writeErr(w, http.StatusUnauthorized, "auth_invalid", "Missing host credential.")
		return
	}
	ctx := r.Context()
	h, err := s.hostByToken(ctx, token)
	if errors.Is(err, pgx.ErrNoRows) {
		// Unknown credential: looks like a request still waiting (no account probing).
		writeJSON(w, http.StatusOK, map[string]any{"status": "pending"})
		return
	}
	if err != nil {
		s.internalErr(w, r, err, "host_me_failed")
		return
	}
	_, _ = s.db.Exec(ctx, `UPDATE hosts SET last_seen_at = now() WHERE id = $1`, h.ID)
	out := map[string]any{"status": h.Status, "host_id": h.ID}
	if h.Status == "approved" {
		devs, root, err := s.accountDevices(ctx, h.AccountID, "")
		if err != nil {
			s.internalErr(w, r, err, "host_me_failed")
			return
		}
		out["account_id"] = h.AccountID
		out["issuer"] = h.Issuer
		out["cert_sig"] = b64(h.CertSig)
		out["root_device_id"] = root
		out["devices"] = devs
	}
	writeJSON(w, http.StatusOK, out)
}

// relayAuth implements relay.Authenticator on top of the database.
type relayAuth struct{ s *Server }

var errRelayAuth = errors.New("relay credential refused")

func (a relayAuth) AuthHost(ctx context.Context, token string, nonce, sig []byte) (relay.Principal, error) {
	h, err := a.s.hostByToken(ctx, token)
	if err != nil || h.Status != "approved" {
		return relay.Principal{}, errRelayAuth
	}
	if certs.Verify(h.SignPub, certs.ProofOfPossession("relay-host", h.ID, nonce), sig) != nil {
		return relay.Principal{}, errRelayAuth
	}
	return relay.Principal{AccountID: h.AccountID, ID: h.ID}, nil
}

func (a relayAuth) AuthDevice(ctx context.Context, token string, nonce, sig []byte, hostID string) (relay.Principal, error) {
	c, err := a.s.parseAccess(token)
	if err != nil {
		return relay.Principal{}, errRelayAuth
	}
	var status string
	var pub []byte
	var revoked, used *time.Time
	var family uuid.UUID
	err = a.s.db.QueryRow(ctx, `SELECT d.status, d.sign_pub, s.revoked_at, s.used_at, s.family_id FROM sessions s JOIN devices d ON d.id = s.device_id WHERE s.id = $1 AND s.account_id = $2`,
		c.SessionID, c.Subject).Scan(&status, &pub, &revoked, &used, &family)
	if err != nil || status != "approved" || revoked != nil {
		return relay.Principal{}, errRelayAuth
	}
	if certs.Verify(pub, certs.ProofOfPossession("relay-device", c.DeviceID, nonce), sig) != nil {
		return relay.Principal{}, errRelayAuth
	}
	if used == nil {
		if held, err := a.s.claimSession(ctx, c, family, ""); err != nil || !held {
			return relay.Principal{}, errRelayAuth
		}
	}
	var hostStatus string
	if err := a.s.db.QueryRow(ctx, `SELECT status FROM hosts WHERE id = $1 AND account_id = $2`, hostID, c.Subject).Scan(&hostStatus); err != nil || hostStatus != "approved" {
		return relay.Principal{}, errRelayAuth
	}
	_, _ = a.s.db.Exec(ctx, `UPDATE devices SET last_seen_at = now() WHERE id = $1`, c.DeviceID)
	return relay.Principal{AccountID: c.Subject, ID: c.DeviceID}, nil
}

func (a relayAuth) HostSeen(ctx context.Context, hostID string) {
	_, _ = a.s.db.Exec(ctx, `UPDATE hosts SET last_seen_at = now() WHERE id = $1`, hostID)
}
