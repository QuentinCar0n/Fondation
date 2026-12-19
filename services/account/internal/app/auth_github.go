package app

import (
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
)

type githubState struct {
	Verifier  string `json:"verifier"`
	LinkTo    string `json:"link_to,omitempty"`
	LinkActor string `json:"link_actor,omitempty"`
	// AppState is the app's own nonce, sent to /start and handed back on the redirect to the
	// app. The app exchanges a login code only when it matches, so a link carrying someone
	// else's code cannot sign it into that other account (login CSRF).
	AppState string `json:"app_state,omitempty"`
}

// appStateFrom accepts the app's nonce only in a plain shape, so it is safe in a URL.
func appStateFrom(r *http.Request) string {
	v := r.URL.Query().Get("app_state")
	if len(v) < 16 || len(v) > 128 {
		return ""
	}
	for _, c := range v {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '-' || c == '_') {
			return ""
		}
	}
	return v
}

// withAppState adds the app's nonce to a redirect to the app, when the flow carried one.
func withAppState(q url.Values, st githubState) url.Values {
	if st.AppState != "" {
		q.Set("state", st.AppState)
	}
	return q
}

type githubLogin struct {
	Subject string `json:"subject"`
	Email   string `json:"email"`
	Label   string `json:"label"`
	Name    string `json:"name"`
}

func (s *Server) githubAuthorizeURL(ctx context.Context, st githubState) (string, error) {
	if !s.cfg.GitHubEnabled() {
		return "", errors.New("github sign-in is not configured")
	}
	state := randomToken(24)
	st.Verifier = randomToken(32)
	data, _ := json.Marshal(st)
	if _, err := s.db.Exec(ctx, `INSERT INTO auth_challenges (id, kind, secret_hash, data, expires_at) VALUES ($1, 'oauth_state', $2, $3, $4)`,
		uuid.New(), hashSecret(state), data, s.now().Add(10*time.Minute)); err != nil {
		return "", err
	}
	sum := sha256.Sum256([]byte(st.Verifier))
	q := url.Values{
		"client_id":             {s.cfg.GitHubClientID},
		"redirect_uri":          {s.cfg.PublicURL + "/v1/auth/github/callback"},
		"scope":                 {"read:user user:email"},
		"state":                 {state},
		"code_challenge":        {base64.RawURLEncoding.EncodeToString(sum[:])},
		"code_challenge_method": {"S256"},
		"allow_signup":          {"true"},
	}
	return s.cfg.GitHubAuthorizeURL + "?" + q.Encode(), nil
}

// githubStart redirects the in-app browser to GitHub.
func (s *Server) githubStart(w http.ResponseWriter, r *http.Request) {
	u, err := s.githubAuthorizeURL(r.Context(), githubState{AppState: appStateFrom(r)})
	if err != nil {
		writeErr(w, http.StatusServiceUnavailable, "not_configured", "GitHub sign-in is not available yet.")
		return
	}
	http.Redirect(w, r, u, http.StatusFound)
}

// linkGitHub returns an authorize URL whose state links the result to the caller.
func (s *Server) linkGitHub(w http.ResponseWriter, r *http.Request) {
	p := principalFrom(r.Context())
	u, err := s.githubAuthorizeURL(r.Context(), githubState{LinkTo: p.AccountID, LinkActor: p.DeviceID})
	if err != nil {
		writeErr(w, http.StatusServiceUnavailable, "not_configured", "GitHub sign-in is not available yet.")
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"authorize_url": u})
}

func (s *Server) appRedirect(w http.ResponseWriter, r *http.Request, path string, q url.Values) {
	http.Redirect(w, r, s.cfg.AppScheme+"://"+path+"?"+q.Encode(), http.StatusFound)
}

