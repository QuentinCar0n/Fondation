//! The daemon end of `<data>/desktop.sock` and the shared state of every viewer (spec sections
//! 5.1 and 6).
//!
//! - One connection to the helper, opened by the first viewer (launching the helper when its
//!   socket is missing, retrying for 5 s) and closed 30 s after the last viewer left.
//! - One capture for every live viewer: the helper encodes at the highest fps, bitrate and scale
//!   any of them asked for ([`combine_wants`]), in H.264 as soon as one of them asks for it. The
//!   capture stops when the last live viewer leaves.
//! - Packets from the helper are stamped on arrival and broadcast to the viewers through a
//!   channel of 8 (each viewer's queue). The last format and cursor packets are kept for late viewers.
//! - Keyframe requests (a viewer joined, lagged or asked) go through Jumpspace's
//!   `KeyframePolicy`: at most one forced keyframe per 150 ms, an owed one served by the keeper.
//! - Sessions: one approval on the Mac for a viewer that needs it (a Connect device not allowed
//!   yet or set to ask, or any other viewer when `ask_each_time`). The request shows in the
//!   helper's panel, in `GET /api/desktop/status` (`requests`, for the Mac app's notification and
//!   banner) and is answered once, by whichever comes first: Allow once, Always allow, Deny, or
//!   no answer before `consent_timeout`. The `sessions` command is sent on every change of the
//!   live set, `stop_requested` and errors are fanned out to the viewers.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use axum::body::Bytes;
use fondation_stream::KeyframePolicy;
use parking_lot::Mutex;
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::UnixStream;
use tokio::net::unix::{OwnedReadHalf, OwnedWriteHalf};
use tokio::sync::{broadcast, mpsc};
use tokio::task::AbortHandle;

use super::protocol::Via;
use super::settings::{self, Settings, SettingsPatch};
use fondation_stream::{Packet, Want, split_packets};

mod sessions;
#[cfg(test)]
pub(crate) use sessions::DECLINED;
use sessions::viewer_hello;
pub use sessions::{NO_ANSWER, NOT_ALLOWED, Source};

/// Bundle id of `FondationComputerHelper.app`, opened when its socket is missing.
pub const HELPER_BUNDLE_ID: &str = "com.ultra.fondation.computer-helper";
/// Protocol version sent in the `hello` line.
const PROTOCOL_VERSION: u64 = 1;
/// A packet longer than this is a protocol error: the connection is dropped.
const MAX_PACKET: usize = 32 << 20;

/// Starts the helper app when its socket is missing (a fake in tests).
pub trait HelperLauncher: Send + Sync + 'static {
    fn launch(&self);
}

/// `open -g -b com.ultra.fondation.computer-helper` (background, no activation).
pub struct OpenHelperApp;

impl HelperLauncher for OpenHelperApp {
    fn launch(&self) {
        if !cfg!(target_os = "macos") {
            return;
        }
        let spawned = std::process::Command::new("open")
            .args(["-g", "-b", HELPER_BUNDLE_ID])
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn();
        match spawned {
            Ok(mut child) => {
                tracing::info!("desktop_helper_launch");
                std::thread::spawn(move || {
                    let _ = child.wait();
                });
            }
            Err(e) => tracing::warn!(error = %e, "desktop_helper_launch_failed"),
        }
    }
}

/// Where the helper lives and how long to wait for things. Tests point it at a temporary folder
/// with a fake helper and short delays.
pub struct DesktopConfig {
    /// Folder of `desktop.json`.
    pub data_dir: PathBuf,
    /// `<data>/desktop.sock`.
    pub socket: PathBuf,
    /// `<data>/computer.token` (written by the bots crate at startup).
    pub token_path: PathBuf,
    pub launcher: Arc<dyn HelperLauncher>,
    /// How long to retry the socket (and wait for the helper's `hello`) before `unavailable`.
    pub connect_wait: Duration,
    /// The helper connection is closed this long after the last viewer left.
    pub idle: Duration,
    /// How long an approval request waits for an answer on the Mac (`timeout_ms`).
    pub consent_timeout: Duration,
    /// This Mac's name, shown on the device that waits for an answer.
    pub mac_name: String,
    /// Proof of presence keys of the Connect devices (presence.rs).
    pub presence: Arc<fondation_runtime::server::presence::Presence>,
    /// Time since the account's device list was last pulled, `None` when never. A proof of
    /// presence counts only while it is fresh, so a revocation has reached this Mac.
    pub device_list_age: DeviceListAge,
}

