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
//! - Several viewers can watch one device at different rates (a small tile on the Devices wall,
//!   the focused screen, an iPad over the relay). Each viewer states what it wants; the helper
//!   encodes at the highest of them ([`combine_wants`]), so a tile never degrades the focused view
//!   and a view that leaves lets the encoder drop back down.
//! - The Devices wall reuses Jumpspace's encoder rules (`vendor/jumpspace-policy`). The wall is
//!   a Jumpspace canvas and each device one of its tiles: a frame from a device dirties its tile,
//!   and `DirtyWeights` splits the wall's bitrate between the devices by how much each changes
//!   (an animating device gets the bits, a still one keeps a floor), as Jumpspace splits its
//!   encoder bitrate between screen tiles ([`WallSplit`]). `KeyframePolicy` coalesces keyframe
//!   requests: at most one forced keyframe per device per 150 ms, however many viewers lag or join.
//! - [`hid_input`] is the fast path of `/api/devices/{id}/input` for taps, swipes and Home.

use std::collections::HashMap;
use std::io::{BufReader, Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, OnceLock, PoisonError};
use std::time::{Duration, Instant};

use axum::body::Bytes;
use axum::extract::ws::{Message, WebSocket, WebSocketUpgrade};
use axum::extract::{Path as AxumPath, Query, State};
use axum::response::Response;
use jumpspace_policy::Rect;
use jumpspace_policy::dirty::DirtyWeights;
use jumpspace_policy::stream::{KeyframeDecision, KeyframePolicy};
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

/// Lowest bitrate the helper encodes at.
pub const MIN_BITRATE: u64 = 400_000;

/// What one viewer asks of the encoder.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Want {
    pub fps: u64,
    pub bitrate: u64,
    pub scale: f64,
    /// A tile of the Devices wall (or a jump bar preview): its bitrate is the device's share of
    /// the wall budget, not its own request.
    pub tile: bool,
}

impl Want {
    /// A viewer's request, clamped to what the helper accepts (pure, unit-tested).
    pub fn clamped(fps: Option<u64>, bitrate: Option<u64>, scale: Option<f64>, tile: bool) -> Want {
        Want {
            fps: fps.unwrap_or(60).clamp(5, 60),
            bitrate: bitrate.unwrap_or(6_000_000).clamp(MIN_BITRATE, 20_000_000),
            scale: scale.unwrap_or(1.0).clamp(0.25, 1.0),
            tile,
        }
    }
}

/// The encoder settings for every viewer at once: the highest frame rate, bitrate and size any
/// of them asked for (pure, unit-tested). A tile asks for `wall_share` when the wall assigned
/// one. `None` without viewers.
pub fn combine_wants<'a>(
    wants: impl IntoIterator<Item = &'a Want>,
    wall_share: Option<u64>,
) -> Option<Want> {
    wants
        .into_iter()
        .map(|w| Want {
            bitrate: match (w.tile, wall_share) {
                (true, Some(b)) => b,
                _ => w.bitrate,
            },
            ..*w
        })
        .reduce(|a, b| Want {
            fps: a.fps.max(b.fps),
            bitrate: a.bitrate.max(b.bitrate),
            scale: a.scale.max(b.scale),
            tile: a.tile && b.tile,
        })
}

// ── Devices wall: Jumpspace's tile bitrate split, one tile per device ──

/// Seconds between two moves of the wall shares, and the smallest move worth one.
const RESPLIT_INTERVAL: f64 = 0.5;
const RESPLIT_STEP: f64 = 0.05;

/// The Devices wall seen as a Jumpspace canvas (pure, unit-tested). Device `i` is the tile
/// `(i, 0, 1, 1)`; each frame a device sends is a canvas frame whose only dirty rect is its
/// tile. `DirtyWeights` smooths the shares (250 ms), keeps a floor with two devices and drifts
/// back to equal when the wall is still.
pub struct WallSplit {
    ids: Vec<String>,
    tiles: Vec<Rect>,
    weights: DirtyWeights,
    applied: Vec<f64>,
    applied_at: Option<f64>,
    last_frame: Option<f64>,
    /// Each device's previous frame: an isolated frame is a refresh, not activity.
    previous: Vec<Option<f64>>,
}

