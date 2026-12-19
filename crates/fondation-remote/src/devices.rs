//! Panneau Device (parité T3 "DevicePanel") : découverte des simulateurs iOS et contrôle via
//! `xcrun simctl` uniquement. Aucune entrée tactile ni rotation (simctl ne sait pas le faire) :
//! l'UI désactive alors Home / Rotate comme T3 quand l'entrée de l'appareil est déconnectée.
//!
//! `FONDATION_SIMCTL` remplace `xcrun simctl` par un autre exécutable (tests de bout en bout
//! sans toucher un vrai simulateur).

use std::collections::HashMap;
use std::io::Write;
use std::process::{Command, Stdio};
use std::sync::{Mutex, OnceLock, PoisonError};
use std::time::{SystemTime, UNIX_EPOCH};

use axum::{
    Json, Router,
    extract::Path as AxumPath,
    http::StatusCode,
    routing::{get, post},
};
use fondation_protocol::DeviceInfo;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

/// Commande simctl : `xcrun simctl <args>`, ou `$FONDATION_SIMCTL <args>` si défini.
fn simctl() -> Command {
    match std::env::var("FONDATION_SIMCTL") {
        Ok(bin) if !bin.is_empty() => Command::new(bin),
        _ => {
            let mut c = Command::new("xcrun");
            c.arg("simctl");
            c
        }
    }
}

fn simctl_overridden() -> bool {
    std::env::var("FONDATION_SIMCTL")
        .map(|v| !v.is_empty())
        .unwrap_or(false)
}

fn run_simctl(args: &[String], stdin: Option<&[u8]>) -> Result<String, String> {
    let mut cmd = simctl();
    cmd.args(args);
    let out = if let Some(input) = stdin {
        let mut child = cmd
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|e| e.to_string())?;
        if let Some(mut s) = child.stdin.take() {
            s.write_all(input).map_err(|e| e.to_string())?;
        }
        child.wait_with_output().map_err(|e| e.to_string())?
    } else {
        cmd.output().map_err(|e| e.to_string())?
    };
    if out.status.success() {
        Ok(String::from_utf8_lossy(&out.stdout).trim().to_string())
    } else {
        let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
        Err(if err.is_empty() {
            format!("simctl exited with {}", out.status)
        } else {
            err
        })
    }
}

// ── Découverte ──

/// "com.apple.CoreSimulator.SimRuntime.iOS-27-2" -> "iOS 27.2" (même rendu que T3).
fn clean_runtime(runtime: &str) -> String {
    let tail = runtime.trim_start_matches("com.apple.CoreSimulator.SimRuntime.");
    match tail.split_once('-') {
        Some((os, ver)) => format!("{os} {}", ver.replace('-', ".")),
        None => tail.to_string(),
    }
}

/// Parse la sortie JSON de `simctl list devices available -j`. Seuls les simulateurs iOS
/// (iPhone, iPad) sont gardés, comme la section "iOS Simulators" de T3.
pub(crate) fn parse_device_list(json_bytes: &[u8]) -> Result<Vec<DeviceInfo>, String> {
    let val: Value = serde_json::from_slice(json_bytes).map_err(|e| e.to_string())?;
    let map = val
        .get("devices")
        .and_then(Value::as_object)
        .ok_or_else(|| "simctl list: missing \"devices\"".to_string())?;
    let mut devices = Vec::new();
    for (runtime, arr) in map {
        let clean_rt = clean_runtime(runtime);
        if !clean_rt.starts_with("iOS") {
            continue;
        }
        for d in arr.as_array().into_iter().flatten() {
            let is_avail = d
                .get("isAvailable")
                .and_then(Value::as_bool)
                .unwrap_or(true);
            if !is_avail {
                continue;
            }
            let s =
                |k: &str, dflt: &str| d.get(k).and_then(Value::as_str).unwrap_or(dflt).to_string();
            devices.push(DeviceInfo {
                id: s("udid", ""),
                name: s("name", "Simulator"),
                platform: "ios".into(),
                runtime: clean_rt.clone(),
                state: s("state", "Shutdown"),
                is_available: is_avail,
            });
        }
    }
    devices.sort_by(|a, b| {
        let ab = a.state == "Booted";
        let bb = b.state == "Booted";
        bb.cmp(&ab).then_with(|| a.name.cmp(&b.name))
    });
    Ok(devices)
}

