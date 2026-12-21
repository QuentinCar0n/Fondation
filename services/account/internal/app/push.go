package app

// Push to mobile: agent activity reaches the phone.
//
// - The iOS app registers its APNs device token (`POST /v1/devices/push-token`), with the
//   environment of its build (`sandbox`: development builds use Apple's sandbox gateway).
//   A new token replaces the old one in place; a token seen on another device row moves.
//   Sign-out, revocation and `DELETE /v1/devices/push-token` clear it.
// - A running Live Activity registers its own push token per thread
//   (`POST /v1/devices/activity-token`), so the machine can move it to "Needs your answer" or
//   "Finished" while the phone is away.
// - The machine decides when and whom to notify (it knows the presence of every app and the
//   preferences each phone registered with it) and asks `POST /v1/hosts/me/push`. It sends no
//   conversation content: a generic line such as "Turn finished in <project>", or the thread
//   title only when that phone chose to show titles.
// - APNs answers 410 Unregistered (app removed) or BadDeviceToken on both gateways: the
//   token is deleted. A token that only works on the other gateway is switched in place.
//
// - Android registers its FCM registration token on the same route with `platform: "fcm"`
//   (absent means `apns`). FCM tokens are case-sensitive and kept as sent. Live Activities are
//   iOS only: their pushes never go through FCM.
//
// Off until a sender is configured: APNs (APNS_KEY_ID, APNS_TEAM_ID, APNS_KEY_P8) and/or FCM
// (FCM_SERVICE_ACCOUNT_JSON). A target whose sender is missing is skipped. With neither, the
// routes answer `503 push_not_configured` for sending and `push_configured: false` elsewhere.

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"regexp"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/rs/zerolog"

	"fondation-ultra/services/account/internal/apns"
	"fondation-ultra/services/account/internal/fcm"
)

var (
	pushTokenRe = regexp.MustCompile(`^[0-9a-fA-F]{64,200}$`)
	// fcmTokenRe plus the length bounds in validFCMToken: 100 to 4096 characters (Go regexps cap repeats at 1000).
	fcmTokenRe   = regexp.MustCompile(`^[A-Za-z0-9_:\-]+$`)
	pushThreadRe = regexp.MustCompile(`^[A-Za-z0-9._:-]{1,128}$`)
	pushKeyRe    = regexp.MustCompile(`^[A-Za-z0-9._:#/-]{1,200}$`)
	pushCatRe    = regexp.MustCompile(`^fondation(\.[a-z]{1,30}){1,2}$`)
)

const (
	// pushNotConfigured is the clear message the daemon and the apps show.
	pushNotConfigured = "Push to mobile is off: push is not configured on this service. Set APNS_KEY_ID, APNS_TEAM_ID and APNS_KEY_P8 (iOS) or FCM_SERVICE_ACCOUNT_JSON (Android). Until then the apps notify locally while they are connected to the machine."
	// activityTokenTTL: iOS ends a Live Activity after 8 h and removes it 4 h later.
	activityTokenTTL = 12 * time.Hour
	maxPushDevices   = 32
	maxContentState  = 1024
)

// pushKinds maps a request kind to its notification category (the actions on the
// notification) and how long APNs and FCM keep trying an offline phone.
var pushKinds = map[string]struct {
	category string
	ttl      time.Duration
}{
	"approval": {"fondation.approval", 24 * time.Hour},
	"question": {"fondation.question", 24 * time.Hour},
	"failed":   {"fondation.failed", 4 * time.Hour},
	"finished": {"fondation.finished", 4 * time.Hour},
	"error":    {"fondation.failed", 4 * time.Hour},
	"info":     {"fondation.info", time.Hour},
	"":         {"fondation.info", time.Hour},
}

func (s *Server) pushRoutes(mux *http.ServeMux) {
	mux.HandleFunc("POST /v1/hosts/me/push", s.hostPush)
	mux.HandleFunc("POST /v1/devices/push-token", s.authed(true, s.registerPushToken))
	mux.HandleFunc("DELETE /v1/devices/push-token", s.authed(false, s.deletePushToken))
	mux.HandleFunc("POST /v1/devices/activity-token", s.authed(true, s.registerActivityToken))
}