/// `now_ms -> age_ms` of the account's device list (`CloudState::device_list_age_ms`).
pub type DeviceListAge = Arc<dyn Fn(i64) -> Option<i64> + Send + Sync>;

impl DesktopConfig {
    pub fn for_data_dir(dir: &std::path::Path) -> Self {
        DesktopConfig {
            data_dir: dir.to_path_buf(),
            socket: dir.join("desktop.sock"),
            token_path: dir.join("computer.token"),
            launcher: Arc::new(OpenHelperApp),
            connect_wait: Duration::from_secs(5),
            idle: Duration::from_secs(30),
            consent_timeout: Duration::from_secs(120),
            mac_name: fondation_runtime::sys::machine_name(),
            presence: fondation_runtime::server::presence::shared(dir),
            device_list_age: Arc::new(|_| None),
        }
    }
}

/// Messages from the shared state to one viewer task.
#[derive(Debug)]
pub enum Ctl {
    /// A text message to send as is.
    Text(String),
    /// The session is live: send `live`, replay the format, ask for a keyframe.
    Live,
    /// Send this state (and message) and close.
    Close(&'static str, Option<String>),
}

/// `{"type":"state","state":..,"message":..}` for the viewers.
pub fn state_text(state: &str, message: Option<&str>) -> String {
    let mut v = json!({ "type": "state", "state": state });
    if let Some(m) = message {
        v["message"] = json!(m);
    }
    v.to_string()
}

/// What a viewer asks for when it joins.
pub struct ViewerRequest {
    pub device: String,
    /// Connect device id of a tunnel viewer (ended when the device is revoked).
    pub device_id: Option<String>,
    /// Connect platform of a tunnel viewer (`ios`, `ipados`...), empty otherwise.
    pub platform: String,
    /// The viewer waits for an answer on the Mac before going live.
    pub ask: bool,
    /// The Connect device is in the allowed list already (it only asks because of its `ask`).
    pub known: bool,
    pub via: Via,
    pub want: Want,
    pub codec: &'static str,
    pub display: Option<u32>,
}

/// Answer of [`Desktop::add_viewer`].
pub struct Joined {
    pub id: u64,
    /// Session id (the approval request's id on the Mac).
    pub session: String,
    /// The `hello` text for the viewer.
    pub hello: String,
    /// Approval was asked on the Mac: the viewer waits for it.
    pub ask: bool,
}

/// An answer to an approval request.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Decision {
    /// This session only.
    Once,
    /// This session, and the device joins the allowed list without asking again.
    Always,
    Deny,
    /// Nobody answered on the Mac in time.
    Timeout,
}

impl Decision {
    pub fn parse(s: &str) -> Option<Decision> {
        match s {
            "allow_once" | "once" | "allow" => Some(Decision::Once),
            "always" | "always_allow" => Some(Decision::Always),
            "deny" => Some(Decision::Deny),
            _ => None,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Decision::Once => "allow_once",
            Decision::Always => "always",
            Decision::Deny => "deny",
            Decision::Timeout => "timeout",
        }
    }
}

struct Viewer {
    session: String,
    device: String,
    device_id: Option<String>,
    platform: String,
    /// Waits for an answer on the Mac (cleared once answered, live or not).
    asking: bool,
    known: bool,
    /// When the approval was asked (unix ms).
    asked_ms: u64,
    via: Via,
    want: Want,
    codec: &'static str,
    display: Option<u32>,
    live: bool,
    started: Instant,
    since_ms: u64,
    ctl: mpsc::UnboundedSender<Ctl>,
}

struct Conn {
    id: u64,
    cmd: mpsc::UnboundedSender<String>,
    /// The helper answered the `hello` line.
    hello: bool,
    reader: AbortHandle,
}

/// What the helper was last told to capture.
#[derive(Clone, Copy, PartialEq)]
struct Capture {
    display: Option<u32>,
    want: Want,
    codec: &'static str,
}

#[derive(Default)]
struct Keyframes {
    policy: KeyframePolicy,
    /// Keyframes the helper sent so far.
    emitted: u64,
    last_capture: Option<f64>,
}

