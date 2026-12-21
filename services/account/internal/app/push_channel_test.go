package app

import (
	"testing"
	"time"
)

func TestAlertMessageChannel(t *testing.T) {
	for kind, want := range map[string]string{"approval": "approvals", "question": "approvals", "finished": "activity", "": "activity"} {
		if got := alertMessage("host_1", hostPushRequest{Kind: kind}, time.Hour).ChannelID; got != want {
			t.Errorf("kind %q: channel %q, want %q", kind, got, want)
		}
	}
}
