package app

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/rs/zerolog"

	"fondation-ultra/services/account/internal/config"
	"fondation-ultra/services/account/internal/ratelimit"
	"fondation-ultra/services/account/internal/relay"
)

// fakeDiagStore records what the handler stores and what the purge is asked to delete.
type fakeDiagStore struct {
	mu        sync.Mutex
	rows      []fakeDiagRow
	insertErr error
	cutoff    time.Time
}

type fakeDiagRow struct {
	receivedAt                      time.Time
	platform, appVersion, osVersion string
	body                            string
}

func (f *fakeDiagStore) insert(_ context.Context, at time.Time, platform, app, osv string, bodies []string) (int64, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.insertErr != nil {
		return 0, f.insertErr
	}
	for _, b := range bodies {
		f.rows = append(f.rows, fakeDiagRow{at, platform, app, osv, b})
	}
	return int64(len(bodies)), nil
}

func (f *fakeDiagStore) purge(_ context.Context, cutoff time.Time) (int64, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.cutoff = cutoff
	kept := f.rows[:0]
	var n int64
	for _, r := range f.rows {
		if r.receivedAt.Before(cutoff) {
			n++
			continue
		}
		kept = append(kept, r)
	}
	f.rows = kept
	return n, nil
}

var diagNow = time.Date(2026, 12, 18, 12, 0, 0, 0, time.UTC)

func diagServer(store diagnosticsStore, burst int) *Server {
	return &Server{
		cfg:   config.Config{Version: "test"},
		log:   zerolog.Nop(),
		obs:   newObservability(),
		relay: relay.NewHub(nil, zerolog.Nop()),
		now:   func() time.Time { return diagNow },
		diag:  &diagnosticsState{store: store, rate: ratelimit.New(burst, time.Hour)},
	}
}

// diagPayload is a batch exactly as FondationKit encodes it (sorted keys, ISO 8601 dates).
func diagPayload(n int, detail string) map[string]any {
	reports := make([]map[string]any, n)
	for i := range reports {
		reports[i] = map[string]any{
			"id": "report-" + strings.Repeat("x", i+1), "kind": "crash", "timestamp": "2026-12-18T09:12:00Z",
			"appVersion": "0.1.0", "build": "10099", "summary": "SIGABRT, Namespace SIGNAL, Code 0x6",
			"frames": []string{"libsystem_kernel.dylib +0x9650", "FondationMac +0xff"}, "detail": detail,
		}
	}
	return map[string]any{"schema": 1, "platform": "mac", "osVersion": "26.1.0", "appVersion": "0.1.0", "build": "10099", "reports": reports}
}

func postDiag(t *testing.T, s *Server, contentType string, body []byte, ip string) (int, map[string]any) {
	t.Helper()
	req := httptest.NewRequest(http.MethodPost, "/diagnostics", bytes.NewReader(body))
	if contentType != "" {
		req.Header.Set("Content-Type", contentType)
	}
	req.RemoteAddr = ip + ":5000"
	rec := httptest.NewRecorder()
	s.receiveDiagnostics(rec, req)
	var out map[string]any
	_ = json.Unmarshal(rec.Body.Bytes(), &out)
	return rec.Code, out
}

