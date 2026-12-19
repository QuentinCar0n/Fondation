//! Fondation Connect LAN fast path.
//!
//! When the phone is on the same network as the Mac (or on the same tailnet), it can skip the
//! cloud relay: it opens a plain TCP connection to the Mac and runs the very same Noise_IK
//! handshake and mux v2 session as through the relay. Nothing is trusted from the network: the
//! device must hold a certificate that chains to the pinned account root and the matching Noise
//! key, exactly as through the relay. A resumable session moves freely between this path and
//! the relay (Wi-Fi to LTE keeps every stream alive).
//!
//! Wire format, both directions: `u32` big-endian length, then that many bytes. The client
//! starts with one JSON hello (`{"v":1,"device":"dev_..."}`), then the Noise handshake message
//! 1, then transport frames. An empty frame is a keepalive and is echoed back once the Noise
//! handshake is done (never before).
//!
//! Limits, since the port is open to the whole network before any authentication: 16
//! connections in all and 4 per source address, 2 s for the hello, 10 s to complete the Noise
//! handshake, and 35 s without any frame ends a connection. Frames are read by their own task,
//! so a frame is never cut in half by the loop's other events.
//!
//! The listener only accepts connections while Fondation Connect is linked and enabled.

use std::collections::HashMap;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::sync::atomic::{AtomicU16, AtomicUsize, Ordering};
use std::sync::{Arc, OnceLock};
use std::time::Duration;

use parking_lot::Mutex;
use serde_json::{Value, json};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::mpsc;
use tokio::time::Instant;
use tokio_tungstenite::tungstenite::Message;
use tracing::{debug, info, warn};

use crate::FondationRuntime;
use crate::cloud_relay::{CloudState, FrameRouter};

const MAX_FRAME: usize = 70 * 1024;
const MAX_CONNECTIONS: usize = 16;
/// Connections from one source address: a phone needs one (two while it switches paths).
const MAX_PER_IP: usize = 4;
/// The phone sends its hello right after connecting.
const HELLO_TIMEOUT: Duration = Duration::from_secs(2);
/// From accept to a finished Noise handshake (the phone gives up after 3 s).
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(10);
/// The phone sends a keepalive every 5 to 10 s: 35 s of silence means the path is gone.
const READ_IDLE: Duration = Duration::from_secs(35);
/// How often the loop checks the deadlines and the "Allow LAN" setting.
const CHECK_EVERY: Duration = Duration::from_secs(1);
/// Complete frames read ahead of the router.
const READ_AHEAD: usize = 8;

static PORT: AtomicU16 = AtomicU16::new(0);
static ACCEPTED: AtomicUsize = AtomicUsize::new(0);

/// Connection slots: a total cap and a cap per source address.
struct Slots {
    max_total: usize,
    max_per_ip: usize,
    used: Mutex<(usize, HashMap<IpAddr, usize>)>,
}

/// One taken slot, given back on drop (whatever way the connection ends).
struct Slot {
    slots: Arc<Slots>,
    ip: IpAddr,
}

impl Slots {
    fn new(max_total: usize, max_per_ip: usize) -> Arc<Self> {
        Arc::new(Self {
            max_total,
            max_per_ip,
            used: Mutex::new((0, HashMap::new())),
        })
    }

    fn try_take(self: &Arc<Self>, ip: IpAddr) -> Option<Slot> {
        let ip = ip.to_canonical();
        let mut used = self.used.lock();
        let (total, per_ip) = &mut *used;
        let n = per_ip.get(&ip).copied().unwrap_or(0);
        if *total >= self.max_total || n >= self.max_per_ip {
            return None;
        }
        *total += 1;
        per_ip.insert(ip, n + 1);
        Some(Slot {
            slots: Arc::clone(self),
            ip,
        })
    }

    fn active(&self) -> usize {
        self.used.lock().0
    }
}

