//! Device connectors: personal data sources owned by a Fondation app (Calendar, Reminders,
//! Contacts, Location, Health, Finances on the Mac or the iPhone) and the Fondation secrets
//! vault (API keys and tokens kept in the macOS Keychain by the daemon).
//!
//! Agents reach them through the `fondation-device` MCP server (`POST /mcp/device`). The daemon
//! adds that server to a turn only when at least one connector is enabled, so nothing changes
//! for users who never connect anything.
//!
//! Channel: each app registers its connectors (`PUT /api/device-connectors/devices/{id}`), then
//! long-polls `GET /api/device-connectors/devices/{id}/poll` and answers each request with
//! `POST /api/device-connectors/requests/{id}/respond`. The iPhone does this through the
//! Fondation Connect tunnel like every other API call; when the app is closed or in the
//! background it stops polling, the device turns offline and tools fail with
//! "iPhone not reachable". There is no background collection.
//!
//! Security model:
//! - opt-in per connector, on the device that owns the data; the daemon only routes requests;
//! - sensitive reads (contacts, health, precise location) ask the device for an approval
//!   ("Allow once / Always for this thread / Deny"); every vault secret asks for each use;
//! - nothing read from a device is stored or logged: the access log keeps counts only;
//! - a vault secret never appears in a tool result: the agent gets an owner-only file (to
//!   `export` in its shell) or a one-use `secretRef` (for `preview_act`).

use std::collections::{HashMap, HashSet, VecDeque};
use std::path::PathBuf;
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant};

use axum::body::Bytes;
use axum::extract::{Path, Query, State};
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use axum::routing::{delete, get, post, put};
use axum::{Json, Router};
use fondation_bots::channels::config::is_telegram_secret_name;
use fondation_store::FondationStore;
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::sync::{Notify, oneshot};

use crate::{FondationRuntime, now_ms};

pub mod password_sources;
use password_sources as ps;

/// Name of the MCP server as agents see it (`mcp__fondation-device__calendar_events`).
pub const MCP_SERVER_NAME: &str = "fondation-device";

pub const KIND_CALENDAR: &str = "calendar";
pub const KIND_REMINDERS: &str = "reminders";
pub const KIND_CONTACTS: &str = "contacts";
pub const KIND_LOCATION: &str = "location";
pub const KIND_HEALTH: &str = "health";
pub const KIND_FINANCES: &str = "finances";
pub const KIND_EMAIL: &str = "email";
pub const KIND_PASSWORDS: &str = "passwords";

const KV_DEVICES: &str = "device_connectors.devices";
const KV_LOG: &str = "device_connectors.log";
const KV_GRANTS: &str = "device_connectors.grants";
const KV_VAULT: &str = "device_connectors.vault";
const KV_VAULT_ENABLED: &str = "device_connectors.vault_enabled";
const KV_MCP_TOKEN: &str = "device_connectors.mcp_token";
const KV_SOURCES: &str = "device_connectors.password_sources";
/// `op account list` is cached this long (it never prompts).
const OP_STATUS_TTL: Duration = Duration::from_secs(20);

const LOG_CAP: usize = 300;
/// A device that polled within this window counts as online.
const ONLINE_WINDOW: Duration = Duration::from_secs(45);
/// A vault file lives this long, then is deleted.
const SECRET_FILE_TTL: Duration = Duration::from_secs(10 * 60);
const VAULT_KEYCHAIN_SERVICE: &str = "com.ultra.fondation.vault";

// ── Tools ──

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Sensitivity {
    /// Opt-in connector is enough.
    Never,
    /// Device approval unless the thread has "Always for this thread".
    Always,
    /// Like `Always` when the user picked precise location.
    WhenPrecise,
    /// Approval on every use (vault secrets).
    PerUse,
}

pub struct DeviceTool {
    pub name: &'static str,
    pub kind: &'static str,
    pub description: &'static str,
    pub sensitivity: Sensitivity,
}

pub const DEVICE_TOOLS: &[DeviceTool] = &[
    DeviceTool {
        name: "calendar_events",
        kind: KIND_CALENDAR,
        description: "List calendar events in a date range from the user's device (calendars the user shared with Fondation). Args: start, end (ISO 8601 dates or date-times) or days (1-31, default 7, from today).",
        sensitivity: Sensitivity::Never,
    },
    DeviceTool {
        name: "reminders_list",
        kind: KIND_REMINDERS,
        description: "List reminders from the user's device. Args: list (optional list name), include_completed (default false), limit (default 50, max 200).",
        sensitivity: Sensitivity::Never,
    },
    DeviceTool {
        name: "contacts_search",
        kind: KIND_CONTACTS,
        description: "Search the user's contacts by name, email or phone. Args: query (required), limit (default 10, max 25). Asks the user for approval.",
        sensitivity: Sensitivity::Always,
    },
    DeviceTool {
        name: "location_current",
        kind: KIND_LOCATION,
        description: "Current location of the user's device, approximate or precise as the user chose. Precise location asks the user for approval.",
        sensitivity: Sensitivity::WhenPrecise,
    },
    DeviceTool {
        name: "health_summary",
        kind: KIND_HEALTH,
        description: "Daily summary of the health types the user shared (steps, sleep, heart rate, workouts). Args: days (1-30, default 7). Asks the user for approval.",
        sensitivity: Sensitivity::Always,
    },
    DeviceTool {
        name: "secret_list",
        kind: KIND_PASSWORDS,
        description: "List the names and descriptions of the secrets in the user's Fondation vault (never the values).",
        sensitivity: Sensitivity::Never,
    },
    DeviceTool {
        name: "secret_get",
        kind: KIND_PASSWORDS,
        description: "Use a secret from the user's Fondation vault after the user approves this use. Args: name (required), delivery: \"file\" (default: an owner-only file to read in a command, e.g. export NAME=\"$(cat <file>)\") or \"secretRef\" (one-use reference for preview_act). Never returns the value.",
        sensitivity: Sensitivity::PerUse,
    },
    DeviceTool {
        name: "onepassword_list",
        kind: KIND_PASSWORDS,
        description: "List the items of the user's 1Password (name, vault, category), never fields or values. Args: vault (optional vault name or id).",
        sensitivity: Sensitivity::Never,
    },
    DeviceTool {
        name: "onepassword_get",
        kind: KIND_PASSWORDS,
        description: "Use one field of a 1Password item after the user approves this use. Args: item (name or id, required), field (label such as \"password\", \"username\" or \"API token\"; default \"password\"), vault (optional), delivery: \"file\" (default: an owner-only file to read in a command) or \"secretRef\" (one-use reference for preview_act). Never returns the value.",
        sensitivity: Sensitivity::PerUse,
    },
];

pub fn tool(name: &str) -> Option<&'static DeviceTool> {
    DEVICE_TOOLS.iter().find(|t| t.name == name)
}

fn input_schema(name: &str) -> Value {
    match name {
        "calendar_events" => json!({
            "type": "object",
            "properties": {
                "start": { "type": "string", "description": "ISO 8601 start date or date-time" },
                "end": { "type": "string", "description": "ISO 8601 end date or date-time" },
                "days": { "type": "integer", "minimum": 1, "maximum": 31 },
                "device": { "type": "string", "description": "mac or iphone, when both share calendars" }
            }
        }),
        "reminders_list" => json!({
            "type": "object",
            "properties": {
                "list": { "type": "string" },
                "include_completed": { "type": "boolean" },
                "limit": { "type": "integer", "minimum": 1, "maximum": 200 },
                "device": { "type": "string" }
            }
        }),
        "contacts_search" => json!({
            "type": "object",
            "properties": {
                "query": { "type": "string" },
                "limit": { "type": "integer", "minimum": 1, "maximum": 25 },
                "device": { "type": "string" }
            },
            "required": ["query"]
        }),
        "location_current" => json!({
            "type": "object",
            "properties": { "device": { "type": "string" } }
        }),
        "health_summary" => json!({
            "type": "object",
            "properties": { "days": { "type": "integer", "minimum": 1, "maximum": 30 } }
        }),
        "secret_get" => json!({
            "type": "object",
            "properties": {
                "name": { "type": "string" },
                "delivery": { "type": "string", "enum": ["file", "secretRef"] }
            },
            "required": ["name"]
        }),
        "onepassword_list" => json!({
            "type": "object",
            "properties": { "vault": { "type": "string" } }
        }),
        "onepassword_get" => json!({
            "type": "object",
            "properties": {
                "item": { "type": "string" },
                "field": { "type": "string" },
                "vault": { "type": "string" },
                "delivery": { "type": "string", "enum": ["file", "secretRef"] }
            },
            "required": ["item"]
        }),
        _ => json!({ "type": "object", "properties": {} }),
    }
}

// ── Model ──

/// State of one connector as its device reports it. Never carries data, only status.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ConnectorState {
    pub kind: String,
    pub enabled: bool,
    /// connected | needs_permission | denied | unavailable | coming_soon | off
    pub status: String,
    /// Short scope summary shown to other devices ("3 calendars", "Approximate").
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub scope: Option<String>,
    /// Location: the user picked precise location (approval required).
    #[serde(default)]
    pub precise: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DeviceRecord {
    pub device_id: String,
    pub name: String,
    /// ios | macos
    pub platform: String,
    #[serde(default)]
    pub connectors: Vec<ConnectorState>,
    #[serde(default)]
    pub last_seen_ms: i64,
}

#[derive(Debug, Clone, Serialize)]
pub struct DeviceRequest {
    pub id: String,
    pub kind: String,
    pub tool: String,
    pub args: Value,
    /// The device must ask the user before answering.
    pub approval: bool,
    /// Choices the prompt offers: allow_once, always_thread, deny.
    pub choices: Vec<&'static str>,
    pub thread_id: Option<String>,
    pub thread_title: Option<String>,
    /// Human sentence for the prompt ("Search contacts").
    pub summary: String,
    pub created_ms: i64,
}

