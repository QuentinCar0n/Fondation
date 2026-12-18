package httplog

// Repo-local, like metrics.go of the canonical repo: not one of the shared files (see
// copy_test.go). The canonical one registers Prometheus collectors; this service has no
// Prometheus client, so the same hooks feed a small dependency-free registry that writes the
// Prometheus text format itself.

import (
	"fmt"
	"io"
	"sort"
	"strconv"
	"sync"
	"time"
)

// DurationBuckets are the upper bounds, in seconds, of the request duration histogram.
var DurationBuckets = []float64{0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10}

type requestKey struct{ module, method, route, status string }

type durationKey struct{ module, method, route string }

type histogram struct {
	counts []uint64 // one per bucket, not cumulative
	count  uint64
	sum    float64
}

// Metrics holds the HTTP collectors: requests by status, duration by route, in flight.
// Labels are bounded: the matched route (never the raw path) and the folded method.
type Metrics struct {
	mu        sync.Mutex
	requests  map[requestKey]uint64
	durations map[durationKey]*histogram
	inFlight  map[string]float64
}

// NewMetrics returns an empty registry.
func NewMetrics() *Metrics {
	return &Metrics{
		requests:  map[requestKey]uint64{},
		durations: map[durationKey]*histogram{},
		inFlight:  map[string]float64{},
	}
}

func (m *Metrics) observe(module, method, route string, status int, d time.Duration) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.requests[requestKey{module, method, route, strconv.Itoa(status)}]++
	k := durationKey{module, method, route}
	h := m.durations[k]
	if h == nil {
		h = &histogram{counts: make([]uint64, len(DurationBuckets))}
		m.durations[k] = h
	}
	s := d.Seconds()
	for i, le := range DurationBuckets {
		if s <= le {
			h.counts[i]++
			break
		}
	}
	h.count++
	h.sum += s
}

func (m *Metrics) inFlightAdd(module string, delta float64) {
	m.mu.Lock()
	m.inFlight[module] += delta
	m.mu.Unlock()
}

// WithMetrics is the Option that feeds m: one observation per finished request and the
// in-flight gauge.
func WithMetrics(m *Metrics) Option {
	return func(c *config) {
		c.observe = m.observe
		c.inFlight = m.inFlightAdd
	}
}

// Requests returns the number of finished requests with a status in [from, to] (tests,
// health summaries).
func (m *Metrics) Requests(from, to int) uint64 {
	m.mu.Lock()
	defer m.mu.Unlock()
	var n uint64
	for k, v := range m.requests {
		if s, err := strconv.Atoi(k.status); err == nil && s >= from && s <= to {
			n += v
		}
	}
	return n
}

// WriteText writes the collectors in the Prometheus text format, under prefix (for example
// "fondation_account").
func (m *Metrics) WriteText(w io.Writer, prefix string) {
	m.mu.Lock()
	defer m.mu.Unlock()

	name := prefix + "_http_requests_total"
	fmt.Fprintf(w, "# HELP %s HTTP requests served, by module, method, matched route and status.\n# TYPE %s counter\n", name, name)
	reqKeys := make([]requestKey, 0, len(m.requests))
	for k := range m.requests {
		reqKeys = append(reqKeys, k)
	}
	sort.Slice(reqKeys, func(i, j int) bool {
		a, b := reqKeys[i], reqKeys[j]
		return a.module+a.route+a.method+a.status < b.module+b.route+b.method+b.status
	})
	for _, k := range reqKeys {
		fmt.Fprintf(w, "%s{module=%q,method=%q,route=%q,status=%q} %d\n", name, k.module, k.method, k.route, k.status, m.requests[k])
	}

	name = prefix + "_http_request_duration_seconds"
	fmt.Fprintf(w, "# HELP %s HTTP request duration, by module, method and matched route.\n# TYPE %s histogram\n", name, name)
	durKeys := make([]durationKey, 0, len(m.durations))
	for k := range m.durations {
		durKeys = append(durKeys, k)
	}
	sort.Slice(durKeys, func(i, j int) bool {
		a, b := durKeys[i], durKeys[j]
		return a.module+a.route+a.method < b.module+b.route+b.method
	})
	for _, k := range durKeys {
		h := m.durations[k]
		labels := fmt.Sprintf("module=%q,method=%q,route=%q", k.module, k.method, k.route)
		var cum uint64
		for i, le := range DurationBuckets {
			cum += h.counts[i]
			fmt.Fprintf(w, "%s_bucket{%s,le=%q} %d\n", name, labels, strconv.FormatFloat(le, 'g', -1, 64), cum)
		}
		fmt.Fprintf(w, "%s_bucket{%s,le=\"+Inf\"} %d\n", name, labels, h.count)
		fmt.Fprintf(w, "%s_sum{%s} %s\n", name, labels, strconv.FormatFloat(h.sum, 'g', -1, 64))
		fmt.Fprintf(w, "%s_count{%s} %d\n", name, labels, h.count)
	}

	name = prefix + "_http_requests_in_flight"
	fmt.Fprintf(w, "# HELP %s HTTP requests being served, by module. An open relay or guest socket counts until it closes.\n# TYPE %s gauge\n", name, name)
	mods := make([]string, 0, len(m.inFlight))
	for mod := range m.inFlight {
		mods = append(mods, mod)
	}
	sort.Strings(mods)
	for _, mod := range mods {
		fmt.Fprintf(w, "%s{module=%q} %s\n", name, mod, strconv.FormatFloat(m.inFlight[mod], 'g', -1, 64))
	}
}
