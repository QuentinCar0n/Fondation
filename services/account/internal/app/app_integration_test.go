package app

// Integration tests against a real Postgres. Run with:
//   ACCOUNT_TEST_DATABASE_URL=postgres://fondation:local-dev-only@127.0.0.1:55432/account?sslmode=disable go test ./...
// Every key, token and secret here is generated per run for the test only.

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"math/big"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"testing"
	"time"

	"github.com/fxamacker/cbor/v2"
	"github.com/golang-jwt/jwt/v5"
	"github.com/gorilla/websocket"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/rs/zerolog"

	"fondation-ultra/services/account/internal/certs"
	"fondation-ultra/services/account/internal/config"
	"fondation-ultra/services/account/internal/db"
	"fondation-ultra/services/account/internal/mail"
)

var testPool *pgxpool.Pool

func TestMain(m *testing.M) {
	url := os.Getenv("ACCOUNT_TEST_DATABASE_URL")
	if url == "" {
		fmt.Println("ACCOUNT_TEST_DATABASE_URL not set: integration tests skipped")
		os.Exit(m.Run())
	}
	ctx := context.Background()
	pool, err := db.Open(ctx, url)
	if err != nil {
		fmt.Println("open:", err)
		os.Exit(1)
	}
	if _, err := pool.Exec(ctx, `DROP SCHEMA public CASCADE; CREATE SCHEMA public;`); err != nil {
		fmt.Println("reset:", err)
		os.Exit(1)
	}
	if _, err := db.Migrate(ctx, pool); err != nil {
		fmt.Println("migrate:", err)
		os.Exit(1)
	}
	// A second run applies nothing.
	if n, err := db.Migrate(ctx, pool); err != nil || n != 0 {
		fmt.Println("migrate twice:", n, err)
		os.Exit(1)
	}
	testPool = pool
	zerolog.SetGlobalLevel(zerolog.WarnLevel)
	os.Exit(m.Run())
}

type env struct {
	t       *testing.T
	s       *Server
	ts      *httptest.Server
	mailDir string
}

func newEnv(t *testing.T, mutate func(*config.Config)) *env {
	t.Helper()
	if testPool == nil {
		t.Skip("no database")
	}
	_, priv, _ := ed25519.GenerateKey(rand.Reader)
	cfg := config.Config{
		Env: "test", Version: "test", PublicURL: "http://account.test", AppScheme: "fondation",
		TokenKey: priv, TokenKeyID: "test", AccessTTL: 10 * time.Minute, RefreshTTL: time.Hour, MagicTTL: 15 * time.Minute,
		WebAuthnRPID: "localhost", WebAuthnOrigins: []string{"https://localhost"},
		AppleAudience: []string{"dev.fondation.test"},
	}
	if mutate != nil {
		mutate(&cfg)
	}
	dir := t.TempDir()
	s, err := New(cfg, testPool, zerolog.Nop(), mail.FileSender{Dir: dir, From: "test@localhost"})
	if err != nil {
		t.Fatal(err)
	}
	ts := httptest.NewServer(s.Handler())
	t.Cleanup(ts.Close)
	return &env{t: t, s: s, ts: ts, mailDir: dir}
}

func (e *env) do(method, path, bearer string, body any) (int, map[string]any) {
	e.t.Helper()
	var rd io.Reader
	if body != nil {
		b, _ := json.Marshal(body)
		rd = bytes.NewReader(b)
	}
	req, _ := http.NewRequest(method, e.ts.URL+path, rd)
	req.Header.Set("Content-Type", "application/json")
	if bearer != "" {
		req.Header.Set("Authorization", bearer)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		e.t.Fatal(err)
	}
	defer resp.Body.Close()
	out := map[string]any{}
	_ = json.NewDecoder(resp.Body).Decode(&out)
	return resp.StatusCode, out
}

type tdev struct {
	pub   ed25519.PublicKey
	priv  ed25519.PrivateKey
	noise []byte
	id    string
}

func newDev(t *testing.T) tdev {
	pub, priv, _ := ed25519.GenerateKey(rand.Reader)
	noise := make([]byte, 32)
	_, _ = rand.Read(noise)
	return tdev{pub, priv, noise, certs.DeviceID(pub)}
}

func (d tdev) input(credential, name string) DeviceInput {
	sum := sha256.Sum256([]byte(credential))
	return DeviceInput{
		Name: name, Platform: "test",
		NoisePub:    b64(d.noise),
		SignPub:     b64(d.pub),
		PopSig:      b64(ed25519.Sign(d.priv, certs.ProofOfPossession("signin", d.id, sum[:]))),
		RootCertSig: b64(ed25519.Sign(d.priv, certs.DeviceCert(d.id, d.noise, d.pub, d.id))),
	}
}

var (
	reToken = regexp.MustCompile(`token=(fml_[A-Za-z0-9_\-%]+)`)
	reCode  = regexp.MustCompile(`enter this code: (\d{4}) (\d{4})`)
)

func (e *env) lastMail() (token, code string) {
	e.t.Helper()
	files, _ := filepath.Glob(filepath.Join(e.mailDir, "*.eml"))
	if len(files) == 0 {
		e.t.Fatal("no e-mail written")
	}
	sort.Strings(files)
	raw, _ := os.ReadFile(files[len(files)-1])
	tm := reToken.FindSubmatch(raw)
	cm := reCode.FindSubmatch(raw)
	if tm == nil || cm == nil {
		e.t.Fatalf("e-mail without link or code")
	}
	tok, _ := url.QueryUnescape(string(tm[1]))
	return tok, string(cm[1]) + string(cm[2])
}

