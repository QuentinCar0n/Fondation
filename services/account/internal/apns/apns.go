// Package apns sends notifications through Apple Push Notification service with token-based
// authentication (a .p8 key, ES256 provider token) over HTTP/2.
//
// One Client serves both environments: every device token says whether it came from a
// development build (sandbox gateway) or a TestFlight / App Store build (production gateway).
// A token sent to the wrong gateway answers 400 BadDeviceToken; Send then tries the other
// gateway once and reports the switch, so the caller can store the right environment.
package apns

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/golang-jwt/jwt/v5"
)

const (
	ProductionURL = "https://api.push.apple.com"
	SandboxURL    = "https://api.sandbox.push.apple.com"
	// tokenRenewal: Apple refuses a provider token older than one hour and throttles renewals
	// more often than every 20 minutes.
	tokenRenewal = 50 * time.Minute
)

// Push types used by Fondation.
const (
	TypeAlert        = "alert"
	TypeLiveActivity = "liveactivity"
)

// Client is safe for concurrent use.
type Client struct {
	keyID, teamID, topic string
	key                  *ecdsa.PrivateKey

	// ProductionURL and SandboxURL are the gateways (tests point them at a fake server).
	ProductionURL, SandboxURL string
	HTTP                      *http.Client
	Now                       func() time.Time

	mu    sync.Mutex
	jwt   string
	jwtAt time.Time
}

// ParseKey reads the .p8 key: PEM text, or the same PEM encoded in base64 (handy for a
// single-line secret).
func ParseKey(raw string) (*ecdsa.PrivateKey, error) {
	text := strings.TrimSpace(raw)
	if !strings.Contains(text, "PRIVATE KEY") {
		if dec, err := base64.StdEncoding.DecodeString(text); err == nil {
			text = string(dec)
		}
	}
	// A secret pasted on one line keeps literal "\n" sequences.
	text = strings.ReplaceAll(text, `\n`, "\n")
	block, _ := pem.Decode([]byte(text))
	if block == nil {
		return nil, errors.New("apns key: no PEM block")
	}
	k, err := x509.ParsePKCS8PrivateKey(block.Bytes)
	if err != nil {
		return nil, fmt.Errorf("apns key: %w", err)
	}
	ec, ok := k.(*ecdsa.PrivateKey)
	if !ok {
		return nil, errors.New("apns key: not an EC key")
	}
	return ec, nil
}

// New builds a client for the app whose bundle id is topic.
func New(keyID, teamID, topic, rawKey string) (*Client, error) {
	if keyID == "" || teamID == "" || topic == "" {
		return nil, errors.New("apns: key id, team id and topic are required")
	}
	k, err := ParseKey(rawKey)
	if err != nil {
		return nil, err
	}
	tr := &http.Transport{
		ForceAttemptHTTP2:   true,
		TLSClientConfig:     &tls.Config{MinVersion: tls.VersionTLS12},
		MaxIdleConnsPerHost: 4,
		IdleConnTimeout:     5 * time.Minute,
	}
	return &Client{
		keyID: keyID, teamID: teamID, topic: topic, key: k,
		ProductionURL: ProductionURL, SandboxURL: SandboxURL,
		HTTP: &http.Client{Transport: tr, Timeout: 15 * time.Second},
		Now:  time.Now,
	}, nil
}

// Topic is the bundle id the client sends for.
func (c *Client) Topic() string { return c.topic }

// bearer returns the provider token, renewed every 50 minutes, or at once when force is set
// (Apple answered ExpiredProviderToken).
func (c *Client) bearer(force bool) (string, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	now := c.Now()
	if !force && c.jwt != "" && now.Sub(c.jwtAt) < tokenRenewal {
		return c.jwt, nil
	}
	t := jwt.NewWithClaims(jwt.SigningMethodES256, jwt.MapClaims{"iss": c.teamID, "iat": now.Unix()})
	t.Header["kid"] = c.keyID
	s, err := t.SignedString(c.key)
	if err != nil {
		return "", err
	}
	c.jwt, c.jwtAt = s, now
	return s, nil
}

