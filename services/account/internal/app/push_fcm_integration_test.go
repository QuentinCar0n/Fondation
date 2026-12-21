package app

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/rsa"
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

// fakeFCM stands in for Google's token endpoint and the FCM v1 API.
type fakeFCM struct {
	srv    *httptest.Server
	mu     sync.Mutex
	got    []map[string]any
	answer func(token string) (int, string)
}

func (f *fakeFCM) pushes() []map[string]any {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]map[string]any(nil), f.got...)
}

func testServiceAccount(t *testing.T) string {
	key, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	der, _ := x509.MarshalPKCS8PrivateKey(key)
	b, _ := json.Marshal(map[string]string{
		"project_id": "demo-proj", "client_email": "svc@demo-proj.iam.gserviceaccount.com",
		"private_key": string(pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der})),
	})
	return string(b)
}

// fcmEnv is an account service with FCM (and optionally APNs) configured against fakes.
func fcmEnv(t *testing.T, withAPNs bool) (*env, *fakeFCM, *fakeGateway, *fakeGateway) {
	sa := testServiceAccount(t)
	var apnsKey string
	if withAPNs {
		apnsKey = testAPNsKey(t)
	}
	e := newEnv(t, func(c *config.Config) {
		c.FCMServiceAccountJSON = sa
		if withAPNs {
			c.APNsKeyID, c.APNsTeamID, c.APNsTopic, c.APNsPrivateKey = "KEY123", "TEAM456", "com.ultra.fondation.mobile", apnsKey
		}
	})
	if e.s.connect.fcm == nil {
		t.Fatal("FCM not configured")
	}
	f := &fakeFCM{}
	f.srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/token" {
			_, _ = w.Write([]byte(`{"access_token":"at","expires_in":3600}`))
			return
		}
		b, _ := io.ReadAll(r.Body)
		var p map[string]any
		_ = json.Unmarshal(b, &p)
		tok, _ := p["message"].(map[string]any)["token"].(string)
		f.mu.Lock()
		f.got = append(f.got, p)
		answer := f.answer
		f.mu.Unlock()
		st, body := 200, ""
		if answer != nil {
			st, body = answer(tok)
		}
		w.WriteHeader(st)
		_, _ = w.Write([]byte(body))
	}))
	t.Cleanup(f.srv.Close)
	e.s.connect.fcm.TokenURL, e.s.connect.fcm.SendURL, e.s.connect.fcm.HTTP = f.srv.URL+"/token", f.srv.URL, f.srv.Client()
	var prod, sandbox *fakeGateway
	if withAPNs {
		prod, sandbox = newGateway(t), newGateway(t)
		e.s.connect.apns.ProductionURL, e.s.connect.apns.SandboxURL = prod.srv.URL, sandbox.srv.URL
		e.s.connect.apns.HTTP = prod.srv.Client()
	}
	return e, f, prod, sandbox
}

func devicePushPlatform(t *testing.T, id string) (tok *string, platform string) {
	if err := testPool.QueryRow(context.Background(), `SELECT push_token, push_platform FROM devices WHERE id = $1`, id).Scan(&tok, &platform); err != nil {
		t.Fatal(err)
	}
	return
}

func fcmTestToken(c string) string { return strings.Repeat(c, 152) }

func TestPushTokenAcceptsFCMToken(t *testing.T) {
	e, _, _, _ := fcmEnv(t, false)
	root := newDev(t)
	_, sess := e.signInEmail(uniqueEmail("fcm"), root, false)
	tok := "AbC_" + strings.Repeat("xY:-", 40)
	if st, b := e.do("POST", "/v1/devices/push-token", bearer(sess), map[string]any{"token": tok, "platform": "fcm", "sandbox": true}); st != 200 || b["saved"] != true || b["push_configured"] != true {
		t.Fatalf("fcm token: %d %v", st, b)
	}
	got, platform := devicePushPlatform(t, root.id)
	if got == nil || *got != tok || platform != "fcm" {
		t.Fatalf("stored %v %q (must keep case)", got, platform)
	}
	if _, sb := devicePushToken(t, root.id); sb {
		t.Fatal("sandbox kept for fcm")
	}
	for _, bad := range []string{"short", strings.Repeat("a", 99), strings.Repeat("a", 4097), strings.Repeat("a b", 40)} {
		if st, _ := e.do("POST", "/v1/devices/push-token", bearer(sess), map[string]any{"token": bad, "platform": "fcm"}); st != 400 {
			t.Fatalf("bad fcm token %q: %d", bad, st)
		}
	}
	if st, b := e.do("POST", "/v1/devices/push-token", bearer(sess), map[string]any{"token": "", "platform": "fcm"}); st != 200 || b["saved"] != false {
		t.Fatalf("clear: %d %v", st, b)
	}
}