/// Liste les simulateurs, ou l'erreur de découverte (bandeau "Device discovery … reported a warning").
pub fn discover_devices() -> Result<Vec<DeviceInfo>, String> {
    if !cfg!(target_os = "macos") && !simctl_overridden() {
        return Ok(Vec::new());
    }
    let out = run_simctl(&args(&["list", "devices", "available", "-j"]), None)?;
    parse_device_list(out.as_bytes())
}

/// Découvre les simulateurs iOS disponibles (vide en cas d'erreur).
pub fn list_devices() -> Vec<DeviceInfo> {
    discover_devices().unwrap_or_default()
}

pub fn boot_device(device_id: &str) -> Result<(), String> {
    if let Err(err) = run_simctl(&args(&["boot", device_id]), None)
        && !err.contains("Booted")
    {
        return Err(err);
    }
    if !simctl_overridden() {
        let _ = Command::new("open").args(["-a", "Simulator"]).status();
    }
    record(device_id, "Start", true);
    Ok(())
}

pub fn shutdown_device(device_id: &str) -> Result<(), String> {
    let r = run_simctl(&args(&["shutdown", device_id]), None).map(|_| ());
    record(device_id, "Power off", r.is_ok());
    r
}

pub fn screenshot_device_png(device_id: &str) -> Result<Vec<u8>, String> {
    screenshot_device(device_id, "png")
}

/// Capture `png` ou `jpeg` (le flux live du panneau prend du JPEG, plus léger).
pub fn screenshot_device(device_id: &str, kind: &str) -> Result<Vec<u8>, String> {
    static SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let n = SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let tmp = std::env::temp_dir().join(format!("fondation_sim_{device_id}_{n}.{kind}"));
    let tmp_s = tmp.to_string_lossy().to_string();
    let type_arg = format!("--type={kind}");
    let run = |display: Option<&str>| {
        let mut a = args(&["io", device_id, "screenshot", &type_arg]);
        if let Some(d) = display {
            a.push(format!("--display={d}"));
        }
        a.push(tmp_s.clone());
        run_simctl(&a, None)
    };
    if let Err(err) = run(None) {
        // Simulateurs à plusieurs écrans (pliables) : simctl exige --display, on prend le premier listé.
        match first_display_id(&err) {
            Some(d) => {
                run(Some(&d))?;
            }
            None => return Err(err),
        }
    }
    let bytes = std::fs::read(&tmp).map_err(|e| e.to_string())?;
    let _ = std::fs::remove_file(&tmp);
    Ok(bytes)
}

/// Choisit l'écran proposé par simctl : celui marqué `(primary)` (l'écran actif), sinon le premier listé.
fn first_display_id(stderr: &str) -> Option<String> {
    let ids: Vec<(String, bool)> = stderr
        .lines()
        .filter_map(|l| {
            let rest = &l[l.find("--display=")? + "--display=".len()..];
            let id: String = rest.chars().take_while(|c| c.is_ascii_digit()).collect();
            (!id.is_empty()).then(|| (id, l.contains("(primary)")))
        })
        .collect();
    ids.iter()
        .find(|(_, p)| *p)
        .or(ids.first())
        .map(|(id, _)| id.clone())
}

// ── Actions (feuille "Tools" et rail de contrôles de T3) ──

/// Même vocabulaire que `controls.act({type, ...})` dans le DevicePanel de T3.
#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(tag = "type", rename_all = "camelCase")]
pub enum DeviceAction {
    SetAppearance {
        value: String,
    },
    SetTextSize {
        value: String,
    },
    SetToggle {
        setting: String,
        value: bool,
    },
    SetLocation {
        latitude: f64,
        longitude: f64,
    },
    ClearLocation,
    #[serde(rename_all = "camelCase")]
    SendPush {
        app_id: String,
        payload: String,
    },
    #[serde(rename_all = "camelCase")]
    SetPermission {
        app_id: String,
        permission: String,
        decision: String,
    },
    #[serde(rename_all = "camelCase")]
    LaunchApp {
        app_id: String,
        #[serde(default)]
        relaunch: bool,
    },
    #[serde(rename_all = "camelCase")]
    TerminateApp {
        app_id: String,
    },
    OpenUrl {
        url: String,
    },
    PressButton {
        button: String,
    },
    SetOrientation {
        value: String,
    },
    Rotate,
}

