//! Local managed policy (`managedPolicy`, packages/contracts/src/managedPolicy.ts and
//! packages/shared/src/managedPolicyFile.ts).
//!
//! An administrator deploys either a JSON file or a configuration profile:
//! - `/Library/Application Support/Fondation/policy.json`;
//! - a profile of domain `com.ultra.fondation.policy`, which macOS writes to
//!   `/Library/Managed Preferences/com.ultra.fondation.policy.plist`. The profile holds either the
//!   document's keys or a `Policy` string with the whole document as JSON. It wins over the file.
//!
//! The document is `ManagedPolicyDocument` (`schemaVersion` 1, `organization`, `supportUrl`,
//! `settings`, `limits`), decoded with unknown keys refused: a key this build does not know might be a
//! restriction it cannot enforce. A policy that cannot be read or decoded fails closed: reads still
//! work, every write is refused with the reason, until an administrator fixes it.
//!
//! Without a policy file nothing changes.
//!
//! Test settings: `FONDATION_POLICY_PATH` (JSON) and `FONDATION_POLICY_PLIST` (profile) replace the
//! system paths, so tests never write to `/Library`. `FONDATION_MANAGED_POLICY` is the older name.

use std::collections::BTreeMap;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::SystemTime;

use axum::body::Body;
use axum::extract::{ConnectInfo, Request};
use axum::http::{Method, StatusCode};
use axum::middleware::Next;
use axum::response::{IntoResponse, Response};
use axum::routing::get;
use axum::{Json, Router};
use fondation_protocol::RuntimeMode;
use parking_lot::Mutex;
use serde::Deserialize;
use serde_json::{Map, Value, json};

pub const POLICY_JSON_PATH: &str = "/Library/Application Support/Fondation/policy.json";
pub const LEGACY_POLICY_JSON_PATH: &str =
    "/Library/Application Support/Fondation/managed-policy.json";
pub const PROFILE_PLIST_PATH: &str =
    "/Library/Managed Preferences/com.ultra.fondation.policy.plist";
const PLUTIL: &str = "/usr/bin/plutil";
pub const PRODUCT: &str = "Fondation";

// ── Document ──

