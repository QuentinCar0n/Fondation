//! Any other WebSocket of the daemon (browser and device pictures, desktop, voice, a second
//! `/ws-json`), on a direct attach or through the Connect bridge.
//!
//! One socket is one connection: it does not reconnect. The Apple viewers open a new one and say
//! again what they want (size, quality), which only the screen knows.
//!
//! A slow app. Messages wait in a queue of `max_queued` messages and `QUEUE_BYTES` bytes. When it
//! is full the rule is the caller's:
//! - `Wait` (default): the core stops reading. Nothing is lost or reordered; the daemon sees a slow
//!   reader and applies its own rule (it drops old pictures and sends a key frame, or closes).
//!   Through a Connect tunnel, a socket left unread this way, or read too slowly, slows the other
//!   calls down for 2 seconds at most, then is closed alone (`SOCKET_HOLD` in `connect/relay.rs`).
//! - `DropOldestBinary`: the oldest waiting binary message makes room (`dropped()` counts them). A
//!   text message is never dropped. For pictures that each stand alone.
//!
//! Sending never blocks: a message goes to a bounded queue, or is refused when that is full.

use std::collections::VecDeque;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::{Arc, Condvar, Mutex};
use std::time::Duration;

use futures_util::{Sink, SinkExt, Stream, StreamExt};
use tokio::sync::Notify;
use tokio::time::Instant;
use tokio_tungstenite::tungstenite::protocol::CloseFrame;
use tokio_tungstenite::tungstenite::{Error as WsError, Message};
use tokio_util::sync::CancellationToken;

use crate::client::{FondationClient, lock};
use crate::error::ClientError;
use crate::request::{QueryItem, build_url};

