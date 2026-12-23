//! The records of the bots (`BotModels.swift`).

use serde_json::{Value, json};

use super::wire::{Obj, list, object, wire_enum, wire_label};
use crate::logic::error::LogicError;

wire_enum! {
    BotStatus {
        Idle = "idle",
        Working = "working",
        WaitingApproval = "waiting_approval",
        Paused = "paused",
        Blocked = "blocked",
        Stopped = "stopped",
    }
}

wire_enum! {
    BotMode {
        Supervised = "supervised",
        Auto = "auto",
        FullAccess = "full_access",
    }
}

wire_enum! {
    /// Where a new bot starts from.
    BotTemplate {
        Assistant = "assistant",
        OpsNight = "ops_night",
        AppOperator = "app_operator",
        Empty = "empty",
    }
}

wire_enum! {
    BotJournalDecision {
        Auto = "auto",
        ApprovedOnce = "approved_once",
        ApprovedSession = "approved_session",
        Denied = "denied",
        Timeout = "timeout",
        Blocked = "blocked",
    }
}

wire_enum! {
    BotJournalOutcome {
        Ok = "ok",
        Error = "error",
        ScreenLocked = "screen_locked",
        UserTookControl = "user_took_control",
        Stopped = "stopped",
        ScreenBusy = "screen_busy",
    }
}

wire_enum! {
    BotInboxSource {
        App = "app",
        Schedule = "schedule",
        Bot = "bot",
        Imessage = "imessage",
        Telegram = "telegram",
    }
}

wire_enum! {
    BotInboxState {
        Pending = "pending",
        Running = "running",
        Done = "done",
        Failed = "failed",
        Interrupted = "interrupted",
    }
}

wire_enum! {
    /// A turn started by a webhook runs supervised at most.
    BotInboxOrigin {
        Local = "local",
        Webhook = "webhook",
    }
}

#[uniffi::export]
pub fn bot_mode_title(mode: BotMode) -> String {
    match mode {
        BotMode::Supervised => "Supervised".into(),
        BotMode::Auto => "Auto".into(),
        BotMode::FullAccess => "Full access".into(),
        BotMode::Unknown { raw } => wire_label(&raw),
    }
}

/// The modes to choose from, in order.
#[uniffi::export]
pub fn bot_modes() -> Vec<BotMode> {
    vec![BotMode::Supervised, BotMode::Auto, BotMode::FullAccess]
}

#[uniffi::export]
pub fn bot_decision_label(decision: BotJournalDecision) -> String {
    use BotJournalDecision::*;
    match decision {
        Auto => "Automatic".into(),
        ApprovedOnce => "Approved once".into(),
        ApprovedSession => "Approved for the session".into(),
        Denied => "Denied".into(),
        Timeout => "Timed out".into(),
        Blocked => "Blocked".into(),
        Unknown { raw } => wire_label(&raw),
    }
}

#[uniffi::export]
pub fn bot_outcome_label(outcome: BotJournalOutcome) -> String {
    use BotJournalOutcome::*;
    match outcome {
        Ok => "Done".into(),
        Error => "Failed".into(),
        ScreenLocked => "Screen locked".into(),
        UserTookControl => "You took control".into(),
        Stopped => "Stopped".into(),
        ScreenBusy => "Screen busy".into(),
        Unknown { raw } => wire_label(&raw),
    }
}

/// The project a bot works in: hidden from the lists of projects.
#[uniffi::export]
pub fn is_bot_project(project_id: String) -> bool {
    project_id.starts_with("prj_bot_")
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Hash, uniffi::Record)]
pub struct BotEngine {
    /// `provider` (with `provider_instance_id`) or `native` (with `vendor` and `secret_id`).
    pub kind: String,
    pub provider_instance_id: Option<String>,
    pub model: Option<String>,
    pub vendor: Option<String>,
    /// Name of the key in the vault of the machine, never the key.
    pub secret_id: Option<String>,
}