#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ManagedSetting {
    pub value: Value,
    pub locked: bool,
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct EnvVar {
    pub name: String,
    pub value: String,
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct ManagedProviderInstance {
    pub locked: bool,
    #[serde(default)]
    pub environment: Option<Vec<EnvVar>>,
    #[serde(default)]
    pub binary_path: Option<String>,
    #[serde(default)]
    pub launch_args: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct ProviderLimits {
    #[serde(default)]
    pub allowed_drivers: Option<Vec<String>>,
    #[serde(default)]
    pub instances: Option<BTreeMap<String, ManagedProviderInstance>>,
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct UpdatesPolicy {
    pub mode: String,
    #[serde(default)]
    pub feed_url: Option<String>,
    #[serde(default)]
    pub allow_nightly: Option<bool>,
}

#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct Limits {
    #[serde(default)]
    pub max_runtime_mode: Option<String>,
    #[serde(default)]
    pub clients: Option<Vec<String>>,
    #[serde(default)]
    pub connect: Option<bool>,
    #[serde(default)]
    pub webhook_tasks: Option<bool>,
    #[serde(default)]
    pub telemetry: Option<bool>,
    #[serde(default)]
    pub browser_cookie_import: Option<bool>,
    #[serde(default)]
    pub preview_tunnel: Option<bool>,
    #[serde(default)]
    pub worktree_layout_commands: Option<bool>,
    #[serde(default)]
    pub linked_environments: Option<bool>,
    #[serde(default)]
    pub providers: Option<ProviderLimits>,
    #[serde(default)]
    pub updates: Option<UpdatesPolicy>,
    #[serde(default)]
    pub extensions: Option<ExtensionsLimits>,
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct PolicyDocument {
    /// Requires 1. Fondation accepts its absence (files written before the field existed).
    #[serde(default)]
    pub schema_version: Option<u32>,
    pub organization: String,
    #[serde(default)]
    pub support_url: Option<String>,
    #[serde(default)]
    pub settings: Option<BTreeMap<String, ManagedSetting>>,
    #[serde(default)]
    pub limits: Option<Limits>,
    /// Fondation extension kept from earlier files: setting names users cannot change.
    #[serde(default)]
    pub locked_settings: Option<Vec<String>>,
}

/// `RuntimeMode` literal (`approval-required` is Fondation's Supervised).
pub fn parse_runtime_mode(raw: &str) -> Option<RuntimeMode> {
    match raw.trim() {
        "approval-required" | "supervised" => Some(RuntimeMode::Supervised),
        "auto-accept-edits" => Some(RuntimeMode::AutoAcceptEdits),
        "auto" => Some(RuntimeMode::Auto),
        "full-access" => Some(RuntimeMode::FullAccess),
        _ => None,
    }
}

pub fn runtime_mode_literal(m: RuntimeMode) -> &'static str {
    match m {
        RuntimeMode::Supervised => "approval-required",
        RuntimeMode::AutoAcceptEdits => "auto-accept-edits",
        RuntimeMode::Auto => "auto",
        RuntimeMode::FullAccess => "full-access",
    }
}

/// `RUNTIME_MODE_LABELS`.
pub fn runtime_mode_label(m: RuntimeMode) -> &'static str {
    match m {
        RuntimeMode::Supervised => "Supervised",
        RuntimeMode::AutoAcceptEdits => "Auto-accept edits",
        RuntimeMode::Auto => "Auto",
        RuntimeMode::FullAccess => "Full access",
    }
}

const CLIENTS: [&str; 3] = ["desktop", "local-browser", "remote"];

/// A decoded, validated policy.
#[derive(Debug, Clone, PartialEq)]
pub struct Policy {
    pub organization: String,
    pub support_url: Option<String>,
    pub settings: BTreeMap<String, ManagedSetting>,
    pub legacy_locked: Vec<String>,
    pub limits: Limits,
    pub max_runtime_mode: Option<RuntimeMode>,
    pub source: &'static str,
    pub path: PathBuf,
}

/// Decodes and validates a document (JSON text or a value a profile already parsed).
pub fn parse_document(raw: Value, source: &'static str, path: &Path) -> Result<Policy, String> {
    let detail = |e: serde_json::Error| {
        format!("it is not valid JSON or does not match the policy schema ({e})")
    };
    let doc: PolicyDocument = serde_json::from_value(raw).map_err(detail)?;
    if let Some(v) = doc.schema_version
        && v != 1
    {
        return Err(format!("schemaVersion {v} is not supported (expected 1)"));
    }
    let organization = doc.organization.trim().to_string();
    if organization.is_empty() {
        return Err("organization is empty".into());
    }
    let limits = doc.limits.unwrap_or_default();
    let max_runtime_mode = match limits.max_runtime_mode.as_deref() {
        None => None,
        Some(raw) => Some(
            parse_runtime_mode(raw)
                .ok_or_else(|| format!("limits.maxRuntimeMode \"{raw}\" is not a runtime mode"))?,
        ),
    };
    if let Some(c) = &limits.clients {
        if c.is_empty() {
            return Err("limits.clients is empty".into());
        }
        if let Some(bad) = c.iter().find(|x| !CLIENTS.contains(&x.as_str())) {
            return Err(format!("limits.clients has an unknown client \"{bad}\""));
        }
    }
    if let Some(p) = &limits.providers {
        if p.allowed_drivers.as_ref().is_some_and(|d| d.is_empty()) {
            return Err("limits.providers.allowedDrivers is empty".into());
        }
        for (driver, inst) in p.instances.iter().flatten() {
            if inst
                .binary_path
                .as_ref()
                .is_some_and(|b| b.trim().is_empty())
            {
                return Err(format!(
                    "limits.providers.instances.{driver}.binaryPath is empty"
                ));
            }
            if inst
                .launch_args
                .as_ref()
                .is_some_and(|b| b.trim().is_empty())
            {
                return Err(format!(
                    "limits.providers.instances.{driver}.launchArgs is empty"
                ));
            }
        }
    }
    if let Some(u) = &limits.updates {
        if u.mode != "auto" && u.mode != "off" {
            return Err(format!(
                "limits.updates.mode \"{}\" is not auto or off",
                u.mode
            ));
        }
        if let Some(f) = &u.feed_url {
            let f = f.trim();
            if !f.to_ascii_lowercase().starts_with("https://") || f.len() <= "https://".len() {
                return Err("limits.updates.feedUrl is not an https URL".into());
            }
        }
    }
    Ok(Policy {
        organization,
        support_url: doc
            .support_url
            .map(|u| u.trim().to_string())
            .filter(|u| !u.is_empty()),
        settings: doc.settings.unwrap_or_default(),
        legacy_locked: doc.locked_settings.unwrap_or_default(),
        limits,
        max_runtime_mode,
        source,
        path: path.to_path_buf(),
    })
}

/// State of the policy on this machine.
#[derive(Debug, Clone, PartialEq)]
pub enum PolicyState {
    None,
    Active(Arc<Policy>),
    /// A policy exists but cannot be used: fail closed.
    Invalid {
        path: PathBuf,
        reason: String,
    },
}

impl PolicyState {
    pub fn policy(&self) -> Option<&Policy> {
        match self {
            PolicyState::Active(p) => Some(p),
            _ => None,
        }
    }

    pub fn invalid_message(&self) -> Option<String> {
        match self {
            PolicyState::Invalid { path, reason } => Some(format!(
                "{PRODUCT} cannot use the managed policy at {}: {reason}. Changes are refused until an administrator fixes this.",
                path.display()
            )),
            _ => None,
        }
    }
}

// ── Sources ──

#[derive(Debug, Clone, PartialEq)]
struct Sources {
    plist: Option<PathBuf>,
    json: Vec<PathBuf>,
}

fn sources() -> Sources {
    let env = |k: &str| {
        std::env::var(k)
            .ok()
            .filter(|v| !v.trim().is_empty())
            .map(PathBuf::from)
    };
    let json_env = env("FONDATION_POLICY_PATH").or_else(|| env("FONDATION_MANAGED_POLICY"));
    let plist_env = env("FONDATION_POLICY_PLIST");
    if json_env.is_some() || plist_env.is_some() {
        return Sources {
            plist: plist_env,
            json: json_env.into_iter().collect(),
        };
    }
    Sources {
        plist: cfg!(target_os = "macos").then(|| PathBuf::from(PROFILE_PLIST_PATH)),
        json: vec![
            PathBuf::from(POLICY_JSON_PATH),
            PathBuf::from(LEGACY_POLICY_JSON_PATH),
        ],
    }
}

type Stamp = Option<(SystemTime, u64)>;

fn stamp(p: &Path) -> Stamp {
    let m = std::fs::metadata(p).ok()?;
    Some((m.modified().unwrap_or(SystemTime::UNIX_EPOCH), m.len()))
}

/// Reads a configuration profile through `plutil` (absolute path: an earlier PATH entry could
/// otherwise answer that there is no policy).
fn read_profile(path: &Path) -> Result<Value, String> {
    let out = std::process::Command::new(PLUTIL)
        .args(["-convert", "json", "-o", "-"])
        .arg(path)
        .output()
        .map_err(|_| "the profile cannot be read".to_string())?;
    if !out.status.success() {
        return Err("the profile cannot be read".into());
    }
    profile_document(
        serde_json::from_slice(&out.stdout)
            .map_err(|_| "the profile is not a dictionary".to_string())?,
    )
}

/// A profile holds the document's keys (plus `Payload*` keys some MDMs leave), or `Policy` as JSON.
pub fn profile_document(v: Value) -> Result<Value, String> {
    let Value::Object(mut map) = v else {
        return Err("the profile is not a dictionary".into());
    };
    map.retain(|k, _| !k.starts_with("Payload"));
    if let Some(Value::String(raw)) = map.get("Policy") {
        if map.len() != 1 {
            return Err("the profile mixes Policy with other keys".into());
        }
        return serde_json::from_str(raw).map_err(|e| format!("Policy is not valid JSON ({e})"));
    }
    Ok(Value::Object(map))
}

/// Loads the policy from explicit paths (profile first). A missing file means no policy.
fn load_from(src: &Sources) -> PolicyState {
    if let Some(plist) = src.plist.as_deref().filter(|p| p.exists()) {
        return match read_profile(plist).and_then(|v| parse_document(v, "profile", plist)) {
            Ok(p) => PolicyState::Active(Arc::new(p)),
            Err(reason) => PolicyState::Invalid {
                path: plist.to_path_buf(),
                reason,
            },
        };
    }
    if let Some(path) = src.json.iter().find(|p| p.exists()) {
        let parsed = std::fs::read_to_string(path)
            .map_err(|_| "the file cannot be read".to_string())
            .and_then(|raw| {
                serde_json::from_str::<Value>(&raw).map_err(|e| {
                    format!("it is not valid JSON or does not match the policy schema ({e})")
                })
            })
            .and_then(|v| parse_document(v, "file", path));
        return match parsed {
            Ok(p) => PolicyState::Active(Arc::new(p)),
            Err(reason) => PolicyState::Invalid {
                path: path.clone(),
                reason,
            },
        };
    }
    PolicyState::None
}

/// Loads a single JSON file (used by the older `self_update` helpers).
pub fn load_file(path: &Path) -> PolicyState {
    load_from(&Sources {
        plist: None,
        json: vec![path.to_path_buf()],
    })
}

static CACHE: Mutex<Option<(Sources, Vec<Stamp>, PolicyState)>> = Mutex::new(None);

/// The policy now in force. Re-read when a source file changes (mtime and size).
pub fn current() -> PolicyState {
    let src = sources();
    let stamps: Vec<Stamp> = src
        .plist
        .iter()
        .chain(src.json.iter())
        .map(|p| stamp(p))
        .collect();
    let mut cache = CACHE.lock();
    if let Some((s, st, state)) = cache.as_ref()
        && *s == src
        && *st == stamps
    {
        return state.clone();
    }
    let state = load_from(&src);
    match &state {
        PolicyState::Active(p) => {
            tracing::info!(source = p.source, path = %p.path.display(), "managed_policy_loaded")
        }
        PolicyState::Invalid { path, .. } => {
            tracing::error!(path = %path.display(), "managed_policy_invalid")
        }
        PolicyState::None => {}
    }
    *cache = Some((src, stamps, state.clone()));
    state
}

// ── Messages (identical to, product name Fondation) ──

/// `managedPolicyDeniedMessage`.
pub fn denied_message(organization: &str, capability: &str) -> String {
    format!("{organization}'s policy does not allow {capability}.")
}

/// `managedRuntimeModeCeilingMessage`.
pub fn ceiling_message(organization: &str, ceiling: RuntimeMode) -> String {
    format!(
        "{organization} limits threads to {}.",
        runtime_mode_label(ceiling)
    )
}

/// `managedUpdatesMessage`.
pub fn updates_message(organization: &str) -> String {
    format!("{organization} manages {PRODUCT} updates.")
}

/// `disallowedProviderMessage`.
pub fn disallowed_provider_message(organization: &str, label: &str) -> String {
    format!("{organization}'s policy does not allow the {label} provider.")
}

/// `CAPABILITY_LABELS`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Capability {
    RemoteClients,
    Connect,
    WebhookTasks,
    BrowserCookieImport,
    PreviewTunnel,
    WorktreeLayoutCommands,
    LinkedEnvironments,
}

