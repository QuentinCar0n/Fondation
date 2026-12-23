//! The routes of the bots and what their refusals mean (`FondationAPI+Bots.swift`,
//! `FondationAPI+BotsProactive.swift`).

use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use super::model::{BotTemplate, NewBot};
use crate::logic::plan::{CallPlan, is_ok, segment};
use crate::logic::swift;
use crate::request::RequestMethod;

/// A refusal. Status 0: no answer.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotApiError {
    pub status: u16,
    pub message: String,
    /// A stable code (`docs/bots/error-codes.json`); an older machine sends none.
    pub code: Option<String>,
}

pub(super) fn error_code(body: &str) -> Option<String> {
    let o = swift::json_object(body)?;
    swift::str_of(&o, "code")
        .filter(|c| !c.is_empty())
        .map(Into::into)
}

/// None for an answer 2xx. Deleting a bot that is gone (404) worked too: do not ask here.
#[uniffi::export]
pub fn bot_api_error(status: u16, body: String) -> Option<BotApiError> {
    if is_ok(status) {
        return None;
    }
    let o = swift::json_object(&body).unwrap_or_default();
    let said = swift::str_of(&o, "error").filter(|e| !e.is_empty());
    Some(BotApiError {
        status,
        message: match (status, said, swift::trim(&body)) {
            (0, ..) => "Could not reach the daemon".into(),
            (_, Some(text), _) => text.into(),
            (_, _, "") => format!("Request failed ({status})"),
            (_, _, text) => text.into(),
        },
        code: error_code(&body),
    })
}

/// The text of an answer 2xx the app cannot read.
#[uniffi::export]
pub fn bot_unexpected_answer() -> String {
    "Unexpected answer from the daemon".into()
}

/// 1 to 128 ASCII letters, digits, `_` or `-`.
pub(super) fn is_path_safe(id: &str) -> bool {
    (1..=128).contains(&id.len()) && id.bytes().all(is_id_byte)
}

fn is_id_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_' || b == b'-'
}

/// 1 to 64 of the same.
pub(super) fn is_short_id(id: &str) -> bool {
    id.len() <= 64 && is_path_safe(id)
}

/// What is done to something the bot follows up.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum BotLoopAction {
    MarkDone,
    /// Without a time, the machine chooses.
    Snooze {
        until_ms: Option<i64>,
    },
    Reopen,
    Remove,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum BotCall {
    ReadAll,
    /// Whether the bots are stopped, and which one has the screen.
    State,
    Create {
        bot: NewBot,
    },
    Detail {
        id: String,
    },
    /// `patch`: `bot_settings_patch`.
    Update {
        id: String,
        patch: String,
    },
    /// A 404 counts as done.
    Remove {
        id: String,
    },
    Pause {
        id: String,
    },
    Resume {
        id: String,
    },
    /// Read the list again after these two.
    StopAll,
    ResumeAll,
    /// 50 entries by default, older than `before`, of one turn.
    Journal {
        id: String,
        before: Option<i64>,
        limit: Option<u32>,
        inbox_id: Option<String>,
    },
    Schedules {
        id: String,
    },
    HelperStatus,
    HelperTest,
    Today {
        id: String,
    },
    ProactiveSettings {
        id: String,
    },
    /// `settings`: `bot_proactive_settings_json`.
    SaveProactiveSettings {
        id: String,
        settings: String,
    },
    LocalData,
    /// Asks the Mac to show its prompt.
    RequestLocalData,
    LoopAction {
        id: String,
        loop_id: String,
        action: BotLoopAction,
    },
    AddLoop {
        id: String,
        title: String,
        due_at: Option<i64>,
    },
    DismissSuggestion {
        id: String,
        suggestion_id: String,
    },
    Cost {
        id: String,
    },
    Vendors,
    Team {
        id: String,
    },
    SaveTeam {
        id: String,
        reachable: Vec<String>,
    },
    Room,
    SaveRoom {
        enabled: bool,
        members: Vec<String>,
    },
}

