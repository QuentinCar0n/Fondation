//! The WebSocket loop: `/ws-json?stream_deltas=1`, reconnect with backoff, shell reloads.
//!
//! Frames are `{ protocol_version, request_id, payload }`, `payload.frame == "shell"` first,
//! then `event_delta` / `stream_append` (see `fondation-remote/src/stream_deltas.rs`).

use std::future::Future;
use std::pin::Pin;
use std::sync::atomic::Ordering::SeqCst;
use std::sync::{Arc, Weak};
use std::time::Duration;

use futures_util::StreamExt;
use serde_json::Value;
use tokio::time::Instant;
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
/// A connection must stay up this long before the reconnect backoff starts over: a daemon that
/// closes right after the shell frame must not get 0.3 s reconnects forever.
const STABLE_AFTER: Duration = Duration::from_secs(10);
/// Least time between the end of a shell reload and the start of the next one.
const RELOAD_MIN_INTERVAL: Duration = Duration::from_millis(250);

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
        let Some(rt) = self.runtime_handle() else {
            return;
        };
        let mut slot = lock(&self.stream_task);
        if slot.as_ref().is_some_and(|h| !h.is_finished()) {
            return;
        }
        let weak = self.me.clone();
        let epoch = self.stream_epoch.load(SeqCst);
        *slot = Some(rt.spawn(run_loop(weak, epoch)));
    }

    /// Stops the event stream. The state goes back to `Offline` (unless `Revoked` or
    /// `Incompatible`), and nothing from the old loop can change it afterwards.
    pub fn stop(&self) {
        self.halt_stream();
    }
}