impl Capability {
    pub const ALL: [Capability; 7] = [
        Capability::RemoteClients,
        Capability::Connect,
        Capability::WebhookTasks,
        Capability::BrowserCookieImport,
        Capability::PreviewTunnel,
        Capability::WorktreeLayoutCommands,
        Capability::LinkedEnvironments,
    ];

    pub fn key(self) -> &'static str {
        match self {
            Capability::RemoteClients => "remoteClients",
            Capability::Connect => "connect",
            Capability::WebhookTasks => "webhookTasks",
            Capability::BrowserCookieImport => "browserCookieImport",
            Capability::PreviewTunnel => "previewTunnel",
            Capability::WorktreeLayoutCommands => "worktreeLayoutCommands",
            Capability::LinkedEnvironments => "linkedEnvironments",
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            Capability::RemoteClients => "connecting from other devices",
            Capability::Connect => "Fondation Connect",
            Capability::WebhookTasks => "webhook tasks",
            Capability::BrowserCookieImport => "importing browser cookies",
            Capability::PreviewTunnel => "opening this machine's local servers on other devices",
            Capability::WorktreeLayoutCommands => "project worktree layout commands",
            Capability::LinkedEnvironments => "linked environments",
        }
    }
}

impl Policy {
    fn remote_allowed(&self) -> bool {
        self.limits
            .clients
            .as_ref()
            .is_none_or(|c| c.iter().any(|x| x == "remote"))
    }

    /// `managedCapabilityDenial`. Connect is remote access: off when `clients` leaves out `remote`.
    pub fn capability_denial(&self, cap: Capability) -> Option<String> {
        let l = &self.limits;
        let denied = match cap {
            Capability::RemoteClients => !self.remote_allowed(),
            Capability::Connect => l.connect == Some(false) || !self.remote_allowed(),
            Capability::WebhookTasks => l.webhook_tasks == Some(false),
            Capability::BrowserCookieImport => l.browser_cookie_import == Some(false),
            Capability::PreviewTunnel => l.preview_tunnel == Some(false),
            Capability::WorktreeLayoutCommands => l.worktree_layout_commands == Some(false),
            Capability::LinkedEnvironments => l.linked_environments == Some(false),
        };
        denied.then(|| denied_message(&self.organization, cap.label()))
    }

    /// `managedRuntimeModeDenial`.
    pub fn runtime_mode_denial(&self, mode: RuntimeMode) -> Option<String> {
        let ceiling = self.max_runtime_mode?;
        (mode > ceiling).then(|| ceiling_message(&self.organization, ceiling))
    }

    /// `clampManagedRuntimeMode`: `mode` when allowed, else the ceiling.
    pub fn clamp(&self, mode: RuntimeMode) -> RuntimeMode {
        match self.max_runtime_mode {
            Some(c) if mode > c => c,
            _ => mode,
        }
    }

