//! Agent device access ("devices": `device_list`, `device_open`, `device_screenshot`,
//! `device_close`, plus the `agent-device` CLI bound to the opened device).
//!
//! Fondation installs the MIT-licensed `agent-device` CLI (Callstack) with npm into
//! `<state>/tools/agent-device/<version>` and hands the agent a command pinned to one device,
//! reusing an existing install first (`FONDATION_AGENT_DEVICE`, its own, or [`LEGACY_TOOLS_DIR`]):
//! `npm install` runs only when none is found, on `device_open` or on the panel's request.
//!
//! - [`session_server`] adds the `fondation-devices` MCP server to every agent session while
//!   "Allow agents to control devices" (`devices.agent_access`) is not turned off;
//! - [`agent_devices_router`] serves that server (`/mcp/agent-devices/{thread_id}`, bearer token
//!   shared with `fondation-browser`) and the panel routes: toolchain status and install,
//!   input (tap, swipe, text, keys) through the same `agent-device` session the agent uses, a
//!   long-polled live frame with change detection, the accessibility snapshot, and the device
//!   the last `device_open` focused (the Mac and iPhone panels follow it);
//! - Android: emulators and devices come from `adb` when it is on the machine; otherwise
//!   every Android path answers [`ANDROID_MISSING`].

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Arc, Mutex, OnceLock, PoisonError};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use axum::body::Body;
use axum::extract::{Path as AxumPath, Query, State};
use axum::http::{HeaderMap, StatusCode, header};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use base64::Engine;
use fondation_protocol::DeviceInfo;
use fondation_providers::{SessionMcp, SessionMcpServer};
use serde::Deserialize;
use serde_json::{Value, json};

use crate::{FondationRuntime, devices};

/// MCP server name the agent sees (`mcp__fondation-devices__device_open` in Claude).
pub const SERVER_NAME: &str = "fondation-devices";
/// `agent-device` version Fondation installs.
pub const AGENT_DEVICE_VERSION: &str = "0.21.41";
/// Home subfolder where another desktop agent app keeps `tools/agent-device` installs, reused.
const LEGACY_TOOLS_DIR: &str = ".t3";
/// Same KV key as the "Set up devices" sheet (`mcp_bridge::DEVICES_AGENT_ACCESS_KEY`).
pub const ACCESS_KEY: &str = crate::mcp_bridge::DEVICES_AGENT_ACCESS_KEY;

#[cfg(not(windows))]
pub const ON_NOTE: &str = "Fondation devices: the `fondation-devices` MCP tools (device_list, device_open, device_screenshot, device_close) open an iOS Simulator or Android Emulator in the user's Device panel, where the user watches it live on the Mac and iPhone. device_open returns an `agent-device` command pinned to that device: every app launch, deep link, tap, text entry, alert, setting, screenshot and recording goes through it (`open <app>` first, `help <command>` lists the options). Call device_close when done.";
/// Windows: Android only.
#[cfg(windows)]
pub const ON_NOTE: &str = "Fondation devices: the `fondation-devices` MCP tools (device_list, device_open, device_screenshot, device_close) open an Android Emulator in the user's Device panel, where the user watches it live on the PC and iPhone. device_open returns an `agent-device` command pinned to that device: every app launch, deep link, tap, text entry, alert, setting, screenshot and recording goes through it (`open <app>` first, `help <command>` lists the options). Call device_close when done.";

pub const OFF_MESSAGE: &str = "Agents are not allowed to control devices. Turn on Allow agents to control devices in Set up devices.";

pub const ANDROID_MISSING: &str = "Android is unavailable: adb was not found (Android SDK platform-tools). Install Android Studio or the platform-tools, make sure `adb` is on PATH or ANDROID_HOME is set, then restart Fondation.";

const NOT_INSTALLED: &str =
    "agent-device is not installed. Fondation installs it with npm on first use.";
const NODE_MISSING: &str = "Device automation needs Node.js (node and npm), which was not found. Install Node.js from nodejs.org, then retry.";

// ── Toolchain ──

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Toolchain {
    pub node: PathBuf,
    pub entry: PathBuf,
    pub version: String,
    /// `env`, `fondation` or `legacy`.
    pub source: &'static str,
}

fn home() -> PathBuf {
    fondation_platform::paths::home_dir_or("/")
}

fn is_exec(p: &Path) -> bool {
    p.is_file()
}

/// `node`: `FONDATION_NODE`, PATH, the usual install places, then a login shell (the app's
/// daemon starts with a short PATH).
pub fn find_node() -> Option<PathBuf> {
    static CACHE: Mutex<Option<PathBuf>> = Mutex::new(None);
    if let Some(p) = CACHE.lock().unwrap_or_else(PoisonError::into_inner).clone() {
        return Some(p);
    }
    let found = find_node_uncached();
    if let Some(p) = &found {
        *CACHE.lock().unwrap_or_else(PoisonError::into_inner) = Some(p.clone());
    }
    found
}

fn find_node_uncached() -> Option<PathBuf> {
    if let Some(p) = std::env::var_os("FONDATION_NODE").map(PathBuf::from)
        && is_exec(&p)
    {
        return Some(p);
    }
    // Windows: `node.exe`, then `node.cmd`, in PATH and the usual folders; no login shell.
    #[cfg(windows)]
    return fondation_providers::resolve_binary("node");
    #[cfg(not(windows))]
    find_node_unix()
}

#[cfg(not(windows))]
fn find_node_unix() -> Option<PathBuf> {
    if let Some(p) = which("node") {
        return Some(p);
    }
    let h = home();
    for c in [
        PathBuf::from("/opt/homebrew/bin/node"),
        PathBuf::from("/usr/local/bin/node"),
        h.join(".local/bin/node"),
        h.join(".volta/bin/node"),
    ] {
        if is_exec(&c) {
            return Some(c);
        }
    }
    let out = Command::new(fondation_platform::shell::posix_shell().program)
        .args(["-lc", "command -v node"])
        .output()
        .ok()?;
    let p = PathBuf::from(String::from_utf8_lossy(&out.stdout).trim());
    is_exec(&p).then_some(p)
}

fn which(bin: &str) -> Option<PathBuf> {
    if cfg!(windows) {
        return fondation_providers::resolve_binary(bin);
    }
    std::env::var_os("PATH").and_then(|paths| {
        std::env::split_paths(&paths)
            .map(|d| d.join(bin))
            .find(|p| is_exec(p))
    })
}

fn tool_dir(root: &Path, version: &str) -> PathBuf {
    root.join("tools").join("agent-device").join(version)
}

fn entry_in(dir: &Path) -> PathBuf {
    dir.join("node_modules/agent-device/bin/agent-device.mjs")
}

/// An install is complete when its entry exists and its sentinel file is there.
fn complete(dir: &Path) -> bool {
    entry_in(dir).is_file()
        && std::fs::read_to_string(dir.join(".install-complete"))
            .map(|s| !s.trim().is_empty())
            .unwrap_or(false)
}

/// Newest complete install under `<root>/tools/agent-device/*`.
fn newest_install(root: &Path) -> Option<(PathBuf, String)> {
    let base = root.join("tools").join("agent-device");
    let mut found: Vec<(Vec<u64>, PathBuf, String)> = std::fs::read_dir(&base)
        .ok()?
        .flatten()
        .filter_map(|e| {
            let v = e.file_name().to_string_lossy().to_string();
            let key: Vec<u64> = v.split('.').map(|p| p.parse().unwrap_or(0)).collect();
            complete(&e.path()).then(|| (key, e.path(), v))
        })
        .collect();
    found.sort();
    found.pop().map(|(_, p, v)| (p, v))
}