#[derive(Debug, Default, Deserialize)]
pub struct DeviceAnswer {
    /// allow_once | always_thread | deny (only for approval requests).
    #[serde(default)]
    pub decision: Option<String>,
    #[serde(default)]
    pub result: Option<Value>,
    #[serde(default)]
    pub error: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AccessLogEntry {
    pub id: String,
    pub at_ms: i64,
    pub kind: String,
    pub tool: String,
    pub device_name: Option<String>,
    pub thread_id: Option<String>,
    pub thread_title: Option<String>,
    /// ok | denied | error | unreachable
    pub outcome: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub count: Option<u64>,
    /// "Read 3 events", never the data itself.
    pub summary: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct VaultEntry {
    pub name: String,
    #[serde(default)]
    pub description: String,
    pub created_ms: i64,
    pub updated_ms: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_used_ms: Option<i64>,
}

#[derive(Debug, Clone, Default)]
pub struct ThreadCtx {
    pub id: Option<String>,
    pub title: Option<String>,
}

// ── Vault backend ──

pub trait VaultBackend: Send + Sync {
    fn set(&self, name: &str, value: &str) -> Result<(), String>;
    fn get(&self, name: &str) -> Result<Option<String>, String>;
    fn delete(&self, name: &str) -> Result<(), String>;
}

/// RAM only: tests and platforms without a Keychain.
#[derive(Default)]
pub struct MemoryVault(Mutex<HashMap<String, String>>);

impl VaultBackend for MemoryVault {
    fn set(&self, name: &str, value: &str) -> Result<(), String> {
        self.0.lock().insert(name.into(), value.into());
        Ok(())
    }
    fn get(&self, name: &str) -> Result<Option<String>, String> {
        Ok(self.0.lock().get(name).cloned())
    }
    fn delete(&self, name: &str) -> Result<(), String> {
        self.0.lock().remove(name);
        Ok(())
    }
}

/// Generic passwords of the daemon in the login Keychain (service `com.ultra.fondation.vault`).
#[cfg(target_os = "macos")]
pub struct KeychainVault;

#[cfg(target_os = "macos")]
impl VaultBackend for KeychainVault {
    fn set(&self, name: &str, value: &str) -> Result<(), String> {
        security_framework::passwords::set_generic_password(
            VAULT_KEYCHAIN_SERVICE,
            name,
            value.as_bytes(),
        )
        .map_err(|e| format!("keychain: {}", e.code()))
    }
    fn get(&self, name: &str) -> Result<Option<String>, String> {
        match security_framework::passwords::get_generic_password(VAULT_KEYCHAIN_SERVICE, name) {
            Ok(bytes) => Ok(Some(String::from_utf8_lossy(&bytes).into_owned())),
            // errSecItemNotFound
            Err(e) if e.code() == -25300 => Ok(None),
            Err(e) => Err(format!("keychain: {}", e.code())),
        }
    }
    fn delete(&self, name: &str) -> Result<(), String> {
        match security_framework::passwords::delete_generic_password(VAULT_KEYCHAIN_SERVICE, name) {
            Ok(()) => Ok(()),
            Err(e) if e.code() == -25300 => Ok(()),
            Err(e) => Err(format!("keychain: {}", e.code())),
        }
    }
}

pub(crate) fn default_vault() -> Box<dyn VaultBackend> {
    #[cfg(target_os = "macos")]
    {
        if std::env::var_os("FONDATION_VAULT_MEMORY").is_none() {
            return Box::new(KeychainVault);
        }
    }
    let _ = VAULT_KEYCHAIN_SERVICE;
    Box::new(MemoryVault::default())
}

/// Env var style: a letter or `_`, then letters, digits or `_`, at most 64.
pub fn valid_secret_name(n: &str) -> bool {
    let mut c = n.chars();
    matches!(c.next(), Some(ch) if ch.is_ascii_alphabetic() || ch == '_')
        && n.len() <= 64
        && c.all(|ch| ch.is_ascii_alphanumeric() || ch == '_')
}

// ── Hub ──

struct Pending {
    req: DeviceRequest,
    /// None: any open app may take it (approval-only requests).
    target: Option<String>,
    delivered_to: Option<String>,
    tx: Option<oneshot::Sender<DeviceAnswer>>,
}

struct LiveDevice {
    record: DeviceRecord,
    last_poll: Option<Instant>,
}

pub struct Timeouts {
    /// The target device must pick the request up within this delay, or it is unreachable.
    pub pickup: Duration,
    pub answer: Duration,
    pub approval: Duration,
}

impl Default for Timeouts {
    fn default() -> Self {
        Self {
            pickup: Duration::from_secs(12),
            answer: Duration::from_secs(30),
            approval: Duration::from_secs(180),
        }
    }
}

pub struct Hub {
    store: Option<Arc<FondationStore>>,
    vault: Box<dyn VaultBackend>,
    devices: Mutex<HashMap<String, LiveDevice>>,
    pending: Mutex<Vec<Pending>>,
    notify: Notify,
    log: Mutex<VecDeque<AccessLogEntry>>,
    grants: Mutex<HashSet<(String, String)>>,
    vault_index: Mutex<Vec<VaultEntry>>,
    vault_enabled: Mutex<bool>,
    /// OnePass and 1Password sources (toggles and last probe, counts only).
    sources: Mutex<ps::Sources>,
    /// Last `op account list` status.
    op_status: Mutex<Option<(Instant, ps::Probe)>>,
    /// `brew install --cask 1password-cli` running.
    installing_op: Mutex<bool>,
    /// Bearer token of `/mcp/device`: only sessions the daemon starts carry it.
    mcp_token: String,
    pub timeouts: Timeouts,
}

static HUB: OnceLock<Arc<Hub>> = OnceLock::new();

/// The daemon's hub (Keychain vault, state persisted in the store).
pub fn install(store: Arc<FondationStore>) -> Arc<Hub> {
    Arc::clone(
        HUB.get_or_init(|| Arc::new(Hub::new(Some(store), default_vault(), Timeouts::default()))),
    )
}

/// `install` with its own vault backend. Test only (a [`MemoryVault`], so the login Keychain
/// is never touched): the daemon calls `install`. Only the first install of the process
/// builds the hub: call it before `build_router`, whose own install then serves this hub.
#[doc(hidden)]
pub fn install_with_vault(store: Arc<FondationStore>, vault: Box<dyn VaultBackend>) -> Arc<Hub> {
    Arc::clone(HUB.get_or_init(|| Arc::new(Hub::new(Some(store), vault, Timeouts::default()))))
}

pub fn installed() -> Option<Arc<Hub>> {
    HUB.get().cloned()
}

/// URL of the device MCP server for a turn, or `None` when no connector is enabled.
pub fn mcp_url_for_turn(http_port: u16, thread_id: &str) -> Option<String> {
    let hub = installed()?;
    hub.any_enabled()
        .then(|| format!("http://127.0.0.1:{http_port}/mcp/device?thread_id={thread_id}"))
}

/// The `fondation-device` entry for a turn's `SessionMcp`, or `None` when no connector is on.
pub fn session_server(
    http_port: u16,
    thread_id: &str,
) -> Option<fondation_providers::SessionMcpServer> {
    mcp_url_for_turn(http_port, thread_id).map(|url| fondation_providers::SessionMcpServer {
        name: MCP_SERVER_NAME.into(),
        url,
        headers: installed()
            .map(|h| {
                vec![(
                    "Authorization".to_string(),
                    format!("Bearer {}", h.mcp_token),
                )]
            })
            .unwrap_or_default(),
        stdio: None,
    })
}

/// The OnePass stdio server for a turn, when the user turned the OnePass source on and the app
/// is installed. The agent launches OnePass's own relay; OnePass asks to pair the agent and
/// approves each secret use itself.
pub fn onepass_session_server() -> Option<fondation_providers::SessionMcpServer> {
    let hub = installed()?;
    if !hub.sources.lock().onepass.enabled {
        return None;
    }
    let launch = ps::onepass_launch();
    launch
        .installed()
        .then(|| ps::onepass_session_server(&launch))
}

impl Hub {
    pub fn new(
        store: Option<Arc<FondationStore>>,
        vault: Box<dyn VaultBackend>,
        timeouts: Timeouts,
    ) -> Self {
        let load = |key: &str| store.as_ref().and_then(|s| s.get_kv(key).ok().flatten());
        let devices: Vec<DeviceRecord> = load(KV_DEVICES)
            .and_then(|v| serde_json::from_value(v).ok())
            .unwrap_or_default();
        let log: VecDeque<AccessLogEntry> = load(KV_LOG)
            .and_then(|v| serde_json::from_value(v).ok())
            .unwrap_or_default();
        let grants: Vec<(String, String)> = load(KV_GRANTS)
            .and_then(|v| serde_json::from_value(v).ok())
            .unwrap_or_default();
        let vault_index: Vec<VaultEntry> = load(KV_VAULT)
            .and_then(|v| serde_json::from_value(v).ok())
            .unwrap_or_default();
        let sources: ps::Sources = load(KV_SOURCES)
            .and_then(|v| serde_json::from_value(v).ok())
            .unwrap_or_default();
        let vault_enabled = load(KV_VAULT_ENABLED)
            .and_then(|v| v.as_bool())
            .unwrap_or(true);
        let mcp_token = load(KV_MCP_TOKEN)
            .and_then(|v| v.as_str().map(String::from))
            .filter(|t| t.len() >= 32)
            .unwrap_or_else(|| {
                let t = format!(
                    "{}{}",
                    uuid::Uuid::new_v4().simple(),
                    uuid::Uuid::new_v4().simple()
                );
                if let Some(s) = &store {
                    let _ = s.put_kv(KV_MCP_TOKEN, &json!(t), now_ms());
                }
                t
            });
        Self {
            store,
            vault,
            devices: Mutex::new(
                devices
                    .into_iter()
                    .map(|r| {
                        (
                            r.device_id.clone(),
                            LiveDevice {
                                record: r,
                                last_poll: None,
                            },
                        )
                    })
                    .collect(),
            ),
            pending: Mutex::new(Vec::new()),
            notify: Notify::new(),
            log: Mutex::new(log),
            grants: Mutex::new(grants.into_iter().collect()),
            vault_index: Mutex::new(vault_index),
            vault_enabled: Mutex::new(vault_enabled),
            sources: Mutex::new(sources),
            op_status: Mutex::new(None),
            installing_op: Mutex::new(false),
            mcp_token,
            timeouts,
        }
    }

    fn persist(&self, key: &str, v: Value) {
        if let Some(s) = &self.store {
            let _ = s.put_kv(key, &v, now_ms());
        }
    }

    fn persist_devices(&self) {
        let list: Vec<DeviceRecord> = self
            .devices
            .lock()
            .values()
            .map(|d| d.record.clone())
            .collect();
        self.persist(KV_DEVICES, json!(list));
    }

    // Devices

    pub fn register(&self, mut record: DeviceRecord) {
        record.last_seen_ms = now_ms();
        record.name = record.name.chars().take(80).collect();
        record.connectors.retain(|c| !c.kind.is_empty());
        {
            let mut d = self.devices.lock();
            let last_poll = d
                .get(&record.device_id)
                .and_then(|x| x.last_poll)
                .or(Some(Instant::now()));
            d.insert(record.device_id.clone(), LiveDevice { record, last_poll });
        }
        self.persist_devices();
    }

    pub fn unregister(&self, device_id: &str) {
        self.devices.lock().remove(device_id);
        self.persist_devices();
    }

    fn online(d: &LiveDevice) -> bool {
        d.last_poll.is_some_and(|t| t.elapsed() < ONLINE_WINDOW)
    }

    pub fn any_enabled(&self) -> bool {
        self.vault_tools_on()
            || self.onepassword_on()
            || self
                .devices
                .lock()
                .values()
                .any(|d| d.record.connectors.iter().any(usable))
    }

    fn vault_tools_on(&self) -> bool {
        *self.vault_enabled.lock()
            && self
                .vault_index
                .lock()
                .iter()
                .any(|e| !is_telegram_secret_name(&e.name))
    }

    /// 1Password tools: the source is on and the `op` CLI is installed.
    fn onepassword_on(&self) -> bool {
        self.sources.lock().onepassword.enabled && ps::find_op().is_some()
    }

    /// Whether an agent sees this tool now.
    fn tool_on(&self, t: &DeviceTool) -> bool {
        match t.name {
            "onepassword_list" | "onepassword_get" => self.onepassword_on(),
            _ => self.kind_enabled(t.kind),
        }
    }

    fn kind_enabled(&self, kind: &str) -> bool {
        if kind == KIND_PASSWORDS {
            return self.vault_tools_on();
        }
        self.devices.lock().values().any(|d| {
            d.record
                .connectors
                .iter()
                .any(|c| c.kind == kind && usable(c))
        })
    }

    /// Device answering `kind`: online first, then the Mac, then an explicit `prefer`.
    fn pick_device(&self, kind: &str, prefer: Option<&str>) -> Option<(DeviceRecord, bool)> {
        let d = self.devices.lock();
        let mut cands: Vec<&LiveDevice> = d
            .values()
            .filter(|x| {
                x.record
                    .connectors
                    .iter()
                    .any(|c| c.kind == kind && usable(c))
            })
            .collect();
        if let Some(p) = prefer.map(str::to_lowercase) {
            let want = match p.as_str() {
                "iphone" | "ios" | "phone" => Some("ios"),
                "mac" | "macos" => Some("macos"),
                _ => None,
            };
            let filtered: Vec<&LiveDevice> = cands
                .iter()
                .copied()
                .filter(|x| {
                    want.map(|w| x.record.platform == w).unwrap_or(false)
                        || x.record.name.to_lowercase() == p
                        || x.record.device_id == p
                })
                .collect();
            if !filtered.is_empty() {
                cands = filtered;
            }
        }
        cands.sort_by_key(|x| (!Self::online(x), x.record.platform != "macos"));
        cands.first().map(|x| (x.record.clone(), Self::online(x)))
    }

    fn connector(&self, device_id: &str, kind: &str) -> Option<ConnectorState> {
        self.devices
            .lock()
            .get(device_id)
            .and_then(|d| d.record.connectors.iter().find(|c| c.kind == kind).cloned())
    }

    fn touch(&self, device_id: &str) -> bool {
        let mut d = self.devices.lock();
        match d.get_mut(device_id) {
            Some(x) => {
                x.last_poll = Some(Instant::now());
                x.record.last_seen_ms = now_ms();
                true
            }
            None => false,
        }
    }

    /// Long poll of a device. `None` when the device is not registered.
    pub async fn poll(&self, device_id: &str, wait: Duration) -> Option<Vec<DeviceRequest>> {
        let deadline = Instant::now() + wait;
        loop {
            if !self.touch(device_id) {
                return None;
            }
            let notified = self.notify.notified();
            tokio::pin!(notified);
            notified.as_mut().enable();
            let out = self.take_for(device_id);
            if !out.is_empty() {
                return Some(out);
            }
            let now = Instant::now();
            if now >= deadline {
                return Some(vec![]);
            }
            let _ = tokio::time::timeout(deadline - now, notified).await;
        }
    }

    fn take_for(&self, device_id: &str) -> Vec<DeviceRequest> {
        let mut p = self.pending.lock();
        p.iter_mut()
            .filter(|x| {
                x.delivered_to.is_none()
                    && x.target.as_deref().map(|t| t == device_id).unwrap_or(true)
            })
            .map(|x| {
                x.delivered_to = Some(device_id.to_string());
                x.req.clone()
            })
            .collect()
    }

    /// Answer from the device that received the request.
    pub fn respond(&self, request_id: &str, device_id: Option<&str>, answer: DeviceAnswer) -> bool {
        let tx = {
            let mut p = self.pending.lock();
            let Some(x) = p.iter_mut().find(|x| x.req.id == request_id) else {
                return false;
            };
            if let (Some(d), Some(to)) = (device_id, x.delivered_to.as_deref())
                && d != to
            {
                return false;
            }
            x.tx.take()
        };
        match tx {
            Some(tx) => tx.send(answer).is_ok(),
            None => false,
        }
    }

    fn remove_pending(&self, id: &str) {
        self.pending.lock().retain(|x| x.req.id != id);
    }

    /// Sends a request to a device (or any open app when `target` is None) and waits.
    async fn roundtrip(
        &self,
        target: Option<String>,
        req: DeviceRequest,
    ) -> Result<DeviceAnswer, RoundtripError> {
        let (tx, mut rx) = oneshot::channel();
        let id = req.id.clone();
        let total = if req.approval {
            self.timeouts.approval
        } else {
            self.timeouts.answer
        };
        self.pending.lock().push(Pending {
            req,
            target,
            delivered_to: None,
            tx: Some(tx),
        });
        self.notify.notify_waiters();
        let first = tokio::time::timeout(self.timeouts.pickup, &mut rx).await;
        let out = match first {
            Ok(Ok(a)) => Ok(a),
            Ok(Err(_)) => Err(RoundtripError::Dropped),
            Err(_) => {
                let delivered = self
                    .pending
                    .lock()
                    .iter()
                    .any(|x| x.req.id == id && x.delivered_to.is_some());
                if !delivered {
                    Err(RoundtripError::Unreachable)
                } else {
                    match tokio::time::timeout(total.saturating_sub(self.timeouts.pickup), &mut rx)
                        .await
                    {
                        Ok(Ok(a)) => Ok(a),
                        Ok(Err(_)) => Err(RoundtripError::Dropped),
                        Err(_) => Err(RoundtripError::TimedOut),
                    }
                }
            }
        };
        self.remove_pending(&id);
        out
    }

    // Grants

    fn granted(&self, thread: &ThreadCtx, kind: &str) -> bool {
        thread
            .id
            .as_ref()
            .is_some_and(|t| self.grants.lock().contains(&(t.clone(), kind.to_string())))
    }

    fn grant(&self, thread: &ThreadCtx, kind: &str) {
        let Some(t) = thread.id.clone() else { return };
        let list: Vec<(String, String)> = {
            let mut g = self.grants.lock();
            g.insert((t, kind.to_string()));
            g.iter().cloned().collect()
        };
        self.persist(KV_GRANTS, json!(list));
    }

    /// "Disconnect": forget every "Always for this thread" of a connector (all when `kind` is None).
    pub fn revoke_grants(&self, kind: Option<&str>) -> usize {
        let (removed, list) = {
            let mut g = self.grants.lock();
            let before = g.len();
            g.retain(|(_, k)| kind.is_some_and(|want| want != k));
            (before - g.len(), g.iter().cloned().collect::<Vec<_>>())
        };
        self.persist(KV_GRANTS, json!(list));
        removed
    }

    // Log

    fn record(&self, e: AccessLogEntry) {
        let snapshot: Vec<AccessLogEntry> = {
            let mut l = self.log.lock();
            l.push_front(e);
            l.truncate(LOG_CAP);
            l.iter().cloned().collect()
        };
        self.persist(KV_LOG, json!(snapshot));
    }

    pub fn log_entries(&self, kind: Option<&str>, limit: usize) -> Vec<AccessLogEntry> {
        self.log
            .lock()
            .iter()
            .filter(|e| kind.is_none_or(|k| e.kind == k))
            .take(limit)
            .cloned()
            .collect()
    }

    pub fn clear_log(&self, kind: Option<&str>) {
        let snapshot: Vec<AccessLogEntry> = {
            let mut l = self.log.lock();
            l.retain(|e| kind.is_some_and(|k| e.kind != k));
            l.iter().cloned().collect()
        };
        self.persist(KV_LOG, json!(snapshot));
    }

    // Vault

    pub fn vault_list(&self) -> Vec<VaultEntry> {
        self.vault_index.lock().clone()
    }

    /// The entries the agents and the apps' vault screens see: the bots' Telegram tokens
    /// belong to the channel hub alone ([`is_telegram_secret_name`]) and are managed in the
    /// bot's Channels section.
    pub fn visible_vault_list(&self) -> Vec<VaultEntry> {
        self.vault_index
            .lock()
            .iter()
            .filter(|e| !is_telegram_secret_name(&e.name))
            .cloned()
            .collect()
    }

    pub fn vault_enabled(&self) -> bool {
        *self.vault_enabled.lock()
    }

    pub fn set_vault_enabled(&self, on: bool) {
        *self.vault_enabled.lock() = on;
        self.persist(KV_VAULT_ENABLED, json!(on));
    }

    fn persist_vault_index(&self) {
        let list = self.vault_index.lock().clone();
        self.persist(KV_VAULT, json!(list));
    }

    pub fn vault_put(&self, name: &str, value: &str, description: &str) -> Result<(), String> {
        if !valid_secret_name(name) {
            return Err(
                "Use letters, digits and _ (like an environment variable), at most 64.".into(),
            );
        }
        if value.is_empty() || value.len() > 16 * 1024 {
            return Err("The value must be 1 to 16384 bytes.".into());
        }
        self.vault.set(name, value)?;
        let now = now_ms();
        {
            let mut idx = self.vault_index.lock();
            let description: String = description.chars().take(200).collect();
            match idx.iter_mut().find(|e| e.name == name) {
                Some(e) => {
                    e.updated_ms = now;
                    e.description = description;
                }
                None => idx.push(VaultEntry {
                    name: name.into(),
                    description,
                    created_ms: now,
                    updated_ms: now,
                    last_used_ms: None,
                }),
            }
            idx.sort_by(|a, b| a.name.cmp(&b.name));
        }
        self.persist_vault_index();
        Ok(())
    }

    /// Value of a vault entry for the daemon's own features (dictation API keys). Never logged.
    pub fn vault_secret(&self, name: &str) -> Result<Option<String>, String> {
        if !self.vault_index.lock().iter().any(|e| e.name == name) {
            return Ok(None);
        }
        self.vault.get(name)
    }

    pub fn vault_delete(&self, name: &str) -> Result<bool, String> {
        let existed = self.vault_index.lock().iter().any(|e| e.name == name);
        self.vault.delete(name)?;
        self.vault_index.lock().retain(|e| e.name != name);
        self.persist_vault_index();
        Ok(existed)
    }

    // MCP

    pub fn mcp_tools(&self) -> Vec<Value> {
        let mut tools: Vec<Value> = DEVICE_TOOLS
            .iter()
            .filter(|t| self.tool_on(t))
            .map(|t| {
                json!({
                    "name": t.name,
                    "description": t.description,
                    "inputSchema": input_schema(t.name),
                })
            })
            .collect();
        tools.push(json!({
            "name": "device_connectors_status",
            "description": "Which device connectors the user enabled (Calendar, Reminders, Contacts, Location, Health, vault) and whether their device is reachable now.",
            "inputSchema": { "type": "object", "properties": {} },
        }));
        tools
    }

    pub fn status(&self) -> Value {
        let d = self.devices.lock();
        let mut connectors = Vec::new();
        for x in d.values() {
            for c in x.record.connectors.iter().filter(|c| usable(c)) {
                connectors.push(json!({
                    "kind": c.kind,
                    "device": x.record.name,
                    "platform": x.record.platform,
                    "reachable": Self::online(x),
                    "scope": c.scope,
                }));
            }
        }
        json!({
            "connectors": connectors,
            "vault": { "enabled": self.vault_enabled(), "items": self.visible_vault_list().len() },
            "onepass": { "enabled": self.sources.lock().onepass.enabled, "server": ps::ONEPASS_SERVER_NAME },
            "onepassword": { "enabled": self.onepassword_on() },
        })
    }

    /// Runs one tool call. `Err` is a tool error text for the agent.
    pub async fn call_tool(
        &self,
        name: &str,
        args: Value,
        thread: &ThreadCtx,
    ) -> Result<Value, String> {
        if name == "device_connectors_status" {
            return Ok(self.status());
        }
        let Some(t) = tool(name) else {
            return Err(format!("Unknown tool: {name}"));
        };
        if !self.tool_on(t) {
            if t.name.starts_with("onepassword_") {
                return Err("1Password is not connected. The user can turn it on in Fondation Settings > Connectors > Passwords > 1Password.".into());
            }
            return Err(format!(
                "The {} connector is not enabled. The user can turn it on in Fondation Settings > Connectors.",
                kind_label(t.kind)
            ));
        }
        match t.name {
            "secret_list" => {
                let items: Vec<Value> = self
                    .visible_vault_list()
                    .into_iter()
                    .map(|e| json!({ "name": e.name, "description": e.description }))
                    .collect();
                self.record(self.entry(t, None, thread, "ok", Some(items.len() as u64)));
                Ok(json!({ "count": items.len(), "secrets": items }))
            }
            "secret_get" => self.secret_get(t, args, thread).await,
            "onepassword_list" => {
                let op = ps::find_op().ok_or("The 1Password CLI (op) is not installed.")?;
                let vault = args
                    .get("vault")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|v| !v.is_empty());
                match ps::onepassword_list(&op, vault).await {
                    Ok(v) => {
                        self.record(self.entry(t, None, thread, "ok", result_count(&v)));
                        Ok(v)
                    }
                    Err(e) => {
                        self.record(self.entry(t, None, thread, "error", None));
                        Err(e)
                    }
                }
            }
            "onepassword_get" => self.onepassword_get(t, args, thread).await,
            _ => self.device_call(t, args, thread).await,
        }
    }

    fn entry(
        &self,
        t: &DeviceTool,
        device: Option<&str>,
        thread: &ThreadCtx,
        outcome: &str,
        count: Option<u64>,
    ) -> AccessLogEntry {
        AccessLogEntry {
            id: format!("dcl_{}", uuid::Uuid::new_v4().simple()),
            at_ms: now_ms(),
            kind: t.kind.into(),
            tool: t.name.into(),
            device_name: device.map(String::from),
            thread_id: thread.id.clone(),
            thread_title: thread.title.clone(),
            outcome: outcome.into(),
            count,
            summary: log_summary(t.name, outcome, count),
        }
    }

    async fn device_call(
        &self,
        t: &DeviceTool,
        args: Value,
        thread: &ThreadCtx,
    ) -> Result<Value, String> {
        let prefer = args.get("device").and_then(Value::as_str);
        let Some((dev, online)) = self.pick_device(t.kind, prefer) else {
            return Err(format!(
                "The {} connector is not enabled.",
                kind_label(t.kind)
            ));
        };
        let label = device_label(&dev);
        if !online {
            self.record(self.entry(t, Some(&dev.name), thread, "unreachable", None));
            return Err(unreachable_text(&label));
        }
        let conn = self.connector(&dev.device_id, t.kind);
        let approval = match t.sensitivity {
            Sensitivity::Never => false,
            Sensitivity::Always | Sensitivity::PerUse => !self.granted(thread, t.kind),
            Sensitivity::WhenPrecise => {
                conn.as_ref().is_some_and(|c| c.precise) && !self.granted(thread, t.kind)
            }
        };
        let req = DeviceRequest {
            id: format!("dcr_{}", uuid::Uuid::new_v4().simple()),
            kind: t.kind.into(),
            tool: t.name.into(),
            args: sanitize_args(t.name, &args),
            approval,
            choices: if approval {
                vec!["allow_once", "always_thread", "deny"]
            } else {
                vec![]
            },
            thread_id: thread.id.clone(),
            thread_title: thread.title.clone(),
            summary: prompt_summary(t.name),
            created_ms: now_ms(),
        };
        match self.roundtrip(Some(dev.device_id.clone()), req).await {
            Ok(a) => {
                if approval {
                    match a.decision.as_deref() {
                        Some("always_thread") => self.grant(thread, t.kind),
                        Some("allow_once") => {}
                        _ => {
                            self.record(self.entry(t, Some(&dev.name), thread, "denied", None));
                            return Err("The user denied this request. Do not ask again in this turn; continue without it.".into());
                        }
                    }
                }
                if let Some(e) = a.error {
                    self.record(self.entry(t, Some(&dev.name), thread, "error", None));
                    return Err(e);
                }
                let result = a.result.unwrap_or(Value::Null);
                let count = result_count(&result);
                self.record(self.entry(t, Some(&dev.name), thread, "ok", count));
                Ok(result)
            }
            Err(RoundtripError::Unreachable) | Err(RoundtripError::Dropped) => {
                self.record(self.entry(t, Some(&dev.name), thread, "unreachable", None));
                Err(unreachable_text(&label))
            }
            Err(RoundtripError::TimedOut) => {
                self.record(self.entry(t, Some(&dev.name), thread, "error", None));
                Err(if approval {
                    "No answer from the user in time. Continue without it.".into()
                } else {
                    format!("{label} did not answer in time.")
                })
            }
        }
    }

    async fn secret_get(
        &self,
        t: &DeviceTool,
        args: Value,
        thread: &ThreadCtx,
    ) -> Result<Value, String> {
        let name = args
            .get("name")
            .and_then(Value::as_str)
            .unwrap_or("")
            .trim()
            .to_string();
        // A bot's Telegram token gets the answer of an unknown name: the agents never see it.
        if is_telegram_secret_name(&name) || !self.vault_index.lock().iter().any(|e| e.name == name)
        {
            return Err(UNKNOWN_SECRET_TEXT.into());
        }
        let delivery = args
            .get("delivery")
            .and_then(Value::as_str)
            .unwrap_or("file")
            .to_string();
        if delivery != "file" && delivery != "secretRef" {
            return Err("delivery must be \"file\" or \"secretRef\".".into());
        }
        let req = DeviceRequest {
            id: format!("dcr_{}", uuid::Uuid::new_v4().simple()),
            kind: KIND_PASSWORDS.into(),
            tool: t.name.into(),
            args: json!({ "name": name, "delivery": delivery }),
            approval: true,
            choices: vec!["allow_once", "deny"],
            thread_id: thread.id.clone(),
            thread_title: thread.title.clone(),
            summary: format!("Use the secret {name}"),
            created_ms: now_ms(),
        };
        let answer = match self.roundtrip(None, req).await {
            Ok(a) => a,
            Err(RoundtripError::Unreachable) | Err(RoundtripError::Dropped) => {
                self.record(self.entry(t, None, thread, "unreachable", None));
                return Err("No Fondation app is open to approve this secret. Ask the user to open Fondation on the Mac or the iPhone.".into());
            }
            Err(RoundtripError::TimedOut) => {
                self.record(self.entry(t, None, thread, "error", None));
                return Err("No answer from the user in time. Continue without it.".into());
            }
        };
        if answer.decision.as_deref() != Some("allow_once") {
            self.record(self.entry(t, None, thread, "denied", None));
            return Err("The user denied this secret. Do not ask again in this turn; say what is blocked and continue.".into());
        }
        let value = self
            .vault
            .get(&name)?
            .ok_or_else(|| format!("The secret {name} is missing from the Keychain."))?;
        {
            let mut idx = self.vault_index.lock();
            if let Some(e) = idx.iter_mut().find(|e| e.name == name) {
                e.last_used_ms = Some(now_ms());
            }
        }
        self.persist_vault_index();
        self.record(self.entry(t, None, thread, "ok", Some(1)));
        deliver_secret(&name, &name, value, &delivery)
    }

    /// Asks "Allow once / Deny" on an open app for one secret use (vault or 1Password).
    async fn approve_secret(
        &self,
        t: &DeviceTool,
        thread: &ThreadCtx,
        args: Value,
        summary: String,
    ) -> Result<(), String> {
        let req = DeviceRequest {
            id: format!("dcr_{}", uuid::Uuid::new_v4().simple()),
            kind: KIND_PASSWORDS.into(),
            tool: t.name.into(),
            args,
            approval: true,
            choices: vec!["allow_once", "deny"],
            thread_id: thread.id.clone(),
            thread_title: thread.title.clone(),
            summary,
            created_ms: now_ms(),
        };
        let answer = match self.roundtrip(None, req).await {
            Ok(a) => a,
            Err(RoundtripError::Unreachable) | Err(RoundtripError::Dropped) => {
                self.record(self.entry(t, None, thread, "unreachable", None));
                return Err("No Fondation app is open to approve this secret. Ask the user to open Fondation on the Mac or the iPhone.".into());
            }
            Err(RoundtripError::TimedOut) => {
                self.record(self.entry(t, None, thread, "error", None));
                return Err("No answer from the user in time. Continue without it.".into());
            }
        };
        if answer.decision.as_deref() != Some("allow_once") {
            self.record(self.entry(t, None, thread, "denied", None));
            return Err("The user denied this secret. Do not ask again in this turn; say what is blocked and continue.".into());
        }
        Ok(())
    }

    async fn onepassword_get(
        &self,
        t: &DeviceTool,
        args: Value,
        thread: &ThreadCtx,
    ) -> Result<Value, String> {
        let text = |k: &str, max: usize| {
            args.get(k)
                .and_then(Value::as_str)
                .map(|v| v.trim().chars().take(max).collect::<String>())
                .filter(|v| !v.is_empty())
        };
        let item = text("item", 200)
            .ok_or("item is required (name or id). Call onepassword_list for the names.")?;
        let field = text("field", 100).unwrap_or_else(|| "password".into());
        let vault = text("vault", 200);
        let delivery = text("delivery", 20).unwrap_or_else(|| "file".into());
        if delivery != "file" && delivery != "secretRef" {
            return Err("delivery must be \"file\" or \"secretRef\".".into());
        }
        let op = ps::find_op().ok_or("The 1Password CLI (op) is not installed.")?;
        self.approve_secret(
            t,
            thread,
            json!({ "item": item, "field": field, "vault": vault, "delivery": delivery }),
            format!("Use \"{field}\" of the 1Password item {item}"),
        )
        .await?;
        let read = async {
            let (_title, _label, reference) =
                ps::onepassword_resolve(&op, &item, &field, vault.as_deref()).await?;
            ps::onepassword_read(&op, &reference).await
        };
        let value = match read.await {
            Ok(v) => v,
            Err(e) => {
                self.record(self.entry(t, None, thread, "error", None));
                return Err(e);
            }
        };
        self.record(self.entry(t, None, thread, "ok", Some(1)));
        let env = env_name(&format!("OP_{item}_{field}"));
        deliver_secret(&format!("{item} / {field}"), &env, value, &delivery)
    }

    // Password sources (OnePass, 1Password)

    fn persist_sources(&self) {
        let v = json!(*self.sources.lock());
        self.persist(KV_SOURCES, v);
    }

    async fn op_status(&self, fresh: bool) -> ps::Probe {
        if *self.installing_op.lock() {
            return ps::Probe::new(
                "installing",
                Some("Installing the 1Password CLI with Homebrew…".into()),
            );
        }
        if !fresh
            && let Some((at, p)) = self.op_status.lock().clone()
            && at.elapsed() < OP_STATUS_TTL
        {
            return p;
        }
        let p = ps::onepassword_status(ps::find_op().as_deref()).await;
        *self.op_status.lock() = Some((Instant::now(), p.clone()));
        p
    }

    /// Sources of the Passwords connector, for the apps: toggles, statuses and counts only.
    pub async fn password_sources(&self) -> Value {
        let vault_items = self.visible_vault_list().len();
        let op = self.op_status(false).await;
        let launch = ps::onepass_launch();
        let src = self.sources.lock().clone();
        let onepass_status = if !launch.installed() {
            "not_installed".to_string()
        } else {
            src.onepass
                .probe
                .as_ref()
                .map(|p| p.status.clone())
                .unwrap_or_else(|| "unchecked".into())
        };
        let onepass_probe = src.onepass.probe.clone().unwrap_or_default();
        // 1Password counts come from the last Test, while the CLI status still allows it.
        let opw_probe = src
            .onepassword
            .probe
            .clone()
            .filter(|_| op.status == "connected");
        json!({
            "sources": [
                {
                    "id": ps::VAULT,
                    "title": "Fondation vault",
                    "enabled": self.vault_enabled(),
                    "status": if vault_items == 0 { "setup" } else { "connected" },
                    "status_label": if vault_items == 0 { "Set up" } else { "Connected" },
                    "items": vault_items,
                },
                {
                    "id": ps::ONEPASS,
                    "title": "OnePass",
                    "enabled": src.onepass.enabled,
                    "status": onepass_status,
                    "status_label": ps::status_label(&onepass_status),
                    "items": onepass_probe.items.filter(|_| onepass_status == "connected"),
                    "vaults": onepass_probe.vaults.filter(|_| onepass_status == "connected"),
                    "message": if launch.installed() { onepass_probe.message.clone() } else { Some("OnePass is not installed in /Applications.".into()) },
                    "checked_ms": src.onepass.probe.as_ref().map(|p| p.at_ms),
                    "server": ps::ONEPASS_SERVER_NAME,
                },
                {
                    "id": ps::ONEPASSWORD,
                    "title": "1Password",
                    "enabled": src.onepassword.enabled,
                    "status": op.status,
                    "status_label": ps::status_label(&op.status),
                    "items": opw_probe.as_ref().and_then(|p| p.items),
                    "vaults": opw_probe.as_ref().and_then(|p| p.vaults),
                    "message": op.message,
                    "checked_ms": src.onepassword.probe.as_ref().map(|p| p.at_ms),
                    "cli_installed": ps::find_op().is_some(),
                    "brew_installed": ps::find_brew().is_some(),
                },
            ]
        })
    }

    /// "Test" of a source: OnePass connects like an agent (pairing prompt the first time),
    /// 1Password counts vaults and items (unlock prompt in 1Password). Counts only.
    pub async fn test_source(&self, id: &str) -> Result<ps::Probe, String> {
        let probe = match id {
            ps::ONEPASS => ps::probe_onepass(&ps::onepass_launch()).await,
            ps::ONEPASSWORD => {
                let p = ps::onepassword_test(ps::find_op().as_deref()).await;
                *self.op_status.lock() = None;
                p
            }
            _ => return Err("unknown source".into()),
        };
        if let Some(s) = self.sources.lock().get_mut(id) {
            s.probe = Some(probe.clone());
        }
        self.persist_sources();
        Ok(probe)
    }

    pub async fn set_source_enabled(&self, id: &str, on: bool) -> Result<(), String> {
        if id == ps::VAULT {
            self.set_vault_enabled(on);
            return Ok(());
        }
        {
            let mut s = self.sources.lock();
            let st = s.get_mut(id).ok_or("unknown source")?;
            st.enabled = on;
        }
        self.persist_sources();
        if on {
            // OnePass: the first connection makes OnePass ask to pair Fondation.
            let _ = self.test_source(id).await;
        }
        Ok(())
    }

    /// Runs `brew install --cask 1password-cli` in the background (the app asked first).
    pub fn install_op_cli(self: &Arc<Self>) -> Result<(), String> {
        if ps::find_op().is_some() {
            return Err("The 1Password CLI is already installed.".into());
        }
        if ps::find_brew().is_none() {
            return Err("Homebrew is not installed. Install the 1Password CLI from https://developer.1password.com/docs/cli/get-started/".into());
        }
        {
            let mut i = self.installing_op.lock();
            if *i {
                return Ok(());
            }
            *i = true;
        }
        let hub = Arc::clone(self);
        tokio::spawn(async move {
            let r = ps::install_op_cli().await;
            *hub.installing_op.lock() = false;
            *hub.op_status.lock() = None;
            if let Err(e) = r {
                let p = ps::Probe::new("error", Some(format!("Install failed: {e}")));
                *hub.op_status.lock() = Some((Instant::now(), p));
            }
        });
        Ok(())
    }
}

/// Hands a secret value to the agent's tools: an owner-only file (default) or a one-use
/// `secretRef`. The value never appears in the result.
fn deliver_secret(shown: &str, env: &str, value: String, delivery: &str) -> Result<Value, String> {
    if delivery == "secretRef" {
        let r = crate::secret_requests::store_ref(value);
        return Ok(json!({
            "name": shown,
            "secretRef": r,
            "note": "One use, for preview_act type. Never print or echo the value."
        }));
    }
    let name = env;
    {
        let dir = std::env::temp_dir()
            .join("fondation-secrets")
            .join(format!("vault_{}", uuid::Uuid::new_v4().simple()));
        let path = write_owner_only(&dir, name, &value)?;
        if let Ok(h) = tokio::runtime::Handle::try_current() {
            let d = dir.clone();
            h.spawn(async move {
                tokio::time::sleep(SECRET_FILE_TTL).await;
                let _ = std::fs::remove_dir_all(d);
            });
        }
        Ok(json!({
            "name": shown,
            "file": path.display().to_string(),
            "usage": format!("export {name}=\"$(cat '{}')\"", path.display()),
            "expires_in_seconds": SECRET_FILE_TTL.as_secs(),
            "note": "Read the file only inside the command that needs it. Never print, echo or commit the value."
        }))
    }
}

/// `OP_GitHub_password` -> `OP_GITHUB_PASSWORD`: an environment variable name and file name.
fn env_name(raw: &str) -> String {
    let mut out: String = raw
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() {
                c.to_ascii_uppercase()
            } else {
                '_'
            }
        })
        .collect();
    while out.contains("__") {
        out = out.replace("__", "_");
    }
    let out = out.trim_matches('_').chars().take(64).collect::<String>();
    if out.is_empty() {
        "OP_SECRET".into()
    } else {
        out
    }
}

