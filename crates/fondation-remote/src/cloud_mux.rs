//! Resumable stream multiplexer of Fondation Connect ("mux v2").
//!
//! In v1 every TCP stream lived inside one relay channel: any blip of the path (Wi-Fi to LTE,
//! a relay redeploy, a suspended phone, a lost packet burst that kills the socket) closed every
//! in-flight HTTP request, the event WebSocket, the terminal and the browser preview at once.
//!
//! v2 puts a *session* above the channel. Every reliable frame (OPEN, DATA, CLOSE, CONTROL)
//! gets an implicit sequence number and stays buffered until the peer acknowledges it. When
//! the channel dies, the session only detaches. A new Noise channel from the same device can
//! resume it: each side says how many frames it received, the other one drops what was
//! acknowledged and sends the rest again, in order. No frame is lost or duplicated, and the
//! streams above never notice the drop. The same session can move between the relay and the
//! LAN direct path.
//!
//! ACK frames are not sequenced: they carry the receiver's cumulative count (u64, big-endian).

use std::collections::{HashMap, VecDeque};
use std::sync::{Arc, Weak};
use std::time::{Duration, Instant};

use parking_lot::Mutex;
use tokio::sync::{Notify, mpsc};
use tokio_tungstenite::tungstenite::Message;

pub const FRAME_OPEN: u8 = 1;
pub const FRAME_DATA: u8 = 2;
pub const FRAME_CLOSE: u8 = 3;
pub const FRAME_CONTROL: u8 = 4;
pub const FRAME_ACK: u8 = 5;
/// Highest mux version this daemon speaks.
pub const MUX_VERSION: u64 = 2;
/// Unacknowledged bytes one session may hold before its stream readers wait (backpressure).
pub const MAX_UNACKED_BYTES: usize = 8 << 20;
/// A detached session waits this long for its device to come back.
pub const RESUME_GRACE: Duration = Duration::from_secs(120);
/// An ACK leaves after this many received frames, or `ACK_DELAY` after the first one.
const ACK_EVERY: u32 = 32;
const ACK_DELAY: Duration = Duration::from_millis(150);

/// Where sealed frames of a link go (relay socket writer, or a direct-path writer).
pub type Out = mpsc::UnboundedSender<Message>;

/// One live Noise channel carrying the session.
pub struct Link {
    /// Bytes written before each ciphertext (the 16-byte relay channel id).
    pub prefix: Vec<u8>,
    pub transport: snow::TransportState,
    pub out: Out,
}

struct Attached {
    epoch: u64,
    link: Link,
}

struct Inner {
    link: Option<Attached>,
    next_epoch: u64,
    /// Reliable frames sent so far (sequence of the last one).
    tx_seq: u64,
    /// Reliable frames received so far.
    rx_count: u64,
    unacked: VecDeque<(u64, Vec<u8>)>,
    unacked_bytes: usize,
    since_ack: u32,
    first_unacked_rx: Option<Instant>,
    detached_at: Option<Instant>,
    closed: bool,
}

/// Counters for diagnostics (`/api/cloud/status`) and the tests.
#[derive(Debug, Default, Clone, Copy, serde::Serialize)]
pub struct MuxStats {
    pub links: u64,
    pub resumes: u64,
    pub retransmitted_frames: u64,
    pub acked_frames: u64,
}

pub struct MuxSession {
    pub id: [u8; 16],
    pub device_id: String,
    /// v2 peer: frames are sequenced, buffered and resumable. v1 peer: plain pass-through and
    /// the session ends with its channel.
    pub resumable: bool,
    inner: Mutex<Inner>,
    pub streams: Mutex<HashMap<u32, mpsc::UnboundedSender<Vec<u8>>>>,
    space: Notify,
    stats: Mutex<MuxStats>,
}

pub fn frame(kind: u8, sid: u32, payload: &[u8]) -> Vec<u8> {
    let mut v = Vec::with_capacity(5 + payload.len());
    v.push(kind);
    v.extend_from_slice(&sid.to_be_bytes());
    v.extend_from_slice(payload);
    v
}

fn seal(link: &mut Link, plain: &[u8]) -> Option<Message> {
    let mut buf = vec![0u8; plain.len() + 64];
    let n = link.transport.write_message(plain, &mut buf).ok()?;
    let mut out = Vec::with_capacity(link.prefix.len() + n);
    out.extend_from_slice(&link.prefix);
    out.extend_from_slice(&buf[..n]);
    Some(Message::Binary(out.into()))
}

