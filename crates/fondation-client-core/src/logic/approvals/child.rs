//! Questions and approvals of a chat's sub-agents, answered above its composer
//! (`CoordinatorChildQuestions.swift`, `CoordinatorChildRequests.swift`).

use serde_json::Value;

use super::ItemKind;
use super::verbs::ApprovalScope;
use crate::logic::calls::DaemonCalls;
use crate::logic::swift;

/// How often the list is read again while its chat is open; also after each answer (ms).
pub const CHILD_REQUESTS_EVERY_MS: u32 = 3_000;

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum ChildRequestKind {
    Question {
        prompt: String,
        /// One button each; empty for a multiple choice, which is typed.
        options: Vec<String>,
        /// `Answer`, or `Or type an answer` under options.
        placeholder: String,
        /// Of the send button.
        send_label: String,
    },
    /// Draw an approval card without a note, from this message and command.
    Approval {
        message: String,
        command: Option<String>,
    },
}

/// An open request of a sub-agent.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ChildRequest {
    /// Id in the list.
    pub id: String,
    /// Thread of the sub-agent: answers go there.
    pub thread_id: String,
    pub request_id: Option<String>,
    /// `Fix tests asks`, or `Approval from Fix tests`.
    pub title: String,
    pub kind: ChildRequestKind,
}

/// The name of a sub-agent without its `[role]` prefix; its role, then `Subagent`, without one.
#[uniffi::export]
pub fn clean_subagent_title(title: Option<String>, role: Option<String>) -> String {
    let title = title.unwrap_or_default();
    let mut t = swift::trim_spaces(&title);
    if let Some((_, rest)) = t.strip_prefix('[').and_then(|r| r.split_once(']')) {
        t = swift::trim_spaces(rest);
    }
    let role = role.unwrap_or_default();
    match (t, swift::trim_spaces(&role)) {
        ("", "") => "Subagent",
        ("", role) => role,
        (t, _) => t,
    }
    .into()
}

/// A question answered here: one question, still open. A form opens the agent's own chat.
fn answers_inline(k: &ItemKind) -> bool {
    k.is("user_input_request")
        && k.list("questions").is_empty()
        && k.str("answer").is_none()
        && k.str("request_id").is_some()
}

fn request(entry: &Value) -> Option<Option<ChildRequest>> {
    let s = |v: &Value, key: &str| v.get(key).and_then(Value::as_str).map(String::from);
    let thread_id = s(entry, "thread_id")?;
    let title = s(entry, "title")?;
    let item = entry.get("item")?;
    let k = ItemKind::of(item.get("kind")?)?;
    let request_id = k.string("request_id");
    let name = clean_subagent_title(Some(title), None);
    let (title, kind) = if answers_inline(&k) {
        let options: Vec<String> = k
            .list("options")
            .iter()
            .filter_map(|o| o.as_str().map(Into::into))
            .collect();
        let placeholder = if options.is_empty() {
            "Answer"
        } else {
            "Or type an answer"
        };
        let multi = k.get("multi_select").and_then(Value::as_bool) == Some(true);
        let question = ChildRequestKind::Question {
            prompt: k.string("prompt").unwrap_or_default(),
            options: if multi { Vec::new() } else { options },
            placeholder: placeholder.into(),
            send_label: format!("Send answer to {name}"),
        };
        (format!("{name} asks"), question)
    } else if k.is("approval_request") {
        let approval = ChildRequestKind::Approval {
            message: k.string("title").unwrap_or_else(|| "Approval".into()),
            command: k.string("command"),
        };
        (format!("Approval from {name}"), approval)
    } else {
        return Some(None);
    };
    let item_id = request_id.clone().or_else(|| s(item, "id"))?;
    Some(Some(ChildRequest {
        id: format!("{thread_id}|{item_id}"),
        thread_id,
        request_id,
        title,
        kind,
    }))
}

/// The requests answered in the chat, from the answer of `child-requests` (or `child-approvals`
/// of an older daemon). `None` when it cannot be read: the list keeps what it had.
#[uniffi::export]
pub fn child_requests(body: String) -> Option<Vec<ChildRequest>> {
    let list: Vec<Value> = serde_json::from_str(&body).ok()?;
    let read: Option<Vec<_>> = list.iter().map(request).collect();
    Some(read?.into_iter().flatten().collect())
}