impl Hub {
    pub fn overview(&self) -> Value {
        let mut devices: Vec<Value> = self
            .devices
            .lock()
            .values()
            .map(|x| {
                json!({
                    "device_id": x.record.device_id,
                    "name": x.record.name,
                    "platform": x.record.platform,
                    "online": Self::online(x),
                    "last_seen_ms": x.record.last_seen_ms,
                    "connectors": x.record.connectors,
                })
            })
            .collect();
        devices.sort_by(|a, b| a["name"].as_str().cmp(&b["name"].as_str()));
        let mut grants: HashMap<String, usize> = HashMap::new();
        for (_, k) in self.grants.lock().iter() {
            *grants.entry(k.clone()).or_default() += 1;
        }
        json!({
            "devices": devices,
            "vault": { "enabled": self.vault_enabled(), "items": self.visible_vault_list().len() },
            "grants": grants,
            "mcp_server": MCP_SERVER_NAME,
            "agent_access": self.any_enabled(),
        })
    }
}

#[derive(Debug)]
enum RoundtripError {
    Unreachable,
    Dropped,
    TimedOut,
}

fn usable(c: &ConnectorState) -> bool {
    c.enabled && c.status == "connected"
}

pub fn kind_label(kind: &str) -> &'static str {
    match kind {
        KIND_CALENDAR => "Calendar",
        KIND_REMINDERS => "Reminders",
        KIND_CONTACTS => "Contacts",
        KIND_LOCATION => "Location",
        KIND_HEALTH => "Health",
        KIND_FINANCES => "Finances",
        KIND_EMAIL => "Email",
        KIND_PASSWORDS => "Passwords",
        _ => "device",
    }
}

