//! Live H.264 video and direct touch input for iOS Simulators.
//!
//! Frames used to come from `simctl io screenshot`, one process per frame (~1.2 s each on a busy
//! Mac), and taps went through the `agent-device` CLI (a Node process and an XCTest round trip,
//! ~1.4 s each). Both now go through `fondation-simstream`, a small Swift helper
//! (`simstream.swift`, compiled once with `xcrun swiftc`) that reads the simulator's framebuffer
//! IOSurface on each of the simulator's frame callbacks, encodes it with VideoToolbox in
//! low-latency real-time mode and posts touches to the simulator's HID port. One helper runs per watched device and stops when nobody watched or touched it for a while.
//!
//! - `GET /api/devices/{id}/stream?fps=&bitrate=&scale=` (WebSocket). Binary messages are the
//!   helper's packets prefixed by their kind: `1` format (u16 width, u16 height, u8 count, then
//!   count x (u16 length, SPS or PPS)), `2` frame (u8 flags, bit 0 keyframe; u64 capture time in
//!   microseconds; AVCC NAL units). Text messages from the server: `hello`, `pong`.
//!   Text messages from the viewer: `{"type":"touch","phase":"down|move|up","x":0..1,"y":0..1}`,
//!   `{"type":"keyframe"}`, `{"type":"rate","fps":..,"bitrate":..}`, `{"type":"ping","t":..}`.
//! - Backpressure: a viewer that falls behind skips to the next keyframe (asked for at once); a
//!   frame older than [`STALE`] is never sent. Lag lowers the bitrate, calm raises it back.
//! - [`hid_input`] is the fast path of `/api/devices/{id}/input` for taps, swipes and Home.

