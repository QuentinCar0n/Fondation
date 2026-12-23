//! The settings of a bot (`BotSettingsLayout.swift`, `BotSettingsGlyph.swift`,
//! `BotSettingsPatch.swift`): the rows, what each says, and one change at a time.

use serde_json::{Value, json};

use super::channels::BotChannels;
use super::model::{Bot, BotEngine, BotLimits, BotMode, bot_mode_title};
use crate::logic::swift;
use crate::logic::swift_text::{longer_than, prefix};

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum BotSettingsItem {
    Autonomy,
    CanUse,
    Limits,
    ChecksIn,
    Schedules,
    Engine,
    Persona,
    Memory,
    Channels,
    Team,
    Workspace,
}

/// A color of the data palette.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum BotSettingsHue {
    Mint,
    Blue,
    Red,
    /// The accent of the theme.
    Accent,
    Purple,
    Orange,
    Indigo,
    Teal,
    Green,
    Graphite,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotSettingsRow {
    pub item: BotSettingsItem,
    pub title: String,
    /// SF Symbol of the Apple apps.
    pub symbol: String,
    pub hue: BotSettingsHue,
    /// Gray text on the right; none while it loads, or for a row that says nothing.
    pub value: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotSettingsSection {
    pub title: String,
    pub footer: String,
    pub rows: Vec<BotSettingsRow>,
}

/// What the page reads beside the bot, in three calls at once; none while it loads. A list of
/// schedules that fails counts as empty, the two others keep their value.
#[derive(Debug, Clone, Default, PartialEq, uniffi::Record)]
pub struct BotSettingsExtras {
    pub channels: Option<BotChannels>,
    /// Bots this one may write to.
    pub reachable: Option<u32>,
    pub schedules: Option<u32>,
}

/// The rows of the page, by section. "Stop all bots" and "Delete bot" come after.
#[uniffi::export]
pub fn bot_settings_sections(
    bot: Bot,
    engine_summary: Option<String>,
    extras: BotSettingsExtras,
) -> Vec<BotSettingsSection> {
    use BotSettingsHue as Hue;
    use BotSettingsItem::*;
    let value = |item| match item {
        Autonomy => Some(autonomy(&bot.mode)),
        Limits => Some(limits(&bot.limits)),
        Schedules => extras.schedules.map(|n| match n {
            0 => "None".into(),
            _ => n.to_string(),
        }),
        Engine => engine_summary.clone(),
        Persona => Some(persona(&bot.persona)),
        Memory => Some("MEMORY.md · USER.md".into()),
        Channels => extras.channels.as_ref().map(channels),
        Team => extras.reachable.map(|n| match n {
            0 => "Alone".into(),
            1 => "1 bot".into(),
            _ => format!("{n} bots"),
        }),
        Workspace => Some(
            if bot.workspace.kind == "vm" {
                "Virtual Mac"
            } else {
                "This Mac"
            }
            .into(),
        ),
        CanUse | ChecksIn => None,
    };
    let row = |(item, title, symbol, hue): (BotSettingsItem, &str, &str, Hue)| BotSettingsRow {
        item,
        title: title.into(),
        symbol: symbol.into(),
        hue,
        value: value(item),
    };
    let section = |title: &str, footer: &str, rows: Vec<(BotSettingsItem, &str, &str, Hue)>| {
        BotSettingsSection {
            title: title.into(),
            footer: footer.into(),
            rows: rows.into_iter().map(row).collect(),
        }
    };
    vec![
        section(
            "What it can do",
            "How far it goes before it asks you, and when it stops.",
            vec![
                (Autonomy, "Autonomy", "shield.lefthalf.filled", Hue::Mint),
                (CanUse, "Can use", "square.grid.2x2.fill", Hue::Blue),
                (Limits, "Limits", "timer", Hue::Red),
            ],
        ),
        section(
            "When it speaks first",
            "What it starts on its own, without a message from you.",
            vec![
                (ChecksIn, "Checks in", "sparkles", Hue::Accent),
                (Schedules, "Scheduled tasks", "calendar", Hue::Purple),
            ],
        ),
        section(
            "Who it is",
            "The model it runs on, how it talks and what it remembers.",
            vec![
                (Engine, "Engine", "cpu.fill", Hue::Orange),
                (
                    Persona,
                    "Persona",
                    "person.text.rectangle.fill",
                    Hue::Indigo,
                ),
                (Memory, "Memory", "brain.head.profile", Hue::Purple),
            ],
        ),
        section(
            "Where it lives",
            "Where you can reach it, who it works with and where it acts.",
            vec![
                (
                    Channels,
                    "Channels",
                    "bubble.left.and.bubble.right.fill",
                    Hue::Teal,
                ),
                (Team, "Team", "person.2.fill", Hue::Green),
                (Workspace, "Workspace", "desktopcomputer", Hue::Graphite),
            ],
        ),
    ]
}

fn autonomy(mode: &BotMode) -> String {
    match mode {
        BotMode::Supervised => "Ask before every action".into(),
        BotMode::Auto => "Ask outside allowed apps".into(),
        BotMode::FullAccess => "Acts on its own".into(),
        BotMode::Unknown { .. } => bot_mode_title(mode.clone()),
    }
}

/// "45 s", "30 min", "1 h 30 min".
pub(super) fn seconds_text(secs: i64) -> String {
    let minutes = secs / 60;
    match (minutes / 60, minutes % 60) {
        _ if secs < 60 => format!("{} s", secs.max(0)),
        (0, m) => format!("{m} min"),
        (h, 0) => format!("{h} h"),
        (h, m) => format!("{h} h {m} min"),
    }
}

fn limits(l: &BotLimits) -> String {
    let actions = match l.max_actions_per_turn {
        1 => "1 action".into(),
        n => format!("{n} actions"),
    };
    format!("{} · {actions}", seconds_text(l.max_turn_secs))
}

fn persona(text: &str) -> String {
    let line = swift::trim_spaces(swift::lines(text).next().unwrap_or(""));
    if line.is_empty() {
        "Default".into()
    } else if longer_than(line, 28) {
        format!("{}…", prefix(line, 27))
    } else {
        line.into()
    }
}

fn channels(c: &BotChannels) -> String {
    let telegram = c.telegram.as_ref().is_some_and(|t| t.enabled);
    let imessage = c.imessage.as_ref().is_some_and(|i| i.enabled);
    match (telegram, imessage) {
        (true, true) => "Telegram · iMessage",
        (true, false) => "Telegram",
        (false, true) => "iMessage",
        (false, false) => "Off",
    }
    .into()
}

// ---- One change ----

#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum BotSettingsChange {
    Name {
        value: String,
    },
    Avatar {
        value: String,
    },
    Persona {
        value: String,
    },
    /// An engine of a provider, or a native one, whole.
    Engine {
        engine: BotEngine,
    },
    Mode {
        mode: BotMode,
    },
    AddApp {
        bundle_id: String,
    },
    RemoveApp {
        bundle_id: String,
    },
    /// Every app at once, from the sheet of a new bot.
    SetApps {
        bundle_ids: Vec<String>,
    },
    AddFolder {
        path: String,
    },
    RemoveFolder {
        path: String,
    },
    ApprovalTimeout {
        secs: i64,
    },
    AutoResume {
        on: bool,
    },
    MaxTurn {
        secs: i64,
    },
    MaxActions {
        count: i64,
    },
    MaxCost {
        usd: f64,
    },
}

