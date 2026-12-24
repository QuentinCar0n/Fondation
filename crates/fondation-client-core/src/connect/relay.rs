//! The tunnel to a machine through the account service's relay (`GET /v1/relay/connect`).
//!
//! A `Tunnel` binds a loopback listener. Every TCP connection accepted there becomes one mux
//! stream of a Noise_IK channel to the daemon, so the ordinary HTTP and WebSocket code of the
//! client runs over it unchanged (the daemon opens one local TCP connection per stream, as it
//! does for the Apple apps). One task (the actor) owns the relay socket, the Noise session and
//! the resumable mux state: when the link drops it dials again with the reconnect backoff and
//! resumes the mux session, so streams survive a blip. Dropping the `Tunnel` stops everything.
//!
//! Other local processes can reach a loopback port too, so the first request head of each
//! accepted connection must carry the per-tunnel secret header (`BRIDGE_HEADER`) that the
//! client's own HTTP transport adds; any other connection is closed unread.
//!
//! Limits of that check, on purpose: only the FIRST request head of a connection is checked and
//! stripped of the header. The client's transport adds the header to every request, so the
//! later requests of a keep-alive connection carry it through to the daemon (the daemon is the
//! trusted end of the tunnel, and the secret is per tunnel and worthless outside this process).
//! Stripping every head would mean parsing the whole HTTP stream. And at most `HEAD_PERMITS`
//! connections can be waiting for their head, each for at most `HEAD_TIMEOUT`: a local process
//! that opens idle connections can make a legitimate connect attempt be refused for a moment
//! (the client's request then fails and is retried by its caller), but cannot read or inject
//! anything.

use std::collections::HashMap;
use std::future::Future;
use std::net::SocketAddr;
use std::pin::Pin;
use std::sync::atomic::{AtomicUsize, Ordering::SeqCst};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::tcp::{OwnedReadHalf, OwnedWriteHalf};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{Semaphore, mpsc, watch};
use tokio::time::Instant;
use tokio_tungstenite::tungstenite::Message;
use tokio_util::sync::CancellationToken;

use super::certs::{self, DeviceKeys};
use super::mux::{FrameKind, MAX_DATA_BODY};
use super::noise::{NoiseInitiator, NoiseSession, relay_prologue};
use super::session::{ACK_DELAY, ACK_EVERY, Incoming, MuxState};
use crate::backoff::{Backoff, random_unit};
use crate::error::ClientError;
use crate::transport::WsStream;

/// Header the client's transport adds to every request it sends through the bridge.
pub(crate) const BRIDGE_HEADER: &str = "x-fondation-bridge";
/// Bytes read from a local socket per DATA frame (the daemon uses the same chunk size).
const CHUNK: usize = 16 * 1024;
/// A dialed link must finish its login and handshake within this.
const DIAL_STEP: Duration = Duration::from_secs(10);
/// Consecutive decrypt failures after which the channel is dropped (a corrupt or injected
/// message alone must not kill the session, but a path that keeps failing must not limp on).
pub(crate) const MAX_OPEN_FAILURES: u32 = 3;
const PING_EVERY: Duration = Duration::from_secs(30);
const SILENCE_LIMIT: Duration = Duration::from_secs(90);
/// A link that lived this long was healthy: the next drop retries without the long backoff.
const STABLE_AFTER: Duration = Duration::from_secs(5);
/// Dial failures with a refused login after which the tunnel gives up.
const MAX_AUTH_FAILURES: u32 = 5;
const HEAD_LIMIT: usize = 16 * 1024;
/// A connection that has not sent a full request head after this is closed.
const HEAD_TIMEOUT: Duration = Duration::from_secs(2);
/// Connections whose head is being read at once; more are closed on arrival.
const HEAD_PERMITS: usize = 32;
/// Bytes from the daemon waiting for one local socket to take them. A local reader that stalls
/// past this loses its stream (CLOSE is sent), the session and the other streams carry on.
/// Larger than `HOLD_ACK_ABOVE` plus the daemon's window, so a reader that is only slower than
/// the relay never gets there.
pub(crate) const MAX_INBOUND_PENDING: usize = 10 << 20;
/// The same, summed over all streams: past this the stream holding the most is closed.
pub(crate) const MAX_INBOUND_TOTAL: usize = 32 << 20;

/// Above this many bytes waiting for one local reader that keeps reading, ACKs are held back: the
/// daemon stops at its window (`MAX_UNACKED_BYTES`) until the reader has caught up. This slows
/// the whole session, so a reader that reads nothing for `READER_STALL` no longer counts.
const HOLD_ACK_ABOVE: usize = 1 << 20;
const READER_STALL: Duration = Duration::from_secs(5);
/// Most time a WebSocket of the app may hold the ACKs back in each `HOLD_WINDOW`: a reader that is
/// slow but never stops would else slow every other call for as long as pictures come. Past it
/// the socket falls behind, and is closed alone (`MAX_INBOUND_PENDING`): the view opens it again.
/// A download has no such limit, its bytes are all wanted. Nor has the event stream, which the
/// core reads.
const SOCKET_HOLD: Duration = Duration::from_secs(2);
const HOLD_WINDOW: Duration = Duration::from_secs(30);
/// How often a held ACK is looked at again.
const HOLD_POLL: Duration = Duration::from_millis(10);
/// Bytes received after which the actor lets the other tasks of its thread run. Frames that are
/// already in memory never make it wait: without this it would go through megabytes of them
/// while the writers of the local sockets, woken on the same thread, take nothing.
const YIELD_EVERY: usize = 256 * 1024;

