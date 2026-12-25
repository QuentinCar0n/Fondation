package app

import (
	"net/http"
	"strings"
	"time"

	"fondation-ultra/services/account/internal/certs"
)

type identityView struct {
	ID         string     `json:"id"`
	Provider   string     `json:"provider"`
	Label      string     `json:"label"`
	Email      string     `json:"email,omitempty"`
	CreatedAt  time.Time  `json:"created_at"`
	LastUsedAt *time.Time `json:"last_used_at,omitempty"`
}

func (s *Server) getAccount(w http.ResponseWriter, r *http.Request) {
	p := principalFrom(r.Context())
	ctx := r.Context()
	var name, plan string
	var email, root *string
	if err := s.db.QueryRow(ctx, `SELECT display_name, email::text, root_device_id, plan FROM accounts WHERE id = $1`, p.AccountID).Scan(&name, &email, &root, &plan); err != nil {
		s.internalErr(w, r, err, "get_account_failed")
		return
	}
	rows, err := s.db.Query(ctx, `SELECT id::text, provider, label, coalesce(email::text, ''), created_at, last_used_at FROM identities WHERE account_id = $1 ORDER BY created_at`, p.AccountID)
	if err != nil {
		s.internalErr(w, r, err, "get_account_failed")
		return
	}
	defer rows.Close()
	ids := []identityView{}
	for rows.Next() {
		var v identityView
		if err := rows.Scan(&v.ID, &v.Provider, &v.Label, &v.Email, &v.CreatedAt, &v.LastUsedAt); err != nil {
			s.internalErr(w, r, err, "get_account_failed")
			return
		}
		ids = append(ids, v)
	}
	var rootFpr string
	if root != nil {
		var pub []byte
		if err := s.db.QueryRow(ctx, `SELECT sign_pub FROM devices WHERE id = $1`, *root).Scan(&pub); err == nil {
			rootFpr = certs.RootFingerprint(pub)
		}
	}
	var noise, sign []byte
	_ = s.db.QueryRow(ctx, `SELECT noise_pub, sign_pub FROM devices WHERE id = $1`, p.DeviceID).Scan(&noise, &sign)
	writeJSON(w, http.StatusOK, map[string]any{
		"id":               p.AccountID,
		"display_name":     name,
		"email":            deref(email),
		"root_device_id":   deref(root),
		"root_fingerprint": rootFpr,
		"identities":       ids,
		"plan":             plan,
		"avatar":           s.loadAvatarView(ctx, p.AccountID),
		"device": map[string]string{
			"id":               p.DeviceID,
			"status":           p.DeviceStatus,
			"approval_code":    certs.ApprovalCode(sign, noise),
			"approval_code_v2": certs.ApprovalCodeV2(sign, noise),
		},
	})
}

func (s *Server) patchAccount(w http.ResponseWriter, r *http.Request) {
	p := principalFrom(r.Context())
	var body struct {
		DisplayName string `json:"display_name"`
	}
	if err := readJSON(r, &body); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_request", "display_name is required.")
		return
	}
	if _, err := s.db.Exec(r.Context(), `UPDATE accounts SET display_name = $2 WHERE id = $1`, p.AccountID, truncate(strings.TrimSpace(body.DisplayName), 80)); err != nil {
		s.internalErr(w, r, err, "patch_account_failed")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) deleteIdentity(w http.ResponseWriter, r *http.Request) {
	p := principalFrom(r.Context())
	ctx := r.Context()
	tx, err := s.db.Begin(ctx)
	if err != nil {
		s.internalErr(w, r, err, "delete_identity_failed")
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()
	var n int
	if err := tx.QueryRow(ctx, `SELECT count(*) FROM identities WHERE account_id = $1`, p.AccountID).Scan(&n); err != nil {
		s.internalErr(w, r, err, "delete_identity_failed")
		return
	}
	if n <= 1 {
		writeErr(w, http.StatusConflict, "last_identity", "Keep at least one way to sign in.")
		return
	}
	var provider, subject string
	err = tx.QueryRow(ctx, `DELETE FROM identities WHERE id = $1 AND account_id = $2 RETURNING provider, subject`, r.PathValue("id"), p.AccountID).Scan(&provider, &subject)
	if err != nil {
		writeErr(w, http.StatusNotFound, "not_found", "This sign-in method is already removed.")
		return
	}
	if provider == "passkey" {
		if raw, err := unb64(subject); err == nil {
			_, _ = tx.Exec(ctx, `DELETE FROM passkey_credentials WHERE credential_id = $1 AND account_id = $2`, raw, p.AccountID)
		}
	}
	s.audit(ctx, tx, p.AccountID, p.DeviceID, "identity_removed", provider, s.clientIP(r), nil)
	if err := tx.Commit(ctx); err != nil {
		s.internalErr(w, r, err, "delete_identity_failed")
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (s *Server) listAudit(w http.ResponseWriter, r *http.Request) {
	p := principalFrom(r.Context())
	rows, err := s.db.Query(r.Context(), `SELECT action, actor, target, created_at FROM audit_log WHERE account_id = $1 ORDER BY created_at DESC LIMIT 100`, p.AccountID)
	if err != nil {
		s.internalErr(w, r, err, "list_audit_failed")
		return
	}
	defer rows.Close()
	type row struct {
		Action    string    `json:"action"`
		Actor     string    `json:"actor"`
		Target    string    `json:"target"`
		CreatedAt time.Time `json:"created_at"`
	}
	out := []row{}
	for rows.Next() {
		var x row
		if err := rows.Scan(&x.Action, &x.Actor, &x.Target, &x.CreatedAt); err != nil {
			s.internalErr(w, r, err, "list_audit_failed")
			return
		}
		out = append(out, x)
	}
	writeJSON(w, http.StatusOK, map[string]any{"events": out})
}
