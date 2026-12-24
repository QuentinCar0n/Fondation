//! The requests that came to the URL of a scheduled task (`WebhookDeliveriesSheet`).

use crate::logic::dates::iso_ms;
use crate::logic::fields::Fields;
use crate::logic::swift;
use crate::logic::text::format::relative_age;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum WebhookDeliveryTone {
    Good,
    Bad,
    Neutral,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct WebhookDelivery {
    pub id: String,
    pub method: String,
    /// "Ran", "Bad signature".
    pub outcome: String,
    pub tone: WebhookDeliveryTone,
    /// "5m".
    pub when: String,
    pub signature_verified: bool,
    pub error: Option<String>,
    /// The error only says why nothing ran.
    pub error_is_note: bool,
}

/// One request in full.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct WebhookDeliveryDetail {
    pub summary: WebhookDelivery,
    /// "Prompt sent to the agent".
    pub prompt_title: String,
    pub prompt: String,
    /// "Empty placeholders: body.id".
    pub missing: Option<String>,
    /// One "name: value" for each line, sorted.
    pub headers: String,
    pub query: String,
    /// "Body" or "Body (truncated)".
    pub body_title: String,
    pub body: String,
}

fn outcome_text(outcome: &str, pending: bool) -> String {
    match outcome {
        "accepted" if pending => "Opened window",
        "accepted" => "Ran",
        "dispatch_failed" => "Run failed",
        "duplicate" => "Duplicate",
        "coalesced" => "Coalesced",
        "filtered" => "Filtered",
        "rejected_signature" => "Bad signature",
        "disabled" => "Task paused",
        "rate_limited" => "Rate limited",
        "expired" => "Too old",
        other => return other.replace('_', " "),
    }
    .into()
}

fn is_pending(f: Fields) -> bool {
    f.flag("pendingWindow") == Some(true)
}

fn delivery(f: Fields, now_ms: i64) -> Option<WebhookDelivery> {
    let outcome = f.text("outcome")?;
    let received = f.text("receivedAt")?;
    let at = iso_ms(&received);
    Some(WebhookDelivery {
        id: f.text("id")?,
        method: f.text("method")?,
        when: at.map_or(received, |at| relative_age(at, now_ms)),
        signature_verified: f.flag("signatureVerified").unwrap_or(false),
        error: f.text("error"),
        error_is_note: matches!(outcome.as_str(), "filtered" | "coalesced"),
        tone: match outcome.as_str() {
            "accepted" => WebhookDeliveryTone::Good,
            "dispatch_failed" | "rejected_signature" | "rate_limited" => WebhookDeliveryTone::Bad,
            _ => WebhookDeliveryTone::Neutral,
        },
        outcome: outcome_text(&outcome, is_pending(f)),
    })
}

/// `GET /api/schedules/<id>/deliveries`. `None`: "Could not load deliveries."
#[uniffi::export]
pub fn webhook_deliveries(json: String, now_ms: i64) -> Option<Vec<WebhookDelivery>> {
    let o = swift::json_object(&json)?;
    Fields(&o).list("deliveries", |f| delivery(f, now_ms))
}

/// `GET /api/schedules/<id>/deliveries/<delivery>`. `None`: "Could not load delivery."
#[uniffi::export]
pub fn webhook_delivery(json: String, now_ms: i64) -> Option<WebhookDeliveryDetail> {
    let o = swift::json_object(&json)?;
    let f = Fields(&o).object("delivery")?;
    let missing = f.texts("missingFields").unwrap_or_default();
    let headers = f.object("headers")?.0.iter();
    let mut headers: Vec<String> = headers
        .map(|(k, v)| format!("{k}: {}", v.as_str().unwrap_or_default()))
        .collect();
    headers.sort_unstable();
    let (title, nothing) = if is_pending(f) {
        (
            "Scheduled run",
            "Run scheduled when the window closes; no run started yet.",
        )
    } else {
        (
            "Prompt sent to the agent",
            "No run was started for this request.",
        )
    };
    let body = if f.flag("bodyTruncated") == Some(true) {
        "Body (truncated)"
    } else {
        "Body"
    };
    Some(WebhookDeliveryDetail {
        summary: delivery(f, now_ms)?,
        prompt_title: title.into(),
        prompt: f.text("renderedPrompt").unwrap_or(nothing.into()),
        missing: (!missing.is_empty())
            .then(|| format!("Empty placeholders: {}", missing.join(", "))),
        headers: headers.join("\n"),
        query: f.text("query").unwrap_or_default(),
        body_title: body.into(),
        body: f
            .text("body")
            .filter(|b| !b.is_empty())
            .unwrap_or("(empty)".into()),
    })
}

/// Written from `SettingsScheduledEditor.swift`: it has no Swift tests.
#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;
    use crate::logic::clock::utc;

    #[test]
    fn requests_say_what_became_of_them() {
        let row = |outcome: &str, pending: bool| {
            json!({"id": "d1", "receivedAt": "2026-12-24T10:00:00Z", "method": "POST",
                "outcome": outcome, "signatureVerified": true, "pendingWindow": pending,
                "missingFields": ["body.id"], "error": null, "headers": {"b": "2", "a": "1"},
                "query": "", "body": "", "bodyTruncated": false, "renderedPrompt": null})
        };
        let now = utc(2026, 12, 24, 10, 5).now_ms;
        let list = |outcome: &str, pending| {
            let json = json!({"deliveries": [row(outcome, pending)]});
            webhook_deliveries(json.to_string(), now).unwrap().remove(0)
        };
        let ran = list("accepted", false);
        assert_eq!((&*ran.outcome, &*ran.when), ("Ran", "5m"));
        assert_eq!(list("accepted", true).outcome, "Opened window");
        let refused = list("rejected_signature", false);
        assert_eq!(refused.tone, WebhookDeliveryTone::Bad);
        assert_eq!(list("some_new_one", false).outcome, "some new one");
        let d = json!({"delivery": row("accepted", true)});
        let d = webhook_delivery(d.to_string(), now).unwrap();
        assert_eq!((&*d.headers, &*d.body), ("a: 1\nb: 2", "(empty)"));
        assert_eq!(d.prompt_title, "Scheduled run");
        assert_eq!(d.missing.as_deref(), Some("Empty placeholders: body.id"));
        assert_eq!(webhook_deliveries("{}".into(), now), None);
    }
}
