package app

import (
	"bytes"
	"context"
	"crypto/ecdh"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/golang-jwt/jwt/v5"
	"github.com/gorilla/websocket"

	"fondation-ultra/services/account/internal/certs"
	"fondation-ultra/services/account/internal/config"
	"fondation-ultra/services/account/internal/sealed"
)

// linkHost runs `fondationd connect link` for machine h and returns its token and code.
func (e *env) linkHost(h tdev) (string, string) {
	e.t.Helper()
	st, out := e.do("POST", "/v1/hosts/link", "", hostKeysBody(h, "host-link", "link"))
	if st != http.StatusAccepted || out["code"] != certs.ApprovalCode(h.pub, h.noise) {
		e.t.Fatalf("link: %d %v", st, out)
	}
	return out["host_token"].(string), out["code"].(string)
}

func approveLink(e *env, sess map[string]any, root, h tdev, code string) (int, map[string]any) {
	sig := ed25519.Sign(root.priv, certs.HostCert(certs.HostID(h.pub), h.noise, h.pub, root.id))
	return e.do("POST", "/v1/host-links/"+code+"/approve", bearer(sess), map[string]string{"cert_sig": b64(sig)})
}

func TestHostLinkCodeQuotaAndRemoval(t *testing.T) {
	e := newEnv(t, func(c *config.Config) { c.MaxHostsPerAccount = 1 })
	root := newDev(t)
	_, sess := e.signInEmail(uniqueEmail("quota"), root, false)

	a := newDev(t)
	tokA, codeA := e.linkHost(a)
	if _, me := e.do("GET", "/v1/hosts/me", "Host "+tokA, nil); me["status"] != "pending" {
		t.Fatalf("before approval: %v", me)
	}
	// The device types the code as printed, in any case, and checks the keys behind it.
	loose := strings.ToLower(strings.ReplaceAll(codeA, "-", " "))
	st, info := e.do("GET", "/v1/host-links/"+strings.ReplaceAll(loose, " ", "%20"), bearer(sess), nil)
	if st != 200 || info["sign_pub"] != b64(a.pub) || info["code"] != codeA || info["host_limit"] != float64(1) {
		t.Fatalf("lookup: %d %v", st, info)
	}
	// A signature over other keys is refused.
	other := newDev(t)
	bad := ed25519.Sign(root.priv, certs.HostCert(certs.HostID(other.pub), other.noise, other.pub, root.id))
	if st, _ := e.do("POST", "/v1/host-links/"+codeA+"/approve", bearer(sess), map[string]string{"cert_sig": b64(bad)}); st != 400 {
		t.Fatalf("bad signature: %d", st)
	}
	if st, b := approveLink(e, sess, root, a, codeA); st != 200 {
		t.Fatalf("approve A: %d %v", st, b)
	}
	if _, me := e.do("GET", "/v1/hosts/me", "Host "+tokA, nil); me["status"] != "approved" {
		t.Fatalf("A after approval: %v", me)
	}
	if st, _ := e.do("GET", "/v1/host-links/"+codeA, bearer(sess), nil); st != 404 {
		t.Fatalf("used code still answers: %d", st)
	}

	// Host spaces: a second machine does not fit.
	b := newDev(t)
	tokB, codeB := e.linkHost(b)
	st, body := approveLink(e, sess, root, b, codeB)
	if st != 409 || body["error"].(map[string]any)["code"] != "host_limit" {
		t.Fatalf("quota: %d %v", st, body)
	}
	_, hosts := e.do("GET", "/v1/hosts", bearer(sess), nil)
	if hosts["host_limit"] != float64(1) || hosts["hosts_used"] != float64(1) {
		t.Fatalf("hosts: %v", hosts)
	}

	// Removing A from the account closes its relay socket at once and frees the space.
	hc, hres := relayLogin(t, wsURL(e.ts.URL, "/v1/relay/host"), tokA, a.priv, "relay-host", certs.HostID(a.pub))
	if hres["type"] != "ready" {
		t.Fatalf("A relay: %v", hres)
	}
	if st, _ := e.do("DELETE", "/v1/hosts/"+certs.HostID(a.pub), bearer(sess), nil); st != 204 {
		t.Fatalf("remove A: %d", st)
	}
	_ = hc.SetReadDeadline(time.Now().Add(3 * time.Second))
	for {
		if _, _, err := hc.ReadMessage(); err != nil {
			break
		}
	}
	if _, r := relayLogin(t, wsURL(e.ts.URL, "/v1/relay/host"), tokA, a.priv, "relay-host", certs.HostID(a.pub)); r["type"] != "error" {
		t.Fatalf("removed machine logged in: %v", r)
	}
	if _, me := e.do("GET", "/v1/hosts/me", "Host "+tokA, nil); me["status"] != "revoked" {
		t.Fatalf("A after removal: %v", me)
	}
	if st, b := approveLink(e, sess, root, b, codeB); st != 200 {
		t.Fatalf("B after a space freed: %d %v", st, b)
	}

	// `fondationd connect unlink` on B: the machine leaves by itself.
	if _, info := e.do("GET", "/v1/hosts/me/connect", "Host "+tokB, nil); info["hosts_used"] != float64(1) || !strings.HasSuffix(info["webhook_base"].(string), certs.HostID(b.pub)) {
		t.Fatalf("connect info: %v", info)
	}
	if st, _ := e.do("DELETE", "/v1/hosts/me", "Host "+tokB, nil); st != 204 {
		t.Fatalf("unlink: %d", st)
	}
	if _, me := e.do("GET", "/v1/hosts/me", "Host "+tokB, nil); me["status"] != "revoked" {
		t.Fatalf("B after unlink: %v", me)
	}
	if _, hosts := e.do("GET", "/v1/hosts", bearer(sess), nil); hosts["hosts_used"] != float64(0) {
		t.Fatalf("hosts after unlink: %v", hosts)
	}
	if st, _ := e.do("DELETE", "/v1/hosts/me", "Host "+tokB, nil); st != 204 && st != 404 {
		t.Fatalf("second unlink: %d", st)
	}
}

