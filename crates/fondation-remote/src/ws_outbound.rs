//! Bounded outbound queue of one `/ws` or `/ws-json` client.
//!
//! Every connected client gets every pushed frame. A client that stops reading (phone in the
//! background, Mac in App Nap, dead link) used to grow an unbounded channel for as long as the
//! daemon had something to say. The queue is now bounded in frames and in encoded bytes, and a
//! producer never waits on it.
//!
//! When the queue is full:
//! - a *live* frame (terminal grid diff, command output chunk) replaces the oldest queued live
//!   frame. Those streams have no replay on reconnect (the client asks for a terminal snapshot or
//!   a command's output over HTTP when it shows them), so the newest frames are the ones worth
//!   keeping and cutting the client would recover nothing;
//! - a *reliable* frame (event, shell snapshot, response) first sheds queued live frames. If the
//!   queue is still full the client is cut: the socket is closed with a reason, and the client
//!   reconnects and reloads from a fresh shell snapshot, so no event is silently missing.

use std::collections::VecDeque;
use std::sync::Arc;
use std::time::Duration;

use axum::extract::ws::{CloseFrame, Message};
use fondation_protocol::{FramePayload, WireFrame};
use futures_util::{Stream, StreamExt};
use parking_lot::Mutex;
use tokio::sync::Notify;
use tokio::time::Instant;

/// Frames queued for one client. A client that keeps up holds a handful; 4096 is several
/// seconds of the busiest build before anything is shed or cut.
pub(crate) const WS_OUT_MAX_FRAMES: usize = 4096;
/// Encoded bytes queued for one client (a frame is always accepted into an empty queue).
pub(crate) const WS_OUT_MAX_BYTES: usize = 16 * 1024 * 1024;
/// The daemon pings each client this often.
pub(crate) const WS_PING_EVERY: Duration = Duration::from_secs(25);
/// A client that sent nothing (not even a pong) for this long is gone.
pub(crate) const WS_IDLE_TIMEOUT: Duration = Duration::from_secs(90);
/// How long the close frame may take to leave before the socket is dropped.
pub(crate) const WS_CLOSE_GRACE: Duration = Duration::from_secs(2);

/// Why the daemon closes a client: WebSocket close code and reason.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Cut {
    pub code: u16,
    pub reason: &'static str,
}

/// 1013 Try Again Later: the client reconnects and resyncs.
pub(crate) const CUT_OVERFLOW: Cut = Cut {
    code: 1013,
    reason: "outbound queue overflow: client too slow, reconnect to resync",
};
/// 1011: events were skipped and the resync shell could not be built. The client reconnects
/// and reloads, instead of silently missing them (audit C2).
pub(crate) const CUT_RESYNC: Cut = Cut {
    code: 1011,
    reason: "missed events and could not resync: reconnect to reload",
};
/// 1008 Policy Violation: the paired client was revoked on the Mac. Its reconnect gets 401.
pub(crate) const CUT_REVOKED: Cut = Cut {
    code: 1008,
    reason: "this device was removed from the Mac: pair it again",
};
/// 1001 Going Away.
pub(crate) const CUT_IDLE: Cut = Cut {
    code: 1001,
    reason: "idle timeout: no frame or pong from the client",
};

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Push {
    Queued,
    /// Accepted (or, for a live frame with no room at all, dropped) after shedding this many
    /// live frames.
    Shed(usize),
    /// The queue was full of reliable frames: the client is cut.
    Overflow,
    /// The client is already gone.
    Closed,
}

struct Slot<T> {
    seq: u64,
    cost: usize,
    item: T,
}

struct State<T> {
    reliable: VecDeque<Slot<T>>,
    live: VecDeque<Slot<T>>,
    bytes: usize,
    next_seq: u64,
    closed: bool,
    cut: Option<Cut>,
}

impl<T> State<T> {
    fn len(&self) -> usize {
        self.reliable.len() + self.live.len()
    }

    fn shed_oldest_live(&mut self) -> bool {
        match self.live.pop_front() {
            Some(slot) => {
                self.bytes -= slot.cost;
                true
            }
            None => false,
        }
    }

