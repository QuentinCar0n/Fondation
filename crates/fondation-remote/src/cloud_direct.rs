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
//! 1, then transport frames. An empty frame is a keepalive and is echoed back.
//!
//! The listener only accepts connections while Fondation Connect is linked and enabled.

use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::sync::Arc;
use std::sync::atomic::{AtomicU16, AtomicUsize, Ordering};
use std::time::Duration;

use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::mpsc;
use tokio_tungstenite::tungstenite::Message;
use tracing::{info, warn};

use crate::FondationRuntime;
use crate::cloud_relay::{CloudState, FrameRouter};

const MAX_FRAME: usize = 70 * 1024;
const MAX_CONNECTIONS: usize = 16;
const HELLO_TIMEOUT: Duration = Duration::from_secs(5);
/// The phone sends a keepalive every 10 s: 35 s of silence means the path is gone.
const READ_IDLE: Duration = Duration::from_secs(35);

static PORT: AtomicU16 = AtomicU16::new(0);
static ACTIVE: AtomicUsize = AtomicUsize::new(0);
static ACCEPTED: AtomicUsize = AtomicUsize::new(0);

/// Port preferred for the direct path: the daemon's HTTP port + 2 (QUIC uses + 1).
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
            if !enabled(&st) || ACTIVE.load(Ordering::Relaxed) >= MAX_CONNECTIONS {
                drop(tcp);
                continue;
            }
            ACCEPTED.fetch_add(1, Ordering::Relaxed);
            let (rt, st) = (Arc::clone(&rt), Arc::clone(&st));
            tokio::spawn(async move {
                ACTIVE.fetch_add(1, Ordering::Relaxed);
                serve(rt, st, tcp, peer).await;
                ACTIVE.fetch_sub(1, Ordering::Relaxed);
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
        "active": ACTIVE.load(Ordering::Relaxed),
        "accepted": ACCEPTED.load(Ordering::Relaxed),
        "addrs": lan_addresses().iter().map(|a| a.to_string()).collect::<Vec<_>>(),
    })
}

async fn read_frame(tcp: &mut tokio::net::tcp::OwnedReadHalf) -> Option<Vec<u8>> {
    let len = tcp.read_u32().await.ok()? as usize;
    if len > MAX_FRAME {
        return None;
    }
    let mut buf = vec![0u8; len];
    tcp.read_exact(&mut buf).await.ok()?;
    Some(buf)
}

async fn serve(rt: Arc<FondationRuntime>, st: Arc<CloudState>, tcp: TcpStream, peer: SocketAddr) {
    let _ = tcp.set_nodelay(true);
    let (mut rd, mut wr) = tcp.into_split();
    let Ok(Some(hello)) = tokio::time::timeout(HELLO_TIMEOUT, read_frame(&mut rd)).await else {
        return;
    };
    let hello: Value = serde_json::from_slice(&hello).unwrap_or(Value::Null);
    let Some(device) = hello["device"].as_str().map(str::to_string) else {
        return;
    };
    // Unknown devices never reach the handshake (and cost no DH operation).
    let known = st
        .devices_snapshot()
        .get(&device)
        .is_some_and(|d| d.verified && d.status == "approved");
    if !known {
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
    let mut check = tokio::time::interval(Duration::from_secs(5));
    check.tick().await;
    loop {
        tokio::select! {
            _ = check.tick() => {
                // "Allow LAN connections" turned off, or the machine unlinked.
                if !enabled(&st) { break; }
            }
            f = tokio::time::timeout(READ_IDLE, read_frame(&mut rd)) => {
                match f {
                    Ok(Some(f)) if f.is_empty() => {
                        let _ = tx.send(Message::Pong(Vec::new().into()));
                    }
                    Ok(Some(f)) => {
                        wire.clear();
                        wire.extend_from_slice(&ch);
                        wire.extend_from_slice(&f);
                        router.on_binary(&wire).await;
                    }
                    _ => break,
                }
            }
            _ = stop_rx.recv() => break,
        }
    }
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