impl BotEngine {
    pub(super) fn provider(instance: &str, model: &str) -> Self {
        Self {
            kind: "provider".into(),
            provider_instance_id: Some(instance.into()),
            model: Some(model.into()),
            ..Default::default()
        }
    }

    pub(super) fn native(vendor: &str, model: &str, secret_id: &str) -> Self {
        Self {
            kind: "native".into(),
            vendor: Some(vendor.into()),
            model: Some(model.into()),
            secret_id: Some(secret_id.into()),
            ..Default::default()
        }
    }

    pub(super) fn is_native(&self) -> bool {
        self.kind == "native"
    }

    pub(super) fn json(&self) -> Value {
        let mut o = json!({ "kind": self.kind });
        for (key, value) in [
            ("providerInstanceId", &self.provider_instance_id),
            ("model", &self.model),
            ("vendor", &self.vendor),
            ("secretId", &self.secret_id),
        ] {
            if let Some(v) = value {
                o[key] = json!(v);
            }
        }
        o
    }
}

/// `session` (the Mac itself), or `vm` with the id of the virtual machine.
#[derive(Debug, Clone, PartialEq, Eq, Hash, uniffi::Record)]
pub struct BotWorkspace {
    pub kind: String,
    pub vm_id: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, uniffi::Record)]
