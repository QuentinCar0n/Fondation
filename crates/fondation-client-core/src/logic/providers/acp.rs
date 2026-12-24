//! What the desktop app says to an ACP agent it starts itself (`SettingsAcp.swift`): whether it is
//! supported, and the sessions it keeps. JSON-RPC 2.0, one message per line. The app runs the
//! program and gives each line it reads.

use serde_json::{Value, json};

use crate::logic::plan::CallPlan;

/// The first message, with the id 1.
#[uniffi::export]
pub fn acp_initialize(app_version: &str) -> String {
    json!({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
        "protocolVersion": 1,
        "clientCapabilities": {"fs": {"readTextFile": false, "writeTextFile": false}, "terminal": false},
        "clientInfo": {"name": "Fondation", "version": app_version}}})
    .to_string()
}

/// The second message, with the id 2: the sessions of a folder, a page at a time.
#[uniffi::export]
pub fn acp_list_sessions(folder: &str, cursor: Option<String>) -> String {
    let mut params = json!({ "cwd": folder });
    if let Some(cursor) = cursor {
        params["cursor"] = cursor.into();
    }
    json!({"jsonrpc": "2.0", "id": 2, "method": "session/list", "params": params}).to_string()
}

/// A line the agent wrote.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum AcpLine {
    /// The answer that was waited for, as JSON.
    Answer {
        result: String,
    },
    Failed {
        message: String,
    },
    /// The agent asks something: write this line back.
    Reply {
        line: String,
    },
    /// A note, or something that is no message.
    Other,
}

#[uniffi::export]
pub fn acp_line(line: &str, waits_for: i64) -> AcpLine {
    let Ok(Value::Object(o)) = serde_json::from_str(line.trim()) else {
        return AcpLine::Other;
    };
    let id = o.get("id").filter(|id| !id.is_null());
    if o.contains_key("method") {
        return match id {
            None => AcpLine::Other,
            Some(id) => AcpLine::Reply {
                line: json!({"jsonrpc": "2.0", "id": id,
                    "error": {"code": -32601, "message": "Method not found"}})
                .to_string(),
            },
        };
    }
    if id.and_then(Value::as_i64) != Some(waits_for) {
        return AcpLine::Other;
    }
    if let Some(e) = o.get("error").and_then(Value::as_object) {
        let message = e.get("message").and_then(Value::as_str);
        return AcpLine::Failed {
            message: message.unwrap_or("The agent returned an error.").into(),
        };
    }
    let result = o.get("result").filter(|r| r.is_object()).cloned();
    AcpLine::Answer {
        result: result.unwrap_or_else(|| json!({})).to_string(),
    }
}

/// What the answer to `initialize` says of an agent.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct AcpSupport {
    /// "Limited support", "Incompatible", or none: all is there.
    pub label: Option<String>,
    pub incompatible: bool,
    pub lists_sessions: bool,
}

/// `initialize`: none when the agent did not answer it.
#[uniffi::export]
pub fn acp_support(initialize: Option<String>) -> AcpSupport {
    let v: Value = serde_json::from_str(&initialize.unwrap_or_default()).unwrap_or_default();
    let caps = &v["agentCapabilities"];
    let lists_sessions = caps["sessionCapabilities"].get("list").is_some();
    let incompatible = v["protocolVersion"].as_i64() != Some(1);
    let label = match () {
        () if incompatible => Some("Incompatible"),
        () if caps["loadSession"] == true || lists_sessions => None,
        () => Some("Limited support"),
    };
    AcpSupport {
        label: label.map(Into::into),
        incompatible,
        lists_sessions,
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct AcpSession {
    pub id: String,
    pub title: String,
    /// Its folder and its date.
    pub detail: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct AcpSessionPage {
    pub sessions: Vec<AcpSession>,
    /// There are more: ask again with it.
    pub cursor: Option<String>,
}

/// The answer to `acp_list_sessions`, after the sessions already shown.
#[uniffi::export]
pub fn acp_sessions(result: &str, before: Vec<AcpSession>) -> AcpSessionPage {
    let v: Value = serde_json::from_str(result).unwrap_or_default();
    let mut sessions = before;
    for s in v["sessions"].as_array().into_iter().flatten() {
        let text = |key: &str| s[key].as_str().filter(|t| !t.is_empty());
        let Some(id) = s["sessionId"].as_str() else {
            continue;
        };
        if sessions.iter().any(|o| o.id == id) {
            continue;
        }
        let detail = [text("cwd"), text("updatedAt")];
        sessions.push(AcpSession {
            id: id.into(),
            title: text("title").unwrap_or(id).into(),
            detail: detail.into_iter().flatten().collect::<Vec<_>>().join(" · "),
        });
    }
    AcpSessionPage {
        sessions,
        cursor: v["nextCursor"].as_str().map(Into::into),
    }
}

/// Ties a new thread to a session of the agent.
#[uniffi::export]
pub fn acp_import_plan(thread_id: &str, session_id: &str) -> CallPlan {
    let command =
        json!({"type": "provider_session_bound", "thread_id": thread_id, "session_id": session_id});
    let key = format!("k_{}", uuid::Uuid::new_v4());
    CallPlan::post(
        "/api/dispatch",
        json!({"idempotency_key": key, "command": command}),
    )
}