#[derive(Default)]
struct State {
    conn: Option<Conn>,
    /// The last connection attempt failed (status `unavailable`).
    failed: bool,
    permissions: Option<Value>,
    displays: Vec<Value>,
    format: Option<Packet>,
    /// Last cursor position (kind 4), replayed to a late viewer after the format.
    cursor: Option<Packet>,
    viewers: HashMap<u64, Viewer>,
    /// Display chosen by the viewers (`None`: the main display).
    display: Option<u32>,
    capture: Option<Capture>,
    locked: bool,
    /// When the last viewer left (or the connection opened without one).
    empty_since: Option<Instant>,
    keyframes: Keyframes,
}

fn send(st: &State, cmd: Value) {
    if let Some(c) = &st.conn {
        let _ = c.cmd.send(cmd.to_string());
    }
}

fn now_secs() -> f64 {
    static E: OnceLock<Instant> = OnceLock::new();
    E.get_or_init(Instant::now).elapsed().as_secs_f64()
}

fn unix_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

pub struct Desktop {
    cfg: DesktopConfig,
    settings: Mutex<Settings>,
    /// `desktop.json` says `enabled`; until then `enabled` follows the Connect link.
    enabled_set: AtomicBool,
    state: Mutex<State>,
    packets: broadcast::Sender<Packet>,
    connect_lock: tokio::sync::Mutex<()>,
    next_id: AtomicU64,
    /// Last "Show on Mac" from a device (`POST /api/desktop/setup/show`), epoch ms, 0: never.
    setup_asked_ms: AtomicU64,
}

impl Desktop {
    pub fn new(cfg: DesktopConfig) -> Arc<Self> {
        let (settings, enabled_set) = settings::load_with_flag(&cfg.data_dir);
        let (packets, _) = broadcast::channel(8);
        Arc::new(Desktop {
            cfg,
            settings: Mutex::new(settings),
            enabled_set: AtomicBool::new(enabled_set),
            state: Mutex::new(State::default()),
            packets,
            connect_lock: tokio::sync::Mutex::new(()),
            next_id: AtomicU64::new(1),
            setup_asked_ms: AtomicU64::new(0),
        })
    }

    pub fn settings(&self) -> Settings {
        self.current().clone()
    }

