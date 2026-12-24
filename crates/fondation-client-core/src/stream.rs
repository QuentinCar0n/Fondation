//! The WebSocket loop: `/ws-json?stream_deltas=1`, reconnect with backoff, shell reloads.
//!
//! Frames are `{ protocol_version, request_id, payload }`, `payload.frame == "shell"` first,
//! then `event_delta` / `stream_append` (see `fondation-remote/src/stream_deltas.rs`).

use std::future::Future;
use std::pin::Pin;
use std::sync::atomic::Ordering::SeqCst;
use std::sync::{Arc, Weak};
use std::time::Duration;

use futures_util::{SinkExt, StreamExt};
use serde_json::Value;
use tokio::sync::mpsc;
use tokio::time::Instant;
use tokio_tungstenite::tungstenite::Message;

use crate::backoff::{Backoff, random_unit};
use crate::client::{ClientEvent, ConnectionState, FondationClient, lock};
use crate::error::ClientError;
use crate::timeline::{Append, Received, received};

/// Protocol versions this client understands (`PROTOCOL_VERSION` is 2).
const SUPPORTED: std::ops::RangeInclusive<u64> = 1..=2;
/// The daemon pings every 25 s: silence for this long means a dead link.
const SILENCE_LIMIT: Duration = Duration::from_secs(70);
/// Close code 1008 (policy violation): the device was revoked.
const CLOSE_REVOKED: u16 = 1008;
/// A connection must stay up this long before the reconnect backoff starts over: a daemon that
/// closes right after the shell frame must not get immediate reconnects forever.
const STABLE_AFTER: Duration = Duration::from_secs(5);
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

    /// Stops the event stream. The state goes back to `Offline` (unless it is final: `Revoked`,
    /// `Incompatible`, `SignInRequired`, `AccountRootChanged`), and nothing from the old loop can change it afterwards.
    pub fn stop(&self) {
        self.halt_stream();
    }
}

/// Runs until a final error. Holds the client only while it works, never across a wait, so
/// dropping the last `Arc` still frees it.
async fn run_loop(weak: Weak<FondationClient>, epoch: u64) {
    let mut backoff = Backoff::stream();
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
            Ok(ws) => {
                // Frames to the daemon (`stream_resync`) go through a task of their own, so
                // the read loop never waits on a write.
                let (sink, stream) = ws.split();
                let (tx, rx) = mpsc::channel(16);
                let writer = tokio::spawn(write_frames(sink, rx));
                let ended = session(&weak, stream, &tx, &mut backoff, epoch).await;
                writer.abort();
                backoff.link_lost();
                ended
            }
            Err(ClientError::Network { .. } | ClientError::Server { .. }) => Ended::Lost,
            // A local daemon that restarts with a new token: read again at the next try.
            Err(ClientError::Unauthorized) if transport.is_local() => Ended::Lost,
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

/// Item ids with a `stream_resync` on its way: one per id, until a whole item for it arrives.
#[derive(Default)]
struct PendingResync(std::collections::HashSet<String>);

impl PendingResync {
    /// Whether a resync of `item_id` should be sent now (none is pending).
    fn want(&mut self, item_id: &str) -> bool {
        self.0.insert(item_id.to_string())
    }
    /// A whole item arrived, or the send failed: a later gap may ask again.
    fn clear(&mut self, item_id: &str) {
        self.0.remove(item_id);
    }
}

/// Sends `stream_resync` for each item id received, until the channel or the socket closes.
async fn write_frames<K>(mut sink: K, mut ids: mpsc::Receiver<String>)
where
    K: futures_util::Sink<Message> + Unpin,
{
    while let Some(item_id) = ids.recv().await {
        let frame = serde_json::json!({
            "protocol_version": 2, "request_id": null,
            "payload": {"frame": "stream_resync", "item_id": item_id}
        });
        if sink.send(Message::text(frame.to_string())).await.is_err() {
            return;
        }
    }
}

fn is_final(client: &FondationClient) -> bool {
    lock(&client.state).is_final()
}

/// What a frame asks the client to do.
#[derive(Debug)]
#[cfg_attr(test, derive(PartialEq))]
enum Effect {
    /// `protocol_version` outside the supported range.
    Incompatible(u64),
    /// First frame of a connection: online, and the shell must be loaded.
    Shell,
    /// A project or thread changed: the shell is stale.
    ReloadShell,
    Notice(String),
    /// A whole timeline item (new or updated).
    Item(Box<Received>),
    /// Text appended to a streaming reply.
    Append(Append),
    /// Items from this ordinal on were removed.
    Truncate {
        thread_id: String,
        from_ordinal: u64,
    },
    /// The thread is gone: the shell is stale and its timeline is dropped.
    ThreadDeleted(String),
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
                Some("turn_item_upserted") => {
                    received(event).map_or(Effect::Ignore, |item| Effect::Item(Box::new(item)))
                }
                Some("thread_truncated") => {
                    match (event["thread_id"].as_str(), event["from_ordinal"].as_u64()) {
                        (Some(id), Some(from_ordinal)) => Effect::Truncate {
                            thread_id: id.to_string(),
                            from_ordinal,
                        },
                        _ => Effect::Ignore,
                    }
                }
                Some("thread_deleted") => match event["thread_id"].as_str() {
                    Some(id) => Effect::ThreadDeleted(id.to_string()),
                    None => Effect::ReloadShell,
                },
                Some("project_upserted" | "project_deleted" | "thread_upserted") => {
                    Effect::ReloadShell
                }
                _ => Effect::Ignore,
            }
        }
        Some("stream_append") => parse_append(payload).map_or(Effect::Ignore, Effect::Append),
        Some("error") if payload["code"] == "client_revoked" => Effect::Revoked,
        _ => Effect::Ignore,
    }
}

