//! Runs a [`Viewer`] on `FondationClient::open_socket`.

use std::collections::VecDeque;
use std::sync::{Arc, Mutex, Weak};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use tokio::sync::Notify;

use crate::client::{FondationClient, lock};
use crate::request::QueryItem;
use crate::socket::{FondationSocket, SocketMessage, SocketObserver, SocketOptions};

/// What happened to the view's socket.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Input {
    Opened,
    Text(String),
    Binary(Vec<u8>),
    /// The socket did not open (no code, `opened` false), or closed.
    Closed {
        code: Option<u16>,
        reason: String,
    },
    /// The time of `Viewer::deadline` has come.
    Tick,
}

/// What the view wants done, in order.
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum Effect<Out> {
    /// Opens a socket. One that is still there is closed first and says nothing more.
    Open {
        path: String,
        query: Vec<QueryItem>,
    },
    Send(String),
    Close,
    /// For the app.
    Show(Out),
}

/// The rules of one view. Times are Unix milliseconds that never go back.
pub(crate) trait Viewer: Send + 'static {
    type Out: Send + 'static;

    fn input(&mut self, input: Input, now_ms: i64) -> Vec<Effect<Self::Out>>;

    /// When `Input::Tick` is due.
    fn deadline(&self) -> Option<i64>;
}

struct Inner<V: Viewer> {
    viewer: V,
    effects: VecDeque<Effect<V::Out>>,
    /// One caller at a time carries out the effects, so the app sees them in order.
    running: bool,
    /// Counts the sockets asked for: what an older one says is ignored.
    generation: u64,
    socket: Option<Arc<FondationSocket>>,
    /// Sent before the socket was open.
    unsent: Vec<String>,
}

type Show<Out> = Box<dyn Fn(Out) + Send + Sync>;

pub(crate) struct Link<V: Viewer> {
    client: Arc<FondationClient>,
    inner: Mutex<Inner<V>>,
    show: Show<V::Out>,
    started: Instant,
    started_unix_ms: i64,
    wake: Arc<Notify>,
}

impl<V: Viewer> Link<V> {
    pub(crate) fn new(client: Arc<FondationClient>, viewer: V, show: Show<V::Out>) -> Arc<Self> {
        let unix = SystemTime::now().duration_since(UNIX_EPOCH);
        let link = Arc::new(Link {
            client,
            inner: Mutex::new(Inner {
                viewer,
                effects: VecDeque::new(),
                running: false,
                generation: 0,
                socket: None,
                unsent: vec![],
            }),
            show,
            started: Instant::now(),
            started_unix_ms: unix.map_or(0, |d| d.as_millis() as i64),
            wake: Arc::new(Notify::new()),
        });
        let (weak, wake) = (Arc::downgrade(&link), Arc::clone(&link.wake));
        link.spawn(async move { keep_time(weak, wake).await });
        link
    }

    fn spawn(&self, work: impl Future<Output = ()> + Send + 'static) {
        if let Some(rt) = self.client.runtime.as_ref() {
            drop(rt.spawn(work));
        }
    }

    pub(crate) fn now_ms(&self) -> i64 {
        self.started_unix_ms + self.started.elapsed().as_millis() as i64
    }

    /// Changes the view's state and does what it asks. The app may call this from its observer:
    /// the effects then wait for the ones under way.
    pub(crate) fn with(self: &Arc<Self>, change: impl FnOnce(&mut V, i64) -> Vec<Effect<V::Out>>) {
        let now = self.now_ms();
        let mut inner = lock(&self.inner);
        let effects = change(&mut inner.viewer, now);
        self.carry_out(inner, effects);
    }

    pub(crate) fn read<T>(&self, look: impl FnOnce(&V) -> T) -> T {
        look(&lock(&self.inner).viewer)
    }

    fn feed(self: &Arc<Self>, generation: u64, input: Input) {
        let now = self.now_ms();
        let mut inner = lock(&self.inner);
        if inner.generation != generation {
            return;
        }
        let effects = inner.viewer.input(input, now);
        self.carry_out(inner, effects);
    }

