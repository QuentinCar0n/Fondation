//! Jumpspace, a bundled extension (`extension.rs`, `manifest.toml`; plan task 5.3).
//!
//! Remote desktop: see and drive the Mac from the Fondation apps (phase 1 of
//! `docs/superpowers/specs/2026-12-16-remote-desktop-design.md`).
//!
//! `FondationComputerHelper.app` captures the screen (ScreenCaptureKit, VideoToolbox HEVC with
//! an H.264 fallback), injects input and watches the clipboard. It listens on
//! `<data>/desktop.sock`; the daemon connects to it ([`hub`]) and relays to the viewers over a
//! WebSocket, so the stream works on the LAN, over Tailscale and through the Connect relay.
//!
//! - `GET /api/desktop/status`: settings, helper state, permissions, displays, live sessions.
//! - `PUT /api/desktop/settings` `{"enabled"?, "ask_each_time"?, "allow_device"?,
//!   "revoke_device"?, "device_ask"?}` ([`settings`], off by default). Refused through the
//!   Connect tunnel (403) and without the API token (401), even on loopback: remote control is
//!   only turned on by the Mac app, and a local process that cannot read the token must not
//!   grant itself the screen. Turning it off ends every session.
//! - `POST /api/desktop/requests/answer` `{"session", "decision": "allow_once" | "always" |
//!   "deny", "replace"?}`: answers a pending approval request (`requests` in the status). Same
//!   rule: only the Mac app (API token) approves.
//! - A local stream without the API token always waits for an answer on the Mac, whatever
//!   `ask_each_time` says.
//! - Proof of presence (`docs/superpowers/specs/2026-12-17-trusted-device-biometric-design.md`):
//!   a Connect device that passes `presence=<challenge_id>.<signature>` with a valid proof
//!   (presence.rs: Face ID or Touch ID on the device), or that proved itself less than 5
//!   minutes ago, goes live with no answer on the Mac and is added to the allowed list with
//!   `ask` off. Only while the account's device list was pulled less than 24 h ago (so a
//!   revocation has reached this Mac); otherwise, and for a missing or bad proof, the approval
//!   below applies. The master switch is on by default once the Mac is linked to Connect.
//! - Approval: a paired Connect device that is not allowed yet no longer gets `not_allowed`.
//!   Its stream waits (`waiting_consent` with `remaining_ms`, `timeout_ms`, `mac`, `known`) for
//!   one answer on the Mac (helper panel, Mac app notification or banner); "Always allow" adds
//!   it to the allowed list without asking again. Nobody answering in `consent_timeout`
//!   (120 s) closes with `denied` and `reason: "timeout"`.
//! - `POST /api/desktop/stop`: ends every session.
//! - `POST /api/desktop/setup/show`: "Show on Mac" from a device whose stream lacks the helper's
//!   permissions. Answers `{"setup_asked_ms"}`; the Mac app sees the new value in the status
//!   and opens Settings > Remote desktop with the guided setup. It grants nothing, so the
//!   tunnel and paired clients may call it; repeats within 5 s count once.
//! - `GET /api/desktop/stream?display=&fps=&bitrate=&scale=&codec=&device=&presence=`
//!   (WebSocket).
//!   Binary messages are `[u8 kind]` plus the helper payload: `1` format, `2` frame, `4`
//!   cursor position (u16 x, u16 y, big endian, 0 to 65535 over the captured display), `5`
//!   clipboard. Text messages from the server: `hello`, `state`, `pong`. Text messages from
//!   the viewer: the input commands (validated and clamped by [`protocol::sanitize_input`],
//!   ignored until the session is live), `keyframe`, `rate`, `display`, `ping`.
//! - Backpressure as for the simulator streams (`sim_stream.rs`): each viewer has a queue of 8
//!   packets, one that falls behind skips to the next keyframe (asked through Jumpspace's
//!   `KeyframePolicy`), and a frame older than 250 ms is never sent.
//! - Logs: session start and end (device name, duration, via). Never a frame, a key, typed
//!   text or the clipboard.

// Unix only (`desktop.sock`); fondation-remote depends on it only on Unix.
#![cfg(unix)]

pub mod extension;
pub mod hub;
pub mod protocol;
pub mod settings;
#[cfg(test)]
mod tests;

use std::sync::Arc;