    fn shut(&mut self, cut: Option<Cut>) {
        if !self.closed {
            self.closed = true;
            self.cut = cut;
        }
        self.reliable.clear();
        self.live.clear();
        self.bytes = 0;
    }
}

/// Single-consumer queue with two classes of items, in arrival order across both.
pub(crate) struct OutQueue<T> {
    state: Mutex<State<T>>,
    max_frames: usize,
    max_bytes: usize,
    /// Wakes the writer: an item is ready, or the queue was closed.
    ready: Notify,
    /// Wakes the reader loop: the queue was closed.
    shut: Notify,
}

impl<T> OutQueue<T> {
    pub(crate) fn new(max_frames: usize, max_bytes: usize) -> Self {
        Self {
            state: Mutex::new(State {
                reliable: VecDeque::new(),
                live: VecDeque::new(),
                bytes: 0,
                next_seq: 0,
                closed: false,
                cut: None,
            }),
            max_frames,
            max_bytes,
            ready: Notify::new(),
            shut: Notify::new(),
        }
    }

    /// Queues `item` without ever waiting. `cost` is its size in bytes.
    pub(crate) fn push(&self, item: T, cost: usize, live: bool) -> Push {
        let outcome = {
            let mut st = self.state.lock();
            if st.closed {
                return Push::Closed;
            }
            let mut shed = 0;
            // An empty queue takes any frame, however large: a bound in bytes must not make a
            // big shell snapshot undeliverable.
            while st.len() > 0 && (st.len() >= self.max_frames || st.bytes + cost > self.max_bytes)
            {
                if !st.shed_oldest_live() {
                    break;
                }
                shed += 1;
            }
            let full =
                st.len() > 0 && (st.len() >= self.max_frames || st.bytes + cost > self.max_bytes);
            if full && live {
                // Only reliable frames are queued: this live frame is the one to lose.
                return Push::Shed(shed + 1);
            }
            if full {
                st.shut(Some(CUT_OVERFLOW));
                Push::Overflow
            } else {
                let seq = st.next_seq;
                st.next_seq += 1;
                st.bytes += cost;
                let slot = Slot { seq, cost, item };
                if live {
                    st.live.push_back(slot);
                } else {
                    st.reliable.push_back(slot);
                }
                if shed > 0 {
                    Push::Shed(shed)
                } else {
                    Push::Queued
                }
            }
        };
        self.ready.notify_one();
        if outcome == Push::Overflow {
            self.shut.notify_one();
        }
        outcome
    }

    fn try_pop(&self) -> Result<Option<T>, ()> {
        let mut st = self.state.lock();
        if st.closed {
            return Err(());
        }
        let from_live = match (st.reliable.front(), st.live.front()) {
            (Some(r), Some(l)) => l.seq < r.seq,
            (None, Some(_)) => true,
            (Some(_), None) => false,
            (None, None) => return Ok(None),
        };
        let slot = if from_live {
            st.live.pop_front()
        } else {
            st.reliable.pop_front()
        };
        Ok(slot.map(|s| {
            st.bytes -= s.cost;
            s.item
        }))
    }

    /// Next item in arrival order; `None` once the queue is closed. Safe to drop mid-wait: an
    /// item leaves the queue only when it is returned.
    pub(crate) async fn pop(&self) -> Option<T> {
        loop {
            match self.try_pop() {
                Ok(Some(item)) => return Some(item),
                Ok(None) => self.ready.notified().await,
                Err(()) => return None,
            }
        }
    }

    /// Closes the queue and drops what it holds. The first call decides the reason.
    pub(crate) fn close(&self, cut: Option<Cut>) {
        self.state.lock().shut(cut);
        self.ready.notify_one();
        self.shut.notify_one();
    }

    pub(crate) fn is_closed(&self) -> bool {
        self.state.lock().closed
    }

    /// Why the client is being cut, if the daemon decided to (`None` for a normal end).
    pub(crate) fn cut(&self) -> Option<Cut> {
        self.state.lock().cut
    }