/// Une invocation simctl : arguments + entrée standard éventuelle.
#[derive(Debug, Clone, PartialEq)]
pub struct SimctlCall {
    pub args: Vec<String>,
    pub stdin: Option<String>,
}

fn args(a: &[&str]) -> Vec<String> {
    a.iter().map(|s| s.to_string()).collect()
}

fn call(a: &[&str]) -> SimctlCall {
    SimctlCall {
        args: args(a),
        stdin: None,
    }
}

/// Tailles T3 (Small/Default/Large/Extra large) -> catégories `simctl ui content_size`.
pub fn text_size_to_simctl(v: &str) -> Option<&'static str> {
    match v {
        "small" => Some("small"),
        "default" => Some("large"),
        "large" => Some("extra-large"),
        "extra-large" => Some("extra-extra-large"),
        _ => None,
    }
}

/// Catégorie simctl -> taille T3 la plus proche.
pub fn text_size_from_simctl(v: &str) -> Option<&'static str> {
    match v.trim() {
        "extra-small" | "small" => Some("small"),
        "medium" | "large" => Some("default"),
        "extra-large" => Some("large"),
        "extra-extra-large" | "extra-extra-extra-large" => Some("extra-large"),
        s if s.starts_with("accessibility-") => Some("extra-large"),
        _ => None,
    }
}

/// Permissions T3 -> services `simctl privacy`. Notifications et Face ID n'existent pas dans simctl.
pub fn privacy_service(permission: &str) -> Result<&'static str, String> {
    Ok(match permission {
        "camera" => "camera",
        "microphone" => "microphone",
        "photos" => "photos",
        "contacts" => "contacts",
        "calendar" => "calendar",
        "reminders" => "reminders",
        "location" => "location",
        "motion" => "motion",
        "media-library" => "media-library",
        "notifications" | "faceid" => {
            return Err(format!(
                "simctl privacy does not support the \"{permission}\" permission"
            ));
        }
        other => return Err(format!("Unknown permission \"{other}\"")),
    })
}

/// Charge utile APNs : JSON brut s'il contient déjà `aps`, sinon `{"aps":{"alert":<texte>}}`.
pub fn push_payload(text: &str) -> String {
    if let Ok(v) = serde_json::from_str::<Value>(text)
        && v.get("aps").is_some()
    {
        return v.to_string();
    }
    json!({ "aps": { "alert": text, "sound": "default" } }).to_string()
}

const UNSUPPORTED_INPUT: &str =
    "Device input is unavailable: simctl cannot press buttons or rotate the simulator.";

/// Entrée (Home, rotation) confiée à `agent-device` quand il est là (`agent_devices.rs`).
type InputFallback = Box<dyn Fn(&str, &DeviceAction) -> Result<(), String> + Send + Sync>;

fn input_fallback() -> &'static Mutex<Option<InputFallback>> {
    static F: OnceLock<Mutex<Option<InputFallback>>> = OnceLock::new();
    F.get_or_init(Default::default)
}

pub fn set_input_fallback(f: InputFallback) {
    *input_fallback()
        .lock()
        .unwrap_or_else(PoisonError::into_inner) = Some(f);
}

