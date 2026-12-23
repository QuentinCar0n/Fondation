//! Bounded queue between the core and the app's `ClientObserver`.
//!
//! Producers (the stream loop, error paths) never wait: `push` takes a lock for a few
//! instructions. A dedicated thread delivers, so a slow callback only delays later events, and
//! a panic in the callback is caught and does not end delivery.
//!
//! Only `TimelineDelta` and `ShellChanged` may be dropped: the app re-reads the timeline or the
//! shell when it gets one, so a lost one costs nothing. `ApprovalRequested`, `NoticePosted` and
//! `ConnectionStateChanged` are never dropped. When the queue is full, a `ShellChanged` merges
//! with the one already waiting (a `TimelineDelta` always merges with the one of its thread),
//! otherwise the oldest droppable event goes. When nothing droppable waits, a droppable
//! newcomer is shed, consecutive states coalesce (the latest wins), and any other event is
//! queued anyway: the queue can then exceed its capacity, by the number of such events
//! that arrive while the observer is stuck (a stuck observer is the app's bug; losing an
//! approval or a notice would be worse than a few more entries).
//!
//! A `StreamEvent` is not dropped alone either: a hole in the middle would go unseen. When an
//! observer is so slow that `RAW_EVENTS` of them (or `RAW_BYTES`) wait, all of them go and one
//! `StreamResynced` takes their place, which tells the app to read its lists again, as it does
//! when the daemon itself had to skip events. They do not count toward the capacity.
//!
//! Dropping is logged by the delivery thread, never by `push`: producers call it while they
//! hold client locks, and the foreign `Logger` must not run under them.

use std::collections::VecDeque;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex};

use crate::client::ClientEvent;
use crate::platform::ClientObserver;

pub(crate) const CAPACITY: usize = 1024;
/// `StreamEvent`s that may wait for the observer.
const RAW_EVENTS: usize = 4096;
const RAW_BYTES: usize = 16 << 20;

struct Inner {
    events: VecDeque<ClientEvent>,
    /// `StreamEvent`s waiting, and the bytes of their payloads.
    raw: usize,
    raw_bytes: usize,
    closed: bool,
}

pub(crate) struct ObserverQueue {
    inner: Mutex<Inner>,
    ready: Condvar,
    capacity: usize,
    /// Events dropped since the delivery thread last said so.
    dropped: AtomicUsize,
}

/// Events that may be lost: the app reads current state when it gets one.
fn is_droppable(e: &ClientEvent) -> bool {
    matches!(
        e,
        ClientEvent::TimelineDelta { .. } | ClientEvent::ShellChanged
    )
}

/// Size of the payload of a `StreamEvent`.
fn raw_size(e: &ClientEvent) -> Option<usize> {
    match e {
        ClientEvent::StreamEvent { payload_json, .. } => Some(payload_json.len()),
        _ => None,
    }
}

fn is_state(e: &ClientEvent) -> bool {
    matches!(e, ClientEvent::ConnectionStateChanged { .. })
}

impl ObserverQueue {
    /// Starts the delivery thread. It ends when the queue is closed.
    pub fn spawn(observer: Arc<dyn ClientObserver>) -> Arc<Self> {
        Self::spawn_with_capacity(observer, CAPACITY)
    }