func (s *Server) initPush() {
	if s.cfg.APNsEnabled() {
		if c, err := apns.New(s.cfg.APNsKeyID, s.cfg.APNsTeamID, s.cfg.APNsTopic, s.cfg.APNsPrivateKey); err != nil {
			s.log.Error().Err(err).Msg("apns_key_invalid")
		} else {
			s.connect.apns = c
			s.log.Info().Str("topic", c.Topic()).Msg("apns_ready")
		}
	}
	if s.cfg.FCMEnabled() {
		if c, err := fcm.New(s.cfg.FCMServiceAccountJSON); err != nil {
			s.log.Error().Err(err).Msg("fcm_service_account_invalid")
		} else {
			s.connect.fcm = c
			s.log.Info().Str("project", c.Project()).Msg("fcm_ready")
		}
	}
}

// pushConfigured reports whether at least one sender is ready.
func (s *Server) pushConfigured() bool { return s.connect.apns != nil || s.connect.fcm != nil }

func validFCMToken(t string) bool {
	return len(t) >= 100 && len(t) <= 4096 && fcmTokenRe.MatchString(t)
}

// clip shortens s to at most n bytes without cutting a character.
func clip(s string, n int) string {
	s = strings.TrimSpace(s)
	if len(s) <= n {
		return s
	}
	for n > 0 && !utf8.RuneStart(s[n]) {
		n--
	}
	return s[:n]
}

// collapseID fits a notice key in APNs' 64-byte collapse id (also the FCM collapse key and tag).
func collapseID(key string) string {
	if len(key) <= 64 {
		return key
	}
	sum := sha256.Sum256([]byte(key))
	return "k:" + hex.EncodeToString(sum[:])[:40]
}

// ── Device side ──

func (s *Server) registerPushToken(w http.ResponseWriter, r *http.Request) {
	p := principalFrom(r.Context())
	var body struct {
		Token    string `json:"token"`
		Sandbox  bool   `json:"sandbox"`
		Platform string `json:"platform"`
	}
	if err := readJSON(r, &body); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_request", "A JSON body with a device push token is required.")
		return
	}
	platform := body.Platform
	if platform == "" {
		platform = "apns"
	}
	tok := body.Token
	switch platform {
	case "apns":
		if tok != "" && !pushTokenRe.MatchString(tok) {
			writeErr(w, http.StatusBadRequest, "bad_request", "A hex APNs device token is required.")
			return
		}
		tok = strings.ToLower(tok)
	case "fcm":
		if tok != "" && !validFCMToken(tok) {
			writeErr(w, http.StatusBadRequest, "bad_request", "A valid FCM registration token is required.")
			return
		}
		body.Sandbox = false
	case "wns":
		writeErr(w, http.StatusBadRequest, "unsupported_platform", "Push for this platform is not available yet.")
		return
	default:
		writeErr(w, http.StatusBadRequest, "bad_request", "platform must be apns or fcm.")
		return
	}
	ctx := r.Context()
	if tok == "" {
		if err := s.clearPushTokens(ctx, p.DeviceID); err != nil {
			s.internalErr(w, r, err, "push_token_failed")
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"saved": false, "push_configured": s.pushConfigured()})
		return
	}
	tx, err := s.db.Begin(ctx)
	if err != nil {
		s.internalErr(w, r, err, "push_token_failed")
		return
	}
	defer func() { _ = tx.Rollback(ctx) }()
	// The same token on another row is a reinstall or a new sign-in on this phone: it moves.
	if _, err := tx.Exec(ctx, `UPDATE devices SET push_token = NULL, push_updated_at = now() WHERE push_token = $1 AND id <> $2`, tok, p.DeviceID); err != nil {
		s.internalErr(w, r, err, "push_token_failed")
		return
	}
	if _, err := tx.Exec(ctx, `UPDATE devices SET push_token = $3, push_sandbox = $4, push_platform = $5, push_updated_at = now() WHERE id = $1 AND account_id = $2`,
		p.DeviceID, p.AccountID, tok, body.Sandbox, platform); err != nil {
		s.internalErr(w, r, err, "push_token_failed")
		return
	}
	if err := tx.Commit(ctx); err != nil {
		s.internalErr(w, r, err, "push_token_failed")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"saved": true, "push_configured": s.pushConfigured()})
}