/// Finds an `agent-device` this daemon can run, without installing anything.
pub fn resolve(data_dir: &Path) -> Result<Toolchain, String> {
    let node = find_node().ok_or_else(|| NODE_MISSING.to_string())?;
    if let Some(p) = std::env::var_os("FONDATION_AGENT_DEVICE").map(PathBuf::from)
        && p.is_file()
    {
        return Ok(Toolchain {
            node,
            entry: p,
            version: "custom".into(),
            source: "env",
        });
    }
    if let Some((dir, version)) = newest_install(data_dir) {
        return Ok(Toolchain {
            node,
            entry: entry_in(&dir),
            version,
            source: "fondation",
        });
    }
    if let Some((dir, version)) = newest_install(&home().join(LEGACY_TOOLS_DIR)) {
        return Ok(Toolchain {
            node,
            entry: entry_in(&dir),
            version,
            source: "legacy",
        });
    }
    Err(NOT_INSTALLED.into())
}

/// `npm install --prefix <staging> agent-device@<pinned>`, then an atomic rename.
pub fn install(data_dir: &Path) -> Result<Toolchain, String> {
    static LOCK: Mutex<()> = Mutex::new(());
    let _guard = LOCK.lock().unwrap_or_else(PoisonError::into_inner);
    if let Ok(t) = resolve(data_dir) {
        return Ok(t);
    }
    let node = find_node().ok_or_else(|| NODE_MISSING.to_string())?;
    // Windows: `npm.cmd`; the extensionless `npm` next to it is a `sh` script.
    let npm_name = if cfg!(windows) { "npm.cmd" } else { "npm" };
    let npm = node
        .parent()
        .map(|d| d.join(npm_name))
        .filter(|p| is_exec(p))
        .or_else(|| which(npm_name))
        .ok_or_else(|| NODE_MISSING.to_string())?;
    let dir = tool_dir(data_dir, AGENT_DEVICE_VERSION);
    let parent = dir.parent().unwrap().to_path_buf();
    std::fs::create_dir_all(&parent).map_err(|e| e.to_string())?;
    let _ = std::fs::remove_dir_all(&dir);
    let staging = parent.join(format!(".staging-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&staging);
    std::fs::create_dir_all(&staging).map_err(|e| e.to_string())?;
    let path_env = fondation_platform::path_list::path_with(node.parent().unwrap_or(Path::new("")));
    let out = Command::new(&npm)
        .args(["install", "--prefix"])
        .arg(&staging)
        .args(["--no-fund", "--no-audit"])
        .arg(format!("agent-device@{AGENT_DEVICE_VERSION}"))
        .env("PATH", path_env)
        .output()
        .map_err(|e| format!("Could not run npm: {e}"))?;
    if !out.status.success() {
        let _ = std::fs::remove_dir_all(&staging);
        let err = String::from_utf8_lossy(&out.stderr);
        let tail: String = err
            .chars()
            .rev()
            .take(400)
            .collect::<Vec<_>>()
            .into_iter()
            .rev()
            .collect();
        return Err(format!(
            "Installing agent-device failed ({}): {tail}",
            out.status
        ));
    }
    std::fs::write(staging.join(".install-complete"), AGENT_DEVICE_VERSION)
        .map_err(|e| e.to_string())?;
    std::fs::rename(&staging, &dir).map_err(|e| e.to_string())?;
    resolve(data_dir)
}

fn resolve_or_install(data_dir: &Path) -> Result<Toolchain, String> {
    match resolve(data_dir) {
        Ok(t) => Ok(t),
        Err(e) if e == NOT_INSTALLED => install(data_dir),
        Err(e) => Err(e),
    }
}

// ── Android ──

/// `adb`: PATH, then `$ANDROID_HOME` / `$ANDROID_SDK_ROOT`, then the Android Studio default.
pub fn find_adb() -> Option<PathBuf> {
    if let Some(p) = which("adb") {
        return Some(p);
    }
    let mut roots: Vec<PathBuf> = ["ANDROID_HOME", "ANDROID_SDK_ROOT"]
        .iter()
        .filter_map(|k| std::env::var_os(k).map(PathBuf::from))
        .collect();
    #[cfg(windows)]
    roots.extend(
        fondation_platform::paths::local_app_folders(&home())
            .into_iter()
            .map(|d| d.join("Android").join("Sdk")),
    );
    #[cfg(not(windows))]
    roots.push(home().join("Library/Android/sdk"));
    let adb = format!("adb{}", std::env::consts::EXE_SUFFIX);
    roots
        .into_iter()
        .map(|r| r.join("platform-tools").join(&adb))
        .find(|p| is_exec(p))
}

/// Parses `adb devices -l` (pure, unit-tested).
pub fn parse_adb_devices(out: &str) -> Vec<DeviceInfo> {
    out.lines()
        .skip_while(|l| !l.starts_with("List of devices"))
        .skip(1)
        .filter_map(|l| {
            let mut parts = l.split_whitespace();
            let serial = parts.next()?.to_string();
            let state = parts.next()?.to_string();
            let model = parts
                .find_map(|p| p.strip_prefix("model:"))
                .map(|m| m.replace('_', " "))
                .unwrap_or_else(|| serial.clone());
            Some(DeviceInfo {
                id: serial,
                name: model,
                platform: "android".into(),
                runtime: "Android".into(),
                state: if state == "device" {
                    "Booted".into()
                } else {
                    state
                },
                is_available: true,
            })
        })
        .collect()
}

pub fn android_devices() -> Result<Vec<DeviceInfo>, String> {
    let adb = find_adb().ok_or_else(|| ANDROID_MISSING.to_string())?;
    let out = Command::new(adb)
        .args(["devices", "-l"])
        .output()
        .map_err(|e| e.to_string())?;
    Ok(parse_adb_devices(&String::from_utf8_lossy(&out.stdout)))
}

/// iOS simulators, then Android devices when adb exists.
pub fn all_devices() -> Vec<DeviceInfo> {
    let mut list = devices::list_devices();
    list.extend(android_devices().unwrap_or_default());
    list
}

fn find_device(id: &str) -> Option<DeviceInfo> {
    all_devices().into_iter().find(|d| d.id == id)
}

fn platform_of(id: &str) -> String {
    find_device(id)
        .map(|d| d.platform)
        .unwrap_or_else(|| "ios".into())
}

// ── Session, launcher, CLI ──

/// One `agent-device` session per device, shared by the agent and the panel (a device held by
/// one session refuses every other with DEVICE_IN_USE).
pub fn session_name(device_id: &str) -> String {
    let clean: String = device_id
        .chars()
        .filter(|c| c.is_ascii_alphanumeric())
        .take(12)
        .collect::<String>()
        .to_ascii_lowercase();
    format!("fondation-{clean}")
}

pub fn target_args(platform: &str, id: &str) -> Vec<String> {
    if platform == "android" {
        vec![
            "--platform".into(),
            "android".into(),
            "--serial".into(),
            id.into(),
        ]
    } else {
        vec![
            "--platform".into(),
            "ios".into(),
            "--udid".into(),
            id.into(),
        ]
    }
}

pub fn state_dir(data_dir: &Path) -> PathBuf {
    data_dir.join("devices").join("agent-device")
}

fn sh_quote(s: &str) -> String {
    if !s.is_empty()
        && s.chars()
            .all(|c| c.is_ascii_alphanumeric() || "_./:-".contains(c))
    {
        s.to_string()
    } else {
        format!("'{}'", s.replace('\'', "'\"'\"'"))
    }
}

/// The launcher script: the CLI pinned to one device and session (pure, unit-tested).
pub fn launcher_script(tc: &Toolchain, state: &Path, platform: &str, id: &str) -> String {
    let mut pinned = target_args(platform, id);
    pinned.push("--session".into());
    pinned.push(session_name(id));
    let pinned: Vec<String> = pinned.iter().map(|a| sh_quote(a)).collect();
    format!(
        "#!/bin/sh\n# Fondation: agent-device pinned to {id} ({platform}).\nexport AGENT_DEVICE_STATE_DIR={state}\nexport AGENT_DEVICE_NO_UPDATE_NOTIFIER=1\nexec {node} {entry} \"$@\" {pinned}\n",
        state = sh_quote(&state.to_string_lossy()),
        node = sh_quote(&tc.node.to_string_lossy()),
        entry = sh_quote(&tc.entry.to_string_lossy()),
        pinned = pinned.join(" "),
    )
}

pub fn write_launcher(
    data_dir: &Path,
    tc: &Toolchain,
    platform: &str,
    id: &str,
) -> Result<PathBuf, String> {
    let dir = data_dir
        .join("devices")
        .join("launchers")
        .join(session_name(id));
    std::fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
    let path = dir.join("agent-device");
    std::fs::write(
        &path,
        launcher_script(tc, &state_dir(data_dir), platform, id),
    )
    .map_err(|e| e.to_string())?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755))
            .map_err(|e| e.to_string())?;
    }
    Ok(path)
}

