package app

import "testing"

// A request may name the categories the iOS app registers for a bot card ("Go", "Not now") and
// for a saved secret ("Allow once", "Not now").
func TestPushCategoryAcceptsBotApproval(t *testing.T) {
	for _, c := range []string{"fondation.approval", "fondation.approval.bot", "fondation.approval.secret", "fondation.approval.unlock"} {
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