impl Drop for Slot {
    fn drop(&mut self) {
        let mut used = self.slots.used.lock();
        let (total, per_ip) = &mut *used;
        *total = total.saturating_sub(1);
        if let Some(n) = per_ip.get_mut(&self.ip) {
            *n -= 1;
            if *n == 0 {
                per_ip.remove(&self.ip);
            }
        }
    }
}

fn slots() -> &'static Arc<Slots> {
    static SLOTS: OnceLock<Arc<Slots>> = OnceLock::new();
    SLOTS.get_or_init(|| Slots::new(MAX_CONNECTIONS, MAX_PER_IP))
}

/// Port preferred for the direct path: the daemon's HTTP port + 2 (+ 1 was the retired QUIC port).
fn preferred_port(rt: &FondationRuntime) -> u16 {
    std::env::var("FONDATION_DIRECT_PORT")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or_else(|| rt.http_port.checked_add(2).unwrap_or(0))
}

fn enabled(st: &CloudState) -> bool {
    let cfg = st.config();
    cfg.enabled
        && cfg.direct
        && cfg.status == "linked"
        && std::env::var("FONDATION_DIRECT_DISABLED").is_err()
}

pub fn spawn(rt: Arc<FondationRuntime>, st: Arc<CloudState>) {
    if std::env::var("FONDATION_DIRECT_DISABLED").is_ok() {
        return;
    }
    tokio::spawn(async move {
        // Bind only once the machine is linked: an unlinked daemon listens on loopback only.
        while !enabled(&st) {
            tokio::time::sleep(Duration::from_secs(5)).await;
        }
        let want = preferred_port(&rt);
        let listener = match TcpListener::bind(("0.0.0.0", want)).await {
            Ok(l) => l,
            Err(_) => match TcpListener::bind(("0.0.0.0", 0)).await {
                Ok(l) => l,
                Err(e) => {
                    warn!("fondation connect direct listener: {e}");
                    return;
                }
            },
        };
        let port = listener.local_addr().map(|a| a.port()).unwrap_or(0);
        PORT.store(port, Ordering::Relaxed);
        info!(port, "fondation connect direct path listening");
        loop {
            let Ok((tcp, peer)) = listener.accept().await else {
                tokio::time::sleep(Duration::from_millis(200)).await;
                continue;
            };
            if !enabled(&st) {
                drop(tcp);
                continue;
            }
            let Some(slot) = slots().try_take(peer.ip()) else {
                debug!(active = slots().active(), "direct_connection_refused_full");
                drop(tcp);
                continue;
            };
            ACCEPTED.fetch_add(1, Ordering::Relaxed);
            let (rt, st) = (Arc::clone(&rt), Arc::clone(&st));
            tokio::spawn(async move {
                serve(rt, st, tcp, peer).await;
                drop(slot);
            });
        }
    });
}

/// `{ "port", "addrs" }` advertised to devices inside the Noise channel, once listening.
pub fn advertised(st: &CloudState) -> Option<Value> {
    if !enabled(st) {
        return None;
    }
    let port = PORT.load(Ordering::Relaxed);
    if port == 0 {
        return None;
    }
    let addrs: Vec<String> = lan_addresses().iter().map(|a| a.to_string()).collect();
    if addrs.is_empty() {
        return None;
    }
    Some(json!({ "port": port, "addrs": addrs }))
}

pub fn status() -> Value {
    json!({
        "port": PORT.load(Ordering::Relaxed),
        "active": slots().active(),
        "accepted": ACCEPTED.load(Ordering::Relaxed),
        "addrs": lan_addresses().iter().map(|a| a.to_string()).collect::<Vec<_>>(),
    })
}

async fn read_frame<R: AsyncRead + Unpin>(tcp: &mut R) -> Option<Vec<u8>> {
    let len = tcp.read_u32().await.ok()? as usize;
    if len > MAX_FRAME {
        return None;
    }
    let mut buf = vec![0u8; len];
    tcp.read_exact(&mut buf).await.ok()?;
    Some(buf)
}