/// The body of `PATCH /api/bots/<id>` for one change; none when it is there already: send nothing.
/// `bot`: read again just before. The machine replaces the policy and the limits whole, so a copy
/// read earlier would undo a change made elsewhere. `home`: the home folder on the machine.
#[uniffi::export]
pub fn bot_settings_patch(change: BotSettingsChange, bot: Bot, home: String) -> Option<String> {
    use BotSettingsChange::*;
    let field = |key: &str, value: String, now: &str| {
        (value != now).then(|| json!({ key: value }).to_string())
    };
    let mut policy = bot.policy.clone();
    let mut limits = bot.limits.clone();
    match change {
        Name { value } => return field("name", value, &bot.name),
        Avatar { value } => return field("avatar", value, &bot.avatar),
        Persona { value } => return field("persona", value, &bot.persona),
        Mode { mode } => return field("mode", mode.wire().into(), bot.mode.wire()),
        Engine { engine } => {
            let same = if engine.is_native() {
                engine == bot.engine
            } else {
                bot.engine.kind == "provider"
                    && engine.provider_instance_id == bot.engine.provider_instance_id
                    && engine.model == bot.engine.model
            };
            let clean = |e: &BotEngine| {
                let text = |s: &Option<String>| s.clone().unwrap_or_default();
                let model = text(&e.model);
                if e.is_native() {
                    BotEngine::native(&text(&e.vendor), &model, &text(&e.secret_id))
                } else {
                    BotEngine::provider(&text(&e.provider_instance_id), &model)
                }
            };
            return (!same).then(|| json!({ "engine": clean(&engine).json() }).to_string());
        }
        AddApp { bundle_id } => {
            if !bundle_id.is_empty() && !policy.allowed_apps.contains(&bundle_id) {
                policy.allowed_apps.push(bundle_id);
            }
        }
        RemoveApp { bundle_id } => policy.allowed_apps.retain(|a| *a != bundle_id),
        SetApps { bundle_ids } => policy.allowed_apps = bundle_ids,
        AddFolder { path } => {
            let path = folder(&path, &home);
            let there = policy
                .allowed_folders
                .iter()
                .any(|f| folder(f, &home) == path);
            if !path.is_empty() && !there {
                policy.allowed_folders.push(path);
            }
        }
        RemoveFolder { path } => policy.allowed_folders.retain(|f| *f != path),
        ApprovalTimeout { secs } => policy.approval_timeout_secs = secs,
        AutoResume { on } => policy.auto_resume = on,
        MaxTurn { secs } => limits.max_turn_secs = secs,
        MaxActions { count } => limits.max_actions_per_turn = count,
        MaxCost { usd } => limits.max_cost_usd_per_day = usd,
    }
    let body: Value = if policy != bot.policy {
        json!({ "policy": { "allowedApps": policy.allowed_apps,
            "allowedFolders": policy.allowed_folders,
            "approvalTimeoutSecs": policy.approval_timeout_secs,
            "autoResume": policy.auto_resume } })
    } else if limits != bot.limits {
        json!({ "limits": { "maxTurnSecs": limits.max_turn_secs,
            "maxActionsPerTurn": limits.max_actions_per_turn,
            "maxCostUsdPerDay": limits.max_cost_usd_per_day } })
    } else {
        return None;
    };
    Some(body.to_string())
}

