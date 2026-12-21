package app

// Supervision of the hosted service (relay and account API): readiness, Prometheus metrics,
// push counters. Runbook: docs/release/relay-operations.md. Every series is an aggregate:
// no account, host, device or token ever becomes a label.

import (
	"context"
	"crypto/subtle"
	"fmt"
	"io"
	"net/http"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"fondation-ultra/services/account/internal/logging/httplog"
)

const metricsPrefix = "fondation_account"

// sendBuckets are the upper bounds, in seconds, of the push send latency histograms.
var sendBuckets = []float64{0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10}

// pushResults are the outcomes of one push send, as labels.
var pushResults = []string{"sent", "token_removed", "refused", "unreachable"}

// pushPlatforms are the push gateways, as labels (index of observability.push).
var pushPlatforms = []string{"apns", "fcm"}

// latency is one send latency histogram over sendBuckets.
type latency struct {
	mu     sync.Mutex
	counts [8]uint64
	count  uint64
	sum    float64
}

func (l *latency) observe(d time.Duration) {
	s := d.Seconds()
	l.mu.Lock()
	defer l.mu.Unlock()
	for i, le := range sendBuckets {
		if s <= le {
			l.counts[i]++
			break
		}
	}
	l.count++
	l.sum += s
}

func (l *latency) write(w io.Writer, name, help string) {
	fmt.Fprintf(w, "# HELP %s %s\n# TYPE %s histogram\n", name, help, name)
	l.mu.Lock()
	defer l.mu.Unlock()
	var cum uint64
	for i, le := range sendBuckets {
		cum += l.counts[i]
		fmt.Fprintf(w, "%s_bucket{le=%q} %d\n", name, strconv.FormatFloat(le, 'g', -1, 64), cum)
	}
	fmt.Fprintf(w, "%s_bucket{le=\"+Inf\"} %d\n%s_sum %s\n%s_count %d\n", name, l.count, name,
		strconv.FormatFloat(l.sum, 'g', -1, 64), name, l.count)
}

// observability holds the collectors the handlers feed.
type observability struct {
	started time.Time
	http    *httplog.Metrics

	// push[platform][kind][result]: platform as pushPlatforms, kind 0 alert, 1 live activity.
	push [2][2][4]atomic.Int64
	// sendLatency[platform]: how long the gateway took to answer one send.
	sendLatency [2]latency

	readyFailures atomic.Int64

	// Crash reports (diagnostics.go): reports received and newly stored, requests rejected
	// by reason (diagReasons), reports purged after the retention period.
	diagReceived atomic.Int64
	diagStored   atomic.Int64
	diagRejected [8]atomic.Int64
	diagPurged   atomic.Int64
}

// diagnosticsRejected counts one refused POST /diagnostics under its reason.
func (o *observability) diagnosticsRejected(reason string) {
	for i, r := range diagReasons {
		if r == reason {
			o.diagRejected[i].Add(1)
		}
	}
}

func newObservability() *observability {
	return &observability{started: time.Now(), http: httplog.NewMetrics()}
}

// pushSent records one send through platform ("apns" or "fcm"): its outcome (one of
// pushResults) and how long the gateway took.
func (o *observability) pushSent(platform string, activity bool, result string, d time.Duration) {
	p := -1
	for i, name := range pushPlatforms {
		if name == platform {
			p = i
		}
	}
	if p < 0 {
		return
	}
	kind := 0
	if activity {
		kind = 1
	}
	for i, r := range pushResults {
		if r == result {
			o.push[p][kind][i].Add(1)
		}
	}
	o.sendLatency[p].observe(d)
}

// readyz is the readiness probe: 503 while the relay drains (shutdown began) or when the
// database does not answer within 2 s. /healthz answers the same (Container Apps probe).
func (s *Server) readyz(w http.ResponseWriter, r *http.Request) {
	if s.relay.Draining() {
		writeErr(w, http.StatusServiceUnavailable, "draining", "Shutting down.")
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 2*time.Second)
	defer cancel()
	start := time.Now()
	if err := s.db.Ping(ctx); err != nil {
		s.obs.readyFailures.Add(1)
		writeErr(w, http.StatusServiceUnavailable, "db_unavailable", "Database unavailable.")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok": true, "version": s.cfg.Version, "relay": s.relay.Stats(),
		"db_ping_ms": float64(time.Since(start).Microseconds()) / 1000,
	})
}

// metrics serves every collector in the Prometheus text format. With METRICS_TOKEN set, the
// scraper must send it as a bearer token.
func (s *Server) metrics(w http.ResponseWriter, r *http.Request) {
	if tok := s.cfg.MetricsToken; tok != "" {
		got := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
		if subtle.ConstantTimeCompare([]byte(got), []byte(tok)) != 1 {
			writeErr(w, http.StatusUnauthorized, "unauthorized", "Metrics need a token.")
			return
		}
	}
	w.Header().Set("Content-Type", "text/plain; version=0.0.4")
	w.Header().Set("Cache-Control", "no-store")
	s.writeMetrics(w)
}

