package app

import (
	"net/http/httptest"
	"strings"
	"testing"
)

func TestBrandIcons(t *testing.T) {
	for _, c := range []struct {
		body []byte
		ct   string
		sig  string
	}{{faviconSVG, "image/svg+xml", "<svg"}, {appleTouchIcon, "image/png", "\x89PNG"}} {
		rec := httptest.NewRecorder()
		serveStatic(c.ct, c.body)(rec, httptest.NewRequest("GET", "/", nil))
		if got := rec.Header().Get("Content-Type"); got != c.ct {
			t.Fatalf("content type %q, want %q", got, c.ct)
		}
		if !strings.HasPrefix(rec.Body.String(), c.sig) {
			t.Fatalf("%s body does not start with %q", c.ct, c.sig)
		}
	}
}
