package fcm

import (
	"crypto/rand"
	"crypto/rsa"
	"crypto/x509"
	"encoding/json"
	"encoding/pem"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"sync"
	"testing"
	"time"

	"github.com/golang-jwt/jwt/v5"
)

type fake struct {
	mu        sync.Mutex
	tokenHits int
	sends     []sent
	answer    func() (int, string)
	srv       *httptest.Server
	pub       *rsa.PublicKey
	t         *testing.T
}

type sent struct {
	path, auth string
	body       map[string]any
}

func newFake(t *testing.T) (*fake, *Client) {
	key, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	der, _ := x509.MarshalPKCS8PrivateKey(key)
	pemKey := string(pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der}))
	sa, _ := json.Marshal(map[string]string{"project_id": "demo-proj", "client_email": "svc@demo-proj.iam.gserviceaccount.com", "private_key": pemKey})
	f := &fake{pub: &key.PublicKey, t: t}
	f.srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b, _ := io.ReadAll(r.Body)
		f.mu.Lock()
		defer f.mu.Unlock()
		if r.URL.Path == "/token" {
			f.tokenHits++
			form, _ := url.ParseQuery(string(b))
			_, err := jwt.Parse(form.Get("assertion"), func(*jwt.Token) (any, error) { return f.pub, nil },
				jwt.WithValidMethods([]string{"RS256"}), jwt.WithTimeFunc(time.Now))
			if err != nil || form.Get("grant_type") != "urn:ietf:params:oauth:grant-type:jwt-bearer" {
				w.WriteHeader(400)
				return
			}
			_, _ = w.Write([]byte(`{"access_token":"at-1","expires_in":3600}`))
			return
		}
		var body map[string]any
		_ = json.Unmarshal(b, &body)
		f.sends = append(f.sends, sent{r.URL.Path, r.Header.Get("Authorization"), body})
		st, reason := 200, ""
		if f.answer != nil {
			st, reason = f.answer()
		}
		w.WriteHeader(st)
		if reason != "" {
			_, _ = w.Write([]byte(reason))
		}
	}))
	t.Cleanup(f.srv.Close)
	c, err := New(string(sa))
	if err != nil {
		t.Fatal(err)
	}
	c.TokenURL, c.SendURL, c.HTTP = f.srv.URL+"/token", f.srv.URL, f.srv.Client()
	return f, c
}

func TestFCMSendBuildsV1Request(t *testing.T) {
	f, c := newFake(t)
	res, err := c.Send(t.Context(), Message{Token: "tok", Title: "T", Body: "B", Data: map[string]string{"thread_id": "thr_1", "kind": "finished"}, HighPriority: true, ChannelID: "approvals"})
	if err != nil || !res.OK() {
		t.Fatalf("send: %v %+v", err, res)
	}
	s := f.sends[0]
	m := s.body["message"].(map[string]any)
	if s.path != "/v1/projects/demo-proj/messages:send" || s.auth != "Bearer at-1" || m["token"] != "tok" ||
		m["data"].(map[string]any)["thread_id"] != "thr_1" || m["notification"].(map[string]any)["title"] != "T" ||
		m["android"].(map[string]any)["priority"] != "HIGH" ||
		m["android"].(map[string]any)["notification"].(map[string]any)["channel_id"] != "approvals" {
		t.Fatalf("request: %+v", s)
	}
}

func TestFCMTokenCachedUntilExpiry(t *testing.T) {
	f, c := newFake(t)
	now := time.Now()
	c.Now = func() time.Time { return now }
	for range 3 {
		if _, err := c.Send(t.Context(), Message{Token: "t"}); err != nil {
			t.Fatal(err)
		}
	}
	if f.tokenHits != 1 {
		t.Fatalf("token fetched %d times", f.tokenHits)
	}
	now = now.Add(3600*time.Second - 30*time.Second) // inside the last minute
	if _, err := c.Send(t.Context(), Message{Token: "t"}); err != nil || f.tokenHits != 2 {
		t.Fatalf("expected renewal: %v hits=%d", err, f.tokenHits)
	}
}

func TestFCMUnregisteredIsGone(t *testing.T) {
	f, c := newFake(t)
	f.answer = func() (int, string) {
		return 404, `{"error":{"code":404,"status":"NOT_FOUND","details":[{"errorCode":"UNREGISTERED"}]}}`
	}
	res, err := c.Send(t.Context(), Message{Token: "t"})
	if err != nil || !res.Gone() || res.OK() || res.Reason != "UNREGISTERED" {
		t.Fatalf("%v %+v", err, res)
	}
	f.answer = func() (int, string) { return 400, `{"error":{"status":"INVALID_ARGUMENT"}}` }
	if res, _ := c.Send(t.Context(), Message{Token: "t"}); res.Gone() || res.Reason != "INVALID_ARGUMENT" {
		t.Fatalf("%+v", res)
	}
}

func TestFCMRejectsBadServiceAccount(t *testing.T) {
	for _, in := range []string{"", "{}", `{"project_id":"p","client_email":"e","private_key":"nope"}`} {
		if _, err := New(in); err == nil {
			t.Fatalf("accepted %q", in)
		}
	}
}