// realHost is a machine with a real X25519 Noise key (to open sealed webhooks).
func realHost(t *testing.T) (tdev, *ecdh.PrivateKey) {
	h := newDev(t)
	k, _ := ecdh.X25519().GenerateKey(rand.Reader)
	h.noise = k.PublicKey().Bytes()
	return h, k
}

func enroll(t *testing.T, e *env, sess map[string]any, root, h tdev) string {
	t.Helper()
	hostID := certs.HostID(h.pub)
	body := map[string]any{"cert_sig": b64(ed25519.Sign(root.priv, certs.HostCert(hostID, h.noise, h.pub, root.id)))}
	kb, _ := json.Marshal(hostKeysBody(h, "enroll", root.id))
	_ = json.Unmarshal(kb, &body)
	st, out := e.do("POST", "/v1/hosts/enroll", bearer(sess), body)
	if st != 200 {
		t.Fatalf("enroll: %d %v", st, out)
	}
	return out["host_token"].(string)
}

func postHook(t *testing.T, url, body string) (int, map[string]any) {
	t.Helper()
	req, _ := http.NewRequest("POST", url, strings.NewReader(body))
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("X-Hub-Signature-256", "sha256=abc")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	out := map[string]any{}
	_ = json.NewDecoder(resp.Body).Decode(&out)
	return resp.StatusCode, out
}

// nextHook reads relay messages until a held webhook arrives and opens it.
func nextHook(t *testing.T, c *websocket.Conn, key *ecdh.PrivateKey, hostID string) (int64, hookEnvelope) {
	t.Helper()
	_ = c.SetReadDeadline(time.Now().Add(5 * time.Second))
	for {
		var m map[string]any
		if err := c.ReadJSON(&m); err != nil {
			t.Fatalf("waiting for a webhook: %v", err)
		}
		if m["type"] != "webhook" {
			continue
		}
		box, _ := base64.RawURLEncoding.DecodeString(m["sealed"].(string))
		plain, err := sealed.Open(key.Bytes(), sealed.Prologue(hostID), box)
		if err != nil {
			t.Fatalf("open: %v", err)
		}
		var env hookEnvelope
		_ = json.Unmarshal(plain, &env)
		return int64(m["id"].(float64)), env
	}
}

