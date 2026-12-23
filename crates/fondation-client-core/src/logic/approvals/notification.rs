//! An approval in a notification (`ApprovalNotification.swift`): its payload, its short words and
//! the texts of what became of the answer.

use std::collections::HashMap;

use crate::logic::swift;

/// Keys of the payload, shared by the app and what draws the notification.
const COMMAND: &str = "approvalCommand";
const SOURCE: &str = "approvalSource";
const MACHINE: &str = "approvalMachine";
const BOT_NAME: &str = "approvalBotName";
const PREVIEW_FILE: &str = "approvalPreviewFile";
const PREVIEW_TARGET: &str = "approvalPreviewTarget";
/// Marks a result: quiet, without actions.
pub const RESULT: &str = "approvalResult";

#[derive(Debug, Clone, Default, PartialEq, uniffi::Record)]
pub struct ApprovalNotificationContent {
    pub command: Option<String>,
    /// Project or bot name.
    pub source: Option<String>,
    pub machine: Option<String>,
    /// Set on a bot's card: its initial shows instead of a folder.
    pub bot_name: Option<String>,
    pub preview_file: Option<String>,
    /// Ring on the capture, in fractions of the image.
    pub preview_target: Option<Vec<f64>>,
}

#[uniffi::export]
pub fn parse_approval_notification(info: HashMap<String, String>) -> ApprovalNotificationContent {
    let s = |key: &str| {
        info.get(key)
            .map(|v| swift::trim(v).to_string())
            .filter(|v| !v.is_empty())
    };
    ApprovalNotificationContent {
        command: s(COMMAND),
        source: s(SOURCE),
        machine: s(MACHINE),
        bot_name: s(BOT_NAME),
        preview_file: s(PREVIEW_FILE),
        preview_target: s(PREVIEW_TARGET).and_then(|t| decode_target(&t)),
    }
}

/// The payload to post. The command is cut at 600 characters.
#[uniffi::export]
pub fn approval_notification_payload(
    content: ApprovalNotificationContent,
) -> HashMap<String, String> {
    let target = content.preview_target.as_deref().and_then(encode_target);
    [
        (
            COMMAND,
            content.command.map(|c| swift::prefix(&c, 600).to_string()),
        ),
        (SOURCE, content.source),
        (MACHINE, content.machine),
        (BOT_NAME, content.bot_name),
        (PREVIEW_FILE, content.preview_file),
        (PREVIEW_TARGET, target),
    ]
    .into_iter()
    .filter_map(|(k, v)| Some((k.to_string(), v?)))
    .collect()
}

fn encode_target(t: &[f64]) -> Option<String> {
    let ok = t.len() == 4 && t.iter().all(|v| v.is_finite());
    // `{:?}` writes 1 as `1.0`, as Swift does.
    ok.then(|| {
        t.iter()
            .map(|v| format!("{v:?}"))
            .collect::<Vec<_>>()
            .join(",")
    })
}

fn decode_target(s: &str) -> Option<Vec<f64>> {
    let t: Vec<f64> = s
        .split(',')
        .filter_map(|p| swift::trim_spaces(p).parse().ok())
        .collect();
    (t.len() == 4 && t.iter().all(|v| v.is_finite())).then_some(t)
}

/// `notes-app · MacBook Pro · now`. `relative_date`: the short relative date of the platform,
/// used from 30 s on.
#[uniffi::export]
pub fn approval_context_line(
    source: Option<String>,
    machine: Option<String>,
    age_seconds: f64,
    relative_date: String,
) -> String {
    let age = if age_seconds < 30.0 {
        "now".into()
    } else {
        relative_date
    };
    [source.unwrap_or_default(), machine.unwrap_or_default(), age]
        .into_iter()
        .filter(|p| !p.is_empty())
        .collect::<Vec<_>>()
        .join(" · ")
}

/// What is being answered, on one line of 48 characters at most.
#[uniffi::export]
pub fn approval_short_summary(command: Option<String>, fallback: Option<String>) -> String {
    let line = [&command, &fallback]
        .into_iter()
        .flatten()
        .filter_map(|t| swift::lines(t).next())
        .map(swift::trim_spaces)
        .find(|l| !l.is_empty())
        .unwrap_or_default();
    if swift::count(line) > 48 {
        format!("{}…", swift::prefix(line, 47))
    } else {
        line.into()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn payload_parsing() {
        let info = [
            (COMMAND, " git push "),
            (PREVIEW_TARGET, "0.1,0.2, 0.3,0.4"),
            (SOURCE, ""),
        ]
        .map(|(k, v)| (k.to_string(), v.to_string()));
        let c = parse_approval_notification(HashMap::from(info));
        assert_eq!(
            (c.command.as_deref(), c.source.as_deref()),
            (Some("git push"), None)
        );
        assert_eq!(c.preview_target, Some(vec![0.1, 0.2, 0.3, 0.4]));
        assert_eq!(decode_target("1,2"), None);
        assert_eq!(
            encode_target(&[1.0, 0.5, 0.1, 0.1]).as_deref(),
            Some("1.0,0.5,0.1,0.1")
        );
        assert_eq!(encode_target(&[f64::NAN, 0.5, 0.1, 0.1]), None);
        assert_eq!(
            parse_approval_notification(approval_notification_payload(c.clone())),
            c
        );
    }

    #[test]
    fn context_and_summary() {
        let line = |s: Option<&str>, m: Option<&str>, age| {
            approval_context_line(
                s.map(Into::into),
                m.map(Into::into),
                age,
                "2 min. ago".into(),
            )
        };
        assert_eq!(
            line(Some("notes-app"), Some("MacBook Pro"), 0.0),
            "notes-app · MacBook Pro · now"
        );
        assert_eq!(line(None, Some(""), 0.0), "now");
        assert_eq!(line(Some("a"), None, 30.0), "a · 2 min. ago");
        let short = |c: Option<&str>, f: Option<&str>| {
            approval_short_summary(c.map(Into::into), f.map(Into::into))
        };
        assert_eq!(short(Some("git push\nmore"), Some("x")), "git push");
        assert_eq!(short(None, Some("Run tests")), "Run tests");
        assert_eq!(short(Some(" "), None), "");
        assert_eq!(swift::count(&short(Some(&"a".repeat(60)), None)), 48);
    }
}
