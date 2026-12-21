// Package config reads the service configuration from the environment.
package config

import (
	"crypto/ed25519"
	"encoding/base64"
	"errors"
	"fmt"
	"os"
	"strconv"
	"strings"
	"time"
)

// Config is the whole service configuration. Secrets come from the environment, which
// Azure Container Apps fills from Key Vault references; nothing secret is in the image.
type Config struct {
	Env                string
	Version            string
	Addr               string
	DatabaseURL        string
	PublicURL          string // https://account.example, used in magic links and the WebAuthn origin
	AppScheme          string // fondation, for deep links back into the apps
	TokenKey           ed25519.PrivateKey
	TokenKeyID         string
	AccessTTL          time.Duration
	RefreshTTL         time.Duration
	MagicTTL           time.Duration
	MailDir            string // dev: write e-mails as .eml files here instead of sending
	ACSConnection      string // prod: Azure Communication Services connection string (Key Vault)
	MailFrom           string
	MailAllowlist      []string // when set, magic links go only to these addresses (test phase)
	AppleJWKSURL       string
	AppleAudience      []string // bundle ids and the Services ID
	GitHubClientID     string
	GitHubClientSecret string
	GitHubAuthorizeURL string
	GitHubTokenURL     string
	GitHubAPIURL       string
	WebAuthnRPID       string
	WebAuthnOrigins    []string
	TrustProxy         bool     // read X-Forwarded-For (Azure ingress)
	AppleAppIDs        []string // TEAMID.bundle for apple-app-site-association
	UpdatesBaseURL     string   // public Blob container holding the fondationd update manifest and artifacts (not wired yet)
	MailTestDomain     string   // explicit test mode: addresses at this domain are kept in memory, never sent
	MailTestKey        string   // bearer key for GET /v1/test/mailbox (Key Vault); test mode is off unless both are set
	MetricsToken       string   // bearer key for GET /metrics; empty keeps /metrics open (scrape from inside the environment only)

	// Fondation Connect (host spaces, held webhooks, activity push).
	MaxHostsPerAccount    int           // machines linked at once per account; 0 means the default
	WebhookTTL            time.Duration // how long a webhook request waits for an offline machine
	WebhookMaxBody        int           // bytes per webhook request body
	WebhookMaxQueued      int           // requests kept per machine
	APNsKeyID             string        // APNs token auth (.p8): key id, team id and key must be set, or push stays off
	APNsTeamID            string
	APNsTopic             string // bundle id of the iOS app (default com.ultra.fondation.mobile)
	APNsPrivateKey        string // the .p8 key: PEM, or PEM in base64 (APNS_KEY_P8, Key Vault)
	FCMServiceAccountJSON string // Firebase service account JSON (FCM_SERVICE_ACCOUNT_JSON, Key Vault); empty keeps FCM off
}

// DefaultAPNsTopic is the bundle id of FondationMobile.
const DefaultAPNsTopic = "com.ultra.fondation.mobile"

// Default Fondation Connect limits.
const (
	DefaultMaxHosts         = 10
	DefaultWebhookTTL       = 24 * time.Hour
	DefaultWebhookMaxBody   = 256 * 1024
	DefaultWebhookMaxQueued = 500
)

// HostLimit is the number of machines an account may link at once.
func (c Config) HostLimit() int {
	if c.MaxHostsPerAccount > 0 {
		return c.MaxHostsPerAccount
	}
	return DefaultMaxHosts
}

// WebhookLimits returns the hold time, body size and queue length, defaults filled in.
func (c Config) WebhookLimits() (time.Duration, int, int) {
	ttl, body, queued := c.WebhookTTL, c.WebhookMaxBody, c.WebhookMaxQueued
	if ttl <= 0 {
		ttl = DefaultWebhookTTL
	}
	if body <= 0 {
		body = DefaultWebhookMaxBody
	}
	if queued <= 0 {
		queued = DefaultWebhookMaxQueued
	}
	return ttl, body, queued
}

// PushEnabled reports whether APNs or FCM is configured (credentials are parsed at start-up).
func (c Config) PushEnabled() bool { return c.APNsEnabled() || c.FCMEnabled() }

// FCMEnabled reports whether a Firebase service account is set.
func (c Config) FCMEnabled() bool { return strings.TrimSpace(c.FCMServiceAccountJSON) != "" }

// APNsEnabled reports whether the APNs key settings are all set.
func (c Config) APNsEnabled() bool {
	return c.APNsKeyID != "" && c.APNsTeamID != "" && c.APNsTopic != "" && strings.TrimSpace(c.APNsPrivateKey) != ""
}

func intEnv(key string, def int) int {
	if n, err := strconv.Atoi(env(key, "")); err == nil && n > 0 {
		return n
	}
	return def
}

// GitHubEnabled reports whether GitHub sign-in is fully configured. The Key Vault secret
// holds the placeholder "not-configured" until an OAuth App exists.
func (c Config) GitHubEnabled() bool {
	return c.GitHubClientID != "" && c.GitHubClientSecret != "" && c.GitHubClientSecret != "not-configured"
}

