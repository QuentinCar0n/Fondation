package app

import (
	"context"
	"crypto/ed25519"
	"net/http"
	"net/url"
	"strings"
	"testing"

	"fondation-ultra/services/account/internal/certs"
)

// Approval codes have 13 characters in the `_v2` fields; `code` and `approval_code` keep the
// 8-character value that installed apps read.

func wantCodes(t *testing.T, where string, m map[string]any, field string, d tdev) {
	t.Helper()
	if m[field] != certs.ApprovalCode(d.pub, d.noise) || m[field+"_v2"] != certs.ApprovalCodeV2(d.pub, d.noise) {
		t.Fatalf("%s: %s = %v, %s_v2 = %v", where, field, m[field], field, m[field+"_v2"])
	}
}

func first(m map[string]any, list string) map[string]any { return m[list].([]any)[0].(map[string]any) }

func TestEveryAnswerCarriesBothCodes(t *testing.T) {
	e := newEnv(t, nil)
	email := uniqueEmail("codes")
	root, second, h, l := newDev(t), newDev(t), newDev(t), newDev(t)
	_, s1 := e.signInEmail(email, root, false)
	_, s2 := e.signInEmail(email, second, true)
	wantCodes(t, "sign-in", s2, "approval_code", second)
	_, acct := e.do("GET", "/v1/account", bearer(s2), nil)
	wantCodes(t, "account", acct["device"].(map[string]any), "approval_code", second)
	_, devs := e.do("GET", "/v1/devices", bearer(s2), nil)
	wantCodes(t, "devices", first(devs, "devices"), "approval_code", second)

	keys := hostKeysBody(h, "host-request", email)
	body := map[string]any{"address": email, "name": keys.Name, "noise_pub": keys.NoisePub, "sign_pub": keys.SignPub, "pop_sig": keys.PopSig}
	_, req := e.do("POST", "/v1/hosts/requests", "", body)
	wantCodes(t, "host request", req, "code", h)
	_, reqs := e.do("GET", "/v1/host-requests", bearer(s1), nil)
	wantCodes(t, "waiting machines", first(reqs, "requests"), "code", h)

	_, link := e.do("POST", "/v1/hosts/link", "", hostKeysBody(l, "host-link", "link"))
	wantCodes(t, "link", link, "code", l)
	for _, typed := range []string{certs.ApprovalCode(l.pub, l.noise), certs.ApprovalCodeV2(l.pub, l.noise)} {
		st, info := e.do("GET", "/v1/host-links/"+typed, bearer(s1), nil)
		if st != 200 || info["sign_pub"] != b64(l.pub) || info["noise_pub"] != b64(l.noise) {
			t.Fatalf("lookup %s: %d %v", typed, st, info)
		}
		wantCodes(t, "lookup "+typed, info, "code", l)
	}
}

func TestLinkByThirteenCharacters(t *testing.T) {
	e := newEnv(t, nil)
	root, h := newDev(t), newDev(t)
	_, sess := e.signInEmail(uniqueEmail("link13"), root, false)
	tok, short := e.linkHost(h)
	long := certs.ApprovalCodeV2(h.pub, h.noise)

	loose := url.PathEscape(strings.ToLower(strings.ReplaceAll(long, "-", " ")))
	if st, info := e.do("GET", "/v1/host-links/"+loose, bearer(sess), nil); st != 200 || info["id"] != certs.HostID(h.pub) {
		t.Fatalf("loose lookup: %d %v", st, info)
	} else if info["online"] != false { // the apps read this field in every machine they receive
		t.Fatalf("online: %v", info["online"])
	}
	if st, b := approveLink(e, sess, root, h, long); st != 200 {
		t.Fatalf("approve: %d %v", st, b)
	}
	if _, me := e.do("GET", "/v1/hosts/me", "Host "+tok, nil); me["status"] != "approved" {
		t.Fatalf("machine after approval: %v", me)
	}
	// A used code answers under neither form.
	for _, c := range []string{short, long} {
		if st, _ := e.do("GET", "/v1/host-links/"+c, bearer(sess), nil); st != 404 {
			t.Fatalf("used code %s: %d", c, st)
		}
		if st, _ := approveLink(e, sess, root, h, c); st != 404 {
			t.Fatalf("used code %s approved: %d", c, st)
		}
	}
}

