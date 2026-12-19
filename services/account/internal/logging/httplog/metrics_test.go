package httplog

import (
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/rs/zerolog"
)

// Repo-local (not a shared file): the hooks count requests by matched route and status.
func TestWithMetricsCountsRoutesStatusesAndLatency(t *testing.T) {
	m := NewMetrics()
	mux := http.NewServeMux()
	mux.HandleFunc("GET /v1/things/{id}", func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(http.StatusOK) })
	mux.HandleFunc("GET /boom", func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(http.StatusBadGateway) })
	h := Middleware(zerolog.New(io.Discard), "account", WithMetrics(m))(mux)
	for _, p := range []string{"/v1/things/acct_secret_1", "/v1/things/acct_secret_2", "/boom", "/nope"} {
		h.ServeHTTP(httptest.NewRecorder(), httptest.NewRequest(http.MethodGet, p, nil))
	}
	var b strings.Builder
	m.WriteText(&b, "fondation_account")
	out := b.String()
	for _, want := range []string{
		`fondation_account_http_requests_total{module="account",method="GET",route="GET /v1/things/{id}",status="200"} 2`,
		`fondation_account_http_requests_total{module="account",method="GET",route="GET /boom",status="502"} 1`,
		`route="unmatched",status="404"} 1`,
		`fondation_account_http_request_duration_seconds_count{module="account",method="GET",route="GET /v1/things/{id}"} 2`,
		`fondation_account_http_requests_in_flight{module="account"} 0`,
	} {
		if !strings.Contains(out, want) {
			t.Errorf("missing %q in\n%s", want, out)
		}
	}
	if strings.Contains(out, "acct_secret") {
		t.Fatal("a raw path leaked into a label")
	}
	if got := m.Requests(500, 599); got != 1 {
		t.Fatalf("5xx = %d", got)
	}
}