func uniqueEmail(prefix string) string {
	b := make([]byte, 4)
	_, _ = rand.Read(b)
	return fmt.Sprintf("%s-%s@example.test", prefix, hex.EncodeToString(b))
}

// signInEmail runs the magic link flow and returns the session body.
func (e *env) signInEmail(email string, d tdev, useCode bool) (int, map[string]any) {
	if st, _ := e.do("POST", "/v1/auth/email/start", "", map[string]string{"email": email}); st != http.StatusAccepted {
		e.t.Fatalf("start: %d", st)
	}
	tok, code := e.lastMail()
	if useCode {
		return e.do("POST", "/v1/auth/email/verify", "", map[string]any{"email": email, "code": code, "device": d.input(email+":"+code, "Code device")})
	}
	return e.do("POST", "/v1/auth/email/verify", "", map[string]any{"token": tok, "device": d.input(tok, "Link device")})
}

func bearer(sess map[string]any) string { return "Bearer " + sess["access_token"].(string) }

func TestMagicLinkRootDeviceApprovalRefreshRevoke(t *testing.T) {
	e := newEnv(t, nil)
	email := uniqueEmail("magic")
	root, second := newDev(t), newDev(t)

	st, s1 := e.signInEmail(email, root, false)
	if st != 200 || s1["device_status"] != "approved" {
		t.Fatalf("root sign-in: %d %v", st, s1)
	}
	// The link is single use.
	tok, _ := e.lastMail()
	if st, _ := e.do("POST", "/v1/auth/email/verify", "", map[string]any{"token": tok, "device": root.input(tok, "x")}); st != 401 {
		t.Fatalf("replayed link accepted: %d", st)
	}

	st, s2 := e.signInEmail(email, second, true)
	if st != 200 || s2["device_status"] != "pending" {
		t.Fatalf("second sign-in: %d %v", st, s2)
	}
	if s2["approval_code"] != certs.ApprovalCode(second.pub, second.noise) {
		t.Fatalf("approval code %v", s2["approval_code"])
	}
	// A pending device cannot list hosts.
	if st, _ := e.do("GET", "/v1/hosts", bearer(s2), nil); st != 403 {
		t.Fatalf("pending device listed hosts: %d", st)
	}
	// A forged approval (signed by the pending device itself) is refused.
	forged := ed25519.Sign(second.priv, certs.DeviceCert(second.id, second.noise, second.pub, root.id))
	if st, _ := e.do("POST", "/v1/devices/"+second.id+"/approve", bearer(s1), map[string]string{"cert_sig": b64(forged)}); st != 400 {
		t.Fatalf("forged approval: %d", st)
	}
	good := ed25519.Sign(root.priv, certs.DeviceCert(second.id, second.noise, second.pub, root.id))
	if st, body := e.do("POST", "/v1/devices/"+second.id+"/approve", bearer(s1), map[string]string{"cert_sig": b64(good)}); st != 200 {
		t.Fatalf("approve: %d %v", st, body)
	}
	if st, _ := e.do("GET", "/v1/hosts", bearer(s2), nil); st != 200 {
		t.Fatalf("approved device: %d", st)
	}

	// The chain served by the API verifies to the root.
	_, list := e.do("GET", "/v1/devices", bearer(s1), nil)
	chain := map[string]certs.ChainDevice{}
	for _, raw := range list["devices"].([]any) {
		d := raw.(map[string]any)
		n, _ := unb64(d["noise_pub"].(string))
		sp, _ := unb64(d["sign_pub"].(string))
		cs, _ := unb64(d["cert_sig"].(string))
		chain[d["id"].(string)] = certs.ChainDevice{ID: d["id"].(string), NoisePub: n, SignPub: sp, Issuer: d["issuer"].(string), CertSig: cs}
	}
	if err := certs.VerifyChain(chain, second.id, root.id); err != nil {
		t.Fatalf("chain: %v", err)
	}

	// Refresh rotation, then reuse of the old token once the new one is in use revokes the family.
	st, r1 := e.do("POST", "/v1/auth/refresh", "", map[string]string{"refresh_token": s2["refresh_token"].(string)})
	if st != 200 {
		t.Fatalf("refresh: %d", st)
	}
	if st, _ := e.do("GET", "/v1/account", bearer(r1), nil); st != 200 {
		t.Fatalf("refreshed session: %d", st)
	}
	if st, _ := e.do("POST", "/v1/auth/refresh", "", map[string]string{"refresh_token": s2["refresh_token"].(string)}); st != 401 {
		t.Fatalf("reuse accepted: %d", st)
	}
	if st, _ := e.do("POST", "/v1/auth/refresh", "", map[string]string{"refresh_token": r1["refresh_token"].(string)}); st != 401 {
		t.Fatalf("family not revoked: %d", st)
	}
	if st, _ := e.do("GET", "/v1/account", bearer(r1), nil); st != 401 {
		t.Fatalf("access of revoked family: %d", st)
	}

	// Revocation by the root.
	at := time.Now().Unix()
	rev := ed25519.Sign(root.priv, certs.Revocation(second.id, root.id, at))
	if st, body := e.do("POST", "/v1/devices/"+second.id+"/revoke", bearer(s1), map[string]any{"revocation_sig": b64(rev), "at": at}); st != 200 {
		t.Fatalf("revoke: %d %v", st, body)
	}
	if st, _ := e.signInEmail(email, second, false); st != 403 {
		t.Fatalf("revoked device signed in again: %d", st)
	}

	// Audit trail exists and holds no secret.
	_, audit := e.do("GET", "/v1/account/audit", bearer(s1), nil)
	got := fmt.Sprint(audit)
	for _, want := range []string{"account_created", "device_approved", "refresh_token_reused", "device_revoked"} {
		if !strings.Contains(got, want) {
			t.Fatalf("audit lacks %s: %s", want, got)
		}
	}
	if strings.Contains(got, "fml_") || strings.Contains(got, "frt_") {
		t.Fatal("audit holds a secret")
	}
}