static INBOUND_PER_STREAM: AtomicUsize = AtomicUsize::new(MAX_INBOUND_PENDING);
static INBOUND_TOTAL: AtomicUsize = AtomicUsize::new(MAX_INBOUND_TOTAL);

/// Test support: lowers (or restores) the two inbound caps for the whole process. A value above
/// the production cap is clamped to it, so passing `usize::MAX` restores.
#[cfg(any(test, feature = "test-hooks"))]
pub(crate) fn set_inbound_limits(per_stream: usize, total: usize) {
    INBOUND_PER_STREAM.store(per_stream.min(MAX_INBOUND_PENDING), SeqCst);
    INBOUND_TOTAL.store(total.min(MAX_INBOUND_TOTAL), SeqCst);
}

/// The caps now in force (per stream, total).
#[cfg(test)]
pub(crate) fn inbound_limits() -> (usize, usize) {
    (INBOUND_PER_STREAM.load(SeqCst), INBOUND_TOTAL.load(SeqCst))
}

/// Which stream to close after `incoming` bytes were queued for `stream`. `pendings` lists every
/// stream's queued bytes (that stream included). A stream over its own limit goes first;
/// otherwise, over the global cap, the stream holding the most.
pub(crate) fn inbound_victim(
    pendings: &[(u32, usize)],
    stream: u32,
    per_stream: usize,
    total: usize,
) -> Option<u32> {
    if pendings
        .iter()
        .any(|(s, p)| *s == stream && *p > per_stream)
    {
        return Some(stream);
    }
    if pendings.iter().map(|(_, p)| *p).sum::<usize>() > total {
        return pendings.iter().max_by_key(|(_, p)| *p).map(|(s, _)| *s);
    }
    None
}

/// Supplies a valid account access token for each (re)connection.
pub(crate) trait TokenSource: Send + Sync {
    fn token(&self) -> Pin<Box<dyn Future<Output = Result<String, ClientError>> + Send + '_>>;
}

pub(crate) struct TunnelParams {
    /// Account service base URL, `http(s)://host[:port]`.
    pub service_url: String,
    pub host_id: String,
    pub host_noise_pub: [u8; 32],
    pub keys: Arc<DeviceKeys>,
    pub tokens: Arc<dyn TokenSource>,
}

/// How long one stream held the ACKs back.
struct Hold {
    /// Most in one window; `None`: no limit.
    limit: Option<Duration>,
    window: Instant,
    held: Duration,
    /// Holds since then.
    since: Option<Instant>,
}

impl Hold {
    fn new(limit: Option<Duration>) -> Self {
        Hold {
            limit,
            window: Instant::now(),
            held: Duration::ZERO,
            since: None,
        }
    }

    /// `head`: the start of the request that opened the stream.
    fn of_request(head: &[u8]) -> Self {
        let head = String::from_utf8_lossy(head).to_ascii_lowercase();
        let socket = head.contains("\r\nupgrade: websocket") && !head.starts_with("get /ws-json");
        Self::new(socket.then_some(SOCKET_HOLD))
    }

    /// `behind`: the reader has too much waiting now. Whether the ACKs wait for it.
    fn holds(&mut self, behind: bool) -> bool {
        let now = Instant::now();
        if now - self.window >= HOLD_WINDOW {
            self.window = now;
            self.held = Duration::ZERO;
            self.since = self.since.map(|_| now);
        }
        if !behind {
            self.held += self.since.take().map_or(Duration::ZERO, |t| now - t);
            return false;
        }
        let since = *self.since.get_or_insert(now);
        let spent = self.held + (now - since);
        if self.limit.is_some_and(|most| spent >= most) {
            self.held = spent;
            self.since = None;
            return false;
        }
        true
    }
}

/// Handle of a running tunnel. Dropping it closes the listener, every stream and the relay link.
pub(crate) struct Tunnel {
    addr: SocketAddr,
    secret: String,
    cancel: CancellationToken,
    reason: watch::Receiver<Option<CloseReason>>,
}

/// Why a tunnel ended on its own (a dropped `Tunnel` ends silently).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum CloseReason {
    /// The relay (or the account session behind it) refused this device repeatedly.
    AuthRefused,
    /// The account root changed under a token refresh (`ClientError::RootChanged`): terminal,
    /// no retry loop.
    RootChanged,
    /// A redial found that the machine wants this device approved first: terminal, no retry
    /// loop (the first dial reports it as an error instead).
    ApprovalRequired,
}

impl Drop for Tunnel {
    fn drop(&mut self) {
        self.cancel.cancel();
    }
}

impl Tunnel {
    /// Opens the first link (so a host that is offline, a refused login or a device that needs
    /// approval is reported here), binds the loopback listener and starts serving. Must run on
    /// the runtime that keeps the tunnel alive.
    pub async fn start(params: TunnelParams) -> Result<Tunnel, ClientError> {
        super::account::require_secure_url(&params.service_url)?;
        let cancel = CancellationToken::new();
        let (reason_tx, reason) = watch::channel(None);
        let (cmd_tx, cmd_rx) = mpsc::channel(64);
        let (window, _) = watch::channel(true);
        let mut actor = Actor {
            params,
            mux: MuxState::default(),
            streams: HashMap::new(),
            next_sid: 1,
            window,
            cmd_rx,
            cmd_tx: cmd_tx.clone(),
            cancel: cancel.clone(),
            backoff: Backoff::tunnel(),
            host_offline: false,
            reason: reason_tx,
        };
        let link = actor.establish().await.map_err(|f| f.err)?;
        let listener = bind_loopback().map_err(|e| ClientError::Network {
            detail: format!("tunnel listener: {e}"),
        })?;
        let addr = listener.local_addr().map_err(|e| ClientError::Network {
            detail: format!("tunnel listener: {e}"),
        })?;
        let secret = certs::b64(&rand::random::<[u8; 24]>());
        tokio::spawn(accept_loop(
            listener,
            secret.clone(),
            cmd_tx,
            cancel.clone(),
        ));
        tokio::spawn(actor.run(link));
        Ok(Tunnel {
            addr,
            secret,
            cancel,
            reason,
        })
    }