    fn carry_out(
        self: &Arc<Self>,
        mut inner: std::sync::MutexGuard<'_, Inner<V>>,
        effects: Vec<Effect<V::Out>>,
    ) {
        inner.effects.extend(effects);
        self.wake.notify_one();
        if inner.running {
            return;
        }
        inner.running = true;
        /// The next caller takes over if the app's observer panics.
        struct Done<'a, V: Viewer>(&'a Link<V>);
        impl<V: Viewer> Drop for Done<'_, V> {
            fn drop(&mut self) {
                lock(&self.0.inner).running = false;
            }
        }
        drop(inner);
        let done = Done(self);
        loop {
            let mut inner = lock(&self.inner);
            let Some(effect) = inner.effects.pop_front() else {
                // Under the lock, so that nothing is queued between the look and the end.
                inner.running = false;
                drop(inner);
                std::mem::forget(done);
                return;
            };
            match effect {
                Effect::Show(out) => {
                    drop(inner);
                    (self.show)(out);
                }
                Effect::Send(text) => match &inner.socket {
                    // A refusal means a closed or stuck socket: its end is on the way.
                    Some(socket) => drop(socket.send_text(text)),
                    None => inner.unsent.push(text),
                },
                Effect::Close => {
                    inner.generation += 1;
                    inner.unsent.clear();
                    let old = inner.socket.take();
                    drop(inner);
                    drop(old);
                }
                Effect::Open { path, query } => {
                    inner.generation += 1;
                    inner.unsent.clear();
                    let generation = inner.generation;
                    let old = inner.socket.take();
                    drop(inner);
                    drop(old);
                    self.open(generation, path, query);
                }
            }
        }
    }

    fn open(self: &Arc<Self>, generation: u64, path: String, query: Vec<QueryItem>) {
        let (weak, client) = (Arc::downgrade(self), Arc::clone(&self.client));
        let ears = Arc::new(Ears {
            link: weak.clone(),
            generation,
        });
        self.spawn(async move {
            let opened = client
                .open_socket(path, query, SocketOptions::default(), ears)
                .await;
            let Some(link) = weak.upgrade() else { return };
            match opened {
                Ok(socket) => {
                    {
                        let mut inner = lock(&link.inner);
                        if inner.generation != generation {
                            return;
                        }
                        for text in inner.unsent.drain(..) {
                            drop(socket.send_text(text));
                        }
                        inner.socket = Some(socket);
                    }
                    link.feed(generation, Input::Opened);
                }
                Err(e) => link.feed(
                    generation,
                    Input::Closed {
                        code: None,
                        reason: e.to_string(),
                    },
                ),
            }
        });
    }
}

struct Ears<V: Viewer> {
    link: Weak<Link<V>>,
    generation: u64,
}

impl<V: Viewer> SocketObserver for Ears<V> {
    fn on_message(&self, message: SocketMessage) {
        if let Some(link) = self.link.upgrade() {
            let input = match message {
                SocketMessage::Text { text } => Input::Text(text),
                SocketMessage::Binary { data } => Input::Binary(data),
            };
            link.feed(self.generation, input);
        }
    }

    fn on_closed(&self, code: Option<u16>, reason: String) {
        if let Some(link) = self.link.upgrade() {
            link.feed(self.generation, Input::Closed { code, reason });
        }
    }
}

/// Gives the view its ticks. Ends with the link.
async fn keep_time<V: Viewer>(link: Weak<Link<V>>, wake: Arc<Notify>) {
    loop {
        let Some(l) = link.upgrade() else { return };
        let wait = l.read(V::deadline).map(|at| at - l.now_ms());
        match wait {
            Some(ms) if ms <= 0 => {
                l.with(|v, now| v.input(Input::Tick, now));
                // A view that leaves its deadline in the past must not spin.
                if l.read(V::deadline).is_some_and(|at| at <= l.now_ms()) {
                    drop(l);
                    tokio::time::sleep(Duration::from_millis(1)).await;
                }
            }
            Some(ms) => {
                drop(l);
                tokio::select! {
                    _ = wake.notified() => {}
                    _ = tokio::time::sleep(Duration::from_millis(ms as u64)) => {}
                }
            }
            None => {
                drop(l);
                wake.notified().await;
            }
        }
    }
}

impl<V: Viewer> Drop for Link<V> {
    fn drop(&mut self) {
        // The timer task looks once more, finds nothing and ends.
        self.wake.notify_one();
    }
}