    /// `isManagedDriverAllowed`.
    pub fn driver_allowed(&self, driver: &str) -> bool {
        self.limits
            .providers
            .as_ref()
            .and_then(|p| p.allowed_drivers.as_ref())
            .is_none_or(|d| d.iter().any(|x| x == driver))
    }

    pub fn driver_denial(&self, driver: &str, label: &str) -> Option<String> {
        (!self.driver_allowed(driver))
            .then(|| disallowed_provider_message(&self.organization, label))
    }

    /// `managedUpdatesDenial`.
    pub fn updates_denial(&self) -> Option<String> {
        self.limits
            .updates
            .as_ref()
            .is_some_and(|u| u.mode == "off")
            .then(|| updates_message(&self.organization))
    }

    /// `managedNightlyDeniedMessage`.
    pub fn nightly_denial(&self) -> Option<String> {
        self.limits
            .updates
            .as_ref()
            .is_some_and(|u| u.allow_nightly == Some(false))
            .then(|| {
                format!(
                    "{} Only stable releases can be installed.",
                    updates_message(&self.organization)
                )
            })
    }

    /// Dot paths users cannot change, plus the Fondation names.
    pub fn locked_settings(&self) -> Vec<String> {
        let mut out: Vec<String> = self
            .settings
            .iter()
            .filter(|(_, s)| s.locked)
            .map(|(k, _)| k.clone())
            .collect();
        for k in &self.legacy_locked {
            if !out.contains(k) {
                out.push(k.clone());
            }
        }
        out
    }

    /// `isManagedSettingPath`, plus a match on the last segment (Fondation KV keys carry the
    /// setting name last: `settings.<name>`, `settings.project.<id>.<name>`).
    pub fn is_locked(&self, path: &str) -> bool {
        let leaf = path.rsplit('.').next().unwrap_or(path);
        self.locked_settings().iter().any(|locked| {
            locked == path
                || locked.starts_with(&format!("{path}."))
                || path.starts_with(&format!("{locked}."))
                || locked == leaf
                || locked.rsplit('.').next() == Some(leaf) && !locked.contains("providers")
        })
    }

    /// Value the policy sets for a setting: forced when locked, a default otherwise.
    pub fn setting_value(&self, path: &str) -> Option<(&Value, bool)> {
        let leaf = path.rsplit('.').next().unwrap_or(path);
        self.settings
            .iter()
            .find(|(k, _)| k.as_str() == path || k.rsplit('.').next() == Some(leaf))
            .map(|(_, s)| (&s.value, s.locked))
    }

    /// `ManagedPolicySummary`: enough to explain a locked control, no setting values, no feed URL.
    pub fn summary(&self) -> Value {
        let l = &self.limits;
        let mut limits = Map::new();
        if let Some(m) = self.max_runtime_mode {
            limits.insert("maxRuntimeMode".into(), json!(runtime_mode_literal(m)));
        }
        if let Some(c) = &l.clients {
            limits.insert("clients".into(), json!(c));
        }
        if l.connect.is_some() || !self.remote_allowed() {
            limits.insert(
                "connect".into(),
                json!(l.connect.unwrap_or(true) && self.remote_allowed()),
            );
        }
        for (k, v) in [
            ("webhookTasks", l.webhook_tasks),
            ("telemetry", l.telemetry),
            ("browserCookieImport", l.browser_cookie_import),
            ("previewTunnel", l.preview_tunnel),
            ("worktreeLayoutCommands", l.worktree_layout_commands),
            ("linkedEnvironments", l.linked_environments),
        ] {
            if let Some(v) = v {
                limits.insert(k.into(), json!(v));
            }
        }
        if let Some(p) = &l.providers {
            let mut prov = Map::new();
            if let Some(d) = &p.allowed_drivers {
                prov.insert("allowedDrivers".into(), json!(d));
            }
            let mut locked_fields = Map::new();
            for (driver, inst) in p.instances.iter().flatten() {
                if !inst.locked {
                    continue;
                }
                let mut f = vec![];
                if inst.binary_path.is_some() {
                    f.push("config.binaryPath".to_string());
                }
                if inst.launch_args.is_some() {
                    f.push("config.launchArgs".to_string());
                }
                for e in inst.environment.iter().flatten() {
                    f.push(format!("environment.{}", e.name));
                }
                locked_fields.insert(driver.clone(), json!(f));
            }
            if !locked_fields.is_empty() {
                prov.insert("lockedInstanceFields".into(), Value::Object(locked_fields));
            }
            limits.insert("providers".into(), Value::Object(prov));
        }
        if let Some(u) = &l.updates {
            let mut up = Map::new();
            up.insert("mode".into(), json!(u.mode));
            if let Some(n) = u.allow_nightly {
                up.insert("allowNightly".into(), json!(n));
            }
            limits.insert("updates".into(), Value::Object(up));
        }

        let mut messages = Map::new();
        for cap in Capability::ALL {
            if let Some(m) = self.capability_denial(cap) {
                messages.insert(cap.key().into(), json!(m));
            }
        }
        if let Some(c) = self.max_runtime_mode {
            messages.insert(
                "maxRuntimeMode".into(),
                json!(ceiling_message(&self.organization, c)),
            );
        }
        if let Some(m) = self.updates_denial() {
            messages.insert("updates".into(), json!(m));
        }
        if let Some(m) = self.nightly_denial() {
            messages.insert("nightly".into(), json!(m));
        }
        messages.insert(
            "lockedSetting".into(),
            json!(format!("Managed by {}.", self.organization)),
        );
        messages.insert(
            "notice".into(),
            json!(format!(
                "Some settings are managed by {} and cannot be changed here.",
                self.organization
            )),
        );

        let mut out = Map::new();
        out.insert("organization".into(), json!(self.organization));
        if let Some(u) = &self.support_url {
            out.insert("supportUrl".into(), json!(u));
        }
        out.insert("lockedSettings".into(), json!(self.locked_settings()));
        if !limits.is_empty() {
            out.insert("limits".into(), Value::Object(limits));
        }
        out.insert("source".into(), json!(self.source));
        out.insert("messages".into(), Value::Object(messages));
        Value::Object(out)
    }
}