/// Traduit une action en invocations simctl (pur, testé unitairement).
pub fn build_calls(udid: &str, action: &DeviceAction) -> Result<Vec<SimctlCall>, String> {
    Ok(match action {
        DeviceAction::SetAppearance { value } => match value.as_str() {
            "light" | "dark" => vec![call(&["ui", udid, "appearance", value])],
            _ => return Err(format!("Unknown appearance \"{value}\"")),
        },
        DeviceAction::SetTextSize { value } => {
            let cat = text_size_to_simctl(value)
                .ok_or_else(|| format!("Unknown text size \"{value}\""))?;
            vec![call(&["ui", udid, "content_size", cat])]
        }
        DeviceAction::SetToggle { setting, value } => match setting.as_str() {
            "increaseContrast" => vec![call(&[
                "ui",
                udid,
                "increase_contrast",
                if *value { "enabled" } else { "disabled" },
            ])],
            "reduceMotion" => vec![call(&[
                "spawn",
                udid,
                "defaults",
                "write",
                "com.apple.Accessibility",
                "ReduceMotionEnabled",
                "-bool",
                if *value { "true" } else { "false" },
            ])],
            other => return Err(format!("simctl cannot change \"{other}\"")),
        },
        DeviceAction::SetLocation {
            latitude,
            longitude,
        } => {
            if latitude.abs() > 90.0 || longitude.abs() > 180.0 {
                return Err("Latitude must be within ±90 and longitude within ±180".into());
            }
            let ll = format!("{latitude},{longitude}");
            vec![call(&["location", udid, "set", &ll])]
        }
        DeviceAction::ClearLocation => vec![call(&["location", udid, "clear"])],
        DeviceAction::SendPush { app_id, payload } => {
            require_bundle(app_id)?;
            vec![SimctlCall {
                args: args(&["push", udid, app_id, "-"]),
                stdin: Some(push_payload(payload)),
            }]
        }
        DeviceAction::SetPermission {
            app_id,
            permission,
            decision,
        } => {
            let service = privacy_service(permission)?;
            match decision.as_str() {
                "grant" | "revoke" => {
                    require_bundle(app_id)?;
                    vec![call(&["privacy", udid, decision, service, app_id])]
                }
                "reset" if app_id.trim().is_empty() => {
                    vec![call(&["privacy", udid, "reset", service])]
                }
                "reset" => vec![call(&["privacy", udid, "reset", service, app_id])],
                other => return Err(format!("Unknown permission decision \"{other}\"")),
            }
        }
        DeviceAction::LaunchApp { app_id, relaunch } => {
            require_bundle(app_id)?;
            if *relaunch {
                vec![call(&[
                    "launch",
                    "--terminate-running-process",
                    udid,
                    app_id,
                ])]
            } else {
                vec![call(&["launch", udid, app_id])]
            }
        }
        DeviceAction::TerminateApp { app_id } => {
            require_bundle(app_id)?;
            vec![call(&["terminate", udid, app_id])]
        }
        DeviceAction::OpenUrl { url } => {
            let u = url.trim();
            if !u.contains(':') {
                return Err(format!(
                    "\"{u}\" is not a URL (expected https://… or myapp://)"
                ));
            }
            vec![call(&["openurl", udid, u])]
        }
        DeviceAction::PressButton { .. }
        | DeviceAction::SetOrientation { .. }
        | DeviceAction::Rotate => return Err(UNSUPPORTED_INPUT.into()),
    })
}

fn require_bundle(app_id: &str) -> Result<(), String> {
    let ok = !app_id.trim().is_empty()
        && app_id
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_'));
    if ok {
        Ok(())
    } else {
        Err(format!("\"{app_id}\" is not a valid bundle identifier"))
    }
}

/// Libellé du journal d'événements (Event log de T3).
pub fn summarize(action: &DeviceAction) -> String {
    match action {
        DeviceAction::SetAppearance { value } => format!("Appearance → {value}"),
        DeviceAction::SetTextSize { value } => format!("Text size → {value}"),
        DeviceAction::SetToggle { setting, value } => {
            format!("{setting} → {}", if *value { "on" } else { "off" })
        }
        DeviceAction::SetLocation {
            latitude,
            longitude,
        } => format!("Location → {latitude}, {longitude}"),
        DeviceAction::ClearLocation => "Location cleared".into(),
        DeviceAction::SendPush { app_id, .. } => format!("Push → {app_id}"),
        DeviceAction::SetPermission {
            app_id,
            permission,
            decision,
        } => format!("Permission {decision} {permission} {app_id}")
            .trim_end()
            .to_string(),
        DeviceAction::LaunchApp {
            app_id,
            relaunch: true,
        } => format!("Relaunch {app_id}"),
        DeviceAction::LaunchApp { app_id, .. } => format!("Launch {app_id}"),
        DeviceAction::TerminateApp { app_id } => format!("Terminate {app_id}"),
        DeviceAction::OpenUrl { url } => format!("Open {url}"),
        DeviceAction::PressButton { button } => format!("Press {button}"),
        DeviceAction::SetOrientation { value } => format!("Orientation → {value}"),
        DeviceAction::Rotate => "Rotate".into(),
    }
}

