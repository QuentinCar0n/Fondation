package app

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"time"

	"github.com/go-webauthn/webauthn/protocol"
	"github.com/go-webauthn/webauthn/webauthn"
	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
)

type waUser struct {
	id    []byte
	name  string
	creds []webauthn.Credential
}

func (u waUser) WebAuthnID() []byte                         { return u.id }
func (u waUser) WebAuthnName() string                       { return u.name }
func (u waUser) WebAuthnDisplayName() string                { return u.name }
func (u waUser) WebAuthnCredentials() []webauthn.Credential { return u.creds }

func (s *Server) loadWAUser(ctx context.Context, accountID string) (waUser, error) {
	aid, err := uuid.Parse(accountID)
	if err != nil {
		return waUser{}, err
	}
	var name string
	var email *string
	if err := s.db.QueryRow(ctx, `SELECT display_name, email::text FROM accounts WHERE id = $1`, accountID).Scan(&name, &email); err != nil {
		return waUser{}, err
	}
	u := waUser{id: aid[:], name: firstNonEmpty(deref(email), name, "Fondation account")}
	rows, err := s.db.Query(ctx, `SELECT credential FROM passkey_credentials WHERE account_id = $1`, accountID)
	if err != nil {
		return waUser{}, err
	}
	defer rows.Close()
	for rows.Next() {
		var raw []byte
		if err := rows.Scan(&raw); err != nil {
			return waUser{}, err
		}
		var c webauthn.Credential
		if json.Unmarshal(raw, &c) == nil {
			u.creds = append(u.creds, c)
		}
	}
	return u, rows.Err()
}

func (s *Server) storeWASession(ctx context.Context, accountID string, sd *webauthn.SessionData) (string, error) {
	id := "fwa_" + randomToken(24)
	data, _ := json.Marshal(sd)
	var acc any
	if accountID != "" {
		acc = accountID
	}
	_, err := s.db.Exec(ctx, `INSERT INTO auth_challenges (id, kind, secret_hash, account_id, data, expires_at) VALUES ($1, 'webauthn', $2, $3, $4, $5)`,
		uuid.New(), hashSecret(id), acc, data, s.now().Add(5*time.Minute))
	return id, err
}

func (s *Server) takeWASession(ctx context.Context, id, accountID string) (webauthn.SessionData, error) {
	var raw []byte
	var acc *string
	err := s.db.QueryRow(ctx, `UPDATE auth_challenges SET used_at = now() WHERE kind = 'webauthn' AND secret_hash = $1 AND used_at IS NULL AND expires_at > now()
		RETURNING data, account_id::text`, hashSecret(id)).Scan(&raw, &acc)
	if err != nil {
		return webauthn.SessionData{}, errChallenge
	}
	if deref(acc) != accountID {
		return webauthn.SessionData{}, errChallenge
	}
	var sd webauthn.SessionData
	return sd, json.Unmarshal(raw, &sd)
}

func (s *Server) passkeyLoginBegin(w http.ResponseWriter, r *http.Request) {
	opts, sd, err := s.webauthn.BeginDiscoverableLogin(webauthn.WithUserVerification(protocol.VerificationPreferred))
	if err != nil {
		s.internalErr(w, r, err, "passkey_begin_failed")
		return
	}
	id, err := s.storeWASession(r.Context(), "", sd)
	if err != nil {
		s.internalErr(w, r, err, "passkey_begin_failed")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"session_id": id, "options": opts.Response})
}

func (s *Server) passkeyLoginFinish(w http.ResponseWriter, r *http.Request) {
	var body struct {
		SessionID  string          `json:"session_id"`
		Credential json.RawMessage `json:"credential"`
		Device     DeviceInput     `json:"device"`
	}
	if err := readJSON(r, &body); err != nil || body.SessionID == "" {
		writeErr(w, http.StatusBadRequest, "bad_request", "session_id and credential are required.")
		return
	}
	dev, err := parseDevice(body.Device, body.SessionID)
	if err != nil {
		s.signInError(w, r, err)
		return
	}
	ctx := r.Context()
	sd, err := s.takeWASession(ctx, body.SessionID, "")
	if err != nil {
		writeErr(w, http.StatusUnauthorized, "auth_invalid", "This passkey request expired. Try again.")
		return
	}
	parsed, err := protocol.ParseCredentialRequestResponseBytes(body.Credential)
	if err != nil {
		writeErr(w, http.StatusBadRequest, "bad_request", "The passkey response is malformed.")
		return
	}
	var accountID string
	handler := func(rawID, userHandle []byte) (webauthn.User, error) {
		if err := s.db.QueryRow(ctx, `SELECT account_id::text FROM passkey_credentials WHERE credential_id = $1`, rawID).Scan(&accountID); err != nil {
			return nil, errors.New("unknown credential")
		}
		u, err := s.loadWAUser(ctx, accountID)
		if err != nil {
			return nil, err
		}
		if string(u.id) != string(userHandle) {
			return nil, errors.New("user handle mismatch")
		}
		return u, nil
	}
	cred, err := s.webauthn.ValidateDiscoverableLogin(handler, sd, parsed)
	if err != nil {
		s.log.Info().Str("reason", err.Error()).Msg("passkey_refused")
		writeErr(w, http.StatusUnauthorized, "auth_invalid", "This passkey could not be verified.")
		return
	}
	if cred.Authenticator.CloneWarning {
		writeErr(w, http.StatusUnauthorized, "auth_invalid", "This passkey could not be verified.")
		return
	}
	raw, _ := json.Marshal(cred)
	if _, err := s.db.Exec(ctx, `UPDATE passkey_credentials SET credential = $2, last_used_at = now() WHERE credential_id = $1`, cred.ID, raw); err != nil {
		s.internalErr(w, r, err, "passkey_update_failed")
		return
	}
	var subject string
	if err := s.db.QueryRow(ctx, `SELECT subject FROM identities WHERE provider = 'passkey' AND subject = $1 AND account_id = $2`, b64(cred.ID), accountID).Scan(&subject); err != nil {
		writeErr(w, http.StatusUnauthorized, "auth_invalid", "This passkey could not be verified.")
		return
	}
	sess, err := s.completeSignIn(ctx, r, identityInput{Provider: "passkey", Subject: subject}, dev)
	if err != nil {
		s.signInError(w, r, err)
		return
	}
	writeJSON(w, http.StatusOK, sess)
}

