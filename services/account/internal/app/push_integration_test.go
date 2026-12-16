package app

import (
	"context"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"encoding/json"
	"encoding/pem"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"

	"fondation-ultra/services/account/internal/certs"
	"fondation-ultra/services/account/internal/config"
)

// fakeGateway stands in for one APNs gateway (TLS, HTTP/2). Nothing reaches Apple.
type fakeGateway struct {
	srv    *httptest.Server
	mu     sync.Mutex
	got    []fakePush
	answer func(token string) (int, string)
}

type fakePush struct {
	token   string
	header  http.Header
	payload map[string]any
	proto   int
}

func newGateway(t *testing.T) *fakeGateway {
	g := &fakeGateway{}
	g.srv = httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b, _ := io.ReadAll(r.Body)
		var p map[string]any
		_ = json.Unmarshal(b, &p)
		tok := strings.TrimPrefix(r.URL.Path, "/3/device/")
		g.mu.Lock()
		g.got = append(g.got, fakePush{token: tok, header: r.Header.Clone(), payload: p, proto: r.ProtoMajor})
		answer := g.answer
		g.mu.Unlock()
		st, reason := 200, ""
		if answer != nil {
			st, reason = answer(tok)
		}
		w.WriteHeader(st)
		if reason != "" {
			_ = json.NewEncoder(w).Encode(map[string]string{"reason": reason})
		}
	}))
	g.srv.EnableHTTP2 = true
	g.srv.StartTLS()
	t.Cleanup(g.srv.Close)
	return g
}

func (g *fakeGateway) pushes() []fakePush {
	g.mu.Lock()
	defer g.mu.Unlock()
	return append([]fakePush(nil), g.got...)
}

func (g *fakeGateway) reset(answer func(string) (int, string)) {
	g.mu.Lock()
	g.got, g.answer = nil, answer
	g.mu.Unlock()
}

func testAPNsKey(t *testing.T) string {
	k, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	der, _ := x509.MarshalPKCS8PrivateKey(k)
	return string(pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der}))
}

// pushEnv is an account service with APNs configured against two fake gateways.
func pushEnv(t *testing.T) (*env, *fakeGateway, *fakeGateway) {
	key := testAPNsKey(t)
	e := newEnv(t, func(c *config.Config) {
		c.APNsKeyID, c.APNsTeamID, c.APNsTopic, c.APNsPrivateKey = "KEY123", "TEAM456", "com.ultra.fondation.mobile", key
	})
	if e.s.connect.apns == nil {
		t.Fatal("APNs not configured")
	}
	prod, sandbox := newGateway(t), newGateway(t)
	e.s.connect.apns.ProductionURL = prod.srv.URL
	e.s.connect.apns.SandboxURL = sandbox.srv.URL
	e.s.connect.apns.HTTP = prod.srv.Client() // httptest servers share one certificate
	return e, prod, sandbox
}

func devicePushToken(t *testing.T, id string) (*string, bool) {
	var tok *string
	var sb bool
	if err := testPool.QueryRow(context.Background(), `SELECT push_token, push_sandbox FROM devices WHERE id = $1`, id).Scan(&tok, &sb); err != nil {
		t.Fatal(err)
	}
	return tok, sb
}