/// Runs the pinned CLI once; stdout on success, the CLI's error text otherwise.
pub fn run_cli(
    data_dir: &Path,
    platform: &str,
    id: &str,
    args: &[String],
) -> Result<String, String> {
    let tc = resolve_or_install(data_dir)?;
    let mut cmd = Command::new(&tc.node);
    cmd.arg(&tc.entry)
        .args(args)
        .args(target_args(platform, id))
        .args(["--session", &session_name(id)])
        .env("AGENT_DEVICE_STATE_DIR", state_dir(data_dir))
        .env("AGENT_DEVICE_NO_UPDATE_NOTIFIER", "1");
    let out = cmd.output().map_err(|e| e.to_string())?;
    let stdout = String::from_utf8_lossy(&out.stdout).trim().to_string();
    let stderr = String::from_utf8_lossy(&out.stderr).trim().to_string();
    let text = if stdout.is_empty() {
        stderr.clone()
    } else {
        stdout.clone()
    };
    if !out.status.success() || text.starts_with("Error") {
        return Err(if text.is_empty() {
            format!("agent-device exited with {}", out.status)
        } else {
            text
        });
    }
    Ok(stdout)
}

/// Runs a command that needs a session; opens one on the home screen first when missing.
fn run_in_session(
    data_dir: &Path,
    platform: &str,
    id: &str,
    args: &[String],
) -> Result<String, String> {
    match run_cli(data_dir, platform, id, args) {
        Err(e) if e.contains("SESSION_NOT_FOUND") => {
            // Bind to the app in front: the home screen would send it away, and never rotates.
            if platform == "android" || attach_front_app(data_dir, id).is_err() {
                let home_app = if platform == "android" {
                    "com.android.launcher3"
                } else {
                    "com.apple.springboard"
                };
                run_cli(data_dir, platform, id, &["open".into(), home_app.into()])?;
            }
            run_cli(data_dir, platform, id, args)
        }
        r => r,
    }
}

/// Newest running app of an iOS simulator from `launchctl list` (pure, unit-tested): the app a
/// panel tap most likely just opened. Skips the agent-device runner and system helpers.
pub fn newest_app(launchctl: &str) -> Option<String> {
    launchctl
        .lines()
        .filter_map(|l| {
            let mut cols = l.split('\t');
            let pid: u32 = cols.next()?.trim().parse().ok()?;
            let label = cols.nth(1)?.trim();
            let bundle = label
                .strip_prefix("UIKitApplication:")?
                .split('[')
                .next()?
                .to_string();
            // View services (iMessage apps under Safari) and Spotlight run beside the app in front.
            let helper = bundle.starts_with("com.callstack.agentdevice")
                || bundle.contains("WidgetRenderer")
                || bundle.contains("ViewService")
                || bundle == "com.apple.Spotlight"
                || bundle == "com.apple.springboard";
            (!helper).then_some((pid, bundle))
        })
        .max_by_key(|(pid, _)| *pid)
        .map(|(_, b)| b)
}

/// Text needs the session bound to the app in front. After the panel opened an app by tapping
/// its icon, the session still targets the home screen: attach it to that app (no relaunch).
fn attach_front_app(data_dir: &Path, id: &str) -> Result<(), String> {
    let out = Command::new("xcrun")
        .args(["simctl", "spawn", id, "launchctl", "list"])
        .output()
        .map_err(|e| e.to_string())?;
    let app = newest_app(&String::from_utf8_lossy(&out.stdout))
        .ok_or_else(|| "No app is open on the device.".to_string())?;
    run_cli(data_dir, "ios", id, &["open".into(), app]).map(|_| ())
}

/// Quick start, with Fondation's launcher path.
pub fn quick_start(d: &DeviceInfo, launcher: &Path) -> String {
    let cli = sh_quote(&launcher.to_string_lossy());
    let first_use = if d.platform == "ios" {
        "First use builds an XCTest runner and can take a couple of minutes; later commands are fast."
    } else {
        "The Android snapshot helper installs itself on first use."
    };
    [
        format!("The user is watching {} ({}) in the Device panel.", d.name, d.runtime),
        format!("Drive it with {cli}. It is bound to this device and session, so it needs no --platform, --udid, --serial or --session flags. Use this exact path; login shells may reset PATH."),
        "Every app launch, deep link, tap, text entry, alert, setting, screenshot and recording on this device goes through it. Run open <bundle-or-package-id> (apps lists them) before snapshots, CLI screenshots or input; it starts the session they need. Use device_screenshot just to look.".into(),
        format!("  {cli} open <bundle-or-package-id> --relaunch  # restarts the app"),
        format!("  {cli} open <bundle-or-package-id> <deep-link-url>"),
        format!("  {cli} snapshot -i  # accessibility tree with @eN refs"),
        format!("  {cli} press \"@e3\" --settle"),
        format!("  {cli} fill \"@e5\" \"text\" --settle"),
        format!("  {cli} type \"text\"  # appends to the focused field"),
        format!("  {cli} swipe <x1> <y1> <x2> <y2>"),
        format!("  {cli} alert accept"),
        format!("  {cli} settings appearance dark  # also text-size, permission grant <name>"),
        format!("  {cli} screenshot /tmp/screen.png"),
        format!("  {cli} record start /tmp/run.mp4  # record stop ends it"),
        format!("  {cli} help <command>  # exact options"),
        first_use.into(),
    ]
    .join("\n")
}

// ── Access and session injection ──

/// Absent = allowed (as before the setup sheet); an explicit `false` turns it off.
pub fn access_allowed(store: &fondation_store::FondationStore) -> bool {
    !matches!(store.get_kv(ACCESS_KEY), Ok(Some(Value::Bool(false))))
}

pub fn endpoint(http_port: u16, thread_id: &str) -> String {
    format!("http://127.0.0.1:{http_port}/mcp/agent-devices/{thread_id}")
}

/// What one session gets, from the setting (pure: unit-tested).
pub fn session_for_setting(on: bool, http_port: u16, thread_id: &str) -> SessionMcp {
    if !on {
        return SessionMcp::default();
    }
    SessionMcp {
        servers: vec![SessionMcpServer {
            name: SERVER_NAME.into(),
            url: endpoint(http_port, thread_id),
            headers: vec![(
                "Authorization".into(),
                crate::agent_tokens::bearer_for(thread_id),
            )],
            stdio: None,
        }],
        notes: vec![ON_NOTE.to_string()],
    }
}

/// Never on Windows: the device routes answer 501 there (`unsupported.rs`).
pub fn session_for(rt: &FondationRuntime, thread_id: &str) -> SessionMcp {
    session_for_setting(
        cfg!(unix) && access_allowed(&rt.store),
        rt.http_port,
        thread_id,
    )
}

// ── Live frames (long-polled, change-detected) ──