func TestCodeAttemptsAreLimited(t *testing.T) {
	e := newEnv(t, nil)
	email := uniqueEmail("attempts")
	d := newDev(t)
	e.do("POST", "/v1/auth/email/start", "", map[string]string{"email": email})
	_, code := e.lastMail()
	for i := 0; i < 5; i++ {
		if st, _ := e.do("POST", "/v1/auth/email/verify", "", map[string]any{"email": email, "code": "00000000", "device": d.input(email+":00000000", "x")}); st != 401 {
			t.Fatalf("wrong code %d: %d", i, st)
		}
	}
	if st, _ := e.do("POST", "/v1/auth/email/verify", "", map[string]any{"email": email, "code": code, "device": d.input(email+":"+code, "x")}); st != 401 {
		t.Fatalf("code still usable after 5 failures: %d", st)
	}
}

func TestDevicePopIsBoundToCredential(t *testing.T) {
	e := newEnv(t, nil)
	email := uniqueEmail("pop")
	d := newDev(t)
	e.do("POST", "/v1/auth/email/start", "", map[string]string{"email": email})
	tok, _ := e.lastMail()
	if st, _ := e.do("POST", "/v1/auth/email/verify", "", map[string]any{"token": tok, "device": d.input("another-credential", "x")}); st != 400 {
		t.Fatalf("proof for another credential accepted: %d", st)
	}
}

func TestMailAllowlistSkipsOtherAddresses(t *testing.T) {
	e := newEnv(t, func(c *config.Config) { c.MailAllowlist = []string{"allowed@example.test"} })
	if st, _ := e.do("POST", "/v1/auth/email/start", "", map[string]string{"email": uniqueEmail("blocked")}); st != 202 {
		t.Fatalf("start: %d", st)
	}
	if files, _ := filepath.Glob(filepath.Join(e.mailDir, "*.eml")); len(files) != 0 {
		t.Fatal("an e-mail was written for an address outside the allowlist")
	}
}

func TestSignInWithApple(t *testing.T) {
	key, _ := rsa.GenerateKey(rand.Reader, 2048)
	jwks := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{"keys": []map[string]string{{
			"kty": "RSA", "kid": "test-kid", "alg": "RS256",
			"n": base64.RawURLEncoding.EncodeToString(key.N.Bytes()),
			"e": base64.RawURLEncoding.EncodeToString(big.NewInt(int64(key.E)).Bytes()),
		}}})
	}))
	defer jwks.Close()
	e := newEnv(t, func(c *config.Config) { c.AppleJWKSURL = jwks.URL })
	e.s.apple = NewAppleVerifier(jwks.URL, []string{"dev.fondation.test"})

	mint := func(aud, nonce string, exp time.Time) string {
		sum := sha256.Sum256([]byte(nonce))
		tok := jwt.NewWithClaims(jwt.SigningMethodRS256, jwt.MapClaims{
			"iss": "https://appleid.apple.com", "aud": aud, "sub": "001234.apple-test-subject",
			"iat": time.Now().Unix(), "exp": exp.Unix(), "nonce": hex.EncodeToString(sum[:]),
			"email": "apple-user@privaterelay.example", "email_verified": "true",
		})
		tok.Header["kid"] = "test-kid"
		s, _ := tok.SignedString(key)
		return s
	}
	d := newDev(t)
	good := mint("dev.fondation.test", "raw-nonce-1", time.Now().Add(5*time.Minute))
	st, sess := e.do("POST", "/v1/auth/apple", "", map[string]any{"identity_token": good, "nonce": "raw-nonce-1", "device": d.input(good, "iPhone")})
	if st != 200 || sess["device_status"] != "approved" {
		t.Fatalf("apple: %d %v", st, sess)
	}
	for name, tok := range map[string]string{
		"wrong audience": mint("com.other.app", "raw-nonce-2", time.Now().Add(5*time.Minute)),
		"expired":        mint("dev.fondation.test", "raw-nonce-2", time.Now().Add(-time.Minute)),
	} {
		if st, _ := e.do("POST", "/v1/auth/apple", "", map[string]any{"identity_token": tok, "nonce": "raw-nonce-2", "device": d.input(tok, "iPhone")}); st != 401 {
			t.Fatalf("%s accepted: %d", name, st)
		}
	}
	wrongNonce := mint("dev.fondation.test", "raw-nonce-3", time.Now().Add(5*time.Minute))
	if st, _ := e.do("POST", "/v1/auth/apple", "", map[string]any{"identity_token": wrongNonce, "nonce": "other", "device": d.input(wrongNonce, "iPhone")}); st != 401 {
		t.Fatalf("wrong nonce accepted: %d", st)
	}
	// Linking: the Apple identity is already this account's, linking an e-mail adds a method.
	email := uniqueEmail("apple-link")
	e.do("POST", "/v1/auth/email/start", "", map[string]string{"email": email})
	tok, _ := e.lastMail()
	if st, body := e.do("POST", "/v1/account/link/email", bearer(sess), map[string]string{"token": tok}); st != 200 {
		t.Fatalf("link email: %d %v", st, body)
	}
	_, acc := e.do("GET", "/v1/account", bearer(sess), nil)
	if n := len(acc["identities"].([]any)); n != 2 {
		t.Fatalf("identities: %d", n)
	}
}

