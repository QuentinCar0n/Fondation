package app

import (
	"bytes"
	"fmt"
	"image"
	"image/color"
	"image/jpeg"
	"image/png"
	"io"
	"net/http"
	"strings"
	"testing"
)

func testPNG(w, h int, c color.Color) []byte {
	img := image.NewNRGBA(image.Rect(0, 0, w, h))
	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			img.Set(x, y, c)
		}
	}
	var buf bytes.Buffer
	_ = png.Encode(&buf, img)
	return buf.Bytes()
}

// raw sends a request with raw bytes and returns the response with its body read.
func (e *env) raw(method, path, auth, contentType string, body []byte, header map[string]string) (*http.Response, []byte) {
	e.t.Helper()
	req, _ := http.NewRequest(method, e.ts.URL+path, bytes.NewReader(body))
	if contentType != "" {
		req.Header.Set("Content-Type", contentType)
	}
	if auth != "" {
		req.Header.Set("Authorization", auth)
	}
	for k, v := range header {
		req.Header.Set(k, v)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		e.t.Fatal(err)
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(resp.Body)
	return resp, b
}

func TestAvatarUploadServeReplaceDelete(t *testing.T) {
	e := newEnv(t, nil)
	email := uniqueEmail("avatar")
	root, second := newDev(t), newDev(t)
	st, s1 := e.signInEmail(email, root, false)
	if st != 200 {
		t.Fatalf("sign-in: %d", st)
	}
	auth := bearer(s1)

	// No image yet: the profile says so and the image route answers 404.
	_, prof := e.do("GET", "/v1/account", auth, nil)
	if prof["avatar"] != nil {
		t.Fatalf("avatar before upload: %v", prof["avatar"])
	}
	if resp, _ := e.raw("GET", "/v1/account/avatar", auth, "", nil, nil); resp.StatusCode != 404 {
		t.Fatalf("missing avatar: %d", resp.StatusCode)
	}

	// Signed out: refused.
	if resp, _ := e.raw("PUT", "/v1/account/avatar", "", "image/png", testPNG(64, 64, color.Black), nil); resp.StatusCode != 401 {
		t.Fatalf("anonymous upload: %d", resp.StatusCode)
	}

	// Upload a red PNG.
	resp, body := e.raw("PUT", "/v1/account/avatar", auth, "image/png", testPNG(700, 500, color.NRGBA{220, 30, 30, 255}), nil)
	if resp.StatusCode != 200 {
		t.Fatalf("upload: %d %s", resp.StatusCode, body)
	}
	_, prof = e.do("GET", "/v1/account", auth, nil)
	av, _ := prof["avatar"].(map[string]any)
	if av == nil {
		t.Fatalf("profile lacks avatar: %v", prof)
	}
	etag := av["etag"].(string)
	if av["url"] != "/v1/account/avatar?v="+etag || av["updated_at"] == nil {
		t.Fatalf("avatar view %v", av)
	}

	// Every size is a square JPEG with cache headers.
	for _, side := range []int{64, 128, 512} {
		resp, img := e.raw("GET", fmt.Sprintf("/v1/account/avatar?size=%d&v=%s", side, etag), auth, "", nil, nil)
		if resp.StatusCode != 200 || resp.Header.Get("Content-Type") != "image/jpeg" {
			t.Fatalf("size %d: %d %s", side, resp.StatusCode, resp.Header.Get("Content-Type"))
		}
		if cc := resp.Header.Get("Cache-Control"); !strings.Contains(cc, "private") || !strings.Contains(cc, "immutable") {
			t.Fatalf("size %d cache-control %q", side, cc)
		}
		if resp.Header.Get("ETag") != fmt.Sprintf(`"%s-%d"`, etag, side) {
			t.Fatalf("size %d etag %q", side, resp.Header.Get("ETag"))
		}
		dec, err := jpeg.Decode(bytes.NewReader(img))
		if err != nil || dec.Bounds().Dx() != side || dec.Bounds().Dy() != side {
			t.Fatalf("size %d: %v %v", side, err, dec)
		}
	}
	// Without the version, the client revalidates; a matching If-None-Match gets 304.
	resp, _ = e.raw("GET", "/v1/account/avatar?size=128", auth, "", nil, nil)
	if !strings.Contains(resp.Header.Get("Cache-Control"), "no-cache") {
		t.Fatalf("unversioned cache-control %q", resp.Header.Get("Cache-Control"))
	}
	resp, _ = e.raw("GET", "/v1/account/avatar?size=128", auth, "", nil, map[string]string{"If-None-Match": resp.Header.Get("ETag")})
	if resp.StatusCode != 304 {
		t.Fatalf("revalidation: %d", resp.StatusCode)
	}

	// A second device of the same account, still pending approval, sees the image but
	// cannot change it.
	st, s2 := e.signInEmail(email, second, true)
	if st != 200 || s2["device_status"] != "pending" {
		t.Fatalf("second sign-in: %d %v", st, s2)
	}
	if resp, _ := e.raw("GET", "/v1/account/avatar?size=64", bearer(s2), "", nil, nil); resp.StatusCode != 200 {
		t.Fatalf("pending device read: %d", resp.StatusCode)
	}
	if resp, _ := e.raw("PUT", "/v1/account/avatar", bearer(s2), "image/png", testPNG(64, 64, color.Black), nil); resp.StatusCode != 403 {
		t.Fatalf("pending device upload: %d", resp.StatusCode)
	}
	if resp, _ := e.raw("DELETE", "/v1/account/avatar", bearer(s2), "", nil, nil); resp.StatusCode != 403 {
		t.Fatalf("pending device delete: %d", resp.StatusCode)
	}

	// Another account never sees this image.
	other := newDev(t)
	_, s3 := e.signInEmail(uniqueEmail("avatar-other"), other, false)
	if resp, _ := e.raw("GET", "/v1/account/avatar", bearer(s3), "", nil, nil); resp.StatusCode != 404 {
		t.Fatalf("other account read: %d", resp.StatusCode)
	}

	// Bad uploads keep the current image.
	heic := append([]byte{0, 0, 0, 0x18}, []byte("ftypheic\x00\x00\x00\x00mif1heic")...)
	for name, c := range map[string]struct {
		data []byte
		want int
	}{
		"heic":  {heic, 415},
		"svg":   {[]byte(`<svg xmlns="http://www.w3.org/2000/svg"></svg>`), 415},
		"tiny":  {testPNG(8, 8, color.Black), 422},
		"huge":  {make([]byte, 5<<20+10), 413},
		"empty": {nil, 400},
	} {
		if resp, body := e.raw("PUT", "/v1/account/avatar", auth, "image/png", c.data, nil); resp.StatusCode != c.want {
			t.Fatalf("%s: %d %s", name, resp.StatusCode, body)
		}
	}
	_, prof = e.do("GET", "/v1/account", auth, nil)
	if prof["avatar"].(map[string]any)["etag"] != etag {
		t.Fatal("a refused upload changed the image")
	}

	// Replacing gives a new etag; the old versioned URL now serves the new image, revalidated.
	resp, body = e.raw("PUT", "/v1/account/avatar", auth, "image/jpeg", testPNG(300, 300, color.NRGBA{20, 20, 200, 255}), nil)
	if resp.StatusCode != 200 {
		t.Fatalf("replace: %d %s", resp.StatusCode, body)
	}
	_, prof = e.do("GET", "/v1/account", auth, nil)
	etag2 := prof["avatar"].(map[string]any)["etag"].(string)
	if etag2 == etag {
		t.Fatal("etag unchanged after replace")
	}
	resp, _ = e.raw("GET", "/v1/account/avatar?size=64&v="+etag, auth, "", nil, nil)
	if !strings.Contains(resp.Header.Get("Cache-Control"), "no-cache") {
		t.Fatalf("stale version marked immutable: %q", resp.Header.Get("Cache-Control"))
	}

	// Delete, twice: both succeed, and the image is gone.
	for i := 0; i < 2; i++ {
		if resp, _ := e.raw("DELETE", "/v1/account/avatar", auth, "", nil, nil); resp.StatusCode != 204 {
			t.Fatalf("delete %d: %d", i, resp.StatusCode)
		}
	}
	_, prof = e.do("GET", "/v1/account", auth, nil)
	if prof["avatar"] != nil {
		t.Fatalf("avatar after delete: %v", prof["avatar"])
	}
	if resp, _ := e.raw("GET", "/v1/account/avatar", auth, "", nil, nil); resp.StatusCode != 404 {
		t.Fatalf("deleted avatar served: %d", resp.StatusCode)
	}

	// The audit trail records both changes.
	_, audit := e.do("GET", "/v1/account/audit", auth, nil)
	got := fmt.Sprint(audit)
	for _, want := range []string{"avatar_updated", "avatar_removed"} {
		if !strings.Contains(got, want) {
			t.Fatalf("audit lacks %s", want)
		}
	}
}