    /// Resolves once the queue is closed.
    pub(crate) async fn closed(&self) {
        while !self.is_closed() {
            self.shut.notified().await;
        }
    }

    #[cfg(test)]
    fn queued(&self) -> (usize, usize) {
        let st = self.state.lock();
        (st.len(), st.bytes)
    }
}

/// Sending side of one client's stream: encodes a frame for the socket and queues it.
#[derive(Clone)]
pub(crate) struct WsOut {
    queue: Arc<OutQueue<Message>>,
    json_mode: bool,
}

/// The client is gone or was just cut: stop producing for it.
#[derive(Debug)]
pub(crate) struct WsGone;

impl WsOut {
    pub(crate) fn new(json_mode: bool) -> Self {
        let queue = Arc::new(OutQueue::new(WS_OUT_MAX_FRAMES, WS_OUT_MAX_BYTES));
        // A paired client's socket (`local_guard::keep_auth`) closes when the client is revoked.
        if let Some(client) = crate::local_guard::current_client() {
            let q = Arc::clone(&queue);
            tokio::spawn(async move {
                tokio::select! {
                    _ = client.revoked.cancelled() => q.close(Some(CUT_REVOKED)),
                    _ = q.closed() => {}
                }
            });
        }
        Self { queue, json_mode }
    }

    pub(crate) fn queue(&self) -> &OutQueue<Message> {
        &self.queue
    }

    /// Never waits. A frame that cannot be encoded is skipped, as before.
    pub(crate) fn send(&self, frame: WireFrame) -> Result<(), WsGone> {
        // Pushed streams without replay; a reply to a request is always reliable.
        let live = frame.request_id.is_none()
            && matches!(
                frame.payload,
                FramePayload::TerminalGridDiff { .. } | FramePayload::CommandOutputChunk { .. }
            );
        let (msg, cost) = if self.json_mode {
            match serde_json::to_string(&frame) {
                Ok(txt) => {
                    let cost = txt.len();
                    (Message::Text(txt.into()), cost)
                }
                Err(_) => return Ok(()),
            }
        } else {
            match frame.encode() {
                Ok(bytes) => {
                    let cost = bytes.len();
                    (Message::Binary(bytes.into()), cost)
                }
                Err(_) => return Ok(()),
            }
        };
        match self.queue.push(msg, cost, live) {
            Push::Queued | Push::Shed(_) => Ok(()),
            Push::Overflow => {
                tracing::warn!(
                    max_frames = WS_OUT_MAX_FRAMES,
                    max_bytes = WS_OUT_MAX_BYTES,
                    "ws_client_overflow"
                );
                Err(WsGone)
            }
            Push::Closed => Err(WsGone),
        }
    }
}

/// The close frame that tells a cut client why.
pub(crate) fn close_message(cut: Cut) -> Message {
    Message::Close(Some(CloseFrame {
        code: cut.code,
        reason: cut.reason.into(),
    }))
}