pub async fn read_child_requests(
    calls: &dyn DaemonCalls,
    parent_thread_id: &str,
) -> Option<Vec<ChildRequest>> {
    for route in ["child-requests", "child-approvals"] {
        let path = format!("/api/threads/{parent_thread_id}/{route}");
        let a = calls.call("GET", path, None, 60_000).await;
        if a.status == 200
            && let Some(list) = child_requests(a.body)
        {
            return Some(list);
        }
    }
    None
}

/// Body of `POST /api/threads/{child}/child-approvals/{request}`.
#[uniffi::export]
pub fn child_approval_body(scope: ApprovalScope) -> String {
    serde_json::json!({ "decision": scope.child_decision() }).to_string()
}

/// The red line under a child's card; `None` when the answer was taken: read the list again.
#[uniffi::export]
pub fn child_approval_failure(status: u16, body: String) -> Option<String> {
    (!(200..300).contains(&status)).then(|| match swift::trim(&body) {
        "" => "Failed to submit approval decision.".into(),
        t => t.into(),
    })
}

/// The answer to send to a child's question; `None` when blank. When it is not taken, the text
/// stays in the field for another try.
#[uniffi::export]
pub fn child_answer(text: String) -> Option<String> {
    let t = swift::trim(&text);
    (!t.is_empty()).then(|| t.into())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::logic::calls::testing::Script;
    use serde_json::json;

    fn entry(title: &str, kind: Value) -> Value {
        json!({"thread_id": "c", "title": title, "item": {"id": "i", "kind": kind}})
    }

    /// Written from `ChildRequestsAPI.inline` and `ChildQuestionRow`.
    #[test]
    fn simple_questions_and_approvals_show_in_the_chat() {
        let q = |extra: Value| {
            let mut k = json!({"type":"user_input_request","request_id":"r","prompt":"Which?"});
            k.as_object_mut()
                .unwrap()
                .extend(extra.as_object().unwrap().clone());
            entry("[worker] Fix tests ", k)
        };
        let body = json!([
            q(json!({"options": ["a", "b"]})),
            q(json!({"options": ["a", "b"], "multi_select": true})),
            q(json!({"questions": [{"id":"x"}]})),
            q(json!({"answer": "done"})),
            entry(
                "",
                json!({"type":"approval_request","request_id":"r2","command":"ls"})
            ),
            entry("x", json!({"type":"secret_request","request_id":"r3"})),
        ]);
        let list = child_requests(body.to_string()).unwrap();
        assert_eq!(list.len(), 3);
        assert_eq!(
            (list[0].id.as_str(), list[0].title.as_str()),
            ("c|r", "Fix tests asks")
        );
        let ChildRequestKind::Question {
            options,
            placeholder,
            send_label,
            ..
        } = &list[0].kind
        else {
            panic!()
        };
        assert_eq!(
            (options.len(), placeholder.as_str()),
            (2, "Or type an answer")
        );
        assert_eq!(send_label, "Send answer to Fix tests");
        assert!(
            matches!(&list[1].kind, ChildRequestKind::Question { options, .. } if options.is_empty())
        );
        assert_eq!(list[2].title, "Approval from Subagent");
        assert_eq!(
            list[2].kind,
            ChildRequestKind::Approval {
                message: "Approval".into(),
                command: Some("ls".into())
            }
        );
        assert_eq!(child_requests("{}".into()), None);
    }

    #[tokio::test]
    async fn an_older_daemon_gives_approvals_only() {
        let calls = Script::new([
            ("GET /api/threads/p/child-requests", 404, String::new()),
            ("GET /api/threads/p/child-approvals", 200, "[]".into()),
        ]);
        assert_eq!(read_child_requests(&calls, "p").await, Some(vec![]));
        let calls = Script::new([
            ("GET /api/threads/p/child-requests", 0, String::new()),
            ("GET /api/threads/p/child-approvals", 0, String::new()),
        ]);
        assert_eq!(read_child_requests(&calls, "p").await, None);
    }

    #[test]
    fn answers_of_a_child() {
        assert_eq!(
            child_approval_body(ApprovalScope::Session),
            r#"{"decision":"acceptForSession"}"#
        );
        assert_eq!(child_approval_failure(200, String::new()), None);
        assert_eq!(
            child_approval_failure(0, String::new()).as_deref(),
            Some("Failed to submit approval decision.")
        );
        assert_eq!(child_answer(" ok ".into()).as_deref(), Some("ok"));
        assert_eq!(child_answer(" \n".into()), None);
        assert_eq!(
            clean_subagent_title(Some("[a]".into()), Some("b".into())),
            "b"
        );
    }
}
