package apns

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/golang-jwt/jwt/v5"
)

// fakeAPNs is a TLS HTTP/2 server that answers like Apple's gateway.
type fakeAPNs struct {
	srv    *httptest.Server
	mu     sync.Mutex
	reqs   []*http.Request
	bodies [][]byte
	answer func(r *http.Request) (int, string)
}

func newFake(t *testing.T, answer func(r *http.Request) (int, string)) *fakeAPNs {
	f := &fakeAPNs{answer: answer}
	f.srv = httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b, _ := io.ReadAll(r.Body)
		f.mu.Lock()
		f.reqs = append(f.reqs, r)
		f.bodies = append(f.bodies, b)
		f.mu.Unlock()
		st, reason := 200, ""
		if f.answer != nil {
			st, reason = f.answer(r)
		}
		w.Header().Set("apns-id", "00000000-0000-0000-0000-000000000001")
		w.WriteHeader(st)
		if reason != "" {
			_ = json.NewEncoder(w).Encode(map[string]string{"reason": reason})
		}
	}))
	f.srv.EnableHTTP2 = true
	f.srv.StartTLS()
	t.Cleanup(f.srv.Close)
	return f
}

func testKey(t *testing.T) (*ecdsa.PrivateKey, string) {
	k, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	der, _ := x509.MarshalPKCS8PrivateKey(k)
	return k, string(pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der}))
}

func client(t *testing.T, pemKey string, prod, sandbox *fakeAPNs) *Client {
	c, err := New("KEY123", "TEAM456", "com.ultra.fondation.mobile", pemKey)
	if err != nil {
		t.Fatal(err)
	}
	// httptest servers share one certificate: this client trusts both fakes and negotiates
	// HTTP/2 like the real transport.
	c.HTTP = prod.srv.Client()
	c.ProductionURL = prod.srv.URL
	c.SandboxURL = sandbox.srv.URL
	return c
}

var tok = strings.Repeat("ab", 32)

func TestSendUsesHTTP2HeadersAndES256(t *testing.T) {
	k, pemKey := testKey(t)
	prod, sb := newFake(t, nil), newFake(t, nil)
	c := client(t, pemKey, prod, sb)
	exp := time.Unix(2_000_000_000, 0)
	res, err := c.Send(context.Background(), Notification{
		Token: tok, CollapseID: "finished:thr_a", Expiration: exp, Payload: []byte(`{"aps":{}}`),
	})
	if err != nil || !res.OK() || res.Sandbox {
		t.Fatalf("send: %+v %v", res, err)
	}
	if len(prod.reqs) != 1 || len(sb.reqs) != 0 {
		t.Fatalf("gateway: prod %d sandbox %d", len(prod.reqs), len(sb.reqs))
	}
	r := prod.reqs[0]
	if r.ProtoMajor != 2 {
		t.Fatalf("protocol %s, want HTTP/2", r.Proto)
	}
	want := map[string]string{
		"apns-topic": "com.ultra.fondation.mobile", "apns-push-type": "alert", "apns-priority": "10",
		"apns-collapse-id": "finished:thr_a", "apns-expiration": "2000000000",
	}
	for h, v := range want {
		if r.Header.Get(h) != v {
			t.Fatalf("%s = %q, want %q", h, r.Header.Get(h), v)
		}
	}
	if r.URL.Path != "/3/device/"+tok {
		t.Fatalf("path %s", r.URL.Path)
	}
	raw := strings.TrimPrefix(r.Header.Get("authorization"), "bearer ")
	jt, err := jwt.Parse(raw, func(*jwt.Token) (any, error) { return &k.PublicKey, nil }, jwt.WithValidMethods([]string{"ES256"}))
	if err != nil || jt.Header["kid"] != "KEY123" || jt.Claims.(jwt.MapClaims)["iss"] != "TEAM456" {
		t.Fatalf("jwt: %v", err)
	}
}

