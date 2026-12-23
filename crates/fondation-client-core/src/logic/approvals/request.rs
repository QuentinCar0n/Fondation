//! Answers of the other request cards (`FondationAPI+Requests.swift`) and the secret card
//! (`SecretRequestCard`). A secret is sent to the machine once and kept nowhere here.

use std::collections::HashMap;

use serde_json::{Value, json};

use super::ItemKind;
use crate::logic::swift;

/// What the user did on a card.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum RequestAction {
    /// "Send" or "Don't send" a report to the Fondation team.
    Feedback {
        request_id: String,
        send: bool,
        include_conversation: bool,
    },
    /// `move` or `decline`.
    Handoff {
        request_id: String,
        action: String,
        target_env_id: Option<String>,
    },
    Link {
        request_id: String,
        approved: bool,
    },
    SecretDecline {
        request_id: String,
    },
    /// Values by field name.
    SecretSave {
        request_id: String,
        values: HashMap<String, String>,
    },
    /// Takes or gives back the control of a browser tab.
    BrowserControl {
        tab_id: String,
        take: bool,
    },
}

/// The call an action makes.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct RequestCall {
    /// Always a POST, 20 s at most.
    pub path: String,
    pub body: String,
    /// Load the thread again afterwards, without its diff. After taking a tab, open its stream
    /// instead.
    pub reloads_thread: bool,
    /// A failure shows in the card (its text, or "Could not send your answer. Try again."). The
    /// other actions are sent without a word.
    pub reports_failure: bool,
}

/// `viewer_id`: id of this device as a viewer of the browser stream.
#[uniffi::export]
pub fn request_call(thread_id: String, action: RequestAction, viewer_id: String) -> RequestCall {
    let request = |id: &str, what: &str| format!("/api/threads/{thread_id}/requests/{id}/{what}");
    let mut reloads_thread = true;
    let mut reports_failure = false;
    let (path, body): (String, Value) = match action {
        RequestAction::Feedback {
            request_id,
            send,
            include_conversation,
        } => {
            reports_failure = true;
            let response = match (send, include_conversation) {
                (true, true) => "send_with_conversation",
                (true, false) => "send",
                _ => "decline",
            };
            let command = json!({
                "type": "respond_feedback",
                "thread_id": thread_id,
                "request_id": request_id,
                "response": response,
            });
            (
                "/api/dispatch".into(),
                json!({ "idempotency_key": crate::logic::composer::new_key(), "command": command }),
            )
        }
        RequestAction::Handoff {
            request_id,
            action,
            target_env_id,
        } => {
            reports_failure = true;
            let mut body = json!({ "action": action });
            if let Some(env) = target_env_id {
                body["target_env_id"] = env.into();
            }
            (request(&request_id, "handoff"), body)
        }
        RequestAction::Link {
            request_id,
            approved,
        } => (
            request(&request_id, "link"),
            json!({ "approved": approved }),
        ),
        RequestAction::SecretDecline { request_id } => (
            request(&request_id, "secret"),
            json!({ "answer": { "type": "decline" } }),
        ),
        RequestAction::SecretSave { request_id, values } => (
            request(&request_id, "secret"),
            json!({ "answer": { "type": "save", "values": values } }),
        ),
        RequestAction::BrowserControl { tab_id, take } => {
            reloads_thread = false;
            let action = if take { "take" } else { "release" };
            (
                format!("/api/preview/{tab_id}/control"),
                json!({ "action": action, "viewer": viewer_id }),
            )
        }
    };
    RequestCall {
        path,
        body: body.to_string(),
        reloads_thread,
        reports_failure,
    }
}

/// The line of a card whose answer was not taken; `None` when it was.
#[uniffi::export]
pub fn request_failure(status: u16, body: String) -> Option<String> {
    (!(200..300).contains(&status)).then(|| match swift::trim(&body) {
        "" => "Could not send your answer. Try again.".into(),
        t => t.into(),
    })
}