func TestPushAlertFanOutCollapseAndCleanup(t *testing.T) {
	e, prod, sandbox := pushEnv(t)
	email := uniqueEmail("push")
	root, phone := newDev(t), newDev(t)
	_, sRoot := e.signInEmail(email, root, false)
	_, sPhone := e.signInEmail(email, phone, true)
	good := ed25519.Sign(root.priv, certs.DeviceCert(phone.id, phone.noise, phone.pub, root.id))
	if st, b := e.do("POST", "/v1/devices/"+phone.id+"/approve", bearer(sRoot), map[string]string{"cert_sig": b64(good)}); st != 200 {
		t.Fatalf("approve phone: %d %v", st, b)
	}
	h, _ := realHost(t)
	host := "Host " + enroll(t, e, sRoot, root, h)

	tokPhone, tokRoot := strings.Repeat("a1", 32), strings.Repeat("b2", 32)
	if st, b := e.do("POST", "/v1/devices/push-token", bearer(sPhone), map[string]any{"token": tokPhone, "sandbox": true}); st != 200 || b["push_configured"] != true || b["saved"] != true {
		t.Fatalf("register phone: %d %v", st, b)
	}
	if st, _ := e.do("POST", "/v1/devices/push-token", bearer(sRoot), map[string]any{"token": tokRoot}); st != 200 {
		t.Fatalf("register root: %d", st)
	}
	// Bad tokens are refused.
	if st, _ := e.do("POST", "/v1/devices/push-token", bearer(sPhone), map[string]any{"token": "zz"}); st != 400 {
		t.Fatalf("bad token: %d", st)
	}

	// Only the phone the machine chose gets the alert, on the gateway of its build.
	st, b := e.do("POST", "/v1/hosts/me/push", host, map[string]any{
		"kind": "finished", "title": "Turn finished in fondation", "body": "", "thread_id": "thr_1",
		"notice_key": "finished:thr_1", "occurrence": "completed:run_1", "devices": []string{phone.id},
	})
	if st != 200 || b["sent"] != float64(1) || b["devices"] != float64(1) {
		t.Fatalf("push: %d %v", st, b)
	}
	if len(prod.pushes()) != 0 || len(sandbox.pushes()) != 1 {
		t.Fatalf("gateways: prod %d sandbox %d", len(prod.pushes()), len(sandbox.pushes()))
	}
	p := sandbox.pushes()[0]
	aps := p.payload["aps"].(map[string]any)
	alert := aps["alert"].(map[string]any)
	if p.proto != 2 || p.token != tokPhone || p.header.Get("apns-collapse-id") != "finished:thr_1" ||
		p.header.Get("apns-push-type") != "alert" || p.header.Get("apns-topic") != "com.ultra.fondation.mobile" ||
		alert["title"] != "Turn finished in fondation" || aps["thread-id"] != "thr_1" || aps["category"] != "fondation.finished" ||
		aps["sound"] != "default" || p.payload["threadId"] != "thr_1" || p.payload["noticeKey"] != "finished:thr_1" ||
		p.payload["hostId"] != certs.HostID(h.pub) {
		t.Fatalf("push sent: proto %d headers %v payload %v", p.proto, p.header, p.payload)
	}

	// Every approved device when the machine names none; quiet hours drop the sound.
	sandbox.reset(nil)
	st, b = e.do("POST", "/v1/hosts/me/push", host, map[string]any{"kind": "approval", "title": "Needs your approval", "thread_id": "thr_1", "notice_key": "attention:thr_1", "silent": true})
	if st != 200 || b["sent"] != float64(2) || len(prod.pushes()) != 1 || len(sandbox.pushes()) != 1 {
		t.Fatalf("all devices: %d %v", st, b)
	}
	if a := prod.pushes()[0].payload["aps"].(map[string]any); a["sound"] != nil || a["category"] != "fondation.approval" {
		t.Fatalf("silent approval: %v", a)
	}

	// Token rotation: the new token replaces the old one; a token seen on another device moves.
	tokPhone2 := strings.Repeat("c3", 32)
	e.do("POST", "/v1/devices/push-token", bearer(sPhone), map[string]any{"token": tokPhone2, "sandbox": true})
	if tok, _ := devicePushToken(t, phone.id); tok == nil || *tok != tokPhone2 {
		t.Fatalf("rotation: %v", tok)
	}
	e.do("POST", "/v1/devices/push-token", bearer(sRoot), map[string]any{"token": tokPhone2, "sandbox": true})
	if tok, _ := devicePushToken(t, phone.id); tok != nil {
		t.Fatal("moved token kept on the old device")
	}
	e.do("POST", "/v1/devices/push-token", bearer(sPhone), map[string]any{"token": tokPhone, "sandbox": true})

	// 410 Unregistered: the token is deleted.
	prod.reset(nil)
	sandbox.reset(func(tok string) (int, string) {
		if tok == tokPhone {
			return 410, "Unregistered"
		}
		return 200, ""
	})
	st, b = e.do("POST", "/v1/hosts/me/push", host, map[string]any{"kind": "failed", "title": "Turn failed in fondation", "thread_id": "thr_1"})
	if st != 200 || b["removed"] != float64(1) || b["sent"] != float64(1) {
		t.Fatalf("410: %d %v", st, b)
	}
	if tok, _ := devicePushToken(t, phone.id); tok != nil {
		t.Fatal("unregistered token kept")
	}

	// A token from the other environment switches gateway in place.
	sandbox.reset(nil)
	prod.reset(func(string) (int, string) { return 400, "BadDeviceToken" })
	e.do("POST", "/v1/devices/push-token", bearer(sPhone), map[string]any{"token": tokPhone, "sandbox": false})
	st, b = e.do("POST", "/v1/hosts/me/push", host, map[string]any{"kind": "question", "title": "Needs your answer", "thread_id": "thr_1", "devices": []string{phone.id}})
	if st != 200 || b["sent"] != float64(1) {
		t.Fatalf("switch: %d %v", st, b)
	}
	if tok, sb := devicePushToken(t, phone.id); tok == nil || !sb {
		t.Fatalf("gateway not switched: %v %v", tok, sb)
	}

	// Sign-out clears the token of that install only.
	if st, _ := e.do("POST", "/v1/auth/logout", bearer(sPhone), map[string]any{}); st != 204 {
		t.Fatalf("logout: %d", st)
	}
	if tok, _ := devicePushToken(t, phone.id); tok != nil {
		t.Fatal("token kept after sign-out")
	}
	if tok, _ := devicePushToken(t, root.id); tok == nil {
		t.Fatal("sign-out of the phone cleared the Mac")
	}

	// An install whose sessions all expired gets nothing, even with a token on file.
	e.do("POST", "/v1/devices/push-token", bearer(sRoot), map[string]any{"token": tokRoot})
	if _, err := testPool.Exec(context.Background(), `UPDATE sessions SET expires_at = now() - interval '1 minute' WHERE device_id = $1`, root.id); err != nil {
		t.Fatal(err)
	}
	prod.reset(nil)
	sandbox.reset(nil)
	st, b = e.do("POST", "/v1/hosts/me/push", host, map[string]any{"kind": "finished", "title": "x", "thread_id": "thr_1"})
	if st != 200 || b["devices"] != float64(0) {
		t.Fatalf("expired sessions: %d %v", st, b)
	}
	if _, err := testPool.Exec(context.Background(), `UPDATE sessions SET expires_at = now() + interval '1 hour' WHERE device_id = $1 AND revoked_at IS NULL`, root.id); err != nil {
		t.Fatal(err)
	}

	// Explicit unregister.
	if st, _ := e.do("DELETE", "/v1/devices/push-token", bearer(sRoot), nil); st != 204 {
		t.Fatalf("unregister: %d", st)
	}
	if tok, _ := devicePushToken(t, root.id); tok != nil {
		t.Fatal("token kept after unregister")
	}
	sandbox.reset(nil)
	prod.reset(nil)
	st, b = e.do("POST", "/v1/hosts/me/push", host, map[string]any{"kind": "finished", "title": "x", "thread_id": "thr_1"})
	if st != 200 || b["devices"] != float64(0) || len(prod.pushes())+len(sandbox.pushes()) != 0 {
		t.Fatalf("after unregister: %d %v", st, b)
	}
}