pub struct BotPolicy {
    /// Bundle ids.
    pub allowed_apps: Vec<String>,
    pub allowed_folders: Vec<String>,
    pub approval_timeout_secs: i64,
    pub auto_resume: bool,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct BotLimits {
    pub max_turn_secs: i64,
    pub max_actions_per_turn: i64,
    pub max_cost_usd_per_day: f64,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct Bot {
    pub id: String,
    pub name: String,
    pub avatar: String,
    pub persona: String,
    pub engine: BotEngine,
    pub mode: BotMode,
    pub workspace: BotWorkspace,
    pub policy: BotPolicy,
    pub limits: BotLimits,
    pub home_thread_id: String,
    pub status: BotStatus,
    pub status_reason: Option<String>,
    pub created_at: i64,
    pub updated_at: i64,
    /// Turns that wait; only in the list.
    pub pending: Option<i64>,
    /// The bot that drives the screen, the same for every bot; only in the list.
    pub screen_holder: Option<String>,
}

impl Bot {
    pub(super) fn read(o: Obj) -> Option<Self> {
        let id = o.str("id")?;
        let engine = o.obj("engine").and_then(|e| {
            Some(BotEngine {
                kind: e.str("kind")?,
                provider_instance_id: e.str("providerInstanceId"),
                model: e.str("model"),
                vendor: e.str("vendor"),
                secret_id: e.str("secretId"),
            })
        });
        let workspace = o.obj("workspace").and_then(|w| {
            Some(BotWorkspace {
                kind: w.str("kind")?,
                vm_id: w.str("vmId"),
            })
        });
        let policy = o.obj("policy");
        let limits = o.obj("limits");
        Some(Bot {
            name: o.str("name").unwrap_or_else(|| id.clone()),
            id,
            avatar: o.text("avatar"),
            persona: o.text("persona"),
            engine: engine.unwrap_or_default(),
            mode: o
                .str("mode")
                .map_or(BotMode::Supervised, |m| BotMode::from_wire(&m)),
            workspace: workspace.unwrap_or(BotWorkspace {
                kind: "session".into(),
                vm_id: None,
            }),
            policy: BotPolicy {
                allowed_apps: policy
                    .and_then(|p| p.strings("allowedApps"))
                    .unwrap_or_default(),
                allowed_folders: policy
                    .and_then(|p| p.strings("allowedFolders"))
                    .unwrap_or_default(),
                approval_timeout_secs: policy
                    .and_then(|p| p.int("approvalTimeoutSecs"))
                    .unwrap_or(1800),
                auto_resume: policy.and_then(|p| p.bool("autoResume")).unwrap_or(true),
            },
            limits: BotLimits {
                max_turn_secs: limits.and_then(|l| l.int("maxTurnSecs")).unwrap_or(1800),
                max_actions_per_turn: limits
                    .and_then(|l| l.int("maxActionsPerTurn"))
                    .unwrap_or(300),
                max_cost_usd_per_day: limits
                    .and_then(|l| l.number("maxCostUsdPerDay"))
                    .unwrap_or(5.0),
            },
            home_thread_id: o.text("homeThreadId"),
            status: o
                .str("status")
                .map_or(BotStatus::Idle, |s| BotStatus::from_wire(&s)),
            status_reason: o.str("statusReason"),
            created_at: o.int("createdAt").unwrap_or(0),
            updated_at: o.int("updatedAt").unwrap_or(0),
            pending: o.int("pending"),
            screen_holder: o.str("screenHolder"),
        })
    }
}

/// A turn waiting in the queue of a bot.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotInboxEntry {
    pub id: String,
    pub bot_id: String,
    pub source: BotInboxSource,
    pub source_ref: Option<String>,
    pub coalesce_key: Option<String>,
    pub body: String,
    pub state: BotInboxState,
    pub created_at: i64,
    pub started_at: Option<i64>,
    pub finished_at: Option<i64>,
    /// The entry a restart of the daemon interrupted, which this one runs again.
    pub relaunch_of: Option<String>,
    pub origin: BotInboxOrigin,
}

fn inbox_entry(o: Obj) -> Option<BotInboxEntry> {
    let word = |key: &str, default: &str| o.str(key).unwrap_or_else(|| default.into());
    Some(BotInboxEntry {
        id: o.str("id")?,
        bot_id: o.text("botId"),
        source: BotInboxSource::from_wire(&word("source", "app")),
        source_ref: o.str("sourceRef"),
        coalesce_key: o.str("coalesceKey"),
        body: o.text("body"),
        state: BotInboxState::from_wire(&word("state", "pending")),
        created_at: o.int("createdAt").unwrap_or(0),
        started_at: o.int("startedAt"),
        finished_at: o.int("finishedAt"),
        relaunch_of: o.str("relaunchOf"),
        origin: BotInboxOrigin::from_wire(&word("origin", "local")),
    })
}

/// The turn that runs.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotActiveTurn {
    pub inbox_id: String,
    pub actions: i64,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct BotDetail {
    pub bot: Bot,
    pub pending: Vec<BotInboxEntry>,
    pub active: Option<BotActiveTurn>,
    pub screen_holder: Option<String>,
}

fn unreadable() -> LogicError {
    LogicError::Json {
        detail: "not the JSON of a bot".into(),
    }
}

/// `GET /api/bots/<id>`.
#[uniffi::export]
pub fn bot_detail(json: String) -> Result<BotDetail, LogicError> {
    object(&json, |o| {
        Some(BotDetail {
            bot: Bot::read(o.obj("bot")?)?,
            pending: o.list("pending", inbox_entry),
            active: o.obj("active").and_then(|a| {
                Some(BotActiveTurn {
                    inbox_id: a.str("inboxId")?,
                    actions: a.int("actions")?,
                })
            }),
            screen_holder: o.str("screenHolder"),
        })
    })
    .ok_or_else(unreadable)
}

/// One bot, as `POST /api/bots` and `PATCH /api/bots/<id>` answer it.
#[uniffi::export]
pub fn bot_record(json: String) -> Result<Bot, LogicError> {
    object(&json, Bot::read).ok_or_else(unreadable)
}

/// An action of a bot.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotJournalEntry {
    pub id: String,
    pub bot_id: String,
    pub inbox_id: String,
    pub tool: String,
    /// What it acted on, any JSON; `null` when nothing.
    pub target_json: String,
    pub decision: BotJournalDecision,
    pub outcome: BotJournalOutcome,
    pub duration_ms: i64,
    /// `GET /api/bots/journal/<id>/thumb` has an image.
    pub has_thumb: bool,
    pub created_at: i64,
}