/// Reads whole frames on a task of its own and hands them over a channel. `read_frame` is not
/// cancel safe: raced in a `select!` against a timer, it would drop the bytes of a frame it had
/// started and lose the framing. The channel closes on EOF, an error or an oversized frame.
fn spawn_reader<R: AsyncRead + Unpin + Send + 'static>(
    mut rd: R,
) -> (mpsc::Receiver<Vec<u8>>, tokio::task::JoinHandle<()>) {
    let (tx, rx) = mpsc::channel(READ_AHEAD);
    let task = tokio::spawn(async move {
        while let Some(f) = read_frame(&mut rd).await {
            if tx.send(f).await.is_err() {
                break;
            }
        }
    });
    (rx, task)
}

/// Deadlines of one connection: the Noise handshake must finish within `HANDSHAKE_TIMEOUT` of
/// the accept, and a frame must arrive at least every `READ_IDLE`.
struct Liveness {
    started: Instant,
    last_rx: Instant,
    established: bool,
}

impl Liveness {
    fn new(now: Instant) -> Self {
        Self {
            started: now,
            last_rx: now,
            established: false,
        }
    }

    /// Why the connection must end at `now`, if it must.
    fn expired(&self, now: Instant) -> Option<&'static str> {
        if !self.established && now.duration_since(self.started) >= HANDSHAKE_TIMEOUT {
            Some("handshake_timeout")
        } else if now.duration_since(self.last_rx) >= READ_IDLE {
            Some("idle")
        } else {
            None
        }
    }
}

async fn serve(rt: Arc<FondationRuntime>, st: Arc<CloudState>, tcp: TcpStream, peer: SocketAddr) {
    let _ = tcp.set_nodelay(true);
    let mut live = Liveness::new(Instant::now());
    let (rd, mut wr) = tcp.into_split();
    let (mut frames, reader) = spawn_reader(rd);
    let Ok(Some(hello)) = tokio::time::timeout(HELLO_TIMEOUT, frames.recv()).await else {
        reader.abort();
        return;
    };
    let hello: Value = serde_json::from_slice(&hello).unwrap_or(Value::Null);
    let Some(device) = hello["device"].as_str().map(str::to_string) else {
        reader.abort();
        return;
    };
    // Unknown devices never reach the handshake (and cost no DH operation).
    let known = st
        .devices_snapshot()
        .get(&device)
        .is_some_and(|d| d.verified && d.status == "approved");
    if !known {
        reader.abort();
        return;
    }
    let (tx, mut rx) = mpsc::unbounded_channel::<Message>();
    let (stop_tx, mut stop_rx) = mpsc::unbounded_channel::<()>();
    let writer = tokio::spawn(async move {
        while let Some(m) = rx.recv().await {
            let body: Vec<u8> = match m {
                // Router frames carry the 16-byte synthetic channel id first.
                Message::Binary(b) if b.len() >= 16 => b[16..].to_vec(),
                Message::Binary(_) => continue,
                Message::Pong(_) => Vec::new(),
                // `close` notices: this connection is over.
                Message::Text(_) | Message::Close(_) => {
                    let _ = stop_tx.send(());
                    break;
                }
                _ => continue,
            };
            if wr.write_u32(body.len() as u32).await.is_err() || wr.write_all(&body).await.is_err()
            {
                let _ = stop_tx.send(());
                break;
            }
        }
        let _ = wr.shutdown().await;
    });
    let router = FrameRouter::new(rt, Arc::clone(&st), tx.clone());
    let ch: [u8; 16] = rand::random();
    router.open_channel(ch, &device);
    let mut wire = Vec::with_capacity(16 + MAX_FRAME);
    let mut check = tokio::time::interval(CHECK_EVERY);
    check.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    check.tick().await;
    loop {
        tokio::select! {
            _ = check.tick() => {
                // "Allow LAN connections" turned off, or the machine unlinked.
                if !enabled(&st) { break; }
                live.established = live.established || router.is_established(&ch);
                if let Some(why) = live.expired(Instant::now()) {
                    debug!(reason = why, "direct_connection_expired");
                    break;
                }
            }
            f = frames.recv() => {
                let Some(f) = f else { break };
                live.last_rx = Instant::now();
                live.established = live.established || router.is_established(&ch);
                if f.is_empty() {
                    // Keepalives only count once the device proved its key.
                    if live.established {
                        let _ = tx.send(Message::Pong(Vec::new().into()));
                    }
                } else {
                    wire.clear();
                    wire.extend_from_slice(&ch);
                    wire.extend_from_slice(&f);
                    router.on_binary(&wire).await;
                }
            }
            _ = stop_rx.recv() => break,
        }
    }
    reader.abort();
    router.detach_all();
    drop(tx);
    let _ = tokio::time::timeout(Duration::from_secs(1), writer).await;
    let _ = peer;
}