fn device_label(d: &DeviceRecord) -> String {
    match d.platform.as_str() {
        "ios" => "iPhone".into(),
        _ if d.name.trim().is_empty() => "Mac".into(),
        _ => d.name.clone(),
    }
}

fn unreachable_text(label: &str) -> String {
    format!(
        "{label} not reachable. Open Fondation on the {label} and keep it in the foreground, then try again."
    )
}

fn prompt_summary(tool: &str) -> String {
    match tool {
        "calendar_events" => "Read calendar events",
        "reminders_list" => "Read reminders",
        "contacts_search" => "Search your contacts",
        "location_current" => "Read your current location",
        "health_summary" => "Read your health summary",
        _ => "Read device data",
    }
    .into()
}

fn noun(tool: &str, n: u64) -> &'static str {
    let one = n == 1;
    match tool {
        "calendar_events" => {
            if one {
                "event"
            } else {
                "events"
            }
        }
        "reminders_list" => {
            if one {
                "reminder"
            } else {
                "reminders"
            }
        }
        "contacts_search" => {
            if one {
                "contact"
            } else {
                "contacts"
            }
        }
        "location_current" => "location",
        "health_summary" => {
            if one {
                "day of health data"
            } else {
                "days of health data"
            }
        }
        "secret_list" => {
            if one {
                "secret name"
            } else {
                "secret names"
            }
        }
        "secret_get" | "onepassword_get" => "secret",
        "onepassword_list" => {
            if one {
                "1Password item name"
            } else {
                "1Password item names"
            }
        }
        _ => "items",
    }
}

