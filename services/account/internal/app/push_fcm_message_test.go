package app

import (
	"strings"
	"testing"
	"time"
)

// The FCM alert expires like the APNs one: the per-kind ttl of pushKinds.
func TestAlertMessageTTLPerKind(t *testing.T) {
	for kind, k := range pushKinds {
		m := alertMessage("host_1", hostPushRequest{Kind: kind, Title: "x"}, k.ttl)
		if m.TTL != k.ttl {
			t.Errorf("kind %q: ttl %v, want %v", kind, m.TTL, k.ttl)
		}
	}
	if pushKinds["approval"].ttl != 24*time.Hour || pushKinds["finished"].ttl != 4*time.Hour || pushKinds["info"].ttl != time.Hour {
		t.Fatal("pushKinds ttl table changed")
	}
}

func TestAlertMessageCollapseFromNoticeKey(t *testing.T) {
	m := alertMessage("host_1", hostPushRequest{Kind: "finished", Title: "x", NoticeKey: "finished:thr_1"}, time.Hour)
	if m.CollapseKey != "finished:thr_1" || m.Data["notice_key"] != "finished:thr_1" {
		t.Fatalf("collapse: %+v", m)
	}
	long := "finished:" + strings.Repeat("t", 100)
	if m := alertMessage("host_1", hostPushRequest{Kind: "finished", Title: "x", NoticeKey: long}, time.Hour); m.CollapseKey != collapseID(long) || len(m.CollapseKey) > 64 {
		t.Fatalf("long key: %q", m.CollapseKey)
	}
	if m := alertMessage("host_1", hostPushRequest{Kind: "finished", Title: "x"}, time.Hour); m.CollapseKey != "" {
		t.Fatalf("collapse without notice key: %q", m.CollapseKey)
	}
	if _, ok := alertMessage("host_1", hostPushRequest{Kind: "finished", Title: "x"}, time.Hour).Data["notice_key"]; ok {
		t.Fatal("empty notice_key in data")
	}
}

func TestAlertMessageSilentDoesNotRing(t *testing.T) {
	loud := alertMessage("host_1", hostPushRequest{Kind: "approval", Title: "x"}, time.Hour)
	if !loud.HighPriority || loud.Silent || loud.Data["silent"] != "" {
		t.Fatalf("loud: %+v", loud)
	}
	quiet := alertMessage("host_1", hostPushRequest{Kind: "approval", Title: "x", Silent: true}, time.Hour)
	if quiet.HighPriority || !quiet.Silent || quiet.Data["silent"] != "1" || quiet.ChannelID != "quiet" {
		t.Fatalf("silent: %+v", quiet)
	}
}

func TestAlertMessageDataKeys(t *testing.T) {
	m := alertMessage("host_42", hostPushRequest{Kind: "question", Title: "x", Thread: "thr_9", NoticeKey: "question:thr_9"}, time.Hour)
	want := map[string]string{"kind": "question", "thread_id": "thr_9", "host_id": "host_42", "notice_key": "question:thr_9"}
	for k, v := range want {
		if m.Data[k] != v {
			t.Errorf("data[%q] = %q, want %q", k, m.Data[k], v)
		}
	}
}