#[derive(Default)]
struct FrameSlot {
    jpeg: Arc<Vec<u8>>,
    etag: String,
    /// Pixel size of `jpeg` (the panel's orientation, see [`orientation_fix`]).
    size: Option<(u32, u32)>,
    /// Start sequence of the capture shown: a slower, older capture never replaces a newer one.
    seq: u64,
    last_request: Option<Instant>,
    running: bool,
    error: Option<String>,
}

/// Capture workers per device. One `simctl io screenshot` takes ~0.4 s, so a single loop gave
/// ~2.5 frames a second; staggered workers overlap the captures for a smoother stream.
const CAPTURE_WORKERS: u64 = 3;

mod image_header;
pub use image_header::image_size;

fn frame_size(id: &str) -> Option<(u32, u32)> {
    frames()
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .get(id)
        .and_then(|s| s.size)
}

fn frames() -> &'static Mutex<HashMap<String, FrameSlot>> {
    static M: OnceLock<Mutex<HashMap<String, FrameSlot>>> = OnceLock::new();
    M.get_or_init(Default::default)
}

fn fnv(bytes: &[u8]) -> String {
    let mut h: u64 = 0xcbf29ce484222325;
    for b in bytes {
        h ^= *b as u64;
        h = h.wrapping_mul(0x100000001b3);
    }
    format!("{h:016x}")
}

fn capture(platform: &str, id: &str) -> Result<Vec<u8>, String> {
    if platform == "android" {
        let adb = find_adb().ok_or_else(|| ANDROID_MISSING.to_string())?;
        let out = Command::new(adb)
            .args(["-s", id, "exec-out", "screencap", "-p"])
            .output()
            .map_err(|e| e.to_string())?;
        return if out.status.success() {
            Ok(out.stdout)
        } else {
            Err(String::from_utf8_lossy(&out.stderr).into())
        };
    }
    devices::screenshot_device(id, "jpeg")
}

/// Starts (once) the capture workers of a device. They stop 15 s after the last viewer request.
fn ensure_producer(id: &str) {
    {
        let mut m = frames().lock().unwrap_or_else(PoisonError::into_inner);
        let slot = m.entry(id.to_string()).or_default();
        slot.last_request = Some(Instant::now());
        if slot.running {
            return;
        }
        slot.running = true;
    }
    static SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);
    let alive = Arc::new(std::sync::atomic::AtomicU64::new(CAPTURE_WORKERS));
    for worker in 0..CAPTURE_WORKERS {
        let id = id.to_string();
        let alive = Arc::clone(&alive);
        std::thread::spawn(move || {
            let platform = platform_of(&id);
            // Staggered start: the workers' captures land between each other's.
            std::thread::sleep(Duration::from_millis(worker * 140));
            loop {
                let idle = {
                    let m = frames().lock().unwrap_or_else(PoisonError::into_inner);
                    m.get(&id)
                        .and_then(|s| s.last_request)
                        .map(|t| t.elapsed() > Duration::from_secs(15))
                        .unwrap_or(true)
                };
                if idle {
                    break;
                }
                let started = Instant::now();
                let seq = SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                let r = capture(&platform, &id);
                {
                    let mut m = frames().lock().unwrap_or_else(PoisonError::into_inner);
                    let slot = m.entry(id.clone()).or_default();
                    match r {
                        Ok(bytes) if seq > slot.seq => {
                            slot.seq = seq;
                            let tag = fnv(&bytes);
                            if tag != slot.etag {
                                slot.etag = tag;
                                slot.size = image_size(&bytes);
                                slot.jpeg = Arc::new(bytes);
                            }
                            slot.error = None;
                        }
                        Ok(_) => {}
                        Err(e) => slot.error = Some(e),
                    }
                }
                // A short pause keeps the CPU calm when a capture is faster than usual.
                let spent = started.elapsed();
                if spent < Duration::from_millis(120) {
                    std::thread::sleep(Duration::from_millis(120) - spent);
                }
            }
            if alive.fetch_sub(1, std::sync::atomic::Ordering::AcqRel) == 1
                && let Some(s) = frames()
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .get_mut(&id)
            {
                s.running = false;
            }
        });
    }
}

/// Waits up to `wait` for a frame whose tag differs from `since`.
async fn next_frame(
    id: &str,
    since: Option<&str>,
    wait: Duration,
) -> Result<Option<(Arc<Vec<u8>>, String)>, String> {
    let deadline = Instant::now() + wait;
    loop {
        ensure_producer(id);
        {
            let m = frames().lock().unwrap_or_else(PoisonError::into_inner);
            if let Some(s) = m.get(id) {
                if !s.etag.is_empty() && Some(s.etag.as_str()) != since {
                    return Ok(Some((Arc::clone(&s.jpeg), s.etag.clone())));
                }
                if s.etag.is_empty()
                    && let Some(e) = &s.error
                {
                    return Err(e.clone());
                }
            }
        }
        if Instant::now() >= deadline {
            return Ok(None);
        }
        tokio::time::sleep(Duration::from_millis(40)).await;
    }
}

// ── Panel input ──

/// Panel input. Coordinates are fractions of the screen (0 to 1), as the panel measures them.
#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(tag = "type", rename_all = "camelCase")]
pub enum PanelInput {
    /// `holdMs` turns the tap into a long press.
    #[serde(rename_all = "camelCase")]
    Tap {
        x: f64,
        y: f64,
        #[serde(default)]
        hold_ms: Option<u64>,
    },
    /// `durationMs` is how long the finger moved on the panel: a slow drag becomes a pan that
    /// follows it (a precise scroll), a quick one a fling.
    #[serde(rename_all = "camelCase")]
    Swipe {
        x1: f64,
        y1: f64,
        x2: f64,
        y2: f64,
        #[serde(default)]
        duration_ms: Option<u64>,
    },
    Text {
        text: String,
    },
    Key {
        key: String,
    },
    Open {
        app: String,
    },
    Snapshot,
}

/// Screen size in points, cached per device (from `snapshot --json`'s viewport).
fn viewports() -> &'static Mutex<HashMap<String, (f64, f64)>> {
    static M: OnceLock<Mutex<HashMap<String, (f64, f64)>>> = OnceLock::new();
    M.get_or_init(Default::default)
}

fn viewport(data_dir: &Path, platform: &str, id: &str) -> Result<(f64, f64), String> {
    if let Some(v) = viewports()
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .get(id)
    {
        return Ok(*v);
    }
    let out = run_in_session(
        data_dir,
        platform,
        id,
        &["snapshot".into(), "--json".into()],
    )?;
    let v: Value = serde_json::from_str(&out).map_err(|e| e.to_string())?;
    let vp = &v["data"]["viewport"];
    let size = (
        vp["width"].as_f64().unwrap_or(0.0),
        vp["height"].as_f64().unwrap_or(0.0),
    );
    if size.0 <= 0.0 || size.1 <= 0.0 {
        return Err("The device did not report its screen size.".into());
    }
    viewports()
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .insert(id.to_string(), size);
    Ok(size)
}

fn clamp01(v: f64) -> f64 {
    v.clamp(0.0, 1.0)
}

/// Screen size matched to the frame the user sees (pure, unit-tested): when the device turned
/// since the viewport was read (an agent, the Simulator menu), the frame is landscape while the
/// cached viewport is portrait, or the reverse, and the axes are swapped.
pub fn orientation_fix(size: (f64, f64), frame: Option<(u32, u32)>) -> (f64, f64) {
    match frame {
        Some((w, h)) if w != h && (w > h) != (size.0 > size.1) => (size.1, size.0),
        _ => size,
    }
}

/// Quicker than this, a drag is a fling (`swipe`); slower, it is a pan that follows the finger.
const FLING_MS: u64 = 280;

