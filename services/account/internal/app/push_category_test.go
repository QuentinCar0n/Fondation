package app

import "testing"

// A request may name the bot card category the iOS app registers ("Go", "Not now").
func TestPushCategoryAcceptsBotApproval(t *testing.T) {
	for _, c := range []string{"fondation.approval", "fondation.approval.bot"} {
		if !pushCatRe.MatchString(c) {
			t.Errorf("%q refused", c)
		}
	}
	for _, c := range []string{"fondation", "fondation.", "fondation.a.b.c", "fondation.Approval", "other.approval", "fondation.approval."} {
		if pushCatRe.MatchString(c) {
			t.Errorf("%q accepted", c)
		}
	}
}