/// `MEMORY.md`, `USER.md`, the suggestions to accept and the screen need headers or bytes: see
/// `bot_file_path` and `bot_screen_plan`.
#[uniffi::export]
pub fn bot_plan(call: BotCall) -> CallPlan {
    use BotCall::*;
    let bot = |id: &str, what: &str| format!("/api/bots/{}{what}", segment(id));
    let act = |path: String| CallPlan::new(RequestMethod::Post, path);
    match call {
        ReadAll => CallPlan::get("/api/bots"),
        State => CallPlan::get("/api/bots/state"),
        Create { bot } => CallPlan::post("/api/bots", bot.json()),
        Detail { id } => CallPlan::get(bot(&id, "")),
        Update { id, patch } => {
            let mut plan = CallPlan::new(RequestMethod::Patch, bot(&id, ""));
            plan.body = Some(patch);
            plan
        }
        Remove { id } => CallPlan::new(RequestMethod::Delete, bot(&id, "")),
        Pause { id } => act(bot(&id, "/pause")),
        Resume { id } => act(bot(&id, "/resume")),
        StopAll => act("/api/bots/stop-all".into()),
        ResumeAll => act("/api/bots/resume-all".into()),
        Journal {
            id,
            before,
            limit,
            inbox_id,
        } => CallPlan::get(bot(&id, "/journal"))
            .query("limit", limit.unwrap_or(50).to_string())
            .maybe("before", before.map(|b| b.to_string()))
            .maybe("inbox", inbox_id),
        Schedules { id } => CallPlan::get(bot(&id, "/schedules")),
        HelperStatus => CallPlan::get("/api/bots/helper"),
        HelperTest => act("/api/bots/helper/test".into()).seconds(45),
        Today { id } => CallPlan::get(bot(&id, "/today")),
        ProactiveSettings { id } => CallPlan::get(bot(&id, "/proactive")),
        SaveProactiveSettings { id, settings } => {
            let mut plan = CallPlan::new(RequestMethod::Put, bot(&id, "/proactive"));
            plan.body = Some(settings);
            plan
        }
        LocalData => CallPlan::get("/api/bots/local-data/status"),
        RequestLocalData => act("/api/bots/local-data/request-access".into()),
        LoopAction {
            id,
            loop_id,
            action,
        } => {
            let what = match action {
                BotLoopAction::MarkDone => "done",
                BotLoopAction::Snooze { .. } => "snooze",
                BotLoopAction::Reopen => "reopen",
                BotLoopAction::Remove => "delete",
            };
            let plan = act(bot(&id, &format!("/loops/{}/{what}", segment(&loop_id))));
            match action {
                BotLoopAction::Snooze {
                    until_ms: Some(until),
                } => plan.body(json!({ "until": until })),
                _ => plan,
            }
        }
        AddLoop { id, title, due_at } => {
            let mut body = json!({ "title": title });
            if let Some(due) = due_at {
                body["dueAt"] = json!(due);
            }
            CallPlan::post(bot(&id, "/loops"), body)
        }
        DismissSuggestion { id, suggestion_id } => act(bot(
            &id,
            &format!("/memory/suggestions/{}/dismiss", segment(&suggestion_id)),
        )),
        Cost { id } => CallPlan::get(bot(&id, "/cost")),
        Vendors => CallPlan::get("/api/bots/native/vendors"),
        Team { id } => CallPlan::get(bot(&id, "/team")),
        SaveTeam { id, reachable } => CallPlan::new(RequestMethod::Put, bot(&id, "/team"))
            .body(json!({ "reachable": reachable })),
        Room => CallPlan::get("/api/bots/room"),
        SaveRoom { enabled, members } => CallPlan::new(RequestMethod::Put, "/api/bots/room")
            .body(json!({ "enabled": enabled, "members": members })),
    }
}

// ---- Memory files ----

/// A text file of a bot, saved with the version that was read, so that no change is lost.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum BotFile {
    /// `MEMORY.md`.
    Memory,
    /// `USER.md`.
    User,
    /// `POST`: adds a suggestion to `MEMORY.md`.
    AcceptSuggestion { suggestion_id: String },
}

/// `GET` gives the text and its version in the header `ETag`. `PUT` sends the text
/// (`text/markdown; charset=utf-8`) with `If-Match`: the version that was read, or none to write
/// over any other.
#[uniffi::export]
pub fn bot_file_path(bot_id: String, file: BotFile) -> String {
    let what = match file {
        BotFile::Memory => "memory".into(),
        BotFile::User => "memory/user".into(),
        BotFile::AcceptSuggestion { suggestion_id } => {
            format!("memory/suggestions/{}/accept", segment(&suggestion_id))
        }
    };
    format!("/api/bots/{}/{what}", segment(&bot_id))
}

