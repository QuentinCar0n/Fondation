package avatar

import (
	"bytes"
	"errors"
	"image"
	"image/color"
	"image/jpeg"
	"image/png"
	"testing"
)

func pngOf(w, h int, c color.Color) []byte {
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

func TestProcessBuildsThreeSquareJPEGs(t *testing.T) {
	// A wide image with a red center and blue sides: the center square is kept.
	img := image.NewNRGBA(image.Rect(0, 0, 900, 300))
	for y := 0; y < 300; y++ {
		for x := 0; x < 900; x++ {
			c := color.NRGBA{0, 0, 255, 255}
			if x >= 300 && x < 600 {
				c = color.NRGBA{255, 0, 0, 255}
			}
			img.Set(x, y, c)
		}
	}
	var buf bytes.Buffer
	_ = png.Encode(&buf, img)
	r, err := Process(buf.Bytes())
	if err != nil {
		t.Fatal(err)
	}
	if len(r.ETag) != 24 {
		t.Fatalf("etag %q", r.ETag)
	}
	for _, side := range Sizes {
		dec, err := jpeg.Decode(bytes.NewReader(r.Images[side]))
		if err != nil {
			t.Fatalf("%d: %v", side, err)
		}
		if b := dec.Bounds(); b.Dx() != side || b.Dy() != side {
			t.Fatalf("%d: bounds %v", side, b)
		}
		// Corners are red: the blue sides were cropped away.
		cr, cg, cb, _ := dec.At(1, 1).RGBA()
		if cr>>8 < 200 || cg>>8 > 60 || cb>>8 > 60 {
			t.Fatalf("%d: corner %d %d %d, want red", side, cr>>8, cg>>8, cb>>8)
		}
	}
	// Same input, same etag; other input, other etag.
	r2, _ := Process(buf.Bytes())
	if r2.ETag != r.ETag {
		t.Fatal("etag not stable")
	}
	r3, _ := Process(pngOf(64, 64, color.White))
	if r3.ETag == r.ETag {
		t.Fatal("etag collision")
	}
}

func TestProcessStripsMetadataAndAcceptsJPEG(t *testing.T) {
	img := image.NewRGBA(image.Rect(0, 0, 200, 200))
	var buf bytes.Buffer
	_ = jpeg.Encode(&buf, img, nil)
	// An APP1 (EXIF) segment carrying text right after SOI.
	exif := []byte("Exif\x00\x00GPS-SECRET-LOCATION")
	seg := append([]byte{0xFF, 0xE1, 0, byte(len(exif) + 2)}, exif...)
	raw := append(append([]byte{0xFF, 0xD8}, seg...), buf.Bytes()[2:]...)
	r, err := Process(raw)
	if err != nil {
		t.Fatal(err)
	}
	for _, side := range Sizes {
		if bytes.Contains(r.Images[side], []byte("GPS-SECRET")) {
			t.Fatalf("%d keeps metadata", side)
		}
	}
}

func TestProcessRefusesBadInput(t *testing.T) {
	heic := append([]byte{0, 0, 0, 0x18}, []byte("ftypheic\x00\x00\x00\x00mif1heic")...)
	cases := []struct {
		name string
		data []byte
		want error
	}{
		{"heic", heic, ErrUnsupported},
		{"gif", []byte("GIF89a\x01\x00\x01\x00\x00\x00\x00;"), ErrUnsupported},
		{"svg", []byte(`<svg xmlns="http://www.w3.org/2000/svg"></svg>`), ErrUnsupported},
		{"text", []byte("hello"), ErrUnsupported},
		{"truncated png", pngOf(100, 100, color.Black)[:60], ErrCorrupt},
		{"tiny", pngOf(8, 8, color.Black), ErrDimensions},
		{"too big", make([]byte, MaxBytes+1), ErrTooLarge},
	}
	for _, c := range cases {
		if _, err := Process(c.data); !errors.Is(err, c.want) {
			t.Errorf("%s: %v, want %v", c.name, err, c.want)
		}
	}
}

func TestProcessRefusesDecompressionBomb(t *testing.T) {
	// A PNG header claiming 20000x20000 is refused before any pixel is decoded.
	var buf bytes.Buffer
	_ = png.Encode(&buf, image.NewGray(image.Rect(0, 0, 1, 1)))
	b := buf.Bytes()
	// IHDR width and height live at bytes 16..23; the CRC is not checked by DecodeConfig.
	b[16], b[17], b[18], b[19] = 0, 0, 0x4E, 0x20
	b[20], b[21], b[22], b[23] = 0, 0, 0x4E, 0x20
	if _, err := Process(b); !errors.Is(err, ErrDimensions) && !errors.Is(err, ErrCorrupt) {
		t.Fatalf("bomb: %v", err)
	}
}

func TestSize(t *testing.T) {
	for req, want := range map[int]int{0: 512, -1: 512, 32: 64, 64: 64, 65: 128, 128: 128, 200: 512, 4000: 512} {
		if got := Size(req); got != want {
			t.Errorf("Size(%d) = %d, want %d", req, got, want)
		}
	}
}