/// Next message from the client. `None` when the socket ended, the queue was closed (overflow,
/// dead writer), or the client stayed silent for `idle` (`WS_IDLE_TIMEOUT`; it is then cut).
pub(crate) async fn next_client_message<S, E>(
    ws_rx: &mut S,
    out: &WsOut,
    last_rx: &mut Instant,
    idle: Duration,
) -> Option<Message>
where
    S: Stream<Item = Result<Message, E>> + Unpin,
{
    tokio::select! {
        biased;
        _ = out.queue().closed() => None,
        next = ws_rx.next() => {
            *last_rx = Instant::now();
            next.and_then(Result::ok)
        }
        _ = tokio::time::sleep_until(*last_rx + idle) => {
            tracing::warn!(idle_ms = idle.as_millis() as u64, "ws_client_idle");
            out.queue().close(Some(CUT_IDLE));
            None
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const LIVE: bool = true;
    const RELIABLE: bool = false;

    #[tokio::test]
    async fn items_leave_in_arrival_order_across_both_classes() {
        let q = OutQueue::new(10, 1000);
        assert_eq!(q.push("e1", 1, RELIABLE), Push::Queued);
        assert_eq!(q.push("l1", 1, LIVE), Push::Queued);
        assert_eq!(q.push("e2", 1, RELIABLE), Push::Queued);
        assert_eq!(q.push("l2", 1, LIVE), Push::Queued);
        let mut got = Vec::new();
        for _ in 0..4 {
            got.push(q.pop().await.unwrap());
        }
        assert_eq!(got, ["e1", "l1", "e2", "l2"]);
        assert_eq!(q.queued(), (0, 0));
    }

    #[test]
    fn a_full_queue_drops_the_oldest_live_frame_and_keeps_the_client() {
        let q = OutQueue::new(3, 1000);
        q.push("l1", 1, LIVE);
        q.push("l2", 1, LIVE);
        q.push("l3", 1, LIVE);
        assert_eq!(q.push("l4", 1, LIVE), Push::Shed(1));
        assert!(!q.is_closed());
        assert_eq!(q.try_pop(), Ok(Some("l2")));
        assert_eq!(q.try_pop(), Ok(Some("l3")));
        assert_eq!(q.try_pop(), Ok(Some("l4")));
    }

    #[test]
    fn a_reliable_frame_sheds_live_frames_before_cutting() {
        let q = OutQueue::new(3, 1000);
        q.push("e1", 1, RELIABLE);
        q.push("l1", 1, LIVE);
        q.push("l2", 1, LIVE);
        assert_eq!(q.push("e2", 1, RELIABLE), Push::Shed(1));
        assert_eq!(q.push("e3", 1, RELIABLE), Push::Shed(1));
        assert_eq!(q.cut(), None);
        // Nothing live is left to shed: a live frame is lost, the client stays.
        assert_eq!(q.push("l3", 1, LIVE), Push::Shed(1));
        assert!(!q.is_closed());
        // A reliable frame cannot be lost silently: the client is cut and the queue freed.
        assert_eq!(q.push("e4", 1, RELIABLE), Push::Overflow);
        assert_eq!(q.cut(), Some(CUT_OVERFLOW));
        assert_eq!(q.queued(), (0, 0));
        assert_eq!(q.push("e5", 1, RELIABLE), Push::Closed);
        assert_eq!(q.try_pop(), Err(()));
    }

    #[test]
    fn bytes_are_bounded_but_an_empty_queue_takes_any_frame() {
        let q = OutQueue::new(100, 10);
        // Larger than the whole budget, into an empty queue.
        assert_eq!(q.push("huge", 50, RELIABLE), Push::Queued);
        assert_eq!(q.push("e", 1, RELIABLE), Push::Overflow);

        let q = OutQueue::new(100, 10);
        q.push("l1", 4, LIVE);
        q.push("l2", 4, LIVE);
        assert_eq!(q.push("l3", 4, LIVE), Push::Shed(1));
        assert_eq!(q.queued(), (2, 8));
        assert_eq!(q.push("e", 9, RELIABLE), Push::Shed(2));
        assert_eq!(q.queued(), (1, 9));
    }

    #[tokio::test]
    async fn a_producer_never_waits_and_memory_stays_bounded_with_a_stalled_client() {
        let q = OutQueue::new(64, 4096);
        for i in 0..100_000u32 {
            assert!(matches!(q.push(i, 16, LIVE), Push::Queued | Push::Shed(1)));
        }
        let (frames, bytes) = q.queued();
        assert!(frames <= 64 && bytes <= 4096);
        // The newest frames are the ones kept.
        let mut last = 0;
        while let Ok(Some(v)) = q.try_pop() {
            last = v;
        }
        assert_eq!(last, 99_999);
    }

    #[tokio::test]
    async fn overflow_wakes_the_writer_and_the_reader() {
        let q = Arc::new(OutQueue::new(1, 1000));
        let writer = {
            let q = Arc::clone(&q);
            tokio::spawn(async move {
                // Stalled socket: the writer took one frame and is not coming back for more.
                let first = q.pop().await;
                q.closed().await;
                (first, q.pop().await)
            })
        };
        q.push("e1", 1, RELIABLE);
        tokio::task::yield_now().await;
        q.push("e2", 1, RELIABLE);
        assert_eq!(q.push("e3", 1, RELIABLE), Push::Overflow);
        let (first, after) = tokio::time::timeout(Duration::from_secs(5), writer)
            .await
            .expect("writer woke up")
            .unwrap();
        assert_eq!(first, Some("e1"));
        assert_eq!(after, None);
        assert_eq!(q.cut().map(|c| c.code), Some(1013));
    }

    #[tokio::test]
    async fn the_first_close_decides_the_reason() {
        let q = OutQueue::<u8>::new(4, 100);
        q.close(Some(CUT_IDLE));
        q.close(None);
        assert_eq!(q.cut(), Some(CUT_IDLE));
        assert_eq!(q.pop().await, None);
        q.closed().await;

        let q = OutQueue::<u8>::new(4, 100);
        q.close(None);
        q.close(Some(CUT_OVERFLOW));
        assert_eq!(q.cut(), None);
    }

    #[tokio::test]
    async fn ws_out_cuts_on_reliable_overflow_and_sheds_live_frames() {
        let frame = |payload| WireFrame {
            protocol_version: fondation_protocol::PROTOCOL_VERSION,
            request_id: None,
            payload,
        };
        let chunk = || {
            frame(FramePayload::CommandOutputChunk {
                command_id: "cmd".into(),
                seq: 1,
                data: vec![b'x'; 64],
            })
        };
        let out = WsOut::new(true);
        for _ in 0..(WS_OUT_MAX_FRAMES * 3) {
            assert!(out.send(chunk()).is_ok());
        }
        assert_eq!(out.queue().queued().0, WS_OUT_MAX_FRAMES);
        assert!(!out.queue().is_closed());
        // Reliable frames take the place of the live ones, then overflow cuts the client.
        for _ in 0..WS_OUT_MAX_FRAMES {
            assert!(out.send(frame(FramePayload::Pong { nonce: 1 })).is_ok());
        }
        assert!(out.send(frame(FramePayload::Pong { nonce: 1 })).is_err());
        assert_eq!(out.queue().cut(), Some(CUT_OVERFLOW));
        assert!(out.send(chunk()).is_err());
        match close_message(CUT_OVERFLOW) {
            Message::Close(Some(c)) => {
                assert_eq!(c.code, 1013);
                assert!(c.reason.as_str().contains("overflow"));
            }
            other => panic!("unexpected {other:?}"),
        }
    }

    #[tokio::test]
    async fn a_silent_client_is_cut_after_the_idle_timeout() {
        let idle = Duration::from_millis(60);
        let out = WsOut::new(true);
        let mut ws_rx = futures_util::stream::pending::<Result<Message, ()>>();
        let mut last_rx = Instant::now();
        let started = Instant::now();
        assert!(
            next_client_message(&mut ws_rx, &out, &mut last_rx, idle)
                .await
                .is_none()
        );
        assert!(started.elapsed() >= idle);
        assert_eq!(out.queue().cut(), Some(CUT_IDLE));
    }

    #[tokio::test]
    async fn a_message_from_the_client_resets_the_idle_clock() {
        let out = WsOut::new(true);
        let mut ws_rx = futures_util::stream::iter([Ok::<_, ()>(Message::Pong(Vec::new().into()))]);
        let mut last_rx = Instant::now() - Duration::from_secs(60);
        let before = last_rx;
        assert!(
            next_client_message(&mut ws_rx, &out, &mut last_rx, WS_IDLE_TIMEOUT)
                .await
                .is_some()
        );
        assert!(last_rx > before);
        // End of the stream.
        assert!(
            next_client_message(&mut ws_rx, &out, &mut last_rx, WS_IDLE_TIMEOUT)
                .await
                .is_none()
        );
        assert_eq!(out.queue().cut(), None);
    }
}
