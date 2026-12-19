package ratelimit

import (
	"testing"
	"time"
)

func TestBucketRefills(t *testing.T) {
	l := New(2, time.Minute)
	now := time.Unix(0, 0)
	l.now = func() time.Time { return now }
	if !l.Allow("a") || !l.Allow("a") || l.Allow("a") {
		t.Fatal("burst of 2 expected")
	}
	if !l.Allow("b") {
		t.Fatal("keys are independent")
	}
	now = now.Add(30 * time.Second)
	if !l.Allow("a") || l.Allow("a") {
		t.Fatal("one token after half the period")
	}
}