// ── Helpers used across the daemon ──

pub fn capability_denial(cap: Capability) -> Option<String> {
    match current() {
        PolicyState::Active(p) => p.capability_denial(cap),
        s @ PolicyState::Invalid { .. } => s.invalid_message(),
        PolicyState::None => None,
    }
}

/// Where a scheduled run above the ceiling switches down to.
pub fn clamp_runtime_mode(mode: RuntimeMode) -> RuntimeMode {
    match current() {
        PolicyState::Active(p) => p.clamp(mode),
        PolicyState::Invalid { .. } => RuntimeMode::Supervised,
        PolicyState::None => mode,
    }
}

/// Reason a KV write is refused, when the policy locks that setting.
pub fn locked_setting_reason(kv_key: &str) -> Option<String> {
    let path = kv_key.strip_prefix("settings.")?;
    match current() {
        PolicyState::Active(p) => p
            .is_locked(path)
            .then(|| format!("Managed by {}.", p.organization)),
        s @ PolicyState::Invalid { .. } => s.invalid_message(),
        PolicyState::None => None,
    }
}

/// Value read for a KV setting: the policy's when locked, or when the user never set one.
pub fn setting_override(kv_key: &str, stored: Option<&Value>) -> Option<Value> {
    let path = kv_key.strip_prefix("settings.")?;
    let state = current();
    let p = state.policy()?;
    let (value, locked) = p.setting_value(path)?;
    (locked || stored.is_none()).then(|| value.clone())
}

/// Refusal of an orchestration command by the policy: runtime mode above the ceiling (thread
/// creation, mode switch, turn) and providers whose driver the policy does not allow.
/// `driver_of` maps a provider instance id to (driver kind, label).
pub fn command_denial(
    state: &fondation_orchestrator::OrchestratorState,
    command: &fondation_protocol::OrchestrationCommand,
    driver_of: impl Fn(&str) -> Option<(String, String)>,
) -> Option<String> {
    use fondation_protocol::OrchestrationCommand as C;
    let policy_state = current();
    let p = match &policy_state {
        PolicyState::None => return None,
        PolicyState::Invalid { .. } => {
            // Provider events keep flowing; only user-initiated commands are refused.
            return matches!(
                command,
                C::CreateThread { .. }
                    | C::UpdateThread { .. }
                    | C::SendTurn { .. }
                    | C::QueueTurn { .. }
            )
            .then(|| policy_state.invalid_message())
            .flatten();
        }
        PolicyState::Active(p) => p,
    };
    command_denial_under(p, state, command, driver_of)
}

fn command_denial_under(
    p: &Policy,
    state: &fondation_orchestrator::OrchestratorState,
    command: &fondation_protocol::OrchestrationCommand,
    driver_of: impl Fn(&str) -> Option<(String, String)>,
) -> Option<String> {
    use fondation_protocol::OrchestrationCommand as C;
    let (mode, instance): (Option<RuntimeMode>, Option<&str>) = match command {
        C::CreateThread {
            runtime_mode,
            provider_instance_id,
            ..
        } => (Some(*runtime_mode), Some(provider_instance_id.as_str())),
        C::UpdateThread {
            runtime_mode,
            provider_instance_id,
            ..
        } => (*runtime_mode, provider_instance_id.as_deref()),
        C::SendTurn {
            thread_id,
            runtime_mode,
            provider_instance_id,
            ..
        } => {
            let thread = state.threads.get(thread_id);
            (
                runtime_mode.or_else(|| thread.map(|t| t.runtime_mode)),
                provider_instance_id
                    .as_deref()
                    .or_else(|| thread.map(|t| t.provider_instance_id.as_str())),
            )
        }
        // What the message was sent with; its own turn is checked again when it starts.
        C::QueueTurn { choices, .. } | C::SteerRun { choices, .. } => (
            choices.runtime_mode,
            choices.provider_instance_id.as_deref(),
        ),
        C::UpdateProject {
            default_runtime_mode,
            default_provider_instance_id,
            ..
        } => (
            *default_runtime_mode,
            default_provider_instance_id.as_deref(),
        ),
        _ => (None, None),
    };
    if let Some(m) = mode
        && let Some(reason) = p.runtime_mode_denial(m)
    {
        return Some(reason);
    }
    let (driver, label) = driver_of(instance?)?;
    p.driver_denial(&driver, &label)
}

// ── Enforcement on the HTTP surface ──

/// Marks requests that reach the daemon through Fondation Connect's tunnel (remote by definition).
#[derive(Debug, Clone, Copy)]
pub struct RemoteClient;

pub async fn mark_remote(mut req: Request, next: Next) -> Response {
    req.extensions_mut().insert(RemoteClient);
    next.run(req).await
}

fn deny(status: StatusCode, message: String) -> Response {
    (
        status,
        Json(json!({ "error": message, "managedPolicy": true })),
    )
        .into_response()
}

fn is_remote(req: &Request) -> bool {
    if req.extensions().get::<RemoteClient>().is_some() {
        return true;
    }
    req.extensions()
        .get::<ConnectInfo<SocketAddr>>()
        .is_some_and(|ci| !ci.0.ip().is_loopback())
}

/// Which capability a request needs, from its method and path only.
pub fn route_capability(method: &Method, path: &str) -> Option<Capability> {
    let post = method == Method::POST;
    let put = method == Method::PUT;
    if post && path.starts_with("/api/hooks/") {
        return Some(Capability::WebhookTasks);
    }
    if path.starts_with("/api/schedules/")
        && ((post && path.ends_with("/rotate-webhook"))
            || (post && path.ends_with("/webhook-secret"))
            || (put && path.ends_with("/webhook-signature")))
    {
        return Some(Capability::WebhookTasks);
    }
    if method == Method::GET && path == "/api/pair" {
        return Some(Capability::RemoteClients);
    }
    if post
        && matches!(
            path,
            "/api/cloud/link" | "/api/cloud/request" | "/api/cloud/direct"
        )
    {
        return Some(Capability::Connect);
    }
    if post && path == "/api/peers" {
        return Some(Capability::LinkedEnvironments);
    }
    if method == Method::GET && path.starts_with("/api/peers/") && path.contains("/threads/") {
        return Some(Capability::LinkedEnvironments);
    }
    if (path.starts_with("/api/peers/")
        && (path.ends_with("/links") || path.ends_with("/link-back") || path.ends_with("/unlink")))
        || (post && path == PEER_DELEGATION_PATH)
    {
        return Some(Capability::LinkedEnvironments);
    }
    if path.contains("cookie-import") || path.contains("/cookies/import") {
        return Some(Capability::BrowserCookieImport);
    }
    if path.contains("worktree-layout") && method != Method::GET {
        return Some(Capability::WorktreeLayoutCommands);
    }
    None
}

