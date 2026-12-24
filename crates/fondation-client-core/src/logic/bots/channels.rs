//! Reaching a bot from Telegram or iMessage (`FondationAPI+BotChannels.swift`,
//! `BotChannelGuide.swift`).

use crate::logic::machine_words::{machine_word, words};
use serde_json::json;

use super::calls::{error_code, is_path_safe};
use super::engine::{BotSecretPath, NativeRefusal};
use super::wire::{Obj, object};
use crate::logic::plan::{CallPlan, is_ok};
use crate::logic::swift;
use crate::logic::text::sender::{clean_remote_text, may_hold_telegram_token, sender_display_name};
use crate::request::RequestMethod;

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotChannelStatus {
    /// disabled, connecting, connected, error.
    pub health: String,
    pub last_error: Option<String>,
    /// Decide on this, never on the text. An older machine sends none.
    pub last_error_code: Option<String>,
    /// Messages from people who are not on the list.
    pub ignored_unknown: i64,
    /// Photos, groups: what the bot cannot read.
    pub unsupported: i64,
    pub last_message_ms: Option<i64>,
}

/// Somebody who wrote and is not allowed yet. The name is theirs: it is cleaned.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotUnknownSender {
    pub id: String,
    pub name: String,
}

impl BotUnknownSender {
    fn user_id(&self) -> Option<i64> {
        self.id.parse().ok().filter(|n| *n > 0)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotTelegram {
    pub enabled: bool,
    /// The token itself never comes back.
    pub has_token: bool,
    pub username: Option<String>,
    pub allowed_user_ids: Vec<i64>,
    pub status: BotChannelStatus,
    pub recent_unknown: Vec<BotUnknownSender>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotImessage {
    pub enabled: bool,
    /// Phone numbers and addresses.
    pub allowed_handles: Vec<String>,
    pub status: BotChannelStatus,
}

/// None for a channel that was never set up.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct BotChannels {
    pub telegram: Option<BotTelegram>,
    pub imessage: Option<BotImessage>,
}

fn status(o: Obj) -> Option<BotChannelStatus> {
    Some(BotChannelStatus {
        health: o.str("health")?,
        last_error: o.str("lastError"),
        last_error_code: o.str("lastErrorCode"),
        ignored_unknown: o.int("ignoredUnknown")?,
        unsupported: o.int("unsupported")?,
        last_message_ms: o.int("lastMessageMs"),
    })
}

fn channels(o: Obj) -> Option<BotChannels> {
    // A channel that is there and cannot be read makes the whole view unreadable.
    let telegram = match o.get("telegram") {
        None => None,
        Some(t) => {
            let t = Obj::of(t)?;
            let ids = t.get("allowedUserIds").map(|v| {
                let ids = v.as_array()?.iter();
                ids.map(serde_json::Value::as_i64)
                    .collect::<Option<Vec<i64>>>()
            });
            let username = t.str("botUsername");
            Some(BotTelegram {
                enabled: t.bool("enabled")?,
                has_token: t.bool("hasToken").unwrap_or(false),
                username: username
                    .map(|u| clean_remote_text(u, 64))
                    .filter(|u| !u.is_empty()),
                allowed_user_ids: ids.unwrap_or(Some(vec![]))?,
                status: status(t.obj("status")?)?,
                recent_unknown: t.list("recentUnknown", |s| {
                    Some(BotUnknownSender {
                        id: s.str("id")?,
                        name: sender_display_name(s.text("name")),
                    })
                }),
            })
        }
    };
    let imessage = match o.get("imessage") {
        None => None,
        Some(i) => {
            let i = Obj::of(i)?;
            Some(BotImessage {
                enabled: i.bool("enabled")?,
                allowed_handles: i.strings("allowedHandles")?,
                status: status(i.obj("status")?)?,
            })
        }
    };
    Some(BotChannels { telegram, imessage })
}

// ---- Calls ----

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum BotChannelRefusal {
    /// `code` says why.
    Refused,
    /// The machine wants its own API token: shown for the whole form.
    LocalTokenRequired,
    /// Nothing came back: the field of the token keeps what was typed. After any answer of the
    /// machine it is emptied.
    NoAnswer,
    /// The token was not sent.
    PathRefused,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotChannelError {
    pub kind: BotChannelRefusal,
    pub message: String,
    pub code: Option<String>,
    pub status: u16,
}

fn refused(message: &str, code: Option<&str>, status: u16) -> BotChannelError {
    BotChannelError {
        kind: BotChannelRefusal::Refused,
        message: message.into(),
        code: code.map(Into::into),
        status,
    }
}

/// The error of an answer; none for 2xx. It never holds a token.
#[uniffi::export]
pub fn bot_channel_error(status: u16, body: String) -> Option<BotChannelError> {
    if is_ok(status) {
        return None;
    }
    let code = error_code(&body);
    if status == 0 || (matches!(status, 502..=504) && code.is_none()) {
        return Some(BotChannelError {
            kind: BotChannelRefusal::NoAnswer,
            ..refused(&words("Could not reach the Mac."), None, 0)
        });
    }
    if status == 404 && body.is_empty() {
        let text = &words("Fondation on the Mac has no bot channels yet. Update it.");
        return Some(refused(text, None, status));
    }
    if code.as_deref() == Some("local_token_required") {
        return Some(BotChannelError {
            kind: BotChannelRefusal::LocalTokenRequired,
            ..refused(
                &NativeRefusal::LocalTokenRequired.message(),
                code.as_deref(),
                401,
            )
        });
    }
    let o = swift::json_object(&body).unwrap_or_default();
    let said = clean_remote_text(swift::str_of(&o, "error").unwrap_or("").into(), 300);
    let message = if said.is_empty() || may_hold_telegram_token(said.clone()) {
        format!(
            "The {mac} refused the request ({status}).",
            mac = machine_word(None)
        )
    } else {
        said
    };
    Some(refused(&message, code.as_deref(), status))
}

/// A view of the channels, or why there is none.
#[allow(clippy::large_enum_variant)] // Read once, then taken apart by the app.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum BotChannelsAnswer {
    View { channels: BotChannels },
    Failed { error: BotChannelError },
}

/// Every call but `Test` answers the whole view.
#[uniffi::export]
pub fn bot_channels_answer(status: u16, body: String) -> BotChannelsAnswer {
    if let Some(error) = bot_channel_error(status, body.clone()) {
        return BotChannelsAnswer::Failed { error };
    }
    match object(&body, channels) {
        Some(channels) => BotChannelsAnswer::View { channels },
        None => BotChannelsAnswer::Failed {
            error: refused(&words("Unexpected answer from the Mac."), None, status),
        },
    }
}

#[derive(Clone, PartialEq, Eq, uniffi::Enum)]
pub enum BotChannelCall {
    Read,
    /// `token`: a new one; none or blank keeps the one stored.
    SaveTelegram {
        enabled: bool,
        token: Option<String>,
        allowed_user_ids: Vec<i64>,
    },
    SaveImessage {
        enabled: bool,
        allowed_handles: Vec<String>,
    },
    /// `channel`: telegram, imessage.
    Disable {
        channel: String,
    },
    /// Sends a test message, to `to` when it is not blank.
    Test {
        channel: String,
        to: Option<String>,
    },
}

/// The call, or why it must not be made.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum BotChannelPlan {
    /// Never follow a redirection: it could send the token on.
    Send {
        plan: CallPlan,
    },
    Refused {
        error: BotChannelError,
    },
}

/// `path`: `bot_secret_path`. A token leaves only for the daemon of this device or through
/// Fondation Connect.
#[uniffi::export]
pub fn bot_channel_plan(
    bot_id: String,
    call: BotChannelCall,
    path: BotSecretPath,
) -> BotChannelPlan {
    let refuse = |error| BotChannelPlan::Refused { error };
    if !is_path_safe(&bot_id) {
        return refuse(refused("Invalid bot id", Some("invalid_bot_id"), 400));
    }
    let route = |what: &str| format!("/api/bots/{bot_id}/channels{what}");
    let known = |channel: &str| matches!(channel, "telegram" | "imessage");
    let unknown = || refuse(refused("Unknown channel", Some("not_found"), 404));
    let plan = match call {
        BotChannelCall::Read => CallPlan::get(route("")),
        BotChannelCall::SaveTelegram {
            enabled,
            token,
            allowed_user_ids,
        } => {
            let token = token.unwrap_or_default();
            let token = swift::trim(&token);
            if !token.is_empty() && path == BotSecretPath::Exposed {
                return refuse(BotChannelError {
                    kind: BotChannelRefusal::PathRefused,
                    ..refused(
                        &words(
                            "A Telegram token is sent only to the daemon on this Mac or through Fondation Connect, never over the local network. Connect with Fondation Connect, or save the token on the Mac that runs the daemon.",
                        ),
                        None,
                        0,
                    )
                });
            }
            let mut body = json!({ "enabled": enabled, "allowedUserIds": allowed_user_ids });
            if !token.is_empty() {
                body["token"] = json!(token);
            }
            CallPlan::new(RequestMethod::Put, route("/telegram")).body(body)
        }
        BotChannelCall::SaveImessage {
            enabled,
            allowed_handles,
        } => CallPlan::new(RequestMethod::Put, route("/imessage"))
            .body(json!({ "enabled": enabled, "allowedHandles": allowed_handles })),
        BotChannelCall::Disable { channel } if known(&channel) => {
            CallPlan::new(RequestMethod::Delete, route(&format!("/{channel}")))
        }
        BotChannelCall::Test { channel, to } if known(&channel) => {
            let plan = CallPlan::new(RequestMethod::Post, route(&format!("/{channel}/test")));
            let to = to.unwrap_or_default();
            match swift::trim(&to) {
                "" => plan,
                to => plan.body(json!({ "to": to })),
            }
        }
        _ => return unknown(),
    };
    BotChannelPlan::Send {
        plan: plan.seconds(30),
    }
}

// ---- What the page shows ----

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum BotChannelTone {
    Off,
    Pending,
    Connected,
    Error,
}

/// The header of a channel.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotChannelHeader {
    /// "Connected", "Not set up"; a screen reader says "Status: Connected".
    pub badge: String,
    pub tone: BotChannelTone,
    /// The whole state, with the last error.
    pub line: String,
    pub is_error: bool,
    /// "3 messages from unknown senders".
    pub ignored: Option<String>,
}

