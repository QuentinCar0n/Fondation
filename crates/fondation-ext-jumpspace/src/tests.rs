//! Remote desktop tests (spec section 10): the routes served on a loopback port, a fake helper
//! on a temporary Unix socket, and the pure parts (input validation, frame gate, defaults).

use std::net::SocketAddr;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};

use axum::body::{Body, Bytes};
use axum::http::{Request, StatusCode};
use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpStream, UnixListener};
use tokio::sync::mpsc;
use tokio_tungstenite::tungstenite::Message as WsMessage;
use tokio_tungstenite::{MaybeTlsStream, WebSocketStream};
use tower::ServiceExt;

use super::hub::{Desktop, DesktopConfig, HelperLauncher};
use super::protocol::*;
use super::settings::{self, AllowedDevice, Settings, SettingsPatch};
use super::*;
use fondation_stream::Packet;

const TOKEN: &str = "0123456789abcdef";
const WAIT: Duration = Duration::from_secs(3);

type Ws = WebSocketStream<MaybeTlsStream<TcpStream>>;

struct CountingLauncher(Arc<AtomicUsize>);

impl HelperLauncher for CountingLauncher {
    fn launch(&self) {
        self.0.fetch_add(1, Ordering::SeqCst);
    }
}

/// How the fake helper answers `consent`.
#[derive(Clone, Copy)]
enum Consent {
    Grant,
    /// Granted with "Always allow".
    Always,
    Deny,
    /// No answer: the test sends the event itself, or lets it time out.
    Manual,
}

/// Stands in for `FondationComputerHelper.app` on `<tmp>/desktop.sock`: checks the hello token,
/// answers with a hello event, records every command and writes the packets the test gives it.
struct FakeHelper {
    cmds: mpsc::UnboundedReceiver<Value>,
    out: mpsc::UnboundedSender<Vec<u8>>,
    connections: Arc<AtomicUsize>,
}

fn packet(kind: u8, payload: &[u8]) -> Vec<u8> {
    let mut b = vec![kind];
    b.extend_from_slice(&(payload.len() as u32).to_be_bytes());
    b.extend_from_slice(payload);
    b
}

fn event(v: Value) -> Vec<u8> {
    packet(6, v.to_string().as_bytes())
}

fn frame(key: bool, nal: &[u8]) -> Vec<u8> {
    let mut p = vec![u8::from(key)];
    p.extend_from_slice(&123_456u64.to_be_bytes());
    p.extend_from_slice(&(nal.len() as u32).to_be_bytes());
    p.extend_from_slice(nal);
    packet(2, &p)
}

fn spawn_helper(path: &std::path::Path, consent: Consent, screen: bool) -> FakeHelper {
    let listener = UnixListener::bind(path).unwrap();
    let (cmd_tx, cmds) = mpsc::unbounded_channel::<Value>();
    let (out, out_rx) = mpsc::unbounded_channel::<Vec<u8>>();
    let out_rx = Arc::new(tokio::sync::Mutex::new(out_rx));
    let connections = Arc::new(AtomicUsize::new(0));
    let conns = Arc::clone(&connections);
    tokio::spawn(async move {
        while let Ok((stream, _)) = listener.accept().await {
            conns.fetch_add(1, Ordering::SeqCst);
            let cmd_tx = cmd_tx.clone();
            let out_rx = Arc::clone(&out_rx);
            tokio::spawn(async move {
                let (r, mut w) = stream.into_split();
                let mut lines = BufReader::new(r).lines();
                let Ok(Some(first)) = lines.next_line().await else {
                    return;
                };
                let hello: Value = serde_json::from_str(&first).unwrap();
                let _ = cmd_tx.send(hello.clone());
                if hello["type"] != "hello" || hello["token"] != TOKEN || hello["version"] != 1 {
                    return;
                }
                let hi = json!({
                    "type": "hello", "version": 1,
                    "permissions": { "screenRecording": screen, "accessibility": true },
                    "displays": [
                        { "id": 7, "name": "Studio", "width": 5120, "height": 2880, "main": false },
                        { "id": 1, "name": "Built-in", "width": 3024, "height": 1964, "main": true },
                    ],
                });
                if w.write_all(&event(hi)).await.is_err() {
                    return;
                }
                let mut out_rx = out_rx.lock().await;
                loop {
                    tokio::select! {
                        line = lines.next_line() => {
                            let Ok(Some(line)) = line else { return };
                            let v: Value = serde_json::from_str(&line).unwrap();
                            if v["type"] == "consent" {
                                let answer = match consent {
                                    Consent::Grant => Some((true, false)),
                                    Consent::Always => Some((true, true)),
                                    Consent::Deny => Some((false, false)),
                                    Consent::Manual => None,
                                };
                                if let Some((granted, always)) = answer {
                                    let e = json!({
                                        "type": "consent", "session": v["session"], "granted": granted,
                                        "always": always,
                                    });
                                    let _ = w.write_all(&event(e)).await;
                                }
                            }
                            let _ = cmd_tx.send(v);
                        }
                        bytes = out_rx.recv() => {
                            let Some(bytes) = bytes else { return };
                            if w.write_all(&bytes).await.is_err() {
                                return;
                            }
                        }
                    }
                }
            });
        }
    });
    FakeHelper {
        cmds,
        out,
        connections,
    }
}

impl FakeHelper {
    /// The next command of type `ty`, skipping the others.
    async fn expect(&mut self, ty: &str) -> Value {
        let deadline = Instant::now() + WAIT;
        loop {
            let left = deadline.saturating_duration_since(Instant::now());
            match tokio::time::timeout(left, self.cmds.recv()).await {
                Ok(Some(v)) if v["type"] == ty => return v,
                Ok(Some(_)) => {}
                _ => panic!("helper never got a `{ty}` command"),
            }
        }
    }

    /// Every command received within `d`.
    async fn drain(&mut self, d: Duration) -> Vec<Value> {
        let mut v = Vec::new();
        while let Ok(Some(c)) = tokio::time::timeout(d, self.cmds.recv()).await {
            v.push(c);
        }
        v
    }

    fn send(&self, bytes: Vec<u8>) {
        self.out.send(bytes).unwrap();
    }
}

struct Harness {
    _dir: tempfile::TempDir,
    addr: SocketAddr,
    launches: Arc<AtomicUsize>,
    desk: Arc<Desktop>,
}

/// How the harness's requests arrive: from the Mac app (with the API token), from another
/// local process without the token, or through the Connect tunnel (with the paired device the
/// tunnel listener found, or none).
#[derive(Clone, Copy, PartialEq)]
enum Path {
    Local,
    LocalNoToken,
    Tunnel(Option<(&'static str, &'static str)>),
}

struct Opts {
    enabled: bool,
    ask: bool,
    path: Path,
    devices: Vec<AllowedDevice>,
    token: &'static str,
    connect_wait: Duration,
    consent_timeout: Duration,
    /// What the account's device list age reads (`None`: never pulled).
    device_list_age: Option<i64>,
}