/// Exécute une action, met à jour l'app au premier plan et le journal.
pub fn perform_action(udid: &str, action: &DeviceAction) -> Result<(), String> {
    let summary = summarize(action);
    if matches!(
        action,
        DeviceAction::PressButton { .. }
            | DeviceAction::SetOrientation { .. }
            | DeviceAction::Rotate
    ) && let Some(f) = input_fallback()
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .as_ref()
    {
        return f(udid, action);
    }
    let result = build_calls(udid, action).and_then(|calls| {
        for c in &calls {
            run_simctl(&c.args, c.stdin.as_deref().map(str::as_bytes))?;
        }
        Ok(())
    });
    if result.is_ok() {
        let mut fg = foreground_map()
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        match action {
            DeviceAction::LaunchApp { app_id, .. } => {
                fg.insert(udid.to_string(), app_id.clone());
            }
            DeviceAction::TerminateApp { app_id } if fg.get(udid) == Some(app_id) => {
                fg.remove(udid);
            }
            _ => {}
        }
    }
    record(udid, &summary, result.is_ok());
    result
}

// ── État lu (Tools : Appearance, Text size, toggles, Foreground) ──

#[derive(Debug, Clone, Default, PartialEq, Serialize)]
pub struct DeviceSettings {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub appearance: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub text_size: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub increase_contrast: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reduce_motion: Option<bool>,
}

#[derive(Debug, Clone, Serialize)]
pub struct DeviceDetail {
    pub settings: DeviceSettings,
    pub foreground_app: Option<String>,
}

fn parse_enabled(v: &str) -> Option<bool> {
    match v.trim() {
        "enabled" | "1" | "true" | "YES" => Some(true),
        "disabled" | "0" | "false" | "NO" => Some(false),
        _ => None,
    }
}

/// App utilisateur en cours d'exécution d'après `launchctl list` (lignes `UIKitApplication:<bundle>[…]`).
pub fn running_user_apps(launchctl: &str) -> Vec<String> {
    launchctl
        .lines()
        .filter_map(|l| {
            let mut cols = l.split('\t');
            let pid = cols.next()?.trim();
            let label = cols.nth(1)?.trim();
            if pid == "-" || pid.parse::<u32>().is_err() {
                return None;
            }
            let bundle = label.strip_prefix("UIKitApplication:")?;
            let bundle = bundle.split('[').next()?.to_string();
            (!bundle.starts_with("com.apple.")).then_some(bundle)
        })
        .collect()
}

pub fn device_detail(udid: &str) -> DeviceDetail {
    let get = |a: &[&str]| run_simctl(&args(a), None).ok();
    let appearance = get(&["ui", udid, "appearance"]).filter(|v| v == "light" || v == "dark");
    let text_size = get(&["ui", udid, "content_size"])
        .and_then(|v| text_size_from_simctl(&v))
        .map(str::to_string);
    let increase_contrast = get(&["ui", udid, "increase_contrast"]).and_then(|v| parse_enabled(&v));
    let reduce_motion = if appearance.is_some() {
        // Clé absente = réglage par défaut (désactivé).
        Some(
            get(&[
                "spawn",
                udid,
                "defaults",
                "read",
                "com.apple.Accessibility",
                "ReduceMotionEnabled",
            ])
            .and_then(|v| parse_enabled(&v))
            .unwrap_or(false),
        )
    } else {
        None
    };
    let running = get(&["spawn", udid, "launchctl", "list"])
        .map(|o| running_user_apps(&o))
        .unwrap_or_default();
    let tracked = foreground_map()
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .get(udid)
        .cloned();
    let foreground_app = match tracked {
        Some(t) if running.is_empty() || running.contains(&t) => Some(t),
        _ => running.last().cloned(),
    };
    DeviceDetail {
        settings: DeviceSettings {
            appearance,
            text_size,
            increase_contrast,
            reduce_motion,
        },
        foreground_app,
    }
}

// ── Journal d'événements (mémoire du démon, 200 derniers par appareil) ──

#[derive(Debug, Clone, Serialize)]
pub struct DeviceEvent {
    pub id: u64,
    pub ts_ms: u64,
    pub summary: String,
    pub ok: bool,
}