/// The version of a text, as the machine computes it: after a save it sends none.
#[uniffi::export]
pub fn bot_file_etag(text: String) -> String {
    let hex: String = Sha256::digest(text.as_bytes())
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect();
    format!("\"{hex}\"")
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum BotFileSave {
    /// The new version, when the machine says it.
    Saved {
        etag: Option<String>,
    },
    /// The file changed since it was read: read it again before writing.
    Conflict,
    Failed {
        message: String,
    },
}

/// `etag`: the header of the answer, whatever its case.
#[uniffi::export]
pub fn bot_file_saved(status: u16, body: String, etag: Option<String>) -> BotFileSave {
    match (status, bot_api_error(status, body.clone())) {
        (_, None) => {
            let from_body = || {
                let o = swift::json_object(&body)?;
                swift::str_of(&o, "etag").map(Into::into)
            };
            BotFileSave::Saved {
                etag: etag.filter(|t| !t.is_empty()).or_else(from_body),
            }
        }
        (409 | 412, _) => BotFileSave::Conflict,
        (_, Some(e)) => BotFileSave::Failed { message: e.message },
    }
}

// ---- Images ----

/// The screen of a bot: the machine holds the request until it changes. `since`: the tag of the
/// image on screen, the header `ETag` without its quotes.
#[uniffi::export]
pub fn bot_screen_plan(bot_id: String, since: Option<String>, wait_ms: u32) -> CallPlan {
    let mut plan = CallPlan::get(format!("/api/bots/{}/screen", segment(&bot_id)))
        .query("waitMs", wait_ms.to_string())
        .maybe("since", since);
    plan.timeout_ms = u64::from(wait_ms) + 15_000;
    plan
}

#[uniffi::export]
pub fn bot_thumb_path(entry_id: String) -> String {
    format!("/api/bots/journal/{}/thumb", segment(&entry_id))
}

/// The path of the capture of an approval card, checked: the card comes from the timeline, and no
/// other address may be fetched. None: show no image.
#[uniffi::export]
pub fn bot_preview_path(path: String) -> Option<String> {
    let trimmed = path.trim_start_matches('/');
    let parts: Vec<&str> = trimmed.split('/').collect();
    let safe = |s: &str| !s.is_empty() && s.bytes().all(is_id_byte);
    matches!(parts[..], ["api", "bots", bot, "cards", request, "preview"] if safe(bot) && safe(request))
        .then(|| format!("/{trimmed}"))
}

/// What to do after a try to load a capture.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum BotPreviewStep {
    Show,
    Retry {
        after_ms: u32,
    },
    /// Say that it is not available.
    Unavailable,
    /// The card was answered and its capture deleted: show nothing.
    Hide,
}

/// `attempt`: 0 for the first try. `drawn`: the bytes gave an image. 15 s per try; until then the
/// place has the shape 16:10.
#[uniffi::export]
pub fn bot_preview_step(attempt: u32, status: u16, drawn: bool) -> BotPreviewStep {
    match status {
        200 if drawn => BotPreviewStep::Show,
        1..=499 if status != 200 => BotPreviewStep::Hide,
        _ if attempt < 2 => BotPreviewStep::Retry {
            after_ms: 600 * (attempt + 1),
        },
        _ => BotPreviewStep::Unavailable,
    }
}

/// Where the bot will act on its capture, in the size it is drawn at.
#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct BotPreviewRing {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

/// `target`: four parts of the image (x, y, width, height), 0 to 1. None when it is not that: the
/// card stays, without a ring. The ring is drawn 4 points wide at least, around the middle.
#[uniffi::export]
pub fn bot_preview_ring(target: Vec<f64>, width: f64, height: f64) -> Option<BotPreviewRing> {
    let [x, y, w, h] = target[..] else {
        return None;
    };
    target
        .iter()
        .all(|v| v.is_finite())
        .then_some(BotPreviewRing {
            x: x * width,
            y: y * height,
            width: w * width,
            height: h * height,
        })
}

/// The settings a template needs after `Create`, when it is proactive; none to send nothing.
#[uniffi::export]
pub fn bot_template_settings_call(bot_id: String, template: BotTemplate) -> Option<CallPlan> {
    let settings = super::today::bot_template_proactive(template)?;
    Some(bot_plan(BotCall::SaveProactiveSettings {
        id: bot_id,
        settings: super::today::bot_proactive_settings_json(settings),
    }))
}

/// Whether a bots stop answer (`bots.stopped` of the key store, on an older machine) says stopped.
pub(super) fn stopped_flag(status: u16, body: &str) -> Option<bool> {
    if status == 404 {
        return Some(false);
    }
    let v: Value = serde_json::from_str(body).ok()?;
    is_ok(status).then(|| swift::as_bool(&v)).flatten()
}