/// A field of the secret card.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SecretInput {
    /// Key of its value; empty for a card with one secret.
    pub key: String,
    pub label: String,
    pub placeholder: String,
    /// Hidden while typed. `false`: a visible field, such as an e-mail.
    pub secret: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SecretCard {
    pub request_id: Option<String>,
    pub label: String,
    /// Why the agent asks; `None` when blank.
    pub reason: Option<String>,
    /// `pending`, `saved`, `declined` or `cancelled`.
    pub status: String,
    /// The gray line of a closed request.
    pub status_text: Option<String>,
    pub inputs: Vec<SecretInput>,
    /// Labels show above the fields.
    pub has_fields: bool,
    /// Under the button "Save securely".
    pub privacy_note: String,
    /// A page to open, http or https only, and the text of its button.
    pub page_url: Option<String>,
    pub page_button: Option<String>,
}

/// `answered_here`: `saved` or `declined`, from this card, before the machine says it.
#[uniffi::export]
pub fn secret_card(kind_json: String, answered_here: Option<String>) -> Option<SecretCard> {
    let k = ItemKind::parse(&kind_json)?;
    let label = k.str("label").unwrap_or("Secret");
    let fields = k.list("fields");
    let inputs: Vec<SecretInput> = if fields.is_empty() {
        vec![SecretInput {
            key: String::new(),
            label: label.into(),
            placeholder: k.str("placeholder").unwrap_or("Paste the secret").into(),
            secret: true,
        }]
    } else {
        fields
            .iter()
            .filter_map(|f| {
                let s = |key: &str| f.get(key).and_then(Value::as_str);
                Some(SecretInput {
                    key: s("name")?.into(),
                    label: s("label")?.into(),
                    placeholder: s("placeholder").unwrap_or_default().into(),
                    secret: f.get("secret").and_then(Value::as_bool) != Some(false),
                })
            })
            .collect()
    };
    let answered = k.get("answered").and_then(Value::as_bool) == Some(true);
    let status = match k.str("status").filter(|s| *s != "pending") {
        Some(s) => s.to_string(),
        None if answered => answered_here.unwrap_or_else(|| "saved".into()),
        None => "pending".into(),
    };
    let page = k
        .str("url")
        .and_then(|u| reqwest::Url::parse(u).ok())
        .filter(|u| matches!(u.scheme(), "http" | "https") && u.has_host());
    let privacy_note = match (k.str("delivery"), fields.is_empty()) {
        (Some("file"), true) => {
            "Kept out of chat, in a private file this agent's commands can read for 24 hours"
        }
        (Some("file"), false) => {
            "Kept out of chat, in private files this agent's commands can read for 24 hours"
        }
        _ => "Stored securely, never shown to the agent",
    };
    Some(SecretCard {
        request_id: k.string("request_id"),
        reason: k
            .string("reason")
            .filter(|r| !swift::trim_spaces(r).is_empty()),
        status_text: match status.as_str() {
            "pending" => None,
            "declined" => Some("Declined".into()),
            "cancelled" => Some("Request ended".into()),
            _ => Some("Saved securely and kept private".into()),
        },
        status,
        has_fields: !fields.is_empty(),
        inputs,
        privacy_note: privacy_note.into(),
        page_button: page
            .as_ref()
            .map(|u| format!("Open {}", u.host_str().unwrap_or_default())),
        page_url: page.map(|_| k.string("url").unwrap_or_default()),
        label: label.into(),
    })
}