/// Translates panel input into CLI arguments (pure, unit-tested).
pub fn input_args(input: &PanelInput, size: (f64, f64)) -> Result<Vec<String>, String> {
    let pt = |x: f64, y: f64| -> [String; 2] {
        [
            format!("{}", (clamp01(x) * size.0).round() as i64),
            format!("{}", (clamp01(y) * size.1).round() as i64),
        ]
    };
    Ok(match input {
        PanelInput::Tap { x, y, hold_ms } => {
            let [a, b] = pt(*x, *y);
            let mut v = vec!["press".into(), a, b];
            if let Some(ms) = hold_ms.filter(|ms| *ms > 0) {
                v.push("--hold-ms".into());
                v.push(ms.min(5000).to_string());
            }
            v
        }
        PanelInput::Swipe {
            x1,
            y1,
            x2,
            y2,
            duration_ms,
        } => {
            let [a, b] = pt(*x1, *y1);
            let [c, d] = pt(*x2, *y2);
            match duration_ms.filter(|ms| *ms >= FLING_MS) {
                Some(ms) => {
                    let dx = c.parse::<i64>().unwrap_or(0) - a.parse::<i64>().unwrap_or(0);
                    let dy = d.parse::<i64>().unwrap_or(0) - b.parse::<i64>().unwrap_or(0);
                    vec![
                        "gesture".into(),
                        "pan".into(),
                        a,
                        b,
                        dx.to_string(),
                        dy.to_string(),
                        ms.min(3000).to_string(),
                        "--no-post-gesture-stabilization".into(),
                    ]
                }
                None => vec![
                    "swipe".into(),
                    a,
                    b,
                    c,
                    d,
                    "--no-post-gesture-stabilization".into(),
                ],
            }
        }
        PanelInput::Text { text } if text.is_empty() => return Err("Nothing to type.".into()),
        PanelInput::Text { text } => vec!["type".into(), text.clone()],
        PanelInput::Key { key } => match key.as_str() {
            "home" => vec!["home".into()],
            "rotate" => return Err("rotate is resolved against the frame".into()),
            "back" => vec!["back".into()],
            "enter" | "return" => vec!["keyboard".into(), "enter".into()],
            "appSwitcher" | "app-switcher" => vec!["app-switcher".into()],
            // Android only: iOS Simulators refuse hardware buttons (agent-device says so).
            "volumeUp" => vec!["hardware-button".into(), "volume-up".into()],
            "volumeDown" => vec!["hardware-button".into(), "volume-down".into()],
            "lock" | "power" => vec!["hardware-button".into(), "power".into()],
            "rotateLeft" => vec!["orientation".into(), "landscape-left".into()],
            "rotateRight" => vec!["orientation".into(), "landscape-right".into()],
            "portrait" => vec!["orientation".into(), "portrait".into()],
            other => return Err(format!("Unknown key \"{other}\"")),
        },
        PanelInput::Open { app } if app.trim().is_empty() => return Err("Missing app".into()),
        PanelInput::Open { app } => vec!["open".into(), app.trim().into()],
        PanelInput::Snapshot => vec!["snapshot".into(), "-i".into()],
    })
}

fn needs_viewport(input: &PanelInput) -> bool {
    matches!(input, PanelInput::Tap { .. } | PanelInput::Swipe { .. })
}

/// One input at a time per device: `agent-device` mutations run serially, and the panel's text
/// then Return must reach the device in that order.
fn input_lock(id: &str) -> Arc<Mutex<()>> {
    static M: OnceLock<Mutex<HashMap<String, Arc<Mutex<()>>>>> = OnceLock::new();
    let mut m = M
        .get_or_init(Default::default)
        .lock()
        .unwrap_or_else(PoisonError::into_inner);
    Arc::clone(m.entry(id.to_string()).or_default())
}

/// "rotate" turns the device to the other orientation than the frame shows (pure, unit-tested).
pub fn rotate_target(frame: Option<(u32, u32)>) -> &'static str {
    match frame {
        Some((w, h)) if w > h => "portrait",
        _ => "rotateLeft",
    }
}

pub fn perform_input(data_dir: &Path, id: &str, input: &PanelInput) -> Result<String, String> {
    let lock = input_lock(id);
    let _serial = lock.lock().unwrap_or_else(|e| e.into_inner());
    let rotated;
    let input = match input {
        PanelInput::Key { key } if key == "rotate" => {
            rotated = PanelInput::Key {
                key: rotate_target(frame_size(id)).into(),
            };
            &rotated
        }
        other => other,
    };
    let platform = platform_of(id);
    // Fast path: taps, swipes and Home go straight to the simulator's HID port (a few ms)
    // instead of a Node process and an XCTest round trip (~1.4 s each, 9 s for the first).
    // A landscape JPEG frame (simctl rotates it) would not match the framebuffer's axes.
    let landscape_jpeg = matches!(frame_size(id), Some((w, h)) if w > h);
    if platform == "ios"
        && !landscape_jpeg
        && let Some(Ok(())) = crate::sim_stream::hid_input(data_dir, id, input)
    {
        devices::record_event(id, &input_label(input), true);
        return Ok(String::new());
    }
    let size = if needs_viewport(input) {
        orientation_fix(viewport(data_dir, &platform, id)?, frame_size(id))
    } else {
        (0.0, 0.0)
    };
    let args = input_args(input, size)?;
    if matches!(input, PanelInput::Key { key } if key.starts_with("rotate") || key == "portrait") {
        viewports()
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .remove(id);
    }
    let mut r = if matches!(input, PanelInput::Open { .. }) {
        run_cli(data_dir, &platform, id, &args)
    } else {
        run_in_session(data_dir, &platform, id, &args)
    };
    let typing = matches!(input, PanelInput::Text { .. } | PanelInput::Key { .. });
    if platform == "ios"
        && typing
        && let Err(e) = &r
        && (e.contains("TEXT_INPUT_NOT_FOCUSED") || e.contains("keyboard_return_unavailable"))
    {
        r = attach_front_app(data_dir, id).and_then(|_| run_cli(data_dir, &platform, id, &args));
    }
    devices::record_event(id, &input_label(input), r.is_ok());
    r.map_err(|e| readable_input_error(&e))
}

fn input_label(input: &PanelInput) -> String {
    match input {
        PanelInput::Tap {
            hold_ms: Some(_), ..
        } => "Long press".to_string(),
        PanelInput::Tap { .. } => "Tap".to_string(),
        PanelInput::Swipe { .. } => "Swipe".into(),
        PanelInput::Text { .. } => "Type text".into(),
        PanelInput::Key { key } => format!("Press {key}"),
        PanelInput::Open { app } => format!("Open {app}"),
        PanelInput::Snapshot => "Snapshot".into(),
    }
}

/// One `agent-device` daemon at a time per simulator: when another tool holds it (DEVICE_IN_USE),
/// say so plainly instead of echoing the CLI's log paths (pure, unit-tested).
pub fn readable_input_error(e: &str) -> String {
    if e.contains("DEVICE_IN_USE") || e.contains("already owned by another agent-device daemon") {
        return "Another tool is controlling this device (an agent in another app or another Fondation). Close the device there, then try again.".into();
    }
    e.to_string()
}

/// Hook for `/api/devices/{id}/action`: Home, lock, volume and rotation.
fn action_input(data_dir: &Path, id: &str, action: &devices::DeviceAction) -> Result<(), String> {
    let key = match action {
        devices::DeviceAction::PressButton { button } => match button.as_str() {
            "home" => "home",
            "app-switcher" | "appSwitcher" => "appSwitcher",
            "lock" | "power" => "lock",
            "volumeUp" | "volume-up" => "volumeUp",
            "volumeDown" | "volume-down" => "volumeDown",
            other => return Err(format!("agent-device cannot press \"{other}\".")),
        },
        devices::DeviceAction::Rotate => "rotate",
        devices::DeviceAction::SetOrientation { value } => match value.as_str() {
            "portrait" => "portrait",
            "landscapeLeft" | "landscape-left" => "rotateLeft",
            _ => "rotateRight",
        },
        _ => return Err("Unsupported".into()),
    };
    perform_input(data_dir, id, &PanelInput::Key { key: key.into() }).map(|_| ())
}