    pub fn port(&self) -> u16 {
        self.addr.port()
    }

    pub fn secret(&self) -> &str {
        &self.secret
    }

    /// Becomes `Some` when the tunnel ends on its own.
    pub fn close_reason(&self) -> watch::Receiver<Option<CloseReason>> {
        self.reason.clone()
    }
}

// ---------------------------------------------------------------------------------------------
// Local side: loopback listener, one task pair per stream.
// ---------------------------------------------------------------------------------------------

enum Cmd {
    Open {
        read: OwnedReadHalf,
        write: OwnedWriteHalf,
        /// Bytes already read from the socket (the request head and whatever followed it).
        head: Vec<u8>,
    },
    Data(u32, Vec<u8>),
    Close(u32),
}

/// Loopback listener on a free port. On Windows the port is taken exclusively, so no other
/// process can bind the same port and receive the daemon's traffic.
fn bind_loopback() -> std::io::Result<TcpListener> {
    let addr: SocketAddr = ([127, 0, 0, 1], 0).into();
    #[cfg(windows)]
    {
        let sock = socket2::Socket::new(
            socket2::Domain::IPV4,
            socket2::Type::STREAM,
            Some(socket2::Protocol::TCP),
        )?;
        sock.set_exclusive_address(true)?;
        sock.set_nonblocking(true)?;
        sock.bind(&addr.into())?;
        sock.listen(128)?;
        TcpListener::from_std(sock.into())
    }
    #[cfg(not(windows))]
    {
        let std_listener = std::net::TcpListener::bind(addr)?;
        std_listener.set_nonblocking(true)?;
        TcpListener::from_std(std_listener)
    }
}