    /// The settings, with `enabled` following the Connect link while the file does not say.
    fn current(&self) -> parking_lot::MutexGuard<'_, Settings> {
        let mut s = self.settings.lock();
        if !self.enabled_set.load(Ordering::Relaxed) {
            s.enabled = settings::linked(&self.cfg.data_dir);
        }
        s
    }

    fn saved(&self, next: &Settings) -> std::io::Result<()> {
        settings::save(&self.cfg.data_dir, next)?;
        self.enabled_set.store(true, Ordering::Relaxed);
        Ok(())
    }

    pub fn presence(&self) -> &fondation_runtime::server::presence::Presence {
        &self.cfg.presence
    }

    pub fn device_list_age_ms(&self, now_ms: i64) -> Option<i64> {
        (self.cfg.device_list_age)(now_ms)
    }

    pub fn mac_name(&self) -> &str {
        &self.cfg.mac_name
    }

    /// How long a request waits for an answer on the Mac.
    pub fn consent_timeout(&self) -> Duration {
        self.cfg.consent_timeout
    }

    /// Records the start of a session of an allowed Connect device (`last_ms`, its name).
    pub fn touch_device(&self, device_id: &str, name: &str) {
        let mut s = self.current();
        let Some(i) = s.devices.iter().position(|d| d.id == device_id) else {
            return;
        };
        let mut next = s.clone();
        next.devices[i].last_ms = unix_ms();
        if !name.is_empty() {
            next.devices[i].name = name.to_string();
        }
        match self.saved(&next) {
            Ok(()) => *s = next,
            Err(e) => tracing::warn!(error = %e, "desktop_settings_save_failed"),
        }
    }

    /// Applies and saves a settings change. Turning `enabled` off ends every session; a
    /// revoked device also loses its proof of presence key.
    pub fn update_settings(&self, patch: SettingsPatch) -> std::io::Result<Settings> {
        let (old, new) = {
            let mut s = self.current();
            let old = s.clone();
            let new = old.apply(patch);
            self.saved(&new)?;
            *s = new.clone();
            (old, new)
        };
        tracing::info!(
            enabled = new.enabled,
            ask_each_time = new.ask_each_time,
            "desktop_settings_changed"
        );
        if old.enabled && !new.enabled {
            self.stop_all("disabled");
        }
        for gone in old.devices.iter().filter(|d| !new.allows(&d.id)) {
            self.stop_device(&gone.id);
            self.cfg.presence.forget(&gone.id);
        }
        Ok(new)
    }

    pub fn subscribe(&self) -> broadcast::Receiver<Packet> {
        self.packets.subscribe()
    }

    pub fn format(&self) -> Option<Packet> {
        self.state.lock().format.clone()
    }

    pub fn cursor(&self) -> Option<Packet> {
        self.state.lock().cursor.clone()
    }

    /// How long a viewer waits for the Mac's answer: the request timeout plus a little slack for
    /// the helper's own timeout answer.
    pub fn consent_wait(&self) -> Duration {
        let t = self.cfg.consent_timeout;
        t + (t / 4).min(Duration::from_secs(2))
    }

    /// The helper reported that Screen Recording is not granted.
    pub fn screen_recording_missing(&self) -> bool {
        let st = self.state.lock();
        st.permissions
            .as_ref()
            .and_then(|p| p.get("screenRecording"))
            .and_then(Value::as_bool)
            == Some(false)
    }

    /// A device asks the Mac app to open the remote desktop setup ("Show on Mac" on the iPhone's
    /// "Permissions needed on the Mac"). The Mac app reads `setup_asked_ms` in the status and
    /// opens Settings > Remote desktop once per new value. A repeat within 5 s keeps the first
    /// time, so a double tap opens the page once. Returns the value now in the status.
    pub fn ask_setup(&self) -> u64 {
        let now = unix_ms();
        let last = self.setup_asked_ms.load(Ordering::Relaxed);
        if last > 0 && now.saturating_sub(last) < 5_000 {
            return last;
        }
        self.setup_asked_ms.store(now, Ordering::Relaxed);
        now
    }

    /// `GET /api/desktop/status`.
    pub fn status(&self) -> Value {
        let s = self.settings();
        let st = self.state.lock();
        let helper = match (&st.conn, st.failed) {
            (Some(c), _) if c.hello => "connected",
            (_, true) => "unavailable",
            _ => "not_running",
        };
        let mut live: Vec<&Viewer> = st.viewers.values().filter(|v| v.live).collect();
        live.sort_by_key(|v| v.started);
        let sessions: Vec<Value> = live
            .iter()
            .map(|v| {
                json!({
                    "id": v.session, "device": v.device, "since_ms": v.since_ms,
                    "via": v.via.as_str(),
                })
            })
            .collect();
        let timeout_ms = self.cfg.consent_timeout.as_millis() as u64;
        let mut asking: Vec<&Viewer> = st.viewers.values().filter(|v| v.asking).collect();
        asking.sort_by_key(|v| std::cmp::Reverse(v.asked_ms));
        let requests: Vec<Value> = asking
            .iter()
            .map(|v| {
                // An allowed device with the same name and another id: most likely this one
                // before a reinstall (a new Connect identity). The Mac offers to replace it.
                let stale = v.device_id.as_ref().and_then(|id| {
                    s.devices
                        .iter()
                        .find(|d| &d.id != id && d.name.eq_ignore_ascii_case(&v.device))
                });
                json!({
                    "id": v.session, "session": v.session, "name": v.device,
                    "device_id": v.device_id, "platform": v.platform, "via": v.via.as_str(),
                    "known": v.known, "can_always": v.device_id.is_some(),
                    "at_ms": v.asked_ms, "deadline_ms": v.asked_ms + timeout_ms,
                    "stale": stale.map(|d| json!({
                        "id": d.id, "name": d.name, "added_ms": d.added_ms, "last_ms": d.last_ms,
                    })),
                })
            })
            .collect();
        json!({
            "enabled": s.enabled,
            "ask_each_time": s.ask_each_time,
            "devices": s.devices,
            "requests": requests,
            "mac_name": self.cfg.mac_name,
            "consent_timeout_ms": timeout_ms,
            "helper": helper,
            "permissions": st.permissions.clone().unwrap_or(Value::Null),
            "displays": st.displays,
            "sessions": sessions,
            "setup_asked_ms": self.setup_asked_ms.load(Ordering::Relaxed),
        })
    }

    // ── Helper connection ──

    fn helper_ready(&self) -> bool {
        self.state.lock().conn.as_ref().is_some_and(|c| c.hello)
    }

    /// Connects to the helper when not connected yet: opens the app when its socket is missing
    /// and retries for `connect_wait`, then waits for the helper's `hello` (a wrong token
    /// closes the connection instead).
    pub async fn ensure_helper(self: &Arc<Self>) -> Result<(), &'static str> {
        if self.helper_ready() {
            return Ok(());
        }
        let _guard = self.connect_lock.lock().await;
        if self.helper_ready() {
            return Ok(());
        }
        let result = self.connect().await;
        self.state.lock().failed = result.is_err();
        if let Err(reason) = result {
            tracing::warn!(reason, "desktop_helper_unavailable");
        }
        result
    }

    async fn connect(self: &Arc<Self>) -> Result<(), &'static str> {
        let deadline = tokio::time::Instant::now() + self.cfg.connect_wait;
        let mut launched = false;
        let stream = loop {
            match UnixStream::connect(&self.cfg.socket).await {
                Ok(s) => break s,
                Err(_) if !launched => {
                    launched = true;
                    self.cfg.launcher.launch();
                }
                Err(_) => {}
            }
            if tokio::time::Instant::now() >= deadline {
                return Err("The Mac helper is not running.");
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        };
        let token = std::fs::read_to_string(&self.cfg.token_path)
            .map(|t| t.trim().to_string())
            .map_err(|_| "The Mac helper token is missing.")?;
        let id = self.attach(stream, &token);
        loop {
            {
                let st = self.state.lock();
                match &st.conn {
                    Some(c) if c.id == id && c.hello => {
                        tracing::info!("desktop_helper_connected");
                        return Ok(());
                    }
                    Some(c) if c.id == id => {}
                    _ => return Err("The Mac helper refused the connection."),
                }
            }
            if tokio::time::Instant::now() >= deadline {
                self.disconnect(id, "hello_timeout");
                return Err("The Mac helper did not answer.");
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    }

    /// Takes over the connection: writer, reader and keeper tasks, then the `hello` line.
    fn attach(self: &Arc<Self>, stream: UnixStream, token: &str) -> u64 {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let (r, w) = stream.into_split();
        let (cmd, rx) = mpsc::unbounded_channel::<String>();
        let _ = cmd.send(
            json!({ "type": "hello", "version": PROTOCOL_VERSION, "token": token }).to_string(),
        );
        tokio::spawn(write_loop(w, rx));
        let reader = tokio::spawn(Arc::clone(self).read_loop(id, r)).abort_handle();
        {
            let mut st = self.state.lock();
            if let Some(old) = st.conn.take() {
                old.reader.abort();
            }
            st.conn = Some(Conn {
                id,
                cmd,
                hello: false,
                reader,
            });
            st.capture = None;
            st.format = None;
            st.cursor = None;
            if st.viewers.is_empty() {
                st.empty_since = Some(Instant::now());
            }
        }
        tokio::spawn(Arc::clone(self).keep_loop(id));
        id
    }

    async fn read_loop(self: Arc<Self>, id: u64, mut r: OwnedReadHalf) {
        let mut buf: Vec<u8> = Vec::with_capacity(1 << 20);
        let mut chunk = vec![0u8; 256 * 1024];
        loop {
            let n = match r.read(&mut chunk).await {
                Ok(0) | Err(_) => break,
                Ok(n) => n,
            };
            buf.extend_from_slice(&chunk[..n]);
            if buf.len() >= 5 {
                let len = u32::from_be_bytes([buf[1], buf[2], buf[3], buf[4]]) as usize;
                if len > MAX_PACKET {
                    tracing::warn!(len, "desktop_helper_packet_too_large");
                    break;
                }
            }
            let (packets, used) = split_packets(&buf);
            let at = Instant::now();
            for (kind, data) in packets {
                self.on_packet(id, kind, data, at);
            }
            buf.drain(..used);
        }
        self.on_helper_gone(id);
    }

    /// Serves owed keyframes and closes the connection once idle.
    async fn keep_loop(self: Arc<Self>, id: u64) {
        loop {
            tokio::time::sleep(Duration::from_millis(50)).await;
            let idle = {
                let st = self.state.lock();
                if st.conn.as_ref().is_none_or(|c| c.id != id) {
                    return;
                }
                st.viewers.is_empty()
                    && st.empty_since.is_some_and(|t| t.elapsed() >= self.cfg.idle)
            };
            if idle {
                self.disconnect(id, "idle");
                return;
            }
            self.key_due();
        }
    }

    /// Closes connection `id` on purpose (idle, no hello).
    fn disconnect(&self, id: u64, reason: &'static str) {
        let mut st = self.state.lock();
        if st.conn.as_ref().is_none_or(|c| c.id != id) {
            return;
        }
        if st.capture.take().is_some() {
            send(&st, json!({ "type": "stop" }));
        }
        if let Some(c) = st.conn.take() {
            c.reader.abort();
        }
        st.format = None;
        st.cursor = None;
        st.permissions = None;
        st.displays.clear();
        tracing::info!(reason, "desktop_helper_disconnected");
    }

    fn on_helper_gone(&self, id: u64) {
        let mut st = self.state.lock();
        if st.conn.as_ref().is_none_or(|c| c.id != id) {
            return;
        }
        let had_hello = st.conn.take().is_some_and(|c| c.hello);
        st.capture = None;
        st.format = None;
        st.cursor = None;
        st.permissions = None;
        st.displays.clear();
        st.locked = false;
        if had_hello {
            tracing::warn!("desktop_helper_connection_lost");
        }
        self.close_all(
            &mut st,
            "unavailable",
            Some("The Mac helper stopped."),
            "helper_gone",
        );
    }

    fn on_packet(&self, id: u64, kind: u8, data: &[u8], at: Instant) {
        match kind {
            1 | 2 | 4 | 5 => {
                let p = Packet {
                    kind,
                    data: Bytes::copy_from_slice(data),
                    at,
                };
                {
                    let mut st = self.state.lock();
                    if kind == 4 {
                        st.cursor = Some(p.clone());
                    } else if kind == 1 {
                        st.format = Some(p.clone());
                    } else if kind == 2 {
                        st.keyframes.last_capture = Some(now_secs());
                        if p.is_key() {
                            st.keyframes.emitted += 1;
                        }
                    }
                }
                let _ = self.packets.send(p);
            }
            3 => {
                tracing::debug!(message = %String::from_utf8_lossy(data), "desktop_helper_log");
            }
            6 => match serde_json::from_slice::<Value>(data) {
                Ok(v) => self.on_event(id, &v),
                Err(_) => tracing::debug!("desktop_helper_bad_event"),
            },
            _ => {}
        }
    }

    fn on_event(&self, id: u64, v: &Value) {
        if v["type"] == "consent" {
            if self.state.lock().conn.as_ref().is_none_or(|c| c.id != id) {
                return;
            }
            let session = v["session"].as_str().unwrap_or("");
            let decision = if v["granted"].as_bool().unwrap_or(false) {
                if v["always"].as_bool().unwrap_or(false) {
                    Decision::Always
                } else {
                    Decision::Once
                }
            } else if v["timeout"].as_bool().unwrap_or(false) {
                Decision::Timeout
            } else {
                Decision::Deny
            };
            self.answer(session, decision, None, Source::Helper);
            return;
        }
        let mut st = self.state.lock();
        if st.conn.as_ref().is_none_or(|c| c.id != id) {
            return;
        }
        match v["type"].as_str().unwrap_or("") {
            "hello" => {
                st.permissions = Some(v["permissions"].clone());
                st.displays = v["displays"].as_array().cloned().unwrap_or_default();
                let first = st.conn.as_ref().is_some_and(|c| !c.hello);
                if let Some(c) = st.conn.as_mut() {
                    c.hello = true;
                }
                if !first {
                    // Displays or permissions changed: tell the viewers.
                    for v in st.viewers.values() {
                        let _ = v.ctl.send(Ctl::Text(viewer_hello(&st, v.display)));
                    }
                }
            }
            "state" => {
                let locked = v["locked"].as_bool().unwrap_or(false);
                if locked != st.locked {
                    st.locked = locked;
                    let text = state_text(if locked { "locked" } else { "live" }, None);
                    for x in st.viewers.values().filter(|x| x.live) {
                        let _ = x.ctl.send(Ctl::Text(text.clone()));
                    }
                }
            }
            "error" => {
                let code = v["code"].as_str().unwrap_or("");
                let message = v["message"].as_str();
                tracing::warn!(code, "desktop_helper_error");
                if code == "permission_missing" {
                    let text = state_text("permission_missing", message);
                    for x in st.viewers.values() {
                        let _ = x.ctl.send(Ctl::Text(text.clone()));
                    }
                } else {
                    self.close_all(&mut st, "unavailable", message, "helper_error");
                }
            }
            "stop_requested" => {
                self.close_all(&mut st, "stopped", None, "mac");
            }
            _ => {}
        }
    }
}

async fn write_loop(mut w: OwnedWriteHalf, mut rx: mpsc::UnboundedReceiver<String>) {
    while let Some(mut line) = rx.recv().await {
        line.push('\n');
        if w.write_all(line.as_bytes()).await.is_err() {
            break;
        }
    }
    let _ = w.shutdown().await;
}