/// A device frame counts as activity only within this many seconds of its previous one. A still
/// simulator sends a lone refresh every second or two; Jumpspace's `DirtyWeights` expects a
/// continuous capture and would read each lone frame as the whole wall changing.
const ACTIVE_GAP: f64 = 0.25;

impl WallSplit {
    pub fn new(ids: Vec<String>) -> Self {
        let ids_len = ids.len();
        let tiles: Vec<Rect> = (0..ids.len())
            .map(|i| Rect::new(i as f64, 0.0, 1.0, 1.0))
            .collect();
        WallSplit {
            weights: DirtyWeights::new(tiles.clone()),
            tiles,
            ids,
            applied: Vec::new(),
            applied_at: None,
            last_frame: None,
            previous: vec![None; ids_len],
        }
    }

    pub fn ids(&self) -> &[String] {
        &self.ids
    }

    /// A frame from device `id` at `t` seconds.
    pub fn frame(&mut self, id: &str, t: f64) {
        if let Some(i) = self.ids.iter().position(|d| d == id) {
            let previous = self.previous[i].replace(t);
            if previous.is_some_and(|p| t - p <= ACTIVE_GAP) {
                self.weights.frame(Some(&self.tiles[i..=i]), t);
                self.last_frame = Some(t);
            }
        }
    }

    /// Called about ten times a second. Returns each device's bitrate when the shares moved
    /// enough to move the encoders (Jumpspace's `needs_resplit`).
    pub fn tick(&mut self, t: f64, budget: u64) -> Option<Vec<(String, u64)>> {
        if self.last_frame.is_none_or(|f| t - f > 0.1) {
            self.weights.decay(t);
        }
        let w = self.weights.weights();
        if !DirtyWeights::needs_resplit(
            &self.applied,
            &w,
            self.applied_at,
            t,
            RESPLIT_INTERVAL,
            RESPLIT_STEP,
        ) {
            return None;
        }
        let split = wall_bitrates(budget, &w);
        self.applied = w;
        self.applied_at = Some(t);
        Some(self.ids.iter().cloned().zip(split).collect())
    }
}

/// `budget` split by `weights`, each device at least [`MIN_BITRATE`] (pure, unit-tested).
/// Jumpspace's own `tile_bitrates` floor (2 Mbit/s per screen half) is too high for phone tiles.
pub fn wall_bitrates(budget: u64, weights: &[f64]) -> Vec<u64> {
    weights
        .iter()
        .map(|w| {
            ((budget as f64 * w.clamp(0.0, 1.0)).round() as u64).clamp(MIN_BITRATE, 20_000_000)
        })
        .collect()
}

fn epoch() -> Instant {
    static E: OnceLock<Instant> = OnceLock::new();
    *E.get_or_init(Instant::now)
}

fn wall() -> &'static Mutex<WallSplit> {
    static W: OnceLock<Mutex<WallSplit>> = OnceLock::new();
    W.get_or_init(|| {
        std::thread::spawn(wall_loop);
        Mutex::new(WallSplit::new(Vec::new()))
    })
}

