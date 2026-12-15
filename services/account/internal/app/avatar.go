package app

import (
	"context"
	"errors"
	"io"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"

	"fondation-ultra/services/account/internal/avatar"
)

// avatarView is the profile image as the account payload shows it. The URL carries the
// etag, so a client caches it for good and a new image is a new URL on every device.
type avatarView struct {
	ETag      string    `json:"etag"`
	URL       string    `json:"url"`
	UpdatedAt time.Time `json:"updated_at"`
}

// avatarSlots bounds the uploads decoded at once on a small replica.
var avatarSlots = make(chan struct{}, 2)

func avatarPath(etag string) string { return "/v1/account/avatar?v=" + etag }

func (s *Server) loadAvatarView(ctx context.Context, accountID string) *avatarView {
	var v avatarView
	if err := s.db.QueryRow(ctx, `SELECT etag, updated_at FROM account_avatars WHERE account_id = $1`, accountID).Scan(&v.ETag, &v.UpdatedAt); err != nil {
		return nil
	}
	v.URL = avatarPath(v.ETag)
	return &v
}

// putAvatar stores a new profile image: the raw bytes of a PNG, JPEG or WebP image, at most
// 5 MiB. The type is read from the content, never trusted from the Content-Type header.
func (s *Server) putAvatar(w http.ResponseWriter, r *http.Request) {
	p := principalFrom(r.Context())
	data, err := io.ReadAll(io.LimitReader(r.Body, avatar.MaxBytes+1))
	if err != nil {
		writeErr(w, http.StatusBadRequest, "bad_request", "The image could not be read.")
		return
	}
	if len(data) == 0 {
		writeErr(w, http.StatusBadRequest, "bad_request", "Send an image.")
		return
	}
	select {
	case avatarSlots <- struct{}{}:
	case <-r.Context().Done():
		return
	}
	out, err := avatar.Process(data)
	<-avatarSlots
	switch {
	case errors.Is(err, avatar.ErrTooLarge):
		writeErr(w, http.StatusRequestEntityTooLarge, "avatar_too_large", "Use an image under 5 MB.")
		return
	case errors.Is(err, avatar.ErrUnsupported):
		writeErr(w, http.StatusUnsupportedMediaType, "avatar_unsupported", "Use a PNG, JPEG or WebP image.")
		return
	case errors.Is(err, avatar.ErrDimensions):
		writeErr(w, http.StatusUnprocessableEntity, "avatar_dimensions", "Use an image between 32 and 6000 pixels on each side.")
		return
	case errors.Is(err, avatar.ErrCorrupt):
		writeErr(w, http.StatusUnprocessableEntity, "avatar_corrupt", "This image could not be opened.")
		return
	case err != nil:
		s.internalErr(w, r, err, "avatar_process_failed")
		return
	}
	ctx := r.Context()
	tx, err := s.db.Begin(ctx)
	if err != nil {
		s.internalErr(w, r, err, "avatar_store_failed")
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()
	var v avatarView
	err = tx.QueryRow(ctx, `INSERT INTO account_avatars (account_id, etag, image_512, image_128, image_64, updated_at)
		VALUES ($1, $2, $3, $4, $5, now())
		ON CONFLICT (account_id) DO UPDATE SET etag = EXCLUDED.etag, image_512 = EXCLUDED.image_512,
			image_128 = EXCLUDED.image_128, image_64 = EXCLUDED.image_64, updated_at = EXCLUDED.updated_at
		RETURNING etag, updated_at`,
		p.AccountID, out.ETag, out.Images[512], out.Images[128], out.Images[64]).Scan(&v.ETag, &v.UpdatedAt)
	if err != nil {
		s.internalErr(w, r, err, "avatar_store_failed")
		return
	}
	s.audit(ctx, tx, p.AccountID, p.DeviceID, "avatar_updated", "", s.clientIP(r), nil)
	if err := tx.Commit(ctx); err != nil {
		s.internalErr(w, r, err, "avatar_store_failed")
		return
	}
	v.URL = avatarPath(v.ETag)
	writeJSON(w, http.StatusOK, map[string]any{"avatar": v})
}

// getAvatar serves one rendition (`size` 64, 128 or 512, default 512) to the signed-in
// account only. With `v` equal to the current etag the response is immutable; without it,
// the client revalidates with If-None-Match.
func (s *Server) getAvatar(w http.ResponseWriter, r *http.Request) {
	p := principalFrom(r.Context())
	req, _ := strconv.Atoi(r.URL.Query().Get("size"))
	side := avatar.Size(req)
	var etag string
	var img []byte
	err := s.db.QueryRow(r.Context(), `SELECT etag, CASE $2::int WHEN 64 THEN image_64 WHEN 128 THEN image_128 ELSE image_512 END
		FROM account_avatars WHERE account_id = $1`, p.AccountID, side).Scan(&etag, &img)
	if errors.Is(err, pgx.ErrNoRows) {
		writeErr(w, http.StatusNotFound, "no_avatar", "This account has no profile image.")
		return
	}
	if err != nil {
		s.internalErr(w, r, err, "get_avatar_failed")
		return
	}
	tag := `"` + etag + "-" + strconv.Itoa(side) + `"`
	h := w.Header()
	h.Set("ETag", tag)
	h.Set("Vary", "Authorization")
	if r.URL.Query().Get("v") == etag {
		h.Set("Cache-Control", "private, max-age=31536000, immutable")
	} else {
		h.Set("Cache-Control", "private, no-cache")
	}
	if inm := r.Header.Get("If-None-Match"); inm != "" && etagMatches(inm, tag) {
		w.WriteHeader(http.StatusNotModified)
		return
	}
	h.Set("Content-Type", "image/jpeg")
	h.Set("Content-Length", strconv.Itoa(len(img)))
	h.Set("Content-Security-Policy", "default-src 'none'")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(img)
}

func etagMatches(header, tag string) bool {
	for _, part := range strings.Split(header, ",") {
		part = strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(part), "W/"))
		if part == tag || part == "*" {
			return true
		}
	}
	return false
}

// deleteAvatar removes the profile image. Removing a missing image succeeds.
func (s *Server) deleteAvatar(w http.ResponseWriter, r *http.Request) {
	p := principalFrom(r.Context())
	ctx := r.Context()
	tag, err := s.db.Exec(ctx, `DELETE FROM account_avatars WHERE account_id = $1`, p.AccountID)
	if err != nil {
		s.internalErr(w, r, err, "delete_avatar_failed")
		return
	}
	if tag.RowsAffected() > 0 {
		s.audit(ctx, s.db, p.AccountID, p.DeviceID, "avatar_removed", "", s.clientIP(r), nil)
	}
	w.WriteHeader(http.StatusNoContent)
}
