// Package fcm sends notifications through Firebase Cloud Messaging (HTTP v1 API).
//
// Authentication is a Google service account: a JWT signed with its RSA key (RS256) is
// exchanged for a short-lived OAuth2 access token, cached until one minute before it expires.
package fcm

import (
	"bytes"
	"context"
	"crypto/rsa"
	"crypto/x509"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"

	"github.com/golang-jwt/jwt/v5"
)

const (
	// Scope is the OAuth2 scope FCM requires.
	Scope = "https://www.googleapis.com/auth/firebase.messaging"
	// DefaultSendURL is the FCM host; the project path is appended.
	DefaultSendURL  = "https://fcm.googleapis.com"
	defaultTokenURL = "https://oauth2.googleapis.com/token"
	// tokenMargin: an access token is renewed this long before it expires.
	tokenMargin = time.Minute
)

// Message is one notification for one registration token.
type Message struct {
	Token, Title, Body string
	Data               map[string]string
	// HighPriority wakes a sleeping phone (alerts that need an answer).
	HighPriority bool
	// ChannelID is the Android notification channel used when the system shows the message.
	ChannelID string
	// TTL is how long FCM keeps trying an offline phone (android.ttl); zero keeps FCM's default.
	TTL time.Duration
	// CollapseKey becomes android.collapse_key and the notification tag, so a repeat replaces
	// the earlier notification instead of stacking. Empty means no collapsing.
	CollapseKey string
	// Silent asks the phone not to ring (quiet hours): low notification priority, no default sound.
	Silent bool
}

// Result is FCM's answer to one send.
type Result struct {
	Status int
	// Reason is the FcmError errorCode when FCM gave one, else the google.rpc.Status status.
	Reason string
	// ErrorCode is the errorCode of the FcmError detail (UNREGISTERED, INVALID_ARGUMENT...), if any.
	ErrorCode string
}

// OK reports a delivered message.
func (r Result) OK() bool { return r.Status == http.StatusOK }

// Gone reports a token that will never work again (app removed): only an FcmError detail
// with errorCode UNREGISTERED. A bare 404 (a wrong project path, for example) is not Gone.
func (r Result) Gone() bool { return r.ErrorCode == "UNREGISTERED" }

// Client is safe for concurrent use.
type Client struct {
	project, email string
	key            *rsa.PrivateKey

	// TokenURL is the OAuth2 token endpoint and SendURL the FCM host (tests point them at a fake).
	TokenURL string
	SendURL  string
	HTTP     *http.Client
	Now      func() time.Time

	mu      sync.Mutex
	access  string
	expires time.Time
}

type serviceAccount struct {
	ProjectID   string `json:"project_id"`
	ClientEmail string `json:"client_email"`
	PrivateKey  string `json:"private_key"`
	TokenURI    string `json:"token_uri"`
}

// New reads a service account JSON file's content.
func New(serviceAccountJSON string) (*Client, error) {
	var sa serviceAccount
	if err := json.Unmarshal([]byte(serviceAccountJSON), &sa); err != nil {
		return nil, errors.New("fcm service account: not valid JSON")
	}
	if sa.ProjectID == "" || sa.ClientEmail == "" || sa.PrivateKey == "" {
		return nil, errors.New("fcm service account: project_id, client_email and private_key are required")
	}
	block, _ := pem.Decode([]byte(sa.PrivateKey))
	if block == nil {
		return nil, errors.New("fcm service account: no PEM block in private_key")
	}
	parsed, err := x509.ParsePKCS8PrivateKey(block.Bytes)
	if err != nil {
		return nil, fmt.Errorf("fcm service account: %w", err)
	}
	key, ok := parsed.(*rsa.PrivateKey)
	if !ok {
		return nil, errors.New("fcm service account: private_key is not RSA")
	}
	tokenURL := sa.TokenURI
	if tokenURL == "" {
		tokenURL = defaultTokenURL
	}
	return &Client{
		project: sa.ProjectID, email: sa.ClientEmail, key: key,
		TokenURL: tokenURL, SendURL: DefaultSendURL,
		HTTP: &http.Client{Timeout: 15 * time.Second}, Now: time.Now,
	}, nil
}

// Project is the Firebase project id.
func (c *Client) Project() string { return c.project }