fn events_map() -> &'static Mutex<HashMap<String, Vec<DeviceEvent>>> {
    static M: OnceLock<Mutex<HashMap<String, Vec<DeviceEvent>>>> = OnceLock::new();
    M.get_or_init(Default::default)
}

fn foreground_map() -> &'static Mutex<HashMap<String, String>> {
    static M: OnceLock<Mutex<HashMap<String, String>>> = OnceLock::new();
    M.get_or_init(Default::default)
}

/// Journal du panneau (Event log), aussi pour l'entrée et les outils agent.
pub fn record_event(udid: &str, summary: &str, ok: bool) {
    record(udid, summary, ok)
}

fn record(udid: &str, summary: &str, ok: bool) {
    static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);
    let ts_ms = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0);
    let mut m = events_map().lock().unwrap_or_else(PoisonError::into_inner);
    let list = m.entry(udid.to_string()).or_default();
    list.push(DeviceEvent {
        id: NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed),
        ts_ms,
        summary: summary.to_string(),
        ok,
    });
    if list.len() > 200 {
        let drop = list.len() - 200;
        list.drain(..drop);
    }
}

pub fn device_events(udid: &str) -> Vec<DeviceEvent> {
    events_map()
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .get(udid)
        .cloned()
        .unwrap_or_default()
}

// ── Routes HTTP ajoutées par le panneau Device ──

/// `/api/devices/discovery`, `/api/devices/{id}/detail`, `/api/devices/{id}/action`,
/// `/api/devices/{id}/events`. Fusionné dans le routeur principal.
pub fn devices_router() -> Router {
    Router::new()
        .route("/api/devices/discovery", get(api_discovery))
        .route("/api/devices/{device_id}/detail", get(api_detail))
        .route("/api/devices/{device_id}/action", post(api_action))
        .route("/api/devices/{device_id}/events", get(api_events))
}

type ApiErr = (StatusCode, Json<Value>);

fn api_err(code: StatusCode, msg: impl Into<String>) -> ApiErr {
    (code, Json(json!({ "error": msg.into() })))
}

async fn api_discovery() -> Json<Value> {
    let r = tokio::task::spawn_blocking(discover_devices)
        .await
        .unwrap_or_else(|e| Err(e.to_string()));
    match r {
        Ok(list) => Json(json!({ "devices": list, "warning": null })),
        Err(e) => Json(json!({ "devices": [], "warning": e })),
    }
}

async fn api_detail(AxumPath(device_id): AxumPath<String>) -> Result<Json<DeviceDetail>, ApiErr> {
    tokio::task::spawn_blocking(move || device_detail(&device_id))
        .await
        .map(Json)
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))
}