// Links Sign in with Apple to an account made with e-mail, then signs in with Apple on a new
// device. Apple may leave the address out of later tokens: the first one stays on the row.
func TestLinkAppleToExistingAccount(t *testing.T) {
	key, _ := rsa.GenerateKey(rand.Reader, 2048)
	jwks := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{"keys": []map[string]string{{
			"kty": "RSA", "kid": "test-kid", "alg": "RS256",
			"n": base64.RawURLEncoding.EncodeToString(key.N.Bytes()),
			"e": base64.RawURLEncoding.EncodeToString(big.NewInt(int64(key.E)).Bytes()),
		}}})
	}))
	defer jwks.Close()
	e := newEnv(t, func(c *config.Config) { c.AppleJWKSURL = jwks.URL })
	e.s.apple = NewAppleVerifier(jwks.URL, []string{"dev.fondation.test"})
	sub := "001234.link-" + uniqueEmail("s")
	mint := func(nonce, email string) string {
		sum := sha256.Sum256([]byte(nonce))
		claims := jwt.MapClaims{
			"iss": "https://appleid.apple.com", "aud": "dev.fondation.test", "sub": sub,
			"iat": time.Now().Unix(), "exp": time.Now().Add(5 * time.Minute).Unix(), "nonce": hex.EncodeToString(sum[:]),
		}
		if email != "" {
			claims["email"], claims["email_verified"], claims["is_private_email"] = email, "true", "true"
		}
		tok := jwt.NewWithClaims(jwt.SigningMethodRS256, claims)
		tok.Header["kid"] = "test-kid"
		s, _ := tok.SignedString(key)
		return s
	}
	appleRow := func(sess map[string]any) map[string]any {
		_, acc := e.do("GET", "/v1/account", bearer(sess), nil)
		for _, raw := range acc["identities"].([]any) {
			if id := raw.(map[string]any); id["provider"] == "apple" {
				return id
			}
		}
		return nil
	}

	root := newDev(t)
	st, sess := e.signInEmail(uniqueEmail("apple-owner"), root, false)
	if st != 200 {
		t.Fatalf("email sign-in: %d %v", st, sess)
	}
	// Wrong nonce: refused, nothing linked.
	if st, _ := e.do("POST", "/v1/account/link/apple", bearer(sess), map[string]string{"identity_token": mint("n1", ""), "nonce": "other"}); st != 401 {
		t.Fatalf("wrong nonce linked: %d", st)
	}
	relay := "abc123@privaterelay.appleid.com"
	if st, body := e.do("POST", "/v1/account/link/apple", bearer(sess), map[string]string{"identity_token": mint("n2", relay), "nonce": "n2"}); st != 200 || body["provider"] != "apple" {
		t.Fatalf("link apple: %d %v", st, body)
	}
	row := appleRow(sess)
	if row == nil || row["email"] != relay || row["label"] != relay {
		t.Fatalf("apple row after link: %v", row)
	}
	// Linking again with a token without an address keeps the stored one.
	if st, _ := e.do("POST", "/v1/account/link/apple", bearer(sess), map[string]string{"identity_token": mint("n3", ""), "nonce": "n3"}); st != 200 {
		t.Fatalf("relink: %d", st)
	}
	if row := appleRow(sess); row["email"] != relay {
		t.Fatalf("relink lost the address: %v", row)
	}
	// Another account cannot take this Apple ID, and does not change its row.
	_, other := e.signInEmail(uniqueEmail("apple-other"), newDev(t), false)
	if st, _ := e.do("POST", "/v1/account/link/apple", bearer(other), map[string]string{"identity_token": mint("n4", "x@example.test"), "nonce": "n4"}); st != 409 {
		t.Fatalf("apple id taken by another account: %d", st)
	}
	if row := appleRow(sess); row["email"] != relay {
		t.Fatalf("other account changed the row: %v", row)
	}
	// Sign in with Apple on a new device lands in the same account, waiting for approval.
	fresh := newDev(t)
	tok := mint("n5", "")
	st, s2 := e.do("POST", "/v1/auth/apple", "", map[string]any{"identity_token": tok, "nonce": "n5", "device": fresh.input(tok, "New Mac")})
	if st != 200 || s2["account_id"] != sess["account_id"] || s2["device_status"] != "pending" {
		t.Fatalf("apple sign-in on a new device: %d %v", st, s2)
	}
}