impl Default for Opts {
    fn default() -> Self {
        Opts {
            enabled: true,
            ask: false,
            path: Path::Local,
            devices: Vec::new(),
            token: TOKEN,
            connect_wait: Duration::from_secs(2),
            consent_timeout: Duration::from_secs(5),
            device_list_age: Some(60_000),
        }
    }
}

async fn harness(o: Opts) -> Harness {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("computer.token"), format!("{}\n", o.token)).unwrap();
    settings::save(
        dir.path(),
        &Settings {
            enabled: o.enabled,
            ask_each_time: o.ask,
            devices: o.devices.clone(),
        },
    )
    .unwrap();
    let launches = Arc::new(AtomicUsize::new(0));
    let mut cfg = DesktopConfig::for_data_dir(dir.path());
    cfg.launcher = Arc::new(CountingLauncher(Arc::clone(&launches)));
    cfg.connect_wait = o.connect_wait;
    cfg.consent_timeout = o.consent_timeout;
    let age = o.device_list_age;
    cfg.device_list_age = Arc::new(move |_| age);
    let desk = Desktop::new(cfg);
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let mut app = desktop_routes(Arc::clone(&desk));
    match o.path {
        Path::Local => {
            app = app.layer(axum::middleware::from_fn(
                fondation_runtime::server::local_guard::assume_token,
            ));
        }
        Path::LocalNoToken => {
            // The real guard on loopback, and no `Authorization` header.
            let guard = Arc::new(fondation_runtime::server::local_guard::Guard::for_data_dir(
                dir.path(),
            ));
            app = app.layer(axum::middleware::from_fn_with_state(
                guard,
                fondation_runtime::server::local_guard::enforce,
            ));
        }
        Path::Tunnel(_) => {}
    }
    if let Path::Tunnel(device) = o.path {
        // As `cloud_relay`'s tunnel listener: the guard, the tunnel mark, the device.
        let guard = Arc::new(fondation_runtime::server::local_guard::Guard::for_data_dir(
            dir.path(),
        ));
        app = app
            .layer(axum::middleware::from_fn_with_state(
                guard,
                fondation_runtime::server::local_guard::enforce,
            ))
            .layer(axum::middleware::from_fn(
                fondation_runtime::server::local_guard::mark_tunnel,
            ));
        if let Some((id, name)) = device {
            app = app.layer(axum::Extension(
                fondation_runtime::server::local_guard::TunnelDevice {
                    id: id.into(),
                    name: name.into(),
                    platform: "ios".into(),
                },
            ));
        }
    }
    tokio::spawn(async move {
        let _ = axum::serve(listener, app).await;
    });
    Harness {
        _dir: dir,
        addr,
        launches,
        desk,
    }
}

impl Harness {
    fn socket(&self) -> std::path::PathBuf {
        self._dir.path().join("desktop.sock")
    }

    fn helper(&self, consent: Consent) -> FakeHelper {
        spawn_helper(&self.socket(), consent, true)
    }

    /// SEC1: the WebSocket upgrade of a local process without the token gets 401.
    async fn local_viewer_is_refused(&self, query: &str) {
        let url = format!("ws://{}/api/desktop/stream?{query}", self.addr);
        match tokio_tungstenite::connect_async(url).await {
            Err(tokio_tungstenite::tungstenite::Error::Http(r)) => {
                assert_eq!(r.status(), StatusCode::UNAUTHORIZED);
            }
            other => panic!("expected 401, got {:?}", other.map(|_| ())),
        }
    }

    async fn viewer(&self, query: &str) -> Ws {
        let url = format!("ws://{}/api/desktop/stream?{query}", self.addr);
        let (ws, _) = tokio_tungstenite::connect_async(url).await.unwrap();
        ws
    }

    async fn http(&self, method: &str, path: &str, body: Option<Value>) -> (StatusCode, Value) {
        let mut stream = TcpStream::connect(self.addr).await.unwrap();
        let body = body.map(|b| b.to_string()).unwrap_or_default();
        let req = format!(
            "{method} {path} HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\n\
             Content-Length: {}\r\nConnection: close\r\n\r\n{body}",
            body.len()
        );
        stream.write_all(req.as_bytes()).await.unwrap();
        let mut raw = Vec::new();
        tokio::io::AsyncReadExt::read_to_end(&mut stream, &mut raw)
            .await
            .unwrap();
        let text = String::from_utf8_lossy(&raw);
        let code: u16 = text[9..12].parse().unwrap();
        let json = text
            .split_once("\r\n\r\n")
            .and_then(|(_, b)| serde_json::from_str(b).ok())
            .unwrap_or(Value::Null);
        (StatusCode::from_u16(code).unwrap(), json)
    }
}

#[derive(Debug)]
enum In {
    Text(Value),
    Binary(Vec<u8>),
    Closed,
}

async fn next(ws: &mut Ws) -> In {
    loop {
        match tokio::time::timeout(WAIT, ws.next()).await {
            Ok(Some(Ok(WsMessage::Text(t)))) => return In::Text(serde_json::from_str(&t).unwrap()),
            Ok(Some(Ok(WsMessage::Binary(b)))) => return In::Binary(b.to_vec()),
            Ok(Some(Ok(WsMessage::Close(_)))) | Ok(None) | Ok(Some(Err(_))) => return In::Closed,
            Ok(Some(Ok(_))) => {}
            Err(_) => panic!("viewer got nothing"),
        }
    }
}

async fn next_text(ws: &mut Ws) -> Value {
    match next(ws).await {
        In::Text(v) => v,
        other => panic!("expected text, got {other:?}"),
    }
}

async fn next_binary(ws: &mut Ws) -> Vec<u8> {
    match next(ws).await {
        In::Binary(b) => b,
        other => panic!("expected binary, got {other:?}"),
    }
}

async fn expect_state(ws: &mut Ws, state: &str) -> Value {
    let v = next_text(ws).await;
    assert_eq!(v["type"], "state", "{v}");
    assert_eq!(v["state"], state, "{v}");
    v
}

async fn expect_closed(ws: &mut Ws) {
    assert!(matches!(next(ws).await, In::Closed));
}

/// Hello then `live` (no consent asked).
async fn join_live(h: &Harness, query: &str) -> Ws {
    let mut ws = h.viewer(query).await;
    let hello = next_text(&mut ws).await;
    assert_eq!(hello["type"], "hello", "{hello}");
    expect_state(&mut ws, "live").await;
    ws
}

async fn send_json(ws: &mut Ws, v: Value) {
    ws.send(WsMessage::Text(v.to_string().into()))
        .await
        .unwrap();
}