func TestPushLiveActivityUpdateAndEnd(t *testing.T) {
	e, prod, sandbox := pushEnv(t)
	root := newDev(t)
	_, sess := e.signInEmail(uniqueEmail("activity"), root, false)
	h, _ := realHost(t)
	host := "Host " + enroll(t, e, sess, root, h)
	atok := strings.Repeat("d4", 40)
	if st, b := e.do("POST", "/v1/devices/activity-token", bearer(sess), map[string]any{"thread_id": "thr_9", "token": atok, "sandbox": true}); st != 200 || b["saved"] != true {
		t.Fatalf("activity token: %d %v", st, b)
	}
	state := map[string]any{"phase": "awaiting_approval", "startedAt": 787000000.0, "updatedAt": 787000100.0}
	st, b := e.do("POST", "/v1/hosts/me/push", host, map[string]any{"kind": "approval", "thread_id": "thr_9",
		"activity": map[string]any{"event": "update", "content_state": state}})
	if st != 200 || b["activities_sent"] != float64(1) || b["devices"] != float64(0) {
		t.Fatalf("update: %d %v", st, b)
	}
	if len(prod.pushes()) != 0 || len(sandbox.pushes()) != 1 {
		t.Fatalf("gateways: %d %d", len(prod.pushes()), len(sandbox.pushes()))
	}
	p := sandbox.pushes()[0]
	aps := p.payload["aps"].(map[string]any)
	if p.token != atok || p.header.Get("apns-push-type") != "liveactivity" ||
		p.header.Get("apns-topic") != "com.ultra.fondation.mobile.push-type.liveactivity" ||
		aps["event"] != "update" || aps["content-state"].(map[string]any)["phase"] != "awaiting_approval" || aps["timestamp"] == nil {
		t.Fatalf("activity push: %v %v", p.header, p.payload)
	}
	// End: dismissal date set, then the token is forgotten.
	st, b = e.do("POST", "/v1/hosts/me/push", host, map[string]any{"kind": "finished", "thread_id": "thr_9",
		"activity": map[string]any{"event": "end", "content_state": state, "dismiss_at": 1_900_000_000}})
	if st != 200 || b["activities_sent"] != float64(1) {
		t.Fatalf("end: %d %v", st, b)
	}
	if a := sandbox.pushes()[1].payload["aps"].(map[string]any); a["event"] != "end" || a["dismissal-date"] != float64(1_900_000_000) {
		t.Fatalf("end payload: %v", a)
	}
	var n int
	_ = testPool.QueryRow(context.Background(), `SELECT count(*) FROM live_activity_tokens WHERE thread_id = 'thr_9'`).Scan(&n)
	if n != 0 {
		t.Fatalf("ended activity token kept: %d", n)
	}
	// Bad requests.
	for _, body := range []map[string]any{
		{"kind": "nope", "title": "x"},
		{"kind": "finished"},
		{"kind": "finished", "title": "x", "thread_id": "../etc"},
		{"kind": "finished", "thread_id": "thr_9", "activity": map[string]any{"event": "start", "content_state": state}},
		{"kind": "finished", "thread_id": "thr_9", "activity": map[string]any{"event": "update", "content_state": "text"}},
	} {
		if st, _ := e.do("POST", "/v1/hosts/me/push", host, body); st != 400 {
			t.Fatalf("bad body %v: %d", body, st)
		}
	}
	// A machine that is not linked cannot push.
	if st, _ := e.do("POST", "/v1/hosts/me/push", "Host nope", map[string]any{"kind": "finished", "title": "x"}); st != 401 {
		t.Fatalf("unlinked: %d", st)
	}
}

func TestCollapseIDFitsAPNsLimit(t *testing.T) {
	if collapseID("finished:thr_a") != "finished:thr_a" {
		t.Fatal("short key changed")
	}
	long := "attention:" + strings.Repeat("x", 100)
	if c := collapseID(long); len(c) > 64 || c != collapseID(long) {
		t.Fatalf("long key: %q", c)
	}
	if clip("héllo", 2) != "h" || clip("  ok  ", 10) != "ok" {
		t.Fatalf("clip: %q", clip("héllo", 2))
	}
}