// Every account, new or made before plans existed, reads as Ultra: there is a single tier.
func TestAccountPlan(t *testing.T) {
	e := newEnv(t, nil)
	_, sess := e.signInEmail(uniqueEmail("plan"), newDev(t), false)
	if _, acc := e.do("GET", "/v1/account", bearer(sess), nil); acc["plan"] != "Ultra" {
		t.Fatalf("plan of a new account: %v", acc["plan"])
	}
}

func TestGitHubOAuth(t *testing.T) {
	gh := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/token":
			_ = r.ParseForm()
			if r.Form.Get("code") != "gh-code" || r.Form.Get("code_verifier") == "" || r.Form.Get("client_secret") != "test-only-secret" {
				_ = json.NewEncoder(w).Encode(map[string]string{"error": "bad_verification_code"})
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]string{"access_token": "test-gh-token"})
		case "/user":
			_ = json.NewEncoder(w).Encode(map[string]any{"id": 4242, "login": "octo-test", "name": "Octo"})
		case "/user/emails":
			_ = json.NewEncoder(w).Encode([]map[string]any{{"email": "octo@example.test", "primary": true, "verified": true}})
		}
	}))
	defer gh.Close()
	e := newEnv(t, func(c *config.Config) {
		c.GitHubClientID, c.GitHubClientSecret = "test-client", "test-only-secret"
		c.GitHubAuthorizeURL, c.GitHubTokenURL, c.GitHubAPIURL = gh.URL+"/authorize", gh.URL+"/token", gh.URL
	})
	client := &http.Client{CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	appState := "app-nonce-0123456789abcdef"
	resp, err := client.Get(e.ts.URL + "/v1/auth/github/start?app_state=" + appState)
	if err != nil {
		t.Fatal(err)
	}
	loc, _ := url.Parse(resp.Header.Get("Location"))
	state := loc.Query().Get("state")
	if state == "" || loc.Query().Get("code_challenge_method") != "S256" {
		t.Fatalf("authorize url: %s", loc)
	}
	resp, _ = client.Get(e.ts.URL + "/v1/auth/github/callback?state=" + url.QueryEscape(state) + "&code=gh-code")
	back, _ := url.Parse(resp.Header.Get("Location"))
	code := back.Query().Get("code")
	if back.Scheme != "fondation" || code == "" || back.Query().Get("state") != appState {
		t.Fatalf("callback redirect: %s", back)
	}
	// The state is single use.
	resp, _ = client.Get(e.ts.URL + "/v1/auth/github/callback?state=" + url.QueryEscape(state) + "&code=gh-code")
	if again, _ := url.Parse(resp.Header.Get("Location")); again.Query().Get("error") != "expired" {
		t.Fatalf("state replay: %s", again)
	}
	d := newDev(t)
	st, sess := e.do("POST", "/v1/auth/exchange", "", map[string]any{"code": code, "device": d.input(code, "Mac")})
	if st != 200 {
		t.Fatalf("exchange: %d %v", st, sess)
	}
	if st, _ := e.do("POST", "/v1/auth/exchange", "", map[string]any{"code": code, "device": d.input(code, "Mac")}); st != 401 {
		t.Fatalf("login code replay: %d", st)
	}
	_, acc := e.do("GET", "/v1/account", bearer(sess), nil)
	if !strings.Contains(fmt.Sprint(acc["identities"]), "@octo-test") {
		t.Fatalf("identity: %v", acc["identities"])
	}
}

// virtual WebAuthn authenticator (P-256, attestation "none"), test only.
type vauth struct {
	key    *ecdsa.PrivateKey
	credID []byte
	user   []byte
	count  uint32
}

func rpHash() []byte { h := sha256.Sum256([]byte("localhost")); return h[:] }

func clientData(typ, challenge string) []byte {
	b, _ := json.Marshal(map[string]any{"type": typ, "challenge": challenge, "origin": "https://localhost", "crossOrigin": false})
	return b
}

func publicKey(opts map[string]any) map[string]any {
	if pk, ok := opts["publicKey"].(map[string]any); ok {
		return pk
	}
	return opts
}

func (v *vauth) register(t *testing.T, opts map[string]any) map[string]any {
	pk := publicKey(opts)
	v.user, _ = base64.RawURLEncoding.DecodeString(pk["user"].(map[string]any)["id"].(string))
	cose, _ := cbor.Marshal(map[int]any{1: 2, 3: -7, -1: 1, -2: v.key.PublicKey.X.FillBytes(make([]byte, 32)), -3: v.key.PublicKey.Y.FillBytes(make([]byte, 32))})
	auth := append([]byte{}, rpHash()...)
	auth = append(auth, 0x45, 0, 0, 0, 0)
	auth = append(auth, make([]byte, 16)...)
	auth = binary.BigEndian.AppendUint16(auth, uint16(len(v.credID)))
	auth = append(auth, v.credID...)
	auth = append(auth, cose...)
	att, _ := cbor.Marshal(map[string]any{"fmt": "none", "attStmt": map[string]any{}, "authData": auth})
	return map[string]any{
		"id": b64(v.credID), "rawId": b64(v.credID), "type": "public-key",
		"response": map[string]string{"clientDataJSON": b64(clientData("webauthn.create", pk["challenge"].(string))), "attestationObject": b64(att)},
	}
}

