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

use std::collections::HashMap;
use std::future::Future;
use std::net::SocketAddr;
use std::pin::Pin;
use std::sync::Arc;
use std::time::Duration;

use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::tcp::{OwnedReadHalf, OwnedWriteHalf};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{mpsc, watch};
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
const STABLE_AFTER: Duration = Duration::from_secs(10);
/// Dial failures with a refused login after which the tunnel gives up.
const MAX_AUTH_FAILURES: u32 = 5;
const HEAD_LIMIT: usize = 16 * 1024;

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

/// Handle of a running tunnel. Dropping it closes the listener, every stream and the relay link.
pub(crate) struct Tunnel {
    addr: SocketAddr,
    secret: String,
    cancel: CancellationToken,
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
        let cancel = CancellationToken::new();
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
            backoff: Backoff::default(),
            host_offline: false,
        };
        let link = actor.establish().await.map_err(|f| f.err)?;
        let listener =
            TcpListener::bind("127.0.0.1:0")
                .await
                .map_err(|e| ClientError::Network {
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
        })
    }

    pub fn port(&self) -> u16 {
        self.addr.port()
    }

    pub fn secret(&self) -> &str {
        &self.secret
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

/// Whether `head` (the start of an HTTP request) carries the bridge secret header.
pub(crate) fn head_has_secret(head: &[u8], secret: &str) -> bool {
    let end = head
        .windows(4)
        .position(|w| w == b"\r\n\r\n")
        .map_or(head.len(), |p| p + 2);
    let text = String::from_utf8_lossy(&head[..end]);
    text.split("\r\n").skip(1).any(|line| {
        line.split_once(':').is_some_and(|(name, value)| {
            name.trim().eq_ignore_ascii_case(BRIDGE_HEADER) && value.trim() == secret
        })
    })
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
            return head_has_secret(&head, secret).then_some(head);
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
    loop {
        let accepted = tokio::select! {
            _ = cancel.cancelled() => return,
            a = listener.accept() => a,
        };
        let Ok((mut tcp, _)) = accepted else {
            tokio::time::sleep(Duration::from_millis(50)).await;
            continue;
        };
        let _ = tcp.set_nodelay(true);
        let secret = secret.clone();
        let cmd_tx = cmd_tx.clone();
        tokio::spawn(async move {
            let head = tokio::time::timeout(Duration::from_secs(5), read_head(&mut tcp, &secret))
                .await
                .ok()
                .flatten();
            let Some(head) = head else { return };
            let (read, write) = tcp.into_split();
            let _ = cmd_tx.send(Cmd::Open { read, write, head }).await;
        });
    }
}

async fn writer_task(mut wr: OwnedWriteHalf, mut rx: mpsc::UnboundedReceiver<Vec<u8>>) {
    while let Some(chunk) = rx.recv().await {
        if wr.write_all(&chunk).await.is_err() {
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
}

impl DialFail {
    fn net(detail: &str) -> Self {
        Self {
            err: ClientError::Network {
                detail: detail.to_string(),
            },
            host_offline: false,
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

/// Reads a relay error text (`{"type":"error","code":..}` or `{"type":"host_offline"}`).
fn relay_refusal(text: &str) -> DialFail {
    let v: Value = serde_json::from_str(text).unwrap_or(Value::Null);
    let kind = v["type"].as_str().unwrap_or("");
    let code = v["code"].as_str().unwrap_or("");
    if kind == "host_offline" || code == "host_offline" {
        return DialFail {
            err: ClientError::Network {
                detail: "the machine is offline".into(),
            },
            host_offline: true,
        };
    }
    match code {
        "auth_invalid" => DialFail {
            err: ClientError::Unauthorized,
            host_offline: false,
        },
        "" => DialFail::net("relay login failed"),
        c => DialFail {
            err: ClientError::Network {
                detail: format!("relay refused the connection: {c}"),
            },
            host_offline: false,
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
    })?;
    let hello = serde_json::to_vec(&mux.hello()).unwrap_or_default();
    let m1 = init.write_hello(&hello).map_err(|err| DialFail {
        err,
        host_offline: false,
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
    /// Stops the local reader (the daemon closed the stream, or the session is gone).
    reader: CancellationToken,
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
}

enum End {
    Stop,
    Dropped { host_offline: bool },
}

impl Actor {
    /// One dial plus the mux bookkeeping of its reply. A session the daemon no longer knows ends
    /// every local stream.
    async fn establish(&mut self) -> Result<Link, DialFail> {
        let (mut link, reply) = dial(&self.params, &self.mux).await?;
        if reply["status"] == "approval_required" {
            let code = reply["code"].as_str().unwrap_or("");
            return Err(DialFail {
                err: ClientError::Server {
                    code: 403,
                    message: format!("this device must be approved on the machine (code {code})"),
                },
                host_offline: false,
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
            s.reader.cancel();
        }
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
                let wait = self.backoff.next(self.host_offline, random_unit());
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
                        if matches!(f.err, ClientError::Unauthorized) {
                            auth_failures += 1;
                            if auth_failures >= MAX_AUTH_FAILURES {
                                tracing::warn!(
                                    "relay login refused repeatedly, closing the tunnel"
                                );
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
        let mut ack_at: Option<Instant> = None;
        let mut ping = tokio::time::interval(PING_EVERY);
        ping.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        ping.tick().await;
        loop {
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
                    if self.mux.since_ack() > 0 {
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
                        if let Some(s) = self.streams.get(&stream)
                            && s.writer.send(body).is_err()
                        {
                            self.streams.remove(&stream);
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
                if self.mux.since_ack() >= ACK_EVERY {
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
                let reader = self.cancel.child_token();
                self.streams.insert(
                    sid,
                    Stream {
                        writer: tx,
                        reader: reader.clone(),
                    },
                );
                tokio::spawn(writer_task(write, rx));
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

    #[test]
    fn secret_header_is_required_in_the_request_head() {
        let ok = b"GET /api/shell HTTP/1.1\r\nhost: x\r\nX-Fondation-Bridge: s3cret\r\n\r\n";
        assert!(head_has_secret(ok, "s3cret"));
        assert!(!head_has_secret(ok, "other"));
        let none = b"GET / HTTP/1.1\r\nhost: x\r\n\r\n";
        assert!(!head_has_secret(none, "s3cret"));
        // The secret in a body or in the request line does not count.
        let body = b"POST / HTTP/1.1\r\nhost: x\r\n\r\nx-fondation-bridge: s3cret\r\n";
        assert!(!head_has_secret(body, "s3cret"));
        let line = b"GET /x-fondation-bridge:s3cret HTTP/1.1\r\n\r\n";
        assert!(!head_has_secret(line, "s3cret"));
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
