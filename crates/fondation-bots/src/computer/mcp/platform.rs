//! Which tools the server lists and serves on this platform.

use serde_json::{Value, json};

use crate::computer::tools::computer_tool_specs;
use crate::team::{is_team_tool, team_tool_specs};

/// Windows: computer use drives a Mac through the Fondation Computer Helper, and the Mail and
/// calendar tools read through it too. The server keeps the team and proactive tools; the others
/// are not listed and a call answers [`unsupported_error`].
pub(super) const COMPUTER_USE_SUPPORTED: bool = !cfg!(windows);

/// Value of `data.error` in the JSON-RPC error, as in the daemon's 501 answers.
pub const UNSUPPORTED_ERROR: &str = "unsupported_on_platform";
/// Value of `data.feature`: the capability the descriptor announces where computer use exists.
pub const COMPUTER_USE_FEATURE: &str = "computer_use";

pub(super) fn unsupported_error() -> Value {
    json!({
        "code": -32601,
        "message": "Computer use is not available on this platform.",
        "data": { "error": UNSUPPORTED_ERROR, "feature": COMPUTER_USE_FEATURE },
    })
}

/// A call to a tool served on every platform: the team and proactive ones.
pub(super) fn kept_tool(params: &Value) -> bool {
    let name = params.get("name").and_then(Value::as_str).unwrap_or("");
    is_team_tool(name) || crate::proactive::tools::is_proactive_tool(name)
}

pub(super) fn tool_list() -> Value {
    let computer = if COMPUTER_USE_SUPPORTED {
        computer_tool_specs()
    } else {
        Vec::new()
    };
    let mut tools: Vec<Value> = computer
        .into_iter()
        .chain(team_tool_specs())
        .map(|s| {
            json!({
                "name": s.name,
                "description": s.description,
                "inputSchema": s.input_schema,
            })
        })
        .collect();
    // Open loops and memory suggestions (SPEC 13.4, 13.5), after the twelve computer tools.
    tools.extend(crate::proactive::tools::tool_list());
    // The user's Mail, calendars and reminders, read on this Mac (SPEC 13.9).
    if COMPUTER_USE_SUPPORTED {
        tools.extend(crate::local_data::tool_list());
    }
    Value::Array(tools)
}
