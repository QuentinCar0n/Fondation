use serde::{Deserialize, Serialize};

mod accounts;
mod device_approval;
pub mod ext_ui;
mod lenient;
mod settings_patch;
mod wire;
pub use accounts::*;
pub use device_approval::DeviceApproval;
pub use lenient::lenient_scopes;
#[cfg(test)]
use wire::FLAG_ZSTD;
pub use wire::{MIN_PROTOCOL_VERSION, WireError, negotiate_protocol};
#[cfg(test)]
mod compat_tests;

pub const PROTOCOL_VERSION: u16 = 2;

// ── 18 Granular Authorization Scopes (1-to-1 with T3 Code) ──

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum AuthScope {
    OrchestrationRead,
    OrchestrationOperate,
    SettingsWrite,
    ProvidersManage,
    EnvironmentMaintain,
    PreviewOperate,
    DiagnosticsRead,
    TerminalRead,
    TerminalOperate,
    SourceControlWrite,
    FilesystemRead,
    FilesystemWrite,
    ReviewWrite,
    AccessRead,
    AccessWrite,
    RelayRead,
    RelayWrite,
    RelayConfigure,
}

impl AuthScope {
    pub const ALL: &'static [AuthScope] = &[
        Self::OrchestrationRead,
        Self::OrchestrationOperate,
        Self::SettingsWrite,
        Self::ProvidersManage,
        Self::EnvironmentMaintain,
        Self::PreviewOperate,
        Self::DiagnosticsRead,
        Self::TerminalRead,
        Self::TerminalOperate,
        Self::SourceControlWrite,
        Self::FilesystemRead,
        Self::FilesystemWrite,
        Self::ReviewWrite,
        Self::AccessRead,
        Self::AccessWrite,
        Self::RelayRead,
        Self::RelayWrite,
        Self::RelayConfigure,
    ];

    pub fn as_str(&self) -> &'static str {
        match self {
            Self::OrchestrationRead => "orchestration:read",
            Self::OrchestrationOperate => "orchestration:operate",
            Self::SettingsWrite => "settings:write",
            Self::ProvidersManage => "providers:manage",
            Self::EnvironmentMaintain => "environment:maintain",
            Self::PreviewOperate => "preview:operate",
            Self::DiagnosticsRead => "diagnostics:read",
            Self::TerminalRead => "terminal:read",
            Self::TerminalOperate => "terminal:operate",
            Self::SourceControlWrite => "source-control:write",
            Self::FilesystemRead => "filesystem:read",
            Self::FilesystemWrite => "filesystem:write",
            Self::ReviewWrite => "review:write",
            Self::AccessRead => "access:read",
            Self::AccessWrite => "access:write",
            Self::RelayRead => "relay:read",
            Self::RelayWrite => "relay:write",
            Self::RelayConfigure => "relay:configure",
        }
    }
}

// ── Permissions & Interaction Modes ──

/// A mode this build does not know (a row written by a newer daemon) reads as `Supervised`, the
/// most careful one: never more access than asked, and the thread row still loads.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case", from = "RuntimeModeWire")]
pub enum RuntimeMode {
    Supervised,
    AutoAcceptEdits,
    #[default]
    Auto,
    FullAccess,
}

/// Decoding side of [`RuntimeMode`] with a fallback for unknown values (the variant order of
/// `RuntimeMode` is its access order, so the fallback cannot be its last variant).
#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum RuntimeModeWire {
    Supervised,
    AutoAcceptEdits,
    Auto,
    FullAccess,
    #[serde(other)]
    Unknown,
}

impl From<RuntimeModeWire> for RuntimeMode {
    fn from(w: RuntimeModeWire) -> Self {
        match w {
            RuntimeModeWire::Supervised | RuntimeModeWire::Unknown => Self::Supervised,
            RuntimeModeWire::AutoAcceptEdits => Self::AutoAcceptEdits,
            RuntimeModeWire::Auto => Self::Auto,
            RuntimeModeWire::FullAccess => Self::FullAccess,
        }
    }
}

