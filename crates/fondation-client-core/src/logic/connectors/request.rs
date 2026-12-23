//! A request of the machine, and the question to the user.

use serde_json::{Map, Value};

use super::catalog::ConnectorKind;
use crate::logic::fields::Fields;
use crate::logic::swift;

#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Request {
    pub id: String,
    pub kind: Option<ConnectorKind>,
    pub tool: String,
    pub args: Map<String, Value>,
    pub approval: bool,
    pub choices: Vec<String>,
    pub thread_title: Option<String>,
    pub summary: String,
}

/// The list of `poll`. One damaged request makes it unreadable.
pub(crate) fn parse(body: &str) -> Option<Vec<Request>> {
    let o = swift::json_object(body)?;
    Fields(&o).list("requests", |f| {
        Some(Request {
            id: f.text("id")?,
            kind: ConnectorKind::from_wire(&f.text("kind")?),
            tool: f.text("tool")?,
            args: f.object("args").map(|a| a.0.clone()).unwrap_or_default(),
            approval: f.flag("approval").unwrap_or(false),
            choices: f.texts("choices").unwrap_or_default(),
            thread_title: f.text("thread_title"),
            summary: f.text("summary").unwrap_or_default(),
        })
    })
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ConnectorDecision {
    AllowOnce,
    AlwaysThread,
    Deny,
}

impl ConnectorDecision {
    pub(crate) fn wire(self) -> &'static str {
        match self {
            Self::AllowOnce => "allow_once",
            Self::AlwaysThread => "always_thread",
            Self::Deny => "deny",
        }
    }
}

/// The alert: "Allow once", "Always for this thread" when offered, "Not now".
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ConnectorPrompt {
    pub request_id: String,
    pub title: String,
    pub message: String,
    pub offers_always: bool,
}

/// What exactly is asked: the search, the name of a secret.
fn detail(r: &Request) -> Option<String> {
    let text = |key: &str| r.args.get(key).and_then(Value::as_str);
    match r.tool.as_str() {
        "contacts_search" => text("query").map(|q| format!("Search: \"{q}\"")),
        "secret_get" => text("name").map(|n| format!("Secret: {n}")),
        "onepassword_get" => text("item").map(|i| {
            let field = text("field").unwrap_or("password");
            format!("1Password item: {i} · Field: {field}")
        }),
        "location_current" => Some("Precise location".into()),
        "health_summary" => r
            .args
            .get("days")
            .and_then(Value::as_f64)
            .map(|d| format!("Last {} days", d as i64)),
        _ => None,
    }
}

pub(crate) fn prompt(r: &Request) -> ConnectorPrompt {
    let secret = matches!(r.tool.as_str(), "secret_get" | "onepassword_get");
    let title = match r.tool.as_str() {
        "secret_get" => "Use a secret from your vault?".into(),
        "onepassword_get" => "Use a 1Password secret?".into(),
        _ => format!(
            "Allow access to {}?",
            r.kind.map_or("your data", ConnectorKind::title)
        ),
    };
    let who = match &r.thread_title {
        Some(t) => format!("The agent in \"{t}\""),
        None => "An agent".into(),
    };
    let mut message = format!("{who} wants to: {}.", r.summary);
    if let Some(d) = detail(r) {
        message += &format!("\n{d}");
    }
    if secret {
        message += "\nThe value is handed to the agent's tools, never shown in the chat.";
    }
    ConnectorPrompt {
        request_id: r.id.clone(),
        title,
        message,
        offers_always: r.choices.iter().any(|c| c == "always_thread"),
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    #[test]
    fn decodes_a_daemon_request() {
        let list = parse(
            r#"{"requests":[{"id":"dcr_1","kind":"contacts","tool":"contacts_search","args":{"query":"Test","limit":10},
            "approval":true,"choices":["allow_once","always_thread","deny"],
            "thread_id":"thr_1","thread_title":"Plan my week","summary":"Search your contacts","created_ms":1}]}"#,
        )
        .unwrap();
        let r = &list[0];
        assert_eq!(r.kind, Some(ConnectorKind::Contacts));
        assert!(r.approval);
        let p = prompt(r);
        assert_eq!(p.title, "Allow access to Contacts?");
        assert_eq!(
            p.message,
            "The agent in \"Plan my week\" wants to: Search your contacts.\nSearch: \"Test\""
        );
        assert!(p.offers_always);
        assert_eq!(parse(r#"{"requests":[{"id":"x"}]}"#), None);
    }

    #[test]
    fn secret_prompts() {
        let r = |tool: &str, args: Value| Request {
            id: "r".into(),
            kind: Some(ConnectorKind::Passwords),
            tool: tool.into(),
            args: args.as_object().unwrap().clone(),
            approval: true,
            choices: vec!["allow_once".into(), "deny".into()],
            thread_title: None,
            summary: "Use a field".into(),
        };
        let p = prompt(&r(
            "onepassword_get",
            serde_json::json!({"item": "GitHub", "field": "token"}),
        ));
        assert_eq!(
            p.message,
            "An agent wants to: Use a field.\n1Password item: GitHub · Field: token\nThe value is handed to the agent's tools, never shown in the chat."
        );
        assert!(!p.offers_always);
        let p = prompt(&r("onepassword_get", serde_json::json!({"item": "A"})));
        assert!(p.message.contains("Field: password"));
        let d = detail(&r("health_summary", serde_json::json!({"days": 7})));
        assert_eq!(d.as_deref(), Some("Last 7 days"));
    }
}