/// Equality without an early exit on the first differing byte.
pub(crate) fn ct_eq(a: &[u8], b: &[u8]) -> bool {
    let mut diff = (a.len() ^ b.len()) as u8;
    for (x, y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

/// Checks that `head` (the start of an HTTP request) carries the bridge secret header and
/// returns it without that header line, which is for this bridge only. `None` when the header
/// is missing or wrong, or the head is not complete.
pub(crate) fn check_and_strip(head: &[u8], secret: &str) -> Option<Vec<u8>> {
    let end = head.windows(4).position(|w| w == b"\r\n\r\n")?;
    let text = std::str::from_utf8(&head[..end]).ok()?;
    let mut found = false;
    let mut kept: Vec<&str> = Vec::new();
    for (i, line) in text.split("\r\n").enumerate() {
        let is_secret = i > 0
            && line
                .split_once(':')
                .is_some_and(|(name, _)| name.trim().eq_ignore_ascii_case(BRIDGE_HEADER));
        if is_secret {
            let value = line.split_once(':').map_or("", |(_, v)| v.trim());
            if !ct_eq(value.as_bytes(), secret.as_bytes()) {
                return None;
            }
            found = true;
        } else {
            kept.push(line);
        }
    }
    if !found {
        return None;
    }
    let mut out = kept.join("\r\n").into_bytes();
    out.extend_from_slice(&head[end..]);
    Some(out)
}

async fn read_head(tcp: &mut TcpStream, secret: &str) -> Option<Vec<u8>> {
    let mut head = Vec::with_capacity(2048);
    let mut buf = [0u8; 4096];
    loop {
        let n = tcp.read(&mut buf).await.ok()?;
        if n == 0 {
            return None;
        }
        head.extend_from_slice(&buf[..n]);
        if head.windows(4).any(|w| w == b"\r\n\r\n") {
            return check_and_strip(&head, secret);
        }
        if head.len() > HEAD_LIMIT {
            return None;
        }
    }
}

async fn accept_loop(
    listener: TcpListener,
    secret: String,
    cmd_tx: mpsc::Sender<Cmd>,
    cancel: CancellationToken,
) {
    let permits = Arc::new(Semaphore::new(HEAD_PERMITS));
    loop {
        let accepted = tokio::select! {
            _ = cancel.cancelled() => return,
            a = listener.accept() => a,
        };
        let Ok((mut tcp, _)) = accepted else {
            tokio::time::sleep(Duration::from_millis(50)).await;
            continue;
        };
        // Too many unread heads at once: refuse this connection, keep the others.
        let Ok(permit) = Arc::clone(&permits).try_acquire_owned() else {
            continue;
        };
        let _ = tcp.set_nodelay(true);
        let secret = secret.clone();
        let cmd_tx = cmd_tx.clone();
        tokio::spawn(async move {
            let head = tokio::time::timeout(HEAD_TIMEOUT, read_head(&mut tcp, &secret))
                .await
                .ok()
                .flatten();
            drop(permit);
            let Some(head) = head else { return };
            let (read, write) = tcp.into_split();
            let _ = cmd_tx.send(Cmd::Open { read, write, head }).await;
        });
    }
}

async fn writer_task(
    mut wr: OwnedWriteHalf,
    mut rx: mpsc::UnboundedReceiver<Vec<u8>>,
    pending: Arc<AtomicUsize>,
    took: Arc<Mutex<Instant>>,
    abort: CancellationToken,
) {
    loop {
        let chunk = tokio::select! {
            _ = abort.cancelled() => return,
            c = rx.recv() => c,
        };
        let Some(chunk) = chunk else { break };
        let n = chunk.len();
        let written = tokio::select! {
            _ = abort.cancelled() => return,
            r = wr.write_all(&chunk) => r,
        };
        pending.fetch_sub(n, SeqCst);
        *took.lock().unwrap_or_else(|p| p.into_inner()) = Instant::now();
        if written.is_err() {
            return;
        }
    }
    let _ = wr.shutdown().await;
}

async fn reader_task(
    sid: u32,
    mut rd: OwnedReadHalf,
    cmd_tx: mpsc::Sender<Cmd>,
    mut window: watch::Receiver<bool>,
    cancel: CancellationToken,
) {
    let body = async {
        let mut buf = vec![0u8; CHUNK];
        loop {
            // Flow control: unacknowledged bytes at the limit pause every local reader.
            if window.wait_for(|open| *open).await.is_err() {
                return;
            }
            match rd.read(&mut buf).await {
                Ok(0) | Err(_) => {
                    let _ = cmd_tx.send(Cmd::Close(sid)).await;
                    return;
                }
                Ok(n) => {
                    if cmd_tx
                        .send(Cmd::Data(sid, buf[..n].to_vec()))
                        .await
                        .is_err()
                    {
                        return;
                    }
                }
            }
        }
    };
    tokio::select! {
        _ = cancel.cancelled() => {}
        _ = body => {}
    }
}

// ---------------------------------------------------------------------------------------------
// Relay side.
// ---------------------------------------------------------------------------------------------

struct DialFail {
    err: ClientError,
    host_offline: bool,
    /// The machine answered that this device must be approved on it first: not retried.
    approval_required: bool,
}

impl DialFail {
    fn net(detail: &str) -> Self {
        Self {
            err: ClientError::Network {
                detail: detail.to_string(),
            },
            host_offline: false,
            approval_required: false,
        }
    }
}

struct Link {
    ws: WsStream,
    noise: NoiseSession,
    bad_opens: u32,
    last_rx: Instant,
    /// Frames the daemon has not acknowledged, to send first on this link.
    resend: Vec<Vec<u8>>,
}

impl Link {
    /// Seals and sends one plaintext frame.
    async fn send_plain(&mut self, plain: &[u8]) -> Result<(), ()> {
        let ct = self.noise.seal(plain).map_err(|_| ())?;
        let sent = tokio::time::timeout(
            Duration::from_secs(15),
            self.ws.send(Message::Binary(ct.into())),
        )
        .await;
        matches!(sent, Ok(Ok(()))).then_some(()).ok_or(())
    }
}

/// `http(s)://host/..` to the relay URL `ws(s)://host/v1/relay/connect?host=<id>`.
pub(crate) fn relay_url(service_url: &str, host_id: &str) -> String {
    let base = service_url.trim_end_matches('/');
    let ws = match base.split_once("://") {
        Some(("https", rest)) => format!("wss://{rest}"),
        Some((_, rest)) => format!("ws://{rest}"),
        None => format!("ws://{base}"),
    };
    format!("{ws}/v1/relay/connect?host={host_id}")
}

/// Next text or binary message, skipping control frames. `Err` on close, error or timeout.
async fn next_message(ws: &mut WsStream) -> Result<Message, DialFail> {
    loop {
        let m = tokio::time::timeout(DIAL_STEP, ws.next())
            .await
            .map_err(|_| DialFail::net("relay timed out"))?;
        match m {
            Some(Ok(m @ (Message::Text(_) | Message::Binary(_)))) => return Ok(m),
            Some(Ok(Message::Close(_))) | None => return Err(DialFail::net("relay closed")),
            Some(Ok(_)) => {}
            Some(Err(_)) => return Err(DialFail::net("relay connection failed")),
        }
    }
}

/// A server-provided code kept to a short ASCII word before it goes into an error text.
fn clip_code(code: &str) -> String {
    code.chars()
        .filter(|c| c.is_ascii_alphanumeric() || *c == '_')
        .take(32)
        .collect()
}

/// Reads a relay error text (`{"type":"error","code":..}` or `{"type":"host_offline"}`).
fn relay_refusal(text: &str) -> DialFail {
    let v: Value = serde_json::from_str(text).unwrap_or(Value::Null);
    let kind = v["type"].as_str().unwrap_or("");
    let code = clip_code(v["code"].as_str().unwrap_or(""));
    let code = code.as_str();
    if kind == "host_offline" || code == "host_offline" {
        return DialFail {
            err: ClientError::Network {
                detail: "the machine is offline".into(),
            },
            host_offline: true,
            approval_required: false,
        };
    }
    match code {
        "auth_invalid" => DialFail {
            err: ClientError::Unauthorized,
            host_offline: false,
            approval_required: false,
        },
        "" => DialFail::net("relay login failed"),
        c => DialFail {
            err: ClientError::Network {
                detail: format!("relay refused the connection: {c}"),
            },
            host_offline: false,
            approval_required: false,
        },
    }
}

/// Connects, logs in with the challenge, and runs the Noise handshake. Returns the link and the
/// daemon's reply payload. The device key signs the nonce; the hello carries the mux resume
/// fields of `mux`.
async fn dial(params: &TunnelParams, mux: &MuxState) -> Result<(Link, Value), DialFail> {
    let url = relay_url(&params.service_url, &params.host_id);
    let (mut ws, _) = tokio::time::timeout(DIAL_STEP, tokio_tungstenite::connect_async(url))
        .await
        .map_err(|_| DialFail::net("relay connect timed out"))?
        .map_err(|_| DialFail::net("relay is unreachable"))?;

    let Message::Text(challenge) = next_message(&mut ws).await? else {
        return Err(DialFail::net("relay login failed"));
    };
    let ch: Value = serde_json::from_str(&challenge).unwrap_or(Value::Null);
    let nonce = ch["nonce"]
        .as_str()
        .and_then(certs::unb64)
        .ok_or_else(|| relay_refusal(&challenge))?;
    let token = params.tokens.token().await.map_err(|err| DialFail {
        err,
        host_offline: false,
        approval_required: false,
    })?;
    let device_id = params.keys.device_id();
    let sig = params.keys.sign(&certs::proof_of_possession(
        "relay-device",
        &device_id,
        &nonce,
    ));
    let auth = json!({"type": "auth", "token": token, "sig": certs::b64(&sig)}).to_string();
    ws.send(Message::Text(auth.into()))
        .await
        .map_err(|_| DialFail::net("relay login failed"))?;
    match next_message(&mut ws).await? {
        Message::Text(t)
            if serde_json::from_str::<Value>(&t).is_ok_and(|v| v["type"] == "ready") => {}
        Message::Text(t) => return Err(relay_refusal(&t)),
        Message::Binary(_) => return Err(DialFail::net("relay login failed")),
        _ => return Err(DialFail::net("relay login failed")),
    }

    let prologue = relay_prologue(&params.host_id, &device_id);
    let mut init = NoiseInitiator::new(
        params.keys.noise_private(),
        &params.host_noise_pub,
        &prologue,
    )
    .map_err(|err| DialFail {
        err,
        host_offline: false,
        approval_required: false,
    })?;
    let hello = serde_json::to_vec(&mux.hello()).unwrap_or_default();
    let m1 = init.write_hello(&hello).map_err(|err| DialFail {
        err,
        host_offline: false,
        approval_required: false,
    })?;
    ws.send(Message::Binary(m1.into()))
        .await
        .map_err(|_| DialFail::net("relay handshake failed"))?;
    let m2 = match next_message(&mut ws).await? {
        Message::Binary(b) => b,
        Message::Text(t) => return Err(relay_refusal(&t)),
        _ => return Err(DialFail::net("relay handshake failed")),
    };
    let noise = init.read_reply(&m2).map_err(|err| DialFail {
        err,
        host_offline: false,
        approval_required: false,
    })?;
    let reply: Value = serde_json::from_slice(noise.reply()).unwrap_or(Value::Null);
    Ok((
        Link {
            ws,
            noise,
            bad_opens: 0,
            last_rx: Instant::now(),
            resend: Vec::new(),
        },
        reply,
    ))
}

struct Stream {
    writer: mpsc::UnboundedSender<Vec<u8>>,
    /// Bytes handed to the writer and not yet written to the local socket.
    pending: Arc<AtomicUsize>,
    /// When the local socket last took bytes.
    took: Arc<Mutex<Instant>>,
    /// Stops the local reader only (the daemon closed the stream): the writer still flushes.
    reader: CancellationToken,
    /// Ends the stream at once, both directions (session gone, or the local side stalled).
    abort: CancellationToken,
    hold: Hold,
}

impl Stream {
    /// Time since the local socket last took bytes.
    fn idle(&self) -> Duration {
        self.took
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .elapsed()
    }
}

struct Actor {
    params: TunnelParams,
    mux: MuxState,
    streams: HashMap<u32, Stream>,
    next_sid: u32,
    window: watch::Sender<bool>,
    cmd_rx: mpsc::Receiver<Cmd>,
    cmd_tx: mpsc::Sender<Cmd>,
    cancel: CancellationToken,
    backoff: Backoff,
    host_offline: bool,
    reason: watch::Sender<Option<CloseReason>>,
}

enum End {
    Stop,
    Dropped { host_offline: bool },
}

impl Actor {
    /// One dial plus the mux bookkeeping of its reply. A session the daemon no longer knows ends
    /// every local stream.
    async fn establish(&mut self) -> Result<Link, DialFail> {
        let dialed = tokio::select! {
            _ = self.cancel.cancelled() => return Err(DialFail::net("the tunnel was closed")),
            d = dial(&self.params, &self.mux) => d,
        };
        let (mut link, reply) = dialed?;
        if reply["status"] == "approval_required" {
            let code = reply["code"].as_str().unwrap_or("");
            return Err(DialFail {
                err: ClientError::Server {
                    code: 403,
                    detail: format!("this device must be approved on the machine (code {code})"),
                },
                host_offline: false,
                approval_required: true,
            });
        }
        let had_session = self.mux.has_session();
        let (resumed, resend) = self.mux.accept(&reply);
        if !resumed && (had_session || !self.mux.resumable()) {
            self.close_all_streams();
        }
        link.resend = resend;
        self.update_window();
        Ok(link)
    }

    fn close_all_streams(&mut self) {
        for (_, s) in self.streams.drain() {
            s.abort.cancel();
        }
    }

    /// Whether a local reader is behind and still reading (see `HOLD_ACK_ABOVE`).
    fn holds_ack(&mut self) -> bool {
        let mut any = false;
        for s in self.streams.values_mut() {
            let behind = s.pending.load(SeqCst) > HOLD_ACK_ABOVE && s.idle() < READER_STALL;
            any |= s.hold.holds(behind);
        }
        any
    }

    fn update_window(&self) {
        let open = !self.mux.over_window();
        self.window.send_if_modified(|v| {
            let changed = *v != open;
            *v = open;
            changed
        });
    }

    async fn run(mut self, first: Link) {
        let mut link = Some(first);
        let mut auth_failures = 0u32;
        loop {
            let mut worked = false;
            if let Some(mut l) = link.take() {
                let started = Instant::now();
                match self.serve(&mut l).await {
                    End::Stop => {
                        let _ =
                            tokio::time::timeout(Duration::from_secs(1), l.ws.close(None)).await;
                        return;
                    }
                    End::Dropped { host_offline } => {
                        self.host_offline = host_offline;
                        if started.elapsed() >= STABLE_AFTER {
                            self.backoff.reset();
                            self.backoff.link_up();
                            self.backoff.link_lost();
                            worked = true;
                        }
                        let _ =
                            tokio::time::timeout(Duration::from_secs(1), l.ws.close(None)).await;
                        if !self.mux.resumable() {
                            self.close_all_streams();
                        }
                    }
                }
            }
            loop {
                let next = self.backoff.next(self.host_offline, random_unit());
                // A link that worked is replaced at once, as in Swift: the session resumes.
                let wait = if worked && self.backoff.failures() == 1 {
                    Duration::ZERO
                } else {
                    next
                };
                tokio::select! {
                    _ = self.cancel.cancelled() => return,
                    _ = tokio::time::sleep(wait) => {}
                }
                match self.establish().await {
                    Ok(l) => {
                        auth_failures = 0;
                        link = Some(l);
                        break;
                    }
                    Err(f) => {
                        self.host_offline = f.host_offline;
                        if f.approval_required {
                            tracing::warn!(
                                "device needs approval on the machine, closing the tunnel"
                            );
                            self.reason
                                .send_replace(Some(CloseReason::ApprovalRequired));
                            self.cancel.cancel();
                            return;
                        }
                        if matches!(f.err, ClientError::RootChanged) {
                            tracing::warn!("account root changed, closing the tunnel");
                            self.reason.send_replace(Some(CloseReason::RootChanged));
                            self.cancel.cancel();
                            return;
                        }
                        if matches!(f.err, ClientError::Unauthorized) {
                            auth_failures += 1;
                            if auth_failures >= MAX_AUTH_FAILURES {
                                tracing::warn!(
                                    "relay login refused repeatedly, closing the tunnel"
                                );
                                self.reason.send_replace(Some(CloseReason::AuthRefused));
                                self.cancel.cancel();
                                return;
                            }
                        }
                    }
                }
            }
        }
    }

    /// Serves one link until it drops or the tunnel stops.
    async fn serve(&mut self, link: &mut Link) -> End {
        let dropped = End::Dropped {
            host_offline: false,
        };
        for plain in std::mem::take(&mut link.resend) {
            if link.send_plain(&plain).await.is_err() {
                return dropped;
            }
        }
        // Frames received on an earlier link may still be unacknowledged.
        let mut ack_at = (self.mux.since_ack() > 0).then(|| Instant::now() + ACK_DELAY);
        let mut ping = tokio::time::interval(PING_EVERY);
        ping.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        ping.tick().await;
        let mut since_yield = 0usize;
        loop {
            if since_yield >= YIELD_EVERY {
                since_yield = 0;
                tokio::task::yield_now().await;
            }
            let ack_wait = async {
                match ack_at {
                    Some(t) => tokio::time::sleep_until(t).await,
                    None => std::future::pending().await,
                }
            };
            tokio::select! {
                _ = self.cancel.cancelled() => return End::Stop,
                msg = link.ws.next() => {
                    link.last_rx = Instant::now();
                    match msg {
                        Some(Ok(Message::Binary(ct))) => match link.noise.open(&ct) {
                            Ok(plain) => {
                                since_yield += plain.len();
                                link.bad_opens = 0;
                                if self.on_plain(link, &plain, &mut ack_at).await.is_err() {
                                    return dropped;
                                }
                            }
                            Err(_) => {
                                link.bad_opens += 1;
                                if link.bad_opens >= MAX_OPEN_FAILURES {
                                    tracing::warn!("relay channel dropped after repeated decrypt failures");
                                    return dropped;
                                }
                            }
                        },
                        Some(Ok(Message::Text(t))) => {
                            let v: Value = serde_json::from_str(&t).unwrap_or(Value::Null);
                            let kind = v["type"].as_str().unwrap_or("");
                            if kind == "host_offline" {
                                return End::Dropped { host_offline: true };
                            }
                            if kind == "error" || kind == "close" {
                                return dropped;
                            }
                        }
                        Some(Ok(Message::Close(_))) | None | Some(Err(_)) => return dropped,
                        Some(Ok(_)) => {}
                    }
                }
                cmd = self.cmd_rx.recv() => {
                    let Some(cmd) = cmd else { return End::Stop };
                    if self.on_cmd(link, cmd).await.is_err() {
                        return dropped;
                    }
                }
                _ = ack_wait => {
                    ack_at = None;
                    if self.holds_ack() {
                        ack_at = Some(Instant::now() + HOLD_POLL);
                    } else if self.mux.since_ack() > 0 {
                        let ack = self.mux.ack_frame();
                        if link.send_plain(&ack).await.is_err() {
                            return dropped;
                        }
                    }
                }
                _ = ping.tick() => {
                    if link.last_rx.elapsed() > SILENCE_LIMIT {
                        return dropped;
                    }
                    if link.ws.send(Message::Ping(Vec::new().into())).await.is_err() {
                        return dropped;
                    }
                }
            }
        }
    }

    /// A frame from the daemon. `Err` means the link must be dropped.
    async fn on_plain(
        &mut self,
        link: &mut Link,
        plain: &[u8],
        ack_at: &mut Option<Instant>,
    ) -> Result<(), ()> {
        match self.mux.incoming(plain) {
            Incoming::Ack => self.update_window(),
            Incoming::Ignored => {}
            Incoming::Frame { kind, stream, body } => {
                match kind {
                    FrameKind::Data => {
                        if let Some(s) = self.streams.get(&stream) {
                            s.pending.fetch_add(body.len(), SeqCst);
                            if s.writer.send(body).is_err() {
                                s.abort.cancel();
                                self.streams.remove(&stream);
                            }
                        }
                        // A local reader that does not keep up loses its stream, alone; the
                        // session and the other streams carry on, and the frames still count
                        // toward the session ACK.
                        let pendings: Vec<(u32, usize)> = self
                            .streams
                            .iter()
                            .map(|(id, s)| (*id, s.pending.load(SeqCst)))
                            .collect();
                        if let Some(victim) = inbound_victim(
                            &pendings,
                            stream,
                            INBOUND_PER_STREAM.load(SeqCst),
                            INBOUND_TOTAL.load(SeqCst),
                        ) {
                            if let Some(s) = self.streams.remove(&victim) {
                                tracing::warn!(
                                    pending = s.pending.load(SeqCst),
                                    idle_ms = s.idle().as_millis() as u64,
                                    "tunnel stream closed: its local reader is too slow"
                                );
                                s.abort.cancel();
                            }
                            self.send_frame(link, victim, FrameKind::Close, &[]).await?;
                        }
                    }
                    FrameKind::Close => {
                        if let Some(s) = self.streams.remove(&stream) {
                            s.reader.cancel();
                        }
                    }
                    // OPEN and CONTROL are not sent to a device; unknown kinds are ignored.
                    _ => {}
                }
                if self.holds_ack() {
                    ack_at.get_or_insert(Instant::now() + HOLD_POLL);
                } else if self.mux.since_ack() >= ACK_EVERY {
                    let ack = self.mux.ack_frame();
                    *ack_at = None;
                    link.send_plain(&ack).await?;
                } else if self.mux.since_ack() > 0 && ack_at.is_none() {
                    *ack_at = Some(Instant::now() + ACK_DELAY);
                }
            }
        }
        Ok(())
    }

    async fn send_frame(
        &mut self,
        link: &mut Link,
        sid: u32,
        kind: FrameKind,
        body: &[u8],
    ) -> Result<(), ()> {
        let plain = self.mux.outgoing(sid, kind, body);
        self.update_window();
        link.send_plain(&plain).await
    }

    async fn on_cmd(&mut self, link: &mut Link, cmd: Cmd) -> Result<(), ()> {
        match cmd {
            Cmd::Open { read, write, head } => {
                let sid = self.next_sid;
                self.next_sid = self.next_sid.wrapping_add(2);
                let (tx, rx) = mpsc::unbounded_channel();
                let abort = self.cancel.child_token();
                let reader = abort.child_token();
                let pending = Arc::new(AtomicUsize::new(0));
                let took = Arc::new(Mutex::new(Instant::now()));
                self.streams.insert(
                    sid,
                    Stream {
                        writer: tx,
                        pending: Arc::clone(&pending),
                        took: Arc::clone(&took),
                        reader: reader.clone(),
                        abort: abort.clone(),
                        hold: Hold::of_request(&head),
                    },
                );
                tokio::spawn(writer_task(write, rx, pending, took, abort));
                tokio::spawn(reader_task(
                    sid,
                    read,
                    self.cmd_tx.clone(),
                    self.window.subscribe(),
                    reader,
                ));
                self.send_frame(link, sid, FrameKind::Open, &[]).await?;
                for part in head.chunks(MAX_DATA_BODY.min(CHUNK)) {
                    self.send_frame(link, sid, FrameKind::Data, part).await?;
                }
            }
            Cmd::Data(sid, body) => {
                if self.streams.contains_key(&sid) {
                    self.send_frame(link, sid, FrameKind::Data, &body).await?;
                }
            }
            Cmd::Close(sid) => {
                // The daemon answers with its own CLOSE once its side is done; until then the
                // stream still receives.
                if self.streams.contains_key(&sid) {
                    self.send_frame(link, sid, FrameKind::Close, &[]).await?;
                }
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// K4: a slow reader of pictures does not hold the calls for as long as pictures come.
    #[tokio::test(start_paused = true)]
    async fn a_slow_socket_holds_the_acks_for_a_short_time_only() {
        const UPGRADE: &[u8] = b"GET /api/desktop/stream HTTP/1.1\r\nUpgrade: websocket\r\n\r\n";
        let held_in = async |head: &[u8], seconds: u64| {
            let mut hold = Hold::of_request(head);
            let mut held = 0;
            for i in 0..seconds * 100 {
                // It catches up now and then, and falls behind again.
                held += u64::from(hold.holds(i % 50 != 0));
                tokio::time::advance(HOLD_POLL).await;
            }
            held * 10
        };
        let ms = held_in(UPGRADE, 29).await;
        assert!((1_500..=2_100).contains(&ms), "{ms}");
        // The next window gives it as much again, no more.
        let ms = held_in(UPGRADE, 59).await;
        assert!((3_000..=4_200).contains(&ms), "{ms}");
        for free in [
            &b"GET /api/assets/a HTTP/1.1\r\nHost: x\r\n\r\n"[..],
            b"GET /ws-json?stream_deltas=1 HTTP/1.1\r\nupgrade: websocket\r\n\r\n",
        ] {
            assert!(held_in(free, 29).await > 25_000);
        }
    }

    #[test]
    fn inbound_limits_only_go_down() {
        // Only this test touches the process-wide caps in the lib's unit tests.
        set_inbound_limits(1 << 20, 2 << 20);
        assert_eq!(inbound_limits(), (1 << 20, 2 << 20));
        set_inbound_limits(usize::MAX, usize::MAX);
        assert_eq!(inbound_limits(), (MAX_INBOUND_PENDING, MAX_INBOUND_TOTAL));
    }

    #[test]
    fn secret_header_is_required_checked_and_stripped() {
        let ok = b"GET /api/shell HTTP/1.1\r\nhost: x\r\nX-Fondation-Bridge: s3cret\r\naccept: */*\r\n\r\nBODY";
        let out = check_and_strip(ok, "s3cret").unwrap();
        assert_eq!(
            out,
            b"GET /api/shell HTTP/1.1\r\nhost: x\r\naccept: */*\r\n\r\nBODY".to_vec()
        );
        assert!(
            !String::from_utf8_lossy(&out)
                .to_lowercase()
                .contains("bridge")
        );
        assert!(check_and_strip(ok, "other").is_none());
        assert!(check_and_strip(ok, "s3cre").is_none());
        let none = b"GET / HTTP/1.1\r\nhost: x\r\n\r\n";
        assert!(check_and_strip(none, "s3cret").is_none());
        // The secret in a body or in the request line does not count.
        let body = b"POST / HTTP/1.1\r\nhost: x\r\n\r\nx-fondation-bridge: s3cret\r\n";
        assert!(check_and_strip(body, "s3cret").is_none());
        let line = b"GET /x-fondation-bridge:s3cret HTTP/1.1\r\n\r\n";
        assert!(check_and_strip(line, "s3cret").is_none());
        // An incomplete head is not accepted.
        assert!(
            check_and_strip(
                b"GET / HTTP/1.1\r\nx-fondation-bridge: s3cret\r\n",
                "s3cret"
            )
            .is_none()
        );
    }

    #[test]
    fn inbound_victims() {
        let (per, total) = (10, 30);
        // Under both limits: nobody.
        assert_eq!(inbound_victim(&[(1, 5), (3, 5)], 1, per, total), None);
        // The stream that got the bytes is over its own limit: it goes, whatever the total.
        assert_eq!(inbound_victim(&[(1, 11), (3, 1)], 1, per, total), Some(1));
        // Over the total with every stream within its limit: the largest goes, even if it is
        // not the one that just received.
        assert_eq!(
            inbound_victim(&[(1, 9), (3, 10), (5, 9), (7, 4)], 7, per, total),
            Some(3)
        );
        // Exactly at the limits is still fine.
        assert_eq!(
            inbound_victim(&[(1, 10), (3, 10), (5, 10)], 5, per, total),
            None
        );
    }

    #[test]
    fn constant_time_compare_agrees_with_equality() {
        assert!(ct_eq(b"", b""));
        assert!(ct_eq(b"abc", b"abc"));
        assert!(!ct_eq(b"abc", b"abd"));
        assert!(!ct_eq(b"abc", b"ab"));
        assert!(!ct_eq(b"ab", b"abc"));
        assert!(!ct_eq(b"abc", b""));
    }

    #[test]
    fn relay_codes_are_clipped_before_reaching_error_text() {
        let f = relay_refusal(
            r#"{"type":"error","code":"evil\u0000\n<script>aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}"#,
        );
        let ClientError::Network { detail } = f.err else {
            panic!()
        };
        assert!(
            detail.is_ascii() && !detail.contains('<') && detail.len() < 80,
            "{detail}"
        );
    }

    #[test]
    fn relay_url_follows_the_scheme() {
        assert_eq!(
            relay_url("https://a.example/", "host_1"),
            "wss://a.example/v1/relay/connect?host=host_1"
        );
        assert_eq!(
            relay_url("http://127.0.0.1:9", "host_1"),
            "ws://127.0.0.1:9/v1/relay/connect?host=host_1"
        );
    }

    #[test]
    fn relay_refusals_map_to_errors() {
        let off = relay_refusal(r#"{"type":"error","code":"host_offline"}"#);
        assert!(off.host_offline);
        let auth = relay_refusal(r#"{"type":"error","code":"auth_invalid"}"#);
        assert!(matches!(auth.err, ClientError::Unauthorized));
        let many = relay_refusal(r#"{"type":"error","code":"too_many_connections"}"#);
        assert!(matches!(many.err, ClientError::Network { .. }));
        assert!(matches!(
            relay_refusal("not json").err,
            ClientError::Network { .. }
        ));
    }
}