func (v *vauth) assert(t *testing.T, opts map[string]any) map[string]any {
	pk := publicKey(opts)
	v.count++
	auth := append([]byte{}, rpHash()...)
	auth = append(auth, 0x05)
	auth = binary.BigEndian.AppendUint32(auth, v.count)
	cd := clientData("webauthn.get", pk["challenge"].(string))
	cdHash := sha256.Sum256(cd)
	digest := sha256.Sum256(append(append([]byte{}, auth...), cdHash[:]...))
	sig, err := ecdsa.SignASN1(rand.Reader, v.key, digest[:])
	if err != nil {
		t.Fatal(err)
	}
	return map[string]any{
		"id": b64(v.credID), "rawId": b64(v.credID), "type": "public-key",
		"response": map[string]string{"clientDataJSON": b64(cd), "authenticatorData": b64(auth), "signature": b64(sig), "userHandle": b64(v.user)},
	}
}

func TestPasskeyRegisterAndLogin(t *testing.T) {
	e := newEnv(t, nil)
	email := uniqueEmail("passkey")
	root := newDev(t)
	_, sess := e.signInEmail(email, root, false)

	key, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	cred := make([]byte, 16)
	_, _ = rand.Read(cred)
	v := &vauth{key: key, credID: cred}

	st, begin := e.do("POST", "/v1/account/passkeys/begin", bearer(sess), map[string]any{})
	if st != 200 {
		t.Fatalf("register begin: %d %v", st, begin)
	}
	resp := v.register(t, begin["options"].(map[string]any))
	if st, body := e.do("POST", "/v1/account/passkeys/finish", bearer(sess), map[string]any{"session_id": begin["session_id"], "credential": resp, "name": "Test passkey"}); st != 200 {
		t.Fatalf("register finish: %d %v", st, body)
	}

	st, lb := e.do("POST", "/v1/auth/passkey/login/begin", "", map[string]any{})
	if st != 200 {
		t.Fatalf("login begin: %d", st)
	}
	sid := lb["session_id"].(string)
	again := newDev(t)
	assertion := v.assert(t, lb["options"].(map[string]any))
	st, s2 := e.do("POST", "/v1/auth/passkey/login/finish", "", map[string]any{"session_id": sid, "credential": assertion, "device": again.input(sid, "iPad")})
	if st != 200 || s2["account_id"] != sess["account_id"] || s2["device_status"] != "pending" {
		t.Fatalf("passkey login: %d %v", st, s2)
	}
	// Same assertion replayed on a new challenge fails (challenge mismatch).
	_, lb2 := e.do("POST", "/v1/auth/passkey/login/begin", "", map[string]any{})
	sid2 := lb2["session_id"].(string)
	if st, _ := e.do("POST", "/v1/auth/passkey/login/finish", "", map[string]any{"session_id": sid2, "credential": assertion, "device": again.input(sid2, "iPad")}); st != 401 {
		t.Fatalf("replayed assertion accepted: %d", st)
	}
}

func hostKeysBody(h tdev, purpose, bound string) hostKeys {
	sum := sha256.Sum256([]byte(bound))
	id := certs.HostID(h.pub)
	return hostKeys{Name: "Build box", OS: "linux", Arch: "arm64", Version: "0.1.0",
		NoisePub: b64(h.noise), SignPub: b64(h.pub), PopSig: b64(ed25519.Sign(h.priv, certs.ProofOfPossession(purpose, id, sum[:])))}
}

func wsURL(base, path string) string { return "ws" + strings.TrimPrefix(base, "http") + path }

func relayLogin(t *testing.T, url, token string, priv ed25519.PrivateKey, purpose, id string) (*websocket.Conn, map[string]any) {
	t.Helper()
	c, _, err := websocket.DefaultDialer.Dial(url, nil)
	if err != nil {
		t.Fatal(err)
	}
	var ch map[string]string
	if err := c.ReadJSON(&ch); err != nil || ch["type"] != "challenge" {
		t.Fatalf("challenge: %v %v", ch, err)
	}
	nonce, _ := base64.RawURLEncoding.DecodeString(ch["nonce"])
	_ = c.WriteJSON(map[string]string{"type": "auth", "token": token, "sig": b64(ed25519.Sign(priv, certs.ProofOfPossession(purpose, id, nonce)))})
	var res map[string]any
	_ = c.ReadJSON(&res)
	return c, res
}