fn body_needs_check(method: &Method, path: &str) -> bool {
    (method == Method::POST
        && (path == "/api/providers" || path == "/api/schedules" || path == "/api/cloud/enabled"))
        || (method == Method::PUT
            && path.starts_with("/api/kv/schedule.")
            && path.ends_with(".options"))
}

/// Refusal decided from a JSON body: provider driver, schedule runtime mode and webhook trigger,
/// enabling Connect, saving webhook options.
pub fn body_denial(p: &Policy, path: &str, body: &Value) -> Option<String> {
    match path {
        "/api/providers" => {
            let driver = body.get("driver_kind").and_then(Value::as_str)?;
            let label = body
                .get("label")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
                .unwrap_or(driver);
            p.driver_denial(driver, label)
        }
        "/api/schedules" => {
            if body.get("cron_expr").and_then(Value::as_str) == Some("webhook")
                && let Some(m) = p.capability_denial(Capability::WebhookTasks)
            {
                return Some(m);
            }
            let mode: RuntimeMode =
                serde_json::from_value(body.get("runtime_mode")?.clone()).ok()?;
            p.runtime_mode_denial(mode)
        }
        "/api/cloud/enabled" => body
            .get("enabled")
            .and_then(Value::as_bool)
            .filter(|on| *on)
            .and_then(|_| p.capability_denial(Capability::Connect)),
        _ if path.starts_with("/api/kv/schedule.") => (body.get("mode").and_then(Value::as_str)
            == Some("webhook"))
        .then(|| p.capability_denial(Capability::WebhookTasks))
        .flatten(),
        _ => None,
    }
}

/// Axum middleware: applies the policy to every request. Without a policy it only forwards.
pub async fn enforce(req: Request, next: Next) -> Response {
    let state = current();
    let method = req.method().clone();
    let path = req.uri().path().to_string();
    let p = match &state {
        PolicyState::None => return next.run(req).await,
        PolicyState::Invalid { .. } => {
            let read = matches!(method, Method::GET | Method::HEAD | Method::OPTIONS);
            if read && !path.starts_with("/api/hooks/") {
                return next.run(req).await;
            }
            return deny(
                StatusCode::SERVICE_UNAVAILABLE,
                state.invalid_message().unwrap_or_default(),
            );
        }
        PolicyState::Active(p) => Arc::clone(p),
    };
    if path == "/api/policy" || path == "/api/managed-policy" {
        return next.run(req).await;
    }
    if is_remote(&req) {
        if let Some(m) = p.capability_denial(Capability::RemoteClients) {
            return deny(StatusCode::FORBIDDEN, m);
        }
        if req.extensions().get::<RemoteClient>().is_some()
            && let Some(m) = p.capability_denial(Capability::Connect)
        {
            return deny(StatusCode::FORBIDDEN, m);
        }
        if path.starts_with("/api/preview")
            && let Some(m) = p.capability_denial(Capability::PreviewTunnel)
        {
            return deny(StatusCode::FORBIDDEN, m);
        }
    }
    if let Some(cap) = route_capability(&method, &path)
        && let Some(m) = p.capability_denial(cap)
    {
        return deny(StatusCode::FORBIDDEN, m);
    }
    if method == Method::POST
        && (path == "/api/server/update" || path == "/api/server/update/check")
        && let Some(m) = p.updates_denial()
    {
        return deny(StatusCode::FORBIDDEN, m);
    }
    if body_needs_check(&method, &path) {
        let (parts, body) = req.into_parts();
        let bytes = match axum::body::to_bytes(body, 16 * 1024 * 1024).await {
            Ok(b) => b,
            Err(_) => {
                return deny(
                    StatusCode::PAYLOAD_TOO_LARGE,
                    "Request body too large.".into(),
                );
            }
        };
        if let Ok(v) = serde_json::from_slice::<Value>(&bytes)
            && let Some(m) = body_denial(&p, &path, &v)
        {
            return deny(StatusCode::FORBIDDEN, m);
        }
        return next
            .run(Request::from_parts(parts, Body::from(bytes)))
            .await;
    }
    next.run(req).await
}

// ── Route ──

/// `GET /api/policy`: `{ "managed": false }` without a policy, the summary otherwise, 503 with the
/// reason when the policy cannot be used.
async fn api_policy() -> Response {
    match current() {
        PolicyState::None => Json(json!({ "managed": false })).into_response(),
        PolicyState::Active(p) => {
            let mut s = p.summary();
            s["managed"] = json!(true);
            Json(s).into_response()
        }
        s @ PolicyState::Invalid { .. } => (
            StatusCode::SERVICE_UNAVAILABLE,
            Json(json!({ "managed": true, "invalid": true, "error": s.invalid_message() })),
        )
            .into_response(),
    }
}

/// `GET /api/managed-policy` (older route the iOS app reads): the summary, 404 without a policy.
async fn api_managed_policy() -> Response {
    match current() {
        PolicyState::Active(p) => Json(p.summary()).into_response(),
        PolicyState::None => StatusCode::NOT_FOUND.into_response(),
        s @ PolicyState::Invalid { .. } => (
            StatusCode::SERVICE_UNAVAILABLE,
            Json(json!({ "error": s.invalid_message() })),
        )
            .into_response(),
    }
}

pub fn policy_router<S: Clone + Send + Sync + 'static>() -> Router<S> {
    Router::new()
        .route("/api/policy", get(api_policy))
        .route("/api/managed-policy", get(api_managed_policy))
}

