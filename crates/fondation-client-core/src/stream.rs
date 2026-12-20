//! The WebSocket loop: `/ws-json?stream_deltas=1`, reconnect with backoff, shell reloads.
//!
//! Frames are `{ protocol_version, request_id, payload }`, `payload.frame == "shell"` first,
//! then `event_delta` / `stream_append` (see `fondation-remote/src/stream_deltas.rs`).

use std::sync::{Arc, Weak};
use std::time::Duration;

use futures_util::StreamExt;
use serde_json::Value;
use tokio_tungstenite::tungstenite::Message;

use crate::backoff::{Backoff, random_unit};
use crate::client::{ClientEvent, ConnectionState, FondationClient, lock};
use crate::error::ClientError;
use crate::transport::WsStream;

/// Protocol versions this client understands (`PROTOCOL_VERSION` is 2).
const SUPPORTED: std::ops::RangeInclusive<u64> = 1..=2;
/// The daemon pings every 25 s: silence for this long means a dead link.
const SILENCE_LIMIT: Duration = Duration::from_secs(70);
/// Close code 1008 (policy violation): the device was revoked.
const CLOSE_REVOKED: u16 = 1008;

/// How a connection ended.
enum Ended {
    /// Dropped or failed: reconnect after a backoff.
    Lost,
    /// Final (revoked, incompatible, unauthorized, client gone): stop the loop.
    Stop,
}

#[uniffi::export]
impl FondationClient {
    /// Starts the event stream (a no-op when it already runs). Needs a prior `attach`.
    pub fn start(&self) {
        let Some(rt) = self.runtime_handle() else { return };
        let mut slot = lock(&self.stream_task);
        if slot.as_ref().is_some_and(|h| !h.is_finished()) {
            return;
        }
        let weak = self.me.clone();
        *slot = Some(rt.spawn(run_loop(weak)));
    }

    /// Stops the event stream. The state goes back to `Offline` (unless `Revoked` or
    /// `Incompatible`).
    pub fn stop(&self) {
        if let Some(h) = lock(&self.stream_task).take() {
            h.abort();
        }
        self.set_state_live(ConnectionState::Offline);
    }
}

/// Runs until a final error. Holds the client only while it works, never across a wait, so
/// dropping the last `Arc` still frees it.
async fn run_loop(weak: Weak<FondationClient>) {
    let mut backoff = Backoff::default();
    loop {
        let Some(client) = weak.upgrade() else { return };
        if is_final(&client) {
            return;
        }
        client.set_state_live(ConnectionState::Connecting);
        let Some(transport) = lock(&client.transport).clone() else {
            client.set_state_live(ConnectionState::Offline);
            return;
        };
        let t = Arc::clone(&transport);
        let connected = client.authed(async move { t.connect_ws().await }).await;
        drop(client);
        let ended = match connected {
            Ok(ws) => session(&weak, ws, &mut backoff).await,
            Err(ClientError::Network { .. } | ClientError::Server { .. }) => Ended::Lost,
            Err(e) => {
                // Revoked was announced by `authed`; anything else cannot be fixed by retrying.
                if let Some(client) = weak.upgrade() {
                    tracing::warn!("stream stopped: {e}");
                    client.set_state_live(ConnectionState::Offline);
                }
                return;
            }
        };
        if matches!(ended, Ended::Stop) {
            return;
        }
        let Some(client) = weak.upgrade() else { return };
        if is_final(&client) {
            return;
        }
        client.set_state_live(ConnectionState::Connecting);
        drop(client);
        let wait = backoff.next(false, random_unit());
        tracing::info!(wait_ms = wait.as_millis() as u64, "stream lost, reconnecting");
        tokio::time::sleep(wait).await;
    }
}

fn is_final(client: &FondationClient) -> bool {
    matches!(
        *lock(&client.state),
        ConnectionState::Revoked | ConnectionState::Incompatible
    )
}

/// Reads one connection until it ends.
async fn session(weak: &Weak<FondationClient>, mut ws: WsStream, backoff: &mut Backoff) -> Ended {
    loop {
        let msg = match tokio::time::timeout(SILENCE_LIMIT, ws.next()).await {
            Err(_) => {
                tracing::warn!("stream silent, reconnecting");
                return Ended::Lost;
            }
            Ok(None) | Ok(Some(Err(_))) => return Ended::Lost,
            Ok(Some(Ok(m))) => m,
        };
        let Some(client) = weak.upgrade() else { return Ended::Stop };
        match msg {
            Message::Text(text) => {
                let Ok(frame) = serde_json::from_str::<Value>(&text) else { continue };
                if handle_frame(&client, &frame, backoff).await.is_break() {
                    return Ended::Stop;
                }
            }
            Message::Close(frame) => {
                if frame.is_some_and(|f| u16::from(f.code) == CLOSE_REVOKED) {
                    client.note_error(&ClientError::Revoked);
                    return Ended::Stop;
                }
                return Ended::Lost;
            }
            _ => {}
        }
    }
}

async fn handle_frame(
    client: &Arc<FondationClient>,
    frame: &Value,
    backoff: &mut Backoff,
) -> std::ops::ControlFlow<()> {
    use std::ops::ControlFlow::{Break, Continue};
    if let Some(v) = frame.get("protocol_version").and_then(Value::as_u64)
        && !SUPPORTED.contains(&v)
    {
        tracing::warn!(got = v, "unsupported protocol version");
        *lock(&client.state) = ConnectionState::Incompatible;
        client.emit(ClientEvent::ConnectionStateChanged {
            state: ConnectionState::Incompatible,
        });
        return Break(());
    }
    let payload = &frame["payload"];
    match payload.get("frame").and_then(Value::as_str) {
        Some("shell") => {
            backoff.reset();
            client.set_state_live(ConnectionState::Online);
            reload_shell(client).await;
        }
        Some("event_delta") => {
            let event = &payload["event"];
            match event.get("type").and_then(Value::as_str) {
                Some("extension.notice") => {
                    let message = event["message"].as_str().unwrap_or_default().to_string();
                    client.emit(ClientEvent::NoticePosted { message });
                }
                Some("project_upserted" | "project_deleted" | "thread_upserted" | "thread_deleted") => {
                    reload_shell(client).await;
                }
                _ => {}
            }
        }
        Some("error") if payload["code"] == "client_revoked" => {
            client.note_error(&ClientError::Revoked);
            return Break(());
        }
        _ => {}
    }
    if is_final(client) { Break(()) } else { Continue(()) }
}

/// Reloads `/api/shell`, then tells the observer. A failed reload is not announced: the next
/// event or reconnect retries it.
async fn reload_shell(client: &Arc<FondationClient>) {
    match client.refresh_shell().await {
        Ok(()) => client.emit(ClientEvent::ShellChanged),
        Err(e) => tracing::warn!("shell reload failed: {e}"),
    }
}

impl FondationClient {
    fn runtime_handle(&self) -> Option<tokio::runtime::Handle> {
        self.runtime.as_ref().map(|rt| rt.handle().clone())
    }
}