/// A folder as the machine keeps it: `~` written out, no slash at the end.
pub(super) fn folder(raw: &str, home: &str) -> String {
    let p = swift::trim(raw);
    let p = match p.strip_prefix('~') {
        Some("") => home.to_string(),
        Some(rest) if rest.starts_with('/') => format!("{home}{rest}"),
        _ => p.into(),
    };
    let end = p.trim_end_matches('/');
    if end.is_empty() && !p.is_empty() {
        "/"
    } else {
        end
    }
    .into()
}

/// The message after a save, from the bot the machine answered.
#[uniffi::export]
pub fn bot_settings_saved(change: BotSettingsChange, bot: Bot) -> String {
    use BotSettingsChange::*;
    match change {
        Name { .. } => "Name saved".into(),
        Avatar { .. } => "Avatar saved".into(),
        Persona { .. } => "Persona saved".into(),
        Engine { .. } => {
            let e = bot.engine;
            let name = e.model.or(e.provider_instance_id).unwrap_or(e.kind);
            format!("Engine set to {name}")
        }
        Mode { .. } => format!("Mode set to {}", bot_mode_title(bot.mode)),
        AddApp { .. } | RemoveApp { .. } | SetApps { .. } => {
            format!("Allowed apps saved ({})", bot.policy.allowed_apps.len())
        }
        AddFolder { .. } | RemoveFolder { .. } => {
            format!(
                "Allowed folders saved ({})",
                bot.policy.allowed_folders.len()
            )
        }
        ApprovalTimeout { .. } => format!(
            "Approval timeout set to {} min",
            minutes(bot.policy.approval_timeout_secs)
        ),
        AutoResume { .. } if bot.policy.auto_resume => "The bot resumes on its own".into(),
        AutoResume { .. } => "The bot waits for you to resume it".into(),
        MaxTurn { .. } => format!(
            "Turn duration set to {} min",
            minutes(bot.limits.max_turn_secs)
        ),
        MaxActions { .. } => format!(
            "Actions per turn set to {}",
            bot.limits.max_actions_per_turn
        ),
        MaxCost { .. } => format!(
            "Spending per day set to ${}",
            bot_dollars_text(bot.limits.max_cost_usd_per_day)
        ),
    }
}

fn minutes(secs: i64) -> String {
    if secs % 60 == 0 {
        (secs / 60).to_string()
    } else {
        format!("{:.1}", secs as f64 / 60.0)
    }
}

/// "5", or "2.50".
#[uniffi::export]
pub fn bot_dollars_text(usd: f64) -> String {
    if usd == usd.round() && usd.abs() < 1e12 {
        (usd as i64).to_string()
    } else {
        format!("{usd:.2}")
    }
}

/// What a number field sends when it is left (Return, then the loss of the focus: once). `shown`:
/// the text from the machine. `last_sent`: sent and not answered yet. None: nothing to send.
#[uniffi::export]
pub fn bot_number_to_send(
    draft: String,
    shown: String,
    last_sent: Option<i64>,
    min: i64,
    max: i64,
) -> Option<i64> {
    let d = swift::trim_spaces(&draft);
    let value = d.parse::<i64>().ok()?.min(max).max(min);
    (d != shown && Some(value) != last_sent && shown.parse() != Ok(value)).then_some(value)
}