use std::collections::HashMap;
use std::io::{BufReader, Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use axum::body::Bytes;
use axum::extract::ws::{Message, WebSocket, WebSocketUpgrade};
use axum::extract::{Path as AxumPath, Query, State};
use axum::response::Response;
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::sync::broadcast;

use crate::FondationRuntime;

const SOURCE: &str = include_str!("simstream.swift");

/// A frame that waited longer than this is dropped: live video never queues up latency.
pub const STALE: Duration = Duration::from_millis(250);

/// The helper stops this long after its last viewer or touch.
const IDLE: Duration = Duration::from_secs(30);

/// One packet from the helper, stamped when it arrived.
#[derive(Clone, Debug)]
pub struct Packet {
    pub kind: u8,
    pub data: Bytes,
    pub at: Instant,
}

impl Packet {
    pub fn is_key(&self) -> bool {
        self.kind == 2 && self.data.first().is_some_and(|f| f & 1 == 1)
    }
}

/// Splits the helper's stdout into packets: `[u8 kind][u32 big-endian length][payload]`
/// (pure, unit-tested). Returns the packets and how many bytes it consumed.
pub fn split_packets(buf: &[u8]) -> (Vec<(u8, &[u8])>, usize) {
    let mut out = Vec::new();
    let mut i = 0;
    while buf.len() >= i + 5 {
        let len = u32::from_be_bytes([buf[i + 1], buf[i + 2], buf[i + 3], buf[i + 4]]) as usize;
        if buf.len() < i + 5 + len {
            break;
        }
        out.push((buf[i], &buf[i + 5..i + 5 + len]));
        i += 5 + len;
    }
    (out, i)
}

/// Bitrate after a lag (down to 60 %) or a calm period (up 15 %, capped by the target)
/// (pure, unit-tested).
pub fn adapt_bitrate(current: u64, target: u64, lagged: bool) -> u64 {
    if lagged {
        (current * 6 / 10).max(400_000)
    } else {
        (current * 115 / 100).min(target)
    }
}

/// Helper command for a viewer's touch message (pure, unit-tested).
pub fn touch_command(msg: &Value) -> Option<String> {
    let x = msg["x"].as_f64()?.clamp(0.0, 1.0);
    let y = msg["y"].as_f64()?.clamp(0.0, 1.0);
    let phase = match msg["phase"].as_str()? {
        "down" => "down",
        "move" => "move",
        "up" | "cancel" => "up",
        _ => return None,
    };
    Some(format!("{phase} {x:.5} {y:.5}"))
}

// ── Helper binary ──

fn fnv(s: &str) -> String {
    let mut h: u64 = 0xcbf29ce484222325;
    for b in s.bytes() {
        h ^= b as u64;
        h = h.wrapping_mul(0x100000001b3);
    }
    format!("{h:016x}")
}

fn helper_path(data_dir: &Path) -> PathBuf {
    data_dir
        .join("devices")
        .join("simstream")
        .join(fnv(SOURCE))
        .join("fondation-simstream")
}

/// The compiled helper, built on first use (a few seconds; once per helper version).
pub fn helper(data_dir: &Path) -> Result<PathBuf, String> {
    static BUILD: Mutex<()> = Mutex::new(());
    let bin = helper_path(data_dir);
    if bin.exists() {
        return Ok(bin);
    }
    let _guard = BUILD.lock().unwrap_or_else(|e| e.into_inner());
    if bin.exists() {
        return Ok(bin);
    }
    let dir = bin.parent().ok_or("bad helper path")?;
    std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
    let src = dir.join("simstream.swift");
    std::fs::write(&src, SOURCE).map_err(|e| e.to_string())?;
    let tmp = dir.join("fondation-simstream.partial");
    let out = Command::new("xcrun")
        .args(["swiftc", "-O", "-o"])
        .arg(&tmp)
        .arg(&src)
        .output()
        .map_err(|e| format!("swiftc: {e}"))?;
    if !out.status.success() {
        return Err(format!(
            "Could not build the simulator stream helper: {}",
            String::from_utf8_lossy(&out.stderr).trim()
        ));
    }
    std::fs::rename(&tmp, &bin).map_err(|e| e.to_string())?;
    Ok(bin)
}

/// Builds the helper in the background at startup, so the first viewer does not wait for it.
pub fn prewarm(data_dir: PathBuf) {
    if cfg!(target_os = "macos") {
        std::thread::spawn(move || {
            let _ = helper(&data_dir);
        });
    }
}

// ── Hubs (one helper per device) ──

pub struct Hub {
    stdin: Mutex<ChildStdin>,
    child: Mutex<Child>,
    tx: broadcast::Sender<Packet>,
    format: Mutex<Option<Packet>>,
    viewers: AtomicUsize,
    last_use: Mutex<Instant>,
    ready: AtomicBool,
    hid: AtomicBool,
    dead: AtomicBool,
    target_bitrate: AtomicU64,
    bitrate: AtomicU64,
    fps: AtomicU64,
    last_lag: Mutex<Instant>,
}

impl Hub {
    pub fn command(&self, line: &str) -> Result<(), String> {
        *self.last_use.lock().unwrap() = Instant::now();
        let mut w = self.stdin.lock().unwrap();
        w.write_all(line.as_bytes())
            .and_then(|_| w.write_all(b"\n"))
            .and_then(|_| w.flush())
            .map_err(|e| e.to_string())
    }

    pub fn has_hid(&self) -> bool {
        self.hid.load(Ordering::Acquire) && !self.dead.load(Ordering::Acquire)
    }

    fn set_rate(&self) {
        let _ = self.command(&format!(
            "rate {} {}",
            self.fps.load(Ordering::Relaxed),
            self.bitrate.load(Ordering::Relaxed)
        ));
    }

    /// A viewer fell behind: lower the bitrate and ask for a keyframe.
    fn lagged(&self) {
        *self.last_lag.lock().unwrap() = Instant::now();
        let b = adapt_bitrate(
            self.bitrate.load(Ordering::Relaxed),
            self.target_bitrate.load(Ordering::Relaxed),
            true,
        );
        self.bitrate.store(b, Ordering::Relaxed);
        self.set_rate();
        let _ = self.command("key");
    }

    /// Every few seconds without lag, the bitrate climbs back toward the target.
    fn calm_tick(&self) {
        let calm = self.last_lag.lock().unwrap().elapsed() > Duration::from_secs(4);
        let cur = self.bitrate.load(Ordering::Relaxed);
        let target = self.target_bitrate.load(Ordering::Relaxed);
        if calm && cur < target {
            self.bitrate
                .store(adapt_bitrate(cur, target, false), Ordering::Relaxed);
            self.set_rate();
        }
    }
}

fn hubs() -> &'static Mutex<HashMap<String, Arc<Hub>>> {
    static M: OnceLock<Mutex<HashMap<String, Arc<Hub>>>> = OnceLock::new();
    M.get_or_init(Default::default)
}

