package app

// Crash and hang reports from the apps ("Share crash reports", opt-in, off by default).
//
// `POST /diagnostics` takes one batch of schema 1 (docs/release/crash-reports.md): at most 25
// reports, already redacted by the app. The route is public (no account, no device token) and
// rate limited per client IP in memory only. Stored per report: the report body, platform, app
// version, OS version and received_at. Never an account id, a device id or an IP address.
// Rows are purged after 30 days. Report contents never reach a log line.

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"mime"
	"net/http"
	"strings"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"

	"fondation-ultra/services/account/internal/logging"
	"fondation-ultra/services/account/internal/ratelimit"
)

// Limits of one request. The app cuts a report's detail to 64 KiB, so a full batch of 25 is
// about 1.6 MiB before JSON escaping; 4 MiB leaves room for escaping.
const (
	diagMaxBody      = 4 << 20
	diagMaxBatch     = 25
	diagMaxReport    = 96 << 10 // sum of one report's decoded fields
	diagMaxDetail    = 80 << 10
	diagMaxSummary   = 2 << 10
	diagMaxFrames    = 64
	diagMaxFrame     = 512
	diagMaxShort     = 64 // versions, build
	diagMaxID        = 128
	diagRetention    = 30 * 24 * time.Hour
	diagPurgeEvery   = time.Hour
	diagSchema       = 1
	diagContentType  = "application/json"
	diagRateBurst    = 20
	diagRateInterval = time.Hour
)

// diagReasons label fondation_account_diagnostics_rejected_total. The order is the index in
// observability.diagRejected.
var diagReasons = []string{"rate_limited", "content_type", "too_large", "bad_json", "invalid", "batch_size", "report_too_large", "store_failed"}

var diagKinds = map[string]bool{"crash": true, "hang": true, "cpuException": true, "diskWriteException": true, "dailyMetrics": true}

var diagPlatforms = map[string]bool{"mac": true, "ios": true}

// diagBatch is one upload (DiagnosticsUploadPayload in FondationKit). Unknown fields are
// ignored and never stored: only the fields below are kept.
type diagBatch struct {
	Schema     int          `json:"schema"`
	Platform   string       `json:"platform"`
	OSVersion  string       `json:"osVersion"`
	AppVersion string       `json:"appVersion"`
	Build      string       `json:"build"`
	Reports    []diagReport `json:"reports"`
}

type diagReport struct {
	ID         string    `json:"id"`
	Kind       string    `json:"kind"`
	Timestamp  time.Time `json:"timestamp"`
	AppVersion string    `json:"appVersion"`
	Build      string    `json:"build"`
	Summary    string    `json:"summary"`
	Frames     []string  `json:"frames"`
	Detail     string    `json:"detail"`
}

// diagnosticsStore keeps the reports. The Postgres one is the only real one; tests plug a fake.
type diagnosticsStore interface {
	// insert stores the bodies (JSON objects) of one batch and returns how many were new.
	insert(ctx context.Context, receivedAt time.Time, platform, appVersion, osVersion string, bodies []string) (int64, error)
	// purge deletes the reports received before cutoff and returns how many went.
	purge(ctx context.Context, cutoff time.Time) (int64, error)
}

type pgDiagnosticsStore struct{ db *pgxpool.Pool }

func (p pgDiagnosticsStore) insert(ctx context.Context, receivedAt time.Time, platform, appVersion, osVersion string, bodies []string) (int64, error) {
	tag, err := p.db.Exec(ctx, `INSERT INTO diagnostic_reports (received_at, platform, app_version, os_version, body)
		SELECT $1, $2, $3, $4, b::jsonb FROM unnest($5::text[]) AS b
		ON CONFLICT ((body->>'id')) DO NOTHING`, receivedAt, platform, appVersion, osVersion, bodies)
	if err != nil {
		return 0, err
	}
	return tag.RowsAffected(), nil
}

func (p pgDiagnosticsStore) purge(ctx context.Context, cutoff time.Time) (int64, error) {
	tag, err := p.db.Exec(ctx, `DELETE FROM diagnostic_reports WHERE received_at < $1`, cutoff)
	if err != nil {
		return 0, err
	}
	return tag.RowsAffected(), nil
}

type diagnosticsState struct {
	store diagnosticsStore
	rate  *ratelimit.Limiter // per client IP, memory only
}

// initDiagnostics wires the store, the limiter and the hourly purge.
func (s *Server) initDiagnostics() {
	s.diag = &diagnosticsState{store: pgDiagnosticsStore{db: s.db}, rate: ratelimit.New(diagRateBurst, diagRateInterval)}
	go s.diagnosticsJanitor()
}

func (s *Server) diagnosticsJanitor() {
	t := time.NewTicker(diagPurgeEvery)
	defer t.Stop()
	for range t.C {
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		_, _ = s.purgeDiagnostics(ctx)
		cancel()
	}
}

// purgeDiagnostics deletes the reports older than diagRetention. The error is logged here.
func (s *Server) purgeDiagnostics(ctx context.Context) (int64, error) {
	n, err := s.diag.store.purge(ctx, s.now().Add(-diagRetention))
	if err != nil {
		s.log.Warn().Err(err).Msg("diagnostics_purge_failed")
		return 0, err
	}
	s.obs.diagPurged.Add(n)
	if n > 0 {
		s.log.Info().Int64("reports", n).Msg("diagnostics_purged")
	}
	return n, nil
}

func (s *Server) rejectDiagnostics(w http.ResponseWriter, r *http.Request, status int, reason, msg string) {
	s.obs.diagnosticsRejected(reason)
	logging.Ctx(r.Context()).Debug().Str("reason", reason).Int("status", status).Msg("diagnostics_rejected")
	writeErr(w, status, reason, msg)
}