/// Private IPv4 addresses of this Mac reachable from a phone: LAN ranges and the tailnet.
pub fn lan_addresses() -> Vec<IpAddr> {
    let mut out: Vec<IpAddr> = ipv4_interfaces()
        .into_iter()
        .filter(|ip| {
            let o = ip.octets();
            ip.is_private() || (o[0] == 100 && (o[1] & 0b1100_0000) == 64)
        })
        .map(IpAddr::V4)
        .collect();
    // LAN first, tailnet last (it works off-LAN too, but adds a hop).
    out.sort_by_key(|ip| matches!(ip, IpAddr::V4(v) if v.octets()[0] == 100));
    out.dedup();
    out
}

#[cfg(unix)]
fn ipv4_interfaces() -> Vec<Ipv4Addr> {
    use std::ffi::c_void;
    use std::ptr;

    #[repr(C)]
    struct SockAddr {
        sa_len: u8,
        sa_family: u8,
        sa_data: [u8; 14],
    }
    #[repr(C)]
    struct IfAddrs {
        ifa_next: *mut IfAddrs,
        ifa_name: *const i8,
        ifa_flags: u32,
        ifa_addr: *const SockAddr,
        ifa_netmask: *const SockAddr,
        ifa_dstaddr: *const SockAddr,
        ifa_data: *mut c_void,
    }
    unsafe extern "C" {
        fn getifaddrs(ifap: *mut *mut IfAddrs) -> i32;
        fn freeifaddrs(ifa: *mut IfAddrs);
    }
    const IFF_UP: u32 = 0x1;
    const IFF_LOOPBACK: u32 = 0x8;
    let mut head: *mut IfAddrs = ptr::null_mut();
    // SAFETY: getifaddrs fills a linked list that freeifaddrs releases below.
    if unsafe { getifaddrs(&mut head) } != 0 || head.is_null() {
        return vec![];
    }
    let mut found = vec![];
    let mut cur = head;
    while !cur.is_null() {
        // SAFETY: `cur` is a node of the list returned by getifaddrs.
        let ifa = unsafe { &*cur };
        if !ifa.ifa_addr.is_null()
            && ifa.ifa_flags & IFF_UP != 0
            && ifa.ifa_flags & IFF_LOOPBACK == 0
        {
            // SAFETY: non-null sockaddr owned by the list.
            let sa = unsafe { &*ifa.ifa_addr };
            // AF_INET is 2 on macOS and Linux; the IPv4 address is at sa_data[2..6] on BSD.
            if sa.sa_family == 2 && cfg!(target_os = "macos") {
                found.push(Ipv4Addr::new(
                    sa.sa_data[2],
                    sa.sa_data[3],
                    sa.sa_data[4],
                    sa.sa_data[5],
                ));
            }
        }
        cur = ifa.ifa_next;
    }
    // SAFETY: head came from getifaddrs.
    unsafe { freeifaddrs(head) };
    found
}