/// Largest message accepted (the limit of the Apple viewers).
const MAX_MESSAGE: usize = 16 << 20;
const DEFAULT_QUEUED: u32 = 256;
const QUEUE_BYTES: usize = 8 << 20;
const SEND_QUEUED: usize = 1024;
const SEND_BYTES: usize = 4 << 20;
const SEND_TIMEOUT: Duration = Duration::from_secs(30);
const PING_EVERY: Duration = Duration::from_secs(20);
/// No answer to three pings: the link is dead.
const SILENCE_LIMIT: Duration = Duration::from_secs(65);
/// How long the daemon may take to answer our close.
const CLOSE_GRACE: Duration = Duration::from_secs(2);

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum SocketMessage {
    Text { text: String },
    Binary { data: Vec<u8> },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum SocketState {
    Open,
    /// `close` was called; `on_closed` is still to come.
    Closing,
    Closed,
}

/// What happens to incoming messages when the app does not keep up (see `open_socket`).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, uniffi::Enum)]
pub enum SlowRule {
    #[default]
    Wait,
    DropOldestBinary,
}

#[derive(Debug, Clone, Default, uniffi::Record)]
pub struct SocketOptions {
    /// Left out: `Wait`.
    #[uniffi(default = None)]
    pub slow_rule: Option<SlowRule>,
    /// Messages that may wait for the app. Left out: 256.
    #[uniffi(default = None)]
    pub max_queued: Option<u32>,
}

/// Receives one socket's messages, in order, on a thread of its own: a slow call delays this
/// socket only. The core keeps the observer until `on_closed` returns.
#[uniffi::export(with_foreign)]
pub trait SocketObserver: Send + Sync {
    /// May come before `open_socket` has returned the socket.
    fn on_message(&self, message: SocketMessage);
    /// The last call, exactly once. `code`: the close code of the daemon, or the one given to
    /// `close`; `None` when the link was lost.
    fn on_closed(&self, code: Option<u16>, reason: String);
}

fn size(m: &SocketMessage) -> usize {
    match m {
        SocketMessage::Text { text } => text.len(),
        SocketMessage::Binary { data } => data.len(),
    }
}

/// Messages waiting, with their total size.
#[derive(Default)]
struct Queue {
    items: VecDeque<SocketMessage>,
    bytes: usize,
}

impl Queue {
    /// Whether `more` bytes fit. One message always fits in an empty queue.
    fn fits(&self, more: usize, max_items: usize, max_bytes: usize) -> bool {
        self.items.is_empty() || (self.items.len() < max_items && self.bytes + more <= max_bytes)
    }
    fn push(&mut self, m: SocketMessage) {
        self.bytes += size(&m);
        self.items.push_back(m);
    }
    fn pop(&mut self) -> Option<SocketMessage> {
        let m = self.items.pop_front()?;
        self.bytes -= size(&m);
        Some(m)
    }
    /// Removes the oldest binary message.
    fn shed(&mut self) -> bool {
        let oldest = self
            .items
            .iter()
            .position(|m| matches!(m, SocketMessage::Binary { .. }));
        match oldest.and_then(|i| self.items.remove(i)) {
            Some(m) => {
                self.bytes -= size(&m);
                true
            }
            None => false,
        }
    }
    fn clear(&mut self) {
        self.items.clear();
        self.bytes = 0;
    }
}

struct Inner {
    incoming: Queue,
    outgoing: Queue,
    dropped: u64,
    /// `close` was called with this.
    closing: Option<(u16, String)>,
    /// The connection is over.
    ended: Option<(Option<u16>, String)>,
}

struct Shared {
    inner: Mutex<Inner>,
    rule: SlowRule,
    max_queued: usize,
    /// For the delivery thread: a message or the end.
    ready: Condvar,
    /// For the reader: the app took a message.
    room: Notify,
    /// For the writer: something to send, or `close`.
    work: Notify,
}

impl Shared {
    fn new(options: &SocketOptions) -> Arc<Self> {
        Arc::new(Self {
            inner: Mutex::new(Inner {
                incoming: Queue::default(),
                outgoing: Queue::default(),
                dropped: 0,
                closing: None,
                ended: None,
            }),
            rule: options.slow_rule.unwrap_or_default(),
            max_queued: options.max_queued.unwrap_or(DEFAULT_QUEUED).max(1) as usize,
            ready: Condvar::new(),
            room: Notify::new(),
            work: Notify::new(),
        })
    }

    /// Queues an incoming message, or gives it back when the reader must wait.
    fn offer(&self, m: SocketMessage) -> Option<SocketMessage> {
        let mut inner = lock(&self.inner);
        if inner.closing.is_some() {
            return None; // the app is done with it
        }
        while !inner.incoming.fits(size(&m), self.max_queued, QUEUE_BYTES) {
            if self.rule == SlowRule::Wait {
                return Some(m);
            }
            if inner.incoming.shed() {
                inner.dropped += 1;
            } else if matches!(m, SocketMessage::Binary { .. }) {
                inner.dropped += 1;
                return None;
            } else {
                return Some(m);
            }
        }
        inner.incoming.push(m);
        self.ready.notify_one();
        None
    }

    async fn deliver_later(&self, mut m: SocketMessage) {
        loop {
            let room = self.room.notified();
            match self.offer(m) {
                None => return,
                Some(back) => m = back,
            }
            room.await;
        }
    }

    fn send(&self, m: SocketMessage) -> Result<(), ClientError> {
        let mut inner = lock(&self.inner);
        if inner.ended.is_some() || inner.closing.is_some() {
            return Err(ClientError::invalid_state("the socket is closed"));
        }
        if size(&m) > MAX_MESSAGE || !inner.outgoing.fits(size(&m), SEND_QUEUED, SEND_BYTES) {
            return Err(ClientError::invalid_state(
                "the send queue of the socket is full",
            ));
        }
        inner.outgoing.push(m);
        drop(inner);
        self.work.notify_one();
        Ok(())
    }

    fn close(&self, code: u16, reason: String) {
        let mut inner = lock(&self.inner);
        if inner.ended.is_some() || inner.closing.is_some() {
            return;
        }
        inner.closing = Some((code, reason));
        inner.incoming.clear();
        drop(inner);
        self.work.notify_one();
        self.room.notify_one();
    }

    fn end(&self, code: Option<u16>, reason: String) {
        let mut inner = lock(&self.inner);
        if inner.ended.is_none() {
            inner.ended = Some((code, reason));
        }
        self.ready.notify_one();
    }

    /// The delivery thread.
    fn deliver(&self, observer: &dyn SocketObserver) {
        loop {
            let next = {
                let mut inner = lock(&self.inner);
                loop {
                    if let Some(m) = inner.incoming.pop() {
                        break Ok(m);
                    }
                    if let Some(end) = inner.ended.clone() {
                        break Err(end);
                    }
                    inner = self.ready.wait(inner).unwrap_or_else(|p| p.into_inner());
                }
            };
            self.room.notify_one();
            let last = next.is_err();
            let call = AssertUnwindSafe(|| match next {
                Ok(m) => observer.on_message(m),
                Err((code, reason)) => observer.on_closed(code, reason),
            });
            if catch_unwind(call).is_err() {
                tracing::error!("socket callback panicked");
            }
            if last {
                return;
            }
        }
    }
}

type End = (Option<u16>, String);

fn lost(why: &str) -> End {
    (None, why.to_string())
}

async fn read_loop<S>(shared: &Shared, mut ws: S) -> End
where
    S: Stream<Item = Result<Message, WsError>> + Unpin,
{
    loop {
        // The clock runs while we read, not while we wait for the app.
        let Ok(next) = tokio::time::timeout(SILENCE_LIMIT, ws.next()).await else {
            return lost("the daemon stopped answering");
        };
        let message = match next {
            Some(Ok(Message::Text(t))) => SocketMessage::Text {
                text: t.to_string(),
            },
            Some(Ok(Message::Binary(b))) => SocketMessage::Binary { data: b.to_vec() },
            Some(Ok(Message::Close(frame))) => {
                return match frame {
                    Some(f) => (Some(f.code.into()), f.reason.to_string()),
                    None => (Some(1005), String::new()),
                };
            }
            Some(Ok(_)) => continue,
            Some(Err(WsError::Capacity(_))) => return lost("a message is larger than 16 MiB"),
            Some(Err(_)) | None => return lost("the connection was lost"),
        };
        shared.deliver_later(message).await;
    }
}

async fn write_loop<K>(shared: &Shared, mut ws: K) -> End
where
    K: Sink<Message, Error = WsError> + Unpin,
{
    let mut ping_at = Instant::now() + PING_EVERY;
    loop {
        let (next, closing) = {
            let mut inner = lock(&shared.inner);
            (inner.outgoing.pop(), inner.closing.clone())
        };
        let message = match (next, closing) {
            (Some(SocketMessage::Text { text }), _) => Message::text(text),
            (Some(SocketMessage::Binary { data }), _) => Message::binary(data),
            (None, Some((code, reason))) => {
                let frame = CloseFrame {
                    code: code.into(),
                    reason: reason.clone().into(),
                };
                let _ =
                    tokio::time::timeout(CLOSE_GRACE, ws.send(Message::Close(Some(frame)))).await;
                // The daemon's answer ends the read loop first.
                tokio::time::sleep(CLOSE_GRACE).await;
                return (Some(code), reason);
            }
            (None, None) => {
                tokio::select! {
                    _ = shared.work.notified() => continue,
                    _ = tokio::time::sleep_until(ping_at) => {}
                }
                ping_at = Instant::now() + PING_EVERY;
                Message::Ping(Vec::new().into())
            }
        };
        match tokio::time::timeout(SEND_TIMEOUT, ws.send(message)).await {
            Ok(Ok(())) => {}
            // The read loop knows better why (a close frame, a reset).
            Ok(Err(_)) => {
                tokio::time::sleep(CLOSE_GRACE).await;
                return lost("the connection was lost");
            }
            Err(_) => return lost("the daemon stopped reading"),
        }
    }
}

/// Says the end even when the task is dropped with the client, be it before its first step.
struct EndOnDrop(Arc<Shared>);
impl Drop for EndOnDrop {
    fn drop(&mut self) {
        self.0.end(None, "the client was closed".into());
    }
}

async fn run<S, K>(guard: EndOnDrop, stream: S, sink: K, gone: CancellationToken)
where
    S: Stream<Item = Result<Message, WsError>> + Unpin,
    K: Sink<Message, Error = WsError> + Unpin,
{
    let shared = &guard.0;
    let (code, reason) = tokio::select! {
        _ = gone.cancelled() => lost("the client left this daemon"),
        end = read_loop(shared, stream) => end,
        end = write_loop(shared, sink) => end,
    };
    // After `close`, the app reads the code it gave, whatever the daemon echoed.
    let asked = lock(&shared.inner).closing.clone();
    match asked {
        Some((code, reason)) => shared.end(Some(code), reason),
        None => shared.end(code, reason),
    }
}

/// An open WebSocket. Closed when the app drops its last reference.
#[derive(uniffi::Object)]
pub struct FondationSocket {
    shared: Arc<Shared>,
}

impl Drop for FondationSocket {
    fn drop(&mut self) {
        self.shared.close(1000, String::new());
    }
}

#[uniffi::export]
impl FondationSocket {
    /// Queues a text message. `InvalidState`: the socket is closed, or 1024 messages or 4 MiB
    /// already wait to be sent (nothing was queued: try later or give up).
    pub fn send_text(&self, text: String) -> Result<(), ClientError> {
        self.shared.send(SocketMessage::Text { text })
    }

    /// `send_text` for a binary message.
    pub fn send_bytes(&self, data: Vec<u8>) -> Result<(), ClientError> {
        self.shared.send(SocketMessage::Binary { data })
    }

    /// Closes: messages already queued to be sent leave first, messages not yet delivered are
    /// dropped, then `on_closed` comes with `code` (1000 when left out). Does nothing on a closed
    /// socket. A code a client may not send (not 1000 nor 3000 to 4999) is sent as 1000.
    #[uniffi::method(default(code = None))]
    pub fn close(&self, code: Option<u16>) {
        let code = code
            .filter(|c| *c == 1000 || (3000..5000).contains(c))
            .unwrap_or(1000);
        self.shared.close(code, String::new());
    }

    pub fn state(&self) -> SocketState {
        let inner = lock(&self.shared.inner);
        if inner.ended.is_some() {
            SocketState::Closed
        } else if inner.closing.is_some() {
            SocketState::Closing
        } else {
            SocketState::Open
        }
    }

    /// Binary messages dropped by `SlowRule::DropOldestBinary` so far.
    pub fn dropped(&self) -> u64 {
        lock(&self.shared.inner).dropped
    }
}

#[uniffi::export]
impl FondationClient {
    /// Opens a WebSocket of the attached daemon at `path` (rules of `request`) and returns once it
    /// is open. Errors are those of `request`. The socket belongs to the daemon attached now: it
    /// closes when the client attaches to another one, signs out of its account, or is dropped.
    /// It is not reopened after a lost link.
    pub async fn open_socket(
        &self,
        path: String,
        query: Vec<QueryItem>,
        options: SocketOptions,
        observer: Arc<dyn SocketObserver>,
    ) -> Result<Arc<FondationSocket>, ClientError> {
        let url = build_url("http://daemon", &path, &query)?;
        let target = match url.query() {
            Some(q) => format!("{}?{q}", url.path()),
            None => url.path().to_string(),
        };
        let transport = self.attached()?;
        let t = Arc::clone(&transport);
        let ws = self
            .authed_on(&transport, async move {
                t.open_ws(&target, Some(MAX_MESSAGE)).await
            })
            .await?;
        let shared = Shared::new(&options);
        let worker = Arc::clone(&shared);
        std::thread::Builder::new()
            .name("fondation-socket".into())
            .spawn(move || worker.deliver(observer.as_ref()))
            .map_err(|e| ClientError::network(&format!("socket thread: {}", e.kind())))?;
        let (sink, stream) = ws.split();
        // Only the token is kept, not the transport: a socket never keeps a tunnel alive.
        let task = run(
            EndOnDrop(Arc::clone(&shared)),
            stream,
            sink,
            transport.gone(),
        );
        match self.runtime.as_ref() {
            Some(rt) => drop(rt.spawn(task)),
            None => drop(task),
        }
        Ok(Arc::new(FondationSocket { shared }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn text(s: &str) -> SocketMessage {
        SocketMessage::Text { text: s.into() }
    }
    fn binary(n: u8) -> SocketMessage {
        SocketMessage::Binary { data: vec![n] }
    }
    fn shared(rule: SlowRule, max: u32) -> Arc<Shared> {
        Shared::new(&SocketOptions {
            slow_rule: Some(rule),
            max_queued: Some(max),
        })
    }
    fn waiting(s: &Shared) -> Vec<SocketMessage> {
        lock(&s.inner).incoming.items.iter().cloned().collect()
    }

    #[test]
    fn wait_gives_the_message_back_and_loses_nothing() {
        let s = shared(SlowRule::Wait, 2);
        assert!(s.offer(binary(1)).is_none());
        assert!(s.offer(text("a")).is_none());
        assert_eq!(s.offer(binary(2)), Some(binary(2)));
        assert_eq!(waiting(&s), [binary(1), text("a")]);
        assert_eq!(lock(&s.inner).dropped, 0);
    }

    #[test]
    fn drop_oldest_binary_never_drops_a_text() {
        let s = shared(SlowRule::DropOldestBinary, 3);
        for m in [text("a"), binary(1), binary(2), binary(3)] {
            assert!(s.offer(m).is_none());
        }
        assert_eq!(waiting(&s), [text("a"), binary(2), binary(3)]);
        assert!(s.offer(text("b")).is_none());
        assert!(s.offer(text("c")).is_none());
        assert_eq!(waiting(&s), [text("a"), text("b"), text("c")]);
        // Only texts wait: a new picture goes, a new text waits.
        assert!(s.offer(binary(4)).is_none());
        assert_eq!(s.offer(text("d")), Some(text("d")));
        assert_eq!(lock(&s.inner).dropped, 4);
    }

    #[test]
    fn the_send_queue_is_bounded_and_ends_with_the_socket() {
        let s = shared(SlowRule::Wait, 1);
        for _ in 0..SEND_QUEUED {
            s.send(text("x")).unwrap();
        }
        assert!(matches!(
            s.send(text("x")),
            Err(ClientError::InvalidState { .. })
        ));
        let s = shared(SlowRule::Wait, 1);
        s.close(1000, String::new());
        assert!(s.send(text("x")).is_err());
        assert!(s.offer(text("late")).is_none());
        assert!(waiting(&s).is_empty(), "nothing is delivered after close");
    }

    /// The silence limit runs only while the core reads.
    #[tokio::test(start_paused = true)]
    async fn a_silent_daemon_is_lost_and_a_slow_app_is_not_silence() {
        let s = shared(SlowRule::Wait, 1);
        let two = futures_util::stream::iter([Ok(Message::text("1")), Ok(Message::text("2"))])
            .chain(futures_util::stream::pending());
        let started = Instant::now();
        let reading = read_loop(&s, Box::pin(two));
        tokio::pin!(reading);
        // The app takes the first message after ten minutes.
        tokio::select! {
            _ = &mut reading => panic!("ended while the app was slow"),
            _ = tokio::time::sleep(Duration::from_secs(600)) => {}
        }
        lock(&s.inner).incoming.pop();
        s.room.notify_one();
        assert_eq!(reading.await.0, None);
        assert_eq!(waiting(&s), [text("2")]);
        assert!(started.elapsed() >= Duration::from_secs(600) + SILENCE_LIMIT);
    }
}
