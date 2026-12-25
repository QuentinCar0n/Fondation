package app

import (
	"context"
	"fmt"
	"strings"
	"sync"
	"testing"
	"time"
)

func (e *env) refresh(token any) (int, map[string]any) {
	e.t.Helper()
	return e.do("POST", "/v1/auth/refresh", "", map[string]string{"refresh_token": token.(string)})
}

func (e *env) signedIn(prefix string) (tdev, map[string]any) {
	e.t.Helper()
	d := newDev(e.t)
	st, s := e.signInEmail(uniqueEmail(prefix), d, false)
	if st != 200 {
		e.t.Fatalf("sign-in: %d %v", st, s)
	}
	return d, s
}

func (e *env) auditText(sess map[string]any) string {
	e.t.Helper()
	st, a := e.do("GET", "/v1/account/audit", bearer(sess), nil)
	if st != 200 {
		e.t.Fatalf("audit: %d", st)
	}
	return fmt.Sprint(a)
}

// The app was suspended before the answer of a refresh reached it: it only holds the old
// token. It gets a new session, as many times as the answer is lost.
func TestRefreshAnswerLostKeepsTheDeviceSignedIn(t *testing.T) {
	e := newEnv(t, nil)
	_, s0 := e.signedIn("lost")
	var last map[string]any
	for i := range 3 {
		st, s := e.refresh(s0["refresh_token"])
		if st != 200 {
			t.Fatalf("refresh %d with the token the app still holds: %d", i, st)
		}
		last = s
	}
	if st, _ := e.do("GET", "/v1/account", bearer(last), nil); st != 200 {
		t.Fatalf("last session: %d", st)
	}
	st, next := e.refresh(last["refresh_token"])
	if st != 200 {
		t.Fatalf("refresh of the last session: %d", st)
	}
	if strings.Contains(e.auditText(next), "refresh_token_reused") {
		t.Fatal("a lost answer was recorded as a theft")
	}
}

// Once the new session served a request, the old token is a theft signal, as before.
func TestRefreshReuseAfterAccessRevokesTheFamily(t *testing.T) {
	e := newEnv(t, nil)
	_, s0 := e.signedIn("used")
	_, s1 := e.refresh(s0["refresh_token"])
	if st, _ := e.do("GET", "/v1/account", bearer(s1), nil); st != 200 {
		t.Fatalf("new session: %d", st)
	}
	if st, _ := e.refresh(s0["refresh_token"]); st != 401 {
		t.Fatalf("reuse accepted: %d", st)
	}
	if st, _ := e.refresh(s1["refresh_token"]); st != 401 {
		t.Fatalf("family not revoked: %d", st)
	}
	if st, _ := e.do("GET", "/v1/account", bearer(s1), nil); st != 401 {
		t.Fatalf("access of a revoked family: %d", st)
	}
}

// Same when the new session was only refreshed.
func TestRefreshReuseAfterNextRefreshRevokesTheFamily(t *testing.T) {
	e := newEnv(t, nil)
	_, s0 := e.signedIn("next")
	_, s1 := e.refresh(s0["refresh_token"])
	st, s2 := e.refresh(s1["refresh_token"])
	if st != 200 {
		t.Fatalf("second refresh: %d", st)
	}
	if st, _ := e.refresh(s0["refresh_token"]); st != 401 {
		t.Fatalf("reuse accepted: %d", st)
	}
	if st, _ := e.do("GET", "/v1/account", bearer(s2), nil); st != 401 {
		t.Fatalf("family not revoked: %d", st)
	}
}

// Two holders of the same old token: whoever comes back with the replaced session, by its
// access token or its refresh token, closes the family for both.
func TestReplacedSessionIsATheftSignal(t *testing.T) {
	for _, with := range []string{"access", "refresh"} {
		t.Run(with, func(t *testing.T) {
			e := newEnv(t, nil)
			_, s0 := e.signedIn("replaced")
			_, s1 := e.refresh(s0["refresh_token"])
			st, s2 := e.refresh(s0["refresh_token"])
			if st != 200 {
				t.Fatalf("second holder: %d", st)
			}
			if with == "access" {
				st, _ = e.do("GET", "/v1/account", bearer(s1), nil)
			} else {
				st, _ = e.refresh(s1["refresh_token"])
			}
			if st != 401 {
				t.Fatalf("replaced session accepted: %d", st)
			}
			if st, _ := e.do("GET", "/v1/account", bearer(s2), nil); st != 401 {
				t.Fatalf("family not revoked: %d", st)
			}
		})
	}
}

// A signed-out session does not come back through the token before it.
func TestSignedOutSessionIsNotReissued(t *testing.T) {
	e := newEnv(t, nil)
	_, s0 := e.signedIn("out")
	_, s1 := e.refresh(s0["refresh_token"])
	if st, _ := e.do("POST", "/v1/auth/logout", bearer(s1), map[string]any{}); st != 204 {
		t.Fatalf("logout: %d", st)
	}
	if st, _ := e.refresh(s0["refresh_token"]); st != 401 {
		t.Fatalf("signed-out session reissued: %d", st)
	}
}

// Expiry still applies to the old token.
func TestExpiredTokenIsNotReissued(t *testing.T) {
	e := newEnv(t, nil)
	d, s0 := e.signedIn("expired")
	if st, _ := e.refresh(s0["refresh_token"]); st != 200 {
		t.Fatalf("refresh: %d", st)
	}
	if _, err := testPool.Exec(context.Background(), `UPDATE sessions SET expires_at = $2 WHERE device_id = $1 AND rotated_at IS NOT NULL`, d.id, time.Now().Add(-time.Minute)); err != nil {
		t.Fatal(err)
	}
	if st, _ := e.refresh(s0["refresh_token"]); st != 401 {
		t.Fatalf("expired token reissued: %d", st)
	}
}

// The first calls of a new session run side by side in the app: none may be refused.
func TestParallelFirstCallsOfANewSession(t *testing.T) {
	e := newEnv(t, nil)
	_, s0 := e.signedIn("parallel")
	_, s1 := e.refresh(s0["refresh_token"])
	var wg sync.WaitGroup
	codes := make([]int, 8)
	for i := range codes {
		wg.Go(func() { codes[i], _ = e.do("GET", "/v1/account", bearer(s1), nil) })
	}
	wg.Wait()
	for _, c := range codes {
		if c != 200 {
			t.Fatalf("first calls: %v", codes)
		}
	}
}