/// Whether every field is filled: the card can be saved.
#[uniffi::export]
pub fn secret_card_complete(inputs: Vec<SecretInput>, values: HashMap<String, String>) -> bool {
    inputs.iter().all(|i| {
        values
            .get(&i.key)
            .is_some_and(|v| !swift::trim_spaces(v).is_empty())
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn call(action: RequestAction) -> (String, Value, RequestCall) {
        let c = request_call("t".into(), action, "ios:1".into());
        (c.path.clone(), serde_json::from_str(&c.body).unwrap(), c)
    }

    /// Written from `respond(to:)`.
    #[test]
    fn each_card_has_its_call() {
        let id = || "r".to_string();
        let feedback = |send, include_conversation| {
            let (path, body, c) = call(RequestAction::Feedback {
                request_id: id(),
                send,
                include_conversation,
            });
            assert!(c.reports_failure && c.reloads_thread);
            assert_eq!(path, "/api/dispatch");
            serde_json::from_value::<fondation_protocol::CommandEnvelope>(body.clone()).unwrap();
            body["command"]["response"].as_str().unwrap().to_string()
        };
        assert_eq!(feedback(true, true), "send_with_conversation");
        assert_eq!(feedback(true, false), "send");
        assert_eq!(feedback(false, true), "decline");
        let (path, body, _) = call(RequestAction::Handoff {
            request_id: id(),
            action: "move".into(),
            target_env_id: Some("e".into()),
        });
        assert_eq!(
            (path.as_str(), body),
            (
                "/api/threads/t/requests/r/handoff",
                json!({"action":"move","target_env_id":"e"})
            )
        );
        let (path, body, _) = call(RequestAction::Link {
            request_id: id(),
            approved: false,
        });
        assert_eq!(
            (path.as_str(), body),
            ("/api/threads/t/requests/r/link", json!({"approved": false}))
        );
        let (_, body, _) = call(RequestAction::SecretDecline { request_id: id() });
        assert_eq!(body, json!({"answer":{"type":"decline"}}));
        let values = HashMap::from([("K".to_string(), "v".to_string())]);
        let (path, body, _) = call(RequestAction::SecretSave {
            request_id: id(),
            values,
        });
        assert_eq!(
            (path.as_str(), body),
            (
                "/api/threads/t/requests/r/secret",
                json!({"answer":{"type":"save","values":{"K":"v"}}})
            )
        );
        let (path, body, c) = call(RequestAction::BrowserControl {
            tab_id: "b".into(),
            take: true,
        });
        assert_eq!(
            (path.as_str(), body),
            (
                "/api/preview/b/control",
                json!({"action":"take","viewer":"ios:1"})
            )
        );
        assert!(!c.reloads_thread);
        assert_eq!(request_failure(204, String::new()), None);
        assert_eq!(
            request_failure(0, String::new()).as_deref(),
            Some("Could not send your answer. Try again.")
        );
        assert_eq!(
            request_failure(409, " Gone ".into()).as_deref(),
            Some("Gone")
        );
    }

    fn secret(kind: Value, here: Option<&str>) -> SecretCard {
        secret_card(kind.to_string(), here.map(Into::into)).unwrap()
    }

    /// Written from `SecretRequestCard`.
    #[test]
    fn secret_card_rules() {
        let c = secret(
            json!({"request_id":"r","url":"https://site.example/keys","reason":" "}),
            None,
        );
        assert_eq!(
            (c.label.as_str(), c.status.as_str(), c.reason),
            ("Secret", "pending", None)
        );
        assert_eq!(c.inputs[0].placeholder, "Paste the secret");
        assert_eq!(c.page_button.as_deref(), Some("Open site.example"));
        assert_eq!(c.privacy_note, "Stored securely, never shown to the agent");
        for url in ["file:///etc", "javascript:x", "nope"] {
            assert_eq!(secret(json!({ "url": url }), None).page_url, None);
        }
        let c = secret(
            json!({"delivery":"file","answered":true,"fields":[{"name":"mail","label":"Mail","secret":false},{"name":"pw","label":"Password"}]}),
            Some("declined"),
        );
        assert_eq!(
            (c.status.as_str(), c.status_text.as_deref()),
            ("declined", Some("Declined"))
        );
        assert_eq!(
            c.inputs.iter().map(|i| i.secret).collect::<Vec<_>>(),
            [false, true]
        );
        assert!(
            c.privacy_note
                .starts_with("Kept out of chat, in private files")
        );
        let filled = |pw: &str| {
            let v = HashMap::from([
                ("mail".to_string(), "a".to_string()),
                ("pw".into(), pw.into()),
            ]);
            secret_card_complete(c.inputs.clone(), v)
        };
        assert!(filled("x") && !filled(" "));
        let status = |s: &str| secret(json!({ "status": s }), None).status_text;
        assert_eq!(status("cancelled").as_deref(), Some("Request ended"));
        assert_eq!(
            status("saved").as_deref(),
            Some("Saved securely and kept private")
        );
    }
}
