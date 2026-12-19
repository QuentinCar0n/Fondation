package app

import (
	"crypto/subtle"
	"net/http"
	"strings"
)

// isTestAddress reports whether an address belongs to the explicit test domain.
func (s *Server) isTestAddress(email string) bool {
	return s.cfg.MailTestEnabled() && strings.HasSuffix(email, "@"+s.cfg.MailTestDomain)
}

// testMailbox returns the last sign-in message kept for a test address. It is a 404 unless
// test mode is on, and needs the operator key from Key Vault. Real addresses never land here.
func (s *Server) testMailbox(w http.ResponseWriter, r *http.Request) {
	if !s.cfg.MailTestEnabled() {
		http.NotFound(w, r)
		return
	}
	got := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
	if subtle.ConstantTimeCompare([]byte(got), []byte(s.cfg.MailTestKey)) != 1 {
		writeErr(w, http.StatusUnauthorized, "unauthorized", "Missing or wrong test key.")
		return
	}
	email, ok := normalizeEmail(r.URL.Query().Get("email"))
	if !ok || !s.isTestAddress(email) {
		writeErr(w, http.StatusBadRequest, "bad_email", "Only test addresses have a mailbox.")
		return
	}
	m, ok := s.testMail.Latest(email)
	if !ok {
		writeErr(w, http.StatusNotFound, "empty", "No message yet.")
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"to": m.To, "subject": m.Subject, "text": m.Text})
}