// ── Focus (the device the last device_open showed) ──

fn focus_key() -> &'static str {
    "devices.focus"
}

fn set_focus(rt: &FondationRuntime, id: &str, thread_id: &str) {
    let at = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0);
    let _ = rt.store.put_kv(
        focus_key(),
        &json!({ "deviceId": id, "threadId": thread_id, "at": at }),
        at as i64,
    );
}

// ── MCP server ──

fn tool_list() -> Value {
    let id = json!({ "type": "string", "description": "Device id from device_list." });
    let host = json!({ "type": "string", "description": "Host id from device_list (\"local\")." });
    json!([
        { "name": "device_list", "description": "List the iOS Simulators and Android Emulators this machine can open, with their state.", "inputSchema": { "type": "object", "properties": {} } },
        { "name": "device_open", "description": "Open a simulator or emulator for this thread. Pass `deviceId` and `hostId` from `device_list`. Boots it if needed and shows it in the user's Device panel. Returns the `agent-device` CLI call pinned to that device. Drive the device with that CLI.", "inputSchema": { "type": "object", "properties": { "deviceId": id, "hostId": host }, "required": ["deviceId"] } },
        { "name": "device_screenshot", "description": "Get a PNG of an open device's screen, to look at it. Interact through the agent-device CLI from device_open.", "inputSchema": { "type": "object", "properties": { "deviceId": id, "hostId": host }, "required": ["deviceId"] } },
        { "name": "device_close", "description": "End this thread's session on a device. Pass shutdown: true to also shut the simulator or emulator down.", "inputSchema": { "type": "object", "properties": { "deviceId": id, "hostId": host, "shutdown": { "type": "boolean" } }, "required": ["deviceId"] } }
    ])
}

fn text_result(text: impl Into<String>, is_error: bool) -> Value {
    json!({ "content": [{ "type": "text", "text": text.into() }], "isError": is_error })
}

fn device_arg(args: &Value) -> Result<String, String> {
    args.get("deviceId")
        .or_else(|| args.get("device_id"))
        .and_then(Value::as_str)
        .filter(|s| !s.trim().is_empty())
        .map(str::to_string)
        .ok_or_else(|| "missing deviceId".to_string())
}

async fn blocking<T: Send + 'static>(f: impl FnOnce() -> T + Send + 'static) -> Result<T, String> {
    tokio::task::spawn_blocking(f)
        .await
        .map_err(|e| e.to_string())
}

pub async fn call_tool(
    rt: &Arc<FondationRuntime>,
    thread_id: &str,
    name: &str,
    args: &Value,
) -> Value {
    if !matches!(
        name,
        "device_list" | "device_open" | "device_screenshot" | "device_close"
    ) {
        return text_result(format!("Unknown tool {name}."), true);
    }
    if !access_allowed(&rt.store) {
        return text_result(OFF_MESSAGE, true);
    }
    if let Some(h) = args.get("hostId").and_then(Value::as_str)
        && !h.is_empty()
        && h != "local"
    {
        return text_result(
            format!(
                "Unknown host {h}. Fondation drives this machine's devices only (hostId \"local\")."
            ),
            true,
        );
    }
    let data_dir = rt.store.data_dir().to_path_buf();
    match name {
        "device_list" => {
            let (list, android) = blocking(|| (all_devices(), android_devices().err()))
                .await
                .unwrap_or_default();
            let rows: Vec<Value> = list
                .iter()
                .map(|d| json!({ "deviceId": d.id, "hostId": "local", "name": d.name, "platform": d.platform, "version": d.runtime, "state": d.state }))
                .collect();
            let mut out = json!({ "devices": rows });
            if let Some(a) = android {
                out["android"] = json!(a);
            }
            text_result(
                serde_json::to_string_pretty(&out).unwrap_or_default(),
                false,
            )
        }
        "device_open" => {
            let id = match device_arg(args) {
                Ok(i) => i,
                Err(e) => return text_result(e, true),
            };
            let r = blocking(move || -> Result<String, String> {
                let d =
                    find_device(&id).ok_or_else(|| format!("No device {id}. Call device_list."))?;
                if d.platform == "ios" && d.state != "Booted" {
                    devices::boot_device(&d.id)?;
                }
                let tc = resolve_or_install(&data_dir)?;
                let launcher = write_launcher(&data_dir, &tc, &d.platform, &d.id)?;
                Ok(format!("{}\n{}", d.id, quick_start(&d, &launcher)))
            })
            .await
            .and_then(|r| r);
            match r {
                Ok(s) => {
                    let (id, text) = s.split_once('\n').unwrap_or(("", &s));
                    set_focus(rt, id, thread_id);
                    devices::record_event(id, "Agent opened the device", true);
                    text_result(text, false)
                }
                Err(e) => text_result(e, true),
            }
        }
        "device_screenshot" => {
            let id = match device_arg(args) {
                Ok(i) => i,
                Err(e) => return text_result(e, true),
            };
            let r = blocking(move || {
                let platform = platform_of(&id);
                if platform == "android" {
                    capture(&platform, &id)
                } else {
                    devices::screenshot_device(&id, "png")
                }
            })
            .await
            .and_then(|r| r);
            match r {
                Ok(png) => {
                    json!({ "content": [{ "type": "image", "data": base64::engine::general_purpose::STANDARD.encode(png), "mimeType": "image/png" }], "isError": false })
                }
                Err(e) => text_result(e, true),
            }
        }
        _ => {
            let id = match device_arg(args) {
                Ok(i) => i,
                Err(e) => return text_result(e, true),
            };
            let shutdown = args.get("shutdown").and_then(Value::as_bool) == Some(true);
            let r = blocking(move || -> Result<String, String> {
                let platform = platform_of(&id);
                let closed = run_cli(&data_dir, &platform, &id, &["close".into()]);
                if shutdown && platform == "ios" {
                    devices::shutdown_device(&id)?;
                }
                devices::record_event(&id, "Agent closed the device", true);
                Ok(match closed {
                    Ok(_) => format!(
                        "Closed the agent-device session{}.",
                        if shutdown {
                            " and shut the device down"
                        } else {
                            ""
                        }
                    ),
                    Err(_) => format!(
                        "No agent-device session was open{}.",
                        if shutdown {
                            "; the device is shut down"
                        } else {
                            ""
                        }
                    ),
                })
            })
            .await
            .and_then(|r| r);
            match r {
                Ok(s) => text_result(s, false),
                Err(e) => text_result(e, true),
            }
        }
    }
}

pub async fn rpc(rt: &Arc<FondationRuntime>, thread_id: &str, msg: Value) -> Option<Value> {
    let id = msg.get("id").cloned()?;
    let method = msg.get("method").and_then(Value::as_str).unwrap_or("");
    let params = msg.get("params").cloned().unwrap_or(json!({}));
    let result = match method {
        "initialize" => {
            #[allow(clippy::manual_unwrap_or)]
            let version = match params.get("protocolVersion").and_then(Value::as_str) {
                Some(v @ ("2024-11-05" | "2025-03-26" | "2025-06-18")) => v,
                _ => "2025-03-26",
            };
            Ok(json!({
                "protocolVersion": version,
                "capabilities": { "tools": { "listChanged": false } },
                "serverInfo": { "name": SERVER_NAME, "version": env!("CARGO_PKG_VERSION") },
                "instructions": ON_NOTE,
            }))
        }
        "ping" => Ok(json!({})),
        "tools/list" => Ok(json!({ "tools": tool_list() })),
        "tools/call" => {
            let name = params
                .get("name")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string();
            let args = params
                .get("arguments")
                .cloned()
                .filter(Value::is_object)
                .unwrap_or(json!({}));
            Ok(call_tool(rt, thread_id, &name, &args).await)
        }
        other => Err(json!({ "code": -32601, "message": format!("Unknown method: {other}") })),
    };
    Some(match result {
        Ok(r) => json!({ "jsonrpc": "2.0", "id": id, "result": r }),
        Err(e) => json!({ "jsonrpc": "2.0", "id": id, "error": e }),
    })
}