/// `limits.extensions` of a managed policy. `deny`: these extensions are off and the user
/// cannot turn them on. `allow`: these are on and the user cannot turn them off. `deny` wins.
#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ExtensionsLimits {
    #[serde(default)]
    pub allow: Option<Vec<String>>,
    #[serde(default)]
    pub deny: Option<Vec<String>>,
}

/// The delegated peer token route (`fondation-remote` peer_delegation.rs).
pub const PEER_DELEGATION_PATH: &str = "/api/peer-tokens/delegated";

#[cfg(test)]
mod tests {
    use super::*;

    fn pol(v: Value) -> Result<Policy, String> {
        parse_document(v, "file", Path::new("/tmp/policy.json"))
    }

    fn acme(limits: Value) -> Policy {
        pol(json!({ "schemaVersion": 1, "organization": "Acme", "limits": limits })).unwrap()
    }

    #[test]
    fn document_is_strict() {
        assert!(pol(json!({ "schemaVersion": 1, "organization": "Acme" })).is_ok());
        let e = pol(
            json!({ "schemaVersion": 1, "organization": "Acme", "limits": { "maxThreads": 4 } }),
        )
        .unwrap_err();
        assert!(e.contains("maxThreads"), "{e}");
        assert!(pol(json!({ "schemaVersion": 2, "organization": "Acme" })).is_err());
        assert!(pol(json!({ "organization": "  " })).is_err());
        assert!(
            pol(json!({ "organization": "A", "limits": { "maxRuntimeMode": "yolo" } })).is_err()
        );
        assert!(pol(json!({ "organization": "A", "limits": { "clients": [] } })).is_err());
        assert!(pol(json!({ "organization": "A", "limits": { "clients": ["phone"] } })).is_err());
        assert!(
            pol(json!({ "organization": "A", "limits": { "updates": { "mode": "later" } } }))
                .is_err()
        );
        assert!(pol(json!({ "organization": "A", "limits": { "updates": { "mode": "off", "feedUrl": "http://x" } } })).is_err());
        assert!(
            pol(
                json!({ "organization": "A", "limits": { "providers": { "allowedDrivers": [] } } })
            )
            .is_err()
        );
        assert!(pol(json!({ "organization": "A", "settings": { "x": { "value": 1 } } })).is_err());
    }

    #[test]
    fn messages_are_stable() {
        let p = acme(json!({
            "maxRuntimeMode": "full-access",
            "webhookTasks": false,
            "worktreeLayoutCommands": false,
            "browserCookieImport": false,
            "previewTunnel": false,
            "linkedEnvironments": false,
            "updates": { "mode": "off", "allowNightly": false }
        }));
        assert_eq!(p.runtime_mode_denial(RuntimeMode::FullAccess), None);
        assert_eq!(
            ceiling_message("Acme", RuntimeMode::FullAccess),
            "Acme limits threads to Full access."
        );
        assert_eq!(
            p.capability_denial(Capability::WebhookTasks).as_deref(),
            Some("Acme's policy does not allow webhook tasks.")
        );
        assert_eq!(
            p.capability_denial(Capability::WorktreeLayoutCommands)
                .as_deref(),
            Some("Acme's policy does not allow project worktree layout commands.")
        );
        assert_eq!(
            p.capability_denial(Capability::BrowserCookieImport)
                .as_deref(),
            Some("Acme's policy does not allow importing browser cookies.")
        );
        assert_eq!(
            p.capability_denial(Capability::PreviewTunnel).as_deref(),
            Some(
                "Acme's policy does not allow opening this machine's local servers on other devices."
            )
        );
        assert_eq!(
            p.capability_denial(Capability::LinkedEnvironments)
                .as_deref(),
            Some("Acme's policy does not allow linked environments.")
        );
        assert_eq!(
            p.updates_denial().as_deref(),
            Some("Acme manages Fondation updates.")
        );
        assert_eq!(
            p.nightly_denial().as_deref(),
            Some("Acme manages Fondation updates. Only stable releases can be installed.")
        );
        assert_eq!(p.capability_denial(Capability::Connect), None);
    }

    #[test]
    fn runtime_mode_ceiling_and_clamp() {
        let p = acme(json!({ "maxRuntimeMode": "auto-accept-edits" }));
        assert_eq!(
            p.runtime_mode_denial(RuntimeMode::FullAccess).as_deref(),
            Some("Acme limits threads to Auto-accept edits.")
        );
        assert_eq!(p.runtime_mode_denial(RuntimeMode::Supervised), None);
        assert_eq!(
            p.clamp(RuntimeMode::FullAccess),
            RuntimeMode::AutoAcceptEdits
        );
        assert_eq!(p.clamp(RuntimeMode::Supervised), RuntimeMode::Supervised);
    }

    #[test]
    fn clients_without_remote_turn_connect_off() {
        let p = acme(json!({ "clients": ["desktop"] }));
        assert_eq!(
            p.capability_denial(Capability::RemoteClients).as_deref(),
            Some("Acme's policy does not allow connecting from other devices.")
        );
        assert!(p.capability_denial(Capability::Connect).is_some());
        assert_eq!(p.summary()["limits"]["connect"], false);
    }

    #[test]
    fn drivers_and_locked_instance_fields() {
        let p = acme(json!({ "providers": {
            "allowedDrivers": ["claude"],
            "instances": { "claude": { "locked": true, "binaryPath": "/opt/claude", "environment": [{ "name": "HTTPS_PROXY", "value": "x" }] } }
        } }));
        assert!(p.driver_allowed("claude"));
        assert_eq!(
            p.driver_denial("codex", "Codex").as_deref(),
            Some("Acme's policy does not allow the Codex provider.")
        );
        let s = p.summary();
        assert_eq!(
            s["limits"]["providers"]["lockedInstanceFields"]["claude"],
            json!(["config.binaryPath", "environment.HTTPS_PROXY"])
        );
        assert!(
            s.to_string().find("\"x\"").is_none(),
            "summary leaks values"
        );
    }

