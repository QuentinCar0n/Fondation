package relay

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/gorilla/websocket"
	"github.com/rs/zerolog"
)

const (
	testHost  = "host_0123456789abcdef01234567"
	testToken = "g1." + testHost + ".gs0123456789abcdef.abcdefghijklmnopqrstuvwxyzABCDEF.0123456789abcdefghijkl"
)

func newGuestRelay(t *testing.T) (*Hub, *httptest.Server) {
	h := NewHub(fakeAuth{}, zerolog.Nop())
	mux := http.NewServeMux()
	mux.HandleFunc("GET /v1/relay/host", h.ServeHost)
	RegisterGuestRoutes(mux, h, func(r *http.Request) string {
		host, _, _ := net.SplitHostPort(r.RemoteAddr)
		return host
	})
	srv := httptest.NewServer(mux)
	t.Cleanup(srv.Close)
	return h, srv
}

type guestReq struct {
	Type, ID, Op, Token, Session string
	Body                         map[string]any
}

// fakeDaemon answers guest_req frames like fondation-remote/src/guest_share.rs.
func fakeDaemon(t *testing.T, ws *websocket.Conn, answer func(guestReq) (status int, ct, name, session string, body []byte)) {
	t.Helper()
	go func() {
		for {
			_, msg, err := ws.ReadMessage()
			if err != nil {
				return
			}
			var q guestReq
			if json.Unmarshal(msg, &q) != nil || q.Type != "guest_req" {
				continue
			}
			status, ct, name, session, body := answer(q)
			const chunk = 36 * 1024
			parts := (len(body) + chunk - 1) / chunk
			if parts == 0 {
				parts = 1
			}
			for i := 0; i < parts; i++ {
				end := min((i+1)*chunk, len(body))
				f := map[string]any{"type": "guest_res", "id": q.ID, "part": i, "last": i == parts-1,
					"body": base64.StdEncoding.EncodeToString(body[min(i*chunk, len(body)):end])}
				if i == 0 {
					f["status"], f["content_type"], f["file_name"], f["session"] = status, ct, name, session
				}
				b, _ := json.Marshal(f)
				if ws.WriteMessage(websocket.TextMessage, b) != nil {
					return
				}
			}
		}
	}()
}

func TestGuestPageIsLockedDown(t *testing.T) {
	_, srv := newGuestRelay(t)
	resp, err := http.Get(srv.URL + "/g/" + testToken)
	if err != nil {
		t.Fatal(err)
	}
	body, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if resp.StatusCode != 200 || !bytes.Contains(body, []byte("/g/_/guest.js")) {
		t.Fatalf("page: %d %s", resp.StatusCode, body)
	}
	for k, want := range map[string]string{
		"Referrer-Policy":         "no-referrer",
		"X-Frame-Options":         "DENY",
		"Cache-Control":           "no-store",
		"Content-Security-Policy": "default-src 'none'; script-src 'self'",
	} {
		if !strings.Contains(resp.Header.Get(k), want) {
			t.Fatalf("%s = %q", k, resp.Header.Get(k))
		}
	}
	// The page never carries the token or any thread data: it fetches them.
	if bytes.Contains(body, []byte(testHost)) {
		t.Fatal("page echoes the token")
	}
	js, _ := http.Get(srv.URL + "/g/_/guest.js")
	if js.StatusCode != 200 || !strings.HasPrefix(js.Header.Get("Content-Type"), "text/javascript") {
		t.Fatalf("script: %d %s", js.StatusCode, js.Header.Get("Content-Type"))
	}
	js.Body.Close()
	if r, _ := http.Get(srv.URL + "/g/_/..%2Frelay.go"); r.StatusCode != 404 {
		t.Fatalf("static escape: %d", r.StatusCode)
	}
}