async fn mcp_handle(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
    headers: HeaderMap,
    Json(body): Json<Value>,
) -> Response {
    if !crate::agent_tokens::authorized(&headers, &thread_id) {
        return crate::agent_tokens::unauthorized();
    }
    if let Value::Array(items) = body {
        let mut out = Vec::new();
        for item in items {
            if let Some(r) = rpc(&rt, &thread_id, item).await {
                out.push(r);
            }
        }
        return if out.is_empty() {
            StatusCode::ACCEPTED.into_response()
        } else {
            Json(Value::Array(out)).into_response()
        };
    }
    match rpc(&rt, &thread_id, body).await {
        Some(r) => Json(r).into_response(),
        None => StatusCode::ACCEPTED.into_response(),
    }
}

async fn no_stream() -> StatusCode {
    StatusCode::METHOD_NOT_ALLOWED
}

// ── Panel routes ──

type ApiErr = (StatusCode, Json<Value>);

fn api_err(code: StatusCode, msg: impl Into<String>) -> ApiErr {
    (code, Json(json!({ "error": msg.into() })))
}

async fn api_toolchain(State(rt): State<Arc<FondationRuntime>>) -> Json<Value> {
    let data_dir = rt.store.data_dir().to_path_buf();
    let (tc, adb) = blocking(move || (resolve(&data_dir), find_adb()))
        .await
        .unwrap_or((Err("".into()), None));
    Json(json!({
        "agentDevice": match &tc {
            Ok(t) => json!({ "installed": true, "version": t.version, "source": t.source, "entry": t.entry, "node": t.node }),
            Err(e) => json!({ "installed": false, "reason": e, "version": AGENT_DEVICE_VERSION }),
        },
        "input": tc.is_ok(),
        "android": match adb {
            Some(p) => json!({ "available": true, "adb": p }),
            None => json!({ "available": false, "reason": ANDROID_MISSING }),
        },
        "remoteHosts": { "available": false, "reason": "SSH device hosts are not supported yet: Fondation drives the devices of the machine that runs its daemon." },
        "agentAccess": access_allowed(&rt.store),
    }))
}

async fn api_toolchain_install(
    State(rt): State<Arc<FondationRuntime>>,
) -> Result<Json<Value>, ApiErr> {
    let data_dir = rt.store.data_dir().to_path_buf();
    let t = blocking(move || install(&data_dir))
        .await
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e))?
        .map_err(|e| api_err(StatusCode::BAD_REQUEST, e))?;
    Ok(Json(
        json!({ "ok": true, "version": t.version, "source": t.source }),
    ))
}

async fn api_input(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(device_id): AxumPath<String>,
    Json(input): Json<PanelInput>,
) -> Result<Json<Value>, ApiErr> {
    let data_dir = rt.store.data_dir().to_path_buf();
    let out = blocking(move || perform_input(&data_dir, &device_id, &input))
        .await
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e))?
        .map_err(|e| api_err(StatusCode::BAD_REQUEST, e))?;
    Ok(Json(json!({ "ok": true, "output": out })))
}

#[derive(Deserialize)]
struct FrameQuery {
    since: Option<String>,
    #[serde(rename = "waitMs")]
    wait_ms: Option<u64>,
}

/// `GET /api/devices/{id}/frame?since=<etag>&waitMs=<ms>`: the newest JPEG frame, held until it
/// differs from `since` (or `If-None-Match`), 304 when nothing changed in time.
async fn api_frame(
    AxumPath(device_id): AxumPath<String>,
    Query(q): Query<FrameQuery>,
    headers: HeaderMap,
) -> Response {
    let since = q.since.or_else(|| {
        headers
            .get(header::IF_NONE_MATCH)
            .and_then(|v| v.to_str().ok())
            .map(|s| s.trim_matches('"').to_string())
    });
    let wait = Duration::from_millis(q.wait_ms.unwrap_or(1500).min(5000));
    match next_frame(&device_id, since.as_deref(), wait).await {
        Ok(Some((jpeg, tag))) => Response::builder()
            .status(StatusCode::OK)
            .header(
                header::CONTENT_TYPE,
                if jpeg.starts_with(&[0x89, b'P']) {
                    "image/png"
                } else {
                    "image/jpeg"
                },
            )
            .header(header::ETAG, format!("\"{tag}\""))
            .header(header::CACHE_CONTROL, "no-store")
            .body(Body::from(jpeg.as_ref().clone()))
            .unwrap(),
        Ok(None) => StatusCode::NOT_MODIFIED.into_response(),
        Err(e) => api_err(StatusCode::BAD_REQUEST, e).into_response(),
    }
}

async fn api_focus(State(rt): State<Arc<FondationRuntime>>) -> Json<Value> {
    Json(
        rt.store
            .get_kv(focus_key())
            .ok()
            .flatten()
            .unwrap_or(Value::Null),
    )
}

