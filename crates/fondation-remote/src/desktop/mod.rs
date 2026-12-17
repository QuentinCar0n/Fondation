//! Remote desktop: see and drive the Mac from the Fondation apps (phase 1 of
//! `docs/superpowers/specs/2026-12-16-remote-desktop-design.md`).
//!
//! `FondationComputerHelper.app` captures the screen (ScreenCaptureKit, VideoToolbox HEVC with
//! an H.264 fallback), injects input and watches the clipboard. It listens on
//! `<data>/desktop.sock`; the daemon connects to it ([`hub`]) and relays to the viewers over a
//! WebSocket, so the stream works on the LAN, over Tailscale and through the Connect relay.
//!
//! - `GET /api/desktop/status`: settings, helper state, permissions, displays, live sessions.
//! - `PUT /api/desktop/settings` `{"enabled"?, "ask_each_time"?}` ([`settings`], off and ask
//!   each time by default). Refused through the Connect tunnel (403): remote control is only
//!   turned on at the Mac. Turning it off ends every session.
//! - `POST /api/desktop/stop`: ends every session.
//! - `GET /api/desktop/stream?display=&fps=&bitrate=&scale=&codec=&device=` (WebSocket).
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

use self::hub::NOT_ALLOWED;
use self::hub::{Ctl, Desktop, DesktopConfig, ViewerRequest, state_text};
use self::protocol::{Admit, Gate, Via};
use self::settings::{AllowedDevice, SettingsPatch};
use crate::FondationRuntime;
use crate::local_guard::{RequestAuth, TunnelDevice, current_request_auth};
use crate::sim_stream::{Packet, Want};

/// Largest viewer message: a 256 KiB clipboard, JSON escaped.
const MAX_WS_MESSAGE: usize = 1 << 20;

/// The `/api/desktop/*` routes for the runtime's data directory.
///
/// The router is built twice per daemon (local listener and the private Connect tunnel
/// listener), so both share one [`Desktop`] per data directory: otherwise a tunnel request
/// lands in a hub the Mac settings never read, and an "Allow" never reaches the tunnel.
pub fn desktop_router(rt: Arc<FondationRuntime>) -> Router {
    desktop_routes(shared_desktop(rt.store.data_dir()))
}

fn shared_desktop(data_dir: &std::path::Path) -> Arc<Desktop> {
    use std::collections::HashMap;
    use std::path::PathBuf;
    use std::sync::{Mutex, OnceLock};
    static HUBS: OnceLock<Mutex<HashMap<PathBuf, Arc<Desktop>>>> = OnceLock::new();
    let mut hubs = HUBS
        .get_or_init(Default::default)
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    Arc::clone(
        hubs.entry(data_dir.to_path_buf())
            .or_insert_with(|| Desktop::new(DesktopConfig::for_data_dir(data_dir))),
    )
}

/// The routes over a given [`Desktop`] (tests give one with a fake helper).
pub fn desktop_routes(desk: Arc<Desktop>) -> Router {
    Router::new()
        .route("/api/desktop/status", get(api_status))
        .route("/api/desktop/settings", put(api_settings))
        .route("/api/desktop/stop", post(api_stop))
        .route("/api/desktop/stream", get(ws_stream))
        .with_state(desk)
}

async fn api_status(State(desk): State<Arc<Desktop>>) -> Response {
    axum::Json(desk.status()).into_response()
}

async fn api_settings(
    State(desk): State<Arc<Desktop>>,
    axum::Json(patch): axum::Json<SettingsPatch>,
) -> Response {
    if current_request_auth() == Some(RequestAuth::Tunnel) {
        tracing::warn!("desktop_settings_refused_tunnel");
        return (
            StatusCode::FORBIDDEN,
            axum::Json(
                json!({ "error": "Remote desktop settings can only be changed on the Mac." }),
            ),
        )
            .into_response();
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

async fn api_stop(State(desk): State<Arc<Desktop>>) -> Response {
    let n = desk.stop_all("api");
    axum::Json(json!({ "stopped": n })).into_response()
}

#[derive(Debug, Default, Deserialize)]
pub struct StreamQuery {
    display: Option<u32>,
    fps: Option<u64>,
    bitrate: Option<u64>,
    scale: Option<f64>,
    codec: Option<String>,
    device: Option<String>,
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

/// Sends a final state and closes the WebSocket.
async fn close_with(socket: &mut WebSocket, state: &str, message: Option<&str>) {
    let _ = send_text(socket, state_text(state, message)).await;
    let _ = socket.send(Message::Close(None)).await;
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
    // Through the Connect tunnel, only a paired device allowed on the Mac gets in (a stream
    // without a known device fails closed). Its verified name is the one shown on the Mac.
    let mut device = protocol::device_name(q.device.as_deref());
    let mut device_id = None;
    if via == Via::Tunnel {
        let Some(d) = tunnel_device.filter(|d| !d.id.is_empty()) else {
            tracing::warn!("desktop_tunnel_without_device");
            close_with(&mut socket, "not_allowed", Some(NOT_ALLOWED)).await;
            return;
        };
        if !d.name.trim().is_empty() {
            device = protocol::device_name(Some(&d.name));
        }
        if !settings.allows(&d.id) {
            tracing::info!(device = %device, "desktop_device_not_allowed");
            desk.note_request(AllowedDevice {
                id: d.id,
                name: device,
            });
            close_with(&mut socket, "not_allowed", Some(NOT_ALLOWED)).await;
            return;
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
        device,
        device_id,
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
        ok = ok && send_text(&mut socket, state_text("waiting_consent", None)).await;
    }
    let consent_deadline = tokio::time::Instant::now() + desk.consent_wait();
    let mut live = false;
    let mut gate = Gate::default();
    let mut close: Option<(&'static str, Option<String>)> = None;
    while ok {
        tokio::select! {
            c = ctl_rx.recv() => match c {
                Some(Ctl::Text(t)) => ok = send_text(&mut socket, t).await,
                Some(Ctl::Live) => {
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
            _ = tokio::time::sleep_until(consent_deadline), if joined.ask && !live => {
                tracing::info!(via = via.as_str(), "desktop_consent_timeout");
                close = Some(("denied", None));
                break;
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
