package app

import (
	"context"
	"crypto/rsa"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"math/big"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/golang-jwt/jwt/v5"
)

// AppleVerifier checks Sign in with Apple identity tokens against Apple's JWKS.
type AppleVerifier struct {
	jwksURL  string
	audience []string
	client   *http.Client
	mu       sync.Mutex
	keys     map[string]*rsa.PublicKey
	fetched  time.Time
	now      func() time.Time
}

// NewAppleVerifier builds a verifier. jwksURL is https://appleid.apple.com/auth/keys in prod.
func NewAppleVerifier(jwksURL string, audience []string) *AppleVerifier {
	return &AppleVerifier{jwksURL: jwksURL, audience: audience, client: &http.Client{Timeout: 10 * time.Second}, now: time.Now}
}

// AppleIdentity is what a valid token proves.
type AppleIdentity struct {
	Subject       string
	Email         string
	EmailVerified bool
}

type appleClaims struct {
	Email         string `json:"email"`
	EmailVerified any    `json:"email_verified"`
	Nonce         string `json:"nonce"`
	jwt.RegisteredClaims
}

func (a *AppleVerifier) key(ctx context.Context, kid string) (*rsa.PublicKey, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if k, ok := a.keys[kid]; ok && a.now().Sub(a.fetched) < time.Hour {
		return k, nil
	}
	// Unknown kid or stale cache: refetch, at most once a minute.
	if a.now().Sub(a.fetched) < time.Minute && a.keys != nil {
		if k, ok := a.keys[kid]; ok {
			return k, nil
		}
		return nil, errors.New("unknown apple key id")
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, a.jwksURL, nil)
	if err != nil {
		return nil, err
	}
	resp, err := a.client.Do(req)
	if err != nil {
		return nil, fmt.Errorf("fetch apple jwks: %w", err)
	}
	defer resp.Body.Close()
	var set struct {
		Keys []struct {
			Kid string `json:"kid"`
			Kty string `json:"kty"`
			N   string `json:"n"`
			E   string `json:"e"`
		} `json:"keys"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&set); err != nil {
		return nil, fmt.Errorf("decode apple jwks: %w", err)
	}
	keys := map[string]*rsa.PublicKey{}
	for _, k := range set.Keys {
		if k.Kty != "RSA" {
			continue
		}
		n, err1 := base64.RawURLEncoding.DecodeString(k.N)
		e, err2 := base64.RawURLEncoding.DecodeString(k.E)
		if err1 != nil || err2 != nil {
			continue
		}
		keys[k.Kid] = &rsa.PublicKey{N: new(big.Int).SetBytes(n), E: int(new(big.Int).SetBytes(e).Int64())}
	}
	a.keys, a.fetched = keys, a.now()
	if k, ok := keys[kid]; ok {
		return k, nil
	}
	return nil, errors.New("unknown apple key id")
}

// Verify checks signature, issuer, audience, expiry and nonce (SHA-256 hex of rawNonce).
func (a *AppleVerifier) Verify(ctx context.Context, token, rawNonce string) (AppleIdentity, error) {
	var c appleClaims
	_, err := jwt.ParseWithClaims(token, &c, func(t *jwt.Token) (any, error) {
		if t.Method != jwt.SigningMethodRS256 {
			return nil, errors.New("unexpected alg")
		}
		kid, _ := t.Header["kid"].(string)
		return a.key(ctx, kid)
	}, jwt.WithIssuer("https://appleid.apple.com"), jwt.WithTimeFunc(a.now), jwt.WithExpirationRequired())
	if err != nil {
		return AppleIdentity{}, fmt.Errorf("apple token: %w", err)
	}
	audOK := false
	for _, aud := range c.Audience {
		for _, want := range a.audience {
			if aud == want {
				audOK = true
			}
		}
	}
	if !audOK {
		return AppleIdentity{}, errors.New("apple token: audience")
	}
	sum := sha256.Sum256([]byte(rawNonce))
	if rawNonce == "" || !strings.EqualFold(c.Nonce, hex.EncodeToString(sum[:])) {
		return AppleIdentity{}, errors.New("apple token: nonce")
	}
	verified := false
	switch v := c.EmailVerified.(type) {
	case bool:
		verified = v
	case string:
		verified = v == "true"
	}
	if c.Subject == "" {
		return AppleIdentity{}, errors.New("apple token: subject")
	}
	return AppleIdentity{Subject: c.Subject, Email: strings.ToLower(c.Email), EmailVerified: verified}, nil
}

type appleBody struct {
	IdentityToken string      `json:"identity_token"`
	Nonce         string      `json:"nonce"`
	FullName      string      `json:"full_name"`
	Device        DeviceInput `json:"device"`
}

func (s *Server) appleSignIn(w http.ResponseWriter, r *http.Request) {
	var body appleBody
	if err := readJSON(r, &body); err != nil || body.IdentityToken == "" {
		writeErr(w, http.StatusBadRequest, "bad_request", "identity_token is required.")
		return
	}
	dev, err := parseDevice(body.Device, body.IdentityToken)
	if err != nil {
		s.signInError(w, r, err)
		return
	}
	id, err := s.apple.Verify(r.Context(), body.IdentityToken, body.Nonce)
	if err != nil {
		s.log.Info().Str("reason", err.Error()).Msg("apple_token_refused")
		writeErr(w, http.StatusUnauthorized, "auth_invalid", "Sign in with Apple could not be verified.")
		return
	}
	email := ""
	if id.EmailVerified {
		email = id.Email
	}
	sess, err := s.completeSignIn(r.Context(), r, identityInput{Provider: "apple", Subject: id.Subject, Email: email, Label: firstNonEmpty(email, "Apple ID"), Name: body.FullName}, dev)
	if err != nil {
		s.signInError(w, r, err)
		return
	}
	writeJSON(w, http.StatusOK, sess)
}

func (s *Server) linkApple(w http.ResponseWriter, r *http.Request) {
	var body appleBody
	if err := readJSON(r, &body); err != nil || body.IdentityToken == "" {
		writeErr(w, http.StatusBadRequest, "bad_request", "identity_token is required.")
		return
	}
	id, err := s.apple.Verify(r.Context(), body.IdentityToken, body.Nonce)
	if err != nil {
		writeErr(w, http.StatusUnauthorized, "auth_invalid", "Sign in with Apple could not be verified.")
		return
	}
	email := ""
	if id.EmailVerified {
		email = id.Email
	}
	s.linkIdentity(w, r, identityInput{Provider: "apple", Subject: id.Subject, Email: email, Label: firstNonEmpty(email, "Apple ID")})
}

func firstNonEmpty(v ...string) string {
	for _, s := range v {
		if s != "" {
			return s
		}
	}
	return ""
}