func TestExpiredLinkAnswersUnderNeitherForm(t *testing.T) {
	e := newEnv(t, nil)
	root, h := newDev(t), newDev(t)
	_, sess := e.signInEmail(uniqueEmail("expired"), root, false)
	_, short := e.linkHost(h)
	if _, err := testPool.Exec(context.Background(), `UPDATE host_links SET expires_at = now() - interval '1 second' WHERE code = $1`, short); err != nil {
		t.Fatal(err)
	}
	for _, c := range []string{short, certs.ApprovalCodeV2(h.pub, h.noise)} {
		if st, _ := e.do("GET", "/v1/host-links/"+c, bearer(sess), nil); st != 404 {
			t.Fatalf("expired %s: %d", c, st)
		}
		if st, _ := approveLink(e, sess, root, h, c); st != 404 {
			t.Fatalf("expired %s approved: %d", c, st)
		}
	}
}

// insertLinkAs019 is the statement of version 0.1.9: it names no column added since.
func insertLinkAs019(t *testing.T, h tdev, token string) {
	t.Helper()
	_, err := testPool.Exec(context.Background(), `INSERT INTO host_links (code, host_id, name, os, arch, version, noise_pub, sign_pub, host_token_hash, requested_ip, expires_at)
		VALUES ($1, $2, 'old', 'linux', 'amd64', '0.1', $3, $4, $5, '', now() + interval '10 minutes')`,
		certs.ApprovalCode(h.pub, h.noise), certs.HostID(h.pub), h.noise, h.pub, hashSecret(token))
	if err != nil {
		t.Fatal(err)
	}
}

func TestRowOfTheVersionBeforeIsFoundByEitherForm(t *testing.T) {
	e := newEnv(t, nil)
	root := newDev(t)
	_, sess := e.signInEmail(uniqueEmail("oldrow"), root, false)
	for _, code := range []func(sign, noise []byte) string{certs.ApprovalCode, certs.ApprovalCodeV2} {
		h := newDev(t)
		insertLinkAs019(t, h, "fht_"+h.id)
		c := code(h.pub, h.noise)
		if st, info := e.do("GET", "/v1/host-links/"+c, bearer(sess), nil); st != 200 || info["id"] != certs.HostID(h.pub) {
			t.Fatalf("%s: %d %v", c, st, info)
		}
		if st, b := approveLink(e, sess, root, h, c); st != 200 {
			t.Fatalf("approve %s: %d %v", c, st, b)
		}
	}
}

func TestLookupLimitCountsBothForms(t *testing.T) {
	e := newEnv(t, nil)
	root := newDev(t)
	_, sess := e.signInEmail(uniqueEmail("limit"), root, false)
	codes := []string{"0000-0000", "0000-0000-0000-0"}
	for i := 0; i < 20; i++ {
		if st, _ := e.do("GET", "/v1/host-links/"+codes[i%2], bearer(sess), nil); st != 404 {
			t.Fatalf("try %d: %d", i, st)
		}
	}
	for _, c := range codes {
		if st, _ := e.do("GET", "/v1/host-links/"+c, bearer(sess), nil); st != http.StatusTooManyRequests {
			t.Fatalf("after 20 tries, %s: %d", c, st)
		}
	}
}

func TestApprovalSignsTheKeysBehindTheCode(t *testing.T) {
	e := newEnv(t, nil)
	root, h := newDev(t), newDev(t)
	_, sess := e.signInEmail(uniqueEmail("otherkey"), root, false)
	e.linkHost(h)
	other := newDev(t)
	sig := ed25519.Sign(root.priv, certs.HostCert(certs.HostID(h.pub), other.noise, h.pub, root.id))
	st, _ := e.do("POST", "/v1/host-links/"+certs.ApprovalCodeV2(h.pub, h.noise)+"/approve", bearer(sess), map[string]string{"cert_sig": b64(sig)})
	if st != 400 {
		t.Fatalf("signature over another key: %d", st)
	}
}
