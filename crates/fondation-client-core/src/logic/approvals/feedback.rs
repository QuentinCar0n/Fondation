//! Texts of the report an agent wants to send to the Fondation team
//! (`MobileThreadARequestCards.swift`).

use serde_json::Value;

use super::ItemKind;

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FeedbackField {
    pub label: String,
    pub value: String,
}

/// One line of the outline of the conversation.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FeedbackTraceLine {
    pub line: String,
    /// The message, on a second line.
    pub text: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FeedbackTrace {
    /// `Outline of 3 recent turns, message text of the last turn`.
    pub summary: String,
    /// Under the switch "Include the conversation".
    pub hint: String,
    pub lines: Vec<FeedbackTraceLine>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FeedbackCard {
    pub request_id: Option<String>,
    /// Everything that is sent, in reading order.
    pub fields: Vec<FeedbackField>,
    pub trace: Option<FeedbackTrace>,
    /// `Feedback for the Fondation team · Sent`, once answered.
    pub answered: Option<String>,
    pub declined: bool,
    /// The answered card shows the outline only when it was sent.
    pub sent_conversation: bool,
}

fn number(v: &Value, key: &str) -> Option<i64> {
    v.get(key)?.as_i64()
}

fn text<'a>(v: &'a Value, key: &str) -> Option<&'a str> {
    v.get(key)?.as_str()
}

fn fields(preview: Option<&Value>, prompt: Option<&str>) -> Vec<FeedbackField> {
    let Some(p) = preview else {
        return prompt
            .filter(|t| !t.is_empty())
            .map(|t| FeedbackField {
                label: "About".into(),
                value: t.into(),
            })
            .into_iter()
            .collect();
    };
    let kind = match text(p, "kind") {
        Some("bug") => "Bug",
        Some("confusing") => "Confusing",
        Some("missing_capability") => "Missing capability",
        Some("wrong_docs") => "Wrong docs",
        _ => "Other",
    };
    [
        ("Kind", Some(kind)),
        ("About", text(p, "subject")),
        ("Expected", text(p, "expected")),
        ("Happened", text(p, "actual")),
        ("Did instead", text(p, "workaround")),
    ]
    .into_iter()
    .filter_map(|(label, value)| {
        let value = value.filter(|v| !v.is_empty())?;
        Some(FeedbackField {
            label: label.into(),
            value: value.into(),
        })
    })
    .collect()
}

fn trace_line(e: &Value) -> FeedbackTraceLine {
    let what = if text(e, "type") == Some("tool") {
        let duration = e
            .get("duration_ms")
            .and_then(Value::as_u64)
            .map(|ms| match ms {
                0..10_000 => format!("{:.1} s", ms as f64 / 1000.0),
                _ => format!("{:.0} s", ms as f64 / 1000.0),
            });
        [
            Some(text(e, "tool").unwrap_or("tool")),
            text(e, "outcome"),
            duration.as_deref(),
        ]
        .into_iter()
        .flatten()
        .collect::<Vec<_>>()
        .join(" · ")
    } else {
        let who = if text(e, "type") == Some("user") {
            "You"
        } else {
            "Agent"
        };
        let n = number(e, "length").unwrap_or(0);
        let unit = if n == 1 { "character" } else { "characters" };
        format!("{who} · {n} {unit}")
    };
    FeedbackTraceLine {
        line: format!("Turn {} · {what}", number(e, "turn").unwrap_or(0)),
        text: text(e, "text").map(Into::into),
    }
}