func TestHostRequestApprovalAndRelay(t *testing.T) {
	e := newEnv(t, nil)
	email := uniqueEmail("host")
	root := newDev(t)
	_, sess := e.signInEmail(email, root, false)

	h := newDev(t)
	hostID := certs.HostID(h.pub)
	body := map[string]any{"address": email}
	kb, _ := json.Marshal(hostKeysBody(h, "host-request", email))
	_ = json.Unmarshal(kb, &body)
	st, req := e.do("POST", "/v1/hosts/requests", "", body)
	if st != 202 || req["code"] != certs.ApprovalCode(h.pub, h.noise) {
		t.Fatalf("host request: %d %v", st, req)
	}
	hostToken := req["host_token"].(string)
	// Unknown address: same answer shape, nothing stored.
	body2 := map[string]any{"address": uniqueEmail("nobody")}
	h2 := newDev(t)
	kb2, _ := json.Marshal(hostKeysBody(h2, "host-request", body2["address"].(string)))
	_ = json.Unmarshal(kb2, &body2)
	if st, r2 := e.do("POST", "/v1/hosts/requests", "", body2); st != 202 || r2["host_token"] == nil {
		t.Fatalf("unknown address: %d", st)
	}

	_, list := e.do("GET", "/v1/host-requests", bearer(sess), nil)
	reqs := list["requests"].([]any)
	if len(reqs) != 1 || reqs[0].(map[string]any)["code"] != req["code"] {
		t.Fatalf("requests: %v", list)
	}
	if _, me := e.do("GET", "/v1/hosts/me", "Host "+hostToken, nil); me["status"] != "pending" {
		t.Fatalf("me before approval: %v", me)
	}
	certSig := ed25519.Sign(root.priv, certs.HostCert(hostID, h.noise, h.pub, root.id))
	if st, b := e.do("POST", "/v1/host-requests/"+hostID+"/approve", bearer(sess), map[string]string{"cert_sig": b64(certSig)}); st != 200 {
		t.Fatalf("approve host: %d %v", st, b)
	}
	_, me := e.do("GET", "/v1/hosts/me", "Host "+hostToken, nil)
	if me["status"] != "approved" || me["root_device_id"] != root.id || len(me["devices"].([]any)) != 1 {
		t.Fatalf("me after approval: %v", me)
	}

	// Relay: host and device meet, frames are copied untouched.
	hc, hres := relayLogin(t, wsURL(e.ts.URL, "/v1/relay/host"), hostToken, h.priv, "relay-host", hostID)
	defer hc.Close()
	if hres["type"] != "ready" {
		t.Fatalf("host login: %v", hres)
	}
	dc, dres := relayLogin(t, wsURL(e.ts.URL, "/v1/relay/connect?host="+hostID), sess["access_token"].(string), root.priv, "relay-device", root.id)
	defer dc.Close()
	if dres["type"] != "ready" {
		t.Fatalf("device login: %v", dres)
	}
	var open map[string]string
	if err := hc.ReadJSON(&open); err != nil || open["type"] != "open" || open["device"] != root.id {
		t.Fatalf("open: %v %v", open, err)
	}
	ch, _ := hex.DecodeString(open["channel"])
	_ = dc.WriteMessage(websocket.BinaryMessage, []byte("opaque-noise-1"))
	_, frame, _ := hc.ReadMessage()
	if !bytes.Equal(frame[:16], ch) || string(frame[16:]) != "opaque-noise-1" {
		t.Fatalf("host frame: %q", frame)
	}
	_ = hc.WriteMessage(websocket.BinaryMessage, append(append([]byte{}, ch...), []byte("opaque-noise-2")...))
	if _, got, _ := dc.ReadMessage(); string(got) != "opaque-noise-2" {
		t.Fatalf("device frame: %q", got)
	}
	if online := e.s.relay.HostOnline(hostID); !online {
		t.Fatal("host not online")
	}

	// A device of another account cannot reach this host.
	other := newDev(t)
	_, os2 := e.signInEmail(uniqueEmail("other"), other, false)
	if _, r := relayLogin(t, wsURL(e.ts.URL, "/v1/relay/connect?host="+hostID), os2["access_token"].(string), other.priv, "relay-device", other.id); r["type"] != "error" {
		t.Fatalf("foreign device: %v", r)
	}
	// A bad proof of possession is refused.
	if _, r := relayLogin(t, wsURL(e.ts.URL, "/v1/relay/connect?host="+hostID), sess["access_token"].(string), other.priv, "relay-device", root.id); r["type"] != "error" {
		t.Fatalf("bad pop: %v", r)
	}

	// Deregister closes the host socket and blocks its token.
	if st, _ := e.do("DELETE", "/v1/hosts/"+hostID, bearer(sess), nil); st != 204 {
		t.Fatalf("deregister: %d", st)
	}
	_ = hc.SetReadDeadline(time.Now().Add(3 * time.Second))
	for {
		if _, _, err := hc.ReadMessage(); err != nil {
			break
		}
	}
	if _, r := relayLogin(t, wsURL(e.ts.URL, "/v1/relay/host"), hostToken, h.priv, "relay-host", hostID); r["type"] != "error" {
		t.Fatalf("deregistered host logged in: %v", r)
	}
}

func TestEnrollHostFromApprovedDevice(t *testing.T) {
	e := newEnv(t, nil)
	root := newDev(t)
	_, sess := e.signInEmail(uniqueEmail("enroll"), root, false)
	h := newDev(t)
	hostID := certs.HostID(h.pub)
	body := map[string]any{"cert_sig": b64(ed25519.Sign(root.priv, certs.HostCert(hostID, h.noise, h.pub, root.id)))}
	kb, _ := json.Marshal(hostKeysBody(h, "enroll", root.id))
	_ = json.Unmarshal(kb, &body)
	st, out := e.do("POST", "/v1/hosts/enroll", bearer(sess), body)
	if st != 200 || out["host_id"] != hostID {
		t.Fatalf("enroll: %d %v", st, out)
	}
	_, hosts := e.do("GET", "/v1/hosts", bearer(sess), nil)
	if len(hosts["hosts"].([]any)) != 1 {
		t.Fatalf("hosts: %v", hosts)
	}
}

