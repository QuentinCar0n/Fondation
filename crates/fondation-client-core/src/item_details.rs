//! What a timeline row shows beside its text: the fields of the item's kind, flat and optional,
//! as in the Apple apps' `TurnItemKindDTO`. Which ones are set follows from `item_type`.
//!
//! Read from the JSON of the item, not from the typed `TurnItemKind`: a field is filled by its
//! wire name whatever the kind, and one that does not parse is left out alone.

use serde::de::DeserializeOwned;
use serde::{Deserialize, Deserializer, Serialize};
use serde_json::Value;

/// A stored file (`GET /api/assets/{hash_blake3}`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct AssetView {
    pub hash_blake3: String,
    #[serde(default)]
    pub filename: String,
    #[serde(default)]
    pub mime: String,
    #[serde(default)]
    pub size_bytes: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct TodoView {
    pub title: String,
    /// "pending", "in_progress" or "completed".
    pub status: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct ItemQuestionOption {
    pub label: String,
    #[serde(default)]
    pub description: Option<String>,
    #[serde(default)]
    pub value: Option<String>,
    #[serde(default)]
    pub preview: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct ItemQuestion {
    pub id: String,
    #[serde(default)]
    pub header: String,
    pub question: String,
    #[serde(default)]
    pub options: Vec<ItemQuestionOption>,
    #[serde(default)]
    pub multi_select: bool,
    #[serde(default)]
    pub min_selections: Option<u32>,
    #[serde(default)]
    pub allow_custom_answer: Option<bool>,
    #[serde(default)]
    pub initial_answer: Option<String>,
    #[serde(default)]
    pub required: Option<bool>,
}

/// The answer given to one question: a free text is one value.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct AnswerView {
    pub question_id: String,
    pub values: Vec<String>,
}

/// A decided approval: "approve_once", "approve_session" or "deny" (with the user's words).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct DecisionView {
    pub decision: String,
    #[serde(default)]
    pub feedback: Option<String>,
}