fn health_line(s: &BotChannelStatus, enabled: bool) -> (String, bool) {
    let error = s.last_error.clone().map(|e| clean_remote_text(e, 300));
    let error = error.filter(|e| !e.is_empty());
    match (s.health.as_str(), error) {
        ("error", e) => (
            e.unwrap_or_else(|| "The channel stopped on an error.".into()),
            true,
        ),
        _ if !enabled => ("Off".into(), false),
        ("connecting", _) => ("Connecting…".into(), false),
        ("connected", None) => ("Connected".into(), false),
        ("connected", Some(e)) => match s.last_error_code.as_deref() {
            Some("history_changed") => (format!("Connected. {e}"), false),
            Some("channel_failed") => (format!("Connected. {e}"), true),
            _ => (format!("Connected. Last reply not sent: {e}"), true),
        },
        _ => ("Off".into(), false),
    }
}

/// `status`: none for a channel that was never set up.
#[uniffi::export]
pub fn bot_channel_header(status: Option<BotChannelStatus>, enabled: bool) -> BotChannelHeader {
    let Some(s) = status else {
        return BotChannelHeader {
            badge: "Not set up".into(),
            tone: BotChannelTone::Off,
            line: "Not set up".into(),
            is_error: false,
            ignored: None,
        };
    };
    let (line, is_error) = health_line(&s, enabled);
    let (badge, tone) = match s.health.as_str() {
        "error" if is_error => ("Stopped", BotChannelTone::Error),
        _ if is_error => ("Connected, with a problem", BotChannelTone::Error),
        _ if !enabled => ("Off", BotChannelTone::Off),
        "connected" => ("Connected", BotChannelTone::Connected),
        "connecting" => ("Connecting…", BotChannelTone::Pending),
        _ => ("Off", BotChannelTone::Off),
    };
    BotChannelHeader {
        badge: badge.into(),
        tone,
        line,
        is_error,
        ignored: match s.ignored_unknown {
            ..=0 => None,
            1 => Some("1 message from an unknown sender".into()),
            n => Some(format!("{n} messages from unknown senders")),
        },
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum BotGuideStepKind {
    CreateBot,
    PasteToken,
    AllowYourself,
    Helper,
    FullDiskAccess,
    Automation,
    AddSenders,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum BotGuideStepState {
    Done,
    Todo,
    NeedsAction,
}

/// A step of the guide; it checks itself from the view of the machine.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotGuideStep {
    pub kind: BotGuideStepKind,
    pub number: u32,
    pub title: String,
    pub detail: Option<String>,
    pub state: BotGuideStepState,
    pub link: Option<String>,
    /// "Step 2, Paste its token, done, @ops_bot".
    pub spoken: String,
}

fn step(
    (kind, number, title): (BotGuideStepKind, u32, &str),
    detail: Option<String>,
    state: BotGuideStepState,
    link: Option<String>,
) -> BotGuideStep {
    let word = match state {
        BotGuideStepState::Done => "done",
        BotGuideStepState::Todo => "to do",
        BotGuideStepState::NeedsAction => "needs you",
    };
    let more = detail.as_ref().map_or(String::new(), |d| format!(", {d}"));
    BotGuideStep {
        kind,
        number,
        title: title.into(),
        spoken: format!("Step {number}, {title}, {word}{more}"),
        detail,
        state,
        link,
    }
}

/// Somebody who may write to the bot.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotChannelPerson {
    pub id: String,
    pub name: String,
    /// The id, when the name is known.
    pub subtitle: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotChannelGuide {
    pub steps: Vec<BotGuideStep>,
    /// Those allowed.
    pub people: Vec<BotChannelPerson>,
    /// Those who wrote and wait for an answer (Telegram).
    pub waiting: Vec<BotUnknownSender>,
}

fn first_and_more(people: &[String]) -> Option<String> {
    let first = people.first()?;
    Some(match people.len() {
        1 => first.clone(),
        n => format!("{first} and {} more", n - 1),
    })
}

#[uniffi::export]
pub fn bot_telegram_guide(telegram: Option<BotTelegram>) -> BotChannelGuide {
    use BotGuideStepKind::*;
    use BotGuideStepState::*;
    let t = telegram.as_ref();
    let has_token = t.is_some_and(|t| t.has_token);
    let code = t.and_then(|t| t.status.last_error_code.as_deref());
    let refused = code == Some("token_refused");
    let username = t.and_then(|t| t.username.clone());
    let recent = t.map_or(&[][..], |t| &t.recent_unknown);
    let allowed = t.map_or(&[][..], |t| &t.allowed_user_ids);
    let people: Vec<BotChannelPerson> = allowed
        .iter()
        .map(|id| {
            let known = recent
                .iter()
                .find(|s| s.user_id() == Some(*id))
                .filter(|s| s.name != "Unknown sender");
            BotChannelPerson {
                id: id.to_string(),
                name: known.map_or(id.to_string(), |s| s.name.clone()),
                subtitle: known.map(|_| id.to_string()),
            }
        })
        .collect();
    let waiting: Vec<BotUnknownSender> = recent
        .iter()
        .filter(|s| s.user_id().is_some_and(|id| !allowed.contains(&id)))
        .cloned()
        .collect();
    let names: Vec<String> = people.iter().map(|p| p.name.clone()).collect();
    let allow_detail = first_and_more(&names).or(match waiting.len() {
        0 => username.as_ref().map(|u| format!("Write to @{u}")),
        1 => Some("1 person wrote: allow below".into()),
        n => Some(format!("{n} people wrote: allow below")),
    });
    let token_state = match (refused, has_token) {
        (true, _) => NeedsAction,
        (_, true) => Done,
        _ => Todo,
    };
    let token_detail = match (refused, has_token, &username) {
        (true, ..) => Some("Telegram refused it".into()),
        (_, true, Some(u)) => Some(format!("@{u}")),
        (_, true, None) => Some("Token saved".into()),
        _ => None,
    };
    let steps = vec![
        step(
            (CreateBot, 1, "Create a bot with @BotFather"),
            (!has_token).then(|| "Send /newbot".into()),
            if has_token { Done } else { Todo },
            Some("https://t.me/BotFather".into()),
        ),
        step(
            (PasteToken, 2, "Paste its token"),
            token_detail,
            token_state,
            None,
        ),
        step(
            (AllowYourself, 3, "Message your bot, then allow yourself"),
            allow_detail,
            if !people.is_empty() {
                Done
            } else if !waiting.is_empty() {
                NeedsAction
            } else {
                Todo
            },
            username.map(|u| format!("https://t.me/{u}")),
        ),
    ];
    BotChannelGuide {
        steps,
        people,
        waiting,
    }
}

/// The addresses of the panes of System Settings, for an app that runs on that Mac.
#[uniffi::export]
pub fn bot_imessage_guide(imessage: Option<BotImessage>) -> BotChannelGuide {
    use BotGuideStepKind::*;
    use BotGuideStepState::*;
    const PANE: &str = "x-apple.systempreferences:com.apple.preference.security?";
    let m = imessage.as_ref();
    let code = m.and_then(|m| m.status.last_error_code.as_deref());
    let running = m.is_some_and(|m| m.enabled && m.status.health == "connected");
    let replied = m.is_some_and(|m| m.status.last_message_ms.is_some());
    let handles = m.map_or(vec![], |m| m.allowed_handles.clone());
    let state = |blocking: &str, done: bool| match done {
        _ if code == Some(blocking) => NeedsAction,
        true => Done,
        false => Todo,
    };
    let helper = state("helper_unavailable", running);
    let disk = state("full_disk_access", running);
    let automation = state("automation_messages", running && replied);
    let blocked = |s, text: &str| (s == NeedsAction).then(|| text.to_string());
    let steps = vec![
        step(
            (Helper, 1, "Fondation Computer Helper is running"),
            blocked(helper, &words("Open Fondation on the Mac")),
            helper,
            None,
        ),
        step(
            (FullDiskAccess, 2, "Full Disk Access for the helper"),
            blocked(disk, "Not allowed"),
            disk,
            Some(format!("{PANE}Privacy_AllFiles")),
        ),
        step(
            (Automation, 3, "Fondation may control Messages"),
            match automation {
                NeedsAction => Some("Not allowed".into()),
                Todo => Some("Asked at the first reply".into()),
                Done => None,
            },
            automation,
            Some(format!("{PANE}Privacy_Automation")),
        ),
        step(
            (AddSenders, 4, "Add who can write to it"),
            first_and_more(&handles),
            if handles.is_empty() { Todo } else { Done },
            None,
        ),
    ];
    let person = |h: String| BotChannelPerson {
        id: h.clone(),
        name: h,
        subtitle: None,
    };
    BotChannelGuide {
        steps,
        people: handles.into_iter().map(person).collect(),
        waiting: vec![],
    }
}