// MailTestEnabled reports whether the explicit test mailbox is on.
func (c Config) MailTestEnabled() bool { return c.MailTestDomain != "" && len(c.MailTestKey) >= 32 }

func env(key, def string) string {
	if v := strings.TrimSpace(os.Getenv(key)); v != "" {
		return v
	}
	return def
}

func list(key, def string) []string {
	var out []string
	for _, p := range strings.Split(env(key, def), ",") {
		if p = strings.TrimSpace(p); p != "" {
			out = append(out, p)
		}
	}
	return out
}

// Load reads and validates the configuration.
func Load() (Config, error) {
	c := Config{
		Env:                env("APP_ENV", "dev"),
		Version:            env("APP_VERSION", "dev"),
		Addr:               env("ADDR", ":8080"),
		DatabaseURL:        env("DATABASE_URL", ""),
		PublicURL:          strings.TrimRight(env("PUBLIC_URL", "http://127.0.0.1:8080"), "/"),
		AppScheme:          env("APP_SCHEME", "fondation"),
		TokenKeyID:         env("TOKEN_KEY_ID", "k1"),
		AccessTTL:          10 * time.Minute,
		RefreshTTL:         30 * 24 * time.Hour,
		MagicTTL:           15 * time.Minute,
		MailDir:            env("MAIL_DIR", ""),
		ACSConnection:      env("ACS_CONNECTION_STRING", ""),
		MailFrom:           env("MAIL_FROM", "DoNotReply@localhost"),
		MailAllowlist:      list("MAIL_ALLOWLIST", ""),
		AppleJWKSURL:       env("APPLE_JWKS_URL", "https://appleid.apple.com/auth/keys"),
		AppleAudience:      list("APPLE_AUDIENCE", "com.ultra.fondation.mobile,com.ultra.fondation.mac"),
		GitHubClientID:     env("GITHUB_CLIENT_ID", ""),
		GitHubClientSecret: env("GITHUB_CLIENT_SECRET", ""),
		GitHubAuthorizeURL: env("GITHUB_AUTHORIZE_URL", "https://github.com/login/oauth/authorize"),
		GitHubTokenURL:     env("GITHUB_TOKEN_URL", "https://github.com/login/oauth/access_token"),
		GitHubAPIURL:       strings.TrimRight(env("GITHUB_API_URL", "https://api.github.com"), "/"),
		WebAuthnRPID:       env("WEBAUTHN_RP_ID", "localhost"),
		WebAuthnOrigins:    list("WEBAUTHN_ORIGINS", "http://localhost:8080"),
		TrustProxy:         env("TRUST_PROXY", "false") == "true",
		AppleAppIDs:        list("APPLE_APP_IDS", ""),
		UpdatesBaseURL:     strings.TrimRight(env("UPDATES_BASE_URL", ""), "/"),
		MailTestDomain:     strings.ToLower(strings.TrimPrefix(env("MAIL_TEST_DOMAIN", ""), "@")),
		MailTestKey:        env("MAIL_TEST_KEY", ""),
		MetricsToken:       env("METRICS_TOKEN", ""),
		MaxHostsPerAccount: intEnv("MAX_HOSTS_PER_ACCOUNT", DefaultMaxHosts),
		WebhookTTL:         time.Duration(intEnv("WEBHOOK_TTL_SECONDS", int(DefaultWebhookTTL/time.Second))) * time.Second,
		WebhookMaxBody:     intEnv("WEBHOOK_MAX_BODY", DefaultWebhookMaxBody),
		WebhookMaxQueued:   intEnv("WEBHOOK_MAX_QUEUED", DefaultWebhookMaxQueued),
		APNsKeyID:          env("APNS_KEY_ID", ""),
		APNsTeamID:         env("APNS_TEAM_ID", ""),
		APNsTopic:          env("APNS_TOPIC", DefaultAPNsTopic),
		// APNS_KEY_P8 is the documented name; APNS_PRIVATE_KEY is kept for older setups.
		APNsPrivateKey:        env("APNS_KEY_P8", env("APNS_PRIVATE_KEY", "")),
		FCMServiceAccountJSON: env("FCM_SERVICE_ACCOUNT_JSON", ""),
	}
	if c.DatabaseURL == "" {
		return c, errors.New("DATABASE_URL is required")
	}
	seed := env("TOKEN_SIGNING_KEY", "")
	if seed == "" {
		return c, errors.New("TOKEN_SIGNING_KEY is required (base64 of a 32-byte Ed25519 seed)")
	}
	raw, err := base64.StdEncoding.DecodeString(seed)
	if err != nil || len(raw) != ed25519.SeedSize {
		return c, fmt.Errorf("TOKEN_SIGNING_KEY must be base64 of %d bytes", ed25519.SeedSize)
	}
	c.TokenKey = ed25519.NewKeyFromSeed(raw)
	if c.Env == "prod" && c.MailDir != "" {
		return c, errors.New("MAIL_DIR is a development sink and is refused in prod")
	}
	return c, nil
}
