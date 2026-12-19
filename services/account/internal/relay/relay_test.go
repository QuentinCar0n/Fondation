package relay

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/gorilla/websocket"
	"github.com/rs/zerolog"
)

type fakeAuth struct{}

func (fakeAuth) AuthHost(_ context.Context, token string, _, _ []byte) (Principal, error) {
	return Principal{AccountID: "acct", ID: token}, nil
}
func (fakeAuth) AuthDevice(_ context.Context, token string, _, _ []byte, _ string) (Principal, error) {
	return Principal{AccountID: "acct", ID: token}, nil
}
func (fakeAuth) HostSeen(context.Context, string) {}

func dial(t *testing.T, base, path, token string) *websocket.Conn {
	t.Helper()
	ws, _, err := websocket.DefaultDialer.Dial("ws"+strings.TrimPrefix(base, "http")+path, nil)
	if err != nil {
		t.Fatal(err)
	}
	if _, _, err := ws.ReadMessage(); err != nil { // challenge
		t.Fatal(err)
	}
	auth, _ := json.Marshal(map[string]string{"type": "auth", "token": token, "sig": base64.RawURLEncoding.EncodeToString([]byte("sig"))})
	_ = ws.WriteMessage(websocket.TextMessage, auth)
	_, msg, err := ws.ReadMessage()
	if err != nil || !bytes.Contains(msg, []byte(`"ready"`)) {
		t.Fatalf("login: %s %v", msg, err)
	}
	return ws
}

func newRelay(t *testing.T) (*Hub, *httptest.Server) {
	h := NewHub(fakeAuth{}, zerolog.Nop())
	mux := http.NewServeMux()
	mux.HandleFunc("GET /v1/relay/host", h.ServeHost)
	mux.HandleFunc("GET /v1/relay/connect", h.ServeDevice)
	srv := httptest.NewServer(mux)
	t.Cleanup(srv.Close)
	return h, srv
}

func openChannel(t *testing.T, host *websocket.Conn) []byte {
	t.Helper()
	_ = host.SetReadDeadline(time.Now().Add(3 * time.Second))
	_, msg, err := host.ReadMessage()
	if err != nil {
		t.Fatal(err)
	}
	var o struct{ Type, Channel string }
	_ = json.Unmarshal(msg, &o)
	if o.Type != "open" {
		t.Fatalf("expected open, got %s", msg)
	}
	ch, _ := hex.DecodeString(o.Channel)
	return ch
}

// A phone that stops reading (weak network, suspended app) must not stall the host socket:
// the other phone keeps receiving, and the slow one is disconnected (its mux session resumes).
func TestSlowDeviceNeverStallsTheHost(t *testing.T) {
	h, srv := newRelay(t)
	host := dial(t, srv.URL, "/v1/relay/host", "host_1")
	defer host.Close()
	slow := dial(t, srv.URL, "/v1/relay/connect?host=host_1", "dev_slow")
	defer slow.Close()
	chSlow := openChannel(t, host)
	fast := dial(t, srv.URL, "/v1/relay/connect?host=host_1", "dev_fast")
	defer fast.Close()
	chFast := openChannel(t, host)

	// The slow device is dropped after deviceQueue frames (plus what the kernel buffers), so
	// the test needs many frames, not big ones. Every byte also counts against the host
	// socket's own budget (hostBurst): going over it closes the host for rate limiting, which
	// is a different rule than the one tested here. Keep the whole run well under it.
	const (
		want      = 400
		maxFrames = 2400
		frameSize = 16 * 1024
	)
	if total := maxFrames * (16 + frameSize); total > hostBurst/2 {
		t.Fatalf("the test would send %d bytes, past half the host budget (%d)", total, hostBurst)
	}
	payload := bytes.Repeat([]byte{7}, frameSize)
	got := make(chan int, 1)
	go func() {
		n := 0
		_ = fast.SetReadDeadline(time.Now().Add(20 * time.Second))
		for n < want {
			kind, _, err := fast.ReadMessage()
			if err != nil {
				break
			}
			if kind == websocket.BinaryMessage {
				n++
			}
		}
		got <- n
	}()
	start := time.Now()
	sentFast := 0
	sentSlow, droppedAt := 0, -1
	for i := 0; i < maxFrames && sentFast < want; i++ {
		_ = host.SetWriteDeadline(time.Now().Add(5 * time.Second))
		if err := host.WriteMessage(websocket.BinaryMessage, append(append([]byte{}, chSlow...), payload...)); err != nil {
			t.Fatalf("host write blocked or failed: %v (stats %+v)", err, h.Stats())
		}
		sentSlow++
		if droppedAt < 0 && h.Metrics.SlowDeviceDrops.Load() > 0 {
			droppedAt = sentSlow
		}
		if i%5 == 0 {
			if err := host.WriteMessage(websocket.BinaryMessage, append(append([]byte{}, chFast...), payload...)); err != nil {
				t.Fatalf("host write failed: %v (stats %+v)", err, h.Stats())
			}
			sentFast++
		}
	}
	n := <-got
	elapsed := time.Since(start)
	st := h.Stats()
	t.Logf("RELAY_SLOW_CONSUMER fast_frames=%d/%d slow_frames=%d dropped_at=%d elapsed_ms=%d slow_drops=%d", n, want, sentSlow, droppedAt, elapsed.Milliseconds(), st.SlowDeviceDrops)
	if st.RateLimited != 0 {
		t.Fatalf("the host socket was rate limited: %+v", st)
	}
	if n != want {
		t.Fatalf("fast device got %d/%d frames", n, want)
	}
	if st.SlowDeviceDrops < 1 {
		t.Fatalf("the slow device should have been dropped")
	}
}

func TestShutdownSaysGoingAway(t *testing.T) {
	h, srv := newRelay(t)
	host := dial(t, srv.URL, "/v1/relay/host", "host_2")
	defer host.Close()
	dev := dial(t, srv.URL, "/v1/relay/connect?host=host_2", "dev_2")
	defer dev.Close()
	_ = openChannel(t, host)
	if s := h.Stats(); s.HostsOnline != 1 || s.DevicesOnline != 1 {
		t.Fatalf("stats %+v", s)
	}
	h.Shutdown()
	for _, c := range []*websocket.Conn{host, dev} {
		_ = c.SetReadDeadline(time.Now().Add(2 * time.Second))
		for {
			_, _, err := c.ReadMessage()
			if err == nil {
				continue
			}
			if !websocket.IsCloseError(err, websocket.CloseGoingAway) {
				t.Fatalf("want going away, got %v", err)
			}
			break
		}
	}
}
