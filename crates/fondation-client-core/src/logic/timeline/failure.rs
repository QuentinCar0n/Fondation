//! A failed turn (`TimelineFailureRow.swift`): title, cause, count and what the user can do.

use super::item::Item;
use crate::logic::text::human_error::{describe_error, short_agent_name};

/// Error code of a turn a daemon restart ended.
const RESTARTED: &str = "daemon_restarted";

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TimelineFailure {
    pub title: String,
    pub reason: String,
    /// A usage limit that resets then: write "Resets <time>." in the place of `reason`.
    pub resets_at_ms: Option<i64>,
    /// Times this failure happened in a row; more than 1 shows "3 times".
    pub count: u32,
    pub code: String,
    pub is_restart: bool,
    pub retry: Option<TimelineRetry>,
    /// "Switch account" helps for this cause.
    pub suggests_switch: bool,
    /// "Verify account" opens this address.
    pub verification_url: Option<String>,
    /// Text of "Details", without its last line "Time: <ISO 8601>", which the app adds.
    pub details: String,
}

/// "Retry" of a failure.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TimelineRetry {
    /// Resume the session after a restart; else run the last message again (it adds no message).
    pub resumes: bool,
    /// The message to send to a daemon without the retry route.
    pub text: String,
    pub attachments: Vec<super::item::TimelineAsset>,
    pub help: String,
}

/// What stands around the failure.
pub(crate) struct FailureContext<'a> {
    /// Label of the account that failed, when known.
    pub provider_label: Option<String>,
    /// Account that failed.
    pub provider_id: Option<&'a str>,
    /// Account of the thread now.
    pub current_provider: Option<&'a str>,
    pub model_id: Option<&'a str>,
    pub count: u32,
    /// Last message before the failure that is not a steer.
    pub prompt: Option<&'a Item>,
    /// Nothing runs, nothing happened since, and this connection can write.
    pub can_act: bool,
}

/// Whether a failure can be tried again: a restart always, else the same message on the same account.
fn retry(item: &Item, cx: &FailureContext) -> Option<TimelineRetry> {
    let resumes = item.kind.code.as_deref() == Some(RESTARTED);
    let same_account = cx.provider_id.is_none()
        || cx.current_provider.is_none()
        || cx.provider_id == cx.current_provider;
    let text = cx.prompt.map_or("", Item::text);
    if !cx.can_act || !resumes && (text.is_empty() || !same_account) {
        return None;
    }
    let name = short_agent_name(provider_name(cx));
    let attachments = cx.prompt.and_then(|p| p.kind.attachments.clone());
    Some(TimelineRetry {
        resumes,
        text: text.into(),
        attachments: attachments.unwrap_or_default(),
        help: if resumes {
            format!("Resume {name}'s session where it stopped")
        } else {
            format!("Send the same message again to {name}")
        },
    })
}

/// Label of the account, else a name read from its id.
fn provider_name(cx: &FailureContext) -> Option<String> {
    cx.provider_label
        .clone()
        .or_else(|| cx.provider_id.map(fallback_name))
}

fn fallback_name(id: &str) -> String {
    let lower = id.to_lowercase();
    if lower.contains("claude") {
        return "Claude".into();
    }
    if lower.contains("codex") {
        return "Codex".into();
    }
    let mut chars = id.chars();
    match chars.next() {
        Some(first) => first.to_uppercase().chain(chars).collect(),
        None => String::new(),
    }
}

fn suggests_switch(code: &str) -> bool {
    matches!(
        code,
        "auth"
            | "provider_auth"
            | "usage_limit"
            | "rate_limit"
            | "overloaded"
            | "model_not_found"
            | "unauthorized"
            | "forbidden"
            | "quota"
            | "subscription_sharing_usage_limit_exceeded"
            | "provider_not_found"
            | "account_not_found"
    )
}

pub(crate) fn failure(item: &Item, cx: &FailureContext) -> TimelineFailure {
    let k = &item.kind;
    let name = provider_name(cx);
    let human = describe_error(
        k.code.clone(),
        k.message.clone(),
        k.detail.clone(),
        name.clone(),
    );
    let code = k.code.clone().unwrap_or_default();
    let limited = code == "usage_limit";
    let resets_at_ms = k.reset_at_ms.filter(|ms| limited && *ms > 0);
    let reason = if limited {
        "Try again later.".to_string()
    } else {
        human.cause
    };
    let mut details = vec![format!("{}: {reason}", human.title)];
    if cx.count > 1 {
        details.push(format!("Happened {} times in a row.", cx.count));
    }
    details.push(String::new());
    if let Some(raw) = human.details {
        details.extend([raw, String::new()]);
    }
    let provider = k.provider_instance_id.clone().or(name);
    details.push(format!(
        "Provider: {}",
        provider.unwrap_or_else(|| "unknown".into())
    ));
    let names_model = k.detail.as_ref().is_some_and(|d| d.contains("Model: "));
    if let Some(model) = cx.model_id.filter(|m| !m.is_empty() && !names_model) {
        details.push(format!("Model: {model}"));
    }
    if !code.is_empty() {
        details.push(format!("Code: {code}"));
    }
    details.push(format!("Thread: {}", item.thread_id));
    if !item.run_id.is_empty() {
        details.push(format!("Run: {}", item.run_id));
    }
    TimelineFailure {
        title: human.title,
        reason,
        resets_at_ms,
        count: cx.count,
        is_restart: code == RESTARTED,
        retry: retry(item, cx),
        suggests_switch: suggests_switch(&code),
        verification_url: k.verification_url.clone(),
        details: details.join("\n"),
        code,
    }
}

/// Short age of a failure: "now", "5 min ago", "2 hr ago". None from a day on: write the date
/// ("Dec 14").
#[uniffi::export]
pub fn timeline_failure_age(created_at_ms: i64, now_ms: i64) -> Option<String> {
    let s = (now_ms - created_at_ms) as f64 / 1000.0;
    if s < 60.0 {
        Some("now".into())
    } else if s < 3600.0 {
        Some(format!("{} min ago", (s / 60.0) as i64))
    } else if s < 86_400.0 {
        Some(format!("{} hr ago", (s / 3600.0) as i64))
    } else {
        None
    }
}

/// What the answer of `POST /api/threads/<id>/retry-turn` means.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum TimelineRetryOutcome {
    Started,
    /// A daemon without that route: send `TimelineRetry.text` as a message.
    Unsupported,
    Refused,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TimelineRetryResult {
    pub outcome: TimelineRetryOutcome,
    /// The answer carries a reason to show (422 no account, 429 too many tries); a double tap (409)
    /// needs nothing.
    pub shows_refusal: bool,
}

#[uniffi::export]
pub fn timeline_retry_result(status: u16) -> TimelineRetryResult {
    let outcome = match status {
        200..=299 => TimelineRetryOutcome::Started,
        404 | 405 => TimelineRetryOutcome::Unsupported,
        _ => TimelineRetryOutcome::Refused,
    };
    TimelineRetryResult {
        shows_refusal: matches!(status, 422 | 429),
        outcome,
    }
}