func TestGuestCallsReachOnlyTheirHost(t *testing.T) {
	_, srv := newGuestRelay(t)
	// Malformed links never reach a host.
	if r, _ := http.Get(srv.URL + "/g/not-a-token/api/session"); r.StatusCode != 403 {
		t.Fatalf("malformed: %d", r.StatusCode)
	}
	// A well-formed link for a machine that is not connected.
	if r, _ := http.Get(srv.URL + "/g/" + testToken + "/api/session"); r.StatusCode != 503 {
		t.Fatalf("offline: %d", r.StatusCode)
	}

	host := dial(t, srv.URL, "/v1/relay/host", testHost)
	defer host.Close()
	// Another machine of the relay tries to answer calls meant for testHost.
	intruder := dial(t, srv.URL, "/v1/relay/host", "host_ffffffffffffffffffffffff")
	defer intruder.Close()
	seen := make(chan guestReq, 8)
	fakeDaemon(t, host, func(q guestReq) (int, string, string, string, []byte) {
		seen <- q
		switch q.Op {
		case "session":
			if q.Session == "s3cret" {
				return 200, "application/json", "", "", []byte(`{"joined":true}`)
			}
			return 401, "application/json", "", "", []byte(`{"reason":"no_session"}`)
		case "redeem":
			return 200, "application/json", "", "s3cret", []byte(`{"joined":true}`)
		case "file":
			if q.Body["id"] == "svg" {
				return 200, "image/svg+xml", "x.svg", "", []byte("<svg onload=alert(1)>")
			}
			return 200, "image/png", "a.png", "", bytes.Repeat([]byte{7}, 100_000)
		}
		return 400, "application/json", "", "", []byte(`{}`)
	})
	go func() {
		// The intruder forges answers for every id it could guess; none may land.
		for i := 0; i < 50; i++ {
			b, _ := json.Marshal(map[string]any{"type": "guest_res", "id": "x", "part": 0, "last": true, "status": 200, "body": ""})
			_ = intruder.WriteMessage(websocket.TextMessage, b)
			time.Sleep(5 * time.Millisecond)
		}
	}()

	r, _ := http.Get(srv.URL + "/g/" + testToken + "/api/session")
	if r.StatusCode != 401 {
		t.Fatalf("session without cookie: %d", r.StatusCode)
	}
	q := <-seen
	if q.Token != testToken || q.Session != "" {
		t.Fatalf("forwarded: %+v", q)
	}

	// Joining sets the session cookie, scoped to this link, never readable by scripts.
	req, _ := http.NewRequest("POST", srv.URL+"/g/"+testToken+"/api/redeem", strings.NewReader(`{"name":"Ada"}`))
	req.Header.Set("Content-Type", "application/json")
	r, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	body, _ := io.ReadAll(r.Body)
	r.Body.Close()
	if r.StatusCode != 200 || bytes.Contains(body, []byte("s3cret")) {
		t.Fatalf("redeem: %d %s", r.StatusCode, body)
	}
	if q := <-seen; q.Op != "redeem" || q.Body["name"] != "Ada" {
		t.Fatalf("redeem forwarded: %+v", q)
	}
	c := r.Cookies()
	if len(c) != 1 || c[0].Value != "s3cret" || !c[0].HttpOnly || c[0].SameSite != http.SameSiteStrictMode || c[0].Path != "/g/"+testToken {
		t.Fatalf("cookie: %+v", c)
	}
	req, _ = http.NewRequest("GET", srv.URL+"/g/"+testToken+"/api/session", nil)
	req.AddCookie(c[0])
	if r, _ := http.DefaultClient.Do(req); r.StatusCode != 200 {
		t.Fatalf("session with cookie: %d", r.StatusCode)
	}
	<-seen

	// A file larger than one frame comes back whole, as an inline image that cannot run.
	req, _ = http.NewRequest("GET", srv.URL+"/g/"+testToken+"/api/file/abc", nil)
	req.AddCookie(c[0])
	r, _ = http.DefaultClient.Do(req)
	body, _ = io.ReadAll(r.Body)
	r.Body.Close()
	<-seen
	if r.StatusCode != 200 || len(body) != 100_000 || r.Header.Get("Content-Type") != "image/png" {
		t.Fatalf("file: %d %d %s", r.StatusCode, len(body), r.Header.Get("Content-Type"))
	}
	if r.Header.Get("Content-Security-Policy") != "default-src 'none'; sandbox" || !strings.HasPrefix(r.Header.Get("Content-Disposition"), "inline") {
		t.Fatalf("file headers: %v", r.Header)
	}
	// Anything but a raster image downloads as bytes.
	req, _ = http.NewRequest("GET", srv.URL+"/g/"+testToken+"/api/file/svg", nil)
	r, _ = http.DefaultClient.Do(req)
	r.Body.Close()
	<-seen
	if r.Header.Get("Content-Type") != "application/octet-stream" || !strings.HasPrefix(r.Header.Get("Content-Disposition"), "attachment") {
		t.Fatalf("svg headers: %v", r.Header)
	}

	// A cross-site page cannot post as the guest.
	req, _ = http.NewRequest("POST", srv.URL+"/g/"+testToken+"/api/messages", strings.NewReader(`{}`))
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Origin", "https://evil.example")
	if r, _ := http.DefaultClient.Do(req); r.StatusCode != 403 {
		t.Fatalf("cross-site post: %d", r.StatusCode)
	}
	// A form post (no JSON) is refused before reaching the host.
	req, _ = http.NewRequest("POST", srv.URL+"/g/"+testToken+"/api/messages", strings.NewReader(`a=b`))
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	if r, _ := http.DefaultClient.Do(req); r.StatusCode != 415 {
		t.Fatalf("form post: %d", r.StatusCode)
	}
	select {
	case q := <-seen:
		t.Fatalf("refused request reached the host: %+v", q)
	default:
	}
}

func TestGuestCallFailsFastWhenTheHostLeaves(t *testing.T) {
	_, srv := newGuestRelay(t)
	host := dial(t, srv.URL, "/v1/relay/host", testHost)
	got := make(chan struct{}, 1)
	go func() {
		_, _, _ = host.ReadMessage() // the guest_req
		got <- struct{}{}
		host.Close()
	}()
	t0 := time.Now()
	r, err := http.Get(srv.URL + "/g/" + testToken + "/api/view?rev=1")
	if err != nil {
		t.Fatal(err)
	}
	<-got
	if r.StatusCode != 503 || time.Since(t0) > 5*time.Second {
		t.Fatalf("view after host left: %d in %s", r.StatusCode, time.Since(t0))
	}
}

func TestGuestRateLimit(t *testing.T) {
	_, srv := newGuestRelay(t)
	limited := false
	for i := 0; i < 300; i++ {
		r, err := http.Get(srv.URL + "/g/" + testToken + "/api/session")
		if err != nil {
			t.Fatal(err)
		}
		r.Body.Close()
		if r.StatusCode == http.StatusTooManyRequests {
			limited = true
			break
		}
	}
	if !limited {
		t.Fatal("never rate limited")
	}
}