impl BotJournalEntry {
    pub(super) fn read(o: Obj) -> Option<Self> {
        Some(Self {
            id: o.str("id")?,
            bot_id: o.text("botId"),
            inbox_id: o.text("inboxId"),
            tool: o.text("tool"),
            target_json: o.get("target").map_or("null".into(), Value::to_string),
            decision: BotJournalDecision::from_wire(&o.text("decision")),
            outcome: BotJournalOutcome::from_wire(&o.text("outcome")),
            duration_ms: o.int("durationMs").unwrap_or(0),
            has_thumb: o
                .bool("hasThumb")
                .unwrap_or_else(|| !o.text("thumbPath").is_empty()),
            created_at: o.int("createdAt").unwrap_or(0),
        })
    }
}

/// `GET /api/bots/<id>/journal`; what cannot be read is left out.
#[uniffi::export]
pub fn bot_journal(json: String) -> Vec<BotJournalEntry> {
    list(&json, BotJournalEntry::read).unwrap_or_default()
}

/// `GET /api/bots/helper`. None: a daemon that does not say.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotHelperStatus {
    pub running: bool,
    pub accessibility: Option<bool>,
    pub screen_recording: Option<bool>,
    pub input_monitoring: Option<bool>,
    pub version: Option<String>,
}

#[uniffi::export]
pub fn bot_helper_status(json: String) -> Option<BotHelperStatus> {
    object(&json, |o| {
        Some(BotHelperStatus {
            running: o.bool("running").unwrap_or(false),
            accessibility: o.bool("accessibility"),
            screen_recording: o.bool("screenRecording"),
            input_monitoring: o.bool("inputMonitoring"),
            version: o.str("version"),
        })
    })
}

/// `POST /api/bots/helper/test`.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotHelperTest {
    pub ax_ok: bool,
    pub nodes: i64,
    pub screenshot_ok: bool,
    pub width: i64,
}

#[uniffi::export]
pub fn bot_helper_test(json: String) -> Option<BotHelperTest> {
    object(&json, |o| {
        Some(BotHelperTest {
            ax_ok: o.bool("axOk").unwrap_or(false),
            nodes: o.int("nodes").unwrap_or(0),
            screenshot_ok: o.bool("screenshotOk").unwrap_or(false),
            width: o.int("width").unwrap_or(0),
        })
    })
}

// ---- A new bot ----

/// What the sheet of a new bot shows of a template, before anything is made. The machine fills in
/// the same values when they are left out.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotTemplateInfo {
    pub template: BotTemplate,
    pub title: String,
    pub sentence: String,
    pub suggested_name: String,
    pub tint: super::words::BotTint,
    pub persona: String,
    pub mode: BotMode,
    /// Bundle ids.
    pub apps: Vec<String>,
}