fn trace(t: &Value) -> FeedbackTrace {
    let entries = t.get("entries").and_then(Value::as_array);
    let entries = entries.map_or(&[][..], Vec::as_slice);
    let turns = number(t, "turns").unwrap_or(0);
    // Turns counted from the oldest one that has text.
    let span = entries
        .iter()
        .filter(|e| text(e, "text").is_some())
        .map(|e| number(e, "turn").unwrap_or(0))
        .min()
        .map_or(0, |oldest| turns - oldest + 1);
    let outline = match turns {
        1 => "1 recent turn".into(),
        n => format!("{n} recent turns"),
    };
    let messages = match span {
        0 => "no message text".into(),
        1 => "message text of the last turn".into(),
        n => format!("message text of the last {n} turns"),
    };
    let cut = if t.get("truncated").and_then(Value::as_bool) == Some(true) {
        ", shortened to fit"
    } else {
        ""
    };
    let last = match span {
        1 => "turn".into(),
        n => format!("{n} turns"),
    };
    FeedbackTrace {
        summary: format!("Outline of {outline}, {messages}{cut}"),
        hint: format!("Adds the text of your messages and the agent's replies in the last {last}."),
        lines: entries.iter().map(trace_line).collect(),
    }
}

/// From the raw `kind` of a `feedback_request` item.
#[uniffi::export]
pub fn feedback_card(kind_json: String) -> Option<FeedbackCard> {
    let k = ItemKind::parse(&kind_json)?;
    let response = k.str("response");
    let declined = response == Some("decline");
    Some(FeedbackCard {
        request_id: k.string("request_id"),
        fields: fields(k.get("preview"), k.str("prompt")),
        trace: k.get("trace").map(trace),
        answered: response.map(|_| {
            let what = if declined { "Not sent" } else { "Sent" };
            format!("Feedback for the Fondation team · {what}")
        }),
        declined,
        sent_conversation: response == Some("send_with_conversation"),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn card(kind: Value) -> FeedbackCard {
        feedback_card(kind.to_string()).unwrap()
    }

    /// Written from `MobileFeedbackText`.
    #[test]
    fn fields_come_in_reading_order_without_the_empty_ones() {
        let c = card(
            json!({"preview":{"kind":"wrong_docs","subject":"S","expected":"","workaround":"W"}}),
        );
        let f: Vec<_> = c
            .fields
            .iter()
            .map(|f| (f.label.as_str(), f.value.as_str()))
            .collect();
        assert_eq!(
            f,
            [("Kind", "Wrong docs"), ("About", "S"), ("Did instead", "W")]
        );
        assert_eq!(card(json!({"prompt":"P"})).fields[0].label, "About");
        assert!(card(json!({"prompt":""})).fields.is_empty());
        assert_eq!(
            card(json!({"preview":{"kind":"new"}})).fields[0].value,
            "Other"
        );
    }

    #[test]
    fn the_outline_says_what_leaves() {
        let t = card(json!({"trace":{"turns":5,"truncated":true,"entries":[
            {"type":"user","turn":4,"length":1,"text":"a"},
            {"type":"tool","turn":4,"tool":"bash","outcome":"ok","duration_ms":1234},
            {"type":"tool","turn":5,"duration_ms":12_600},
            {"type":"assistant","turn":5,"length":20,"text":"b"}]}}))
        .trace
        .unwrap();
        assert_eq!(
            t.summary,
            "Outline of 5 recent turns, message text of the last 2 turns, shortened to fit"
        );
        assert_eq!(
            t.hint,
            "Adds the text of your messages and the agent's replies in the last 2 turns."
        );
        let lines: Vec<_> = t.lines.iter().map(|l| l.line.as_str()).collect();
        assert_eq!(
            lines,
            [
                "Turn 4 · You · 1 character",
                "Turn 4 · bash · ok · 1.2 s",
                "Turn 5 · tool · 13 s",
                "Turn 5 · Agent · 20 characters"
            ]
        );
        assert_eq!(t.lines[0].text.as_deref(), Some("a"));
        let one = card(json!({"trace":{"turns":1}})).trace.unwrap();
        assert_eq!(one.summary, "Outline of 1 recent turn, no message text");
    }

    #[test]
    fn answered_reports_say_whether_they_left() {
        let c = card(json!({"response":"decline"}));
        assert_eq!(
            (c.answered.as_deref(), c.declined),
            (Some("Feedback for the Fondation team · Not sent"), true)
        );
        let c = card(json!({"response":"send_with_conversation"}));
        assert!(c.sent_conversation && c.answered.unwrap().ends_with("Sent"));
        assert_eq!(card(json!({})).answered, None);
    }
}