pub fn agent_devices_router(rt: Arc<FondationRuntime>) -> Router {
    let data_dir = rt.store.data_dir().to_path_buf();
    crate::sim_stream::prewarm(data_dir.clone());
    devices::set_input_fallback(Box::new(move |id, action| {
        action_input(&data_dir, id, action)
    }));
    Router::new()
        .route(
            "/mcp/agent-devices/{thread_id}",
            post(mcp_handle).get(no_stream).delete(no_stream),
        )
        .route("/api/devices/toolchain", get(api_toolchain))
        .route(
            "/api/devices/toolchain/install",
            post(api_toolchain_install),
        )
        .route("/api/devices/focus", get(api_focus))
        .route("/api/devices/{device_id}/input", post(api_input))
        .route("/api/devices/{device_id}/frame", get(api_frame))
        .route(
            "/api/devices/{device_id}/stream",
            get(crate::sim_stream::ws_stream),
        )
        .with_state(rt)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tc() -> Toolchain {
        Toolchain {
            node: "/usr/local/bin/node".into(),
            entry: "/Users/x/.fondation/tools/agent-device/0.21.41/node_modules/agent-device/bin/agent-device.mjs".into(),
            version: "0.21.41".into(),
            source: "legacy",
        }
    }

    #[test]
    fn launcher_pins_device_and_session() {
        let s = launcher_script(
            &tc(),
            Path::new("/data dir/devices/agent-device"),
            "ios",
            "414A9BF3-B1F5",
        );
        assert!(s.starts_with("#!/bin/sh\n"));
        assert!(s.contains("export AGENT_DEVICE_STATE_DIR='/data dir/devices/agent-device'"));
        assert!(s.contains("exec /usr/local/bin/node /Users/x/.fondation/tools/agent-device/0.21.41/node_modules/agent-device/bin/agent-device.mjs \"$@\" --platform ios --udid 414A9BF3-B1F5 --session fondation-414a9bf3b1f5"));
        let a = launcher_script(&tc(), Path::new("/d"), "android", "emulator-5554");
        assert!(a.contains(
            "--platform android --serial emulator-5554 --session fondation-emulator5554"
        ));
    }

    #[test]
    fn panel_input_maps_to_cli_points() {
        let size = (402.0, 874.0);
        assert_eq!(
            input_args(
                &PanelInput::Tap {
                    x: 0.5,
                    y: 0.365,
                    hold_ms: None
                },
                size
            )
            .unwrap(),
            vec!["press", "201", "319"]
        );
        assert_eq!(
            input_args(
                &PanelInput::Tap {
                    x: 1.4,
                    y: -1.0,
                    hold_ms: None
                },
                size
            )
            .unwrap(),
            vec!["press", "402", "0"]
        );
        assert_eq!(
            input_args(
                &PanelInput::Tap {
                    x: 0.5,
                    y: 0.5,
                    hold_ms: Some(700)
                },
                size
            )
            .unwrap(),
            vec!["press", "201", "437", "--hold-ms", "700"]
        );
        assert_eq!(
            input_args(
                &PanelInput::Swipe {
                    x1: 0.5,
                    y1: 0.8,
                    x2: 0.5,
                    y2: 0.2,
                    duration_ms: Some(120)
                },
                size
            )
            .unwrap(),
            vec![
                "swipe",
                "201",
                "699",
                "201",
                "175",
                "--no-post-gesture-stabilization"
            ]
        );
        assert_eq!(
            input_args(
                &PanelInput::Swipe {
                    x1: 0.5,
                    y1: 0.8,
                    x2: 0.5,
                    y2: 0.2,
                    duration_ms: Some(900)
                },
                size
            )
            .unwrap(),
            vec![
                "gesture",
                "pan",
                "201",
                "699",
                "0",
                "-524",
                "900",
                "--no-post-gesture-stabilization"
            ]
        );
        assert_eq!(
            input_args(
                &PanelInput::Text {
                    text: "hé 'x'".into()
                },
                size
            )
            .unwrap(),
            vec!["type", "hé 'x'"]
        );
        assert!(input_args(&PanelInput::Text { text: "".into() }, size).is_err());
        assert_eq!(
            input_args(&PanelInput::Key { key: "home".into() }, size).unwrap(),
            vec!["home"]
        );
        assert_eq!(
            input_args(
                &PanelInput::Key {
                    key: "enter".into()
                },
                size
            )
            .unwrap(),
            vec!["keyboard", "enter"]
        );
        assert_eq!(
            input_args(
                &PanelInput::Key {
                    key: "volumeUp".into()
                },
                size
            )
            .unwrap(),
            vec!["hardware-button", "volume-up"]
        );
        assert!(input_args(&PanelInput::Key { key: "siri".into() }, size).is_err());
        let j: PanelInput =
            serde_json::from_value(json!({ "type": "tap", "x": 0.1, "y": 0.2 })).unwrap();
        assert_eq!(
            j,
            PanelInput::Tap {
                x: 0.1,
                y: 0.2,
                hold_ms: None
            }
        );
        let j: PanelInput = serde_json::from_value(
            json!({ "type": "swipe", "x1": 0.1, "y1": 0.2, "x2": 0.3, "y2": 0.4, "durationMs": 500 }),
        )
        .unwrap();
        assert!(matches!(
            j,
            PanelInput::Swipe {
                duration_ms: Some(500),
                ..
            }
        ));
    }

    #[test]
    fn frame_orientation_drives_mapping_and_rotation() {
        assert_eq!(
            orientation_fix((402.0, 874.0), Some((2622, 1206))),
            (874.0, 402.0)
        );
        assert_eq!(
            orientation_fix((402.0, 874.0), Some((1206, 2622))),
            (402.0, 874.0)
        );
        assert_eq!(orientation_fix((402.0, 874.0), None), (402.0, 874.0));
        assert_eq!(rotate_target(Some((2622, 1206))), "portrait");
        assert_eq!(rotate_target(Some((1206, 2622))), "rotateLeft");
        assert_eq!(rotate_target(None), "rotateLeft");
    }

    #[test]
    fn device_in_use_reads_plainly() {
        assert!(
            readable_input_error("Error (DEVICE_IN_USE): ios device X is owned by session")
                .starts_with("Another tool is controlling this device")
        );
        assert_eq!(readable_input_error("Nothing to type."), "Nothing to type.");
    }

    #[test]
    fn reads_png_and_jpeg_sizes() {
        let mut png = vec![0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13];
        png.extend_from_slice(b"IHDR");
        png.extend_from_slice(&1206u32.to_be_bytes());
        png.extend_from_slice(&2622u32.to_be_bytes());
        assert_eq!(image_size(&png), Some((1206, 2622)));
        // SOI, APP0 (len 4), SOF0 (h 2622, w 1206).
        let jpeg = vec![
            0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x04, 0x00, 0x00, 0xFF, 0xC0, 0x00, 0x11, 0x08, 0x0A,
            0x3E, 0x04, 0xB6, 0x03, 0x00, 0x00,
        ];
        assert_eq!(image_size(&jpeg), Some((1206, 2622)));
        assert_eq!(image_size(b"nope"), None);
    }

    #[test]
    fn newest_app_skips_helpers() {
        let l = "46145\t0\tUIKitApplication:com.apple.Preferences[e90d][rb-legacy]\n43172\t0\tUIKitApplication:com.apple.Spotlight[487e]\n50000\t0\tUIKitApplication:com.callstack.agentdevice.runner.uitests.xctrunner[d596]\n49000\t0\tUIKitApplication:com.apple.chrono.WidgetRenderer-Default[f0d1]\n-\t0\tUIKitApplication:com.x.y[1]\n";
        assert_eq!(newest_app(l).as_deref(), Some("com.apple.Preferences"));
        assert_eq!(newest_app(""), None);
        let safari = "24378\t0\tUIKitApplication:com.apple.Spotlight[2c12][rb-legacy]\n24385\t0\tUIKitApplication:com.apple.mobilesafari[8bea][rb-legacy]\n24446\t0\tUIKitApplication:com.apple.iMessageAppsViewService[5aaa][rb-legacy]\n";
        assert_eq!(
            newest_app(safari).as_deref(),
            Some("com.apple.mobilesafari")
        );
    }

    #[test]
    fn parses_adb_devices() {
        let out = "List of devices attached\nemulator-5554          device product:sdk_gphone64_arm64 model:sdk_gphone64_arm64 device:emu64a transport_id:1\nR58M offline\n\n";
        let l = parse_adb_devices(out);
        assert_eq!(l.len(), 2);
        assert_eq!(l[0].id, "emulator-5554");
        assert_eq!(l[0].name, "sdk gphone64 arm64");
        assert_eq!(l[0].platform, "android");
        assert_eq!(l[0].state, "Booted");
        assert_eq!(l[1].state, "offline");
        assert!(parse_adb_devices("").is_empty());
    }

    #[test]
    fn session_injection_follows_the_setting() {
        let on = session_for_setting(true, 50338, "thr_1");
        let args = fondation_providers::session_mcp::claude_args(&on);
        assert!(args.iter().any(|a| a.starts_with("--mcp-config=")
            && a.contains("\"fondation-devices\"")
            && a.contains("/mcp/agent-devices/thr_1")));
        assert!(
            args.iter()
                .any(|a| a == "--allowedTools=mcp__fondation-devices")
        );
        assert!(session_for_setting(false, 50338, "thr_1").is_empty());
    }

    #[test]
    fn tools_keep_their_public_names() {
        let names: Vec<String> = tool_list()
            .as_array()
            .unwrap()
            .iter()
            .map(|t| t["name"].as_str().unwrap().to_string())
            .collect();
        assert_eq!(
            names,
            [
                "device_list",
                "device_open",
                "device_screenshot",
                "device_close"
            ]
        );
    }

    #[test]
    fn quick_start_names_the_launcher() {
        let d = DeviceInfo {
            id: "U".into(),
            name: "iPhone".into(),
            platform: "ios".into(),
            runtime: "iOS 27.2".into(),
            state: "Booted".into(),
            is_available: true,
        };
        let q = quick_start(&d, Path::new("/x/agent-device"));
        assert!(q.starts_with("The user is watching iPhone (iOS 27.2) in the Device panel."));
        assert!(q.contains("/x/agent-device snapshot -i"));
        assert!(q.contains("XCTest runner"));
    }
}