use axum::extract::ws::{Message, WebSocket, WebSocketUpgrade};
use axum::extract::{Query, State};
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post, put};
use axum::{Extension, Router};
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::sync::{broadcast, mpsc};

use self::hub::{
    Ctl, Decision, Desktop, DesktopConfig, DeviceListAge, NOT_ALLOWED, Source, ViewerRequest,
};
use self::hub::{NO_ANSWER, state_text};
use self::protocol::{Admit, Gate, Via};
use self::settings::{AllowedDevice, SettingsPatch};
use fondation_runtime::server::local_guard::{RequestAuth, TunnelDevice, current_request_auth};
use fondation_stream::{Packet, Want};

/// Largest viewer message: a 256 KiB clipboard, JSON escaped.
const MAX_WS_MESSAGE: usize = 1 << 20;

/// A proof of presence counts only while the account's device list is younger than this.
pub const MAX_DEVICE_LIST_AGE_MS: i64 = 24 * 3_600_000;

/// The [`Desktop`] of a data directory, shared by every router built for it.
///
/// The router is built twice per daemon (local listener and the private Connect tunnel
/// listener), so both share one [`Desktop`] per data directory: otherwise a tunnel request
/// lands in a hub the Mac settings never read, and an "Allow" never reaches the tunnel.
pub fn shared_desktop(data_dir: &std::path::Path, age: DeviceListAge) -> Arc<Desktop> {
    use std::collections::HashMap;
    use std::path::PathBuf;
    use std::sync::{Mutex, OnceLock};
    static HUBS: OnceLock<Mutex<HashMap<PathBuf, Arc<Desktop>>>> = OnceLock::new();
    let mut hubs = HUBS
        .get_or_init(Default::default)
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    Arc::clone(hubs.entry(data_dir.to_path_buf()).or_insert_with(|| {
        let mut cfg = DesktopConfig::for_data_dir(data_dir);
        cfg.device_list_age = age;
        Desktop::new(cfg)
    }))
}

/// The routes over a given [`Desktop`] at `/api/desktop/*` (tests give one with a fake helper).
pub fn desktop_routes(desk: Arc<Desktop>) -> Router {
    routes_at("/api/desktop", desk)
}

/// The same routes relative to a mount point: the extension host mounts them at
/// `/api/desktop` and `/ext/dev.fondation.jumpspace`.
pub fn relative_routes(desk: Arc<Desktop>) -> Router {
    routes_at("", desk)
}

fn routes_at(prefix: &str, desk: Arc<Desktop>) -> Router {
    Router::new()
        .route(&format!("{prefix}/status"), get(api_status))
        .route(&format!("{prefix}/settings"), put(api_settings))
        .route(&format!("{prefix}/stop"), post(api_stop))
        .route(&format!("{prefix}/setup/show"), post(api_setup_show))
        .route(&format!("{prefix}/requests/answer"), post(api_answer))
        .route(&format!("{prefix}/stream"), get(ws_stream))
        .with_state(desk)
}

async fn api_status(State(desk): State<Arc<Desktop>>) -> Response {
    axum::Json(desk.status()).into_response()
}

/// Refusal of a change that grants or widens remote control (settings, answers) unless it comes
/// from the Mac app with the API token: 403 through the Connect tunnel, 401 without the token
/// (a local process that cannot read `<data>/api-token`, or no guard verdict at all).
fn refuse_unless_mac_app(route: &'static str, tunnel_message: &'static str) -> Option<Response> {
    let auth = current_request_auth();
    let (status, message) = match auth {
        Some(RequestAuth::Token) => return None,
        Some(RequestAuth::Tunnel | RequestAuth::Client(_)) => {
            (StatusCode::FORBIDDEN, tunnel_message)
        }
        Some(RequestAuth::NoToken) | None => (
            StatusCode::UNAUTHORIZED,
            "Remote desktop changes need the Fondation API token (Authorization: Bearer), even on this Mac.",
        ),
    };
    tracing::warn!(
        route,
        via = Via::from_auth(auth).as_str(),
        "desktop_change_refused"
    );
    let mut resp = (status, axum::Json(json!({ "error": message }))).into_response();
    if status == StatusCode::UNAUTHORIZED {
        resp.headers_mut().insert(
            axum::http::header::WWW_AUTHENTICATE,
            axum::http::HeaderValue::from_static("Bearer"),
        );
    }
    Some(resp)
}