async fn wait_until(mut f: impl FnMut() -> bool) {
    let deadline = Instant::now() + WAIT;
    while !f() {
        assert!(Instant::now() < deadline, "condition never held");
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
}

// ── Settings ──

#[test]
fn settings_default_off_and_persist() {
    let dir = tempfile::tempdir().unwrap();
    let s = settings::load(dir.path());
    assert_eq!(
        s,
        Settings {
            enabled: false,
            ask_each_time: true,
            devices: vec![],
        }
    );
    let desk = Desktop::new(DesktopConfig::for_data_dir(dir.path()));
    let new = desk
        .update_settings(SettingsPatch {
            enabled: Some(true),
            ..Default::default()
        })
        .unwrap();
    assert!(new.enabled && new.ask_each_time);
    let raw: Value =
        serde_json::from_slice(&std::fs::read(dir.path().join("desktop.json")).unwrap()).unwrap();
    assert_eq!(
        raw,
        json!({ "enabled": true, "ask_each_time": true, "devices": [] })
    );
    // A new daemon reads it back; a broken file falls back to the defaults.
    let again = Desktop::new(DesktopConfig::for_data_dir(dir.path()));
    assert!(again.settings().enabled);
    std::fs::write(dir.path().join("desktop.json"), b"{nope").unwrap();
    assert_eq!(settings::load(dir.path()), Settings::default());
    // No temporary file is left behind.
    let names: Vec<_> = std::fs::read_dir(dir.path())
        .unwrap()
        .map(|e| e.unwrap().file_name())
        .collect();
    assert_eq!(names.len(), 1, "{names:?}");
}

#[tokio::test]
async fn settings_are_refused_through_the_tunnel_and_without_the_token() {
    let dir = tempfile::tempdir().unwrap();
    let desk = Desktop::new(DesktopConfig::for_data_dir(dir.path()));
    let guard = Arc::new(fondation_runtime::server::local_guard::Guard::for_data_dir(
        dir.path(),
    ));
    let guarded = |tunnel: bool| {
        let r = desktop_routes(Arc::clone(&desk)).layer(axum::middleware::from_fn_with_state(
            Arc::clone(&guard),
            fondation_runtime::server::local_guard::enforce,
        ));
        if tunnel {
            r.layer(axum::middleware::from_fn(
                fondation_runtime::server::local_guard::mark_tunnel,
            ))
        } else {
            r
        }
    };
    let api_token = fondation_runtime::server::local_guard::ensure_token(dir.path()).unwrap();
    let put = |token: Option<&str>| {
        let mut b = Request::builder()
            .method("PUT")
            .uri("/api/desktop/settings")
            .header("host", "127.0.0.1")
            .header("content-type", "application/json");
        if let Some(t) = token {
            b = b.header("authorization", format!("Bearer {t}"));
        }
        b.body(Body::from(r#"{"enabled":true}"#)).unwrap()
    };
    let resp = guarded(true).oneshot(put(None)).await.unwrap();
    assert_eq!(resp.status(), StatusCode::FORBIDDEN);
    assert!(!desk.settings().enabled);
    assert!(!dir.path().join("desktop.json").exists());
    // A local process without the API token cannot turn it on either.
    let resp = guarded(false).oneshot(put(None)).await.unwrap();
    assert_eq!(resp.status(), StatusCode::UNAUTHORIZED);
    assert!(!desk.settings().enabled);
    assert!(!dir.path().join("desktop.json").exists());
    // The Mac app, with the token, goes through.
    let resp = guarded(false).oneshot(put(Some(&api_token))).await.unwrap();
    assert_eq!(resp.status(), StatusCode::OK);
    let body = axum::body::to_bytes(resp.into_body(), 1 << 16)
        .await
        .unwrap();
    let v: Value = serde_json::from_slice(&body).unwrap();
    assert_eq!(
        v,
        json!({ "enabled": true, "ask_each_time": true, "devices": [] })
    );
    assert!(desk.settings().enabled);
}

// ── Stream ──

#[tokio::test]
async fn disabled_stream_closes_with_disabled() {
    let h = harness(Opts {
        enabled: false,
        ..Opts::default()
    })
    .await;
    let mut ws = h.viewer("device=iPad").await;
    expect_state(&mut ws, "disabled").await;
    expect_closed(&mut ws).await;
    let (code, status) = h.http("GET", "/api/desktop/status", None).await;
    assert_eq!(code, StatusCode::OK);
    assert_eq!(status["enabled"], false);
    assert_eq!(status["helper"], "not_running");
    assert_eq!(status["permissions"], Value::Null);
}

#[tokio::test]
async fn hello_carries_the_token_and_status_shows_the_helper() {
    let h = harness(Opts::default()).await;
    let mut helper = h.helper(Consent::Grant);
    let mut ws = h.viewer("device=Alex%27s%20iPad").await;
    let hello = helper.expect("hello").await;
    assert_eq!(
        hello,
        json!({ "type": "hello", "version": 1, "token": TOKEN })
    );
    let hi = next_text(&mut ws).await;
    assert_eq!(hi["type"], "hello");
    assert_eq!(hi["display"], 1, "the main display: {hi}");
    assert_eq!(hi["displays"].as_array().unwrap().len(), 2);
    expect_state(&mut ws, "live").await;
    let (_, status) = h.http("GET", "/api/desktop/status", None).await;
    assert_eq!(status["helper"], "connected");
    assert_eq!(status["permissions"]["screenRecording"], true);
    let sessions = status["sessions"].as_array().unwrap();
    assert_eq!(sessions.len(), 1);
    assert_eq!(sessions[0]["device"], "Alex's iPad");
    assert_eq!(sessions[0]["via"], "token");
    assert!(sessions[0]["since_ms"].as_u64().unwrap() > 0);
    assert_eq!(h.launches.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn a_wrong_token_is_refused_and_the_viewer_gets_unavailable() {
    let h = harness(Opts {
        token: "not-the-token",
        ..Opts::default()
    })
    .await;
    let mut helper = h.helper(Consent::Grant);
    let mut ws = h.viewer("").await;
    assert_eq!(helper.expect("hello").await["token"], "not-the-token");
    expect_state(&mut ws, "unavailable").await;
    expect_closed(&mut ws).await;
    let (_, status) = h.http("GET", "/api/desktop/status", None).await;
    assert_eq!(status["helper"], "unavailable");
}

#[tokio::test]
async fn a_missing_socket_launches_the_helper_then_gives_up() {
    let h = harness(Opts {
        connect_wait: Duration::from_millis(400),
        ..Opts::default()
    })
    .await;
    let mut ws = h.viewer("").await;
    let v = expect_state(&mut ws, "unavailable").await;
    assert_eq!(v["message"], "The Mac helper is not running.");
    assert_eq!(h.launches.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn a_helper_started_late_is_picked_up_within_the_retry_window() {
    let h = harness(Opts::default()).await;
    let socket = h.socket();
    let launches = Arc::clone(&h.launches);
    let late = tokio::spawn(async move {
        wait_until(|| launches.load(Ordering::SeqCst) == 1).await;
        tokio::time::sleep(Duration::from_millis(300)).await;
        spawn_helper(&socket, Consent::Grant, true)
    });
    let ws = join_live(&h, "").await;
    let helper = late.await.unwrap();
    assert_eq!(helper.connections.load(Ordering::SeqCst), 1);
    drop(ws);
}

#[tokio::test]
async fn missing_screen_recording_closes_with_permission_missing() {
    let h = harness(Opts::default()).await;
    let _helper = spawn_helper(&h.socket(), Consent::Grant, false);
    let mut ws = h.viewer("").await;
    expect_state(&mut ws, "permission_missing").await;
    expect_closed(&mut ws).await;
}

#[tokio::test]
async fn consent_granted_goes_live_and_announces_the_session() {
    let h = harness(Opts {
        ask: true,
        ..Opts::default()
    })
    .await;
    let mut helper = h.helper(Consent::Grant);
    let mut ws = h.viewer("device=iPad").await;
    assert_eq!(next_text(&mut ws).await["type"], "hello");
    expect_state(&mut ws, "waiting_consent").await;
    expect_state(&mut ws, "live").await;
    let consent = helper.expect("consent").await;
    assert_eq!(consent["device"], "iPad");
    assert_eq!(consent["timeout_ms"], 5000);
    let session = consent["session"].as_str().unwrap().to_string();
    assert!(uuid::Uuid::parse_str(&session).is_ok());
    let sessions = helper.expect("sessions").await;
    assert_eq!(
        sessions["active"],
        json!([{ "session": session, "device": "iPad" }])
    );
    let start = helper.expect("start").await;
    assert_eq!(
        start,
        json!({
            "type": "start", "display": null, "fps": 60, "bitrate": 12_000_000,
            "scale": 1.0, "codec": "hevc",
        })
    );
    // Leaving ends the session: empty sessions, capture stopped.
    drop(ws);
    assert_eq!(helper.expect("sessions").await["active"], json!([]));
    helper.expect("stop").await;
}

#[tokio::test]
async fn consent_denied_closes_with_denied() {
    let h = harness(Opts {
        ask: true,
        ..Opts::default()
    })
    .await;
    let mut helper = h.helper(Consent::Deny);
    let mut ws = h.viewer("device=iPad").await;
    assert_eq!(next_text(&mut ws).await["type"], "hello");
    expect_state(&mut ws, "waiting_consent").await;
    expect_state(&mut ws, "denied").await;
    expect_closed(&mut ws).await;
    let rest = helper.drain(Duration::from_millis(200)).await;
    assert!(
        rest.iter()
            .all(|c| c["type"] != "start" && c["type"] != "sessions"),
        "{rest:?}"
    );
}

#[tokio::test]
async fn consent_without_an_answer_times_out_as_denied() {
    let h = harness(Opts {
        ask: true,
        consent_timeout: Duration::from_millis(200),
        ..Opts::default()
    })
    .await;
    let mut helper = h.helper(Consent::Manual);
    let mut ws = h.viewer("").await;
    assert_eq!(next_text(&mut ws).await["type"], "hello");
    let wait = expect_state(&mut ws, "waiting_consent").await;
    assert_eq!(wait["timeout_ms"], 200, "{wait}");
    assert_eq!(wait["remaining_ms"], 200, "{wait}");
    assert!(
        wait["mac"].as_str().is_some_and(|m| !m.is_empty()),
        "{wait}"
    );
    let consent = helper.expect("consent").await;
    assert_eq!(consent["timeout_ms"], 200);
    let v = expect_state(&mut ws, "denied").await;
    assert_eq!(v["reason"], "timeout", "{v}");
    assert_eq!(v["message"], super::hub::NO_ANSWER, "{v}");
    expect_closed(&mut ws).await;
    // The panel on the Mac closes, and the request is gone from the status.
    let cancel = helper.expect("consent_cancel").await;
    assert_eq!(cancel["session"], consent["session"]);
    wait_until(|| h.desk.status()["requests"] == json!([])).await;
}

#[tokio::test]
async fn viewers_share_one_capture_at_their_highest_rate() {
    let h = harness(Opts::default()).await;
    let mut helper = h.helper(Consent::Grant);
    let a = join_live(&h, "fps=20&bitrate=2000000&scale=0.5").await;
    let start = helper.expect("start").await;
    assert_eq!(
        (&start["fps"], &start["bitrate"], &start["scale"]),
        (&json!(20), &json!(2_000_000), &json!(0.5))
    );
    let mut b = join_live(&h, "fps=50&bitrate=1000000&scale=0.8").await;
    let rate = helper.expect("rate").await;
    assert_eq!(
        rate,
        json!({ "type": "rate", "fps": 50, "bitrate": 2_000_000, "scale": 0.8 })
    );
    // B lowers its frame rate: back to A's 20 fps at B's scale.
    send_json(
        &mut b,
        json!({ "type": "rate", "fps": 10, "bitrate": 500000, "scale": 0.8 }),
    )
    .await;
    let rate = helper.expect("rate").await;
    assert_eq!((&rate["fps"], &rate["scale"]), (&json!(20), &json!(0.8)));
    // B leaves: A's request alone.
    drop(b);
    let rate = helper.expect("rate").await;
    assert_eq!(
        rate,
        json!({ "type": "rate", "fps": 20, "bitrate": 2_000_000, "scale": 0.5 })
    );
    // A viewer that wants H.264 restarts the capture in H.264.
    let c = join_live(&h, "fps=20&bitrate=2000000&scale=0.5&codec=h264").await;
    assert_eq!(helper.expect("start").await["codec"], "h264");
    drop((a, c));
}

#[test]
fn peer_defaults_follow_the_path() {
    let t = initial_want(Via::Tunnel, None, None, None);
    assert_eq!((t.fps, t.bitrate, t.scale), (30, 4_000_000, 0.6));
    for via in [Via::Local, Via::Token] {
        let w = initial_want(via, None, None, None);
        assert_eq!((w.fps, w.bitrate, w.scale), (60, 12_000_000, 1.0));
    }
    let w = initial_want(Via::Tunnel, Some(500), Some(1), Some(0.0));
    assert_eq!((w.fps, w.bitrate, w.scale), (60, 400_000, 0.25));
    assert_eq!(Via::from_auth(None), Via::Local);
    assert_eq!(
        Via::from_auth(Some(
            fondation_runtime::server::local_guard::RequestAuth::Tunnel
        ))
        .as_str(),
        "tunnel"
    );
    assert_eq!(codec_of(Some("H264")), "h264");
    assert_eq!(codec_of(Some("vp9")), "hevc");
    assert_eq!(device_name(Some("  \u{7}iPad\n ")), "iPad");
    assert_eq!(device_name(None), "Unknown device");
    assert_eq!(device_name(Some(&"x".repeat(200))).len(), 64);
}

#[tokio::test]
async fn a_late_viewer_gets_the_format_first_then_a_keyframe() {
    let h = harness(Opts::default()).await;
    let mut helper = h.helper(Consent::Grant);
    let mut a = join_live(&h, "").await;
    helper.expect("start").await;
    helper.expect("keyframe").await;
    let format_payload = [2u8, 0x07, 0x80, 0x04, 0x38, 1, 0, 2, 0xAA, 0xBB];
    helper.send(packet(1, &format_payload));
    helper.send(frame(true, b"key-0"));
    let got = next_binary(&mut a).await;
    assert_eq!(got[0], 1);
    assert_eq!(&got[1..], &format_payload);
    let key = next_binary(&mut a).await;
    assert_eq!((key[0], key[1]), (2, 1));
    // B joins later: format replayed before anything else, then a keyframe asked for.
    let mut b = join_live(&h, "").await;
    let replay = next_binary(&mut b).await;
    assert_eq!(replay[0], 1);
    assert_eq!(&replay[1..], &format_payload);
    helper.expect("keyframe").await;
    // B skips deltas until that keyframe arrives.
    helper.send(frame(false, b"delta-1"));
    helper.send(frame(true, b"key-1"));
    let first = next_binary(&mut b).await;
    assert_eq!(
        (first[0], first[1]),
        (2, 1),
        "first frame for B is a keyframe"
    );
    drop(a);
}

#[tokio::test]
async fn cursor_positions_reach_the_viewer_even_while_it_waits_for_a_keyframe() {
    let h = harness(Opts::default()).await;
    let mut helper = h.helper(Consent::Grant);
    let mut a = join_live(&h, "").await;
    helper.expect("start").await;
    // No keyframe yet: a delta is held back, the cursor position is not.
    helper.send(frame(false, b"delta-0"));
    helper.send(packet(4, &[0x80, 0x00, 0x40, 0x00]));
    let got = next_binary(&mut a).await;
    assert_eq!(got, vec![4, 0x80, 0x00, 0x40, 0x00]);
    // A late viewer gets the last position right away (the cursor may not move again).
    let mut b = join_live(&h, "").await;
    let replay = next_binary(&mut b).await;
    assert_eq!(replay, vec![4, 0x80, 0x00, 0x40, 0x00]);
    drop(a);
}

#[test]
fn stale_frames_are_dropped_and_a_lagging_viewer_skips_to_a_keyframe() {
    let p = |kind: u8, key: bool, age_ms: u64| Packet {
        kind,
        data: Bytes::from(vec![u8::from(key), 0]),
        at: Instant::now() - Duration::from_millis(age_ms),
    };
    let mut g = Gate::default();
    // A new viewer waits for a keyframe; format and clipboard always pass.
    assert_eq!(g.admit(&p(2, false, 0)), Admit::Skip);
    assert_eq!(g.admit(&p(1, false, 0)), Admit::Send);
    assert_eq!(g.admit(&p(5, false, 0)), Admit::Send);
    assert_eq!(g.admit(&p(2, true, 0)), Admit::Send);
    assert_eq!(g.admit(&p(2, false, 0)), Admit::Send);
    // A frame older than 250 ms is never sent, keyframe or not, and asks for a keyframe.
    assert_eq!(g.admit(&p(2, false, 300)), Admit::SkipAndRequestKey);
    assert_eq!(g.admit(&p(2, false, 0)), Admit::Skip);
    assert_eq!(g.admit(&p(2, true, 300)), Admit::SkipAndRequestKey);
    assert_eq!(g.admit(&p(2, true, 10)), Admit::Send);
    // Lag: everything up to the next keyframe is dropped.
    g.lagged();
    assert_eq!(g.admit(&p(2, false, 0)), Admit::Skip);
    assert_eq!(g.admit(&p(2, false, 0)), Admit::Skip);
    assert_eq!(g.admit(&p(2, true, 0)), Admit::Send);
    assert_eq!(g.admit(&p(2, false, 0)), Admit::Send);
}

#[tokio::test]
async fn a_lagging_viewer_resumes_at_a_keyframe_with_a_coalesced_request() {
    let h = harness(Opts::default()).await;
    let mut helper = h.helper(Consent::Grant);
    let mut ws = join_live(&h, "").await;
    helper.expect("start").await;
    helper.expect("keyframe").await;
    // Far more frames than the queue of 8, big enough to fill the socket buffers of a viewer
    // that is not reading: its queue overflows and the frames waiting in it go stale.
    let mut burst = Vec::new();
    for i in 0..120u32 {
        burst.extend(frame(i == 0, &vec![0u8; 64 * 1024]));
    }
    burst.extend(frame(false, b"tail-delta"));
    helper.send(burst);
    tokio::time::sleep(Duration::from_millis(400)).await;
    // The viewer reads again: what was already on the wire arrives, then nothing until a
    // keyframe (the deltas left in its queue are skipped).
    let mut frames = 0;
    while let Ok(Some(Ok(m))) = tokio::time::timeout(Duration::from_millis(300), ws.next()).await {
        if let WsMessage::Binary(b) = m {
            assert!(
                !b.ends_with(b"tail-delta"),
                "a delta after the lag was delivered"
            );
            frames += 1;
        }
    }
    assert!(frames < 120, "every frame was delivered: no lag happened");
    // The lag asked for a keyframe; the next keyframe is delivered.
    helper.expect("keyframe").await;
    helper.send(frame(false, b"still-skipped"));
    helper.send(frame(true, b"recovery"));
    let mut saw_recovery = false;
    while let Ok(Some(Ok(m))) = tokio::time::timeout(Duration::from_millis(500), ws.next()).await {
        if let WsMessage::Binary(b) = m {
            assert!(
                !b.ends_with(b"still-skipped"),
                "a delta before the keyframe"
            );
            if b.ends_with(b"recovery") {
                saw_recovery = true;
                break;
            }
        }
    }
    assert!(saw_recovery);
}

#[tokio::test]
async fn stop_ends_every_session() {
    let h = harness(Opts::default()).await;
    let mut helper = h.helper(Consent::Grant);
    let mut a = join_live(&h, "device=A").await;
    let mut b = join_live(&h, "device=B").await;
    helper.expect("start").await;
    let (code, v) = h.http("POST", "/api/desktop/stop", None).await;
    assert_eq!(code, StatusCode::OK);
    assert_eq!(v["stopped"], 2);
    for ws in [&mut a, &mut b] {
        expect_state(ws, "stopped").await;
        expect_closed(ws).await;
    }
    while helper.expect("sessions").await["active"] != json!([]) {}
    helper.expect("stop").await;
    let (_, status) = h.http("GET", "/api/desktop/status", None).await;
    assert_eq!(status["sessions"], json!([]));
}

#[tokio::test]
async fn show_setup_on_the_mac_is_in_the_status_once_per_burst() {
    let h = harness(Opts::default()).await;
    let (_, before) = h.http("GET", "/api/desktop/status", None).await;
    assert_eq!(before["setup_asked_ms"], 0);
    let (code, v) = h.http("POST", "/api/desktop/setup/show", None).await;
    assert_eq!(code, StatusCode::OK);
    let at = v["setup_asked_ms"].as_u64().unwrap();
    assert!(at > 0);
    // A double tap within 5 s keeps the first time: the Mac opens the page once.
    let (_, again) = h.http("POST", "/api/desktop/setup/show", None).await;
    assert_eq!(again["setup_asked_ms"].as_u64(), Some(at));
    let (_, status) = h.http("GET", "/api/desktop/status", None).await;
    assert_eq!(status["setup_asked_ms"].as_u64(), Some(at));
}

#[tokio::test]
async fn stop_all_on_the_mac_ends_every_session() {
    let h = harness(Opts::default()).await;
    let mut helper = h.helper(Consent::Grant);
    let mut a = join_live(&h, "").await;
    helper.expect("start").await;
    helper.send(event(json!({ "type": "stop_requested" })));
    expect_state(&mut a, "stopped").await;
    expect_closed(&mut a).await;
    helper.expect("stop").await;
}

#[tokio::test]
async fn turning_remote_desktop_off_ends_every_session() {
    let h = harness(Opts::default()).await;
    let mut helper = h.helper(Consent::Grant);
    let mut a = join_live(&h, "").await;
    helper.expect("start").await;
    let (code, v) = h
        .http(
            "PUT",
            "/api/desktop/settings",
            Some(json!({ "enabled": false })),
        )
        .await;
    assert_eq!(code, StatusCode::OK);
    assert_eq!(
        v,
        json!({ "enabled": false, "ask_each_time": false, "devices": [] })
    );
    expect_state(&mut a, "stopped").await;
    expect_closed(&mut a).await;
    helper.expect("stop").await;
    // A new viewer is now refused.
    let mut ws = h.viewer("").await;
    expect_state(&mut ws, "disabled").await;
}

#[tokio::test]
async fn input_waits_for_the_session_and_is_clamped() {
    let h = harness(Opts {
        ask: true,
        ..Opts::default()
    })
    .await;
    let mut helper = h.helper(Consent::Manual);
    let mut ws = h.viewer("device=iPad").await;
    assert_eq!(next_text(&mut ws).await["type"], "hello");
    expect_state(&mut ws, "waiting_consent").await;
    let session = helper.expect("consent").await["session"].clone();
    // Before consent: dropped.
    send_json(&mut ws, json!({ "type": "key", "code": 0, "down": true })).await;
    send_json(&mut ws, json!({ "type": "ping", "t": 42 })).await;
    assert_eq!(next_text(&mut ws).await, json!({ "type": "pong", "t": 42 }));
    helper.send(event(
        json!({ "type": "consent", "session": session, "granted": true }),
    ));
    expect_state(&mut ws, "live").await;
    helper.expect("start").await;
    send_json(
        &mut ws,
        json!({ "type": "pointer", "phase": "down", "x": 1.7, "y": -0.2, "button": "right", "clicks": 9 }),
    )
    .await;
    send_json(&mut ws, json!({ "type": "shell", "cmd": "rm -rf /" })).await;
    send_json(&mut ws, json!({ "type": "key", "code": 300, "down": true })).await;
    send_json(&mut ws, json!({ "type": "text", "text": "é".repeat(2000) })).await;
    let cmds = helper.drain(Duration::from_millis(300)).await;
    let inputs: Vec<&Value> = cmds
        .iter()
        .filter(|c| !matches!(c["type"].as_str(), Some("keyframe" | "sessions" | "rate")))
        .collect();
    assert_eq!(inputs.len(), 2, "{inputs:?}");
    assert_eq!(
        inputs[0],
        &json!({
            "type": "pointer", "phase": "down", "x": 1.0, "y": 0.0, "button": "right", "clicks": 3,
        })
    );
    assert_eq!(inputs[1]["text"].as_str().unwrap().chars().count(), 1024);
}

#[test]
fn input_validation_and_clamping() {
    let s = |v: Value| sanitize_input(&v);
    // Unknown types and missing fields are dropped.
    assert_eq!(s(json!({ "type": "launch_missiles" })), None);
    assert_eq!(s(json!({ "x": 0.5 })), None);
    assert_eq!(
        s(json!({ "type": "pointer", "phase": "hover", "x": 0, "y": 0 })),
        None
    );
    assert_eq!(
        s(json!({ "type": "pointer", "phase": "move", "x": 0.5 })),
        None
    );
    assert_eq!(
        s(json!({ "type": "pointer", "phase": "move", "x": 0.5, "y": 0.5, "button": "back" })),
        None
    );
    // Extra fields never pass; defaults filled in.
    assert_eq!(
        s(json!({ "type": "pointer", "phase": "move", "x": 0.25, "y": 2, "evil": true })),
        Some(json!({ "type": "pointer", "phase": "move", "x": 0.25, "y": 1.0, "button": "left" }))
    );
    assert_eq!(
        s(
            json!({ "type": "pointer_delta", "dx": 99999, "dy": -3.5, "buttons": ["left", "nope", "left"] })
        ),
        Some(json!({ "type": "pointer_delta", "dx": 4096.0, "dy": -3.5, "buttons": ["left"] }))
    );
    assert_eq!(
        s(json!({ "type": "scroll", "dx": 0, "dy": -1e9, "phase": "began" })),
        Some(json!({ "type": "scroll", "dx": 0.0, "dy": -10000.0, "phase": "began" }))
    );
    assert_eq!(
        s(json!({ "type": "scroll", "dx": 0, "dy": 1, "phase": "x" })),
        None
    );
    // Key codes outside 0..=127 are dropped rather than clamped onto another key.
    assert_eq!(
        s(json!({ "type": "key", "code": 127, "down": false, "mods": ["shift", "cmd", "super"] })),
        Some(json!({ "type": "key", "code": 127, "down": false, "mods": ["cmd", "shift"] }))
    );
    assert_eq!(s(json!({ "type": "key", "code": 128, "down": true })), None);
    assert_eq!(s(json!({ "type": "key", "code": -1, "down": true })), None);
    assert_eq!(s(json!({ "type": "key", "code": 3 })), None);
    // Text is cut at 1024 characters; empty text is dropped.
    let t = s(json!({ "type": "text", "text": "a".repeat(5000) })).unwrap();
    assert_eq!(t["text"].as_str().unwrap().len(), MAX_TEXT_CHARS);
    assert_eq!(s(json!({ "type": "text", "text": "" })), None);
    // Clipboard up to 256 KiB passes whole, larger is dropped.
    let ok = "c".repeat(MAX_CLIPBOARD_BYTES);
    assert_eq!(
        s(json!({ "type": "clipboard", "text": ok })).unwrap()["text"]
            .as_str()
            .unwrap()
            .len(),
        MAX_CLIPBOARD_BYTES
    );
    assert_eq!(
        s(json!({ "type": "clipboard", "text": "c".repeat(MAX_CLIPBOARD_BYTES + 1) })),
        None
    );
    assert_eq!(
        s(json!({ "type": "gesture", "kind": "magnify", "value": 500 })),
        Some(json!({ "type": "gesture", "kind": "magnify", "value": 100.0, "phase": "none" }))
    );
    assert_eq!(
        s(json!({ "type": "gesture", "kind": "swipe", "value": 1 })),
        None
    );
}

// ── Approval on the Mac ──

/// Waits for the hello, then the `waiting_consent` state (returned).
async fn join_waiting(h: &Harness, query: &str) -> (Ws, Value) {
    let mut ws = h.viewer(query).await;
    assert_eq!(next_text(&mut ws).await["type"], "hello");
    let wait = expect_state(&mut ws, "waiting_consent").await;
    (ws, wait)
}

fn session_of(st: &Value) -> String {
    st["requests"][0]["session"].as_str().unwrap().to_string()
}

/// A local process without the API token cannot skip the Mac's consent: since SEC1 its stream
/// is refused at the door (401), and it cannot answer a request or change the settings.
#[tokio::test]
async fn a_local_viewer_without_the_token_is_refused() {
    let h = harness(Opts {
        path: Path::LocalNoToken,
        ..Opts::default()
    })
    .await;
    h.local_viewer_is_refused("device=Script").await;
    for (method, path, body) in [
        (
            "POST",
            "/api/desktop/requests/answer",
            json!({ "session": "s", "decision": "allow_once" }),
        ),
        (
            "PUT",
            "/api/desktop/settings",
            json!({ "ask_each_time": false, "enabled": true }),
        ),
    ] {
        let (code, _) = h.http(method, path, Some(body)).await;
        assert_eq!(code, StatusCode::UNAUTHORIZED, "{path}");
    }
}

#[tokio::test]
async fn an_unknown_tunnel_device_waits_for_one_approval_instead_of_a_dead_end() {
    let h = harness(Opts {
        path: Path::Tunnel(Some(("dev-ipad", "Studio iPad"))),
        ..Opts::default()
    })
    .await;
    let mut helper = h.helper(Consent::Manual);
    let (mut ws, wait) = join_waiting(&h, "device=Spoofed").await;
    assert_eq!(wait["known"], false, "{wait}");
    // One request, under the verified name, shown in the helper's panel and the status.
    let consent = helper.expect("consent").await;
    assert_eq!(consent["device"], "Studio iPad");
    assert_eq!(consent["can_always"], true);
    assert_eq!(consent["known"], false);
    let st = h.desk.status();
    let r = &st["requests"][0];
    assert_eq!(r["name"], "Studio iPad", "{st}");
    assert_eq!(r["device_id"], "dev-ipad", "{st}");
    assert_eq!(r["platform"], "ios", "{st}");
    assert_eq!(r["session"], consent["session"], "{st}");
    assert_eq!(
        r["deadline_ms"].as_u64().unwrap() - r["at_ms"].as_u64().unwrap(),
        5000
    );
    // The device cannot answer its own request through the tunnel.
    let session = session_of(&st);
    let (code, _) = h
        .http(
            "POST",
            "/api/desktop/requests/answer",
            Some(json!({ "session": session, "decision": "always" })),
        )
        .await;
    assert_eq!(code, StatusCode::FORBIDDEN);
    assert!(h.desk.settings().devices.is_empty());
    // Allow once on the Mac: live, the panel closes, nothing is remembered.
    assert!(h.desk.answer(&session, Decision::Once, None, Source::Mac));
    expect_state(&mut ws, "live").await;
    assert_eq!(
        helper.expect("consent_cancel").await["session"],
        json!(session)
    );
    assert!(h.desk.settings().devices.is_empty());
    assert_eq!(h.desk.status()["requests"], json!([]));
    assert!(
        !h.desk.answer(&session, Decision::Deny, None, Source::Mac),
        "a request is answered once"
    );
    drop(ws);
    wait_until(|| h.desk.status()["sessions"] == json!([])).await;
    // Next time, it asks again.
    let (_ws, wait) = join_waiting(&h, "").await;
    assert_eq!(wait["known"], false);
}

#[tokio::test]
async fn always_allow_remembers_the_device_and_skips_the_next_prompt() {
    let h = harness(Opts {
        path: Path::Tunnel(Some(("dev-iphone", "iPhone"))),
        ..Opts::default()
    })
    .await;
    let _helper = h.helper(Consent::Manual);
    let (mut ws, _) = join_waiting(&h, "").await;
    let session = session_of(&h.desk.status());
    assert!(h.desk.answer(&session, Decision::Always, None, Source::Mac));
    expect_state(&mut ws, "live").await;
    let s = h.desk.settings();
    assert_eq!(s.devices.len(), 1);
    let d = &s.devices[0];
    assert_eq!(
        (d.id.as_str(), d.name.as_str(), d.platform.as_str()),
        ("dev-iphone", "iPhone", "ios")
    );
    assert!(!d.ask, "always allowed devices do not ask");
    assert!(d.added_ms > 0);
    wait_until(|| h.desk.settings().devices[0].last_ms > 0).await;
    // Saved to desktop.json.
    assert_eq!(settings::load(h._dir.path()).devices[0].id, "dev-iphone");
    drop(ws);
    wait_until(|| h.desk.status()["sessions"] == json!([])).await;
    // Straight in next time.
    let _ws = join_live(&h, "").await;
    // "Ask every time" for that device brings the approval back.
    h.desk
        .update_settings(SettingsPatch {
            device_ask: Some(super::settings::DeviceAsk {
                id: "dev-iphone".into(),
                ask: true,
            }),
            ..Default::default()
        })
        .unwrap();
    let (_ws2, wait) = join_waiting(&h, "").await;
    assert_eq!(wait["known"], true);
}

#[tokio::test]
async fn always_allow_from_the_helper_panel_counts_too() {
    let h = harness(Opts {
        path: Path::Tunnel(Some(("dev-ipad", "iPad"))),
        ..Opts::default()
    })
    .await;
    let mut helper = h.helper(Consent::Always);
    let (mut ws, _) = join_waiting(&h, "").await;
    expect_state(&mut ws, "live").await;
    assert!(h.desk.settings().allows("dev-ipad"));
    // The helper answered itself: it is not told to close its own panel.
    let rest = helper.drain(Duration::from_millis(200)).await;
    assert!(
        rest.iter().all(|c| c["type"] != "consent_cancel"),
        "{rest:?}"
    );
}

#[tokio::test]
async fn deny_from_the_mac_app_closes_with_declined_and_the_panel() {
    let h = harness(Opts {
        ask: true,
        ..Opts::default()
    })
    .await;
    let mut helper = h.helper(Consent::Manual);
    let (mut ws, wait) = join_waiting(&h, "device=Laptop").await;
    assert_eq!(wait["known"], true);
    let consent = helper.expect("consent").await;
    assert_eq!(
        consent["can_always"], false,
        "no Connect device to remember"
    );
    let session = session_of(&h.desk.status());
    let (code, body) = h
        .http(
            "POST",
            "/api/desktop/requests/answer",
            Some(json!({ "session": session, "decision": "maybe" })),
        )
        .await;
    assert_eq!(code, StatusCode::BAD_REQUEST, "{body}");
    let (code, _) = h
        .http(
            "POST",
            "/api/desktop/requests/answer",
            Some(json!({ "session": session, "decision": "deny" })),
        )
        .await;
    assert_eq!(code, StatusCode::OK);
    let v = expect_state(&mut ws, "denied").await;
    assert_eq!(v["message"], super::hub::DECLINED, "{v}");
    assert!(v.get("reason").is_none(), "{v}");
    expect_closed(&mut ws).await;
    assert_eq!(
        helper.expect("consent_cancel").await["session"],
        json!(session)
    );
    let (code, _) = h
        .http(
            "POST",
            "/api/desktop/requests/answer",
            Some(json!({ "session": session, "decision": "allow_once" })),
        )
        .await;
    assert_eq!(code, StatusCode::NOT_FOUND, "already answered");
}

#[tokio::test]
async fn a_device_that_gives_up_closes_the_request_on_the_mac() {
    let h = harness(Opts {
        path: Path::Tunnel(Some(("dev-ipad", "iPad"))),
        ..Opts::default()
    })
    .await;
    let mut helper = h.helper(Consent::Manual);
    let (ws, _) = join_waiting(&h, "").await;
    let consent = helper.expect("consent").await;
    drop(ws);
    assert_eq!(
        helper.expect("consent_cancel").await["session"],
        consent["session"]
    );
    wait_until(|| h.desk.status()["requests"] == json!([])).await;
}

#[tokio::test]
async fn a_new_request_of_the_same_device_replaces_the_open_one() {
    let h = harness(Opts {
        path: Path::Tunnel(Some(("dev-ipad", "iPad"))),
        ..Opts::default()
    })
    .await;
    let mut helper = h.helper(Consent::Manual);
    let (mut first, _) = join_waiting(&h, "").await;
    let one = helper.expect("consent").await;
    let (_second, _) = join_waiting(&h, "").await;
    expect_state(&mut first, "stopped").await;
    assert_eq!(
        helper.expect("consent_cancel").await["session"],
        one["session"]
    );
    let two = helper.expect("consent").await;
    assert_ne!(one["session"], two["session"]);
    wait_until(|| h.desk.status()["requests"].as_array().map(Vec::len) == Some(1)).await;
    assert_eq!(h.desk.status()["requests"][0]["session"], two["session"]);
}

#[tokio::test]
async fn a_reinstalled_device_is_offered_to_replace_its_old_entry() {
    let h = harness(Opts {
        path: Path::Tunnel(Some(("new-iphone", "iPhone"))),
        devices: vec![AllowedDevice::new("old-iphone", "iPhone")],
        ..Opts::default()
    })
    .await;
    let _helper = h.helper(Consent::Manual);
    let (mut ws, wait) = join_waiting(&h, "").await;
    assert_eq!(wait["known"], false);
    let st = h.desk.status();
    assert_eq!(st["requests"][0]["stale"]["id"], "old-iphone", "{st}");
    let session = session_of(&st);
    assert!(
        h.desk
            .answer(&session, Decision::Always, Some("old-iphone"), Source::Mac)
    );
    expect_state(&mut ws, "live").await;
    let ids: Vec<String> = h
        .desk
        .settings()
        .devices
        .into_iter()
        .map(|d| d.id)
        .collect();
    assert_eq!(ids, vec!["new-iphone".to_string()]);
}

#[tokio::test]
async fn always_allow_from_the_panel_replaces_the_old_entry_of_the_same_name() {
    let h = harness(Opts {
        path: Path::Tunnel(Some(("new-iphone", "iPhone"))),
        devices: vec![
            AllowedDevice::new("old-iphone", "iPhone"),
            AllowedDevice::new("ipad", "iPad"),
        ],
        ..Opts::default()
    })
    .await;
    let _helper = h.helper(Consent::Always);
    let (mut ws, _) = join_waiting(&h, "").await;
    expect_state(&mut ws, "live").await;
    let ids: Vec<String> = h
        .desk
        .settings()
        .devices
        .into_iter()
        .map(|d| d.id)
        .collect();
    assert_eq!(ids, vec!["ipad".to_string(), "new-iphone".to_string()]);
}

#[tokio::test]
async fn a_revoked_device_loses_its_session_at_once() {
    let mut allowed = AllowedDevice::new("dev-ipad", "Studio iPad");
    allowed.ask = false;
    let h = harness(Opts {
        path: Path::Tunnel(Some(("dev-ipad", "Studio iPad"))),
        devices: vec![allowed],
        ..Opts::default()
    })
    .await;
    let _helper = h.helper(Consent::Grant);
    let mut a = join_live(&h, "device=Spoofed").await;
    assert_eq!(h.desk.status()["sessions"][0]["device"], "Studio iPad");
    h.desk
        .update_settings(SettingsPatch {
            revoke_device: Some("dev-ipad".into()),
            ..Default::default()
        })
        .unwrap();
    expect_state(&mut a, "not_allowed").await;
    wait_until(|| h.desk.status()["sessions"] == json!([])).await;
}

#[tokio::test]
async fn a_tunnel_stream_without_a_known_device_is_refused() {
    let h = harness(Opts {
        path: Path::Tunnel(None),
        devices: vec![AllowedDevice::new("dev-ipad", "iPad")],
        ..Opts::default()
    })
    .await;
    let mut ws = h.viewer("").await;
    expect_state(&mut ws, "not_allowed").await;
    assert_eq!(h.desk.status()["requests"], json!([]));
    assert_eq!(h.launches.load(Ordering::SeqCst), 0, "no helper launched");
}

#[test]
fn allowed_devices_are_deduplicated_renamed_and_capped() {
    let d = |id: &str, name: &str| AllowedDevice::new(id, name);
    let allow = |dev| SettingsPatch {
        allow_device: Some(dev),
        ..Default::default()
    };
    let s = Settings::default().apply(allow(d("a", "Old")));
    let added = s.devices[0].added_ms;
    assert!(added > 0, "the date it was allowed is kept");
    let s = s.apply(allow(d("a", "New\u{7}")));
    assert_eq!(s.devices.len(), 1);
    assert_eq!(s.devices[0].name, "New");
    assert_eq!(s.devices[0].added_ms, added);
    assert_eq!(s.apply(allow(d("  ", "Blank"))).devices.len(), 1);
    let mut s = s;
    for i in 0..40 {
        s = s.apply(allow(d(&format!("d{i}"), "x")));
    }
    assert_eq!(s.devices.len(), settings::MAX_DEVICES);
    assert!(
        !s.apply(SettingsPatch {
            revoke_device: Some("a".into()),
            ..Default::default()
        })
        .allows("a")
    );
}

#[test]
fn devices_allowed_before_always_allow_keep_asking() {
    let old = r#"{"enabled":true,"ask_each_time":true,"devices":[{"id":"a","name":"iPad"}]}"#;
    let s: Settings = serde_json::from_str(old).unwrap();
    assert!(s.devices[0].ask);
    assert_eq!(s.devices[0].last_ms, 0);
}

#[test]
fn every_router_of_a_data_dir_shares_one_desktop() {
    let dir = tempfile::tempdir().unwrap();
    let never: super::DeviceListAge = Arc::new(|_| None);
    let a = super::shared_desktop(dir.path(), Arc::clone(&never));
    let b = super::shared_desktop(dir.path(), Arc::clone(&never));
    assert!(
        Arc::ptr_eq(&a, &b),
        "the tunnel and local routers must share one hub"
    );
    a.update_settings(SettingsPatch {
        allow_device: Some(AllowedDevice::new("dev_1", "iPad")),
        ..Default::default()
    })
    .unwrap();
    assert!(b.settings().allows("dev_1"));
    let other = tempfile::tempdir().unwrap();
    assert!(!Arc::ptr_eq(
        &a,
        &super::shared_desktop(other.path(), never)
    ));
}

// Proof of presence (trusted devices with Face ID).
mod presence;

// Jumpspace through the extension host.
mod extension;