func (c *Client) bearer(ctx context.Context, force bool) (string, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	now := c.Now()
	if !force && c.access != "" && now.Before(c.expires.Add(-tokenMargin)) {
		return c.access, nil
	}
	assertion, err := jwt.NewWithClaims(jwt.SigningMethodRS256, jwt.MapClaims{
		"iss": c.email, "scope": Scope, "aud": c.TokenURL,
		"iat": now.Unix(), "exp": now.Add(time.Hour).Unix(),
	}).SignedString(c.key)
	if err != nil {
		return "", fmt.Errorf("fcm sign assertion: %w", err)
	}
	form := url.Values{"grant_type": {"urn:ietf:params:oauth:grant-type:jwt-bearer"}, "assertion": {assertion}}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.TokenURL, strings.NewReader(form.Encode()))
	if err != nil {
		return "", err
	}
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	resp, err := c.HTTP.Do(req)
	if err != nil {
		return "", fmt.Errorf("fcm token request: %w", err)
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<16))
	var out struct {
		AccessToken string `json:"access_token"`
		ExpiresIn   int    `json:"expires_in"`
	}
	if resp.StatusCode != http.StatusOK || json.Unmarshal(body, &out) != nil || out.AccessToken == "" {
		return "", fmt.Errorf("fcm token request refused: status %d", resp.StatusCode)
	}
	if out.ExpiresIn <= 0 {
		out.ExpiresIn = 3600
	}
	c.access, c.expires = out.AccessToken, now.Add(time.Duration(out.ExpiresIn)*time.Second)
	return c.access, nil
}

// Send delivers m. A refused message is a Result, not an error; errors are transport or
// credential failures.
func (c *Client) Send(ctx context.Context, m Message) (Result, error) {
	res, err := c.sendOnce(ctx, m, false)
	if err == nil && res.Status == http.StatusUnauthorized {
		// The cached token was revoked: renew once.
		return c.sendOnce(ctx, m, true)
	}
	return res, err
}

func (c *Client) sendOnce(ctx context.Context, m Message, renew bool) (Result, error) {
	access, err := c.bearer(ctx, renew)
	if err != nil {
		return Result{}, err
	}
	msg := map[string]any{
		"token":        m.Token,
		"notification": map[string]string{"title": m.Title, "body": m.Body},
	}
	if len(m.Data) > 0 {
		msg["data"] = m.Data
	}
	prio := "NORMAL"
	if m.HighPriority {
		prio = "HIGH"
	}
	android := map[string]any{"priority": prio}
	if m.TTL > 0 {
		android["ttl"] = fmt.Sprintf("%ds", int64(m.TTL/time.Second))
	}
	note := map[string]any{}
	if m.ChannelID != "" {
		note["channel_id"] = m.ChannelID
	}
	if m.CollapseKey != "" {
		android["collapse_key"] = m.CollapseKey
		note["tag"] = m.CollapseKey
	}
	if m.Silent {
		note["notification_priority"] = "PRIORITY_LOW"
		note["default_sound"] = false
	}
	if len(note) > 0 {
		android["notification"] = note
	}
	msg["android"] = android
	payload, _ := json.Marshal(map[string]any{"message": msg})
	endpoint := strings.TrimRight(c.SendURL, "/") + "/v1/projects/" + url.PathEscape(c.project) + "/messages:send"
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(payload))
	if err != nil {
		return Result{}, err
	}
	req.Header.Set("Authorization", "Bearer "+access)
	req.Header.Set("Content-Type", "application/json")
	resp, err := c.HTTP.Do(req)
	if err != nil {
		return Result{}, fmt.Errorf("fcm send: %w", err)
	}
	defer resp.Body.Close()
	res := Result{Status: resp.StatusCode}
	if resp.StatusCode != http.StatusOK {
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<16))
		res.ErrorCode, res.Reason = parseError(body)
	}
	return res, nil
}

// fcmErrorType is the details[] entry of a v1 error that carries the FCM errorCode.
const fcmErrorType = "type.googleapis.com/google.firebase.fcm.v1.FcmError"

// parseError reads a google.rpc.Status error body: code is the errorCode of its FcmError
// detail (UNREGISTERED, INVALID_ARGUMENT...), reason that code or else the overall status.
func parseError(body []byte) (code, reason string) {
	var e struct {
		Error struct {
			Status  string `json:"status"`
			Details []struct {
				Type      string `json:"@type"`
				ErrorCode string `json:"errorCode"`
			} `json:"details"`
		} `json:"error"`
	}
	if json.Unmarshal(body, &e) != nil {
		return "", ""
	}
	for _, d := range e.Error.Details {
		if d.Type == fcmErrorType && d.ErrorCode != "" {
			return d.ErrorCode, d.ErrorCode
		}
	}
	return "", e.Error.Status
}