/// Runs until a final error. Holds the client only while it works, never across a wait, so
/// dropping the last `Arc` still frees it.
async fn run_loop(weak: Weak<FondationClient>, epoch: u64) {
    let mut backoff = Backoff::default();
    loop {
        let Some(client) = weak.upgrade() else { return };
        if is_final(&client) {
            return;
        }
        client.transition(ConnectionState::Connecting, Some(epoch), false);
        let Some(transport) = lock(&client.transport).clone() else {
            client.transition(ConnectionState::Offline, Some(epoch), false);
            return;
        };
        let t = Arc::clone(&transport);
        let connected = client.authed(async move { t.connect_ws().await }).await;
        drop(client);
        let ended = match connected {
            Ok(ws) => session(&weak, ws, &mut backoff, epoch).await,
            Err(ClientError::Network { .. } | ClientError::Server { .. }) => Ended::Lost,
            Err(e) => {
                // Revoked was announced by `authed`; anything else cannot be fixed by retrying.
                if let Some(client) = weak.upgrade() {
                    tracing::warn!("stream stopped: {e}");
                    client.transition(ConnectionState::Offline, Some(epoch), false);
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
        client.transition(ConnectionState::Connecting, Some(epoch), false);
        drop(client);
        let wait = backoff.next(false, random_unit());
        tracing::info!(
            wait_ms = wait.as_millis() as u64,
            "stream lost, reconnecting"
        );
        tokio::time::sleep(wait).await;
    }
}

fn is_final(client: &FondationClient) -> bool {
    matches!(
        *lock(&client.state),
        ConnectionState::Revoked | ConnectionState::Incompatible
    )
}

/// What a frame asks the client to do.
#[derive(Debug, PartialEq, Eq)]
enum Effect {
    /// `protocol_version` outside the supported range.
    Incompatible(u64),
    /// First frame of a connection: online, and the shell must be loaded.
    Shell,
    /// A project or thread changed: the shell is stale.
    ReloadShell,
    Notice(String),
    Revoked,
    Ignore,
}

fn classify(frame: &Value) -> Effect {
    if let Some(v) = frame.get("protocol_version").and_then(Value::as_u64)
        && !SUPPORTED.contains(&v)
    {
        return Effect::Incompatible(v);
    }
    let payload = &frame["payload"];
    match payload.get("frame").and_then(Value::as_str) {
        Some("shell") => Effect::Shell,
        Some("event_delta") => {
            let event = &payload["event"];
            match event.get("type").and_then(Value::as_str) {
                Some("extension.notice") => {
                    // Only a tripped extension is a notice here. `approval_request` and
                    // `approval_resolved` belong to the approval flow (task 6).
                    let message = event["message"].as_str().unwrap_or_default();
                    if event["source"] == "extension_tripped" && !message.is_empty() {
                        Effect::Notice(message.to_string())
                    } else {
                        Effect::Ignore
                    }
                }
                Some(
                    "project_upserted" | "project_deleted" | "thread_upserted" | "thread_deleted",
                ) => Effect::ReloadShell,
                _ => Effect::Ignore,
            }
        }
        Some("error") if payload["code"] == "client_revoked" => Effect::Revoked,
        _ => Effect::Ignore,
    }
}

type ReloadFuture = Pin<Box<dyn Future<Output = Result<(), ClientError>> + Send>>;

/// Coalesces shell reloads: at most one in flight, at least `RELOAD_MIN_INTERVAL` between two,
/// one more run when something changed during a reload, retry with backoff on failure.
/// `next_event` is cancel-safe, so it can sit in a `select!` next to the socket.
struct Reloader {
    dirty: bool,
    running: Option<ReloadFuture>,
    not_before: Instant,
    failures: Backoff,
}

enum Reloaded {
    Done,
    Failed,
}

impl Reloader {
    fn new() -> Self {
        Self {
            dirty: false,
            running: None,
            not_before: Instant::now(),
            failures: Backoff::default(),
        }
    }

    fn mark(&mut self) {
        self.dirty = true;
    }

    async fn next_event(&mut self, start: &mut impl FnMut() -> ReloadFuture) -> Reloaded {
        loop {
            if let Some(fut) = self.running.as_mut() {
                let result = fut.await;
                self.running = None;
                return match result {
                    Ok(()) => {
                        self.failures.reset();
                        self.not_before = Instant::now() + RELOAD_MIN_INTERVAL;
                        Reloaded::Done
                    }
                    Err(_) => {
                        self.dirty = true;
                        self.not_before = Instant::now() + self.failures.next(false, random_unit());
                        Reloaded::Failed
                    }
                };
            }
            if !self.dirty {
                std::future::pending::<()>().await;
            }
            tokio::time::sleep_until(self.not_before).await;
            self.dirty = false;
            self.running = Some(start());
        }
    }
}

fn reload_future(weak: &Weak<FondationClient>) -> ReloadFuture {
    let weak = weak.clone();
    Box::pin(async move {
        match weak.upgrade() {
            Some(c) => c.refresh_shell().await,
            None => Err(ClientError::Network {
                detail: "client dropped".into(),
            }),
        }
    })
}

enum Wake {
    Msg(
        Result<
            Option<Result<Message, tokio_tungstenite::tungstenite::Error>>,
            tokio::time::error::Elapsed,
        >,
    ),
    Reload(Reloaded),
    Stable,
}

/// Reads one connection until it ends.
async fn session(
    weak: &Weak<FondationClient>,
    mut ws: WsStream,
    backoff: &mut Backoff,
    epoch: u64,
) -> Ended {
    let mut reloader = Reloader::new();
    let stable_at = Instant::now() + STABLE_AFTER;
    let mut stable = false;
    let mut start = || reload_future(weak);
    loop {
        let wake = tokio::select! {
            m = tokio::time::timeout(SILENCE_LIMIT, ws.next()) => Wake::Msg(m),
            r = reloader.next_event(&mut start) => Wake::Reload(r),
            () = tokio::time::sleep_until(stable_at), if !stable => Wake::Stable,
        };
        let Some(client) = weak.upgrade() else {
            return Ended::Stop;
        };
        match wake {
            Wake::Stable => {
                stable = true;
                backoff.reset();
            }
            Wake::Reload(Reloaded::Done) => client.emit(ClientEvent::ShellChanged),
            Wake::Reload(Reloaded::Failed) => tracing::warn!("shell reload failed, will retry"),
            Wake::Msg(Err(_)) => {
                tracing::warn!("stream silent, reconnecting");
                return Ended::Lost;
            }
            Wake::Msg(Ok(None | Some(Err(_)))) => return Ended::Lost,
            Wake::Msg(Ok(Some(Ok(msg)))) => match msg {
                Message::Text(text) => {
                    let Ok(frame) = serde_json::from_str::<Value>(&text) else {
                        continue;
                    };
                    match classify(&frame) {
                        Effect::Incompatible(v) => {
                            tracing::warn!(got = v, "unsupported protocol version");
                            client.transition(ConnectionState::Incompatible, Some(epoch), false);
                            return Ended::Stop;
                        }
                        Effect::Shell => {
                            client.transition(ConnectionState::Online, Some(epoch), false);
                            reloader.mark();
                        }
                        Effect::ReloadShell => reloader.mark(),
                        Effect::Notice(message) => {
                            client.emit(ClientEvent::NoticePosted { message })
                        }
                        Effect::Revoked => {
                            client.note_error(&ClientError::Revoked);
                            return Ended::Stop;
                        }
                        Effect::Ignore => {}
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
            },
        }
        if is_final(&client) {
            return Ended::Stop;
        }
    }
}

impl FondationClient {
    fn runtime_handle(&self) -> Option<tokio::runtime::Handle> {
        self.runtime.as_ref().map(|rt| rt.handle().clone())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::sync::atomic::AtomicUsize;

    fn delta(event: Value) -> Value {
        json!({"protocol_version": 2, "request_id": null,
               "payload": {"frame": "event_delta", "seq": 1, "event": event}})
    }

    #[test]
    fn frames_map_to_effects() {
        let shell = json!({"protocol_version":2,"request_id":null,"payload":{"frame":"shell"}});
        assert_eq!(classify(&shell), Effect::Shell);
        let v1 = json!({"protocol_version":1,"request_id":null,"payload":{"frame":"shell"}});
        assert_eq!(classify(&v1), Effect::Shell);
        let v3 = json!({"protocol_version":3,"request_id":null,"payload":{"frame":"shell"}});
        assert_eq!(classify(&v3), Effect::Incompatible(3));
        let v0 = json!({"protocol_version":0,"request_id":null,"payload":{"frame":"pong"}});
        assert_eq!(classify(&v0), Effect::Incompatible(0));
        assert_eq!(
            classify(&delta(json!({"type":"thread_upserted"}))),
            Effect::ReloadShell
        );
        assert_eq!(
            classify(&delta(json!({"type":"project_deleted"}))),
            Effect::ReloadShell
        );
        assert_eq!(
            classify(&delta(json!({"type":"turn_item_upserted"}))),
            Effect::Ignore
        );
        let err = json!({"protocol_version":2,"payload":{"frame":"error","code":"client_revoked","message":""}});
        assert_eq!(classify(&err), Effect::Revoked);
        let other =
            json!({"protocol_version":2,"payload":{"frame":"error","code":"pty","message":""}});
        assert_eq!(classify(&other), Effect::Ignore);
    }

    #[test]
    fn only_tripped_extensions_post_notices() {
        let notice = |source: &str, message: &str| {
            delta(
                json!({"type":"extension.notice","extension_id":"x","source":source,"message":message}),
            )
        };
        assert_eq!(
            classify(&notice("extension_tripped", "x stopped")),
            Effect::Notice("x stopped".into())
        );
        assert_eq!(classify(&notice("extension_tripped", "")), Effect::Ignore);
        assert_eq!(classify(&notice("approval_request", "ask")), Effect::Ignore);
        assert_eq!(
            classify(&notice("approval_resolved", "done")),
            Effect::Ignore
        );
    }

    /// A fake reload that takes `take` to finish and counts its runs.
    fn fake(
        count: &Arc<AtomicUsize>,
        take: Duration,
        fail_first: usize,
    ) -> impl FnMut() -> ReloadFuture {
        let count = Arc::clone(count);
        move || {
            let n = count.fetch_add(1, SeqCst);
            Box::pin(async move {
                tokio::time::sleep(take).await;
                if n < fail_first {
                    Err(ClientError::Network { detail: "x".into() })
                } else {
                    Ok(())
                }
            })
        }
    }

    #[tokio::test(start_paused = true)]
    async fn burst_of_events_coalesces_into_few_reloads() {
        let count = Arc::new(AtomicUsize::new(0));
        let mut start = fake(&count, Duration::from_millis(50), 0);
        let mut rl = Reloader::new();
        for _ in 0..100 {
            rl.mark();
        }
        assert!(matches!(rl.next_event(&mut start).await, Reloaded::Done));
        // Events keep coming while the next run waits for its minimum interval.
        for _ in 0..100 {
            rl.mark();
        }
        let t = Instant::now();
        assert!(matches!(rl.next_event(&mut start).await, Reloaded::Done));
        assert!(t.elapsed() >= RELOAD_MIN_INTERVAL, "{:?}", t.elapsed());
        assert_eq!(count.load(SeqCst), 2, "200 marks, 2 reloads");
        // Nothing dirty: nothing runs.
        let idle = tokio::time::timeout(Duration::from_secs(5), rl.next_event(&mut start)).await;
        assert!(idle.is_err());
        assert_eq!(count.load(SeqCst), 2);
    }

    #[tokio::test(start_paused = true)]
    async fn mark_during_reload_runs_once_more() {
        let count = Arc::new(AtomicUsize::new(0));
        let mut start = fake(&count, Duration::from_millis(100), 0);
        let mut rl = Reloader::new();
        rl.mark();
        // Half way through the reload, the select! loop drops `next_event` and marks.
        let half = tokio::time::timeout(Duration::from_millis(50), rl.next_event(&mut start)).await;
        assert!(half.is_err());
        rl.mark();
        assert!(matches!(rl.next_event(&mut start).await, Reloaded::Done));
        assert!(matches!(rl.next_event(&mut start).await, Reloaded::Done));
        assert_eq!(count.load(SeqCst), 2);
    }

    #[tokio::test(start_paused = true)]
    async fn failed_reload_retries_after_a_backoff() {
        let count = Arc::new(AtomicUsize::new(0));
        let mut start = fake(&count, Duration::from_millis(10), 2);
        let mut rl = Reloader::new();
        rl.mark();
        let t = Instant::now();
        assert!(matches!(rl.next_event(&mut start).await, Reloaded::Failed));
        assert!(matches!(rl.next_event(&mut start).await, Reloaded::Failed));
        assert!(matches!(rl.next_event(&mut start).await, Reloaded::Done));
        // 0.3 s then 1 s of backoff between the three runs.
        assert!(
            t.elapsed() >= Duration::from_millis(1300),
            "{:?}",
            t.elapsed()
        );
        assert_eq!(count.load(SeqCst), 3);
    }
}