func (s *Server) passkeyRegisterBegin(w http.ResponseWriter, r *http.Request) {
	p := principalFrom(r.Context())
	u, err := s.loadWAUser(r.Context(), p.AccountID)
	if err != nil {
		s.internalErr(w, r, err, "passkey_register_failed")
		return
	}
	exclude := make([]protocol.CredentialDescriptor, 0, len(u.creds))
	for _, c := range u.creds {
		exclude = append(exclude, c.Descriptor())
	}
	opts, sd, err := s.webauthn.BeginRegistration(u,
		webauthn.WithResidentKeyRequirement(protocol.ResidentKeyRequirementRequired),
		webauthn.WithExclusions(exclude))
	if err != nil {
		s.internalErr(w, r, err, "passkey_register_failed")
		return
	}
	id, err := s.storeWASession(r.Context(), p.AccountID, sd)
	if err != nil {
		s.internalErr(w, r, err, "passkey_register_failed")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"session_id": id, "options": opts.Response})
}

func (s *Server) passkeyRegisterFinish(w http.ResponseWriter, r *http.Request) {
	p := principalFrom(r.Context())
	var body struct {
		SessionID  string          `json:"session_id"`
		Credential json.RawMessage `json:"credential"`
		Name       string          `json:"name"`
	}
	if err := readJSON(r, &body); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_request", "session_id and credential are required.")
		return
	}
	ctx := r.Context()
	sd, err := s.takeWASession(ctx, body.SessionID, p.AccountID)
	if err != nil {
		writeErr(w, http.StatusUnauthorized, "auth_invalid", "This passkey request expired. Try again.")
		return
	}
	parsed, err := protocol.ParseCredentialCreationResponseBytes(body.Credential)
	if err != nil {
		writeErr(w, http.StatusBadRequest, "bad_request", "The passkey response is malformed.")
		return
	}
	u, err := s.loadWAUser(ctx, p.AccountID)
	if err != nil {
		s.internalErr(w, r, err, "passkey_register_failed")
		return
	}
	cred, err := s.webauthn.CreateCredential(u, sd, parsed)
	if err != nil {
		s.log.Info().Str("reason", err.Error()).Msg("passkey_registration_refused")
		writeErr(w, http.StatusBadRequest, "auth_invalid", "This passkey could not be verified.")
		return
	}
	raw, _ := json.Marshal(cred)
	name := firstNonEmpty(truncate(body.Name, 60), "Passkey")
	tx, err := s.db.Begin(ctx)
	if err != nil {
		s.internalErr(w, r, err, "passkey_register_failed")
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()
	if _, err := tx.Exec(ctx, `INSERT INTO passkey_credentials (id, account_id, credential_id, credential, name) VALUES ($1, $2, $3, $4, $5)`,
		uuid.New(), p.AccountID, cred.ID, raw, name); err != nil {
		s.internalErr(w, r, err, "passkey_register_failed")
		return
	}
	if _, err := tx.Exec(ctx, `INSERT INTO identities (id, account_id, provider, subject, label) VALUES ($1, $2, 'passkey', $3, $4)`,
		uuid.New(), p.AccountID, b64(cred.ID), name); err != nil {
		s.internalErr(w, r, err, "passkey_register_failed")
		return
	}
	s.audit(ctx, tx, p.AccountID, p.DeviceID, "identity_linked", "passkey", s.clientIP(r), nil)
	if err := tx.Commit(ctx); err != nil {
		s.internalErr(w, r, err, "passkey_register_failed")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"linked": true, "provider": "passkey"})
}

var _ = pgx.ErrNoRows
