//! What a notification or a live tile says of a bot (`FondationBotActivity.swift`). The names of
//! tools and apps come from the model or from a webhook: only plain ones show, never a typed text.

use std::sync::{Arc, Mutex};

use unicode_properties::{GeneralCategory as G, UnicodeGeneralCategory};

use super::model::BotStatus;
use super::words::bot_status_label;
use crate::logic::swift::{self, is_newline};
use crate::logic::swift_text::{is_space, longer_than, prefix};
use crate::logic::timeline::{TimelineModel, Type};

const UNKNOWN_APP: &str = "an unknown app";
const REPORT_LIMIT: usize = 140;

/// A status of the wire as a headline: "Working", "Needs you"; "Unknown" when it is empty.
#[uniffi::export]
pub fn bot_headline(status: String) -> String {
    match BotStatus::from_wire(&status) {
        BotStatus::Unknown { .. } => {
            let words: Vec<&str> = status.split('_').filter(|w| !w.is_empty()).collect();
            let words = words.join(" ").to_lowercase();
            match swift::trim_spaces(&words) {
                "" => "Unknown".into(),
                words => super::wire::capitalized(words),
            }
        }
        known => bot_status_label(known),
    }
}

/// Whether a tile stays: it starts on "working" and ends on any status but these.
#[uniffi::export]
pub fn is_bot_live(status: String) -> bool {
    matches!(status.as_str(), "working" | "waiting_approval" | "paused")
}

/// Without control and invisible characters; the line feeds stay.
fn stripped(s: &str) -> String {
    let hidden = |c: &char| {
        *c != '\n'
            && matches!(
                c.general_category(),
                G::Control | G::Format | G::LineSeparator | G::ParagraphSeparator
            )
    };
    s.chars().filter(|c| !hidden(c)).collect()
}

fn safe_name(s: &str) -> Option<String> {
    let plain = |b: u8| b.is_ascii_alphanumeric() || b"._ -".contains(&b);
    ((1..=40).contains(&s.len()) && s.bytes().all(plain)).then(|| s.into())
}

fn safe_tool(tool: &str) -> String {
    safe_name(swift::trim(&stripped(tool))).unwrap_or_else(|| "a tool".into())
}

/// `com.apple.TextEdit` as "TextEdit"; a name with a space stays whole.
fn short_app(app: &str) -> Option<String> {
    let app = stripped(app);
    let app = swift::trim(&app);
    if app.is_empty() {
        return None;
    }
    let short = if app.contains(' ') {
        app
    } else {
        app.split('.').rfind(|p| !p.is_empty()).unwrap_or(app)
    };
    Some(safe_name(short).unwrap_or_else(|| "an app".into()))
}

/// "type · TextEdit".
#[uniffi::export]
pub fn bot_action_line(tool: String, app: Option<String>) -> String {
    let tool = safe_tool(&tool);
    match app.and_then(|a| short_app(&a)) {
        Some(app) => format!("{tool} \u{B7} {app}"),
        None => tool,
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotNotificationText {
    pub title: String,
    pub body: String,
}

fn named(bot_name: &str) -> &str {
    match swift::trim(bot_name) {
        "" => "Your bot",
        name => name,
    }
}

/// A card waits. `card_title`: "type in com.apple.TextEdit"; its detail is never read.
#[uniffi::export]
pub fn bot_approval_notification(
    bot_name: String,
    card_title: Option<String>,
) -> BotNotificationText {
    let title = card_title.unwrap_or_default();
    let body = match swift::trim(&title).split_once(" in ") {
        None => "Waiting for your approval".into(),
        Some((tool, UNKNOWN_APP)) => format!("{} in {UNKNOWN_APP}", safe_tool(tool)),
        Some((tool, app)) => format!(
            "{} in {}",
            safe_tool(tool),
            short_app(app).unwrap_or_else(|| "an app".into())
        ),
    };
    BotNotificationText {
        title: format!("{} needs you", named(&bot_name)),
        body,
    }
}

/// The first line of the report of a turn, 140 characters at most.
fn report_line(report: &str) -> String {
    let text = stripped(report);
    let junk = |c: char| is_space(c) || "#>*-".contains(c);
    let mut lines = text.split(is_newline).map(|l| l.trim_matches(junk));
    match lines.find(|l| !l.is_empty()) {
        None => "Finished".into(),
        Some(l) if longer_than(l, REPORT_LIMIT) => format!("{}…", prefix(l, REPORT_LIMIT - 1)),
        Some(l) => l.into(),
    }
}

/// A turn ended. `report`: `bot_trusted_report`, none when there is no report to trust.
#[uniffi::export]
pub fn bot_finished_body(bot_name: String, report: Option<String>) -> String {
    match report.filter(|r| !swift::trim(r).is_empty()) {
        Some(r) => report_line(&r),
        None => format!("{} finished a turn", named(&bot_name)),
    }
}

/// The report of a turn the user typed, for a notification. A schedule, a webhook or an agent
/// started the others: their words may come from anybody, and do not show.
#[uniffi::export]
pub fn bot_trusted_report(timeline: &TimelineModel, run_id: Option<String>) -> Option<String> {
    let run_id = run_id.filter(|r| !r.is_empty())?;
    let (_, items) = timeline.loaded();
    let run = || items.iter().filter(|i| i.run_id == run_id);
    let first = run().find(|i| i.is(Type::UserMessage))?;
    if first.kind.sender.is_some() {
        return None;
    }
    let last = run().rfind(|i| i.is(Type::AssistantMessage))?;
    last.kind.text.clone()
}

/// The occurrence of a notice about a card, so that an answer from the notification finds it.
#[uniffi::export]
pub fn bot_card_occurrence(request_id: String) -> String {
    format!("card:{request_id}")
}

/// The card a notification was about, while it is still open; none otherwise: never answer
/// another card in its place.
#[uniffi::export]
pub fn bot_card_to_answer(
    occurrence: Option<String>,
    open_requests: Vec<String>,
) -> Option<String> {
    let occurrence = occurrence?;
    let id = occurrence
        .strip_prefix("card:")
        .filter(|id| !id.is_empty())?;
    open_requests.into_iter().find(|r| r == id)
}

/// Updates of a tile, 3 s apart at least.
#[derive(Default, uniffi::Object)]
pub struct BotTileThrottle {
    last: Mutex<Option<i64>>,
}

#[uniffi::export]
impl BotTileThrottle {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::default()
    }

    pub fn allow(&self, now_ms: i64) -> bool {
        let mut last = self.last.lock().unwrap_or_else(|p| p.into_inner());
        if last.is_some_and(|l| now_ms - l < 3_000) {
            return false;
        }
        *last = Some(now_ms);
        true
    }

    pub fn reset(&self) {
        *self.last.lock().unwrap_or_else(|p| p.into_inner()) = None;
    }
}