async fn api_settings(
    State(desk): State<Arc<Desktop>>,
    axum::Json(patch): axum::Json<SettingsPatch>,
) -> Response {
    if let Some(refused) = refuse_unless_mac_app(
        "settings",
        "Remote desktop settings can only be changed on the Mac.",
    ) {
        return refused;
    }
    match desk.update_settings(patch) {
        Ok(s) => axum::Json(s).into_response(),
        Err(e) => {
            tracing::warn!(error = %e, "desktop_settings_save_failed");
            (
                StatusCode::INTERNAL_SERVER_ERROR,
                axum::Json(json!({ "error": "Could not save the remote desktop settings." })),
            )
                .into_response()
        }
    }
}

#[derive(Debug, Deserialize)]
struct AnswerBody {
    session: String,
    decision: String,
    replace: Option<String>,
}

async fn api_answer(
    State(desk): State<Arc<Desktop>>,
    axum::Json(body): axum::Json<AnswerBody>,
) -> Response {
    if let Some(refused) = refuse_unless_mac_app(
        "answer",
        "Remote desktop requests can only be answered on the Mac.",
    ) {
        return refused;
    }
    let Some(decision) = Decision::parse(&body.decision) else {
        return (
            StatusCode::BAD_REQUEST,
            axum::Json(json!({ "error": "decision must be allow_once, always or deny." })),
        )
            .into_response();
    };
    if desk.answer(
        &body.session,
        decision,
        body.replace.as_deref(),
        Source::Mac,
    ) {
        axum::Json(json!({ "ok": true })).into_response()
    } else {
        (
            StatusCode::NOT_FOUND,
            axum::Json(json!({ "error": "This request was already answered or has expired." })),
        )
            .into_response()
    }
}

async fn api_stop(State(desk): State<Arc<Desktop>>) -> Response {
    let n = desk.stop_all("api");
    axum::Json(json!({ "stopped": n })).into_response()
}

async fn api_setup_show(State(desk): State<Arc<Desktop>>) -> Response {
    let at = desk.ask_setup();
    tracing::info!(
        via = Via::from_auth(current_request_auth()).as_str(),
        "desktop_setup_show_asked"
    );
    axum::Json(json!({ "setup_asked_ms": at })).into_response()
}

#[derive(Debug, Default, Deserialize)]
pub struct StreamQuery {
    display: Option<u32>,
    fps: Option<u64>,
    bitrate: Option<u64>,
    scale: Option<f64>,
    codec: Option<String>,
    device: Option<String>,
    /// `<challenge_id>.<signature_b64url>` (presence.rs), Connect devices only.
    presence: Option<String>,
}

async fn ws_stream(
    ws: WebSocketUpgrade,
    State(desk): State<Arc<Desktop>>,
    Query(q): Query<StreamQuery>,
    tunnel_device: Option<Extension<TunnelDevice>>,
) -> Response {
    // Read here: the task-local guard verdict does not reach the upgraded connection's task.
    let via = Via::from_auth(current_request_auth());
    let tunnel_device = tunnel_device.map(|Extension(d)| d);
    ws.max_message_size(MAX_WS_MESSAGE)
        .on_upgrade(move |socket| serve(desk, socket, q, via, tunnel_device))
}

async fn send_text(socket: &mut WebSocket, text: String) -> bool {
    socket.send(Message::Text(text.into())).await.is_ok()
}

async fn send_packet(socket: &mut WebSocket, p: &Packet) -> bool {
    let mut b = Vec::with_capacity(p.data.len() + 1);
    b.push(p.kind);
    b.extend_from_slice(&p.data);
    socket.send(Message::Binary(b.into())).await.is_ok()
}

/// Sends a final state and closes the WebSocket. A `denied` for want of an answer carries
/// `reason: "timeout"`, so the device can say nobody answered rather than declined.
async fn close_with(socket: &mut WebSocket, state: &str, message: Option<&str>) {
    let mut text = state_text(state, message);
    if state == "denied"
        && message == Some(NO_ANSWER)
        && let Ok(mut v) = serde_json::from_str::<Value>(&text)
    {
        v["reason"] = json!("timeout");
        text = v.to_string();
    }
    let _ = send_text(socket, text).await;
    let _ = socket.send(Message::Close(None)).await;
}

