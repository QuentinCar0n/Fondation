// Package ratelimit is an in-memory token bucket keyed by string (IP, account, e-mail).
// One replica in the first version; a shared store comes with horizontal scaling.
package ratelimit

import (
	"sync"
	"time"
)

type bucket struct {
	tokens float64
	last   time.Time
}

// Limiter allows Burst events at once and refills Rate events per second.
type Limiter struct {
	Rate  float64
	Burst float64
	mu    sync.Mutex
	m     map[string]*bucket
	now   func() time.Time
}

// New builds a limiter: burst events, refilled evenly over per.
func New(burst int, per time.Duration) *Limiter {
	return &Limiter{Rate: float64(burst) / per.Seconds(), Burst: float64(burst), m: map[string]*bucket{}, now: time.Now}
}

// Allow takes one token for key and reports whether one was available.
func (l *Limiter) Allow(key string) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	now := l.now()
	b, ok := l.m[key]
	if !ok {
		if len(l.m) > 100_000 {
			l.sweep(now)
		}
		b = &bucket{tokens: l.Burst, last: now}
		l.m[key] = b
	}
	b.tokens += now.Sub(b.last).Seconds() * l.Rate
	if b.tokens > l.Burst {
		b.tokens = l.Burst
	}
	b.last = now
	if b.tokens < 1 {
		return false
	}
	b.tokens--
	return true
}

func (l *Limiter) sweep(now time.Time) {
	for k, b := range l.m {
		if now.Sub(b.last).Seconds()*l.Rate >= l.Burst {
			delete(l.m, k)
		}
	}
}