impl MuxSession {
    pub fn new(device_id: &str, resumable: bool) -> Arc<Self> {
        let s = Arc::new(Self {
            id: rand::random(),
            device_id: device_id.to_string(),
            resumable,
            inner: Mutex::new(Inner {
                link: None,
                next_epoch: 1,
                tx_seq: 0,
                rx_count: 0,
                unacked: VecDeque::new(),
                unacked_bytes: 0,
                since_ack: 0,
                first_unacked_rx: None,
                detached_at: Some(Instant::now()),
                closed: false,
            }),
            streams: Mutex::new(HashMap::new()),
            space: Notify::new(),
            stats: Mutex::new(MuxStats::default()),
        });
        if resumable {
            Self::spawn_ticker(Arc::downgrade(&s));
        }
        s
    }

    /// Delayed ACKs and expiry of a detached session. Ends with the session.
    fn spawn_ticker(weak: Weak<Self>) {
        let Ok(handle) = tokio::runtime::Handle::try_current() else {
            return;
        };
        handle.spawn(async move {
            let mut t = tokio::time::interval(ACK_DELAY);
            t.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
            loop {
                t.tick().await;
                let Some(s) = weak.upgrade() else { return };
                if !s.tick(Instant::now()) {
                    s.close();
                    return;
                }
            }
        });
    }

    /// Sends a due ACK. False once the session is closed or its grace period ran out.
    pub fn tick(&self, now: Instant) -> bool {
        let mut g = self.inner.lock();
        if g.closed {
            return false;
        }
        if let Some(t) = g.detached_at
            && now.duration_since(t) > RESUME_GRACE
        {
            return false;
        }
        if g.since_ack > 0
            && g.first_unacked_rx
                .is_some_and(|t| now.duration_since(t) >= ACK_DELAY)
        {
            Self::send_ack(&mut g);
        }
        true
    }

    fn send_ack(g: &mut Inner) {
        let rx = g.rx_count;
        if let Some(a) = g.link.as_mut() {
            let plain = frame(FRAME_ACK, 0, &rx.to_be_bytes());
            if let Some(m) = seal(&mut a.link, &plain) {
                let _ = a.link.out.send(m);
            }
        }
        g.since_ack = 0;
        g.first_unacked_rx = None;
    }

    pub fn rx_count(&self) -> u64 {
        self.inner.lock().rx_count
    }

    pub fn is_closed(&self) -> bool {
        self.inner.lock().closed
    }

    pub fn is_attached(&self) -> bool {
        self.inner.lock().link.is_some()
    }

    pub fn stats(&self) -> MuxStats {
        *self.stats.lock()
    }

    pub fn unacked_bytes(&self) -> usize {
        self.inner.lock().unacked_bytes
    }

    /// Puts the session on a new link. `peer_rx` is how many reliable frames the peer already
    /// received: older buffered frames are dropped, the rest go out again on the new link.
    /// Returns the link epoch, used to ignore late frames of an older link.
    pub fn attach(&self, link: Link, peer_rx: u64) -> u64 {
        let mut g = self.inner.lock();
        let epoch = g.next_epoch;
        g.next_epoch += 1;
        let mut a = Attached { epoch, link };
        let mut retransmitted = 0u64;
        if self.resumable {
            Self::trim(&mut g, peer_rx);
            for (_, plain) in g.unacked.iter() {
                if let Some(m) = seal(&mut a.link, plain) {
                    let _ = a.link.out.send(m);
                    retransmitted += 1;
                }
            }
        }
        let resumed = g.tx_seq > 0 || g.rx_count > 0;
        g.link = Some(a);
        g.detached_at = None;
        drop(g);
        let mut st = self.stats.lock();
        st.links += 1;
        st.retransmitted_frames += retransmitted;
        if resumed {
            st.resumes += 1;
        }
        drop(st);
        self.space.notify_waiters();
        epoch
    }

    /// The link `epoch` died. A resumable session waits for its device; a v1 session ends.
    pub fn detach(&self, epoch: u64) {
        let mut g = self.inner.lock();
        if g.link.as_ref().is_some_and(|a| a.epoch == epoch) {
            g.link = None;
            g.detached_at = Some(Instant::now());
            if !self.resumable {
                drop(g);
                self.close();
            }
        }
    }