fn log_summary(tool: &str, outcome: &str, count: Option<u64>) -> String {
    match outcome {
        "ok" => match (tool, count) {
            ("location_current", _) => "Read location".into(),
            ("secret_get", _) => "Used 1 secret".into(),
            ("onepassword_get", _) => "Used 1 1Password secret".into(),
            (_, Some(n)) => format!("Read {n} {}", noun(tool, n)),
            _ => "Read data".into(),
        },
        "denied" => "Denied".into(),
        "unreachable" => "Device not reachable".into(),
        _ => "Failed".into(),
    }
}

fn result_count(v: &Value) -> Option<u64> {
    if let Some(n) = v.get("count").and_then(Value::as_u64) {
        return Some(n);
    }
    v.as_object()?
        .values()
        .find_map(|x| x.as_array().map(|a| a.len() as u64))
}

/// Only the arguments a device needs, with bounds.
fn sanitize_args(tool: &str, args: &Value) -> Value {
    let s = |k: &str, max: usize| {
        args.get(k)
            .and_then(Value::as_str)
            .map(|v| v.chars().take(max).collect::<String>())
    };
    let n =
        |k: &str, lo: u64, hi: u64| args.get(k).and_then(Value::as_u64).map(|v| v.clamp(lo, hi));
    match tool {
        "calendar_events" => {
            json!({ "start": s("start", 40), "end": s("end", 40), "days": n("days", 1, 31) })
        }
        "reminders_list" => json!({
            "list": s("list", 120),
            "include_completed": args.get("include_completed").and_then(Value::as_bool).unwrap_or(false),
            "limit": n("limit", 1, 200).unwrap_or(50),
        }),
        "contacts_search" => {
            json!({ "query": s("query", 120).unwrap_or_default(), "limit": n("limit", 1, 25).unwrap_or(10) })
        }
        "health_summary" => json!({ "days": n("days", 1, 30).unwrap_or(7) }),
        _ => json!({}),
    }
}

#[cfg(windows)]
fn write_owner_only(dir: &std::path::Path, name: &str, value: &str) -> Result<PathBuf, String> {
    std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
    let _ = fondation_platform::secret_file::restrict(dir);
    let path = dir.join(name);
    fondation_platform::secret_file::write_private(&path, value.as_bytes())
        .map_err(|e| e.to_string())?;
    Ok(path)
}

#[cfg(unix)]
fn write_owner_only(dir: &std::path::Path, name: &str, value: &str) -> Result<PathBuf, String> {
    use std::io::Write;
    std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700));
    }
    let path = dir.join(name);
    let mut opts = std::fs::OpenOptions::new();
    opts.write(true).create(true).truncate(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let mut f = opts.open(&path).map_err(|e| e.to_string())?;
    f.write_all(value.as_bytes()).map_err(|e| e.to_string())?;
    Ok(path)
}

// ── MCP JSON-RPC ──

/// Handles one JSON-RPC message of the device MCP server. `None` for a notification.
pub async fn handle_rpc(hub: &Hub, thread: &ThreadCtx, req: &Value) -> Option<Value> {
    let id = req.get("id").cloned();
    let method = req.get("method").and_then(Value::as_str).unwrap_or("");
    let id = id?;
    let result = match method {
        "initialize" => json!({
            "protocolVersion": req.pointer("/params/protocolVersion").and_then(Value::as_str).unwrap_or("2025-03-26"),
            "capabilities": { "tools": { "listChanged": false } },
            "serverInfo": { "name": MCP_SERVER_NAME, "version": env!("CARGO_PKG_VERSION") },
            "instructions": "Personal data the user chose to share from their Mac or iPhone. Sensitive reads ask the user first. Never print vault secret values."
        }),
        "ping" => json!({}),
        "tools/list" => json!({ "tools": hub.mcp_tools() }),
        "tools/call" => {
            let name = req
                .pointer("/params/name")
                .and_then(Value::as_str)
                .unwrap_or("");
            let args = req
                .pointer("/params/arguments")
                .cloned()
                .unwrap_or_else(|| json!({}));
            match hub.call_tool(name, args, thread).await {
                Ok(v) => json!({
                    "content": [{ "type": "text", "text": serde_json::to_string(&v).unwrap_or_default() }],
                    "isError": false
                }),
                Err(e) => json!({
                    "content": [{ "type": "text", "text": e }],
                    "isError": true
                }),
            }
        }
        other => {
            return Some(json!({
                "jsonrpc": "2.0",
                "id": id,
                "error": { "code": -32601, "message": format!("Unknown method: {other}") }
            }));
        }
    };
    Some(json!({ "jsonrpc": "2.0", "id": id, "result": result }))
}

