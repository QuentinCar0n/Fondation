package app

import "testing"

func TestAlertMessageChannel(t *testing.T) {
	for kind, want := range map[string]string{"approval": "approvals", "question": "approvals", "finished": "activity", "": "activity"} {
		if got := alertMessage(hostPushRequest{Kind: kind}).ChannelID; got != want {
			t.Errorf("kind %q: channel %q, want %q", kind, got, want)
		}
	}
}