// Notification is one push to one device token.
type Notification struct {
	Token   string
	Sandbox bool
	// Type is TypeAlert (default) or TypeLiveActivity.
	Type string
	// CollapseID replaces an earlier notification with the same id (at most 64 bytes).
	CollapseID string
	// Priority 10 (immediate) or 5 (power considerate). 0 means 10.
	Priority int
	// Expiration: until when Apple keeps trying an offline device. Zero means try once.
	Expiration time.Time
	Payload    []byte
}

// Result is Apple's answer.
type Result struct {
	Status int
	Reason string
	// Sandbox is the gateway that answered last (differs from the request after a switch).
	Sandbox bool
	// Switched is true when the token only worked on the other gateway.
	Switched bool
}

// OK reports a delivered notification.
func (r Result) OK() bool { return r.Status == http.StatusOK }

// Gone reports a token that will never work again: the app was removed (410 Unregistered),
// or the token is not one of this app's (BadDeviceToken on both gateways,
// DeviceTokenNotForTopic). The caller deletes it.
func (r Result) Gone() bool {
	if r.Status == http.StatusGone {
		return true
	}
	return r.Status == http.StatusBadRequest && (r.Reason == "BadDeviceToken" || r.Reason == "DeviceTokenNotForTopic")
}

// Send delivers n. An error is a transport failure (no answer from Apple).
func (c *Client) Send(ctx context.Context, n Notification) (Result, error) {
	res, err := c.sendOnce(ctx, n, false)
	if err != nil {
		return res, err
	}
	if res.Status == http.StatusForbidden && res.Reason == "ExpiredProviderToken" {
		if res, err = c.sendOnce(ctx, n, true); err != nil {
			return res, err
		}
	}
	if res.Status == http.StatusBadRequest && res.Reason == "BadDeviceToken" {
		other := n
		other.Sandbox = !n.Sandbox
		alt, err := c.sendOnce(ctx, other, false)
		if err == nil && alt.OK() {
			alt.Switched = true
			return alt, nil
		}
	}
	return res, nil
}

func (c *Client) sendOnce(ctx context.Context, n Notification, renew bool) (Result, error) {
	res := Result{Sandbox: n.Sandbox}
	tok, err := c.bearer(renew)
	if err != nil {
		return res, err
	}
	base := c.ProductionURL
	if n.Sandbox {
		base = c.SandboxURL
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, base+"/3/device/"+n.Token, bytes.NewReader(n.Payload))
	if err != nil {
		return res, err
	}
	pushType := n.Type
	if pushType == "" {
		pushType = TypeAlert
	}
	topic := c.topic
	if pushType == TypeLiveActivity {
		topic += ".push-type.liveactivity"
	}
	prio := n.Priority
	if prio == 0 {
		prio = 10
	}
	req.Header.Set("authorization", "bearer "+tok)
	req.Header.Set("apns-topic", topic)
	req.Header.Set("apns-push-type", pushType)
	req.Header.Set("apns-priority", strconv.Itoa(prio))
	req.Header.Set("content-type", "application/json")
	exp := int64(0)
	if !n.Expiration.IsZero() {
		exp = n.Expiration.Unix()
	}
	req.Header.Set("apns-expiration", strconv.FormatInt(exp, 10))
	if n.CollapseID != "" {
		req.Header.Set("apns-collapse-id", n.CollapseID)
	}
	resp, err := c.HTTP.Do(req)
	if err != nil {
		return res, err
	}
	defer resp.Body.Close()
	res.Status = resp.StatusCode
	if resp.StatusCode != http.StatusOK {
		var body struct {
			Reason string `json:"reason"`
		}
		b, _ := io.ReadAll(io.LimitReader(resp.Body, 1024))
		_ = json.Unmarshal(b, &body)
		res.Reason = body.Reason
	} else {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 1024))
	}
	return res, nil
}