    pub fn current_epoch(&self) -> Option<u64> {
        self.inner.lock().link.as_ref().map(|a| a.epoch)
    }

    /// Ends the session: every stream closes (its writer task stops, the TCP socket to the
    /// daemon router shuts down) and stream readers stop sending.
    pub fn close(&self) {
        {
            let mut g = self.inner.lock();
            g.closed = true;
            g.link = None;
            g.unacked.clear();
            g.unacked_bytes = 0;
        }
        self.streams.lock().clear();
        self.space.notify_waiters();
    }

    fn trim(g: &mut Inner, acked: u64) -> u64 {
        let mut n = 0;
        while g.unacked.front().is_some_and(|(seq, _)| *seq <= acked) {
            if let Some((_, p)) = g.unacked.pop_front() {
                g.unacked_bytes -= p.len();
                n += 1;
            }
        }
        n
    }

    /// Sends one reliable frame, waiting while too much is unacknowledged. False when the
    /// session is closed (or, for a v1 session, when its link is gone).
    pub async fn send(&self, kind: u8, sid: u32, payload: &[u8]) -> bool {
        if self.resumable {
            loop {
                let notified = self.space.notified();
                {
                    let g = self.inner.lock();
                    if g.closed {
                        return false;
                    }
                    if g.unacked_bytes < MAX_UNACKED_BYTES {
                        break;
                    }
                }
                let _ = tokio::time::timeout(Duration::from_millis(500), notified).await;
            }
        }
        self.send_now(kind, sid, payload)
    }

    /// Non-waiting variant of `send` (control frames, closes).
    pub fn send_now(&self, kind: u8, sid: u32, payload: &[u8]) -> bool {
        let plain = frame(kind, sid, payload);
        let mut g = self.inner.lock();
        if g.closed {
            return false;
        }
        if self.resumable {
            g.tx_seq += 1;
            let seq = g.tx_seq;
            g.unacked_bytes += plain.len();
            g.unacked.push_back((seq, plain.clone()));
        }
        let sent = match g.link.as_mut() {
            Some(a) => seal(&mut a.link, &plain).is_some_and(|m| a.link.out.send(m).is_ok()),
            None => false,
        };
        if !sent && g.link.is_some() {
            // The link's writer is gone: detach now, the frame stays buffered.
            g.link = None;
            g.detached_at = Some(Instant::now());
        }
        let resumable = self.resumable;
        drop(g);
        if !sent && !resumable {
            self.close();
            return false;
        }
        true
    }

    /// Decrypts one ciphertext of link `epoch`. Returns the frame to dispatch (ACKs are
    /// consumed here), `Ok(None)` for a frame to ignore, `Err` when the link is broken
    /// (bad or replayed ciphertext): the caller closes that link.
    #[allow(clippy::type_complexity)]
    #[allow(clippy::result_unit_err)] // the only failure is "this channel is broken"
    pub fn on_cipher(&self, epoch: u64, msg: &[u8]) -> Result<Option<(u8, u32, Vec<u8>)>, ()> {
        let mut g = self.inner.lock();
        let Some(a) = g.link.as_mut().filter(|a| a.epoch == epoch) else {
            return Ok(None);
        };
        let mut buf = vec![0u8; msg.len()];
        let n = a
            .link
            .transport
            .read_message(msg, &mut buf)
            .map_err(|_| ())?;
        buf.truncate(n);
        if buf.len() < 5 {
            return Ok(None);
        }
        let kind = buf[0];
        let sid = u32::from_be_bytes([buf[1], buf[2], buf[3], buf[4]]);
        if kind == FRAME_ACK {
            if self.resumable && buf.len() >= 13 {
                let mut b = [0u8; 8];
                b.copy_from_slice(&buf[5..13]);
                let acked = u64::from_be_bytes(b);
                let n = Self::trim(&mut g, acked);
                drop(g);
                if n > 0 {
                    self.stats.lock().acked_frames += n;
                    self.space.notify_waiters();
                }
            }
            return Ok(None);
        }
        if self.resumable {
            g.rx_count += 1;
            g.since_ack += 1;
            if g.first_unacked_rx.is_none() {
                g.first_unacked_rx = Some(Instant::now());
            }
            if g.since_ack >= ACK_EVERY {
                Self::send_ack(&mut g);
            }
        }
        Ok(Some((kind, sid, buf.split_off(5))))
    }
}