func TestPushTokenKeepsAPNsDefault(t *testing.T) {
	e, _, _, _ := fcmEnv(t, true)
	root := newDev(t)
	_, sess := e.signInEmail(uniqueEmail("apnsdef"), root, false)
	if st, _ := e.do("POST", "/v1/devices/push-token", bearer(sess), map[string]any{"token": strings.Repeat("AB", 32), "sandbox": true}); st != 200 {
		t.Fatalf("apns default: %d", st)
	}
	got, platform := devicePushPlatform(t, root.id)
	if got == nil || *got != strings.Repeat("ab", 32) || platform != "apns" {
		t.Fatalf("stored %v %q", got, platform)
	}
	// An FCM-shaped token is not a hex APNs token.
	if st, _ := e.do("POST", "/v1/devices/push-token", bearer(sess), map[string]any{"token": fcmTestToken("Q"), "platform": "apns"}); st != 400 {
		t.Fatalf("fcm token as apns: %d", st)
	}
}

func TestPushTokenRejectsWNS(t *testing.T) {
	e, _, _, _ := fcmEnv(t, false)
	root := newDev(t)
	_, sess := e.signInEmail(uniqueEmail("wns"), root, false)
	st, b := e.do("POST", "/v1/devices/push-token", bearer(sess), map[string]any{"token": "https://example.invalid/x", "platform": "wns"})
	if st != 400 || b["error"].(map[string]any)["code"] != "unsupported_platform" {
		t.Fatalf("wns: %d %v", st, b)
	}
}

// pushFixture signs in a root Mac (apns token) and an approved phone, links a machine.
func pushFixture(t *testing.T, e *env) (host string, root, phone tdev, sRoot, sPhone map[string]any) {
	email := uniqueEmail("fcmfan")
	root, phone = newDev(t), newDev(t)
	_, sRoot = e.signInEmail(email, root, false)
	_, sPhone = e.signInEmail(email, phone, true)
	good := ed25519.Sign(root.priv, certs.DeviceCert(phone.id, phone.noise, phone.pub, root.id))
	if st, b := e.do("POST", "/v1/devices/"+phone.id+"/approve", bearer(sRoot), map[string]string{"cert_sig": b64(good)}); st != 200 {
		t.Fatalf("approve phone: %d %v", st, b)
	}
	h, _ := realHost(t)
	return "Host " + enroll(t, e, sRoot, root, h), root, phone, sRoot, sPhone
}

func TestSendAllRoutesByPlatform(t *testing.T) {
	e, f, prod, sandbox := fcmEnv(t, true)
	host, root, phone, sRoot, sPhone := pushFixture(t, e)
	aTok, fTok := strings.Repeat("a1", 32), fcmTestToken("Z")
	e.do("POST", "/v1/devices/push-token", bearer(sRoot), map[string]any{"token": aTok})
	e.do("POST", "/v1/devices/push-token", bearer(sPhone), map[string]any{"token": fTok, "platform": "fcm"})
	_ = root
	st, b := e.do("POST", "/v1/hosts/me/push", host, map[string]any{"kind": "approval", "title": "Needs your approval", "body": "b", "thread_id": "thr_1", "notice_key": "approval:thr_1"})
	if st != 200 || b["sent"] != float64(2) || b["devices"] != float64(2) {
		t.Fatalf("push: %d %v", st, b)
	}
	if len(prod.pushes()) != 1 || prod.pushes()[0].token != aTok || len(sandbox.pushes()) != 0 {
		t.Fatalf("apns: %d %d", len(prod.pushes()), len(sandbox.pushes()))
	}
	got := f.pushes()
	if len(got) != 1 {
		t.Fatalf("fcm pushes: %d", len(got))
	}
	m := got[0]["message"].(map[string]any)
	d := m["data"].(map[string]any)
	if m["token"] != fTok || d["thread_id"] != "thr_1" || d["kind"] != "approval" || m["notification"].(map[string]any)["title"] != "Needs your approval" ||
		m["android"].(map[string]any)["priority"] != "HIGH" || d["notice_key"] != "approval:thr_1" || d["host_id"] == nil || d["host_id"] == "" {
		t.Fatalf("fcm message: %v", m)
	}
	a := m["android"].(map[string]any)
	if a["ttl"] != "86400s" || a["collapse_key"] != "approval:thr_1" || a["notification"].(map[string]any)["tag"] != "approval:thr_1" {
		t.Fatalf("fcm android: %v", a)
	}

	// Live Activity pushes never reach FCM.
	f.mu.Lock()
	f.got = nil
	f.mu.Unlock()
	atok := strings.Repeat("d4", 40)
	e.do("POST", "/v1/devices/activity-token", bearer(sPhone), map[string]any{"thread_id": "thr_2", "token": atok})
	st, b = e.do("POST", "/v1/hosts/me/push", host, map[string]any{"kind": "approval", "thread_id": "thr_2",
		"activity": map[string]any{"event": "update", "content_state": map[string]any{"phase": "x"}}})
	if st != 200 || b["activities_sent"] != float64(1) || len(f.pushes()) != 0 {
		t.Fatalf("activity: %d %v fcm=%d", st, b, len(f.pushes()))
	}
	_ = phone
}