func TestWebhooksHeldWhileOfflineThenReplayed(t *testing.T) {
	e := newEnv(t, func(c *config.Config) { c.WebhookMaxQueued = 3; c.WebhookMaxBody = 1024 })
	e.s.connect.ackWait = 2 * time.Second
	root := newDev(t)
	_, sess := e.signInEmail(uniqueEmail("hooks"), root, false)
	h, key := realHost(t)
	hostID := certs.HostID(h.pub)
	token := enroll(t, e, sess, root, h)
	hook := e.ts.URL + "/v1/hooks/" + hostID + "/whk_test0001"

	// Offline: kept, sealed (the stored bytes do not contain the body).
	st1, r1 := postHook(t, hook+"?ref=main", `{"n":1}`)
	st2, r2 := postHook(t, hook, `{"n":2}`)
	if st1 != 202 || r1["status"] != "queued" || st2 != 202 || r1["online"] != false {
		t.Fatalf("offline: %d %v / %d %v", st1, r1, st2, r2)
	}
	var stored []byte
	_ = testPool.QueryRow(context.Background(), `SELECT sealed FROM webhook_queue WHERE id = $1`, int64(r1["id"].(float64))).Scan(&stored)
	if len(stored) == 0 || bytes.Contains(stored, []byte(`"n":1`)) || bytes.Contains(stored, []byte("whk_test0001")) {
		t.Fatal("held request is not sealed")
	}
	// Limits: size, then count.
	if st, _ := postHook(t, hook, strings.Repeat("x", 2048)); st != 413 {
		t.Fatalf("too large: %d", st)
	}
	if st, _ := postHook(t, e.ts.URL+"/v1/hooks/host_unknown/whk_test0001", `{}`); st != 404 {
		t.Fatalf("unknown host: %d", st)
	}

	// The machine comes back: both, in order, with the request intact.
	hc, res := relayLogin(t, wsURL(e.ts.URL, "/v1/relay/host"), token, h.priv, "relay-host", hostID)
	if res["type"] != "ready" {
		t.Fatalf("relay: %v", res)
	}
	id1, env1 := nextHook(t, hc, key, hostID)
	id2, env2 := nextHook(t, hc, key, hostID)
	if id1 >= id2 || string(env1.Body) != `{"n":1}` || string(env2.Body) != `{"n":2}` || env1.Token != "whk_test0001" ||
		env1.Query != "ref=main" || env1.Headers["x-hub-signature-256"] != "sha256=abc" || env1.Method != "POST" {
		t.Fatalf("replay: %d %+v / %d %+v", id1, env1, id2, env2)
	}
	// Acknowledge the first only, then drop the socket.
	_ = hc.WriteJSON(map[string]any{"type": "webhook_ack", "id": id1, "status": "triggered"})
	time.Sleep(200 * time.Millisecond)
	hc.Close()
	time.Sleep(200 * time.Millisecond)

	// Reconnect: only the unacknowledged one comes again.
	hc2, _ := relayLogin(t, wsURL(e.ts.URL, "/v1/relay/host"), token, h.priv, "relay-host", hostID)
	defer hc2.Close()
	id, env := nextHook(t, hc2, key, hostID)
	if id != id2 || string(env.Body) != `{"n":2}` {
		t.Fatalf("second replay: %d %s", id, env.Body)
	}
	_ = hc2.WriteJSON(map[string]any{"type": "webhook_ack", "id": id2, "status": "filtered"})

	// Online: delivered at once, the caller gets the machine's answer.
	done := make(chan struct{})
	go func() {
		defer close(done)
		id, env := nextHook(t, hc2, key, hostID)
		if string(env.Body) != `{"n":3}` {
			t.Errorf("online body: %s", env.Body)
		}
		_ = hc2.WriteJSON(map[string]any{"type": "webhook_ack", "id": id, "status": "triggered"})
	}()
	st, r := postHook(t, hook, `{"n":3}`)
	<-done
	if st != 200 || r["status"] != "delivered" || r["result"] != "triggered" {
		t.Fatalf("online: %d %v", st, r)
	}
	var left int
	_ = testPool.QueryRow(context.Background(), `SELECT count(*) FROM webhook_queue WHERE host_id = $1`, hostID).Scan(&left)
	if left != 0 {
		t.Fatalf("%d requests left after acknowledgements", left)
	}
	hc2.Close()

	// Queue full while offline.
	time.Sleep(200 * time.Millisecond)
	for i := 0; i < 3; i++ {
		if st, _ := postHook(t, hook, `{}`); st != 202 {
			t.Fatalf("fill %d: %d", i, st)
		}
	}
	if st, r := postHook(t, hook, `{}`); st != 429 || r["error"].(map[string]any)["code"] != "queue_full" {
		t.Fatalf("queue full: %d %v", st, r)
	}
	// Removing the machine drops what it held.
	if st, _ := e.do("DELETE", "/v1/hosts/"+hostID, bearer(sess), nil); st != 204 {
		t.Fatalf("remove: %d", st)
	}
	_ = testPool.QueryRow(context.Background(), `SELECT count(*) FROM webhook_queue WHERE host_id = $1`, hostID).Scan(&left)
	if left != 0 {
		t.Fatalf("held requests survive removal: %d", left)
	}
	if st, _ := postHook(t, hook, `{}`); st != 404 {
		t.Fatalf("removed machine still takes webhooks: %d", st)
	}
}