// receiveDiagnostics is POST /diagnostics.
func (s *Server) receiveDiagnostics(w http.ResponseWriter, r *http.Request) {
	if !s.diag.rate.Allow(s.clientIP(r)) {
		w.Header().Set("Retry-After", "3600")
		s.rejectDiagnostics(w, r, http.StatusTooManyRequests, "rate_limited", "Too many reports. Try again later.")
		return
	}
	if mt, _, err := mime.ParseMediaType(r.Header.Get("Content-Type")); err != nil || mt != diagContentType {
		s.rejectDiagnostics(w, r, http.StatusUnsupportedMediaType, "content_type", "Send application/json.")
		return
	}
	if r.ContentLength > diagMaxBody {
		s.rejectDiagnostics(w, r, http.StatusRequestEntityTooLarge, "too_large", "The batch is too large.")
		return
	}
	raw, err := io.ReadAll(http.MaxBytesReader(w, r.Body, diagMaxBody))
	if err != nil {
		var tooBig *http.MaxBytesError
		if errors.As(err, &tooBig) {
			s.rejectDiagnostics(w, r, http.StatusRequestEntityTooLarge, "too_large", "The batch is too large.")
			return
		}
		s.rejectDiagnostics(w, r, http.StatusBadRequest, "bad_json", "The body could not be read.")
		return
	}
	var b diagBatch
	if err := json.Unmarshal(raw, &b); err != nil {
		s.rejectDiagnostics(w, r, http.StatusBadRequest, "bad_json", "The body is not a valid report batch.")
		return
	}
	if status, reason, msg := validateDiagBatch(&b); reason != "" {
		s.rejectDiagnostics(w, r, status, reason, msg)
		return
	}
	bodies := make([]string, 0, len(b.Reports))
	for _, rep := range b.Reports {
		body, err := json.Marshal(rep)
		if err != nil {
			s.rejectDiagnostics(w, r, http.StatusBadRequest, "invalid", "A report could not be encoded.")
			return
		}
		bodies = append(bodies, string(body))
	}
	stored, err := s.diag.store.insert(r.Context(), s.now().UTC(), b.Platform, b.AppVersion, b.OSVersion, bodies)
	if err != nil {
		s.obs.diagnosticsRejected("store_failed")
		s.internalErr(w, r, err, "diagnostics_store_failed")
		return
	}
	s.obs.diagReceived.Add(int64(len(b.Reports)))
	s.obs.diagStored.Add(stored)
	logging.Ctx(r.Context()).Info().Int("reports", len(b.Reports)).Int64("stored", stored).
		Str("platform", b.Platform).Str("app_version", b.AppVersion).Msg("diagnostics_received")
	writeJSON(w, http.StatusOK, map[string]int64{"received": int64(len(b.Reports)), "stored": stored})
}

// validateDiagBatch checks one decoded batch and cleans its strings in place. It returns an
// empty reason when the batch is acceptable.
func validateDiagBatch(b *diagBatch) (int, string, string) {
	bad := func(msg string) (int, string, string) { return http.StatusBadRequest, "invalid", msg }
	if b.Schema != diagSchema {
		return bad("Unknown schema.")
	}
	if !diagPlatforms[b.Platform] {
		return bad("Unknown platform.")
	}
	if b.OSVersion == "" || b.AppVersion == "" || !printable(b.OSVersion, diagMaxShort) || !printable(b.AppVersion, diagMaxShort) || !printable(b.Build, diagMaxShort) {
		return bad("Missing or invalid version.")
	}
	if len(b.Reports) == 0 || len(b.Reports) > diagMaxBatch {
		return http.StatusBadRequest, "batch_size", "Send between 1 and 25 reports."
	}
	for i := range b.Reports {
		rep := &b.Reports[i]
		if rep.ID == "" || !printable(rep.ID, diagMaxID) || !diagKinds[rep.Kind] || rep.Timestamp.IsZero() {
			return bad("A report has no id, kind or timestamp.")
		}
		if !printable(rep.AppVersion, diagMaxShort) || !printable(rep.Build, diagMaxShort) {
			return bad("A report has an invalid version.")
		}
		size := len(rep.ID) + len(rep.Kind) + len(rep.AppVersion) + len(rep.Build) + len(rep.Summary) + len(rep.Detail)
		if len(rep.Summary) > diagMaxSummary || len(rep.Detail) > diagMaxDetail || len(rep.Frames) > diagMaxFrames {
			return http.StatusRequestEntityTooLarge, "report_too_large", "A report is too large."
		}
		for _, f := range rep.Frames {
			if len(f) > diagMaxFrame {
				return http.StatusRequestEntityTooLarge, "report_too_large", "A report is too large."
			}
			size += len(f)
		}
		if size > diagMaxReport {
			return http.StatusRequestEntityTooLarge, "report_too_large", "A report is too large."
		}
		// Postgres jsonb refuses U+0000; nothing useful is lost.
		rep.Summary = stripNUL(rep.Summary)
		rep.Detail = stripNUL(rep.Detail)
		for j := range rep.Frames {
			rep.Frames[j] = stripNUL(rep.Frames[j])
		}
		if rep.Frames == nil {
			rep.Frames = []string{}
		}
	}
	return 0, "", ""
}

// printable accepts a short label (id, version, build): no control character, at most max bytes.
func printable(v string, max int) bool {
	if len(v) > max {
		return false
	}
	for _, c := range v {
		if c < 0x20 || c == 0x7f {
			return false
		}
	}
	return true
}

func stripNUL(s string) string { return strings.ReplaceAll(s, "\x00", "") }
