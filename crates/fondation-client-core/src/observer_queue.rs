//! Bounded queue between the core and the app's `ClientObserver`.
//!
//! Producers (the stream loop, error paths) never wait: `push` takes a lock for a few
//! instructions. A dedicated thread delivers, so a slow callback only delays later events, and
//! a panic in the callback is caught and does not end delivery. When the queue is full, a
//! `ShellChanged` merges with the one already waiting (a `TimelineDelta` always merges with the
//! one of its thread), otherwise the oldest event that is not a
//! `ConnectionStateChanged` is dropped while there is room; when only states fill the queue,
//! consecutive states coalesce (the latest wins), so the queue never exceeds its capacity.

use std::collections::VecDeque;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::{Arc, Condvar, Mutex};

use crate::client::ClientEvent;
use crate::platform::ClientObserver;

pub(crate) const CAPACITY: usize = 1024;

struct Inner {
    events: VecDeque<ClientEvent>,
    closed: bool,
}

pub(crate) struct ObserverQueue {
    inner: Mutex<Inner>,
    ready: Condvar,
    capacity: usize,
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
                closed: false,
            }),
            ready: Condvar::new(),
            capacity,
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
        if inner.events.len() >= self.capacity {
            if event == ClientEvent::ShellChanged
                && inner.events.contains(&ClientEvent::ShellChanged)
            {
                return; // merged with the pending one
            }
            match inner.events.iter().position(|e| !is_state(e)) {
                Some(i) => {
                    inner.events.remove(i);
                    tracing::warn!("observer queue full: dropped the oldest event");
                }
                // Only state changes are waiting: a new one replaces the newest (consecutive
                // states coalesce, the latest wins), anything else is shed.
                None if !is_state(&event) => return,
                None => {
                    inner.events.pop_back();
                }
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
                        break e;
                    }
                    inner = self.ready.wait(inner).unwrap_or_else(|p| p.into_inner());
                }
            };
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
    fn full_queue_merges_shell_changed_and_keeps_states() {
        let (g, started) = gate(false);
        let q = ObserverQueue::spawn_with_capacity(g.clone(), 4);
        q.push(notice(0)); // taken by the worker, which then blocks
        started.recv_timeout(Duration::from_secs(5)).unwrap();
        q.push(ClientEvent::ShellChanged);
        q.push(st(ConnectionState::Connecting));
        q.push(notice(1));
        q.push(notice(2)); // full now
        q.push(ClientEvent::ShellChanged); // merged
        q.push(st(ConnectionState::Online)); // drops the oldest non-state: ShellChanged
        q.push(notice(3)); // drops notice 1
        release(&g);
        let got = wait_len(&g, 5);
        assert_eq!(
            got,
            vec![
                notice(0),
                st(ConnectionState::Connecting),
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
        q.push(notice(1)); // shed: only states wait
        q.push(st(ConnectionState::Online)); // replaces Offline: never over capacity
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
}