/// Ten times a second: the devices with wall tiles, their budget, and new shares when due.
fn wall_loop() {
    loop {
        std::thread::sleep(Duration::from_millis(100));
        let tiled: Vec<(String, Arc<Hub>, u64)> = {
            let m = hubs().lock().unwrap_or_else(PoisonError::into_inner);
            let mut v: Vec<_> = m
                .iter()
                .filter(|(_, h)| !h.dead.load(Ordering::Acquire))
                .filter_map(|(id, h)| h.tile_budget().map(|b| (id.clone(), Arc::clone(h), b)))
                .collect();
            v.sort_by(|a, b| a.0.cmp(&b.0));
            v
        };
        let ids: Vec<String> = tiled.iter().map(|t| t.0.clone()).collect();
        let budget: u64 = tiled.iter().map(|t| t.2).sum();
        let t = epoch().elapsed().as_secs_f64();
        let split = {
            let mut w = wall().lock().unwrap_or_else(PoisonError::into_inner);
            if w.ids() != ids.as_slice() {
                *w = WallSplit::new(ids.clone());
            }
            if ids.len() < 2 {
                None
            } else {
                w.tick(t, budget)
            }
        };
        if ids.len() < 2 {
            // One device or none: each tile keeps its own request.
            for (_, h, _) in &tiled {
                h.set_wall_share(None);
            }
        }
        if let Some(split) = split {
            tracing::debug!(
                devices = split.len(),
                budget_bps = budget,
                shares = ?split.iter().map(|s| s.1).collect::<Vec<_>>(),
                "device_wall_split"
            );
            for ((_, h, _), (_, b)) in tiled.iter().zip(split) {
                h.set_wall_share(Some(b));
            }
        }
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
    /// What each connected viewer asked for, by viewer number.
    wants: Mutex<HashMap<u64, Want>>,
    /// Encoded size relative to the framebuffer, last sent to the helper.
    scale: Mutex<f64>,
    /// This device's share of the wall budget (0: none assigned).
    wall_share: AtomicU64,
    /// Some viewer is a wall tile: frames count for the wall split.
    tiled: AtomicBool,
    keyframes: Mutex<Keyframes>,
}

/// Jumpspace's keyframe coalescing for one device.
#[derive(Default)]
struct Keyframes {
    policy: KeyframePolicy,
    /// Keyframes the helper sent so far.
    emitted: u64,
    last_capture: Option<f64>,
}

impl Hub {
    pub fn command(&self, line: &str) -> Result<(), String> {
        *self.last_use.lock().unwrap_or_else(PoisonError::into_inner) = Instant::now();
        let mut w = self.stdin.lock().unwrap_or_else(PoisonError::into_inner);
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

    /// Records (or with `None`, forgets) one viewer's request, then sets the encoder to the
    /// combined request of everyone still watching.
    fn set_want(&self, viewer: u64, want: Option<Want>) {
        {
            let mut w = self.wants.lock().unwrap_or_else(PoisonError::into_inner);
            match want {
                Some(v) => {
                    w.insert(viewer, v);
                }
                None => {
                    w.remove(&viewer);
                }
            }
            self.tiled
                .store(w.values().any(|v| v.tile), Ordering::Release);
        }
        if want.is_some() {
            // Make sure the wall loop runs once a tile exists.
            let _ = wall();
        }
        self.apply(want.is_some());
    }

    /// The wall budget this device brings: the highest bitrate its tiles asked for.
    fn tile_budget(&self) -> Option<u64> {
        let w = self.wants.lock().unwrap_or_else(PoisonError::into_inner);
        w.values().filter(|v| v.tile).map(|v| v.bitrate).max()
    }

    fn set_wall_share(&self, share: Option<u64>) {
        let v = share.unwrap_or(0);
        if self.wall_share.swap(v, Ordering::Relaxed) != v {
            self.apply(false);
        }
    }

    /// Sets the encoder to the combined request of every viewer.
    fn apply(&self, force_rate: bool) {
        let share = match self.wall_share.load(Ordering::Relaxed) {
            0 => None,
            b => Some(b),
        };
        let combined = combine_wants(
            self.wants
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .values(),
            share,
        );
        let Some(c) = combined else { return };
        let fps_changed = self.fps.swap(c.fps, Ordering::Relaxed) != c.fps;
        let bitrate_changed = self.target_bitrate.swap(c.bitrate, Ordering::Relaxed) != c.bitrate;
        if fps_changed || bitrate_changed || force_rate {
            self.bitrate.store(c.bitrate, Ordering::Relaxed);
            self.set_rate();
        }
        let mut s = self.scale.lock().unwrap_or_else(PoisonError::into_inner);
        if (*s - c.scale).abs() > 0.001 {
            *s = c.scale;
            let _ = self.command(&format!("scale {:.3}", c.scale));
        }
    }

    /// A viewer fell behind: lower the bitrate and ask for a keyframe.
    fn lagged(&self) {
        *self.last_lag.lock().unwrap_or_else(PoisonError::into_inner) = Instant::now();
        let b = adapt_bitrate(
            self.bitrate.load(Ordering::Relaxed),
            self.target_bitrate.load(Ordering::Relaxed),
            true,
        );
        self.bitrate.store(b, Ordering::Relaxed);
        self.set_rate();
        self.request_key();
    }

    fn now(&self) -> f64 {
        epoch().elapsed().as_secs_f64()
    }

    /// A keyframe is needed (a viewer joined, lagged or lost one). Jumpspace's rule: at most one
    /// forced keyframe per 150 ms; a request inside that window is owed and served by
    /// [`Hub::key_due`] unless a keyframe went out meanwhile.
    fn request_key(&self) {
        let interval = 1.0 / self.fps.load(Ordering::Relaxed).max(1) as f64;
        let force = {
            let mut k = self
                .keyframes
                .lock()
                .unwrap_or_else(PoisonError::into_inner);
            let (emitted, last) = (k.emitted, k.last_capture);
            matches!(
                k.policy.request(self.now(), emitted, last, interval, false),
                KeyframeDecision::Force { .. }
            )
        };
        if force {
            let _ = self.command("key");
        }
    }

    /// Serves an owed keyframe request whose deadline passed.
    fn key_due(&self) {
        let due = {
            let mut k = self
                .keyframes
                .lock()
                .unwrap_or_else(PoisonError::into_inner);
            let emitted = k.emitted;
            k.policy.deadline().is_some() && k.policy.due(self.now(), emitted)
        };
        if due {
            let _ = self.command("key");
        }
    }

    /// Bookkeeping for each frame from the helper: keyframe count, capture time, wall split.
    fn on_frame(&self, id: &str, key: bool) {
        let t = self.now();
        {
            let mut k = self
                .keyframes
                .lock()
                .unwrap_or_else(PoisonError::into_inner);
            k.last_capture = Some(t);
            if key {
                k.emitted += 1;
            }
        }
        if self.tiled.load(Ordering::Acquire) {
            wall()
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .frame(id, t);
        }
    }

    /// Every few seconds without lag, the bitrate climbs back toward the target.
    fn calm_tick(&self) {
        let calm = self
            .last_lag
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .elapsed()
            > Duration::from_secs(4);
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
    let m = hubs().lock().unwrap_or_else(PoisonError::into_inner);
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
        *h.last_use.lock().unwrap_or_else(PoisonError::into_inner) = Instant::now();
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
        wants: Mutex::new(HashMap::new()),
        scale: Mutex::new(1.0),
        wall_share: AtomicU64::new(0),
        tiled: AtomicBool::new(false),
        keyframes: Mutex::new(Keyframes::default()),
    });
    {
        let mut m = hubs().lock().unwrap_or_else(PoisonError::into_inner);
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
                        *hub.format.lock().unwrap_or_else(PoisonError::into_inner) =
                            Some(p.clone());
                    } else {
                        hub.on_frame(&id, p.is_key());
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
    let _ = hub
        .child
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .wait();
    let mut m = hubs().lock().unwrap_or_else(PoisonError::into_inner);
    if m.get(&id).is_some_and(|h| Arc::ptr_eq(h, &hub)) {
        m.remove(&id);
    }
}

fn keep_loop(hub: Arc<Hub>) {
    let mut tick = 0u32;
    loop {
        // Owed keyframes are served within 50 ms of their deadline; the rest runs every 2 s.
        std::thread::sleep(Duration::from_millis(50));
        if hub.dead.load(Ordering::Acquire) {
            return;
        }
        hub.key_due();
        tick += 1;
        if !tick.is_multiple_of(40) {
            continue;
        }
        let idle = hub.viewers.load(Ordering::Acquire) == 0
            && hub
                .last_use
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .elapsed()
                > IDLE;
        if idle {
            let _ = hub.command("quit");
            std::thread::sleep(Duration::from_secs(2));
            let _ = hub
                .child
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .kill();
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
    /// `1`: a Devices wall tile (its bitrate comes from the wall split).
    tile: Option<u8>,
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
    static NEXT_VIEWER: AtomicU64 = AtomicU64::new(1);
    let viewer = NEXT_VIEWER.fetch_add(1, Ordering::Relaxed);
    let mut want = Want::clamped(q.fps, q.bitrate, q.scale, q.tile == Some(1));
    hub.set_want(viewer, Some(want));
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
    let cached = hub
        .format
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .clone();
    if let Some(f) = cached {
        ok = ok && send_packet(&mut socket, &f).await;
    }
    hub.request_key();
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
                Some(Ok(Message::Text(t))) => ok = on_text(&hub, viewer, &mut want, &mut socket, &t).await,
                Some(Ok(Message::Close(_))) | None | Some(Err(_)) => break,
                _ => {}
            },
        }
    }
    hub.viewers.fetch_sub(1, Ordering::AcqRel);
    hub.set_want(viewer, None);
    *hub.last_use.lock().unwrap_or_else(PoisonError::into_inner) = Instant::now();
}

async fn send_packet(socket: &mut WebSocket, p: &Packet) -> bool {
    let mut b = Vec::with_capacity(p.data.len() + 1);
    b.push(p.kind);
    b.extend_from_slice(&p.data);
    socket.send(Message::Binary(b.into())).await.is_ok()
}

async fn on_text(hub: &Hub, viewer: u64, want: &mut Want, socket: &mut WebSocket, t: &str) -> bool {
    let Ok(v) = serde_json::from_str::<Value>(t) else {
        return true;
    };
    match v["type"].as_str().unwrap_or("") {
        "touch" => {
            if let Some(line) = touch_command(&v) {
                let _ = hub.command(&line);
            }
        }
        "keyframe" => hub.request_key(),
        "rate" => {
            *want = Want::clamped(
                Some(v["fps"].as_u64().unwrap_or(want.fps)),
                Some(v["bitrate"].as_u64().unwrap_or(want.bitrate)),
                Some(v["scale"].as_f64().unwrap_or(want.scale)),
                v["tile"].as_bool().unwrap_or(want.tile),
            );
            hub.set_want(viewer, Some(*want));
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
    fn viewer_requests_are_clamped() {
        let w = Want::clamped(None, None, None, false);
        assert_eq!((w.fps, w.bitrate, w.scale), (60, 6_000_000, 1.0));
        let w = Want::clamped(Some(1), Some(10), Some(0.01), true);
        assert_eq!((w.fps, w.bitrate, w.scale), (5, 400_000, 0.25));
        let w = Want::clamped(Some(240), Some(99_000_000), Some(3.0), false);
        assert_eq!((w.fps, w.bitrate, w.scale), (60, 20_000_000, 1.0));
    }

    #[test]
    fn encoder_follows_the_most_demanding_viewer() {
        assert_eq!(combine_wants(&[], None), None);
        let tile = Want::clamped(Some(12), Some(900_000), Some(0.35), true);
        let focus = Want::clamped(Some(60), Some(8_000_000), Some(0.75), false);
        let relay = Want::clamped(Some(30), Some(1_500_000), Some(0.5), false);
        assert_eq!(combine_wants(&[tile], None), Some(tile));
        let all = combine_wants(&[tile, focus, relay], None).unwrap();
        assert_eq!((all.fps, all.bitrate, all.scale), (60, 8_000_000, 0.75));
        // The focused view leaves: the encoder drops back to what the others need.
        let rest = combine_wants(&[tile, relay], None).unwrap();
        assert_eq!((rest.fps, rest.bitrate, rest.scale), (30, 1_500_000, 0.5));
    }

    #[test]
    fn a_tile_takes_its_wall_share_but_never_lowers_a_focused_view() {
        let tile = Want::clamped(Some(15), Some(1_200_000), Some(0.35), true);
        let focus = Want::clamped(Some(60), Some(8_000_000), Some(0.75), false);
        assert_eq!(
            combine_wants(&[tile], Some(2_000_000)).unwrap().bitrate,
            2_000_000
        );
        assert_eq!(
            combine_wants(&[tile], Some(500_000)).unwrap().bitrate,
            500_000
        );
        let both = combine_wants(&[tile, focus], Some(500_000)).unwrap();
        assert_eq!((both.bitrate, both.fps, both.tile), (8_000_000, 60, false));
    }

    #[test]
    fn wall_bitrates_follow_the_weights_with_a_floor() {
        assert_eq!(
            wall_bitrates(3_000_000, &[0.5, 0.3, 0.2]),
            vec![1_500_000, 900_000, 600_000]
        );
        assert_eq!(
            wall_bitrates(3_000_000, &[0.98, 0.01, 0.01])[1],
            MIN_BITRATE
        );
        assert!(wall_bitrates(1_000_000, &[]).is_empty());
    }

    #[test]
    fn the_animating_device_gets_the_bits_and_a_still_wall_evens_out() {
        let ids = vec!["a".to_string(), "b".to_string(), "c".to_string()];
        let mut wall = WallSplit::new(ids);
        let budget = 3_600_000;
        // Equal at start.
        let first = wall.tick(0.0, budget).unwrap();
        assert!(first.iter().all(|(_, b)| *b == 1_200_000));
        // Device "a" animates at 15 fps for 2 s, the others are still.
        let mut t = 0.0;
        let mut last = None;
        while t < 2.0 {
            t += 1.0 / 15.0;
            wall.frame("a", t);
            if let Some(s) = wall.tick(t, budget) {
                last = Some(s);
            }
        }
        let split = last.expect("shares moved");
        assert_eq!(split[0].0, "a");
        assert!(split[0].1 > 3_000_000, "{split:?}");
        assert_eq!(split[1].1, MIN_BITRATE);
        // Everything still for 3 s: back toward equal.
        let mut back = None;
        while t < 5.0 {
            t += 0.1;
            if let Some(s) = wall.tick(t, budget) {
                back = Some(s);
            }
        }
        let back = back.expect("shares moved back");
        assert!(
            back.iter()
                .all(|(_, b)| (1_000_000..=1_400_000).contains(b)),
            "{back:?}"
        );
        // Unknown devices are ignored.
        wall.frame("zz", t);
    }

    #[test]
    fn lone_refresh_frames_of_still_devices_do_not_move_the_split() {
        let mut wall = WallSplit::new(vec!["a".into(), "b".into()]);
        let budget = 2_400_000;
        assert!(wall.tick(0.0, budget).is_some());
        // Each still device sends a lone refresh every 2 s, out of step.
        let mut t: f64 = 0.0;
        while t < 10.0 {
            t += 0.1;
            let step = (t * 10.0).round() as i64;
            if step % 20 == 0 {
                wall.frame("a", t);
            }
            if step % 20 == 10 {
                wall.frame("b", t);
            }
            if let Some(s) = wall.tick(t, budget) {
                panic!("shares moved on refresh frames: {s:?}");
            }
        }
    }

    #[test]
    fn keyframe_requests_from_many_viewers_coalesce() {
        // Jumpspace's rule, as the hub drives it: a burst of requests forces one keyframe.
        let mut p = KeyframePolicy::new();
        let mut forced = 0;
        for i in 0..10 {
            let now = 1.0 + i as f64 * 0.01;
            if matches!(
                p.request(now, 0, Some(now), 1.0 / 60.0, false),
                KeyframeDecision::Force { .. }
            ) {
                forced += 1;
            }
        }
        assert_eq!(forced, 1);
        // The owed request is served at the window end unless a keyframe went out.
        assert!(p.due(1.2, 0));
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