/// A Connect device proved its owner is there: a valid proof in the query, or one less than
/// 5 minutes old. Never while the account's device list is stale or was never pulled.
fn proven(desk: &Desktop, device_id: &str, proof: Option<&str>) -> bool {
    let now = fondation_runtime::now_ms();
    let age = desk.device_list_age_ms(now);
    if !age.is_some_and(|a| a <= MAX_DEVICE_LIST_AGE_MS) {
        if proof.is_some() {
            tracing::info!(pulled = age.is_some(), "presence_ignored_device_list_stale");
        }
        return false;
    }
    let p = desk.presence();
    if let Some((id, sig)) = proof.and_then(|t| t.split_once('.')) {
        // A refusal is logged there (`presence_rejected`); the grace may still apply.
        let _ = p.verify(device_id, id, sig, now);
    }
    p.in_grace(
        device_id,
        fondation_runtime::server::presence::PURPOSES[0],
        now,
    )
}

/// `waiting_consent`, with what the device shows while it waits: the Mac's name, how long the
/// request stays open and whether the device is allowed already.
fn waiting_text(desk: &Desktop, known: bool) -> String {
    let timeout = desk.consent_timeout().as_millis() as u64;
    json!({
        "type": "state", "state": "waiting_consent", "mac": desk.mac_name(),
        "timeout_ms": timeout, "remaining_ms": timeout, "known": known,
    })
    .to_string()
}