func TestProviderTokenIsReusedThenRenewed(t *testing.T) {
	_, pemKey := testKey(t)
	prod := newFake(t, nil)
	c := client(t, pemKey, prod, prod)
	now := time.Unix(1_700_000_000, 0)
	c.Now = func() time.Time { return now }
	send := func() string {
		if _, err := c.Send(context.Background(), Notification{Token: tok, Payload: []byte(`{}`)}); err != nil {
			t.Fatal(err)
		}
		return prod.reqs[len(prod.reqs)-1].Header.Get("authorization")
	}
	a := send()
	now = now.Add(30 * time.Minute)
	if b := send(); b != a {
		t.Fatal("token renewed before 50 minutes")
	}
	now = now.Add(25 * time.Minute)
	if b := send(); b == a {
		t.Fatal("token not renewed after 55 minutes")
	}
}

func TestExpiredProviderTokenRetriesOnceWithFreshToken(t *testing.T) {
	_, pemKey := testKey(t)
	n := 0
	prod := newFake(t, func(*http.Request) (int, string) {
		n++
		if n == 1 {
			return 403, "ExpiredProviderToken"
		}
		return 200, ""
	})
	c := client(t, pemKey, prod, prod)
	res, err := c.Send(context.Background(), Notification{Token: tok, Payload: []byte(`{}`)})
	if err != nil || !res.OK() || len(prod.reqs) != 2 {
		t.Fatalf("retry: %+v %v %d", res, err, len(prod.reqs))
	}
}

func TestUnregisteredIsGone(t *testing.T) {
	_, pemKey := testKey(t)
	prod := newFake(t, func(*http.Request) (int, string) { return 410, "Unregistered" })
	c := client(t, pemKey, prod, prod)
	res, err := c.Send(context.Background(), Notification{Token: tok, Payload: []byte(`{}`)})
	if err != nil || res.OK() || !res.Gone() || res.Reason != "Unregistered" {
		t.Fatalf("410: %+v %v", res, err)
	}
}

func TestBadDeviceTokenSwitchesGateway(t *testing.T) {
	_, pemKey := testKey(t)
	prod := newFake(t, func(*http.Request) (int, string) { return 400, "BadDeviceToken" })
	sb := newFake(t, nil)
	c := client(t, pemKey, prod, sb)
	res, err := c.Send(context.Background(), Notification{Token: tok, Payload: []byte(`{}`)})
	if err != nil || !res.OK() || !res.Sandbox || !res.Switched {
		t.Fatalf("switch: %+v %v", res, err)
	}
	// Both gateways refuse: the token is gone.
	sb.answer = func(*http.Request) (int, string) { return 400, "BadDeviceToken" }
	res, err = c.Send(context.Background(), Notification{Token: tok, Payload: []byte(`{}`)})
	if err != nil || res.OK() || !res.Gone() || res.Sandbox {
		t.Fatalf("both refuse: %+v %v", res, err)
	}
}

func TestLiveActivityTopicAndPriority(t *testing.T) {
	_, pemKey := testKey(t)
	prod := newFake(t, nil)
	c := client(t, pemKey, prod, prod)
	if _, err := c.Send(context.Background(), Notification{Token: tok, Type: TypeLiveActivity, Priority: 5, Payload: []byte(`{}`)}); err != nil {
		t.Fatal(err)
	}
	r := prod.reqs[0]
	if r.Header.Get("apns-topic") != "com.ultra.fondation.mobile.push-type.liveactivity" ||
		r.Header.Get("apns-push-type") != "liveactivity" || r.Header.Get("apns-priority") != "5" ||
		r.Header.Get("apns-collapse-id") != "" {
		t.Fatalf("headers: %v", r.Header)
	}
}

func TestParseKeyAcceptsPEMBase64AndEscapedNewlines(t *testing.T) {
	_, pemKey := testKey(t)
	for name, raw := range map[string]string{
		"pem":     pemKey,
		"base64":  base64.StdEncoding.EncodeToString([]byte(pemKey)),
		"escaped": strings.ReplaceAll(pemKey, "\n", `\n`),
	} {
		if _, err := ParseKey(raw); err != nil {
			t.Fatalf("%s: %v", name, err)
		}
	}
	if _, err := ParseKey("not a key"); err == nil {
		t.Fatal("garbage accepted")
	}
	if _, err := New("", "T", "x", pemKey); err == nil {
		t.Fatal("missing key id accepted")
	}
}