/// A mode this build does not know reads as `Default`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case", from = "InteractionModeWire")]
pub enum InteractionMode {
    #[default]
    Default,
    Plan,
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum InteractionModeWire {
    Default,
    Plan,
    #[serde(other)]
    Unknown,
}

impl From<InteractionModeWire> for InteractionMode {
    fn from(w: InteractionModeWire) -> Self {
        match w {
            InteractionModeWire::Plan => Self::Plan,
            InteractionModeWire::Default | InteractionModeWire::Unknown => Self::Default,
        }
    }
}

// ── 12 Provider Capability Families ──

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
pub struct ProviderCapabilities {
    pub can_resume_session: bool,
    pub can_fork_natively: bool,
    pub can_steer_mid_turn: bool,
    pub can_stream_reasoning: bool,
    pub can_inject_mcp: bool,
    pub supported_runtime_modes: Vec<RuntimeMode>,
    pub has_native_plan_mode: bool,
    pub supports_subagents: bool,
    pub supports_background_compaction: bool,
    pub can_rollback_conversation: bool,
    pub reports_usage_limits: bool,
    pub provider_enforced_policy: bool,
}

impl ProviderCapabilities {
    pub fn clamp_runtime_mode(
        &self,
        requested: RuntimeMode,
        max_ceiling: Option<RuntimeMode>,
    ) -> RuntimeMode {
        let capped = match max_ceiling {
            Some(max) if requested > max => max,
            _ => requested,
        };
        if self.supported_runtime_modes.contains(&capped) {
            capped
        } else {
            RuntimeMode::Supervised
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ModelDescriptor {
    pub id: String,
    pub label: String,
    pub context_window: u32,
    pub supports_reasoning: bool,
    /// T3 `fastMode` boolean descriptor (Claude) or `serviceTier` select with a "Fast" choice
    /// (Codex): the model picker shows the Standard / Fast switch only when this is true.
    #[serde(default)]
    pub supports_fast_mode: bool,
    /// T3 `agent` select descriptor (OpenCode primary agents, e.g. `build`, `plan`): the model
    /// picker shows the "Agent" row only when the list is not empty. The first entry is the default.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub agents: Vec<String>,
    /// [wave19] T3 generic `select` option descriptors (ThreadSettingsSheet "Options" rows that open a
    /// choice screen titled by the descriptor label, "Option" when it has none).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub options: Vec<ModelSelectDescriptor>,
    /// T3 manifest `effort` select of the model (Claude profiles, Codex `supportedReasoningEfforts`),
    /// limited to the levels Fondation sends: `low`, `medium`, `high`, `xhigh`, `max`. Empty when the
    /// model has no effort control (Claude Haiku 4.5 only has Thinking) or the list is unknown.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub efforts: Vec<String>,
    /// Effort the model starts with (`isDefault` of the T3 select, Codex `defaultReasoningEffort`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_effort: Option<String>,
    /// Upstream provider of a model an agent routes elsewhere (OpenCode `azure/...` gives "Azure"):
    /// the picker groups and subtitles the short `label` with it. The full id stays in `id`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub upstream: Option<String>,
}

/// [wave19] T3 `select` model option descriptor: an id, an optional label, and its choices (the first
/// choice is the default unless `default` names another).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ModelSelectDescriptor {
    pub id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    pub choices: Vec<ModelSelectChoice>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ModelSelectChoice {
    pub id: String,
    pub label: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProviderInstanceConfig {
    pub instance_id: String,
    pub label: String,
    pub driver_kind: String, // "claude" | "codex" | "acp" | "replay"
    pub binary_path: Option<String>,
    #[serde(default)]
    pub args: Vec<String>,
    #[serde(default)]
    pub default_model: Option<String>,
    #[serde(default)]
    pub enabled: bool,
    /// T3 `displayName` / `accentColor` plus the badge label and typography of the account.
    #[serde(default, flatten)]
    pub appearance: ProviderAppearance,
}

/// How an instance (a Claude account, for example) is marked across the apps: T3 `accentColor`
/// and its initials badge, plus a badge label and a typography choice.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProviderAppearance {
    /// `#rrggbb`, T3 `accentColor`. None: no badge (T3 shows the badge only with a color).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub accent_color: Option<String>,
    /// Up to 3 characters shown in the badge. None: initials of the label.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub badge_label: Option<String>,
    /// `default` | `rounded` | `serif` | `monospaced`, for the name and the badge.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub font_design: Option<String>,
    /// `regular` | `bold`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub font_weight: Option<String>,
}

pub const PROVIDER_FONT_DESIGNS: [&str; 4] = ["default", "rounded", "serif", "monospaced"];
pub const PROVIDER_FONT_WEIGHTS: [&str; 2] = ["regular", "bold"];

impl ProviderAppearance {
    /// Drops invalid values: a color that is not `#rgb`/`#rrggbb` (stored lowercase `#rrggbb`),
    /// an empty badge (longer ones are cut to 3 characters), unknown typography names.
    pub fn normalized(&self) -> Self {
        Self {
            accent_color: self.accent_color.as_deref().and_then(normalize_hex_color),
            badge_label: self
                .badge_label
                .as_deref()
                .map(|b| {
                    b.trim()
                        .chars()
                        .filter(|c| !c.is_whitespace())
                        .take(3)
                        .collect::<String>()
                })
                .filter(|b| !b.is_empty()),
            font_design: self
                .font_design
                .as_deref()
                .map(|f| f.trim().to_ascii_lowercase())
                .filter(|f| PROVIDER_FONT_DESIGNS.contains(&f.as_str())),
            font_weight: self
                .font_weight
                .as_deref()
                .map(|f| f.trim().to_ascii_lowercase())
                .filter(|f| PROVIDER_FONT_WEIGHTS.contains(&f.as_str())),
        }
    }
}

/// `#RGB`, `#RRGGBB` (with or without `#`) to lowercase `#rrggbb`.
pub fn normalize_hex_color(raw: &str) -> Option<String> {
    let h = raw.trim().trim_start_matches('#');
    if !h.chars().all(|c| c.is_ascii_hexdigit()) {
        return None;
    }
    let full = match h.len() {
        3 => h.chars().flat_map(|c| [c, c]).collect::<String>(),
        6 => h.to_string(),
        _ => return None,
    };
    Some(format!("#{}", full.to_ascii_lowercase()))
}

/// Badge initials (T3 provider badge): first letters of the first and last words, or the first
/// two letters of a single word. "Claude Augura" gives "CA", "Perso" gives "PE".
pub fn provider_initials(label: &str) -> String {
    let words: Vec<&str> = label
        .split(|c: char| !c.is_alphanumeric())
        .filter(|w| !w.is_empty())
        .collect();
    let first = |w: &str| {
        w.chars()
            .next()
            .map(|c| c.to_uppercase().collect::<String>())
            .unwrap_or_default()
    };
    match words.as_slice() {
        [] => "?".into(),
        [one] => one.chars().take(2).collect::<String>().to_uppercase(),
        [a, .., b] => format!("{}{}", first(a), first(b)),
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProviderInstanceStatus {
    pub instance_id: String,
    pub label: String,
    pub driver_kind: String,
    pub available: bool,
    pub version: Option<String>,
    pub default_model: Option<String>,
    pub models: Vec<ModelDescriptor>,
    pub capabilities: ProviderCapabilities,
    /// What the provider still needs before it can list models (T3 provider auth):
    /// `credentials` = connect with a key ("Connect to load models"),
    /// `external` = finish setup outside the app ("No in-app sign-in advertised").
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub auth_required: Option<String>,
    /// T3 `provider.auth.subscriptionSharing` (contracts/src/server.ts:83): the provider is signed in
    /// with a ChatGPT account, so eligible usage draws on that ChatGPT plan (ChatGptSharingStatus).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub subscription_sharing: bool,
    /// T3 `provider.auth.email`: the signed-in account, first line of "ChatGPT sharing is on".
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub auth_email: Option<String>,
    /// Color, badge and typography of the instance (from its saved config).
    #[serde(default, flatten)]
    pub appearance: ProviderAppearance,
    /// Badge text actually shown: `badge_label`, or the initials of the label.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub badge_text: Option<String>,
    /// Claude config folder (`CLAUDE_CONFIG_DIR`, T3 `homePath`), as typed (`~` kept).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub config_dir: Option<String>,
    /// Product behind the instance, for its logo (`opencode`, `gemini`, `kiro`, `pi`...): read from
    /// the ACP binary, since every ACP instance has driver kind `acp`. None: use the driver kind.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub brand: Option<String>,
    /// Binary the instance runs (`opencode`, `/opt/homebrew/bin/opencode`): its resolved path when
    /// found, else the name looked up. For the "Not found" line.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub binary: Option<String>,
    /// Where `models` comes from: `agent` (listed live by the provider), `default` (the agent
    /// listed none, only its default model), `signin` (the agent asks for a sign-in first) or
    /// `unresponsive` (the agent did not answer the model probe). None: built-in catalog.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model_source: Option<String>,
    /// Unix time (seconds) of the last model listing from the provider, when it lists live.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub models_refreshed_at: Option<u64>,
}

// ── Settings & Policies ──

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ServerSettings {
    #[serde(default = "default_true")]
    pub keep_awake_while_working: bool,
    #[serde(default = "default_true")]
    pub stream_reasoning: bool,
    #[serde(default = "default_true")]
    pub auto_capture_checkpoints: bool,
    /// Legacy switch, read by older apps only. The daemon follows `device_approval`.
    #[serde(default)]
    pub require_device_approval: bool,
    /// When a new device that redeems a pairing link must be approved on the Mac.
    #[serde(default)]
    pub device_approval: DeviceApproval,
    #[serde(default = "default_worktree_days")]
    pub worktree_cleanup_after_days: u32,
    #[serde(default = "default_editor")]
    pub preferred_editor: String,
    #[serde(default)]
    pub max_runtime_mode_ceiling: Option<RuntimeMode>,
    #[serde(default = "default_theme")]
    pub theme: String, // "system" | "dark" | "light"
    #[serde(default = "default_true")]
    pub translucent_sidebar: bool,
    #[serde(default = "default_provider")]
    pub default_provider_instance_id: String,
    #[serde(default)]
    pub default_runtime_mode: RuntimeMode,
    /// T3 `settings.enablePreviewTunnel`: clients may open this machine's localhost pages
    /// (Local preview). Off: they only show "<env> doesn't share its localhost".
    #[serde(default = "default_true")]
    pub enable_preview_tunnel: bool,
    /// What happens when an account reaches its usage limit.
    #[serde(default)]
    pub account_limit_action: AccountLimitAction,
}

fn default_true() -> bool {
    true
}
fn default_worktree_days() -> u32 {
    14
}
fn default_editor() -> String {
    "cursor".into()
}
fn default_theme() -> String {
    "system".into()
}
fn default_provider() -> String {
    "claude-default".into()
}

impl Default for ServerSettings {
    fn default() -> Self {
        Self {
            keep_awake_while_working: true,
            stream_reasoning: true,
            auto_capture_checkpoints: true,
            require_device_approval: false,
            device_approval: DeviceApproval::Always,
            worktree_cleanup_after_days: 14,
            preferred_editor: "cursor".into(),
            max_runtime_mode_ceiling: None,
            theme: "system".into(),
            translucent_sidebar: true,
            default_provider_instance_id: "claude-default".into(),
            default_runtime_mode: RuntimeMode::Auto,
            enable_preview_tunnel: true,
            account_limit_action: AccountLimitAction::Offer,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct McpServerConfig {
    pub name: String,
    pub transport: String, // "stdio" | "http"
    pub command_or_url: String,
    #[serde(default)]
    pub args: Vec<String>,
    #[serde(default)]
    pub env: std::collections::BTreeMap<String, String>,
    /// HTTP headers sent to a URL server (T3 server dialog "Headers").
    #[serde(default, skip_serializing_if = "std::collections::BTreeMap::is_empty")]
    pub headers: std::collections::BTreeMap<String, String>,
    /// Names of env vars or headers marked "Secret": their values never leave the daemon.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub secret_keys: Vec<String>,
    #[serde(default = "default_true")]
    pub enabled: bool,
    /// T3 "Client registration: Manual": a client the user registered with the server's
    /// OAuth provider. Absent means Automatic (dynamic client registration).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub oauth: Option<McpServerOAuth>,
}

/// A manually registered OAuth client for a remote MCP server (T3 `McpServerOAuth`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
pub struct McpServerOAuth {
    pub client_id: String,
    /// Kept in the daemon: clients get it back empty, and sending it back empty keeps it.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub client_secret: String,
    /// The authorization server this client belongs to, when not the MCP server's own.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub issuer: Option<String>,
    /// The token endpoint, when it is not on the issuer's origin.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub token_endpoint: Option<String>,
    /// Set on redacted copies so a client can show "Saved. Type to replace it.".
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub client_secret_saved: bool,
}

impl McpServerConfig {
    /// Copy for clients: secret values are blanked, like T3 "Saved. Type to replace it."
    pub fn redacted(&self) -> Self {
        let mut out = self.clone();
        for k in &self.secret_keys {
            if let Some(v) = out.env.get_mut(k) {
                v.clear();
            }
            if let Some(v) = out.headers.get_mut(k) {
                v.clear();
            }
        }
        if let Some(o) = out.oauth.as_mut() {
            o.client_secret_saved = !o.client_secret.is_empty();
            o.client_secret.clear();
        }
        out
    }

    /// A secret sent back empty keeps the value already stored.
    pub fn keep_secrets_from(&mut self, stored: &McpServerConfig) {
        for k in self.secret_keys.clone() {
            if self.env.get(&k).is_some_and(|v| v.is_empty())
                && let Some(old) = stored.env.get(&k)
            {
                self.env.insert(k.clone(), old.clone());
            }
            if self.headers.get(&k).is_some_and(|v| v.is_empty())
                && let Some(old) = stored.headers.get(&k)
            {
                self.headers.insert(k.clone(), old.clone());
            }
        }
        if let (Some(o), Some(old)) = (self.oauth.as_mut(), stored.oauth.as_ref())
            && o.client_secret.is_empty()
            && o.client_secret_saved
            && o.client_id == old.client_id
        {
            o.client_secret = old.client_secret.clone();
        }
        if let Some(o) = self.oauth.as_mut() {
            o.client_secret_saved = false;
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScheduledTask {
    pub id: String,
    pub project_id: String,
    pub title: String,
    pub prompt: String,
    pub provider_instance_id: String,
    pub runtime_mode: RuntimeMode,
    /// Interval in seconds (e.g. 300 = every 5 min) or 0 for manual/webhook-only.
    pub interval_secs: u64,
    pub cron_expr: Option<String>,
    pub enabled: bool,
    pub webhook_token: String,
    pub last_run_at_ms: Option<i64>,
    pub last_thread_id: Option<String>,
    pub run_count: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PeerLink {
    pub environment_id: String,
    pub name: String,
    pub endpoint: String,
    pub host_pubkey_b64: String,
    pub status: String, // "connected" | "paired" | "offline"
    pub linked_at_ms: i64,
    /// What agents of the linking environment may do on this one (T3 LINK_ACCESS_CHOICES):
    /// "read-only" | "approval-required" | "auto-accept-edits" | "auto" | "full-access".
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub access: Option<String>,
}

// ── Domain Entities ──

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct EnvironmentDescriptor {
    pub environment_id: String,
    pub name: String,
    pub hostname: String,
    pub os: String,
    pub arch: String,
    pub always_on: bool,
    pub protocol_version: u16,
    /// Oldest client protocol this daemon accepts ([`MIN_PROTOCOL_VERSION`]). An app whose own
    /// protocol is below it asks the user to update the app. Absent from older daemons: read as 1.
    #[serde(default = "default_min_protocol_version")]
    pub min_protocol_version: u16,
    pub daemon_version: String,
    pub idle_rss_kb: u64,
    pub routes: Vec<String>,
    #[serde(default)]
    pub tailscale_ip: Option<String>,
    #[serde(default)]
    pub quic_port: Option<u16>,
    /// Fonctions optionnelles du démon (T3 `environment.capabilities`), ex. `triage`.
    #[serde(default)]
    pub capabilities: Vec<String>,
    /// Installed extensions, each with its version. Additive: `capabilities` keeps its flat T3
    /// form, and an older peer that sends no list reads as none.
    #[serde(default)]
    pub extensions: Vec<ExtensionDescriptor>,
}

fn default_min_protocol_version() -> u16 {
    1
}

/// One installed extension announced in [`EnvironmentDescriptor::extensions`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ExtensionDescriptor {
    pub id: String,
    pub version: String,
    /// Whether it is on. An older daemon that sends no flag only listed running extensions.
    #[serde(default = "yes")]
    pub enabled: bool,
    /// Ships with the daemon (never removable).
    #[serde(default)]
    pub builtin: bool,
}

fn yes() -> bool {
    true
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Project {
    pub id: String,
    pub name: String,
    pub monogram: String,
    pub root_path: String,
    pub default_branch: Option<String>,
    pub default_runtime_mode: RuntimeMode,
    pub default_provider_instance_id: String,
    pub default_model_id: Option<String>,
    #[serde(default)]
    pub setup_script: Option<String>,
    #[serde(default)]
    pub auto_pull: bool,
    pub updated_at_ms: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ThreadSummary {
    pub id: String,
    pub project_id: String,
    pub parent_thread_id: Option<String>,
    pub link_origin: Option<String>,
    pub title: String,
    pub branch: Option<String>,
    pub worktree_path: Option<String>,
    pub provider_instance_id: String,
    pub model_id: Option<String>,
    #[serde(default)]
    pub provider_session_id: Option<String>,
    pub runtime_mode: RuntimeMode,
    pub interaction_mode: InteractionMode,
    pub run_state: RunState,
    pub settled_at_ms: Option<i64>,
    pub snoozed_until_ms: Option<i64>,
    #[serde(default)]
    pub pinned: bool,
    #[serde(default)]
    pub group_name: Option<String>,
    #[serde(default)]
    pub is_side_chat: bool,
    #[serde(default)]
    pub queued_turns: u32,
    /// [threads-A] T3 `pinOrderKey`: manual rank in the Pinned section (Arrange threads).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pin_order: Option<i64>,
    /// [threads-A] T3 `activeOrderKey`: manual rank in the Active section (Arrange threads).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub active_order: Option<i64>,
    /// [threads-A] T3 `autoSettleDisabledAt`: "Auto-settle behavior > Never" for this thread.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub auto_settle_disabled_at_ms: Option<i64>,
    /// T3 `settledOverride: "active"`: the user un-settled this thread by hand. Auto-settle skips
    /// it until real activity (a new turn) clears the pin.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub user_unsettled_at_ms: Option<i64>,
    /// T3 `archivedAt`: the thread is archived. List endpoints and the shell leave it out unless
    /// asked; search still finds it. Older rows have no value (not archived).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub archived_at_ms: Option<i64>,
    pub last_seq: u64,
    pub pending_approvals: u32,
    /// Kind of the request the thread waits on (`approval`, `user_input`, `secret`, `feedback`,
    /// `link`, `handoff`), None once nothing waits. The thread list shows "Input" for `user_input`
    /// and "Approval" otherwise (T3 thread-list-v2-items `approval` / `input`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pending_request_kind: Option<String>,
    pub diff_added: u32,
    pub diff_removed: u32,
    pub updated_at_ms: i64,
}

/// Per-turn model options (T3 `modelSelection.options`): the composer's Effort level and the
/// Thinking switch. Providers that support them receive them; the others ignore them.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct TurnModelOptions {
    /// "low" | "medium" | "high" | "xhigh" | "max".
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reasoning_effort: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub thinking: Option<bool>,
    /// T3 `fastMode` (Claude `settings.fastMode`, Codex `serviceTier: "fast"`). Only sent for a
    /// model whose descriptor has `supports_fast_mode`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fast_mode: Option<bool>,
    /// T3 `agent` option (OpenCode): the ACP session mode to run the turn in (`build`, `plan`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent: Option<String>,
    /// [wave19] Choices of the model's generic `select` descriptors, by descriptor id.
    #[serde(default, skip_serializing_if = "std::collections::BTreeMap::is_empty")]
    pub selects: std::collections::BTreeMap<String, String>,
}

/// One question of a user input request (T3 `UserInputQuestion`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
pub struct UserInputQuestion {
    pub id: String,
    /// Short uppercase label above the question (T3 `header`).
    #[serde(default)]
    pub header: String,
    /// The question itself, in Markdown (T3 `question`).
    pub question: String,
    #[serde(default)]
    pub options: Vec<UserInputOption>,
    /// T3 `multiSelect`: checkboxes instead of radios; the answer lists the checked values.
    #[serde(default)]
    pub multi_select: bool,
    /// T3 `minSelections`: fewest options a multiple choice needs (default 1 once anything is checked).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub min_selections: Option<u32>,
    /// T3 `allowCustomAnswer`: a free text field under the options (default true).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub allow_custom_answer: Option<bool>,
    /// T3 `initialAnswer`: prefilled free answer.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub initial_answer: Option<String>,
    /// T3 `required`: `false` lets the question go unanswered.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub required: Option<bool>,
}

/// One option of a question (T3 `UserInputQuestionOption`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
pub struct UserInputOption {
    pub label: String,
    /// Shown under the label when it differs from it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    /// Exact value sent back; options without one answer with their trimmed label.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    /// Markdown preview shown under the option (T3 `option.preview`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub preview: Option<String>,
}

impl UserInputOption {
    /// The value this option answers with (T3 `option.value ?? option.label.trim()`).
    pub fn answer_value(&self) -> String {
        self.value
            .clone()
            .unwrap_or_else(|| self.label.trim().to_string())
    }
}

/// `answer` of a question dismissed without answering (T3 "Dismiss without answering"), also
/// the text the agent reads.
pub const USER_INPUT_DISMISSED: &str = "The user dismissed the question without answering.";

/// `answer` of a `UserInputRequest` that closed without an answer because the turn that asked it
/// ended (Stop, the provider process exited, the CLI withdrew it, a daemon restart). Clients show
/// the card as closed; nothing is sent to the agent.
pub const USER_INPUT_CLOSED: &str = "The question closed before it was answered.";

/// An answer to one question (T3 `PendingUserInputAnswer`): a text, or the checked options.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(untagged)]
pub enum UserInputAnswer {
    Text(String),
    Choices(Vec<String>),
}

impl UserInputAnswer {
    /// Text the agent reads (T3 `claudeSdkUserInputAnswers`: choices joined by ", ").
    pub fn display(&self) -> String {
        match self {
            UserInputAnswer::Text(t) => t.clone(),
            UserInputAnswer::Choices(c) => c.join(", "),
        }
    }
}

/// Why a set of answers cannot be submitted.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum UserInputAnswerError {
    /// A required question has no answer.
    Missing(String),
    /// The answer names an option the question does not offer, or a text where none is allowed.
    Invalid(String),
    /// A multiple choice has fewer checked options than `min_selections`.
    TooFewSelections { question_id: String, min: u32 },
    /// A single choice received several options.
    NotMultiple(String),
    /// An answer for a question the request does not ask.
    Unknown(String),
}

impl std::fmt::Display for UserInputAnswerError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Missing(q) => write!(f, "question {q} needs an answer"),
            Self::Invalid(q) => write!(f, "answer to {q} is not one of its options"),
            Self::TooFewSelections { question_id, min } => {
                write!(f, "question {question_id} needs at least {min} choices")
            }
            Self::NotMultiple(q) => write!(f, "question {q} takes a single choice"),
            Self::Unknown(q) => write!(f, "no question {q} in this request"),
        }
    }
}

/// Checks submitted answers the way T3 `buildPendingUserInputAnswers` builds them.
pub fn validate_user_input_answers(
    questions: &[UserInputQuestion],
    answers: &std::collections::BTreeMap<String, UserInputAnswer>,
) -> Result<(), UserInputAnswerError> {
    for id in answers.keys() {
        if !questions.iter().any(|q| &q.id == id) {
            return Err(UserInputAnswerError::Unknown(id.clone()));
        }
    }
    for q in questions {
        let values: Vec<String> = q
            .options
            .iter()
            .map(UserInputOption::answer_value)
            .collect();
        let custom = q.allow_custom_answer != Some(false);
        let selections_required =
            q.multi_select && q.required == Some(true) && q.min_selections.is_some();
        match answers.get(&q.id) {
            None => {
                if q.required != Some(false) {
                    return Err(UserInputAnswerError::Missing(q.id.clone()));
                }
            }
            Some(UserInputAnswer::Text(t)) => {
                if selections_required {
                    return Err(UserInputAnswerError::TooFewSelections {
                        question_id: q.id.clone(),
                        min: q.min_selections.unwrap_or(1),
                    });
                }
                let is_option = values.iter().any(|v| v == t);
                if !is_option && !custom && !(t.is_empty() && q.required == Some(false)) {
                    return Err(UserInputAnswerError::Invalid(q.id.clone()));
                }
                if t.trim().is_empty() && q.required == Some(true) && q.initial_answer.is_none() {
                    return Err(UserInputAnswerError::Missing(q.id.clone()));
                }
            }
            Some(UserInputAnswer::Choices(c)) => {
                if !q.multi_select && c.len() > 1 {
                    return Err(UserInputAnswerError::NotMultiple(q.id.clone()));
                }
                if c.iter().any(|v| !values.contains(v)) {
                    return Err(UserInputAnswerError::Invalid(q.id.clone()));
                }
                let mut seen = std::collections::BTreeSet::new();
                if !c.iter().all(|v| seen.insert(v)) {
                    return Err(UserInputAnswerError::Invalid(q.id.clone()));
                }
                // Checking nothing answers "none of these" unless a choice is required.
                if c.is_empty() {
                    if selections_required || q.required == Some(true) {
                        return Err(UserInputAnswerError::Missing(q.id.clone()));
                    }
                } else if (c.len() as u32) < q.min_selections.unwrap_or(1) {
                    return Err(UserInputAnswerError::TooFewSelections {
                        question_id: q.id.clone(),
                        min: q.min_selections.unwrap_or(1),
                    });
                }
            }
        }
    }
    Ok(())
}

/// The text the agent reads for answers to several questions: one block per answered question,
/// "None selected" for an empty multiple choice (T3 `formatUserInputAnswers`).
pub fn format_user_input_answers(
    questions: &[UserInputQuestion],
    answers: &std::collections::BTreeMap<String, UserInputAnswer>,
) -> String {
    let mut parts = Vec::new();
    for q in questions {
        let Some(a) = answers.get(&q.id) else {
            continue;
        };
        let shown = match a {
            UserInputAnswer::Choices(c) if c.is_empty() => "None selected".to_string(),
            other => other.display(),
        };
        parts.push(format!("{}\n{}", q.question, shown));
    }
    parts.join("\n\n")
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct QueuedTurn {
    pub run_id: String,
    pub text: String,
    pub attachments: Vec<AssetRef>,
    pub queued_at_ms: i64,
    /// Who queued it when not the user (T3 `QueuedRunSender`): the app itself, an agent or an automation.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sender: Option<QueuedSender>,
    /// Provider the message was sent to when it differs from the thread's: a provider switch made
    /// while a turn runs waits here and starts on that provider, with the context handoff.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider_instance_id: Option<String>,
    /// Model picked with that provider switch.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model_id: Option<String>,
}

/// Sender of a queued message (T3 `resolveUserMessagePresentation` attribution).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct QueuedSender {
    /// `app` ("Sent by Fondation"), `agent` (title of the sending thread) or `automation` (task title).
    pub attribution: String,
    /// Thread or task title shown next to the icon; empty falls back to "Agent" / "Automation".
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    /// T3 `senderThreadId` / `linkedSender.threadId`: the thread that sent it ("Open thread").
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub thread_id: Option<String>,
    /// T3 `scheduledTaskId`: the automation that sent it ("Open automation").
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub task_id: Option<String>,
}

// ── Exhaustive RunState Machine ──

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum RunState {
    Starting {
        run_id: String,
        phase: String,
        turn_started: bool,
        cancel_requested: bool,
        started_at_ms: i64,
    },
    Running {
        run_id: String,
        started_at_ms: i64,
        pending_steers: Vec<SteerEntry>,
    },
    AwaitingInput {
        run_id: String,
        request_id: String,
        started_at_ms: i64,
        queued_steers: Vec<SteerEntry>,
    },
    Compacting {
        run_id: String,
        fork_session_id: String,
        started_at_ms: i64,
        /// State before the compaction (always settled: `Idle`, `Completed`, `Cancelled`,
        /// `Failed` or `PausedUsageLimit`), restored when it ends or fails. Absent in rows
        /// written before it existed: the thread then returns to `Idle`.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        resume_state: Option<Box<RunState>>,
    },
    PausedUsageLimit {
        run_id: String,
        reset_at_ms: i64,
        auto_resume: bool,
        snoozed: bool,
        delivered_steers: Vec<String>,
    },
    AwaitingCheckpoint {
        run_id: String,
        started_at_ms: i64,
        provider_completed_at_ms: i64,
        queued_commands: Vec<String>,
    },
    Completed {
        run_id: String,
        duration_ms: u64,
    },
    Cancelled {
        run_id: String,
    },
    Failed {
        run_id: String,
        code: String,
        message: String,
        pre_turn_checkpoint_id: Option<String>,
    },
    /// Last so it can also be what a run state this build does not know reads as (a row
    /// written by a newer daemon): one unknown thread row never fails the whole state load.
    /// Variant order is not on the wire (the `kind` tag names the state).
    #[default]
    #[serde(other)]
    Idle,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SteerEntry {
    pub steer_id: String,
    pub text: String,
    pub created_at_ms: i64,
    pub delivered_at_ms: Option<i64>,
}

// ── All 28 Timeline TurnItem Kinds (1-to-1 with T3 Code + HtmlVisual) ──

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TurnItem {
    pub id: String,
    pub thread_id: String,
    pub run_id: String,
    pub ordinal: u64,
    pub created_at_ms: i64,
    pub updated_at_ms: i64,
    pub kind: TurnItemKind,
}

/// Report fields of a feedback request (T3 `AgentFeedbackPreview`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
pub struct FeedbackPreview {
    /// bug | confusing | missing_capability | wrong_docs | other
    pub kind: String,
    #[serde(default)]
    pub subject: String,
    #[serde(default)]
    pub expected: String,
    #[serde(default)]
    pub actual: String,
    #[serde(default)]
    pub workaround: String,
}

/// Outline of the conversation attached to a feedback report (T3 `conversationTrace`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
pub struct FeedbackTrace {
    pub turns: u32,
    /// Turns whose message text is included.
    #[serde(default)]
    pub text_turns: u32,
    #[serde(default)]
    pub truncated: bool,
    #[serde(default)]
    pub entries: Vec<FeedbackTraceEntry>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
pub struct FeedbackTraceEntry {
    /// user | agent | tool
    #[serde(rename = "type")]
    pub entry_type: String,
    /// 1-based turn the entry belongs to ("Turn 2 · Agent · 42 characters").
    #[serde(default)]
    pub turn: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tool: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub outcome: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub duration_ms: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub length: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
}

/// Machine candidate d'une demande de handoff (T3 `HandoffRequestCard`) :
/// - `linked == false` : "Link and move" (lien créé d'abord) ;
/// - `can_clone == true` sans projet : "Add project and move" ;
/// - `reason` non vide : option désactivée ("<label>: <reason>").
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
pub struct HandoffCandidate {
    pub environment_id: String,
    pub label: String,
    #[serde(default)]
    pub linked: bool,
    #[serde(default)]
    pub has_project: bool,
    #[serde(default)]
    pub can_clone: bool,
    #[serde(default)]
    pub reason: Option<String>,
}

/// `[x, y, width, height]` of a bot card target, serialized as a plain array of four numbers.
/// A newtype only so `TurnItemKind` keeps `Eq`: the coordinates are always finite.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(transparent)]
pub struct PreviewTarget(pub [f64; 4]);

impl Eq for PreviewTarget {}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum TurnItemKind {
    UserMessage {
        text: String,
        attachments: Vec<AssetRef>,
        is_steer: bool,
        /// Who sent it when not the user (T3 `createdBy: agent` + `senderThreadId`, or
        /// `scheduledTaskId`); None for a message typed by the user.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        sender: Option<QueuedSender>,
    },
    AssistantMessage {
        text: String,
        streaming: bool,
    },
    Reasoning {
        text: String,
        duration_ms: Option<u64>,
        collapsed: bool,
    },
    ProposedPlan {
        title: String,
        markdown: String,
        approved: Option<bool>,
    },
    TodoList {
        items: Vec<TodoEntry>,
    },
    CommandExecution {
        command_id: String,
        command: String,
        cwd: Option<String>,
        exit_code: Option<i32>,
        duration_ms: Option<u64>,
    },
    FileChange {
        path: String,
        added: u32,
        removed: u32,
        status: String,
    },
    FileSearch {
        query: String,
        matches: u32,
    },
    WebSearch {
        query: String,
        results: u32,
    },
    DynamicTool {
        name: String,
        summary: String,
        status: String,
        /// MCP server that owns the tool, when it is an MCP tool.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        server: Option<String>,
        /// MCP app document (`ui://` resource) rendered in the timeline, when the tool has one.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        app_html: Option<String>,
    },
    Subagent {
        subagent_id: String,
        role: String,
        child_thread_id: Option<String>,
        status: String,
    },
    ApprovalRequest {
        request_id: String,
        title: String,
        command: Option<String>,
        hook_digest: Option<String>,
        subagent_name: Option<String>,
        decision: Option<ApprovalDecision>,
        /// Bot cards: capture shown on the card (`/api/bots/{id}/cards/{request_id}/preview`).
        #[serde(default, skip_serializing_if = "Option::is_none")]
        preview_path: Option<String>,
        /// Bot cards: rectangle `[x, y, width, height]` drawn over the preview, in capture pixels.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        preview_target: Option<PreviewTarget>,
    },
    UserInputRequest {
        request_id: String,
        prompt: String,
        options: Vec<String>,
        answer: Option<String>,
        /// [wave19] Files attached to the answer (T3 `attachmentsByQuestionId`).
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        answer_attachments: Vec<AssetRef>,
        /// T3 `question.multiSelect` ("Select all that apply"): several options can be chosen; the
        /// answer then lists them joined by ", ".
        #[serde(default)]
        multi_select: bool,
        /// T3 `pendingUserInput.questions`: a request that asks several questions at once (header,
        /// option descriptions, `multiSelect`, `minSelections`, `required`, free answer). Empty for a
        /// single question, which `prompt` / `options` / `multi_select` describe.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        questions: Vec<UserInputQuestion>,
        /// Answers by question id once submitted (T3 `answers`): a text, or the checked options.
        #[serde(default, skip_serializing_if = "std::collections::BTreeMap::is_empty")]
        answers: std::collections::BTreeMap<String, UserInputAnswer>,
        /// T3 `pendingUserInput.dismissible` ("Dismiss without answering").
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        dismissible: bool,
    },
    SecretRequest {
        request_id: String,
        label: String,
        delivery: String,
        answered: bool,
        /// T3 `secret_request.reason`: what it is for and where to get it.
        #[serde(default, skip_serializing_if = "String::is_empty")]
        reason: String,
        /// T3 `secret_request.url`: sign-in or setup page, shown as a button.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        url: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        placeholder: Option<String>,
        /// T3 `secret_request.fields`: several values in one card (email + password).
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        fields: Vec<SecretRequestField>,
        /// T3 `secretStatus`: "pending" | "saved" | "declined" | "cancelled".
        #[serde(default = "secret_status_pending")]
        status: String,
    },
    /// EXTRA Fondation: the agent's browser tab needs a person (captcha, password, 2FA code,
    /// dialog). "Take control" opens the stream viewer; "Release control" hands the tab back.
    BrowserIntervention {
        request_id: String,
        tab_id: String,
        url: String,
        title: String,
        /// "captcha" | "password" | "two_factor" | "dialog"
        reasons: Vec<String>,
        /// "pending" | "resolved"
        status: String,
    },
    LinkRequest {
        request_id: String,
        hint: String,
        approved: Option<bool>,
        /// Address the agent asked to link (T3 `LinkRequestItem.url`): "Link <host> to this environment".
        #[serde(default, skip_serializing_if = "Option::is_none")]
        url: Option<String>,
    },
    HandoffRequest {
        request_id: String,
        target_env_id: String,
        status: String,
        /// Machines proposées par la carte T3 ("Machine to continue on").
        #[serde(default)]
        candidates: Vec<HandoffCandidate>,
    },
    FeedbackRequest {
        request_id: String,
        prompt: String,
        response: Option<String>,
        /// Fields of the report the agent wrote (T3 `AgentFeedbackPreview`: Kind, About,
        /// Expected, Happened, Did instead).
        #[serde(default, skip_serializing_if = "Option::is_none")]
        preview: Option<FeedbackPreview>,
        /// Outline of the recent turns sent with "Include the conversation" (T3 `conversationTrace`).
        #[serde(default, skip_serializing_if = "Option::is_none")]
        trace: Option<FeedbackTrace>,
    },
    Checkpoint {
        checkpoint_id: String,
        git_ref: String,
        added: u32,
        removed: u32,
    },
    Compaction {
        tokens_before: u64,
        tokens_after: u64,
        background_fork: bool,
    },
    /// T3 `handoff` item (provider instance change) and T3 `modelSwitch` (same instance, other
    /// model): the latter has `from_provider == to_provider` and differing models.
    Handoff {
        from_provider: String,
        to_provider: String,
        summary: String,
        /// Model before and after the change (T3 `fromModelSelections` / `toModel`).
        #[serde(default, skip_serializing_if = "Option::is_none")]
        from_model: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        to_model: Option<String>,
    },
    Fork {
        source_thread_id: String,
        source_ordinal: u64,
        /// Ligne posée dans le thread source : le fork créé ("Conversation fork" / "Open fork").
        #[serde(default)]
        target_thread_id: Option<String>,
    },
    ThreadCreated {
        initial_branch: Option<String>,
    },
    RunInterruptRequest {
        reason: String,
    },
    RunInterruptResult {
        settled: bool,
    },
    SystemNotice {
        level: String,
        message: String,
    },
    Notification {
        title: String,
        body: String,
    },
    Error {
        code: String,
        message: String,
        /// `usage_limit`: when the provider limit resets (T3 "Usage limit reached. Retry after <time>.").
        #[serde(default, skip_serializing_if = "Option::is_none")]
        reset_at_ms: Option<i64>,
        /// Provider asks the user to verify their account (T3 "Verify Google account").
        #[serde(default, skip_serializing_if = "Option::is_none")]
        verification_url: Option<String>,
        /// Technical detail behind `message` (exit code, last lines of the CLI's stderr), shown
        /// under "Details" in the failure row.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        detail: Option<String>,
        /// Provider instance that ran the failed turn: the thread may have switched since, so
        /// the row names the account that failed, not the current one.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        provider_instance_id: Option<String>,
    },
    HtmlVisual {
        title: String,
        html: String,
        height_px: u32,
    },
    /// T3 `thread_created`: a tool (`t3_thread_launch`, side chat) created another thread.
    /// The row reads "Created thread · <title>" with an "Open chat" button.
    CreatedThread {
        target_thread_id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        title: Option<String>,
        /// The created thread is a side chat of this one.
        #[serde(default)]
        side_chat: bool,
        /// The thread lives on a linked environment (T3 `ScopedThreadRef.environmentId`): the app reads it
        /// through this daemon's link ("Read-only", "On <env> via <this env>"); the daemon creates nothing.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        environment_id: Option<String>,
    },
    /// T3 `workflowOpening`: block that opens a scripted workflow ("Workflow started", phases
    /// with their members, the script behind "Show full script").
    WorkflowOpening {
        workflow: WorkflowOpening,
    },
    /// An item kind from a newer build (a downgraded daemon reading its rows, or an older
    /// client). Shown as a neutral row; its fields are not kept.
    #[serde(other)]
    Unknown,
}

/// T3 `WorkflowOpening` (ReadOnlyThreadTimeline `z1`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkflowOpening {
    pub title: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    /// Right-aligned count, e.g. "3 agents".
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agents: Option<String>,
    #[serde(default)]
    pub phases: Vec<WorkflowPhase>,
    #[serde(default)]
    pub unphased_members: Vec<WorkflowMember>,
    #[serde(default)]
    pub script: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkflowPhase {
    pub title: String,
    pub members: Vec<WorkflowMember>,
}

impl WorkflowPhase {
    /// T3 `settledCount`: members that are no longer pending or running.
    pub fn settled_count(&self) -> usize {
        self.members.iter().filter(|m| m.is_settled()).count()
    }
}

/// One agent of the workflow; a row that opens its thread ("Open <title>").
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkflowMember {
    pub id: String,
    pub title: String,
    /// `pending` | `running` | `waiting` | `completed` | `failed` | `stopped`.
    pub status: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub progress: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub child_thread_id: Option<String>,
}

impl WorkflowMember {
    pub fn is_settled(&self) -> bool {
        !matches!(self.status.as_str(), "pending" | "running" | "waiting")
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TodoEntry {
    pub title: String,
    pub status: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ApprovalDecision {
    ApproveOnce,
    ApproveSession,
    Deny { feedback: Option<String> },
}

/// `text` of the `ResolveProviderRequest` effect for [`ApprovalDecision::ApproveSession`]
/// (`approved` is true for both approvals): adapters that can remember a tool for the session
/// (Claude Code `updatedPermissions`) read it, the others ignore it.
pub const APPROVE_SESSION_TEXT: &str = "approve_session";

/// [wave19] T3 `PROVIDER_SEND_TURN_MAX_ATTACHMENTS`: most files one answer (or turn) may carry.
pub const USER_INPUT_MAX_ATTACHMENTS: usize = 100;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AssetRef {
    pub hash_blake3: String,
    pub filename: String,
    pub mime: String,
    pub size_bytes: u64,
}

// ── Orchestration Commands, Events & Outbox Effects ──

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CommandEnvelope {
    pub idempotency_key: String,
    pub command: OrchestrationCommand,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum OrchestrationCommand {
    CreateProject {
        project_id: String,
        name: String,
        root_path: String,
    },
    UpdateProject {
        project_id: String,
        name: Option<String>,
        default_branch: Option<String>,
        default_provider_instance_id: Option<String>,
        default_runtime_mode: Option<RuntimeMode>,
        setup_script: Option<String>,
        auto_pull: Option<bool>,
        /// T3 moveThreadWorkspace "project-directory" ("Change project folder") : nouveau dossier.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        root_path: Option<String>,
    },
    DeleteProject {
        project_id: String,
    },
    CreateThread {
        thread_id: String,
        project_id: String,
        title: String,
        provider_instance_id: String,
        model_id: Option<String>,
        runtime_mode: RuntimeMode,
        interaction_mode: InteractionMode,
        use_worktree: bool,
        base_branch: Option<String>,
        #[serde(default)]
        parent_thread_id: Option<String>,
        #[serde(default)]
        link_origin: Option<String>,
        #[serde(default)]
        is_side_chat: bool,
    },
    UpdateThread {
        thread_id: String,
        title: Option<String>,
        provider_instance_id: Option<String>,
        model_id: Option<String>,
        runtime_mode: Option<RuntimeMode>,
        interaction_mode: Option<InteractionMode>,
        pinned: Option<bool>,
        group_name: Option<String>,
        /// "Move to project…" (T3) : rattache le thread à un autre projet.
        #[serde(default)]
        project_id: Option<String>,
    },
    DeleteThread {
        thread_id: String,
    },
    ForkThread {
        new_thread_id: String,
        source_thread_id: String,
        up_to_ordinal: Option<u64>,
        title: Option<String>,
    },
    /// "Edit from here" (T3) : supprime de la timeline tous les éléments dont l'ordinal est
    /// `>= from_ordinal` et oublie la session provider (le tour suivant repart du contexte tronqué).
    TruncateThread {
        thread_id: String,
        from_ordinal: u64,
    },
    SnoozeThread {
        thread_id: String,
        snoozed_until_ms: Option<i64>,
    },
    SendTurn {
        thread_id: String,
        run_id: String,
        text: String,
        attachments: Vec<AssetRef>,
        model_id: Option<String>,
        provider_instance_id: Option<String>,
        runtime_mode: Option<RuntimeMode>,
        interaction_mode: Option<InteractionMode>,
        /// T3 model selection options sent with the turn (Effort, Thinking).
        #[serde(default, skip_serializing_if = "Option::is_none")]
        model_options: Option<TurnModelOptions>,
        /// Who sends it when not the user (agent thread, automation, the app).
        #[serde(default, skip_serializing_if = "Option::is_none")]
        sender: Option<QueuedSender>,
    },
    QueueTurn {
        thread_id: String,
        run_id: String,
        text: String,
        attachments: Vec<AssetRef>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        sender: Option<QueuedSender>,
    },
    SteerRun {
        thread_id: String,
        steer_id: String,
        text: String,
        decline_pending_request: bool,
    },
    CancelRun {
        thread_id: String,
        reason: String,
    },
    RespondApproval {
        thread_id: String,
        request_id: String,
        decision: ApprovalDecision,
    },
    RespondUserInput {
        thread_id: String,
        request_id: String,
        answer: String,
        /// [wave19] T3 `attachmentsByQuestionId`: files attached to the custom answer (at most
        /// `USER_INPUT_MAX_ATTACHMENTS`).
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        attachments: Vec<AssetRef>,
        /// T3 `answers`: answers by question id for a request with `questions`. `answer` is then
        /// ignored (the daemon writes the text the agent reads).
        #[serde(default, skip_serializing_if = "std::collections::BTreeMap::is_empty")]
        answers: std::collections::BTreeMap<String, UserInputAnswer>,
    },
    /// T3 "Dismiss without answering": closes a dismissible question, the agent reads that the user
    /// declined to answer.
    DismissUserInput {
        thread_id: String,
        request_id: String,
    },
    RespondSecret {
        thread_id: String,
        request_id: String,
        /// Actual secret is delivered out-of-band / via temp file; never persisted in event log.
        delivered_via: String,
    },
    RespondFeedback {
        thread_id: String,
        request_id: String,
        response: String,
    },
    ApprovePlan {
        thread_id: String,
        item_id: String,
        approved: bool,
        feedback: Option<String>,
    },
    TriggerCompaction {
        thread_id: String,
        fork_session_id: String,
    },
    /// Ignored unless the thread is still `Compacting`: the thread returns to the state it had
    /// before the compaction (`Compacting::resume_state`, `Idle` when unknown).
    CompactionCompleted {
        thread_id: String,
        tokens_before: u64,
        tokens_after: u64,
        background_fork: bool,
    },
    /// The compaction of `thread_id` could not run: the thread returns to the state it had before
    /// it (`Compacting::resume_state`, `Idle` when unknown) and the timeline gets a warning notice
    /// with `message`. Ignored unless the thread is still `Compacting`.
    CompactionFailed {
        thread_id: String,
        message: String,
    },
    /// A bot's home thread is refused when `settled` is true (delete the bot instead).
    SettleThread {
        thread_id: String,
        settled: bool,
    },
    /// T3 `thread.archive` / `thread.unarchive`. A working thread is refused: interrupt it first.
    /// A bot's home thread is refused when `archived` is true (delete the bot instead).
    ArchiveThread {
        thread_id: String,
        archived: bool,
    },
    /// Bot deletion archives the bot's home thread and every other thread of its `prj_bot_<id>`
    /// project, so the project can be deleted afterwards. Built by the daemon only: no client can
    /// send it, so `/api/dispatch` and MCP cannot use it to get past the `ArchiveThread` guard.
    #[serde(skip_deserializing)]
    ArchiveBotHomeThread {
        thread_id: String,
    },
    /// [threads-A] T3 `thread.move` (Arrange threads): `section` is "pinned" or "active";
    /// `thread_ids` lists that section top to bottom and each gets its rank.
    ReorderThreads {
        section: String,
        thread_ids: Vec<String>,
    },
    /// [threads-A] T3 `thread.auto-settle.set`: `disabled` = "Never", false = "Follow settings".
    SetThreadAutoSettle {
        thread_id: String,
        disabled: bool,
    },
    /// T3 `thread.auto-settle` (internal, sent by the daemon's auto-settle ticker): settles an
    /// inactive thread, or a merged one (T3 "Auto-settle merged threads", `merged_at_ms` set).
    /// Rejected when the thread changed since the scan (`snapshot_updated_at_ms`) or is no longer
    /// eligible, so a user action always wins over the ticker.
    AutoSettleThread {
        thread_id: String,
        /// T3 `snapshotAt`: when the ticker judged the thread eligible.
        snapshot_at_ms: i64,
        snapshot_updated_at_ms: i64,
        after_ms: i64,
        /// Set when the thread is settled because its pull request merged or it was merged back:
        /// the inactivity delay does not apply (`fondation_orchestrator::merge_settle_eligibility`).
        #[serde(default, skip_serializing_if = "Option::is_none")]
        merged_at_ms: Option<i64>,
    },
    RollbackCheckpoint {
        thread_id: String,
        checkpoint_id: String,
        provider_can_rollback: bool,
    },
    /// Sent by the runtime once the files of a checkpoint revert are back on disk (T3 checkpoint
    /// revert): the timeline loses every item from `truncate_from` on (absent when nothing follows
    /// the checkpoint), the diff counters take the restored values and the provider session is
    /// dropped, so the next turn replays the remaining context and the agent forgets the
    /// reverted turns.
    CheckpointRestored {
        thread_id: String,
        checkpoint_id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        truncate_from: Option<u64>,
        added: u32,
        removed: u32,
    },
    /// A thread worktree folder moved (migration of worktrees out of the repository): every
    /// thread bound to `from_path`, or to a folder below it, follows. Their provider session was
    /// opened in the old folder, so it is dropped and the next turn replays the context.
    WorktreeRelocated {
        from_path: String,
        to_path: String,
    },
    DelegateSubagent {
        parent_thread_id: String,
        child_thread_id: String,
        role: String,
        prompt: String,
        provider_instance_id: String,
        model_id: Option<String>,
        use_worktree: bool,
    },
    WorktreeBound {
        thread_id: String,
        branch: String,
        worktree_path: String,
    },
    ProviderSessionBound {
        thread_id: String,
        session_id: String,
    },
    // Internal feedback commands from EffectWorker:
    ProviderTurnStarted {
        thread_id: String,
        run_id: String,
    },
    ProviderSteerDelivered {
        thread_id: String,
        steer_id: String,
    },
    /// The daemon could not hand steer `steer_id` to the provider (process gone, adapter without
    /// mid-turn input). The steer leaves the run's pending steers and becomes the next queued
    /// turn (front of the queue), so the message is never lost. Its text comes from the run
    /// state, or from `text` when the run already ended and forgot it. Ignored when the steer was
    /// delivered or is unknown and `text` is empty.
    SteerUndelivered {
        thread_id: String,
        steer_id: String,
        #[serde(default, skip_serializing_if = "String::is_empty")]
        text: String,
    },
    ProviderItemUpserted {
        item: TurnItem,
    },
    ProviderRequestOpened {
        thread_id: String,
        run_id: String,
        item: TurnItem,
    },
    ProviderTurnCompleted {
        thread_id: String,
        run_id: String,
    },
    ProviderUsageLimited {
        thread_id: String,
        run_id: String,
        reset_at_ms: i64,
        auto_resume: bool,
    },
    ProviderTurnFailed {
        thread_id: String,
        run_id: String,
        code: String,
        message: String,
        /// Technical detail (exit code, stderr tail) for the failure row's "Details".
        #[serde(default, skip_serializing_if = "Option::is_none")]
        detail: Option<String>,
    },
    CheckpointCaptured {
        thread_id: String,
        run_id: String,
        checkpoint_id: String,
        git_ref: String,
        added: u32,
        removed: u32,
    },
    /// A command from a newer client. Refused with `unsupported_command`, never ignored.
    #[serde(other)]
    Unsupported,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
#[allow(clippy::large_enum_variant)] // Wire enum: boxing would churn every match site.
pub enum DomainEvent {
    ProjectUpserted(Project),
    ProjectDeleted {
        project_id: String,
    },
    ThreadUpserted(ThreadSummary),
    ThreadDeleted {
        thread_id: String,
    },
    TurnItemUpserted(TurnItem),
    ContextHandoffCreated {
        thread_id: String,
        from_provider: String,
        to_provider: String,
        summary: String,
    },
    CheckpointRollbackCommitted {
        thread_id: String,
        checkpoint_id: String,
    },
    /// Les éléments d'ordinal `>= from_ordinal` ont été retirés de la timeline.
    ThreadTruncated {
        thread_id: String,
        from_ordinal: u64,
    },
    TurnQueued {
        thread_id: String,
        queued: QueuedTurn,
        /// The turn goes first in the queue instead of last (an undelivered steer: it was sent
        /// before anything queued after it ran).
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        front: bool,
    },
    TurnQueuePopped {
        thread_id: String,
        run_id: String,
    },
    SettingsUpdated(ServerSettings),
    /// A bot changed status. Pushed live with sequence 0, never stored in the event log.
    #[serde(rename = "bot.updated")]
    BotUpdated {
        bot_id: String,
        status: String,
        status_reason: Option<String>,
    },
    /// A new bot journal entry. Pushed live with sequence 0, never stored in the event log.
    #[serde(rename = "bot.journal")]
    BotJournal {
        bot_id: String,
        entry: serde_json::Value,
    },
    /// Global bot stop switched. Pushed live with sequence 0, never stored in the event log.
    #[serde(rename = "bots.stopped")]
    BotsStopped {
        stopped: bool,
    },
    /// The bot that drives the screen now (`screenHolder` of `GET /api/bots`), or none.
    /// Pushed live with sequence 0, never stored in the event log.
    #[serde(rename = "bots.screen")]
    BotsScreen {
        bot_id: Option<String>,
    },
    /// A bot was deleted: clients drop it. Pushed live with sequence 0, never stored in the
    /// event log.
    #[serde(rename = "bot.deleted")]
    BotDeleted {
        bot_id: String,
    },
    /// An event from a newer peer. Clients and the projector skip it.
    #[serde(other)]
    Unknown,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum OutboxEffect {
    EnsureWorktree {
        thread_id: String,
        project_root: String,
        base_branch: Option<String>,
    },
    StartProviderTurn {
        thread_id: String,
        run_id: String,
        provider_instance_id: String,
        model_id: Option<String>,
        provider_session_id: Option<String>,
        runtime_mode: RuntimeMode,
        interaction_mode: InteractionMode,
        text: String,
        attachments: Vec<AssetRef>,
        handoff_context: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        model_options: Option<TurnModelOptions>,
    },
    DeliverSteer {
        thread_id: String,
        run_id: String,
        steer_id: String,
        text: String,
    },
    CancelProviderTurn {
        thread_id: String,
        run_id: String,
    },
    ResolveProviderRequest {
        thread_id: String,
        request_id: String,
        approved: bool,
        text: Option<String>,
        /// Answers by question id of a `UserInputRequest` with `questions`, for adapters that hand
        /// the provider structured answers (Claude `AskUserQuestion`); `text` is the same answers
        /// formatted for the agent. Empty for anything else.
        #[serde(default, skip_serializing_if = "std::collections::BTreeMap::is_empty")]
        answers: std::collections::BTreeMap<String, UserInputAnswer>,
    },
    CaptureCheckpoint {
        thread_id: String,
        run_id: String,
    },
    RestoreCheckpoint {
        thread_id: String,
        checkpoint_id: String,
    },
    RunCompaction {
        thread_id: String,
        fork_session_id: String,
    },
    DrainTurnQueue {
        thread_id: String,
    },
    /// An effect written by a newer build. Skipped, never retried.
    #[serde(other)]
    Unknown,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CommandReceipt {
    pub idempotency_key: String,
    pub committed_seq: u64,
    pub thread_id: Option<String>,
}

// ── Bounded Timeline Pagination with Gaps ──

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TimelinePage {
    pub thread: ThreadSummary,
    pub items: Vec<TurnItem>,
    pub has_earlier: bool,
    pub gap_before_ordinal: Option<u64>,
    pub total_items: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ShellSnapshot {
    pub environment: EnvironmentDescriptor,
    pub projects: Vec<Project>,
    pub active_threads: Vec<ThreadSummary>,
    pub settled_count: u64,
    pub cursor_seq: u64,
}

// ── Filesystem, Git, PR, Issue, Device, Preview, Diagnostics DTOs ──

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FileEntry {
    pub name: String,
    pub path: String,
    pub is_dir: bool,
    pub size_bytes: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FileContent {
    pub path: String,
    pub content: String,
    pub size_bytes: u64,
    pub is_binary: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ContentSearchMatch {
    pub path: String,
    pub line_number: u32,
    pub line_text: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GitStatusInfo {
    pub is_repo: bool,
    pub branch: Option<String>,
    pub dirty_files: usize,
    pub ahead: u32,
    pub behind: u32,
    pub push_hooks: Option<PushHookInfo>,
    /// The current branch tracks an upstream (T3 `hasUpstream`).
    #[serde(default)]
    pub has_upstream: bool,
    /// The repository has at least one remote (T3 `hasPrimaryRemote`).
    #[serde(default)]
    pub has_remote: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PushHookInfo {
    pub digest: String,
    pub hooks: Vec<String>,
    pub approved: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GitBranchRef {
    pub name: String,
    pub is_current: bool,
    pub is_remote: bool,
    /// Worktree where this branch is checked out (git `%(worktreepath)`), if any.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub worktree_path: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GitCommitInfo {
    pub sha: String,
    pub short_sha: String,
    pub message: String,
    pub author: String,
    pub relative_time: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorktreeInfo {
    pub path: String,
    pub branch: Option<String>,
    pub head_sha: String,
    pub is_main: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PullRequestSummary {
    pub number: u64,
    pub title: String,
    pub state: String,
    pub author: String,
    pub head_ref: String,
    pub base_ref: String,
    pub url: String,
    pub is_draft: bool,
    pub review_decision: Option<String>,
    pub additions: u32,
    pub deletions: u32,
    pub updated_at: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PrCheckRun {
    pub name: String,
    pub status: String,
    pub conclusion: Option<String>,
    pub details_url: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PrComment {
    pub author: String,
    pub body: String,
    pub created_at: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PullRequestDetail {
    pub summary: PullRequestSummary,
    pub body: String,
    pub checks: Vec<PrCheckRun>,
    pub comments: Vec<PrComment>,
    /// Tête de la PR (`headRefOid`) : le client la renvoie pour une fusion gardée.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub head_sha: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct IssueSummary {
    pub number: u64,
    pub title: String,
    pub state: String,
    pub author: String,
    pub labels: Vec<String>,
    pub url: String,
    pub updated_at: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DeviceInfo {
    pub id: String,
    pub name: String,
    pub platform: String, // "ios" | "android"
    pub runtime: String,
    pub state: String, // "Booted" | "Shutdown"
    pub is_available: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PreviewTabInfo {
    pub tab_id: String,
    pub url: String,
    pub title: String,
    pub width: u32,
    pub height: u32,
    pub appearance: String,
    /// T3 `PreviewSessionSnapshot.headless`: the daemon runs this tab in headless Chromium and
    /// clients watch it through `/api/preview-stream`.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub headless: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub thread_id: Option<String>,
}

/// One input of a multi-value secret card (T3 `OrchestrationV2SecretRequestField`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SecretRequestField {
    pub name: String,
    pub label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub placeholder: Option<String>,
    /// `false` shows what the user types, such as an email.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub secret: Option<bool>,
}

fn secret_status_pending() -> String {
    "pending".into()
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReviewComment {
    pub id: String,
    pub thread_id: String,
    pub file_path: String,
    pub line: Option<u32>,
    pub body: String,
    pub resolved: bool,
    pub created_at_ms: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DiagnosticsReport {
    pub environment_id: String,
    pub rss_kb: u64,
    pub db_size_bytes: u64,
    pub total_events: u64,
    pub total_threads: u64,
    pub active_threads: u64,
    pub settled_threads: u64,
    pub open_terminals: usize,
    pub active_schedules: usize,
    pub uptime_secs: u64,
    /// Stored rows the daemon skipped because it could not decode them (0 when healthy).
    #[serde(default)]
    pub undecodable_rows: u64,
}

// ── Diff & Terminal Grid Types ──

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DiffFile {
    pub path: String,
    pub status: String,
    pub added: u32,
    pub removed: u32,
    pub hunks: Vec<DiffHunk>,
    /// Ancien chemin d'un fichier renommé (git `rename from`, GitHub `previous_filename`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub previous_path: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DiffHunk {
    pub header: String,
    pub lines: Vec<DiffLine>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DiffLine {
    pub kind: DiffLineKind,
    pub old_line: Option<u32>,
    pub new_line: Option<u32>,
    pub content: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DiffLineKind {
    Context,
    Add,
    Del,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DirtyRow {
    pub row: u16,
    pub text: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TerminalSnapshot {
    pub terminal_id: String,
    pub cols: u16,
    pub rows: u16,
    pub cursor_row: u16,
    pub cursor_col: u16,
    pub lines: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SearchHit {
    pub thread_id: String,
    pub thread_title: String,
    pub ordinal: u64,
    pub snippet: String,
    pub score_millis: u32,
    /// Auteur du passage : `user` ou `agent` (T3 « You: » / « Agent: »), absent sinon.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source: Option<String>,
}

// ── Binary & JSON Wire Protocol (rmp-serde + zstd / JSON) ──

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WireFrame {
    pub protocol_version: u16,
    pub request_id: Option<u64>,
    pub payload: FramePayload,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "frame", rename_all = "snake_case")]
pub enum FramePayload {
    Hello {
        client_name: String,
        protocol_version: u16,
        resume_seq: Option<u64>,
    },
    Welcome {
        environment: EnvironmentDescriptor,
        #[serde(deserialize_with = "lenient_scopes")]
        granted_scopes: Vec<AuthScope>,
    },
    Dispatch {
        envelope: CommandEnvelope,
    },
    Receipt {
        receipt: CommandReceipt,
    },
    GetShell,
    Shell {
        snapshot: ShellSnapshot,
    },
    GetThreadPage {
        thread_id: String,
        before_ordinal: Option<u64>,
        limit: u32,
    },
    ThreadPage {
        page: TimelinePage,
    },
    GetDiff {
        thread_id: String,
    },
    Diff {
        files: Vec<DiffFile>,
    },
    Search {
        query: String,
        limit: u32,
    },
    SearchResults {
        hits: Vec<SearchHit>,
    },
    SubscribeCommandOutput {
        command_id: String,
    },
    CommandOutputChunk {
        command_id: String,
        seq: u64,
        data: Vec<u8>,
    },
    TerminalOpen {
        terminal_id: String,
        cwd: String,
        cols: u16,
        rows: u16,
    },
    TerminalInput {
        terminal_id: String,
        data: Vec<u8>,
    },
    TerminalResize {
        terminal_id: String,
        cols: u16,
        rows: u16,
    },
    TerminalClose {
        terminal_id: String,
    },
    GetTerminalSnapshot {
        terminal_id: String,
    },
    TerminalSnapshotData {
        snapshot: TerminalSnapshot,
    },
    TerminalGridDiff {
        terminal_id: String,
        cols: u16,
        rows: u16,
        cursor_row: u16,
        cursor_col: u16,
        dirty_rows: Vec<DirtyRow>,
    },
    EventDelta {
        seq: u64,
        event: DomainEvent,
    },
    /// Text appended to a streaming assistant reply (`AssistantMessage { streaming: true }`),
    /// sent instead of the whole item to a client that asked for it (`?stream_deltas=1` on
    /// `/ws` or `/ws-json`). The client holds the first `offset` bytes (UTF-8) of the text and
    /// appends `text`; the text is then `len` bytes long. `version` counts the appends since the
    /// last whole snapshot of the item on this connection (1, 2, ...): a client that did not see
    /// the previous one, or holds another length, has a gap and asks for `StreamResync`. A whole
    /// item (`EventDelta`) still comes first, periodically, and always for the final text.
    StreamAppend {
        seq: u64,
        thread_id: String,
        item_id: String,
        run_id: String,
        ordinal: u64,
        updated_at_ms: i64,
        offset: u64,
        text: String,
        len: u64,
        version: u64,
    },
    /// Client to daemon: send the next snapshot of this item whole (a gap in `StreamAppend`).
    StreamResync {
        item_id: String,
    },
    Error {
        code: String,
        message: String,
    },
    Ping {
        nonce: u64,
    },
    Pong {
        nonce: u64,
    },
    /// A frame from a newer peer that this build does not know. The daemon answers a request
    /// with `unsupported_frame`; a client skips a push.
    #[serde(other)]
    Unknown,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn provider_appearance_normalizes_and_round_trips() {
        let a = ProviderAppearance {
            accent_color: Some("05980C".into()),
            badge_label: Some(" pro x ".into()),
            font_design: Some("Rounded".into()),
            font_weight: Some("heavy".into()),
        }
        .normalized();
        assert_eq!(a.accent_color.as_deref(), Some("#05980c"));
        assert_eq!(a.badge_label.as_deref(), Some("pro"));
        assert_eq!(a.font_design.as_deref(), Some("rounded"));
        assert_eq!(a.font_weight, None);
        assert_eq!(normalize_hex_color("#abc").as_deref(), Some("#aabbcc"));
        assert_eq!(normalize_hex_color("#12345g"), None);
        assert_eq!(provider_initials("Claude Augura"), "CA");
        assert_eq!(provider_initials("Perso"), "PE");
        assert_eq!(provider_initials(""), "?");
        // Old rows without appearance still parse; the fields sit flat in the JSON (T3 shape).
        let old: ProviderInstanceConfig = serde_json::from_str(
            r#"{"instance_id":"c","label":"C","driver_kind":"claude","binary_path":null,"enabled":true}"#,
        )
        .unwrap();
        assert_eq!(old.appearance, ProviderAppearance::default());
        let cfg = ProviderInstanceConfig {
            appearance: a,
            ..old
        };
        let v = serde_json::to_value(&cfg).unwrap();
        assert_eq!(v["accent_color"], "#05980c");
        assert_eq!(
            serde_json::from_value::<ProviderInstanceConfig>(v).unwrap(),
            cfg
        );
    }

    #[test]
    fn mcp_oauth_client_secret_is_redacted_and_kept_on_save() {
        let stored: McpServerConfig = serde_json::from_value(serde_json::json!({
            "name": "docs", "transport": "http", "command_or_url": "https://x/mcp",
            "oauth": {"client_id": "abc", "client_secret": "shh", "issuer": "https://auth.x"}
        }))
        .unwrap();
        let shown = stored.redacted();
        let o = shown.oauth.clone().unwrap();
        assert_eq!(o.client_secret, "");
        assert!(o.client_secret_saved);
        assert!(!serde_json::to_string(&shown).unwrap().contains("shh"));
        let mut incoming = shown.clone();
        incoming.keep_secrets_from(&stored);
        assert_eq!(incoming.oauth.as_ref().unwrap().client_secret, "shh");
        assert!(!incoming.oauth.as_ref().unwrap().client_secret_saved);
        // A new client ID drops the old secret.
        let mut other = shown;
        other.oauth.as_mut().unwrap().client_id = "new".into();
        other.keep_secrets_from(&stored);
        assert_eq!(other.oauth.unwrap().client_secret, "");
    }

    #[test]
    fn mcp_secret_values_are_redacted_and_kept_on_save() {
        let stored: McpServerConfig = serde_json::from_value(serde_json::json!({
            "name": "docs", "transport": "http", "command_or_url": "https://x",
            "headers": {"Authorization": "Bearer s3", "X-Team": "a"},
            "secret_keys": ["Authorization"]
        }))
        .unwrap();
        let shown = stored.redacted();
        assert_eq!(shown.headers["Authorization"], "");
        assert_eq!(shown.headers["X-Team"], "a");
        let mut incoming = shown.clone();
        incoming.headers.insert("X-Team".into(), "b".into());
        incoming.keep_secrets_from(&stored);
        assert_eq!(incoming.headers["Authorization"], "Bearer s3");
        assert_eq!(incoming.headers["X-Team"], "b");
        // Old rows without the new fields still decode.
        let old: McpServerConfig = serde_json::from_str(
            r#"{"name":"a","transport":"stdio","command_or_url":"npx","args":[],"enabled":true}"#,
        )
        .unwrap();
        assert!(old.headers.is_empty() && old.secret_keys.is_empty());
    }

    #[test]
    fn wire_frame_roundtrip_and_compression() {
        let frame = WireFrame {
            protocol_version: PROTOCOL_VERSION,
            request_id: Some(42),
            payload: FramePayload::SearchResults {
                hits: (0..25)
                    .map(|i| SearchHit {
                        thread_id: format!("thr_{i}"),
                        thread_title: "Refactor QUIC reconnect".into(),
                        ordinal: i,
                        snippet: "Verified 0-RTT connection migration across Wi-Fi and 5G".into(),
                        score_millis: 980,
                        source: Some("agent".into()),
                    })
                    .collect(),
            },
        };
        let encoded = frame.encode().expect("encode");
        assert_eq!(encoded[0], FLAG_ZSTD);
        let decoded = WireFrame::decode(&encoded).expect("decode");
        assert_eq!(frame, decoded);
    }

    #[test]
    fn capability_clamp_never_emulates_unsupported_mode() {
        let caps = ProviderCapabilities {
            supported_runtime_modes: vec![RuntimeMode::Supervised, RuntimeMode::Auto],
            ..Default::default()
        };
        assert_eq!(
            caps.clamp_runtime_mode(RuntimeMode::FullAccess, None),
            RuntimeMode::Supervised
        );
        assert_eq!(
            caps.clamp_runtime_mode(RuntimeMode::Auto, Some(RuntimeMode::AutoAcceptEdits)),
            RuntimeMode::Supervised
        );
        assert_eq!(
            caps.clamp_runtime_mode(RuntimeMode::Auto, Some(RuntimeMode::FullAccess)),
            RuntimeMode::Auto
        );
    }
}

#[cfg(test)]
mod user_input_questions_tests {
    use super::*;
    use std::collections::BTreeMap;

    fn q(id: &str, multi: bool) -> UserInputQuestion {
        UserInputQuestion {
            id: id.into(),
            question: format!("{id}?"),
            options: ["A", "B", "C"]
                .iter()
                .map(|l| UserInputOption {
                    label: (*l).into(),
                    ..Default::default()
                })
                .collect(),
            multi_select: multi,
            ..Default::default()
        }
    }

    fn answers(v: &[(&str, UserInputAnswer)]) -> BTreeMap<String, UserInputAnswer> {
        v.iter()
            .map(|(k, a)| ((*k).to_string(), a.clone()))
            .collect()
    }

    /// T3 `buildPendingUserInputAnswers` : choix multiple, minimum, choix simple, texte libre.
    #[test]
    fn answers_follow_t3_rules() {
        let mut multi = q("m", true);
        multi.min_selections = Some(2);
        let single = q("s", false);
        let qs = vec![multi.clone(), single.clone()];
        let ch = |v: &[&str]| UserInputAnswer::Choices(v.iter().map(|s| s.to_string()).collect());
        let txt = |s: &str| UserInputAnswer::Text(s.into());
        assert!(
            validate_user_input_answers(&qs, &answers(&[("m", ch(&["A", "B"])), ("s", txt("C"))]))
                .is_ok()
        );
        assert_eq!(
            validate_user_input_answers(&qs, &answers(&[("m", ch(&["A"])), ("s", txt("C"))])),
            Err(UserInputAnswerError::TooFewSelections {
                question_id: "m".into(),
                min: 2
            })
        );
        assert_eq!(
            validate_user_input_answers(&qs, &answers(&[("m", ch(&["A", "Z"])), ("s", txt("C"))])),
            Err(UserInputAnswerError::Invalid("m".into()))
        );
        assert_eq!(
            validate_user_input_answers(
                &qs,
                &answers(&[("m", ch(&["A", "B"])), ("s", ch(&["A", "B"]))])
            ),
            Err(UserInputAnswerError::NotMultiple("s".into()))
        );
        assert_eq!(
            validate_user_input_answers(&qs, &answers(&[("m", ch(&["A", "B"]))])),
            Err(UserInputAnswerError::Missing("s".into()))
        );
        assert_eq!(
            validate_user_input_answers(
                &qs,
                &answers(&[("m", ch(&["A", "B"])), ("s", txt("C")), ("x", txt("?"))])
            ),
            Err(UserInputAnswerError::Unknown("x".into()))
        );
        // Texte libre accepté par défaut, refusé quand allowCustomAnswer = false.
        assert!(
            validate_user_input_answers(
                std::slice::from_ref(&single),
                &answers(&[("s", txt("Autre chose"))])
            )
            .is_ok()
        );
        let mut closed = single.clone();
        closed.allow_custom_answer = Some(false);
        assert!(
            validate_user_input_answers(&[closed], &answers(&[("s", txt("Autre chose"))])).is_err()
        );
        // Ne rien cocher répond "aucune" sauf si un choix est requis ; une question facultative peut manquer.
        let plain_multi = q("p", true);
        assert!(
            validate_user_input_answers(
                std::slice::from_ref(&plain_multi),
                &answers(&[("p", ch(&[]))])
            )
            .is_ok()
        );
        let mut required = plain_multi.clone();
        required.required = Some(true);
        assert!(validate_user_input_answers(&[required], &answers(&[("p", ch(&[]))])).is_err());
        let mut optional = single;
        optional.required = Some(false);
        assert!(validate_user_input_answers(&[optional], &BTreeMap::new()).is_ok());
    }

    #[test]
    fn agent_text_lists_one_block_per_question_and_answers_roundtrip() {
        let qs = vec![q("m", true), q("s", false)];
        let a = answers(&[
            ("m", UserInputAnswer::Choices(vec![])),
            ("s", UserInputAnswer::Text("B".into())),
        ]);
        assert_eq!(
            format_user_input_answers(&qs, &a),
            "m?\nNone selected\n\ns?\nB"
        );
        let json = serde_json::to_value(&a).unwrap();
        assert_eq!(json, serde_json::json!({"m": [], "s": "B"}));
        assert_eq!(
            serde_json::from_value::<BTreeMap<String, UserInputAnswer>>(json).unwrap(),
            a
        );
        // Une ancienne demande à une question se relit sans `questions`.
        let old = r#"{"type":"user_input_request","request_id":"a","prompt":"p","options":["x"],"answer":null}"#;
        match serde_json::from_str::<TurnItemKind>(old).unwrap() {
            TurnItemKind::UserInputRequest {
                questions,
                answers,
                dismissible,
                ..
            } => {
                assert!(questions.is_empty() && answers.is_empty() && !dismissible)
            }
            other => panic!("{other:?}"),
        }
    }
}

#[cfg(test)]
mod bots_protocol_tests {
    use super::*;

    #[test]
    fn approval_request_preview_fields_round_trip() {
        let old = serde_json::json!({
            "type": "approval_request",
            "request_id": "r1",
            "title": "Run",
            "command": "ls",
            "hook_digest": null,
            "subagent_name": null,
            "decision": null,
        });
        let kind: TurnItemKind = serde_json::from_value(old).unwrap();
        let TurnItemKind::ApprovalRequest {
            preview_path,
            preview_target,
            ..
        } = &kind
        else {
            panic!("not an approval request");
        };
        assert!(preview_path.is_none());
        assert!(preview_target.is_none());
        let out = serde_json::to_value(&kind).unwrap();
        assert!(out.get("preview_path").is_none());
        assert!(out.get("preview_target").is_none());

        let with = TurnItemKind::ApprovalRequest {
            request_id: "botreq_1".into(),
            title: "Click".into(),
            command: Some("click Save".into()),
            hook_digest: None,
            subagent_name: Some("Scout".into()),
            decision: None,
            preview_path: Some("/api/bots/bot_a/cards/botreq_1/preview".into()),
            preview_target: Some(PreviewTarget([1.0, 2.5, 40.0, 40.0])),
        };
        let json = serde_json::to_value(&with).unwrap();
        assert_eq!(
            json["preview_path"],
            "/api/bots/bot_a/cards/botreq_1/preview"
        );
        assert_eq!(
            json["preview_target"],
            serde_json::json!([1.0, 2.5, 40.0, 40.0])
        );
        let back: TurnItemKind = serde_json::from_value(json).unwrap();
        assert_eq!(back, with);
    }

    #[test]
    fn bot_events_serialize_with_dotted_types() {
        let updated = serde_json::to_value(DomainEvent::BotUpdated {
            bot_id: "bot_a".into(),
            status: "working".into(),
            status_reason: None,
        })
        .unwrap();
        assert_eq!(updated["type"], "bot.updated");
        assert_eq!(updated["bot_id"], "bot_a");
        assert_eq!(updated["status"], "working");
        let journal = serde_json::to_value(DomainEvent::BotJournal {
            bot_id: "bot_a".into(),
            entry: serde_json::json!({"tool": "click"}),
        })
        .unwrap();
        assert_eq!(journal["type"], "bot.journal");
        assert_eq!(journal["entry"]["tool"], "click");
        let stopped = serde_json::to_value(DomainEvent::BotsStopped { stopped: true }).unwrap();
        assert_eq!(stopped["type"], "bots.stopped");
        assert_eq!(stopped["stopped"], true);
        let back: DomainEvent = serde_json::from_value(stopped).unwrap();
        assert_eq!(back, DomainEvent::BotsStopped { stopped: true });
        let screen = serde_json::to_value(DomainEvent::BotsScreen {
            bot_id: Some("bot_a".into()),
        })
        .unwrap();
        assert_eq!(screen["type"], "bots.screen");
        assert_eq!(screen["bot_id"], "bot_a");
        let free = serde_json::to_value(DomainEvent::BotsScreen { bot_id: None }).unwrap();
        assert!(free["bot_id"].is_null());
        let deleted = serde_json::to_value(DomainEvent::BotDeleted {
            bot_id: "bot_a".into(),
        })
        .unwrap();
        assert_eq!(
            deleted,
            serde_json::json!({"type": "bot.deleted", "bot_id": "bot_a"})
        );
    }

    /// A `Compacting` row written before `resume_state`, and a queued turn event before `front`,
    /// still decode, and write back the same JSON (older apps read what newer daemons write).
    #[test]
    fn compaction_resume_state_and_queue_front_are_optional_on_the_wire() {
        let old = serde_json::json!({
            "kind": "compacting", "run_id": "c", "fork_session_id": "f", "started_at_ms": 1
        });
        let st: RunState = serde_json::from_value(old.clone()).unwrap();
        assert!(matches!(
            st,
            RunState::Compacting {
                resume_state: None,
                ..
            }
        ));
        assert_eq!(serde_json::to_value(&st).unwrap(), old);
        let with_resume = RunState::Compacting {
            run_id: "c".into(),
            fork_session_id: "f".into(),
            started_at_ms: 1,
            resume_state: Some(Box::new(RunState::Completed {
                run_id: "r".into(),
                duration_ms: 5,
            })),
        };
        let bytes = rmp_serde::to_vec_named(&with_resume).unwrap();
        assert_eq!(
            rmp_serde::from_slice::<RunState>(&bytes).unwrap(),
            with_resume
        );

        let ev = serde_json::json!({
            "type": "turn_queued", "thread_id": "t",
            "queued": {"run_id": "r", "text": "x", "attachments": [], "queued_at_ms": 1}
        });
        let decoded: DomainEvent = serde_json::from_value(ev).unwrap();
        assert!(matches!(
            decoded,
            DomainEvent::TurnQueued { front: false, .. }
        ));
        assert!(
            serde_json::to_value(&decoded)
                .unwrap()
                .get("front")
                .is_none()
        );
        let cmd =
            serde_json::json!({"type": "steer_undelivered", "thread_id": "t", "steer_id": "s"});
        assert!(matches!(
            serde_json::from_value::<OrchestrationCommand>(cmd).unwrap(),
            OrchestrationCommand::SteerUndelivered { text, .. } if text.is_empty()
        ));
    }

    /// Enums read back from stored rows fall back instead of failing the whole row.
    #[test]
    fn unknown_stored_enum_values_fall_back() {
        let st: RunState =
            serde_json::from_value(serde_json::json!({"kind": "teleporting", "run_id": "r"}))
                .unwrap();
        assert_eq!(st, RunState::Idle);
        let st: RunState = rmp_serde::from_slice(
            &rmp_serde::to_vec_named(&serde_json::json!({"kind": "x"})).unwrap(),
        )
        .unwrap();
        assert_eq!(st, RunState::Idle);
        assert_eq!(
            serde_json::from_value::<RuntimeMode>(serde_json::json!("yolo")).unwrap(),
            RuntimeMode::Supervised
        );
        assert_eq!(
            serde_json::from_value::<InteractionMode>(serde_json::json!("teach")).unwrap(),
            InteractionMode::Default
        );
        // The wire form of known values does not change (msgpack rows included).
        for m in [InteractionMode::Default, InteractionMode::Plan] {
            let b = rmp_serde::to_vec_named(&m).unwrap();
            assert_eq!(rmp_serde::from_slice::<InteractionMode>(&b).unwrap(), m);
        }
        for m in [
            RuntimeMode::Supervised,
            RuntimeMode::AutoAcceptEdits,
            RuntimeMode::Auto,
            RuntimeMode::FullAccess,
        ] {
            let b = rmp_serde::to_vec(&m).unwrap();
            assert_eq!(rmp_serde::from_slice::<RuntimeMode>(&b).unwrap(), m);
            let j = serde_json::to_value(m).unwrap();
            assert_eq!(serde_json::from_value::<RuntimeMode>(j).unwrap(), m);
        }
        assert!(RuntimeMode::Supervised < RuntimeMode::FullAccess);
        assert_eq!(
            serde_json::to_value(RuntimeMode::FullAccess).unwrap(),
            serde_json::json!("full_access")
        );
        assert_eq!(
            serde_json::to_value(RunState::Idle).unwrap(),
            serde_json::json!({"kind": "idle"})
        );
    }
}