func TestHealthAndAASA(t *testing.T) {
	e := newEnv(t, func(c *config.Config) { c.AppleAppIDs = []string{"TEAMID.com.ultra.fondation.ios"} })
	if st, b := e.do("GET", "/healthz", "", nil); st != 200 || b["ok"] != true {
		t.Fatalf("healthz: %d", st)
	}
	_, a := e.do("GET", "/.well-known/apple-app-site-association", "", nil)
	if !strings.Contains(fmt.Sprint(a), "TEAMID.com.ultra.fondation.ios") {
		t.Fatalf("aasa: %v", a)
	}
	if st, _ := e.do("GET", "/v1/updates/stable/manifest.json", "", nil); st != 404 {
		t.Fatalf("updates without config: %d", st)
	}
}

func TestUpdatesRedirectToBlob(t *testing.T) {
	e := newEnv(t, func(c *config.Config) { c.UpdatesBaseURL = "https://example.blob.core.windows.net/updates" })
	req := httptest.NewRequest("GET", "/v1/updates/stable/manifest.json", nil)
	rec := httptest.NewRecorder()
	e.s.Handler().ServeHTTP(rec, req)
	if rec.Code != 302 || rec.Header().Get("Location") != "https://example.blob.core.windows.net/updates/stable/manifest.json" {
		t.Fatalf("redirect: %d %s", rec.Code, rec.Header().Get("Location"))
	}
	req = httptest.NewRequest("GET", "/v1/updates/stable/..%2Fsecret", nil)
	rec = httptest.NewRecorder()
	e.s.Handler().ServeHTTP(rec, req)
	if rec.Code == 302 {
		t.Fatalf("path escape redirected")
	}
}

func TestTestMailboxKeepsTestAddressesOnly(t *testing.T) {
	key := strings.Repeat("k", 40)
	e := newEnv(t, func(c *config.Config) {
		c.MailAllowlist = []string{"pending@invalid.invalid"}
		c.MailTestDomain = "fondation-test.invalid"
		c.MailTestKey = key
	})
	addr := strings.Split(uniqueEmail("probe"), "@")[0] + "@fondation-test.invalid"
	if st, _ := e.do("POST", "/v1/auth/email/start", "", map[string]string{"email": addr}); st != 202 {
		t.Fatalf("start: %d", st)
	}
	if files, _ := filepath.Glob(filepath.Join(e.mailDir, "*.eml")); len(files) != 0 {
		t.Fatal("a test address reached the real sender")
	}
	if st, _ := e.do("GET", "/v1/test/mailbox?email="+addr, "Bearer wrong", nil); st != 401 {
		t.Fatalf("wrong key: %d", st)
	}
	if st, _ := e.do("GET", "/v1/test/mailbox?email=someone@example.test", "Bearer "+key, nil); st != 400 {
		t.Fatalf("real address: %d", st)
	}
	st, body := e.do("GET", "/v1/test/mailbox?email="+addr, "Bearer "+key, nil)
	if st != 200 || !strings.Contains(body["text"].(string), "Or enter this code: ") {
		t.Fatalf("mailbox: %d %v", st, body)
	}
}

func TestTestMailboxOffByDefault(t *testing.T) {
	e := newEnv(t, nil)
	if st, _ := e.do("GET", "/v1/test/mailbox?email=a@fondation-test.invalid", "Bearer x", nil); st != 404 {
		t.Fatalf("mailbox reachable without test mode: %d", st)
	}
}

func TestProvidersHidesUnconfiguredGitHub(t *testing.T) {
	e := newEnv(t, func(c *config.Config) { c.GitHubClientID = "abc"; c.GitHubClientSecret = "not-configured" })
	st, body := e.do("GET", "/v1/auth/providers", "", nil)
	if st != 200 || body["github"] != false || body["email"] != true {
		t.Fatalf("providers: %d %v", st, body)
	}
	if st, _ := e.do("GET", "/v1/auth/github/start", "", nil); st != 503 {
		t.Fatalf("github start with placeholder secret: %d", st)
	}
}

func TestDeviceRenamesItself(t *testing.T) {
	e := newEnv(t, nil)
	d := newDev(t)
	_, sess := e.signInEmail(uniqueEmail("rename"), d, false)
	if st, b := e.do("POST", "/v1/devices/name", bearer(sess), map[string]string{"name": "  Alex's iPad  "}); st != 200 || b["name"] != "Alex's iPad" {
		t.Fatalf("rename: %d %v", st, b)
	}
	_, list := e.do("GET", "/v1/devices", bearer(sess), nil)
	devs, _ := list["devices"].([]any)
	if len(devs) != 1 || devs[0].(map[string]any)["name"] != "Alex's iPad" {
		t.Fatalf("list after rename: %v", list)
	}
	if st, _ := e.do("POST", "/v1/devices/name", bearer(sess), map[string]string{"name": "   "}); st != 400 {
		t.Fatalf("empty name accepted: %d", st)
	}
	if st, _ := e.do("POST", "/v1/devices/name", "", map[string]string{"name": "x"}); st != 401 {
		t.Fatalf("rename without a session: %d", st)
	}
}