fn running(id: &str) -> Option<Arc<Hub>> {
    let m = hubs().lock().unwrap();
    m.get(id)
        .filter(|h| !h.dead.load(Ordering::Acquire))
        .cloned()
}

/// The device's helper, started when missing. Waits up to `wait` for it to report ready.
pub fn hub(data_dir: &Path, id: &str, wait: Duration) -> Result<Arc<Hub>, String> {
    if !cfg!(target_os = "macos") {
        return Err("Live video needs a Mac host.".into());
    }
    if let Some(h) = running(id) {
        *h.last_use.lock().unwrap() = Instant::now();
        return Ok(h);
    }
    let bin = helper(data_dir)?;
    let mut child = Command::new(&bin)
        .arg(id)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|e| e.to_string())?;
    let stdin = child.stdin.take().ok_or("no stdin")?;
    let stdout = child.stdout.take().ok_or("no stdout")?;
    let (tx, _) = broadcast::channel(8);
    let hub = Arc::new(Hub {
        stdin: Mutex::new(stdin),
        child: Mutex::new(child),
        tx,
        format: Mutex::new(None),
        viewers: AtomicUsize::new(0),
        last_use: Mutex::new(Instant::now()),
        ready: AtomicBool::new(false),
        hid: AtomicBool::new(false),
        dead: AtomicBool::new(false),
        target_bitrate: AtomicU64::new(6_000_000),
        bitrate: AtomicU64::new(6_000_000),
        fps: AtomicU64::new(60),
        last_lag: Mutex::new(Instant::now()),
    });
    {
        let mut m = hubs().lock().unwrap();
        if let Some(h) = m.get(id).filter(|h| !h.dead.load(Ordering::Acquire)) {
            // Another request started one meanwhile: keep it, stop ours.
            let _ = hub.command("quit");
            return Ok(Arc::clone(h));
        }
        m.insert(id.to_string(), Arc::clone(&hub));
    }
    let reader = Arc::clone(&hub);
    let key = id.to_string();
    std::thread::spawn(move || read_loop(reader, stdout, key));
    let keeper = Arc::clone(&hub);
    std::thread::spawn(move || keep_loop(keeper));
    let deadline = Instant::now() + wait;
    while !hub.ready.load(Ordering::Acquire) && Instant::now() < deadline {
        if hub.dead.load(Ordering::Acquire) {
            return Err("The simulator stream helper stopped.".into());
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    Ok(hub)
}

fn read_loop(hub: Arc<Hub>, stdout: std::process::ChildStdout, id: String) {
    let mut r = BufReader::with_capacity(1 << 20, stdout);
    let mut buf: Vec<u8> = Vec::with_capacity(1 << 20);
    let mut chunk = vec![0u8; 256 * 1024];
    loop {
        let n = match r.read(&mut chunk) {
            Ok(0) | Err(_) => break,
            Ok(n) => n,
        };
        buf.extend_from_slice(&chunk[..n]);
        let (packets, used) = split_packets(&buf);
        let now = Instant::now();
        for (kind, data) in packets {
            match kind {
                1 | 2 => {
                    let p = Packet {
                        kind,
                        data: Bytes::copy_from_slice(data),
                        at: now,
                    };
                    if kind == 1 {
                        *hub.format.lock().unwrap() = Some(p.clone());
                    }
                    let _ = hub.tx.send(p);
                }
                _ => {
                    let text = String::from_utf8_lossy(data);
                    if let Some(rest) = text.strip_prefix("ready") {
                        hub.hid.store(rest.contains("hid=true"), Ordering::Release);
                        hub.ready.store(true, Ordering::Release);
                    } else {
                        tracing::debug!(device_id = %id, message = %text, "sim_stream_helper");
                    }
                }
            }
        }
        buf.drain(..used);
    }
    hub.dead.store(true, Ordering::Release);
    let _ = hub.child.lock().unwrap().wait();
    let mut m = hubs().lock().unwrap();
    if m.get(&id).is_some_and(|h| Arc::ptr_eq(h, &hub)) {
        m.remove(&id);
    }
}

fn keep_loop(hub: Arc<Hub>) {
    loop {
        std::thread::sleep(Duration::from_secs(2));
        if hub.dead.load(Ordering::Acquire) {
            return;
        }
        let idle = hub.viewers.load(Ordering::Acquire) == 0
            && hub.last_use.lock().unwrap().elapsed() > IDLE;
        if idle {
            let _ = hub.command("quit");
            std::thread::sleep(Duration::from_secs(2));
            let _ = hub.child.lock().unwrap().kill();
            return;
        }
        if hub.viewers.load(Ordering::Acquire) > 0 {
            hub.calm_tick();
        }
    }
}

// ── Fast input path ──

/// Sends a panel tap, swipe or Home straight to the simulator's HID port. `None` when the fast
/// path does not apply (Android, text, other keys, no helper), so the caller uses agent-device.
pub fn hid_input(
    data_dir: &Path,
    id: &str,
    input: &crate::agent_devices::PanelInput,
) -> Option<Result<(), String>> {
    use crate::agent_devices::PanelInput;
    let line = match input {
        PanelInput::Tap { x, y, hold_ms } => format!(
            "tap {:.5} {:.5} {}",
            x.clamp(0.0, 1.0),
            y.clamp(0.0, 1.0),
            hold_ms.unwrap_or(0).min(5000)
        ),
        PanelInput::Swipe {
            x1,
            y1,
            x2,
            y2,
            duration_ms,
        } => format!(
            "swipe {:.5} {:.5} {:.5} {:.5} {}",
            x1.clamp(0.0, 1.0),
            y1.clamp(0.0, 1.0),
            x2.clamp(0.0, 1.0),
            y2.clamp(0.0, 1.0),
            duration_ms.unwrap_or(120).clamp(60, 3000)
        ),
        PanelInput::Key { key } if key == "home" => "button home".into(),
        _ => return None,
    };
    // The helper must already be built: a first tap never waits for a compile.
    if !helper_path(data_dir).exists() {
        return None;
    }
    let hub = hub(data_dir, id, Duration::from_millis(1500)).ok()?;
    if !hub.has_hid() {
        return None;
    }
    Some(hub.command(&line))
}

// ── WebSocket route ──

#[derive(Deserialize)]
pub struct StreamQuery {
    fps: Option<u64>,
    bitrate: Option<u64>,
    scale: Option<f64>,
}

pub async fn ws_stream(
    ws: WebSocketUpgrade,
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(device_id): AxumPath<String>,
    Query(q): Query<StreamQuery>,
) -> Response {
    let data_dir = rt.store.data_dir().to_path_buf();
    ws.max_message_size(1 << 16)
        .on_upgrade(move |socket| serve(socket, data_dir, device_id, q))
}

async fn serve(mut socket: WebSocket, data_dir: PathBuf, id: String, q: StreamQuery) {
    let started = Instant::now();
    let dd = data_dir.clone();
    let key = id.clone();
    let hub = match tokio::task::spawn_blocking(move || hub(&dd, &key, Duration::from_secs(90)))
        .await
        .map_err(|e| e.to_string())
        .and_then(|r| r)
    {
        Ok(h) => h,
        Err(e) => {
            let _ = socket
                .send(Message::Text(
                    json!({ "type": "unavailable", "reason": e })
                        .to_string()
                        .into(),
                ))
                .await;
            return;
        }
    };
    let fps = q.fps.unwrap_or(60).clamp(5, 60);
    let bitrate = q.bitrate.unwrap_or(6_000_000).clamp(400_000, 20_000_000);
    hub.fps.store(fps, Ordering::Relaxed);
    hub.target_bitrate.store(bitrate, Ordering::Relaxed);
    hub.bitrate.store(bitrate, Ordering::Relaxed);
    hub.set_rate();
    if let Some(s) = q.scale {
        let _ = hub.command(&format!("scale {:.3}", s.clamp(0.25, 1.0)));
    }
    hub.viewers.fetch_add(1, Ordering::AcqRel);
    let mut rx = hub.tx.subscribe();
    let hello = json!({
        "type": "hello", "codec": "h264", "hid": hub.has_hid(),
        "startMs": started.elapsed().as_millis() as u64,
    });
    let mut ok = socket
        .send(Message::Text(hello.to_string().into()))
        .await
        .is_ok();
    let cached = hub.format.lock().unwrap().clone();
    if let Some(f) = cached {
        ok = ok && send_packet(&mut socket, &f).await;
    }
    let _ = hub.command("key");
    let mut want_key = true;
    while ok {
        tokio::select! {
            r = rx.recv() => match r {
                Ok(p) => {
                    if p.kind == 2 {
                        if want_key && !p.is_key() { continue; }
                        if !p.is_key() && p.at.elapsed() > STALE {
                            want_key = true;
                            hub.lagged();
                            continue;
                        }
                        want_key = false;
                    }
                    ok = send_packet(&mut socket, &p).await;
                }
                Err(broadcast::error::RecvError::Lagged(_)) => {
                    want_key = true;
                    hub.lagged();
                }
                Err(_) => break,
            },
            m = socket.recv() => match m {
                Some(Ok(Message::Text(t))) => ok = on_text(&hub, &mut socket, &t).await,
                Some(Ok(Message::Close(_))) | None | Some(Err(_)) => break,
                _ => {}
            },
        }
    }
    hub.viewers.fetch_sub(1, Ordering::AcqRel);
    *hub.last_use.lock().unwrap() = Instant::now();
}

async fn send_packet(socket: &mut WebSocket, p: &Packet) -> bool {
    let mut b = Vec::with_capacity(p.data.len() + 1);
    b.push(p.kind);
    b.extend_from_slice(&p.data);
    socket.send(Message::Binary(b.into())).await.is_ok()
}

async fn on_text(hub: &Hub, socket: &mut WebSocket, t: &str) -> bool {
    let Ok(v) = serde_json::from_str::<Value>(t) else {
        return true;
    };
    match v["type"].as_str().unwrap_or("") {
        "touch" => {
            if let Some(line) = touch_command(&v) {
                let _ = hub.command(&line);
            }
        }
        "keyframe" => {
            let _ = hub.command("key");
        }
        "rate" => {
            if let Some(f) = v["fps"].as_u64() {
                hub.fps.store(f.clamp(5, 60), Ordering::Relaxed);
            }
            if let Some(b) = v["bitrate"].as_u64() {
                let b = b.clamp(400_000, 20_000_000);
                hub.target_bitrate.store(b, Ordering::Relaxed);
                hub.bitrate.store(b, Ordering::Relaxed);
            }
            hub.set_rate();
        }
        "ping" => {
            let pong = json!({ "type": "pong", "t": v["t"] });
            return socket
                .send(Message::Text(pong.to_string().into()))
                .await
                .is_ok();
        }
        _ => {}
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn splits_packets_and_keeps_partial_tail() {
        let mut b = vec![2, 0, 0, 0, 3, 1, 2, 3, 3, 0, 0, 0, 2, b'o'];
        let (p, used) = split_packets(&b);
        assert_eq!(p, vec![(2u8, &[1u8, 2, 3][..])]);
        assert_eq!(used, 8);
        b.push(b'k');
        let (p, used) = split_packets(&b);
        assert_eq!(p.len(), 2);
        assert_eq!(p[1], (3u8, &b"ok"[..]));
        assert_eq!(used, b.len());
    }

    #[test]
    fn keyframe_flag() {
        let k = Packet {
            kind: 2,
            data: Bytes::from_static(&[1, 0]),
            at: Instant::now(),
        };
        let d = Packet {
            kind: 2,
            data: Bytes::from_static(&[0, 0]),
            at: Instant::now(),
        };
        assert!(k.is_key());
        assert!(!d.is_key());
    }

    #[test]
    fn bitrate_backs_off_and_recovers() {
        assert_eq!(adapt_bitrate(6_000_000, 6_000_000, true), 3_600_000);
        assert_eq!(adapt_bitrate(500_000, 6_000_000, true), 400_000);
        assert_eq!(adapt_bitrate(3_600_000, 6_000_000, false), 4_140_000);
        assert_eq!(adapt_bitrate(5_900_000, 6_000_000, false), 6_000_000);
    }

    #[test]
    fn touch_messages_become_helper_commands() {
        let m = json!({ "type": "touch", "phase": "down", "x": 0.5, "y": 1.4 });
        assert_eq!(touch_command(&m).unwrap(), "down 0.50000 1.00000");
        let m = json!({ "type": "touch", "phase": "cancel", "x": 0.1, "y": 0.2 });
        assert_eq!(touch_command(&m).unwrap(), "up 0.10000 0.20000");
        assert!(touch_command(&json!({ "phase": "hover", "x": 0, "y": 0 })).is_none());
    }
}