#[cfg(not(unix))]
fn ipv4_interfaces() -> Vec<Ipv4Addr> {
    vec![]
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ip(s: &str) -> IpAddr {
        s.parse().unwrap()
    }

    #[test]
    fn slots_cap_per_address_and_in_all() {
        let slots = Slots::new(5, 2);
        let a1 = slots.try_take(ip("192.168.1.10")).unwrap();
        let _a2 = slots.try_take(ip("192.168.1.10")).unwrap();
        assert!(slots.try_take(ip("192.168.1.10")).is_none(), "per address");
        // The same address written as IPv4-mapped IPv6 counts as the same source.
        assert!(slots.try_take(ip("::ffff:192.168.1.10")).is_none());
        let _b = slots.try_take(ip("192.168.1.11")).unwrap();
        let _c = slots.try_take(ip("192.168.1.12")).unwrap();
        let _d = slots.try_take(ip("192.168.1.13")).unwrap();
        assert_eq!(slots.active(), 5);
        assert!(slots.try_take(ip("192.168.1.14")).is_none(), "in all");
        drop(a1);
        assert_eq!(slots.active(), 4);
        assert!(slots.try_take(ip("192.168.1.10")).is_some());
    }

    #[test]
    fn liveness_ends_slow_handshakes_and_idle_links() {
        let t0 = Instant::now();
        let mut l = Liveness::new(t0);
        assert_eq!(l.expired(t0 + Duration::from_secs(9)), None);
        assert_eq!(l.expired(t0 + HANDSHAKE_TIMEOUT), Some("handshake_timeout"));
        // Keepalives do not extend the handshake deadline.
        l.last_rx = t0 + Duration::from_secs(9);
        assert_eq!(l.expired(t0 + HANDSHAKE_TIMEOUT), Some("handshake_timeout"));
        l.established = true;
        assert_eq!(l.expired(t0 + HANDSHAKE_TIMEOUT), None);
        // The idle deadline runs from the last frame, not from the last loop turn.
        assert_eq!(
            l.expired(l.last_rx + READ_IDLE - Duration::from_secs(1)),
            None
        );
        assert_eq!(l.expired(l.last_rx + READ_IDLE), Some("idle"));
    }

    fn frame(body: &[u8]) -> Vec<u8> {
        let mut b = (body.len() as u32).to_be_bytes().to_vec();
        b.extend_from_slice(body);
        b
    }

    /// A frame that arrives in pieces, while the consumer keeps racing a fast timer, comes out
    /// whole and in order (the old loop dropped the partial frame on every tick).
    #[tokio::test]
    async fn frames_survive_a_busy_select_loop() {
        let (mut client, server) = tokio::io::duplex(1 << 20);
        let (mut frames, _task) = spawn_reader(server);
        let big: Vec<u8> = (0..MAX_FRAME).map(|i| (i % 251) as u8).collect();
        let writer = tokio::spawn(async move {
            for body in [b"hello".to_vec(), big.clone(), Vec::new(), b"tail".to_vec()] {
                for piece in frame(&body).chunks(4096) {
                    client.write_all(piece).await.unwrap();
                    tokio::time::sleep(Duration::from_millis(2)).await;
                }
            }
            big
        });
        let mut tick = tokio::time::interval(Duration::from_millis(1));
        let mut got = Vec::new();
        while got.len() < 4 {
            tokio::select! {
                _ = tick.tick() => {}
                f = frames.recv() => got.push(f.unwrap()),
            }
        }
        let big = writer.await.unwrap();
        assert_eq!(got[0], b"hello");
        assert_eq!(got[1], big);
        assert!(got[2].is_empty());
        assert_eq!(got[3], b"tail");
    }

    #[tokio::test]
    async fn an_oversized_frame_or_eof_closes_the_reader() {
        let (mut client, server) = tokio::io::duplex(1024);
        let (mut frames, _task) = spawn_reader(server);
        client
            .write_all(&((MAX_FRAME as u32) + 1).to_be_bytes())
            .await
            .unwrap();
        assert!(frames.recv().await.is_none());
        let (client, server) = tokio::io::duplex(1024);
        let (mut frames, _task) = spawn_reader(server);
        drop(client);
        assert!(frames.recv().await.is_none());
    }
}