fn parse_append(p: &Value) -> Option<Append> {
    Some(Append {
        thread_id: p["thread_id"].as_str()?.to_string(),
        item_id: p["item_id"].as_str()?.to_string(),
        updated_at_ms: p["updated_at_ms"].as_i64()?,
        offset: p["offset"].as_u64()?,
        len: p["len"].as_u64()?,
        text: p["text"].as_str()?.to_string(),
    })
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
            failures: Backoff::stream(),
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
    Msg(Option<Result<Message, tokio_tungstenite::tungstenite::Error>>),
    Silent,
    Reload(Reloaded),
    Stable,
}

/// Reads one connection until it ends.
async fn session<S>(
    weak: &Weak<FondationClient>,
    mut ws: S,
    resync: &mpsc::Sender<String>,
    backoff: &mut Backoff,
    epoch: u64,
) -> Ended
where
    S: futures_util::Stream<Item = Result<Message, tokio_tungstenite::tungstenite::Error>> + Unpin,
{
    let mut reloader = Reloader::new();
    let mut pending = PendingResync::default();
    // Both clocks are absolute: a wake caused by a reload does not restart them.
    let mut last_rx = Instant::now();
    // Starts at the first shell frame, not at connect.
    let mut stable_at: Option<Instant> = None;
    let mut stable = false;
    let mut start = || reload_future(weak);
    loop {
        let wake = tokio::select! {
            m = ws.next() => Wake::Msg(m),
            () = tokio::time::sleep_until(last_rx + SILENCE_LIMIT) => Wake::Silent,
            r = reloader.next_event(&mut start) => Wake::Reload(r),
            () = tokio::time::sleep_until(stable_at.unwrap_or(last_rx)), if !stable && stable_at.is_some() => Wake::Stable,
        };
        let Some(client) = weak.upgrade() else {
            return Ended::Stop;
        };
        match wake {
            Wake::Stable => {
                stable = true;
                backoff.reset();
            }
            Wake::Reload(Reloaded::Done) => client.emit_live(ClientEvent::ShellChanged, epoch),
            Wake::Reload(Reloaded::Failed) => tracing::warn!("shell reload failed, will retry"),
            Wake::Silent => {
                tracing::warn!("stream silent, reconnecting");
                return Ended::Lost;
            }
            Wake::Msg(None | Some(Err(_))) => return Ended::Lost,
            Wake::Msg(Some(Ok(msg))) => {
                last_rx = Instant::now();
                match msg {
                    Message::Text(text) => {
                        let Ok(frame) = serde_json::from_str::<Value>(&text) else {
                            continue;
                        };
                        match classify(&frame) {
                            Effect::Incompatible(v) => {
                                tracing::warn!(got = v, "unsupported protocol version");
                                client.protocol_got.store(v as u32, SeqCst);
                                client.transition(
                                    ConnectionState::Incompatible,
                                    Some(epoch),
                                    false,
                                );
                                return Ended::Stop;
                            }
                            Effect::Shell => {
                                client.transition(ConnectionState::Online, Some(epoch), false);
                                backoff.link_up();
                                stable_at.get_or_insert(Instant::now() + STABLE_AFTER);
                                client.emit_live(ClientEvent::StreamResynced, epoch);
                                reloader.mark();
                                // Frames of the dropped connection are gone: reconcile.
                                client.refetch_open_threads(epoch);
                            }
                            Effect::Item(item) => {
                                pending.clear(&item.item.id);
                                client.on_item(&item, epoch);
                            }
                            Effect::Append(append) => {
                                if let Some(item_id) = client.on_append(&append, epoch) {
                                    // One resync per item: the snapshot it brings clears it. Queue
                                    // full: the page reload helps, and a later gap may ask again.
                                    if pending.want(&item_id)
                                        && resync.try_send(item_id.clone()).is_err()
                                    {
                                        pending.clear(&item_id);
                                    }
                                }
                            }
                            Effect::Truncate {
                                thread_id,
                                from_ordinal,
                            } => client.on_truncate(&thread_id, from_ordinal, epoch),
                            Effect::ThreadDeleted(thread_id) => {
                                reloader.mark();
                                client.on_thread_deleted(&thread_id, epoch);
                            }
                            Effect::ReloadShell => {
                                reloader.mark();
                                let event = &frame["payload"]["event"];
                                if event["type"] == "thread_upserted" {
                                    client.on_thread_upserted(event, epoch);
                                }
                            }
                            Effect::Notice(message) => {
                                client.emit_live(ClientEvent::NoticePosted { message }, epoch)
                            }
                            Effect::Revoked => {
                                client.note_error(&ClientError::Revoked);
                                return Ended::Stop;
                            }
                            Effect::Ignore => {}
                        }
                        client.on_frame(&frame, epoch);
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
    fn timeline_frames_map_to_effects() {
        let append = json!({"protocol_version":2,"request_id":null,"payload":{
            "frame":"stream_append","seq":3,"thread_id":"t1","item_id":"i1","run_id":"r1",
            "ordinal":4,"updated_at_ms":9,"offset":2,"text":"llo","len":5,"version":1}});
        assert_eq!(
            classify(&append),
            Effect::Append(Append {
                thread_id: "t1".into(),
                item_id: "i1".into(),
                updated_at_ms: 9,
                offset: 2,
                len: 5,
                text: "llo".into()
            })
        );
        let broken = json!({"protocol_version":2,"payload":{"frame":"stream_append","seq":3}});
        assert_eq!(classify(&broken), Effect::Ignore);
        let upsert = delta(
            json!({"type":"turn_item_upserted","id":"i1","thread_id":"t1",
            "run_id":"r1","ordinal":4,"created_at_ms":1,"updated_at_ms":9,
            "kind":{"type":"assistant_message","text":"Hi","streaming":true}}),
        );
        assert!(
            matches!(classify(&upsert), Effect::Item(i) if i.item.id == "i1" && i.item.ordinal == 4)
        );
    }

    #[test]
    fn truncation_and_deletion_map_to_effects() {
        assert_eq!(
            classify(&delta(
                json!({"type":"thread_truncated","thread_id":"t1","from_ordinal":4})
            )),
            Effect::Truncate {
                thread_id: "t1".into(),
                from_ordinal: 4
            }
        );
        assert_eq!(
            classify(&delta(json!({"type":"thread_deleted","thread_id":"t1"}))),
            Effect::ThreadDeleted("t1".into())
        );
        assert_eq!(
            classify(&delta(json!({"type":"thread_deleted"}))),
            Effect::ReloadShell
        );
    }

    fn whole(text: &str, at: i64, streaming: bool) -> Value {
        delta(
            json!({"type":"turn_item_upserted","id":"i1","thread_id":"t1","run_id":"r1",
            "ordinal":4,"created_at_ms":1,"updated_at_ms":at,
            "kind":{"type":"assistant_message","text":text,"streaming":streaming}}),
        )
    }

    fn more(text: &str, offset: u64, at: i64) -> Value {
        json!({"protocol_version":2,"request_id":null,"payload":{
            "frame":"stream_append","seq":1,"thread_id":"t1","item_id":"i1","run_id":"r1",
            "ordinal":4,"updated_at_ms":at,"offset":offset,"text":text,
            "len":offset + text.len() as u64,"version":1}})
    }

    /// Appends, a whole snapshot in the middle, appends again, then a gap: the text is complete
    /// and the gap asks for a resync of the item.
    #[tokio::test]
    async fn appends_cross_a_whole_snapshot_and_a_gap_asks_for_resync() {
        let client = FondationClient::new(
            "/tmp/unused".into(),
            Arc::new(Quiet),
            Arc::new(Quiet),
            Arc::new(Quiet),
        )
        .unwrap();
        lock(&client.timelines).track("t1");
        let shell = json!({"protocol_version":2,"request_id":null,"payload":{"frame":"shell"}});
        let frames = [
            shell,
            whole("He", 1, true),
            more("llo", 2, 2),
            whole("Hello wor", 3, true),
            more("ld", 9, 4),
            more("!!", 50, 5), // a gap
        ];
        let ws = futures_util::stream::iter(
            frames.into_iter().map(|f| Ok(Message::text(f.to_string()))),
        );
        let (tx, mut rx) = mpsc::channel(4);
        let weak = Arc::downgrade(&client);
        let mut backoff = Backoff::stream();
        let ended = session(&weak, Box::pin(ws), &tx, &mut backoff, 0).await;
        assert!(matches!(ended, Ended::Lost));
        let items = client.timeline("t1".into());
        assert_eq!(items.len(), 1);
        assert_eq!(items[0].text, "Hello world");
        assert!(items[0].streaming);
        assert_eq!(rx.try_recv().unwrap(), "i1");
    }

    #[test]
    fn one_resync_per_item_until_it_is_cleared() {
        let mut p = PendingResync::default();
        assert!(p.want("i1"));
        assert!(!p.want("i1"));
        assert!(p.want("i2"));
        p.clear("i1");
        assert!(p.want("i1"));
    }

    /// Two gaps on one item send one resync; a whole item for it re-arms the next gap.
    #[tokio::test]
    async fn gaps_on_one_item_send_one_resync_until_a_whole_item_arrives() {
        let client = FondationClient::new(
            "/tmp/unused".into(),
            Arc::new(Quiet),
            Arc::new(Quiet),
            Arc::new(Quiet),
        )
        .unwrap();
        lock(&client.timelines).track("t1");
        let shell = json!({"protocol_version":2,"request_id":null,"payload":{"frame":"shell"}});
        let frames = [
            shell,
            more("a", 40, 1), // unknown item: gap
            more("b", 41, 2), // same item: no second resync
            whole("Hi", 3, true),
            more("c", 90, 4), // gap again after the snapshot
        ];
        let ws = futures_util::stream::iter(
            frames.into_iter().map(|f| Ok(Message::text(f.to_string()))),
        );
        let (tx, mut rx) = mpsc::channel(8);
        let weak = Arc::downgrade(&client);
        let mut backoff = Backoff::stream();
        session(&weak, Box::pin(ws), &tx, &mut backoff, 0).await;
        assert_eq!(rx.try_recv().unwrap(), "i1");
        assert_eq!(rx.try_recv().unwrap(), "i1");
        assert!(rx.try_recv().is_err(), "exactly two resyncs");
    }

    #[tokio::test]
    async fn resync_frames_reach_the_socket() {
        let (tx, rx) = mpsc::channel(4);
        let sent = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
        let log = Arc::clone(&sent);
        let out = Box::pin(futures_util::sink::unfold((), move |(), m: Message| {
            let log = Arc::clone(&log);
            async move {
                log.lock().unwrap().push(m.into_text().unwrap().to_string());
                Ok::<(), std::convert::Infallible>(())
            }
        }));
        tx.send("i1".to_string()).await.unwrap();
        drop(tx);
        write_frames(out, rx).await;
        let text = sent.lock().unwrap().pop().unwrap();
        let frame: Value = serde_json::from_str(&text).unwrap();
        assert_eq!(frame["payload"]["frame"], "stream_resync");
        assert_eq!(frame["payload"]["item_id"], "i1");
        assert_eq!(frame["protocol_version"], 2);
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

    struct Quiet;
    impl crate::platform::SecureStore for Quiet {
        fn get(&self, _: String) -> Option<String> {
            None
        }
        fn set(&self, _: String, _: String) {}
        fn remove(&self, _: String) {}
    }
    impl crate::platform::ClientObserver for Quiet {
        fn on_event(&self, _: ClientEvent) {}
    }
    impl crate::platform::Logger for Quiet {
        fn log(&self, _: crate::platform::LogLevel, _: String) {}
    }

    /// No frame after the shell one and every reload failing (not attached): the reloader
    /// wakes the loop again and again, yet the silence clock keeps running from the last frame.
    #[tokio::test(start_paused = true)]
    async fn silence_is_not_restarted_by_reload_wakes() {
        let client = FondationClient::new(
            "/tmp/unused".into(),
            Arc::new(Quiet),
            Arc::new(Quiet),
            Arc::new(Quiet),
        )
        .unwrap();
        let shell = r#"{"protocol_version":2,"request_id":null,"payload":{"frame":"shell"}}"#;
        let ws = futures_util::stream::iter([Ok(Message::text(shell))])
            .chain(futures_util::stream::pending());
        let weak = Arc::downgrade(&client);
        let mut backoff = Backoff::stream();
        let t = Instant::now();
        let ended = session(&weak, Box::pin(ws), &mpsc::channel(1).0, &mut backoff, 0).await;
        assert!(matches!(ended, Ended::Lost));
        let took = t.elapsed();
        assert!(
            took >= SILENCE_LIMIT && took < SILENCE_LIMIT + Duration::from_secs(1),
            "{took:?}"
        );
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
        // 0.02 s then 0.8 s of backoff between the three runs.
        assert!(
            t.elapsed() >= Duration::from_millis(820),
            "{:?}",
            t.elapsed()
        );
        assert_eq!(count.load(SeqCst), 3);
    }
}