async fn api_action(
    AxumPath(device_id): AxumPath<String>,
    Json(action): Json<DeviceAction>,
) -> Result<Json<Value>, ApiErr> {
    tokio::task::spawn_blocking(move || perform_action(&device_id, &action))
        .await
        .map_err(|e| api_err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .map_err(|e| api_err(StatusCode::BAD_REQUEST, e))?;
    Ok(Json(json!({ "ok": true })))
}

async fn api_events(AxumPath(device_id): AxumPath<String>) -> Json<Vec<DeviceEvent>> {
    Json(device_events(&device_id))
}

#[cfg(test)]
mod tests {
    use super::*;

    const U: &str = "UDID-1";

    fn a(v: &[&str]) -> Vec<String> {
        args(v)
    }

    fn calls(action: DeviceAction) -> Vec<Vec<String>> {
        build_calls(U, &action)
            .unwrap()
            .into_iter()
            .map(|c| c.args)
            .collect()
    }

    fn parse(j: Value) -> DeviceAction {
        serde_json::from_value(j).unwrap()
    }

    #[test]
    fn picks_first_display_from_simctl_error() {
        let err = "Cannot choose between 2 displays. Specify one with --display:\n    --display=3  LCD-1 (primary-1) 2007x2853\n    --display=1  LCD (primary) 1398x2034\n";
        assert_eq!(first_display_id(err).as_deref(), Some("1"));
        assert_eq!(first_display_id("other error"), None);
    }

    #[test]
    fn parses_ios_devices_only_booted_first() {
        let j = json!({"devices": {
            "com.apple.CoreSimulator.SimRuntime.iOS-27-2": [
                {"udid":"B","name":"iPhone","state":"Shutdown","isAvailable":true},
                {"udid":"A","name":"iPad","state":"Booted","isAvailable":true},
                {"udid":"X","name":"Old","state":"Shutdown","isAvailable":false}
            ],
            "com.apple.CoreSimulator.SimRuntime.watchOS-27-0": [
                {"udid":"W","name":"Apple Watch","state":"Shutdown","isAvailable":true}
            ]
        }});
        let list = parse_device_list(j.to_string().as_bytes()).unwrap();
        let ids: Vec<_> = list.iter().map(|d| d.id.as_str()).collect();
        assert_eq!(ids, ["A", "B"]);
        assert_eq!(list[0].runtime, "iOS 27.2");
        assert!(parse_device_list(b"{}").is_err());
    }

    #[test]
    fn decodes_t3_action_vocabulary() {
        assert_eq!(
            parse(json!({"type":"setAppearance","value":"dark"})),
            DeviceAction::SetAppearance {
                value: "dark".into()
            }
        );
        assert_eq!(
            parse(
                json!({"type":"setPermission","appId":"com.x","permission":"camera","decision":"grant"})
            ),
            DeviceAction::SetPermission {
                app_id: "com.x".into(),
                permission: "camera".into(),
                decision: "grant".into()
            }
        );
        assert_eq!(
            parse(json!({"type":"launchApp","appId":"com.x"})),
            DeviceAction::LaunchApp {
                app_id: "com.x".into(),
                relaunch: false
            }
        );
        assert_eq!(
            parse(json!({"type":"clearLocation"})),
            DeviceAction::ClearLocation
        );
        assert_eq!(parse(json!({"type":"rotate"})), DeviceAction::Rotate);
    }

    #[test]
    fn builds_ui_commands() {
        assert_eq!(
            calls(DeviceAction::SetAppearance {
                value: "light".into()
            }),
            [a(&["ui", U, "appearance", "light"])]
        );
        assert!(
            build_calls(
                U,
                &DeviceAction::SetAppearance {
                    value: "blue".into()
                }
            )
            .is_err()
        );
        assert_eq!(
            calls(DeviceAction::SetTextSize {
                value: "extra-large".into()
            }),
            [a(&["ui", U, "content_size", "extra-extra-large"])]
        );
        assert_eq!(
            calls(DeviceAction::SetTextSize {
                value: "default".into()
            }),
            [a(&["ui", U, "content_size", "large"])]
        );
        assert_eq!(
            calls(DeviceAction::SetToggle {
                setting: "increaseContrast".into(),
                value: true
            }),
            [a(&["ui", U, "increase_contrast", "enabled"])]
        );
        assert_eq!(
            calls(DeviceAction::SetToggle {
                setting: "reduceMotion".into(),
                value: false
            }),
            [a(&[
                "spawn",
                U,
                "defaults",
                "write",
                "com.apple.Accessibility",
                "ReduceMotionEnabled",
                "-bool",
                "false"
            ])]
        );
        assert!(
            build_calls(
                U,
                &DeviceAction::SetToggle {
                    setting: "voiceOver".into(),
                    value: true
                }
            )
            .is_err()
        );
    }

    #[test]
    fn text_size_round_trips() {
        for t in ["small", "default", "large", "extra-large"] {
            assert_eq!(
                text_size_from_simctl(text_size_to_simctl(t).unwrap()),
                Some(t)
            );
        }
        assert_eq!(
            text_size_from_simctl("accessibility-large"),
            Some("extra-large")
        );
        assert_eq!(text_size_from_simctl("unsupported"), None);
    }

    #[test]
    fn builds_app_commands() {
        assert_eq!(
            calls(DeviceAction::LaunchApp {
                app_id: "com.ex.app".into(),
                relaunch: false
            }),
            [a(&["launch", U, "com.ex.app"])]
        );
        assert_eq!(
            calls(DeviceAction::LaunchApp {
                app_id: "com.ex.app".into(),
                relaunch: true
            }),
            [a(&[
                "launch",
                "--terminate-running-process",
                U,
                "com.ex.app"
            ])]
        );
        assert_eq!(
            calls(DeviceAction::TerminateApp {
                app_id: "com.ex.app".into()
            }),
            [a(&["terminate", U, "com.ex.app"])]
        );
        assert_eq!(
            calls(DeviceAction::OpenUrl {
                url: " myapp://home ".into()
            }),
            [a(&["openurl", U, "myapp://home"])]
        );
        assert!(build_calls(U, &DeviceAction::OpenUrl { url: "nope".into() }).is_err());
        assert!(
            build_calls(
                U,
                &DeviceAction::LaunchApp {
                    app_id: "bad id; rm".into(),
                    relaunch: false
                }
            )
            .is_err()
        );
    }

    #[test]
    fn builds_location_push_privacy() {
        assert_eq!(
            calls(DeviceAction::SetLocation {
                latitude: 37.7749,
                longitude: -122.4194
            }),
            [a(&["location", U, "set", "37.7749,-122.4194"])]
        );
        assert!(
            build_calls(
                U,
                &DeviceAction::SetLocation {
                    latitude: 91.0,
                    longitude: 0.0
                }
            )
            .is_err()
        );
        assert_eq!(
            calls(DeviceAction::ClearLocation),
            [a(&["location", U, "clear"])]
        );

        let push = build_calls(
            U,
            &DeviceAction::SendPush {
                app_id: "com.ex.app".into(),
                payload: "Hello".into(),
            },
        )
        .unwrap();
        assert_eq!(push[0].args, a(&["push", U, "com.ex.app", "-"]));
        let body: Value = serde_json::from_str(push[0].stdin.as_deref().unwrap()).unwrap();
        assert_eq!(body["aps"]["alert"], "Hello");
        assert_eq!(
            push_payload(r#"{"aps":{"badge":3}}"#),
            r#"{"aps":{"badge":3}}"#
        );

        assert_eq!(
            calls(DeviceAction::SetPermission {
                app_id: "com.ex.app".into(),
                permission: "photos".into(),
                decision: "grant".into()
            }),
            [a(&["privacy", U, "grant", "photos", "com.ex.app"])]
        );
        assert_eq!(
            calls(DeviceAction::SetPermission {
                app_id: "com.ex.app".into(),
                permission: "media-library".into(),
                decision: "revoke".into()
            }),
            [a(&["privacy", U, "revoke", "media-library", "com.ex.app"])]
        );
        assert_eq!(
            calls(DeviceAction::SetPermission {
                app_id: "".into(),
                permission: "location".into(),
                decision: "reset".into()
            }),
            [a(&["privacy", U, "reset", "location"])]
        );
        assert!(
            build_calls(
                U,
                &DeviceAction::SetPermission {
                    app_id: "com.x".into(),
                    permission: "faceid".into(),
                    decision: "grant".into()
                }
            )
            .is_err()
        );
        assert!(
            build_calls(
                U,
                &DeviceAction::SetPermission {
                    app_id: "".into(),
                    permission: "camera".into(),
                    decision: "grant".into()
                }
            )
            .is_err()
        );
    }

    #[test]
    fn input_actions_are_unsupported() {
        for act in [
            DeviceAction::PressButton {
                button: "home".into(),
            },
            DeviceAction::Rotate,
            DeviceAction::SetOrientation {
                value: "portrait".into(),
            },
        ] {
            assert_eq!(build_calls(U, &act).unwrap_err(), UNSUPPORTED_INPUT);
        }
    }

    #[test]
    fn parses_running_apps_from_launchctl() {
        let out = "PID\tStatus\tLabel\n123\t0\tUIKitApplication:com.ex.app[a1b2][rb-legacy]\n-\t0\tUIKitApplication:com.ex.dead[ffff]\n77\t0\tUIKitApplication:com.apple.mobilesafari[1234]\n88\t0\tcom.apple.backboardd\n";
        assert_eq!(running_user_apps(out), ["com.ex.app"]);
    }

    #[test]
    fn events_are_capped_and_ordered() {
        let id = "EVT-TEST";
        for i in 0..205 {
            record(id, &format!("e{i}"), i % 2 == 0);
        }
        let ev = device_events(id);
        assert_eq!(ev.len(), 200);
        assert_eq!(ev.first().unwrap().summary, "e5");
        assert_eq!(ev.last().unwrap().summary, "e204");
        assert!(device_events("none").is_empty());
    }
}