func (s *Server) writeMetrics(w io.Writer) {
	metric := func(name, kind, help string, v float64) {
		fmt.Fprintf(w, "# HELP %s %s\n# TYPE %s %s\n%s %s\n", name, help, name, kind, name, strconv.FormatFloat(v, 'g', -1, 64))
	}

	// Relay: live sockets, connects, refusals, bytes (names kept from the first /metrics).
	st := s.relay.Stats()
	metric("fondation_relay_hosts_online", "gauge", "Host (Mac) sockets logged in on this replica.", float64(st.HostsOnline))
	metric("fondation_relay_devices_online", "gauge", "Device sessions (phone or second Mac to a host) on this replica.", float64(st.DevicesOnline))
	metric("fondation_relay_host_connects_total", "counter", "Host logins.", float64(st.HostConnects))
	metric("fondation_relay_device_connects_total", "counter", "Device logins.", float64(st.DeviceConnects))
	metric("fondation_relay_host_offline_refused_total", "counter", "Device logins refused because the host was offline.", float64(st.HostOfflineRefuse))
	metric("fondation_relay_auth_refused_total", "counter", "Relay logins refused (bad token or signature).", float64(st.AuthRefused))
	metric("fondation_relay_rate_limited_total", "counter", "Sockets closed for going over their byte budget.", float64(st.RateLimited))
	metric("fondation_relay_slow_device_drops_total", "counter", "Device sockets dropped because their queue was full.", float64(st.SlowDeviceDrops))
	metric("fondation_relay_bytes_host_to_device_total", "counter", "Bytes relayed from hosts to devices.", float64(st.BytesHostToDevice))
	metric("fondation_relay_bytes_device_to_host_total", "counter", "Bytes relayed from devices to hosts.", float64(st.BytesDeviceToHost))
	draining := 0.0
	if s.relay.Draining() {
		draining = 1
	}
	metric("fondation_relay_draining", "gauge", "1 once shutdown began on this replica.", draining)

	// Push.
	name := "fondation_account_push_sends_total"
	fmt.Fprintf(w, "# HELP %s Push sends by platform (apns, fcm), kind and outcome.\n# TYPE %s counter\n", name, name)
	for p, platform := range pushPlatforms {
		for k, kind := range []string{"alert", "live_activity"} {
			if platform == "fcm" && kind == "live_activity" {
				continue // Live Activities are APNs only.
			}
			for i, res := range pushResults {
				fmt.Fprintf(w, "%s{platform=%q,kind=%q,result=%q} %d\n", name, platform, kind, res, s.obs.push[p][k][i].Load())
			}
		}
	}
	s.obs.sendLatency[0].write(w, "fondation_account_apns_send_duration_seconds", "Time APNs took to answer one send.")
	s.obs.sendLatency[1].write(w, "fondation_account_fcm_send_duration_seconds", "Time FCM took to answer one send.")
	configured := 0.0
	if s.connect != nil && s.connect.apns != nil {
		configured = 1
	}
	metric("fondation_account_push_configured", "gauge", "1 when the APNs key is configured.", configured)

	// Crash reports.
	metric("fondation_account_diagnostics_reports_received_total", "counter", "Crash and hang reports accepted by POST /diagnostics.", float64(s.obs.diagReceived.Load()))
	metric("fondation_account_diagnostics_reports_stored_total", "counter", "Accepted reports that were new (a resent report is stored once).", float64(s.obs.diagStored.Load()))
	name = "fondation_account_diagnostics_rejected_total"
	fmt.Fprintf(w, "# HELP %s POST /diagnostics requests refused, by reason.\n# TYPE %s counter\n", name, name)
	for i, reason := range diagReasons {
		fmt.Fprintf(w, "%s{reason=%q} %d\n", name, reason, s.obs.diagRejected[i].Load())
	}
	metric("fondation_account_diagnostics_reports_purged_total", "counter", "Reports deleted after the 30-day retention.", float64(s.obs.diagPurged.Load()))

	// HTTP: requests by route and status (errors are status 5xx), latency, in flight.
	s.obs.http.WriteText(w, metricsPrefix)
	metric("fondation_account_ready_failures_total", "counter", "Readiness probes that failed on the database.", float64(s.obs.readyFailures.Load()))

	// Database pool.
	if s.db != nil {
		ps := s.db.Stat()
		metric("fondation_account_db_conns_total", "gauge", "Database connections open.", float64(ps.TotalConns()))
		metric("fondation_account_db_conns_acquired", "gauge", "Database connections in use.", float64(ps.AcquiredConns()))
		metric("fondation_account_db_conns_max", "gauge", "Database pool size.", float64(ps.MaxConns()))
		metric("fondation_account_db_acquire_wait_seconds_total", "counter", "Time spent waiting for a database connection.", ps.AcquireDuration().Seconds())
		metric("fondation_account_db_empty_acquire_total", "counter", "Acquires that had to wait for a free connection.", float64(ps.EmptyAcquireCount()))
	}

	// Process.
	var ms runtime.MemStats
	runtime.ReadMemStats(&ms)
	metric("fondation_account_goroutines", "gauge", "Goroutines (about 3 per relay socket).", float64(runtime.NumGoroutine()))
	metric("fondation_account_heap_inuse_bytes", "gauge", "Go heap in use.", float64(ms.HeapInuse))
	metric("fondation_account_memory_sys_bytes", "gauge", "Memory obtained from the OS by the Go runtime.", float64(ms.Sys))
	metric("fondation_account_uptime_seconds", "gauge", "Seconds since this replica started.", time.Since(s.obs.started).Seconds())
	fmt.Fprintf(w, "# HELP fondation_account_build_info Version of this replica.\n# TYPE fondation_account_build_info gauge\nfondation_account_build_info{version=%q} 1\n", s.cfg.Version)
}