/// The templates, in order.
#[uniffi::export]
pub fn bot_templates() -> Vec<BotTemplateInfo> {
    use super::words::BotTint;
    let info = |template, title: &str, name: &str, sentence: &str, tint, mode, persona: &str| {
        BotTemplateInfo {
            template,
            title: title.into(),
            sentence: sentence.into(),
            suggested_name: name.into(),
            tint,
            persona: persona.into(),
            mode,
            apps: vec![],
        }
    };
    let apps = |list: &[&str]| list.iter().map(|a| a.to_string()).collect();
    vec![
        BotTemplateInfo {
            apps: apps(&[
                "com.apple.Safari",
                "com.apple.mail",
                "com.apple.iCal",
                "com.apple.finder",
                "com.apple.Notes",
            ]),
            ..info(
                BotTemplate::Assistant,
                "Assistant",
                "Assistant",
                "Keeps your mail, calendar, notes and files in order.",
                BotTint::Pine,
                BotMode::Auto,
                "You are a personal assistant running on the user's Mac. You triage mail, manage the calendar, take notes and keep files tidy. You stay concise and ask before doing anything irreversible.",
            )
        },
        BotTemplateInfo {
            apps: apps(&[
                "com.apple.Terminal",
                "com.apple.dt.Xcode",
                "com.apple.iphonesimulator",
            ]),
            ..info(
                BotTemplate::OpsNight,
                "Ops at night",
                "Night Ops",
                "Runs builds and tests while you are away, then leaves a report.",
                BotTint::Slate,
                BotMode::Auto,
                "You are a night ops agent. You run builds, tests and simulators while the user is away, watch for failures and leave a clear report of what passed, what failed and what you changed.",
            )
        },
        info(
            BotTemplate::AppOperator,
            "App operator",
            "App Operator",
            "Drives the apps you allow, one careful step at a time.",
            BotTint::Clay,
            BotMode::Supervised,
            "You operate desktop apps on behalf of the user, one step at a time. You look at the screen before each action and describe what you are about to do. You only touch apps the user has explicitly allowed.",
        ),
        info(
            BotTemplate::Empty,
            "Empty",
            "My bot",
            "Start blank and choose everything yourself.",
            BotTint::Plum,
            BotMode::Supervised,
            "",
        ),
    ]
}

/// The steps of the sheet, and its last button.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotCreationTexts {
    pub start: String,
    pub personalize: String,
    pub channels: String,
    pub channels_subtitle: String,
    /// "Create Ops", or "Create bot" for an empty or a long name.
    pub create: String,
}

#[uniffi::export]
pub fn bot_creation_texts(name: String) -> BotCreationTexts {
    let name = crate::logic::swift::trim(&name);
    let long = crate::logic::swift_text::longer_than(name, 20);
    BotCreationTexts {
        start: "Choose a starting point".into(),
        personalize: "Make it yours".into(),
        channels: "Reach it from".into(),
        channels_subtitle:
            "Talk to it from your phone. You can skip this and set it up later in its settings."
                .into(),
        create: if name.is_empty() || long {
            "Create bot".into()
        } else {
            format!("Create {name}")
        },
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct NewBot {
    pub name: String,
    pub avatar: String,
    pub template: BotTemplate,
    pub engine: BotEngine,
    /// Only when they differ from the template.
    pub persona: Option<String>,
    pub mode: Option<BotMode>,
}

impl NewBot {
    pub(super) fn json(&self) -> Value {
        let mut o = json!({ "name": self.name, "avatar": self.avatar,
            "template": self.template.wire(), "engine": self.engine.json() });
        if let Some(p) = &self.persona {
            o["persona"] = json!(p);
        }
        if let Some(m) = &self.mode {
            o["mode"] = json!(m.wire());
        }
        o
    }
}

/// Settings of the bots kept on the machine (`/api/kv/bots.*`).
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotGlobalSettings {
    /// Bundle ids of the apps never captured.
    pub never_capture: Vec<String>,
    /// 1 to 365 in the field.
    pub journal_retention_days: i64,
}

/// `never_capture`: the value of `bots.never_capture`. `retention`: of
/// `bots.journal_retention_days`. None, or a value of another type: the default of the machine.
#[uniffi::export]
pub fn bot_global_settings(
    never_capture: Option<String>,
    retention: Option<String>,
) -> BotGlobalSettings {
    let read = |json: Option<String>| -> Option<Value> { serde_json::from_str(&json?).ok() };
    let list = read(never_capture).and_then(|v| serde_json::from_value(v).ok());
    let days = read(retention).filter(Value::is_number);
    let days = days.as_ref().and_then(crate::logic::swift::as_int);
    BotGlobalSettings {
        never_capture: list.unwrap_or_else(|| {
            [
                "com.1password.1password",
                "com.agilebits.onepassword7",
                "com.bitwarden.desktop",
                "com.apple.keychainaccess",
                "com.apple.Passwords",
            ]
            .map(Into::into)
            .into()
        }),
        journal_retention_days: days.filter(|d| *d >= 0).unwrap_or(14),
    }
}