    pub fn spawn_with_capacity(observer: Arc<dyn ClientObserver>, capacity: usize) -> Arc<Self> {
        let q = Arc::new(Self {
            inner: Mutex::new(Inner {
                events: VecDeque::new(),
                raw: 0,
                raw_bytes: 0,
                closed: false,
            }),
            ready: Condvar::new(),
            capacity,
            dropped: AtomicUsize::new(0),
        });
        let worker = Arc::clone(&q);
        let spawned = std::thread::Builder::new()
            .name("fondation-observer".into())
            .spawn(move || worker.deliver(observer.as_ref()));
        if let Err(e) = spawned {
            tracing::error!("observer thread: {e}");
        }
        q
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, Inner> {
        self.inner.lock().unwrap_or_else(|p| p.into_inner())
    }

    pub fn push(&self, event: ClientEvent) {
        let mut inner = self.lock();
        if inner.closed {
            return;
        }
        // One pending `TimelineDelta` per thread is enough: the app reads the timeline when it
        // is delivered, and sees everything applied so far.
        if matches!(event, ClientEvent::TimelineDelta { .. }) && inner.events.contains(&event) {
            return;
        }
        if event == ClientEvent::StreamResynced && inner.events.back() == Some(&event) {
            return;
        }
        if let Some(size) = raw_size(&event) {
            if inner.raw >= RAW_EVENTS || inner.raw_bytes + size > RAW_BYTES && inner.raw > 0 {
                self.dropped.fetch_add(inner.raw, Ordering::Relaxed);
                inner.events.retain(|e| raw_size(e).is_none());
                (inner.raw, inner.raw_bytes) = (0, 0);
                inner.events.push_back(ClientEvent::StreamResynced);
            }
            inner.raw += 1;
            inner.raw_bytes += size;
        } else if inner.events.len() - inner.raw >= self.capacity {
            if event == ClientEvent::ShellChanged
                && inner.events.contains(&ClientEvent::ShellChanged)
            {
                return; // merged with the pending one
            }
            match inner.events.iter().position(is_droppable) {
                Some(i) => {
                    inner.events.remove(i);
                    self.dropped.fetch_add(1, Ordering::Relaxed);
                }
                // Nothing droppable waits. A droppable newcomer is shed.
                None if is_droppable(&event) => {
                    self.dropped.fetch_add(1, Ordering::Relaxed);
                    return;
                }
                // A state replaces the state waiting last (the latest wins).
                None if is_state(&event) && inner.events.back().is_some_and(is_state) => {
                    inner.events.pop_back();
                }
                // Approvals, notices and states that cannot coalesce: kept, over capacity.
                None => {}
            }
        }
        inner.events.push_back(event);
        self.ready.notify_one();
    }

    pub fn close(&self) {
        self.lock().closed = true;
        self.ready.notify_all();
    }

    fn deliver(&self, observer: &dyn ClientObserver) {
        loop {
            let event = {
                let mut inner = self.lock();
                loop {
                    if inner.closed {
                        return;
                    }
                    if let Some(e) = inner.events.pop_front() {
                        if let Some(size) = raw_size(&e) {
                            inner.raw -= 1;
                            inner.raw_bytes -= size;
                        }
                        break e;
                    }
                    inner = self.ready.wait(inner).unwrap_or_else(|p| p.into_inner());
                }
            };
            let dropped = self.dropped.swap(0, Ordering::Relaxed);
            if dropped > 0 {
                tracing::warn!(dropped, "observer queue full: dropped events");
            }
            if catch_unwind(AssertUnwindSafe(|| observer.on_event(event))).is_err() {
                tracing::error!("observer callback panicked");
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::client::ConnectionState;
    use std::sync::mpsc;
    use std::time::Duration;

    /// Blocks inside `on_event` until released, to let the queue fill up.
    struct Gate {
        seen: Mutex<Vec<ClientEvent>>,
        open: Mutex<bool>,
        cv: Condvar,
        panic_first: bool,
        started: mpsc::SyncSender<()>,
    }
    impl ClientObserver for Gate {
        fn on_event(&self, e: ClientEvent) {
            let _ = self.started.try_send(());
            let mut open = self.open.lock().unwrap();
            while !*open {
                open = self.cv.wait(open).unwrap();
            }
            drop(open);
            let first = {
                let mut s = self.seen.lock().unwrap();
                s.push(e);
                s.len() == 1
            };
            if self.panic_first && first {
                panic!("on purpose");
            }
        }
    }

    fn gate(panic_first: bool) -> (Arc<Gate>, mpsc::Receiver<()>) {
        let (tx, rx) = mpsc::sync_channel(1);
        let g = Arc::new(Gate {
            seen: Mutex::new(vec![]),
            open: Mutex::new(false),
            cv: Condvar::new(),
            panic_first,
            started: tx,
        });
        (g, rx)
    }
    fn release(g: &Gate) {
        *g.open.lock().unwrap() = true;
        g.cv.notify_all();
    }
    fn wait_len(g: &Gate, n: usize) -> Vec<ClientEvent> {
        for _ in 0..200 {
            let s = g.seen.lock().unwrap().clone();
            if s.len() >= n {
                return s;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        panic!("not delivered: {:?}", g.seen.lock().unwrap());
    }
    fn notice(n: usize) -> ClientEvent {
        ClientEvent::NoticePosted {
            message: n.to_string(),
        }
    }
    fn st(s: ConnectionState) -> ClientEvent {
        ClientEvent::ConnectionStateChanged { state: s }
    }

    #[test]
    fn full_queue_merges_shell_changed_and_keeps_states_and_notices() {
        let (g, started) = gate(false);
        let q = ObserverQueue::spawn_with_capacity(g.clone(), 4);
        q.push(notice(0)); // taken by the worker, which then blocks
        started.recv_timeout(Duration::from_secs(5)).unwrap();
        q.push(ClientEvent::ShellChanged);
        q.push(st(ConnectionState::Connecting));
        q.push(notice(1));
        q.push(notice(2)); // full now
        q.push(ClientEvent::ShellChanged); // merged
        q.push(st(ConnectionState::Online)); // drops the oldest droppable: ShellChanged
        q.push(notice(3)); // nothing droppable waits: kept, over capacity
        release(&g);
        let got = wait_len(&g, 6);
        assert_eq!(
            got,
            vec![
                notice(0),
                st(ConnectionState::Connecting),
                notice(1),
                notice(2),
                st(ConnectionState::Online),
                notice(3)
            ]
        );
        q.close();
    }

    #[test]
    fn timeline_deltas_merge_per_thread_even_when_not_full() {
        let (g, started) = gate(false);
        let q = ObserverQueue::spawn_with_capacity(g.clone(), 8);
        q.push(notice(0)); // taken by the worker, which then blocks
        started.recv_timeout(Duration::from_secs(5)).unwrap();
        let delta = |t: &str| ClientEvent::TimelineDelta {
            thread_id: t.into(),
        };
        for _ in 0..100 {
            q.push(delta("a"));
        }
        q.push(delta("b"));
        q.push(delta("a"));
        release(&g);
        let got = wait_len(&g, 3);
        assert_eq!(got, vec![notice(0), delta("a"), delta("b")]);
        q.close();
    }

    #[test]
    fn panicking_callback_does_not_stop_delivery() {
        let (g, _started) = gate(true);
        let q = ObserverQueue::spawn(g.clone());
        q.push(notice(0));
        q.push(notice(1));
        release(&g);
        assert_eq!(wait_len(&g, 2), vec![notice(0), notice(1)]);
        q.close();
    }

    #[test]
    fn states_coalesce_when_only_states_fill_the_queue() {
        let (g, started) = gate(false);
        let q = ObserverQueue::spawn_with_capacity(g.clone(), 2);
        q.push(notice(0));
        started.recv_timeout(Duration::from_secs(5)).unwrap();
        q.push(st(ConnectionState::Connecting));
        q.push(st(ConnectionState::Offline));
        q.push(ClientEvent::ShellChanged); // shed: nothing droppable waits
        q.push(st(ConnectionState::Online)); // replaces Offline: not over capacity
        release(&g);
        let got = wait_len(&g, 3);
        assert_eq!(
            got,
            vec![
                notice(0),
                st(ConnectionState::Connecting),
                st(ConnectionState::Online)
            ]
        );
        q.close();
    }

    #[test]
    fn approvals_and_notices_are_never_dropped_for_droppable_events() {
        let (g, started) = gate(false);
        let q = ObserverQueue::spawn_with_capacity(g.clone(), 2);
        q.push(notice(0));
        started.recv_timeout(Duration::from_secs(5)).unwrap();
        let delta = |t: &str| ClientEvent::TimelineDelta {
            thread_id: t.into(),
        };
        let approval = |r: &str| ClientEvent::ApprovalRequested {
            thread_id: "t".into(),
            request_id: r.into(),
        };
        q.push(delta("a"));
        q.push(delta("b")); // full
        q.push(approval("r1")); // drops delta a
        q.push(delta("c")); // drops delta b
        q.push(approval("r2")); // drops delta c
        q.push(delta("d")); // nothing droppable waits: shed
        q.push(approval("r3")); // kept, over capacity
        q.push(notice(1)); // kept, over capacity
        release(&g);
        let got = wait_len(&g, 5);
        assert_eq!(
            got,
            vec![
                notice(0),
                approval("r1"),
                approval("r2"),
                approval("r3"),
                notice(1)
            ]
        );
        q.close();
    }

    #[test]
    fn a_slow_observer_gets_one_resync_instead_of_a_hole() {
        let (g, started) = gate(false);
        let q = ObserverQueue::spawn_with_capacity(g.clone(), 2);
        q.push(notice(0));
        started.recv_timeout(Duration::from_secs(5)).unwrap();
        let raw = |n: usize| ClientEvent::StreamEvent {
            name: "x".into(),
            thread_id: None,
            payload_json: n.to_string(),
        };
        q.push(raw(0));
        q.push(notice(1));
        for n in 1..=RAW_EVENTS {
            q.push(raw(n)); // the last one finds the queue full
        }
        q.push(raw(RAW_EVENTS + 1));
        release(&g);
        assert_eq!(
            wait_len(&g, 5),
            vec![
                notice(0),
                notice(1),
                ClientEvent::StreamResynced,
                raw(RAW_EVENTS),
                raw(RAW_EVENTS + 1),
            ]
        );
        q.close();
    }

    #[test]
    fn drops_are_counted_for_the_delivery_thread_to_log() {
        // `push` runs under client locks: dropping is logged by the delivery thread.
        let (g, started) = gate(false);
        let q = ObserverQueue::spawn_with_capacity(g.clone(), 1);
        q.push(notice(0));
        started.recv_timeout(Duration::from_secs(5)).unwrap();
        q.push(ClientEvent::ShellChanged);
        q.push(ClientEvent::TimelineDelta {
            thread_id: "t".into(),
        }); // drops ShellChanged
        assert_eq!(q.dropped.load(Ordering::Relaxed), 1);
        q.close();
        release(&g);
    }
}