func TestPushStaysOffWithoutAPNsKey(t *testing.T) {
	e := newEnv(t, nil)
	root := newDev(t)
	_, sess := e.signInEmail(uniqueEmail("push"), root, false)
	h, _ := realHost(t)
	token := enroll(t, e, sess, root, h)
	if st, b := e.do("POST", "/v1/devices/push-token", bearer(sess), map[string]any{"token": strings.Repeat("ab", 32)}); st != 200 || b["push_configured"] != false {
		t.Fatalf("push token: %d %v", st, b)
	}
	st, b := e.do("POST", "/v1/hosts/me/push", "Host "+token, map[string]string{"title": "Turn finished"})
	if st != 503 || b["error"].(map[string]any)["code"] != "push_not_configured" || !strings.Contains(b["error"].(map[string]any)["message"].(string), "APNS_KEY_ID") {
		t.Fatalf("push: %d %v", st, b)
	}
}

func TestAPNsSenderSignsES256(t *testing.T) {
	k, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	der, _ := x509.MarshalPKCS8PrivateKey(k)
	pemKey := string(pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der}))
	if !(config.Config{APNsKeyID: "KEY123", APNsTeamID: "TEAM", APNsTopic: "t", APNsPrivateKey: pemKey}).PushEnabled() {
		t.Fatal("config not seen as complete")
	}
	a, err := newAPNs("KEY123", "TEAM456", "com.ultra.fondation.mobile", pemKey)
	if err != nil {
		t.Fatal(err)
	}
	var got *http.Request
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { got = r; w.WriteHeader(200) }))
	defer srv.Close()
	a.base[true] = srv.URL
	if err := a.send(context.Background(), strings.Repeat("cd", 32), true, []byte(`{}`)); err != nil {
		t.Fatal(err)
	}
	if got.URL.Path != "/3/device/"+strings.Repeat("cd", 32) || got.Header.Get("apns-topic") != "com.ultra.fondation.mobile" {
		t.Fatalf("request: %v", got.URL)
	}
	raw := strings.TrimPrefix(got.Header.Get("authorization"), "bearer ")
	tok, err := jwt.Parse(raw, func(*jwt.Token) (any, error) { return &k.PublicKey, nil }, jwt.WithValidMethods([]string{"ES256"}))
	if err != nil || tok.Header["kid"] != "KEY123" || tok.Claims.(jwt.MapClaims)["iss"] != "TEAM456" {
		t.Fatalf("jwt: %v %v", err, tok)
	}
}