// ── HTTP ──

#[derive(Clone)]
struct DcState {
    hub: Arc<Hub>,
    rt: Arc<FondationRuntime>,
}

pub fn device_connectors_router(rt: Arc<FondationRuntime>) -> Router {
    let hub = install(Arc::clone(&rt.store));
    Router::new()
        .route("/mcp/device", post(mcp_device).get(mcp_device_get))
        .route("/api/device-connectors", get(api_overview))
        .route(
            "/api/device-connectors/devices/{device_id}",
            put(api_register).delete(api_unregister),
        )
        .route(
            "/api/device-connectors/devices/{device_id}/poll",
            get(api_poll),
        )
        .route(
            "/api/device-connectors/requests/{request_id}/respond",
            post(api_respond),
        )
        .route(
            "/api/device-connectors/log",
            get(api_log).delete(api_clear_log),
        )
        .route("/api/device-connectors/grants", delete(api_revoke_grants))
        .route(
            "/api/device-connectors/vault",
            get(api_vault_list).post(api_vault_put),
        )
        .route(
            "/api/device-connectors/vault/enabled",
            put(api_vault_enabled),
        )
        .route(
            "/api/device-connectors/vault/{name}",
            delete(api_vault_delete),
        )
        .route("/api/device-connectors/password-sources", get(api_sources))
        .route(
            "/api/device-connectors/password-sources/{id}/enabled",
            put(api_source_enabled),
        )
        .route(
            "/api/device-connectors/password-sources/{id}/test",
            post(api_source_test),
        )
        .route(
            "/api/device-connectors/password-sources/onepassword/install",
            post(api_install_op),
        )
        .with_state(DcState { hub, rt })
}

/// Answer of `secret_get` for a name the agent may not use (absent, or a bot's Telegram token).
/// Fixed: the name is never quoted back.
const UNKNOWN_SECRET_TEXT: &str =
    "No secret with this name in the vault. Call secret_list for the names.";
/// Refusal of the vault routes for a bot's Telegram token ([`is_telegram_secret_name`]): only
/// the bot's channel settings store or delete it, under the local API token.
const TELEGRAM_SECRET_REFUSED: &str = "Managed by the bot's Telegram channel.";

fn bad(code: StatusCode, msg: impl Into<String>) -> Response {
    (code, Json(json!({ "error": msg.into() }))).into_response()
}

#[derive(Deserialize, Default)]
struct McpQuery {
    thread_id: Option<String>,
}

fn thread_ctx(rt: &FondationRuntime, thread_id: Option<String>) -> ThreadCtx {
    let title = thread_id.as_deref().and_then(|id| {
        rt.store
            .get_thread_family(id)
            .ok()
            .and_then(|f| f.into_iter().find(|t| t.id == id).map(|t| t.title))
    });
    ThreadCtx {
        id: thread_id,
        title,
    }
}

async fn mcp_device(
    State(st): State<DcState>,
    Query(q): Query<McpQuery>,
    headers: axum::http::HeaderMap,
    body: Bytes,
) -> Response {
    let expected = format!("Bearer {}", st.hub.mcp_token);
    let given = headers
        .get(axum::http::header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    if !constant_time_eq(given.as_bytes(), expected.as_bytes()) {
        return bad(
            StatusCode::UNAUTHORIZED,
            "fondation-device is only for agent sessions started by Fondation",
        );
    }
    let Ok(req) = serde_json::from_slice::<Value>(&body) else {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({ "jsonrpc": "2.0", "id": null, "error": { "code": -32700, "message": "Parse error" } })),
        )
            .into_response();
    };
    let thread = thread_ctx(&st.rt, q.thread_id.filter(|t| !t.is_empty()));
    if let Some(batch) = req.as_array() {
        let mut out = Vec::new();
        for r in batch {
            if let Some(v) = handle_rpc(&st.hub, &thread, r).await {
                out.push(v);
            }
        }
        if out.is_empty() {
            return StatusCode::ACCEPTED.into_response();
        }
        return Json(Value::Array(out)).into_response();
    }
    match handle_rpc(&st.hub, &thread, &req).await {
        Some(v) => Json(v).into_response(),
        None => StatusCode::ACCEPTED.into_response(),
    }
}

fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    a.len() == b.len() && a.iter().zip(b).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0
}

/// No server-initiated stream.
async fn mcp_device_get() -> Response {
    StatusCode::METHOD_NOT_ALLOWED.into_response()
}

async fn api_overview(State(st): State<DcState>) -> Json<Value> {
    Json(st.hub.overview())
}

#[derive(Deserialize)]
struct RegisterBody {
    name: String,
    platform: String,
    #[serde(default)]
    connectors: Vec<ConnectorState>,
}

async fn api_register(
    State(st): State<DcState>,
    Path(device_id): Path<String>,
    Json(b): Json<RegisterBody>,
) -> Response {
    if device_id.is_empty() || device_id.len() > 80 {
        return bad(StatusCode::BAD_REQUEST, "invalid device id");
    }
    st.hub.register(DeviceRecord {
        device_id,
        name: b.name,
        platform: b.platform,
        connectors: b.connectors,
        last_seen_ms: 0,
    });
    Json(st.hub.overview()).into_response()
}

async fn api_unregister(State(st): State<DcState>, Path(device_id): Path<String>) -> StatusCode {
    st.hub.unregister(&device_id);
    StatusCode::NO_CONTENT
}

#[derive(Deserialize)]
struct PollQuery {
    wait_ms: Option<u64>,
}

async fn api_poll(
    State(st): State<DcState>,
    Path(device_id): Path<String>,
    Query(q): Query<PollQuery>,
) -> Response {
    let wait = Duration::from_millis(q.wait_ms.unwrap_or(20_000).min(25_000));
    match st.hub.poll(&device_id, wait).await {
        Some(reqs) => Json(json!({ "requests": reqs })).into_response(),
        None => bad(StatusCode::NOT_FOUND, "device not registered"),
    }
}

#[derive(Deserialize)]
struct RespondBody {
    device_id: Option<String>,
    #[serde(flatten)]
    answer: DeviceAnswerBody,
}

#[derive(Deserialize)]
struct DeviceAnswerBody {
    decision: Option<String>,
    result: Option<Value>,
    error: Option<String>,
}

async fn api_respond(
    State(st): State<DcState>,
    Path(request_id): Path<String>,
    Json(b): Json<RespondBody>,
) -> Response {
    let ok = st.hub.respond(
        &request_id,
        b.device_id.as_deref(),
        DeviceAnswer {
            decision: b.answer.decision,
            result: b.answer.result,
            error: b.answer.error,
        },
    );
    if ok {
        Json(json!({ "ok": true })).into_response()
    } else {
        bad(StatusCode::GONE, "This request is no longer waiting.")
    }
}

#[derive(Deserialize)]
struct KindQuery {
    kind: Option<String>,
    limit: Option<usize>,
}

async fn api_log(State(st): State<DcState>, Query(q): Query<KindQuery>) -> Json<Value> {
    let entries = st
        .hub
        .log_entries(q.kind.as_deref(), q.limit.unwrap_or(50).min(LOG_CAP));
    Json(json!({ "entries": entries }))
}

async fn api_clear_log(State(st): State<DcState>, Query(q): Query<KindQuery>) -> StatusCode {
    st.hub.clear_log(q.kind.as_deref());
    StatusCode::NO_CONTENT
}

async fn api_revoke_grants(State(st): State<DcState>, Query(q): Query<KindQuery>) -> Json<Value> {
    let removed = st.hub.revoke_grants(q.kind.as_deref());
    Json(json!({ "removed": removed }))
}

async fn api_vault_list(State(st): State<DcState>) -> Json<Value> {
    Json(json!({ "enabled": st.hub.vault_enabled(), "secrets": st.hub.visible_vault_list() }))
}

#[derive(Deserialize)]
struct VaultPut {
    name: String,
    value: String,
    #[serde(default)]
    description: String,
}

async fn api_vault_put(State(st): State<DcState>, Json(b): Json<VaultPut>) -> Response {
    if is_telegram_secret_name(b.name.trim()) {
        tracing::info!("vault_telegram_secret_refused");
        return bad(StatusCode::FORBIDDEN, TELEGRAM_SECRET_REFUSED);
    }
    match st
        .hub
        .vault_put(b.name.trim(), &b.value, b.description.trim())
    {
        Ok(()) => Json(
            json!({ "enabled": st.hub.vault_enabled(), "secrets": st.hub.visible_vault_list() }),
        )
        .into_response(),
        Err(e) => bad(StatusCode::BAD_REQUEST, e),
    }
}

#[derive(Deserialize)]
struct EnabledBody {
    enabled: bool,
}

async fn api_vault_enabled(State(st): State<DcState>, Json(b): Json<EnabledBody>) -> Json<Value> {
    st.hub.set_vault_enabled(b.enabled);
    Json(json!({ "enabled": st.hub.vault_enabled(), "secrets": st.hub.visible_vault_list() }))
}

async fn api_vault_delete(State(st): State<DcState>, Path(name): Path<String>) -> Response {
    if is_telegram_secret_name(name.trim()) {
        tracing::info!("vault_telegram_secret_refused");
        return bad(StatusCode::FORBIDDEN, TELEGRAM_SECRET_REFUSED);
    }
    match st.hub.vault_delete(&name) {
        Ok(_) => Json(
            json!({ "enabled": st.hub.vault_enabled(), "secrets": st.hub.visible_vault_list() }),
        )
        .into_response(),
        Err(e) => bad(StatusCode::INTERNAL_SERVER_ERROR, e),
    }
}

async fn api_sources(State(st): State<DcState>) -> Json<Value> {
    Json(st.hub.password_sources().await)
}

async fn api_source_enabled(
    State(st): State<DcState>,
    Path(id): Path<String>,
    Json(b): Json<EnabledBody>,
) -> Response {
    if let Err(e) = st.hub.set_source_enabled(&id, b.enabled).await {
        return bad(StatusCode::NOT_FOUND, e);
    }
    if !b.enabled {
        st.hub.revoke_grants(Some(KIND_PASSWORDS));
    }
    Json(st.hub.password_sources().await).into_response()
}

async fn api_source_test(State(st): State<DcState>, Path(id): Path<String>) -> Response {
    match st.hub.test_source(&id).await {
        Ok(p) => Json(json!({
            "status": p.status,
            "status_label": ps::status_label(&p.status),
            "items": p.items,
            "vaults": p.vaults,
            "message": p.message,
        }))
        .into_response(),
        Err(e) => bad(StatusCode::NOT_FOUND, e),
    }
}

#[derive(Deserialize)]
struct InstallBody {
    #[serde(default)]
    confirmed: bool,
}