// githubCallback exchanges the code, reads the GitHub user, then hands a one-time login
// code back to the app (or links the identity directly).
func (s *Server) githubCallback(w http.ResponseWriter, r *http.Request) {
	ctx := r.Context()
	state, code := r.URL.Query().Get("state"), r.URL.Query().Get("code")
	if state == "" || code == "" {
		s.appRedirect(w, r, "auth/github", url.Values{"error": {"cancelled"}})
		return
	}
	var raw []byte
	err := s.db.QueryRow(ctx, `UPDATE auth_challenges SET used_at = now() WHERE kind = 'oauth_state' AND secret_hash = $1 AND used_at IS NULL AND expires_at > now() RETURNING data`,
		hashSecret(state)).Scan(&raw)
	if errors.Is(err, pgx.ErrNoRows) {
		s.appRedirect(w, r, "auth/github", url.Values{"error": {"expired"}})
		return
	}
	if err != nil {
		s.internalErr(w, r, err, "github_state_failed")
		return
	}
	var st githubState
	_ = json.Unmarshal(raw, &st)
	login, err := s.githubUser(ctx, code, st.Verifier)
	if err != nil {
		s.log.Info().Str("reason", err.Error()).Msg("github_exchange_refused")
		s.appRedirect(w, r, "auth/github", withAppState(url.Values{"error": {"github"}}, st))
		return
	}
	if st.LinkTo != "" {
		var owner string
		var email any
		if login.Email != "" {
			email = login.Email
		}
		err := s.db.QueryRow(ctx, `INSERT INTO identities (id, account_id, provider, subject, email, label) VALUES ($1, $2, 'github', $3, $4, $5)
			ON CONFLICT (provider, subject) DO UPDATE SET last_used_at = identities.last_used_at RETURNING account_id::text`,
			uuid.New(), st.LinkTo, login.Subject, email, login.Label).Scan(&owner)
		if err != nil {
			s.internalErr(w, r, err, "github_link_failed")
			return
		}
		if owner != st.LinkTo {
			s.appRedirect(w, r, "auth/github", url.Values{"error": {"identity_taken"}})
			return
		}
		s.audit(ctx, s.db, st.LinkTo, st.LinkActor, "identity_linked", "github", s.clientIP(r), nil)
		s.appRedirect(w, r, "auth/github", url.Values{"linked": {"1"}})
		return
	}
	loginCode := "flc_" + randomToken(24)
	data, _ := json.Marshal(login)
	if _, err := s.db.Exec(ctx, `INSERT INTO auth_challenges (id, kind, secret_hash, data, expires_at) VALUES ($1, 'login_code', $2, $3, $4)`,
		uuid.New(), hashSecret(loginCode), data, s.now().Add(2*time.Minute)); err != nil {
		s.internalErr(w, r, err, "github_login_code_failed")
		return
	}
	s.appRedirect(w, r, "auth/github", withAppState(url.Values{"code": {loginCode}}, st))
}

func (s *Server) githubUser(ctx context.Context, code, verifier string) (githubLogin, error) {
	form := url.Values{
		"client_id":     {s.cfg.GitHubClientID},
		"client_secret": {s.cfg.GitHubClientSecret},
		"code":          {code},
		"redirect_uri":  {s.cfg.PublicURL + "/v1/auth/github/callback"},
		"code_verifier": {verifier},
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, s.cfg.GitHubTokenURL, strings.NewReader(form.Encode()))
	if err != nil {
		return githubLogin{}, err
	}
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	req.Header.Set("Accept", "application/json")
	resp, err := s.http.Do(req)
	if err != nil {
		return githubLogin{}, fmt.Errorf("token exchange: %w", err)
	}
	defer resp.Body.Close()
	var tok struct {
		AccessToken string `json:"access_token"`
		Error       string `json:"error"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&tok); err != nil || tok.AccessToken == "" {
		return githubLogin{}, fmt.Errorf("token exchange: %s", tok.Error)
	}
	var user struct {
		ID    int64  `json:"id"`
		Login string `json:"login"`
		Name  string `json:"name"`
	}
	if err := s.githubGet(ctx, tok.AccessToken, "/user", &user); err != nil || user.ID == 0 {
		return githubLogin{}, fmt.Errorf("read user: %v", err)
	}
	var emails []struct {
		Email    string `json:"email"`
		Primary  bool   `json:"primary"`
		Verified bool   `json:"verified"`
	}
	_ = s.githubGet(ctx, tok.AccessToken, "/user/emails", &emails)
	email := ""
	for _, e := range emails {
		if e.Primary && e.Verified {
			email = strings.ToLower(e.Email)
		}
	}
	return githubLogin{Subject: strconv.FormatInt(user.ID, 10), Email: email, Label: "@" + user.Login, Name: user.Name}, nil
}

func (s *Server) githubGet(ctx context.Context, token, path string, v any) error {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, s.cfg.GitHubAPIURL+path, nil)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set("Accept", "application/vnd.github+json")
	resp, err := s.http.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("github %s: status %d", path, resp.StatusCode)
	}
	return json.NewDecoder(resp.Body).Decode(v)
}

// exchangeLoginCode turns the one-time code from the GitHub callback into a session.
func (s *Server) exchangeLoginCode(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Code   string      `json:"code"`
		Device DeviceInput `json:"device"`
	}
	if err := readJSON(r, &body); err != nil || body.Code == "" {
		writeErr(w, http.StatusBadRequest, "bad_request", "code is required.")
		return
	}
	dev, err := parseDevice(body.Device, body.Code)
	if err != nil {
		s.signInError(w, r, err)
		return
	}
	var raw []byte
	err = s.db.QueryRow(r.Context(), `UPDATE auth_challenges SET used_at = now() WHERE kind = 'login_code' AND secret_hash = $1 AND used_at IS NULL AND expires_at > now() RETURNING data`,
		hashSecret(body.Code)).Scan(&raw)
	if errors.Is(err, pgx.ErrNoRows) {
		writeErr(w, http.StatusUnauthorized, "code_invalid", "This sign-in expired. Try again.")
		return
	}
	if err != nil {
		s.internalErr(w, r, err, "login_code_failed")
		return
	}
	var login githubLogin
	_ = json.Unmarshal(raw, &login)
	sess, err := s.completeSignIn(r.Context(), r, identityInput{Provider: "github", Subject: login.Subject, Email: login.Email, Label: login.Label, Name: login.Name}, dev)
	if err != nil {
		s.signInError(w, r, err)
		return
	}
	writeJSON(w, http.StatusOK, sess)
}