/// Who sent a message that the user did not type.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct SenderView {
    pub attribution: String,
    #[serde(default)]
    pub label: Option<String>,
    #[serde(default)]
    pub thread_id: Option<String>,
    #[serde(default)]
    pub task_id: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct HandoffCandidateView {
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

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct SecretFieldView {
    pub name: String,
    pub label: String,
    #[serde(default)]
    pub placeholder: Option<String>,
    #[serde(default)]
    pub secret: Option<bool>,
}

/// Fields of a timeline item, by their wire names. `text` and `streaming` are on
/// `TimelineItemView`. `html` and `app_html` can weigh megabytes and stay in the raw JSON
/// (`timeline_item_json`), as do the parts named `*_json` in full.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, uniffi::Record)]
#[serde(default)]
pub struct ItemDetails {
    // Messages.
    #[serde(deserialize_with = "lenient")]
    pub is_steer: Option<bool>,
    #[serde(deserialize_with = "lenient")]
    pub attachments: Option<Vec<AssetView>>,
    #[serde(deserialize_with = "lenient")]
    pub sender: Option<SenderView>,
    #[serde(deserialize_with = "lenient")]
    pub collapsed: Option<bool>,
    // Plans and lists.
    #[serde(deserialize_with = "lenient")]
    pub title: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub markdown: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub approved: Option<bool>,
    #[serde(deserialize_with = "lenient")]
    pub items: Option<Vec<TodoView>>,
    // Tools.
    #[serde(deserialize_with = "lenient")]
    pub command_id: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub command: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub cwd: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub exit_code: Option<i32>,
    #[serde(deserialize_with = "lenient")]
    pub duration_ms: Option<u64>,
    #[serde(deserialize_with = "lenient")]
    pub path: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub added: Option<u32>,
    #[serde(deserialize_with = "lenient")]
    pub removed: Option<u32>,
    #[serde(deserialize_with = "lenient")]
    pub status: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub query: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub matches: Option<u32>,
    #[serde(deserialize_with = "lenient")]
    pub results: Option<u32>,
    #[serde(deserialize_with = "lenient")]
    pub name: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub summary: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub server: Option<String>,
    /// The tool result has an app view: its page is `app_html` in the raw JSON.
    #[serde(rename = "app_html", deserialize_with = "present", skip_serializing)]
    pub has_app_html: bool,
    // Sub-agents.
    #[serde(deserialize_with = "lenient")]
    pub subagent_id: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub role: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub child_thread_id: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub started_at_ms: Option<i64>,
    #[serde(deserialize_with = "lenient")]
    pub ended_at_ms: Option<i64>,
    #[serde(deserialize_with = "lenient")]
    pub pending_request_kind: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub outcome: Option<String>,
    // Requests.
    #[serde(deserialize_with = "lenient")]
    pub request_id: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub hook_digest: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub subagent_name: Option<String>,
    #[serde(deserialize_with = "decision")]
    pub decision: Option<DecisionView>,
    #[serde(deserialize_with = "lenient")]
    pub preview_path: Option<String>,
    /// `[x, y, width, height]` in pixels of the preview.
    #[serde(deserialize_with = "lenient")]
    pub preview_target: Option<Vec<f64>>,
    #[serde(deserialize_with = "lenient")]
    pub prompt: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub options: Option<Vec<String>>,
    #[serde(deserialize_with = "lenient")]
    pub answer: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub answer_attachments: Option<Vec<AssetView>>,
    #[serde(deserialize_with = "lenient")]
    pub multi_select: Option<bool>,
    #[serde(deserialize_with = "lenient")]
    pub questions: Option<Vec<ItemQuestion>>,
    #[serde(deserialize_with = "answers")]
    pub answers: Option<Vec<AnswerView>>,
    #[serde(deserialize_with = "lenient")]
    pub dismissible: Option<bool>,
    #[serde(deserialize_with = "lenient")]
    pub label: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub delivery: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub answered: Option<bool>,
    #[serde(deserialize_with = "lenient")]
    pub placeholder: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub fields: Option<Vec<SecretFieldView>>,
    #[serde(deserialize_with = "lenient")]
    pub tab_id: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub reasons: Option<Vec<String>>,
    #[serde(deserialize_with = "lenient")]
    pub hint: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub url: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub target_env_id: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub candidates: Option<Vec<HandoffCandidateView>>,
    #[serde(deserialize_with = "lenient")]
    pub response: Option<String>,
    /// The report of a feedback request, a JSON object.
    #[serde(rename = "preview", deserialize_with = "as_json")]
    pub preview_json: Option<String>,
    /// The steps joined to a feedback report, a JSON object.
    #[serde(rename = "trace", deserialize_with = "as_json")]
    pub trace_json: Option<String>,
    // Marks of the thread.
    #[serde(deserialize_with = "lenient")]
    pub checkpoint_id: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub git_ref: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub tokens_before: Option<u64>,
    #[serde(deserialize_with = "lenient")]
    pub tokens_after: Option<u64>,
    #[serde(deserialize_with = "lenient")]
    pub background_fork: Option<bool>,
    #[serde(deserialize_with = "lenient")]
    pub from_provider: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub to_provider: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub from_model: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub to_model: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub source_thread_id: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub source_ordinal: Option<u64>,
    #[serde(deserialize_with = "lenient")]
    pub target_thread_id: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub side_chat: Option<bool>,
    #[serde(deserialize_with = "lenient")]
    pub environment_id: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub initial_branch: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub reason: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub settled: Option<bool>,
    // Notices and errors.
    #[serde(deserialize_with = "lenient")]
    pub level: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub message: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub body: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub code: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub detail: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub reset_at_ms: Option<i64>,
    #[serde(deserialize_with = "lenient")]
    pub verification_url: Option<String>,
    #[serde(deserialize_with = "lenient")]
    pub provider_instance_id: Option<String>,
    // Cards.
    #[serde(deserialize_with = "lenient")]
    pub height_px: Option<u32>,
    /// The opening card of a workflow (title, phases, members, script), a JSON object.
    #[serde(rename = "workflow", deserialize_with = "as_json")]
    pub workflow_json: Option<String>,
}

/// The coordinates of `preview_target` are always finite.
impl Eq for ItemDetails {}

fn lenient<'de, D: Deserializer<'de>, T: DeserializeOwned>(d: D) -> Result<Option<T>, D::Error> {
    let v = Value::deserialize(d)?;
    Ok(serde_json::from_value::<Option<T>>(v).unwrap_or(None))
}

fn present<'de, D: Deserializer<'de>>(d: D) -> Result<bool, D::Error> {
    Ok(!Value::deserialize(d)?.is_null())
}

/// An object as its JSON text. A text that is already one (our own cache) stays.
fn as_json<'de, D: Deserializer<'de>>(d: D) -> Result<Option<String>, D::Error> {
    Ok(match Value::deserialize(d)? {
        Value::Null => None,
        Value::String(s) => Some(s),
        v => Some(v.to_string()),
    })
}

/// `"approve_once"`, `"approve_session"`, `"deny"` or `{"deny": {"feedback": ..}}`.
fn decision<'de, D: Deserializer<'de>>(d: D) -> Result<Option<DecisionView>, D::Error> {
    Ok(match Value::deserialize(d)? {
        Value::String(decision) => Some(DecisionView {
            decision,
            feedback: None,
        }),
        Value::Object(o) if o.contains_key("deny") => Some(DecisionView {
            decision: "deny".into(),
            feedback: o["deny"]["feedback"].as_str().map(str::to_string),
        }),
        v => serde_json::from_value(v).ok(),
    })
}

/// `{"<question id>": "text" | ["a", "b"]}`, in the order of the ids.
fn answers<'de, D: Deserializer<'de>>(d: D) -> Result<Option<Vec<AnswerView>>, D::Error> {
    Ok(match Value::deserialize(d)? {
        Value::Object(o) => Some(
            o.into_iter()
                .map(|(question_id, v)| AnswerView {
                    question_id,
                    values: match v {
                        Value::String(s) => vec![s],
                        v => serde_json::from_value(v).unwrap_or_default(),
                    },
                })
                .collect(),
        ),
        v => serde_json::from_value(v).ok(),
    })
}

impl ItemDetails {
    /// From the `kind` object of an item.
    pub(crate) fn from_kind(kind: Value) -> Self {
        serde_json::from_value(kind).unwrap_or_default()
    }

    /// The `kind` these fields came from, without its type, its text and its pages.
    pub(crate) fn to_kind(&self) -> Value {
        let mut kind = serde_json::to_value(self).unwrap_or_default();
        for name in ["preview", "trace", "workflow"] {
            let object = kind[name]
                .as_str()
                .and_then(|s| serde_json::from_str(s).ok());
            kind[name] = object.unwrap_or(Value::Null);
        }
        if let Some(fields) = kind.as_object_mut() {
            fields.retain(|name, v| !v.is_null() && name != "app_html");
        }
        kind
    }

    #[cfg(test)]
    fn of(kind: &fondation_protocol::TurnItemKind) -> Self {
        Self::from_kind(serde_json::to_value(kind).unwrap_or_default())
    }
}

/// `kind.type`, kept for a kind this build does not know.
pub(crate) fn type_name(kind: &Value) -> String {
    kind["type"].as_str().unwrap_or("unknown").to_string()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    /// Every field name the daemon can send in a kind is a field here, or listed as raw only.
    #[test]
    fn no_field_of_the_protocol_is_forgotten() {
        // A checkout on Windows may have "\r\n" at the end of the lines.
        let source = include_str!("../../fondation-protocol/src/lib.rs").replace("\r\n", "\n");
        let start = source.find("pub enum TurnItemKind {").unwrap();
        let body = &source[start..start + source[start..].find("\n}\n").unwrap()];
        let known = include_str!("item_details.rs");
        let raw_only = ["text", "streaming", "html"];
        let renamed = ["app_html", "preview", "trace", "workflow"];
        let mut seen = 0;
        for line in body.lines() {
            let Some((name, _)) = line.trim().split_once(": ") else {
                continue;
            };
            if !name.chars().all(|c| c.is_ascii_lowercase() || c == '_') {
                continue;
            }
            seen += 1;
            assert!(
                raw_only.contains(&name)
                    || renamed.contains(&name) && known.contains(&format!("rename = \"{name}\""))
                    || known.contains(&format!("pub {name}: ")),
                "{name} is missing from ItemDetails"
            );
        }
        assert!(seen > 90, "the protocol was read: {seen}");
    }

    #[test]
    fn requests_and_their_answers() {
        let d = ItemDetails::from_kind(json!({
            "type": "user_input_request", "request_id": "q", "prompt": "Which?", "options": ["a"],
            "answers": {"x": "free", "y": ["1", "2"]}, "multi_select": true,
            "questions": [{"id": "x", "question": "?", "options": [{"label": "L"}]}],
        }));
        assert_eq!(d.options.as_deref(), Some(&["a".to_string()][..]));
        let answers = d.answers.clone().unwrap();
        assert_eq!(answers[0].values, ["free"]);
        assert_eq!(answers[1].values, ["1", "2"]);
        assert_eq!(d.questions.as_ref().unwrap()[0].options[0].label, "L");
        // The offline cache writes and reads the same value.
        let text = serde_json::to_string(&d).unwrap();
        assert_eq!(serde_json::from_str::<ItemDetails>(&text).unwrap(), d);
    }

    #[test]
    fn decisions_in_every_wire_form() {
        use fondation_protocol::ApprovalDecision as A;
        let read = |a: A| {
            ItemDetails::from_kind(json!({"decision": a}))
                .decision
                .map(|d| (d.decision, d.feedback))
        };
        assert_eq!(read(A::ApproveOnce), Some(("approve_once".into(), None)));
        assert_eq!(
            read(A::ApproveSession),
            Some(("approve_session".into(), None))
        );
        assert_eq!(
            read(A::Deny {
                feedback: Some("no".into())
            }),
            Some(("deny".into(), Some("no".into())))
        );
    }

    #[test]
    fn one_odd_field_does_not_cost_the_others() {
        let d = ItemDetails::from_kind(json!({
            "type": "from_the_future", "exit_code": "many", "command": "ls",
            "workflow": {"title": "W"}, "app_html": "<p>", "preview_target": [1, 2.5, 3, 4],
        }));
        assert_eq!(d.exit_code, None);
        assert_eq!(d.command.as_deref(), Some("ls"));
        assert_eq!(d.workflow_json.as_deref(), Some(r#"{"title":"W"}"#));
        assert!(d.has_app_html);
        assert_eq!(d.preview_target, Some(vec![1.0, 2.5, 3.0, 4.0]));
        let sent = ItemDetails::of(&fondation_protocol::TurnItemKind::CommandExecution {
            command_id: "c".into(),
            command: "ls".into(),
            cwd: None,
            exit_code: Some(2),
            duration_ms: Some(5),
        });
        assert_eq!((sent.exit_code, sent.duration_ms), (Some(2), Some(5)));
    }
}
