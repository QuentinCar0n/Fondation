// Package avatar turns an uploaded profile image into the square JPEG renditions the
// service stores and serves. It accepts PNG, JPEG and WebP only (the apps convert HEIC to
// JPEG before upload), checks the size and the dimensions before decoding the pixels, and
// re-encodes every rendition, so nothing of the uploaded file (metadata, GPS, extra chunks)
// is ever stored or served.
package avatar

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"image"
	"image/color"
	"image/jpeg"
	_ "image/png" // registers the PNG decoder
	"net/http"

	"golang.org/x/image/draw"
	_ "golang.org/x/image/webp" // registers the WebP decoder
)

const (
	// MaxBytes is the largest upload accepted.
	MaxBytes = 5 << 20
	// MaxSide is the largest width or height accepted.
	MaxSide = 6000
	// MaxPixels bounds the decoded image (about 100 MB of RGBA) on a 0.5 GiB replica.
	MaxPixels = 25_000_000
	// MinSide is the smallest width or height accepted.
	MinSide = 32
	// Quality of the JPEG renditions.
	Quality = 85
)

// Sizes are the renditions, largest first.
var Sizes = []int{512, 128, 64}

// Errors returned to the caller, mapped to HTTP statuses by the handler.
var (
	ErrTooLarge    = errors.New("image too large")
	ErrUnsupported = errors.New("unsupported image type")
	ErrDimensions  = errors.New("image dimensions out of range")
	ErrCorrupt     = errors.New("image could not be decoded")
)

// Renditions are the encoded JPEGs, by side length.
type Renditions struct {
	ETag   string
	Images map[int][]byte
}

// Sniff returns the format of the bytes ("png", "jpeg", "webp"), or ErrUnsupported. HEIC
// and everything else are refused: the type comes from the content, never from a header.
func Sniff(data []byte) (string, error) {
	switch http.DetectContentType(data) {
	case "image/png":
		return "png", nil
	case "image/jpeg":
		return "jpeg", nil
	case "image/webp":
		return "webp", nil
	}
	return "", ErrUnsupported
}

// Process validates the upload and builds the renditions.
func Process(data []byte) (Renditions, error) {
	if len(data) > MaxBytes {
		return Renditions{}, ErrTooLarge
	}
	format, err := Sniff(data)
	if err != nil {
		return Renditions{}, err
	}
	cfg, cfgFormat, err := image.DecodeConfig(bytes.NewReader(data))
	if err != nil || cfgFormat != format {
		return Renditions{}, ErrCorrupt
	}
	if cfg.Width < MinSide || cfg.Height < MinSide || cfg.Width > MaxSide || cfg.Height > MaxSide || cfg.Width*cfg.Height > MaxPixels {
		return Renditions{}, ErrDimensions
	}
	src, _, err := image.Decode(bytes.NewReader(data))
	if err != nil {
		return Renditions{}, ErrCorrupt
	}
	sq := centerSquare(src.Bounds())
	out := Renditions{Images: make(map[int][]byte, len(Sizes))}
	for _, side := range Sizes {
		dst := image.NewRGBA(image.Rect(0, 0, side, side))
		// White under transparent pixels: JPEG has no alpha.
		draw.Draw(dst, dst.Bounds(), image.NewUniform(color.White), image.Point{}, draw.Src)
		draw.CatmullRom.Scale(dst, dst.Bounds(), src, sq, draw.Over, nil)
		var buf bytes.Buffer
		if err := jpeg.Encode(&buf, dst, &jpeg.Options{Quality: Quality}); err != nil {
			return Renditions{}, err
		}
		out.Images[side] = buf.Bytes()
	}
	sum := sha256.Sum256(out.Images[Sizes[0]])
	out.ETag = hex.EncodeToString(sum[:12])
	return out, nil
}

// centerSquare is the largest centered square of r. The apps send an image already cropped
// to a square; this keeps any other upload round instead of stretched.
func centerSquare(r image.Rectangle) image.Rectangle {
	w, h := r.Dx(), r.Dy()
	if w > h {
		off := (w - h) / 2
		return image.Rect(r.Min.X+off, r.Min.Y, r.Min.X+off+h, r.Max.Y)
	}
	off := (h - w) / 2
	return image.Rect(r.Min.X, r.Min.Y+off, r.Max.X, r.Min.Y+off+w)
}

// Size picks the rendition for a requested size: the smallest one at least as large,
// or the largest. Zero or a bad value gives the largest.
func Size(requested int) int {
	best := Sizes[0]
	if requested <= 0 {
		return best
	}
	for _, s := range Sizes {
		if s >= requested && s < best {
			best = s
		}
	}
	return best
}