func (s *Server) deletePushToken(w http.ResponseWriter, r *http.Request) {
	if err := s.clearPushTokens(r.Context(), principalFrom(r.Context()).DeviceID); err != nil {
		s.internalErr(w, r, err, "push_token_failed")
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// clearPushTokens forgets every push token of a device (sign-out, revocation).
func (s *Server) clearPushTokens(ctx context.Context, deviceID string) error {
	if deviceID == "" {
		return nil
	}
	if _, err := s.db.Exec(ctx, `UPDATE devices SET push_token = NULL, push_updated_at = now() WHERE id = $1 AND push_token IS NOT NULL`, deviceID); err != nil {
		return err
	}
	_, err := s.db.Exec(ctx, `DELETE FROM live_activity_tokens WHERE device_id = $1`, deviceID)
	return err
}

func (s *Server) registerActivityToken(w http.ResponseWriter, r *http.Request) {
	p := principalFrom(r.Context())
	var body struct {
		Thread  string `json:"thread_id"`
		Token   string `json:"token"`
		Sandbox bool   `json:"sandbox"`
	}
	if err := readJSON(r, &body); err != nil || !pushThreadRe.MatchString(body.Thread) ||
		(body.Token != "" && !pushTokenRe.MatchString(body.Token)) {
		writeErr(w, http.StatusBadRequest, "bad_request", "thread_id and a hex Live Activity push token are required.")
		return
	}
	ctx := r.Context()
	var err error
	if body.Token == "" {
		_, err = s.db.Exec(ctx, `DELETE FROM live_activity_tokens WHERE device_id = $1 AND thread_id = $2`, p.DeviceID, body.Thread)
	} else {
		_, err = s.db.Exec(ctx, `INSERT INTO live_activity_tokens (device_id, thread_id, token, sandbox, expires_at)
			VALUES ($1, $2, $3, $4, now() + $5::interval)
			ON CONFLICT (device_id, thread_id) DO UPDATE SET token = EXCLUDED.token, sandbox = EXCLUDED.sandbox,
				created_at = now(), expires_at = EXCLUDED.expires_at`,
			p.DeviceID, body.Thread, strings.ToLower(body.Token), body.Sandbox, activityTokenTTL.String())
	}
	if err != nil {
		s.internalErr(w, r, err, "activity_token_failed")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"saved": body.Token != "", "push_configured": s.pushConfigured()})
}

// ── Machine side ──

type activityUpdate struct {
	// Event is "update" or "end".
	Event        string          `json:"event"`
	ContentState json.RawMessage `json:"content_state"`
	// DismissAt (Unix seconds) removes an ended activity from the Lock Screen.
	DismissAt int64 `json:"dismiss_at"`
	StaleAt   int64 `json:"stale_at"`
}

type hostPushRequest struct {
	// Kind: finished | failed | approval | question | error | info.
	Kind  string `json:"kind"`
	Title string `json:"title"`
	Body  string `json:"body"`
	// Thread is the thread the notification opens.
	Thread string `json:"thread_id"`
	// NoticeKey is the apps' notice key (`finished:<thread>`): it becomes the collapse id, so
	// a repeat replaces the earlier notification instead of stacking.
	NoticeKey  string `json:"notice_key"`
	Occurrence string `json:"occurrence"`
	Category   string `json:"category"`
	// Devices limits the alert to these account devices; empty means every approved device.
	Devices []string `json:"devices"`
	// Silent drops the sound (quiet hours on that phone).
	Silent   bool            `json:"silent"`
	Activity *activityUpdate `json:"activity"`
}

// liveSession keeps devices that are still signed in: an install whose sessions all
// expired (signed out without reaching the service) gets nothing.
func liveSession(deviceCol string) string {
	return `EXISTS (SELECT 1 FROM sessions s WHERE s.device_id = ` + deviceCol + ` AND s.revoked_at IS NULL AND s.expires_at > now())`
}

type pushTarget struct {
	device, token string
	sandbox       bool
	// platform is "apns" or "fcm".
	platform string
}

// hostPush sends an activity alert and/or a Live Activity update to the account's phones.
func (s *Server) hostPush(w http.ResponseWriter, r *http.Request) {
	ctx := r.Context()
	h, err := s.hostByToken(ctx, hostToken(r))
	if err != nil || h.Status != "approved" {
		writeErr(w, http.StatusUnauthorized, "auth_invalid", "This machine is not linked.")
		return
	}
	if !s.pushConfigured() {
		writeErr(w, http.StatusServiceUnavailable, "push_not_configured", pushNotConfigured)
		return
	}
	if !s.connect.pushRate.Allow(h.ID) {
		writeErr(w, http.StatusTooManyRequests, "rate_limited", "Too many notifications from this machine. Try again in a minute.")
		return
	}
	var req hostPushRequest
	if err := readJSON(r, &req); err != nil {
		writeErr(w, http.StatusBadRequest, "bad_request", "A JSON body is required.")
		return
	}
	kind, known := pushKinds[req.Kind]
	switch {
	case !known:
		writeErr(w, http.StatusBadRequest, "bad_request", "Unknown kind.")
		return
	case strings.TrimSpace(req.Title) == "" && req.Activity == nil:
		writeErr(w, http.StatusBadRequest, "bad_request", "title is required.")
		return
	case req.Thread != "" && !pushThreadRe.MatchString(req.Thread):
		writeErr(w, http.StatusBadRequest, "bad_request", "thread_id is not valid.")
		return
	case req.NoticeKey != "" && !pushKeyRe.MatchString(req.NoticeKey):
		writeErr(w, http.StatusBadRequest, "bad_request", "notice_key is not valid.")
		return
	case req.Category != "" && !pushCatRe.MatchString(req.Category):
		writeErr(w, http.StatusBadRequest, "bad_request", "category is not valid.")
		return
	case len(req.Devices) > maxPushDevices:
		writeErr(w, http.StatusBadRequest, "bad_request", "Too many devices.")
		return
	}
	if req.Activity != nil {
		a := req.Activity
		var obj map[string]any
		if req.Thread == "" || (a.Event != "update" && a.Event != "end") || len(a.ContentState) > maxContentState ||
			json.Unmarshal(a.ContentState, &obj) != nil || obj == nil {
			writeErr(w, http.StatusBadRequest, "bad_request", "activity needs thread_id, event update or end, and a small content_state object.")
			return
		}
	}
	all := len(req.Devices) == 0
	devices := req.Devices
	if devices == nil {
		devices = []string{}
	}
	out := map[string]any{"sent": 0, "devices": 0, "removed": 0}
	if strings.TrimSpace(req.Title) != "" {
		targets, err := s.pushTargets(ctx, `SELECT id, push_token, push_sandbox, push_platform FROM devices
			WHERE account_id = $1 AND status = 'approved' AND push_token IS NOT NULL AND ($2 OR id = ANY($3))
			AND `+liveSession("devices.id"),
			h.AccountID, all, devices)
		if err != nil {
			s.internalErr(w, r, err, "host_push_failed")
			return
		}
		sent, removed := s.sendAll(ctx, targets, s.alertNotification(h.ID, req, kind.category, kind.ttl), alertMessage(h.ID, req, kind.ttl), false)
		out["sent"], out["devices"], out["removed"] = sent, len(targets), removed
	}
	if req.Activity != nil {
		targets, err := s.pushTargets(ctx, `SELECT l.device_id, l.token, l.sandbox, 'apns' FROM live_activity_tokens l
			JOIN devices d ON d.id = l.device_id
			WHERE d.account_id = $1 AND d.status = 'approved' AND l.thread_id = $4 AND l.expires_at > now() AND ($2 OR l.device_id = ANY($3))
			AND `+liveSession("d.id"),
			h.AccountID, all, devices, req.Thread)
		if err != nil {
			s.internalErr(w, r, err, "host_push_failed")
			return
		}
		sent, _ := s.sendAll(ctx, targets, activityNotification(*req.Activity), fcm.Message{}, true)
		if req.Activity.Event == "end" && len(targets) > 0 {
			_, _ = s.db.Exec(ctx, `DELETE FROM live_activity_tokens l USING devices d
				WHERE d.id = l.device_id AND d.account_id = $1 AND l.thread_id = $2`, h.AccountID, req.Thread)
		}
		out["activities"], out["activities_sent"] = len(targets), sent
	}
	zerolog.Ctx(ctx).Info().Str("host_id", h.ID).Str("kind", req.Kind).Interface("result", out).Msg("host_push")
	writeJSON(w, http.StatusOK, out)
}

func (s *Server) pushTargets(ctx context.Context, sql string, args ...any) ([]pushTarget, error) {
	rows, err := s.db.Query(ctx, sql, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []pushTarget
	for rows.Next() {
		var t pushTarget
		if err := rows.Scan(&t.device, &t.token, &t.sandbox, &t.platform); err != nil {
			return nil, err
		}
		out = append(out, t)
	}
	return out, rows.Err()
}

// alertNotification builds the visible notification. The apps read `threadId` (tap opens the
// thread), `noticeKey` (the same key as their local notices) and `hostId`.
func (s *Server) alertNotification(hostID string, req hostPushRequest, category string, ttl time.Duration) apns.Notification {
	if req.Category != "" {
		category = req.Category
	}
	aps := map[string]any{
		"alert":              map[string]string{"title": clip(req.Title, 120), "body": clip(req.Body, 240)},
		"category":           category,
		"interruption-level": "active",
	}
	if !req.Silent {
		aps["sound"] = "default"
	}
	if req.Thread != "" {
		aps["thread-id"] = req.Thread
	}
	payload := map[string]any{"aps": aps, "hostId": hostID, "kind": req.Kind}
	if req.Thread != "" {
		payload["threadId"] = req.Thread
	}
	if req.NoticeKey != "" {
		payload["noticeKey"] = req.NoticeKey
	}
	if req.Occurrence != "" {
		payload["occurrence"] = clip(req.Occurrence, 120)
	}
	b, _ := json.Marshal(payload)
	n := apns.Notification{Type: apns.TypeAlert, Priority: 10, Expiration: time.Now().Add(ttl), Payload: b}
	if req.NoticeKey != "" {
		n.CollapseID = collapseID(req.NoticeKey)
	}
	return n
}

// alertMessage is the FCM form of the same alert, with the same expiry (ttl, from pushKinds)
// and collapse key. The app reads thread_id, kind, notice_key and host_id. A silent alert
// (quiet hours) does not ring and does not wake the phone.
func alertMessage(hostID string, req hostPushRequest, ttl time.Duration) fcm.Message {
	data := map[string]string{"kind": req.Kind, "host_id": hostID}
	if req.Thread != "" {
		data["thread_id"] = req.Thread
	}
	if req.NoticeKey != "" {
		data["notice_key"] = req.NoticeKey
	}
	if req.Occurrence != "" {
		data["occurrence"] = clip(req.Occurrence, 120)
	}
	if req.Silent {
		data["silent"] = "1"
	}
	needsAnswer := req.Kind == "approval" || req.Kind == "question"
	// Android 8+ lets the channel, not the message, decide sound: quiet hours use the app's
	// low-importance "quiet" channel.
	channel := "activity"
	switch {
	case req.Silent:
		channel = "quiet"
	case needsAnswer:
		channel = "approvals"
	}
	m := fcm.Message{
		Title: clip(req.Title, 120), Body: clip(req.Body, 240), Data: data,
		HighPriority: needsAnswer && !req.Silent, ChannelID: channel, TTL: ttl, Silent: req.Silent,
	}
	if req.NoticeKey != "" {
		m.CollapseKey = collapseID(req.NoticeKey)
	}
	return m
}

func activityNotification(a activityUpdate) apns.Notification {
	aps := map[string]any{"timestamp": time.Now().Unix(), "event": a.Event, "content-state": a.ContentState}
	if a.Event == "end" && a.DismissAt > 0 {
		aps["dismissal-date"] = a.DismissAt
	}
	if a.StaleAt > 0 {
		aps["stale-date"] = a.StaleAt
	}
	b, _ := json.Marshal(map[string]any{"aps": aps})
	return apns.Notification{Type: apns.TypeLiveActivity, Priority: 10, Expiration: time.Now().Add(time.Hour), Payload: b}
}

// sendAll delivers the alert to every target through its platform's sender (tmpl for APNs,
// fm for FCM) and cleans up the tokens a gateway refuses for good. Live Activity pushes are
// APNs only. A target whose sender is not configured is skipped.
func (s *Server) sendAll(ctx context.Context, targets []pushTarget, tmpl apns.Notification, fm fcm.Message, activity bool) (sent, removed int) {
	log := zerolog.Ctx(ctx)
	for _, t := range targets {
		start := time.Now()
		if t.platform == "fcm" {
			if activity || s.connect.fcm == nil {
				continue
			}
			m := fm
			m.Token = t.token
			res, err := s.connect.fcm.Send(ctx, m)
			s.obs.pushSent("fcm", false, fcmOutcome(res, err), time.Since(start))
			switch {
			case err != nil:
				log.Warn().Err(err).Str("device_id", t.device).Msg("fcm_unreachable")
			case res.OK():
				sent++
			case res.Gone():
				removed++
				s.dropToken(ctx, t, false)
				log.Info().Str("device_id", t.device).Int("status", res.Status).Str("reason", res.Reason).Msg("fcm_token_removed")
			default:
				log.Warn().Str("device_id", t.device).Int("status", res.Status).Str("reason", res.Reason).Msg("fcm_send_refused")
			}
			continue
		}
		if s.connect.apns == nil {
			continue
		}
		n := tmpl
		n.Token, n.Sandbox = t.token, t.sandbox
		res, err := s.connect.apns.Send(ctx, n)
		s.obs.pushSent("apns", activity, pushOutcome(res, err), time.Since(start))
		switch {
		case err != nil:
			log.Warn().Err(err).Str("device_id", t.device).Bool("activity", activity).Msg("apns_unreachable")
		case res.OK():
			sent++
			if res.Switched {
				s.switchGateway(ctx, t, res.Sandbox, activity)
			}
		case res.Gone():
			removed++
			s.dropToken(ctx, t, activity)
			log.Info().Str("device_id", t.device).Int("status", res.Status).Str("reason", res.Reason).Bool("activity", activity).Msg("apns_token_removed")
		default:
			log.Warn().Str("device_id", t.device).Int("status", res.Status).Str("reason", res.Reason).Bool("activity", activity).Msg("apns_send_refused")
		}
	}
	return sent, removed
}

// fcmOutcome names one FCM send's outcome for the push metrics.
func fcmOutcome(res fcm.Result, err error) string {
	switch {
	case err != nil:
		return "unreachable"
	case res.OK():
		return "sent"
	case res.Gone():
		return "token_removed"
	default:
		return "refused"
	}
}

// pushOutcome names one send's outcome for the push metrics (observability.go).
func pushOutcome(res apns.Result, err error) string {
	switch {
	case err != nil:
		return "unreachable"
	case res.OK():
		return "sent"
	case res.Gone():
		return "token_removed"
	default:
		return "refused"
	}
}

func (s *Server) dropToken(ctx context.Context, t pushTarget, activity bool) {
	if activity {
		_, _ = s.db.Exec(ctx, `DELETE FROM live_activity_tokens WHERE device_id = $1 AND token = $2`, t.device, t.token)
		return
	}
	_, _ = s.db.Exec(ctx, `UPDATE devices SET push_token = NULL, push_updated_at = now() WHERE id = $1 AND push_token = $2`, t.device, t.token)
}

func (s *Server) switchGateway(ctx context.Context, t pushTarget, sandbox, activity bool) {
	if activity {
		_, _ = s.db.Exec(ctx, `UPDATE live_activity_tokens SET sandbox = $3 WHERE device_id = $1 AND token = $2`, t.device, t.token, sandbox)
		return
	}
	_, _ = s.db.Exec(ctx, `UPDATE devices SET push_sandbox = $3 WHERE id = $1 AND push_token = $2`, t.device, t.token, sandbox)
}