async fn serve(
    desk: Arc<Desktop>,
    mut socket: WebSocket,
    q: StreamQuery,
    via: Via,
    tunnel_device: Option<TunnelDevice>,
) {
    let settings = desk.settings();
    if !settings.enabled {
        close_with(&mut socket, "disabled", None).await;
        return;
    }
    // Through the Connect tunnel, only a paired device gets in (a stream without a known device
    // fails closed). Its verified name is the one shown on the Mac. A device with a proof of
    // presence goes live and is allowed from then on. Otherwise a device not allowed yet, or
    // allowed but set to ask, waits for an answer on the Mac; others ask when `ask_each_time`.
    let mut device = protocol::device_name(q.device.as_deref());
    let mut device_id = None;
    let mut platform = String::new();
    // A local viewer without the API token (any process on the Mac) always waits for an
    // answer: `ask_each_time` off is meant for the owner's devices, not for that process.
    let mut ask = settings.ask_each_time || via == Via::Local;
    let mut known = true;
    if via == Via::Tunnel {
        let Some(d) = tunnel_device.filter(|d| !d.id.is_empty()) else {
            tracing::warn!("desktop_tunnel_without_device");
            close_with(&mut socket, "not_allowed", Some(NOT_ALLOWED)).await;
            return;
        };
        if !d.name.trim().is_empty() {
            device = protocol::device_name(Some(&d.name));
        }
        let allowed = settings.device(&d.id);
        known = allowed.is_some();
        ask = allowed.is_none_or(|a| a.ask);
        platform = d.platform.trim().chars().take(32).collect();
        if proven(&desk, &d.id, q.presence.as_deref()) {
            if ask {
                let mut entry = AllowedDevice::new(d.id.clone(), device.clone());
                entry.platform = platform.clone();
                entry.ask = false;
                let patch = SettingsPatch {
                    allow_device: Some(entry),
                    ..Default::default()
                };
                if let Err(e) = desk.update_settings(patch) {
                    tracing::warn!(error = %e, "desktop_settings_save_failed");
                }
            }
            known = true;
            ask = false;
        } else if !known {
            tracing::info!(device = %device, "desktop_device_not_allowed_asking");
        }
        device_id = Some(d.id);
    }
    if let Err(message) = desk.ensure_helper().await {
        close_with(&mut socket, "unavailable", Some(message)).await;
        return;
    }
    if desk.screen_recording_missing() {
        close_with(
            &mut socket,
            "permission_missing",
            Some("The Mac needs Screen Recording for Fondation's helper."),
        )
        .await;
        return;
    }
    let (ctl_tx, mut ctl_rx) = mpsc::unbounded_channel();
    // Subscribed before joining: nothing sent after the session goes live is missed.
    let mut rx = desk.subscribe();
    let mut want = protocol::initial_want(via, q.fps, q.bitrate, q.scale);
    let req = ViewerRequest {
        device: device.clone(),
        device_id: device_id.clone(),
        platform,
        ask,
        known,
        via,
        want,
        codec: protocol::codec_of(q.codec.as_deref()),
        display: q.display,
    };
    let Some(joined) = desk.add_viewer(req, ctl_tx) else {
        close_with(&mut socket, "disabled", None).await;
        return;
    };
    let id = joined.id;
    let mut ok = send_text(&mut socket, joined.hello).await;
    if joined.ask {
        ok = ok && send_text(&mut socket, waiting_text(&desk, known)).await;
    }
    let consent_deadline = tokio::time::Instant::now() + desk.consent_wait();
    let mut expired = false;
    let mut live = false;
    let mut gate = Gate::default();
    let mut close: Option<(&'static str, Option<String>)> = None;
    while ok {
        tokio::select! {
            c = ctl_rx.recv() => match c {
                Some(Ctl::Text(t)) => ok = send_text(&mut socket, t).await,
                Some(Ctl::Live) => {
                    if !live && let Some(id) = &device_id {
                        desk.touch_device(id, &device);
                    }
                    live = true;
                    gate = Gate::default();
                    ok = send_text(&mut socket, state_text("live", None)).await;
                    if let Some(f) = desk.format() {
                        ok = ok && send_packet(&mut socket, &f).await;
                    }
                    if let Some(c) = desk.cursor() {
                        ok = ok && send_packet(&mut socket, &c).await;
                    }
                    desk.request_key();
                }
                Some(Ctl::Close(state, message)) => {
                    close = Some((state, message));
                    break;
                }
                None => break,
            },
            r = rx.recv() => match r {
                Ok(p) if live => match gate.admit(&p) {
                    Admit::Send => ok = send_packet(&mut socket, &p).await,
                    Admit::Skip => {}
                    Admit::SkipAndRequestKey => desk.request_key(),
                },
                Ok(_) => {}
                Err(broadcast::error::RecvError::Lagged(_)) => {
                    if live {
                        gate.lagged();
                        desk.request_key();
                    }
                }
                Err(broadcast::error::RecvError::Closed) => break,
            },
            m = socket.recv() => match m {
                Some(Ok(Message::Text(t))) => {
                    ok = on_text(&desk, id, live, &mut want, &mut socket, &t).await;
                }
                Some(Ok(Message::Close(_))) | None | Some(Err(_)) => break,
                _ => {}
            },
            _ = tokio::time::sleep_until(consent_deadline), if joined.ask && !live && !expired => {
                // The `denied` close comes back through `ctl` (unless an answer won the race).
                expired = true;
                tracing::info!(via = via.as_str(), "desktop_consent_timeout");
                desk.answer(&joined.session, Decision::Timeout, None, Source::Timer);
            }
        }
    }
    desk.remove_viewer(id);
    if let Some((state, message)) = close {
        close_with(&mut socket, state, message.as_deref()).await;
    }
}

/// One text message of a viewer. Returns false when the socket failed.
async fn on_text(
    desk: &Desktop,
    id: u64,
    live: bool,
    want: &mut Want,
    socket: &mut WebSocket,
    t: &str,
) -> bool {
    let Ok(v) = serde_json::from_str::<Value>(t) else {
        return true;
    };
    match v["type"].as_str().unwrap_or("") {
        "ping" => {
            let pong = json!({ "type": "pong", "t": v["t"] });
            return send_text(socket, pong.to_string()).await;
        }
        "keyframe" => {
            if live {
                desk.request_key();
            }
        }
        "rate" => {
            *want = Want::clamped(
                Some(protocol::as_u64(&v["fps"]).unwrap_or(want.fps)),
                Some(protocol::as_u64(&v["bitrate"]).unwrap_or(want.bitrate)),
                Some(v["scale"].as_f64().unwrap_or(want.scale)),
                false,
            );
            desk.set_want(id, *want);
        }
        "display" => {
            if let Some(d) = v["id"].as_u64().and_then(|d| u32::try_from(d).ok()) {
                desk.set_display(id, d);
            }
        }
        _ => {
            if live && let Some(cmd) = protocol::sanitize_input(&v) {
                desk.send_input(id, cmd);
            }
        }
    }
    true
}