    #[test]
    fn locked_settings_and_values() {
        let p = pol(json!({
            "organization": "Acme",
            "settings": {
                "agentBrowserAccess": { "value": false, "locked": true },
                "storageCleanup.logsAfterDays": { "value": 7, "locked": false }
            },
            "lockedSettings": ["autoPullDefault"]
        }))
        .unwrap();
        assert!(p.is_locked("agentBrowserAccess"));
        assert!(p.is_locked("project.p1.agentBrowserAccess"));
        assert!(p.is_locked("autoPullDefault"));
        assert!(!p.is_locked("storageCleanup.logsAfterDays"));
        assert_eq!(
            p.setting_value("agentBrowserAccess"),
            Some((&json!(false), true))
        );
        let s = p.summary();
        assert_eq!(
            s["lockedSettings"],
            json!(["agentBrowserAccess", "autoPullDefault"])
        );
        assert!(s.get("settings").is_none());
    }

    #[test]
    fn profile_shapes() {
        let direct =
            profile_document(json!({ "PayloadUUID": "x", "organization": "Acme" })).unwrap();
        assert_eq!(direct, json!({ "organization": "Acme" }));
        let wrapped = profile_document(json!({ "Policy": "{\"organization\":\"Acme\"}" })).unwrap();
        assert_eq!(wrapped, json!({ "organization": "Acme" }));
        assert!(profile_document(json!({ "Policy": "{", "PayloadUUID": "x" })).is_err());
    }

    #[test]
    fn plist_profile_is_read_through_plutil() {
        if !Path::new(PLUTIL).exists() {
            return;
        }
        let dir = tempfile::tempdir().unwrap();
        let plist = dir.path().join("com.ultra.fondation.policy.plist");
        std::fs::write(
            &plist,
            r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>organization</key><string>Acme MDM</string>
<key>schemaVersion</key><integer>1</integer>
<key>limits</key><dict><key>webhookTasks</key><false/></dict>
</dict></plist>"#,
        )
        .unwrap();
        let json = dir.path().join("policy.json");
        std::fs::write(&json, r#"{"organization":"File Org"}"#).unwrap();
        let st = load_from(&Sources {
            plist: Some(plist),
            json: vec![json],
        });
        let p = st.policy().expect("profile policy");
        assert_eq!(p.organization, "Acme MDM");
        assert_eq!(p.source, "profile");
        assert!(p.capability_denial(Capability::WebhookTasks).is_some());
    }

    #[test]
    fn invalid_file_fails_closed_and_missing_file_is_no_policy() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("policy.json");
        assert_eq!(load_file(&path), PolicyState::None);
        std::fs::write(
            &path,
            r#"{"organization":"Acme","limits":{"futureLimit":true}}"#,
        )
        .unwrap();
        let st = load_file(&path);
        let msg = st.invalid_message().unwrap();
        assert!(
            msg.contains("futureLimit") && msg.contains("Changes are refused"),
            "{msg}"
        );
    }

    /// #11: a message sent during a turn carries its mode, under the same limit as a turn.
    #[test]
    fn a_queued_message_or_a_steer_above_the_ceiling_is_refused() {
        use fondation_protocol::{OrchestrationCommand as C, TurnChoices};
        let p = acme(json!({ "maxRuntimeMode": "auto" }));
        let denial = |runtime_mode| {
            let choices = TurnChoices {
                runtime_mode,
                ..Default::default()
            };
            let queued = C::QueueTurn {
                choices: choices.clone(),
                thread_id: "t1".into(),
                run_id: "m1".into(),
                text: "hi".into(),
                attachments: vec![],
                sender: None,
            };
            let steer = C::SteerRun {
                choices,
                thread_id: "t1".into(),
                steer_id: "s1".into(),
                text: "hi".into(),
                decline_pending_request: false,
            };
            [queued, steer].map(|c| command_denial_under(&p, &Default::default(), &c, |_| None))
        };
        let refused = Some("Acme limits threads to Auto.".to_string());
        let above = denial(Some(RuntimeMode::FullAccess));
        assert_eq!(above, [refused.clone(), refused]);
        assert_eq!(denial(Some(RuntimeMode::Auto)), [None, None]);
        assert_eq!(denial(None), [None, None]);
    }

    #[test]
    fn routes_map_to_capabilities() {
        assert_eq!(
            route_capability(&Method::POST, "/api/hooks/abc"),
            Some(Capability::WebhookTasks)
        );
        assert_eq!(
            route_capability(&Method::PUT, "/api/schedules/t1/webhook-signature"),
            Some(Capability::WebhookTasks)
        );
        assert_eq!(
            route_capability(&Method::DELETE, "/api/schedules/t1/webhook-signature"),
            None
        );
        assert_eq!(
            route_capability(&Method::POST, "/api/peers"),
            Some(Capability::LinkedEnvironments)
        );
        assert_eq!(
            route_capability(&Method::POST, "/api/peers/env_b/link-back"),
            Some(Capability::LinkedEnvironments)
        );
        assert_eq!(
            route_capability(&Method::GET, "/api/peers/env_b/links"),
            Some(Capability::LinkedEnvironments)
        );
        assert_eq!(route_capability(&Method::DELETE, "/api/peers/e1"), None);
        assert_eq!(
            route_capability(&Method::POST, "/api/peer-tokens/delegated"),
            Some(Capability::LinkedEnvironments)
        );
        assert_eq!(
            route_capability(&Method::GET, "/api/pair"),
            Some(Capability::RemoteClients)
        );
        let p = acme(json!({ "webhookTasks": false, "maxRuntimeMode": "auto" }));
        assert!(
            body_denial(
                &p,
                "/api/schedules",
                &json!({ "cron_expr": "webhook", "runtime_mode": "auto" })
            )
            .is_some()
        );
        assert_eq!(
            body_denial(
                &p,
                "/api/schedules",
                &json!({ "runtime_mode": "full_access" })
            )
            .as_deref(),
            Some("Acme limits threads to Auto.")
        );
        assert!(
            body_denial(
                &p,
                "/api/kv/schedule.t1.options",
                &json!({ "mode": "webhook" })
            )
            .is_some()
        );
        assert!(
            body_denial(
                &p,
                "/api/kv/schedule.t1.options",
                &json!({ "mode": "interval" })
            )
            .is_none()
        );
    }
}