func TestSendAllSkipsUnconfiguredSender(t *testing.T) {
	e, f, _, _ := fcmEnv(t, false) // FCM only
	host, _, _, sRoot, sPhone := pushFixture(t, e)
	e.do("POST", "/v1/devices/push-token", bearer(sRoot), map[string]any{"token": strings.Repeat("a1", 32)})
	e.do("POST", "/v1/devices/push-token", bearer(sPhone), map[string]any{"token": fcmTestToken("Z"), "platform": "fcm"})
	st, b := e.do("POST", "/v1/hosts/me/push", host, map[string]any{"kind": "finished", "title": "x", "thread_id": "thr_1"})
	if st != 200 || b["sent"] != float64(1) || b["devices"] != float64(2) || len(f.pushes()) != 1 {
		t.Fatalf("fcm only: %d %v", st, b)
	}
}

func TestGoneFCMTokenIsCleared(t *testing.T) {
	e, f, _, _ := fcmEnv(t, false)
	host, _, phone, _, sPhone := pushFixture(t, e)
	fTok := fcmTestToken("Z")
	e.do("POST", "/v1/devices/push-token", bearer(sPhone), map[string]any{"token": fTok, "platform": "fcm"})
	f.answer = func(string) (int, string) {
		return 404, `{"error":{"status":"NOT_FOUND","details":[{"@type":"type.googleapis.com/google.firebase.fcm.v1.FcmError","errorCode":"UNREGISTERED"}]}}`
	}
	st, b := e.do("POST", "/v1/hosts/me/push", host, map[string]any{"kind": "finished", "title": "x", "thread_id": "thr_1"})
	if st != 200 || b["removed"] != float64(1) || b["sent"] != float64(0) {
		t.Fatalf("gone: %d %v", st, b)
	}
	if tok, _ := devicePushPlatform(t, phone.id); tok != nil {
		t.Fatal("unregistered fcm token kept")
	}
}

// A 404 without an UNREGISTERED FcmError (a wrong project path, for example) keeps the token.
func TestBare404KeepsFCMToken(t *testing.T) {
	e, f, _, _ := fcmEnv(t, false)
	host, _, phone, _, sPhone := pushFixture(t, e)
	fTok := fcmTestToken("Y")
	e.do("POST", "/v1/devices/push-token", bearer(sPhone), map[string]any{"token": fTok, "platform": "fcm"})
	f.answer = func(string) (int, string) {
		return 404, `{"error":{"code":404,"status":"NOT_FOUND","message":"Requested entity was not found."}}`
	}
	st, b := e.do("POST", "/v1/hosts/me/push", host, map[string]any{"kind": "finished", "title": "x", "thread_id": "thr_1"})
	if st != 200 || b["removed"] != float64(0) || b["sent"] != float64(0) {
		t.Fatalf("bare 404: %d %v", st, b)
	}
	if tok, _ := devicePushPlatform(t, phone.id); tok == nil || *tok != fTok {
		t.Fatal("fcm token dropped on a bare 404")
	}
}