/// Installs the 1Password CLI with Homebrew. The app sends `confirmed: true` only after the
/// user confirmed the command in a dialog.
async fn api_install_op(State(st): State<DcState>, Json(b): Json<InstallBody>) -> Response {
    if !b.confirmed {
        return bad(
            StatusCode::BAD_REQUEST,
            "Confirm the install in the app first.",
        );
    }
    match st.hub.install_op_cli() {
        Ok(()) => Json(st.hub.password_sources().await).into_response(),
        Err(e) => bad(StatusCode::CONFLICT, e),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn hub() -> Arc<Hub> {
        Arc::new(Hub::new(
            None,
            Box::new(MemoryVault::default()),
            Timeouts {
                pickup: Duration::from_millis(300),
                answer: Duration::from_secs(2),
                approval: Duration::from_secs(2),
            },
        ))
    }

    fn conn(kind: &str, precise: bool) -> ConnectorState {
        ConnectorState {
            kind: kind.into(),
            enabled: true,
            status: "connected".into(),
            scope: None,
            precise,
        }
    }

    fn device(id: &str, platform: &str, connectors: Vec<ConnectorState>) -> DeviceRecord {
        DeviceRecord {
            device_id: id.into(),
            name: if platform == "ios" {
                "iPhone".into()
            } else {
                "Mac".into()
            },
            platform: platform.into(),
            connectors,
            last_seen_ms: 0,
        }
    }

    fn thread() -> ThreadCtx {
        ThreadCtx {
            id: Some("thr_1".into()),
            title: Some("Plan my week".into()),
        }
    }

    /// A fake device: answers every request it polls with `answer(req)`.
    fn spawn_device(
        hub: Arc<Hub>,
        id: &'static str,
        answer: impl Fn(&DeviceRequest) -> DeviceAnswer + Send + Sync + 'static,
    ) -> tokio::task::JoinHandle<Vec<DeviceRequest>> {
        tokio::spawn(async move {
            let mut seen = Vec::new();
            for _ in 0..20 {
                let reqs = hub
                    .poll(id, Duration::from_millis(100))
                    .await
                    .unwrap_or_default();
                for r in reqs {
                    let a = answer(&r);
                    hub.respond(&r.id, Some(id), a);
                    seen.push(r);
                }
            }
            seen
        })
    }

    async fn rpc(hub: &Hub, body: Value) -> Value {
        handle_rpc(hub, &thread(), &body).await.unwrap()
    }

    #[tokio::test]
    async fn tools_list_only_shows_enabled_connectors() {
        let h = hub();
        assert!(!h.any_enabled());
        let v = rpc(&h, json!({"jsonrpc":"2.0","id":1,"method":"tools/list"})).await;
        let names: Vec<&str> = v["result"]["tools"]
            .as_array()
            .unwrap()
            .iter()
            .map(|t| t["name"].as_str().unwrap())
            .collect();
        assert_eq!(names, vec!["device_connectors_status"]);

        let mut off = conn(KIND_CONTACTS, false);
        off.enabled = false;
        h.register(device(
            "mac1",
            "macos",
            vec![conn(KIND_CALENDAR, false), off],
        ));
        assert!(h.any_enabled());
        let v = rpc(&h, json!({"jsonrpc":"2.0","id":2,"method":"tools/list"})).await;
        let names: Vec<&str> = v["result"]["tools"]
            .as_array()
            .unwrap()
            .iter()
            .map(|t| t["name"].as_str().unwrap())
            .collect();
        assert_eq!(names, vec!["calendar_events", "device_connectors_status"]);
        assert!(
            handle_rpc(
                &h,
                &thread(),
                &json!({"jsonrpc":"2.0","method":"notifications/initialized"})
            )
            .await
            .is_none()
        );
    }

    #[tokio::test]
    async fn calendar_call_round_trips_through_the_device_and_logs_counts_only() {
        let h = hub();
        h.register(device("mac1", "macos", vec![conn(KIND_CALENDAR, false)]));
        let dev = spawn_device(Arc::clone(&h), "mac1", |r| {
            assert_eq!(r.tool, "calendar_events");
            assert!(!r.approval);
            DeviceAnswer {
                result: Some(
                    json!({"count": 2, "events": [{"title": "Test standup"}, {"title": "Test review"}]}),
                ),
                ..Default::default()
            }
        });
        let v = rpc(&h, json!({"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"calendar_events","arguments":{"days":3}}})).await;
        assert_eq!(v["result"]["isError"], false);
        assert!(
            v["result"]["content"][0]["text"]
                .as_str()
                .unwrap()
                .contains("Test standup")
        );
        let log = h.log_entries(Some(KIND_CALENDAR), 10);
        assert_eq!(log.len(), 1);
        assert_eq!(log[0].summary, "Read 2 events");
        assert_eq!(log[0].thread_title.as_deref(), Some("Plan my week"));
        assert!(!serde_json::to_string(&log).unwrap().contains("standup"));
        let seen = dev.await.unwrap();
        assert_eq!(seen[0].args["days"], 3);
    }

    #[tokio::test]
    async fn offline_iphone_gives_a_clear_error() {
        let h = hub();
        h.register(device("ph1", "ios", vec![conn(KIND_REMINDERS, false)]));
        // Registered but never polls: picked up by no one.
        let v = rpc(&h, json!({"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"reminders_list","arguments":{}}})).await;
        assert_eq!(v["result"]["isError"], true);
        assert!(
            v["result"]["content"][0]["text"]
                .as_str()
                .unwrap()
                .starts_with("iPhone not reachable")
        );
        assert_eq!(h.log_entries(None, 10)[0].outcome, "unreachable");
    }

    #[tokio::test]
    async fn contacts_need_approval_and_always_for_thread_is_remembered() {
        let h = hub();
        h.register(device("mac1", "macos", vec![conn(KIND_CONTACTS, false)]));
        let dev = spawn_device(Arc::clone(&h), "mac1", |r| {
            if r.approval {
                DeviceAnswer {
                    decision: Some("always_thread".into()),
                    result: Some(json!({"count": 1, "contacts": [{"name": "Test Person"}]})),
                    ..Default::default()
                }
            } else {
                DeviceAnswer {
                    result: Some(json!({"count": 0, "contacts": []})),
                    ..Default::default()
                }
            }
        });
        let call = json!({"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"contacts_search","arguments":{"query":"test"}}});
        let v = rpc(&h, call.clone()).await;
        assert_eq!(v["result"]["isError"], false);
        let v = rpc(&h, call).await;
        assert_eq!(v["result"]["isError"], false);
        let seen = dev.await.unwrap();
        assert!(seen[0].approval);
        assert_eq!(seen[0].choices, vec!["allow_once", "always_thread", "deny"]);
        assert!(
            !seen[1].approval,
            "second call is covered by Always for this thread"
        );
        assert_eq!(h.revoke_grants(Some(KIND_CONTACTS)), 1);
    }

    #[tokio::test]
    async fn denied_and_precise_location() {
        let h = hub();
        h.register(device("ph1", "ios", vec![conn(KIND_LOCATION, true)]));
        let dev = spawn_device(Arc::clone(&h), "ph1", |r| {
            assert!(r.approval, "precise location asks");
            DeviceAnswer {
                decision: Some("deny".into()),
                ..Default::default()
            }
        });
        let v = rpc(&h, json!({"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"location_current","arguments":{}}})).await;
        assert_eq!(v["result"]["isError"], true);
        assert_eq!(h.log_entries(None, 1)[0].outcome, "denied");
        dev.abort();
    }

    #[tokio::test]
    async fn vault_secret_is_never_in_the_result() {
        let h = hub();
        assert!(h.vault_put("bad name", "x", "").is_err());
        h.vault_put("TEST_API_KEY", "sk-test-not-real-123", "Test key")
            .unwrap();
        h.register(device("mac1", "macos", vec![]));
        let v = rpc(&h, json!({"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"secret_list","arguments":{}}})).await;
        let text = v["result"]["content"][0]["text"]
            .as_str()
            .unwrap()
            .to_string();
        assert!(text.contains("TEST_API_KEY") && !text.contains("sk-test"));

        let dev = spawn_device(Arc::clone(&h), "mac1", |r| {
            assert_eq!(r.tool, "secret_get");
            assert_eq!(r.choices, vec!["allow_once", "deny"]);
            DeviceAnswer {
                decision: Some("allow_once".into()),
                ..Default::default()
            }
        });
        let v = rpc(&h, json!({"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"secret_get","arguments":{"name":"TEST_API_KEY"}}})).await;
        let text = v["result"]["content"][0]["text"]
            .as_str()
            .unwrap()
            .to_string();
        assert_eq!(v["result"]["isError"], false, "{text}");
        assert!(!text.contains("sk-test"));
        let out: Value = serde_json::from_str(&text).unwrap();
        let file = out["file"].as_str().unwrap();
        assert_eq!(
            std::fs::read_to_string(file).unwrap(),
            "sk-test-not-real-123"
        );
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                std::fs::metadata(file).unwrap().permissions().mode() & 0o777,
                0o600
            );
        }
        let _ = std::fs::remove_file(file);
        // Every use asks again.
        let v = rpc(&h, json!({"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"secret_get","arguments":{"name":"TEST_API_KEY","delivery":"secretRef"}}})).await;
        let text = v["result"]["content"][0]["text"]
            .as_str()
            .unwrap()
            .to_string();
        assert!(text.contains("secretref_") && !text.contains("sk-test"));
        let seen = dev.await.unwrap();
        assert_eq!(seen.len(), 2);
        assert!(h.vault_list()[0].last_used_ms.is_some());
        assert!(
            !serde_json::to_string(&h.log_entries(None, 50))
                .unwrap()
                .contains("sk-test")
        );
    }

    /// The vault routes on `hub`, with a throwaway runtime (the handlers only use the hub).
    fn vault_app(hub: &Arc<Hub>, dir: &std::path::Path) -> Router {
        use fondation_auth::{AssetStore, HostIdentity};
        let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
        let rt = FondationRuntime::new(
            id,
            store,
            assets,
            Arc::new(fondation_providers::ProviderRegistry::default()),
            0,
        );
        Router::new()
            .route(
                "/api/device-connectors/vault",
                get(api_vault_list).post(api_vault_put),
            )
            .route(
                "/api/device-connectors/vault/{name}",
                delete(api_vault_delete),
            )
            .with_state(DcState {
                hub: Arc::clone(hub),
                rt,
            })
    }

    async fn send(app: Router, method: &str, uri: &str, body: Value) -> (StatusCode, String) {
        use tower::ServiceExt;
        let req = axum::http::Request::builder()
            .method(method)
            .uri(uri)
            .header("Content-Type", "application/json")
            .body(axum::body::Body::from(body.to_string()))
            .unwrap();
        let resp = app.oneshot(req).await.unwrap();
        let status = resp.status();
        let bytes = axum::body::to_bytes(resp.into_body(), 1 << 20)
            .await
            .unwrap();
        (status, String::from_utf8(bytes.to_vec()).unwrap())
    }

    /// A bot's Telegram token is the channel hub's: the vault route never stores one, in any
    /// case, and never quotes the name back. Other names still go through.
    #[tokio::test]
    async fn vault_put_route_refuses_a_telegram_token() {
        let dir = tempfile::tempdir().unwrap();
        let h = hub();
        let app = vault_app(&h, dir.path());
        for name in [
            "TELEGRAM_BOT_AB12",
            "telegram_bot_ab12",
            " Telegram_Bot_Ab12 ",
        ] {
            let body = json!({ "name": name, "value": "123:not-a-real-token" });
            let (status, text) =
                send(app.clone(), "POST", "/api/device-connectors/vault", body).await;
            assert_eq!(status, StatusCode::FORBIDDEN, "{name}");
            assert_eq!(
                text,
                json!({ "error": TELEGRAM_SECRET_REFUSED }).to_string()
            );
            assert!(!text.to_ascii_lowercase().contains("telegram_bot"));
        }
        assert!(h.vault_list().is_empty());
        let body = json!({ "name": "TEST_API_KEY", "value": "sk-test-not-real" });
        let (status, _) = send(app, "POST", "/api/device-connectors/vault", body).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(h.vault_list().len(), 1);
    }

    /// The apps' vault list never shows a bot's Telegram token (stored by the channel hub
    /// through `vault_put`): it is managed in the bot's Channels section. Other entries stay,
    /// and every vault route answers the same shorter list.
    #[tokio::test]
    async fn vault_list_route_hides_the_telegram_tokens() {
        let dir = tempfile::tempdir().unwrap();
        let h = hub();
        h.vault_put(
            "TELEGRAM_BOT_AB12",
            "123:not-a-real-token",
            "Telegram token of bot Ops",
        )
        .unwrap();
        h.vault_put("TEST_API_KEY", "sk-test-not-real", "Test key")
            .unwrap();
        let app = vault_app(&h, dir.path());
        let names = |text: &str| -> Vec<String> {
            let v: Value = serde_json::from_str(text).unwrap();
            v["secrets"]
                .as_array()
                .unwrap()
                .iter()
                .map(|e| e["name"].as_str().unwrap().to_string())
                .collect()
        };
        let (status, text) = send(
            app.clone(),
            "GET",
            "/api/device-connectors/vault",
            json!({}),
        )
        .await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(names(&text), vec!["TEST_API_KEY"]);
        assert!(!text.to_ascii_lowercase().contains("telegram"));
        let body = json!({ "name": "OTHER_KEY", "value": "x-not-real" });
        let (status, text) = send(app.clone(), "POST", "/api/device-connectors/vault", body).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(names(&text), vec!["OTHER_KEY", "TEST_API_KEY"]);
        let (status, text) = send(
            app,
            "DELETE",
            "/api/device-connectors/vault/OTHER_KEY",
            json!({}),
        )
        .await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(names(&text), vec!["TEST_API_KEY"]);
        // Still in the vault for the channel hub.
        assert_eq!(h.vault_list().len(), 2);
        assert!(h.vault_secret("TELEGRAM_BOT_AB12").unwrap().is_some());
        assert_eq!(h.overview()["vault"]["items"], 1);
    }

    /// Only the names the channel hub makes are its own: a user secret with a free name such
    /// as `TELEGRAM_BOT_TOKEN` is listed, written and deleted through the vault routes and seen
    /// by the agents, while a real hub name next to it stays hidden and refused.
    #[tokio::test]
    async fn a_free_telegram_name_stays_the_users() {
        let dir = tempfile::tempdir().unwrap();
        let h = hub();
        let hub_name = fondation_bots::channels::config::telegram_secret_name("bot_ab12");
        h.vault_put(&hub_name, "123:not-a-real-token", "Telegram token")
            .unwrap();
        let app = vault_app(&h, dir.path());
        let names = |text: &str| -> Vec<String> {
            let v: Value = serde_json::from_str(text).unwrap();
            v["secrets"]
                .as_array()
                .unwrap()
                .iter()
                .map(|e| e["name"].as_str().unwrap().to_string())
                .collect()
        };
        let body = json!({ "name": "TELEGRAM_BOT_TOKEN", "value": "user-token-not-real" });
        let (status, text) = send(app.clone(), "POST", "/api/device-connectors/vault", body).await;
        assert_eq!(status, StatusCode::OK, "{text}");
        assert_eq!(names(&text), vec!["TELEGRAM_BOT_TOKEN"]);
        let (_, text) = send(
            app.clone(),
            "GET",
            "/api/device-connectors/vault",
            json!({}),
        )
        .await;
        assert_eq!(names(&text), vec!["TELEGRAM_BOT_TOKEN"]);

        let v = rpc(&h, json!({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"secret_list","arguments":{}}})).await;
        let text = v["result"]["content"][0]["text"].as_str().unwrap();
        let out: Value = serde_json::from_str(text).unwrap();
        assert_eq!(out["count"], 1);
        assert_eq!(out["secrets"][0]["name"], "TELEGRAM_BOT_TOKEN");
        let v = rpc(&h, json!({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"secret_get","arguments":{"name":hub_name}}})).await;
        assert_eq!(v["result"]["isError"], true);

        let uri = format!("/api/device-connectors/vault/{hub_name}");
        let (status, _) = send(app.clone(), "DELETE", &uri, json!({})).await;
        assert_eq!(status, StatusCode::FORBIDDEN);
        let (status, text) = send(
            app,
            "DELETE",
            "/api/device-connectors/vault/TELEGRAM_BOT_TOKEN",
            json!({}),
        )
        .await;
        assert_eq!(status, StatusCode::OK);
        assert!(names(&text).is_empty());
        assert_eq!(h.vault_list().len(), 1, "the hub's token stays");
    }

    /// The vault route cannot delete a bot's Telegram token either: the entry and its value
    /// stay for the channel hub.
    #[tokio::test]
    async fn vault_delete_route_refuses_a_telegram_token() {
        let dir = tempfile::tempdir().unwrap();
        let h = hub();
        h.vault_put(
            "TELEGRAM_BOT_AB12",
            "123:not-a-real-token",
            "Telegram token",
        )
        .unwrap();
        let app = vault_app(&h, dir.path());
        for name in ["TELEGRAM_BOT_AB12", "telegram_bot_ab12"] {
            let uri = format!("/api/device-connectors/vault/{name}");
            let (status, text) = send(app.clone(), "DELETE", &uri, json!({})).await;
            assert_eq!(status, StatusCode::FORBIDDEN, "{name}");
            assert_eq!(
                text,
                json!({ "error": TELEGRAM_SECRET_REFUSED }).to_string()
            );
        }
        assert_eq!(
            h.vault_secret("TELEGRAM_BOT_AB12").unwrap().as_deref(),
            Some("123:not-a-real-token")
        );
        h.vault_put("TEST_API_KEY", "sk-test-not-real", "").unwrap();
        let (status, _) = send(
            app,
            "DELETE",
            "/api/device-connectors/vault/TEST_API_KEY",
            json!({}),
        )
        .await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(h.vault_list().len(), 1);
    }

    /// `secret_list` never shows a bot's Telegram token, and a vault holding only such tokens
    /// offers no vault tool at all.
    #[tokio::test]
    async fn secret_list_hides_the_telegram_tokens() {
        let h = hub();
        h.vault_put(
            "TELEGRAM_BOT_AB12",
            "123:not-a-real-token",
            "Telegram token",
        )
        .unwrap();
        assert!(!h.mcp_tools().iter().any(|t| t["name"] == "secret_list"));
        h.vault_put("TEST_API_KEY", "sk-test-not-real-123", "Test key")
            .unwrap();
        let v = rpc(&h, json!({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"secret_list","arguments":{}}})).await;
        assert_eq!(v["result"]["isError"], false);
        let text = v["result"]["content"][0]["text"].as_str().unwrap();
        let out: Value = serde_json::from_str(text).unwrap();
        assert_eq!(out["count"], 1);
        assert_eq!(out["secrets"][0]["name"], "TEST_API_KEY");
        assert!(!text.to_ascii_lowercase().contains("telegram"));
        assert_eq!(h.status()["vault"]["items"], 1);
    }

    /// `secret_get` answers a bot's Telegram token like an unknown name, with fixed text, and
    /// never asks the user nor reads the value.
    #[tokio::test]
    async fn secret_get_refuses_a_telegram_token() {
        let h = hub();
        h.vault_put(
            "TELEGRAM_BOT_AB12",
            "123:not-a-real-token",
            "Telegram token",
        )
        .unwrap();
        h.vault_put("TEST_API_KEY", "sk-test-not-real-123", "")
            .unwrap();
        h.register(device("mac1", "macos", vec![]));
        let dev = spawn_device(Arc::clone(&h), "mac1", |_| DeviceAnswer {
            decision: Some("allow_once".into()),
            ..Default::default()
        });
        let mut texts = Vec::new();
        for name in ["TELEGRAM_BOT_AB12", "telegram_bot_ab12", "NOT_THERE"] {
            let v = rpc(&h, json!({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"secret_get","arguments":{"name":name}}})).await;
            assert_eq!(v["result"]["isError"], true, "{name}");
            let text = v["result"]["content"][0]["text"]
                .as_str()
                .unwrap()
                .to_string();
            assert!(!text.contains("not-a-real-token") && !text.contains(name));
            texts.push(text);
        }
        assert!(texts.iter().all(|t| t == UNKNOWN_SECRET_TEXT), "{texts:?}");
        assert!(dev.await.unwrap().is_empty(), "no approval asked");
        assert!(h.vault_list().iter().all(|e| e.last_used_ms.is_none()));
    }

    /// 1Password through a fake `op`: names only in the list, value only after approval and
    /// only in an owner-only file, never in the tool result or the log.
    #[cfg(unix)]
    #[tokio::test]
    async fn onepassword_tools_with_fake_op() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let op = dir.path().join("op");
        std::fs::write(
            &op,
            r#"#!/bin/sh
case "$1 $2" in
  "account list") echo '[{"url":"my.1password.com"}]' ;;
  "item list") echo '[{"id":"i1","title":"Fake Item","category":"LOGIN","vault":{"id":"v1","name":"Test"}}]' ;;
  "item get") echo '{"id":"i1","title":"Fake Item","vault":{"id":"v1","name":"Test"},"fields":[{"id":"password","label":"password","purpose":"PASSWORD"}]}' ;;
  "read --no-newline") [ "$3" = "op://v1/i1/password" ] && printf 'fake-op-value-42' || exit 1 ;;
  *) exit 1 ;;
esac
"#,
        )
        .unwrap();
        std::fs::set_permissions(&op, std::fs::Permissions::from_mode(0o755)).unwrap();
        // SAFETY: only this test reads FONDATION_OP_PATH.
        unsafe { std::env::set_var("FONDATION_OP_PATH", &op) };
        let h = hub();
        assert!(
            !h.mcp_tools()
                .iter()
                .any(|t| t["name"] == "onepassword_list")
        );
        h.sources.lock().onepassword.enabled = true;
        assert!(h.any_enabled());
        assert!(h.mcp_tools().iter().any(|t| t["name"] == "onepassword_get"));
        let v = rpc(&h, json!({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"onepassword_list","arguments":{}}})).await;
        let text = v["result"]["content"][0]["text"]
            .as_str()
            .unwrap()
            .to_string();
        let out: Value = serde_json::from_str(&text).unwrap();
        assert_eq!(out["count"], 1);
        assert_eq!(out["items"][0]["name"], "Fake Item");

        h.register(device("mac1", "macos", vec![]));
        let dev = spawn_device(Arc::clone(&h), "mac1", |r| {
            assert_eq!(r.tool, "onepassword_get");
            assert_eq!(r.choices, vec!["allow_once", "deny"]);
            let deny = r.args["delivery"] == "secretRef";
            DeviceAnswer {
                decision: Some(if deny { "deny" } else { "allow_once" }.into()),
                ..Default::default()
            }
        });
        let v = rpc(&h, json!({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"onepassword_get","arguments":{"item":"Fake Item"}}})).await;
        let text = v["result"]["content"][0]["text"]
            .as_str()
            .unwrap()
            .to_string();
        assert_eq!(v["result"]["isError"], false, "{text}");
        assert!(!text.contains("fake-op-value"));
        let out: Value = serde_json::from_str(&text).unwrap();
        let file = out["file"].as_str().unwrap();
        assert!(file.ends_with("OP_FAKE_ITEM_PASSWORD"));
        assert_eq!(std::fs::read_to_string(file).unwrap(), "fake-op-value-42");
        let _ = std::fs::remove_file(file);
        let v = rpc(&h, json!({"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"onepassword_get","arguments":{"item":"Fake Item","delivery":"secretRef"}}})).await;
        assert_eq!(v["result"]["isError"], true);
        assert_eq!(dev.await.unwrap().len(), 2);
        let log = serde_json::to_string(&h.log_entries(Some(KIND_PASSWORDS), 50)).unwrap();
        assert!(!log.contains("fake-op-value") && log.contains("Denied"));
        let src = h.password_sources().await;
        assert_eq!(src["sources"][2]["status"], "connected");
        unsafe { std::env::remove_var("FONDATION_OP_PATH") };
    }

    #[test]
    fn env_names() {
        assert_eq!(
            env_name("OP_GitHub (work)_API token"),
            "OP_GITHUB_WORK_API_TOKEN"
        );
        assert_eq!(env_name("__"), "OP_SECRET");
    }

    #[test]
    fn secret_names() {
        assert!(valid_secret_name("GITHUB_TOKEN"));
        assert!(valid_secret_name("_x1"));
        assert!(!valid_secret_name("1abc"));
        assert!(!valid_secret_name("a-b"));
        assert!(!valid_secret_name(""));
    }
}
