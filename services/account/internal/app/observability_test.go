package app

import (
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/rs/zerolog"

	"fondation-ultra/services/account/internal/apns"
	"fondation-ultra/services/account/internal/config"
	"fondation-ultra/services/account/internal/relay"
)

func observedServer(token string) *Server {
	return &Server{
		cfg:   config.Config{Version: "test", MetricsToken: token},
		obs:   newObservability(),
		relay: relay.NewHub(nil, zerolog.Nop()),
	}
}

func scrape(t *testing.T, s *Server, auth string) (int, string) {
	t.Helper()
	req := httptest.NewRequest(http.MethodGet, "/metrics", nil)
	if auth != "" {
		req.Header.Set("Authorization", "Bearer "+auth)
	}
	rec := httptest.NewRecorder()
	s.metrics(rec, req)
	return rec.Code, rec.Body.String()
}

func TestMetricsExposeRelayPushProcessAndBuild(t *testing.T) {
	s := observedServer("")
	s.obs.pushSent(false, pushOutcome(apns.Result{Status: http.StatusOK}, nil), 80*time.Millisecond)
	s.obs.pushSent(true, pushOutcome(apns.Result{}, errors.New("dial")), 3*time.Second)
	code, body := scrape(t, s, "")
	if code != http.StatusOK {
		t.Fatalf("status %d", code)
	}
	for _, want := range []string{
		"fondation_relay_hosts_online 0",
		"fondation_relay_draining 0",
		`fondation_account_push_sends_total{kind="alert",result="sent"} 1`,
		`fondation_account_push_sends_total{kind="live_activity",result="unreachable"} 1`,
		`fondation_account_apns_send_duration_seconds_bucket{le="0.1"} 1`,
		`fondation_account_apns_send_duration_seconds_bucket{le="+Inf"} 2`,
		"fondation_account_apns_send_duration_seconds_count 2",
		"fondation_account_push_configured 0",
		"# TYPE fondation_account_goroutines gauge",
		`fondation_account_build_info{version="test"} 1`,
	} {
		if !strings.Contains(body, want) {
			t.Errorf("missing %q in\n%s", want, body)
		}
	}
}

func TestMetricsTokenIsEnforcedWhenSet(t *testing.T) {
	s := observedServer("s3cret")
	if code, _ := scrape(t, s, ""); code != http.StatusUnauthorized {
		t.Fatalf("no token: %d", code)
	}
	if code, _ := scrape(t, s, "wrong"); code != http.StatusUnauthorized {
		t.Fatalf("wrong token: %d", code)
	}
	if code, _ := scrape(t, s, "s3cret"); code != http.StatusOK {
		t.Fatalf("right token: %d", code)
	}
}

// Once shutdown began, readiness fails at once (without touching the database) so the ingress
// stops sending new sockets to this replica.
func TestReadinessFailsWhileDraining(t *testing.T) {
	s := observedServer("")
	s.relay.Shutdown()
	rec := httptest.NewRecorder()
	s.readyz(rec, httptest.NewRequest(http.MethodGet, "/readyz", nil))
	if rec.Code != http.StatusServiceUnavailable || !strings.Contains(rec.Body.String(), "draining") {
		t.Fatalf("got %d %s", rec.Code, rec.Body.String())
	}
	if _, body := scrape(t, s, ""); !strings.Contains(body, "fondation_relay_draining 1") {
		t.Fatal("draining gauge not set")
	}
}

func TestPushOutcomeNames(t *testing.T) {
	cases := map[string]string{
		pushOutcome(apns.Result{Status: 200}, nil):                         "sent",
		pushOutcome(apns.Result{Status: 410, Reason: "Unregistered"}, nil): "token_removed",
		pushOutcome(apns.Result{Status: 429, Reason: "TooMany"}, nil):      "refused",
		pushOutcome(apns.Result{}, errors.New("x")):                        "unreachable",
	}
	for got, want := range cases {
		if got != want {
			t.Errorf("got %s want %s", got, want)
		}
	}
}