func mustJSON(t *testing.T, v any) []byte {
	t.Helper()
	b, err := json.Marshal(v)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func errCode(out map[string]any) string {
	e, _ := out["error"].(map[string]any)
	c, _ := e["code"].(string)
	return c
}

func diagMetrics(t *testing.T, s *Server) string {
	t.Helper()
	_, body := scrape(t, s, "")
	return body
}

func TestDiagnosticsValidBatchIsStoredWithoutIdentifiers(t *testing.T) {
	store := &fakeDiagStore{}
	s := diagServer(store, 20)
	payload := diagPayload(diagMaxBatch, `{"callStackTree":{}}`)
	payload["deviceId"] = "must-not-be-stored" // unknown fields are dropped
	code, out := postDiag(t, s, "application/json; charset=utf-8", mustJSON(t, payload), "203.0.113.7")
	if code != http.StatusOK || out["stored"] != float64(diagMaxBatch) {
		t.Fatalf("status %d, body %v", code, out)
	}
	if len(store.rows) != diagMaxBatch {
		t.Fatalf("stored %d rows", len(store.rows))
	}
	row := store.rows[0]
	if row.platform != "mac" || row.appVersion != "0.1.0" || row.osVersion != "26.1.0" || !row.receivedAt.Equal(diagNow) {
		t.Fatalf("row metadata %+v", row)
	}
	for _, forbidden := range []string{"203.0.113.7", "must-not-be-stored", "deviceId"} {
		if strings.Contains(row.body, forbidden) {
			t.Fatalf("body keeps %q: %s", forbidden, row.body)
		}
	}
	var rep diagReport
	if err := json.Unmarshal([]byte(row.body), &rep); err != nil || rep.Kind != "crash" || len(rep.Frames) != 2 || rep.Detail != `{"callStackTree":{}}` {
		t.Fatalf("body %s (%v)", row.body, err)
	}
	if m := diagMetrics(t, s); !strings.Contains(m, "fondation_account_diagnostics_reports_received_total 25") {
		t.Fatalf("received metric missing:\n%s", m)
	}
}

func TestDiagnosticsRejectsOversize(t *testing.T) {
	store := &fakeDiagStore{}
	s := diagServer(store, 100)

	// One report over the per-report limit.
	code, out := postDiag(t, s, "application/json", mustJSON(t, diagPayload(1, strings.Repeat("a", diagMaxDetail+1))), "198.51.100.1")
	if code != http.StatusRequestEntityTooLarge || errCode(out) != "report_too_large" {
		t.Fatalf("report: status %d, %v", code, out)
	}
	// A request over the body limit, every report within its own limit.
	big := diagPayload(diagMaxBatch, strings.Repeat("\x01", 30000)) // escaped as \u0001: 6 bytes each
	code, out = postDiag(t, s, "application/json", mustJSON(t, big), "198.51.100.1")
	if code != http.StatusRequestEntityTooLarge || errCode(out) != "too_large" {
		t.Fatalf("body: status %d, %v", code, out)
	}
	// More than 25 reports.
	code, out = postDiag(t, s, "application/json", mustJSON(t, diagPayload(diagMaxBatch+1, "x")), "198.51.100.1")
	if code != http.StatusBadRequest || errCode(out) != "batch_size" {
		t.Fatalf("batch: status %d, %v", code, out)
	}
	if len(store.rows) != 0 {
		t.Fatalf("stored %d rows", len(store.rows))
	}
	m := diagMetrics(t, s)
	for _, want := range []string{
		`fondation_account_diagnostics_rejected_total{reason="report_too_large"} 1`,
		`fondation_account_diagnostics_rejected_total{reason="too_large"} 1`,
		`fondation_account_diagnostics_rejected_total{reason="batch_size"} 1`,
	} {
		if !strings.Contains(m, want) {
			t.Errorf("missing %q", want)
		}
	}
}

func TestDiagnosticsRejectsBadJSONAndContentType(t *testing.T) {
	store := &fakeDiagStore{}
	s := diagServer(store, 100)
	cases := []struct {
		name, contentType, body, code string
		status                        int
	}{
		{"truncated", "application/json", `{"schema":1,"reports":[`, "bad_json", http.StatusBadRequest},
		{"wrong type", "application/json", `{"schema":"one"}`, "bad_json", http.StatusBadRequest},
		{"schema 2", "application/json", `{"schema":2,"platform":"mac","osVersion":"26","appVersion":"1","reports":[]}`, "invalid", http.StatusBadRequest},
		{"unknown kind", "application/json", strings.Replace(string(mustJSON(t, diagPayload(1, "x"))), `"crash"`, `"other"`, 1), "invalid", http.StatusBadRequest},
		{"no content type", "", string(mustJSON(t, diagPayload(1, "x"))), "content_type", http.StatusUnsupportedMediaType},
		{"form", "application/x-www-form-urlencoded", "a=b", "content_type", http.StatusUnsupportedMediaType},
	}
	for _, c := range cases {
		code, out := postDiag(t, s, c.contentType, []byte(c.body), "192.0.2.10")
		if code != c.status || errCode(out) != c.code {
			t.Errorf("%s: status %d, %v", c.name, code, out)
		}
	}
	if len(store.rows) != 0 {
		t.Fatalf("stored %d rows", len(store.rows))
	}
}

func TestDiagnosticsRateLimitPerIP(t *testing.T) {
	store := &fakeDiagStore{}
	s := diagServer(store, 2)
	body := mustJSON(t, diagPayload(1, "x"))
	for i := 0; i < 2; i++ {
		if code, out := postDiag(t, s, "application/json", body, "192.0.2.1"); code != http.StatusOK {
			t.Fatalf("request %d: %d %v", i, code, out)
		}
	}
	code, out := postDiag(t, s, "application/json", body, "192.0.2.1")
	if code != http.StatusTooManyRequests || errCode(out) != "rate_limited" {
		t.Fatalf("third request: %d %v", code, out)
	}
	// Another address has its own budget.
	if code, _ := postDiag(t, s, "application/json", body, "192.0.2.2"); code != http.StatusOK {
		t.Fatalf("other ip: %d", code)
	}
	if m := diagMetrics(t, s); !strings.Contains(m, `fondation_account_diagnostics_rejected_total{reason="rate_limited"} 1`) {
		t.Fatalf("rate limit metric missing")
	}
}

func TestDiagnosticsStoreFailureIs500(t *testing.T) {
	s := diagServer(&fakeDiagStore{insertErr: errors.New("db down")}, 10)
	code, _ := postDiag(t, s, "application/json", mustJSON(t, diagPayload(1, "x")), "192.0.2.3")
	if code != http.StatusInternalServerError {
		t.Fatalf("status %d", code)
	}
}

func TestDiagnosticsPurgeDropsReportsOlderThan30Days(t *testing.T) {
	store := &fakeDiagStore{rows: []fakeDiagRow{
		{receivedAt: diagNow.Add(-31 * 24 * time.Hour), body: "old"},
		{receivedAt: diagNow.Add(-29 * 24 * time.Hour), body: "recent"},
	}}
	s := diagServer(store, 10)
	n, err := s.purgeDiagnostics(context.Background())
	if err != nil || n != 1 {
		t.Fatalf("purged %d, %v", n, err)
	}
	if !store.cutoff.Equal(diagNow.Add(-30 * 24 * time.Hour)) {
		t.Fatalf("cutoff %v", store.cutoff)
	}
	if len(store.rows) != 1 || store.rows[0].body != "recent" {
		t.Fatalf("rows %+v", store.rows)
	}
	if m := diagMetrics(t, s); !strings.Contains(m, "fondation_account_diagnostics_reports_purged_total 1") {
		t.Fatalf("purge metric missing")
	}
}

// Against Postgres (ACCOUNT_TEST_DATABASE_URL): the route, the migration, deduplication and
// the purge SQL.
func TestDiagnosticsPostgresStoreAndPurge(t *testing.T) {
	e := newEnv(t, nil)
	ctx := context.Background()
	if _, err := testPool.Exec(ctx, `DELETE FROM diagnostic_reports`); err != nil {
		t.Fatal(err)
	}
	body := mustJSON(t, diagPayload(3, "detail with \x00 nul"))
	post := func() map[string]any {
		req, _ := http.NewRequest(http.MethodPost, e.ts.URL+"/diagnostics", bytes.NewReader(body))
		req.Header.Set("Content-Type", "application/json")
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		var out map[string]any
		_ = json.NewDecoder(resp.Body).Decode(&out)
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("status %d %v", resp.StatusCode, out)
		}
		return out
	}
	if out := post(); out["stored"] != float64(3) {
		t.Fatalf("first post %v", out)
	}
	if out := post(); out["stored"] != float64(0) { // the same reports again: kept once
		t.Fatalf("second post %v", out)
	}
	var count int
	var kind, osv string
	if err := testPool.QueryRow(ctx, `SELECT count(*), min(body->>'kind'), min(os_version) FROM diagnostic_reports`).Scan(&count, &kind, &osv); err != nil {
		t.Fatal(err)
	}
	if count != 3 || kind != "crash" || osv != "26.1.0" {
		t.Fatalf("rows %d %q %q", count, kind, osv)
	}
	if _, err := testPool.Exec(ctx, `UPDATE diagnostic_reports SET received_at = now() - interval '31 days' WHERE body->>'id' = 'report-x'`); err != nil {
		t.Fatal(err)
	}
	n, err := e.s.purgeDiagnostics(ctx)
	if err != nil || n != 1 {
		t.Fatalf("purged %d, %v", n, err)
	}
	if err := testPool.QueryRow(ctx, `SELECT count(*) FROM diagnostic_reports`).Scan(&count); err != nil || count != 2 {
		t.Fatalf("left %d, %v", count, err)
	}
}
