//! Proactive tools of the `fondation-computer` MCP server (SPEC 13.4, 13.5): open loops and
//! memory suggestions. They touch only the bot's own files: no policy, card or helper.

use serde_json::{Value, json};

use super::loops::{self, LoopAction, LoopError, LoopStatus};
use super::suggestions;
use crate::BotsRuntime;
use crate::computer::ToolSpec;
use crate::computer::gateway::text_result;
use crate::model::Bot;

pub const TOOL_NAMES: [&str; 5] = [
    "loop_add",
    "loop_list",
    "loop_done",
    "loop_snooze",
    "memory_suggest",
];

pub fn is_proactive_tool(name: &str) -> bool {
    TOOL_NAMES.contains(&name)
}

/// The five tools, for the provider engine's MCP server and the native engine's catalog.
/// They touch only the bot's own files, so none counts as an action.
pub fn tool_specs() -> Vec<ToolSpec> {
    vec![
        ToolSpec {
            name: "loop_add",
            description: "Remember something to follow up on later (an open loop): a reply you wait for, a promise, a deadline. It comes back in your heartbeat checks when due.",
            input_schema: json!({
                "type": "object",
                "properties": {
                    "title": {"type": "string", "description": "What to follow up on, short."},
                    "due": {"type": "string", "description": "When it is due: RFC 3339, 'YYYY-MM-DD HH:MM' (local) or 'YYYY-MM-DD'. Optional."},
                    "source_ref": {"type": "string", "description": "Where it came from (mail subject, thread, conversation). Optional."}
                },
                "required": ["title"]
            }),
            is_action: false,
        },
        ToolSpec {
            name: "loop_list",
            description: "List your open loops (follow-ups).",
            input_schema: json!({
                "type": "object",
                "properties": {
                    "status": {"type": "string", "enum": ["open", "all"], "description": "open (default) or all."}
                }
            }),
            is_action: false,
        },
        ToolSpec {
            name: "loop_done",
            description: "Close an open loop once it is resolved.",
            input_schema: json!({
                "type": "object",
                "properties": {"id": {"type": "string"}},
                "required": ["id"]
            }),
            is_action: false,
        },
        ToolSpec {
            name: "loop_snooze",
            description: "Put an open loop aside until later (tomorrow 09:00 without until or minutes).",
            input_schema: json!({
                "type": "object",
                "properties": {
                    "id": {"type": "string"},
                    "until": {"type": "string", "description": "RFC 3339 or 'YYYY-MM-DD HH:MM' (local)."},
                    "minutes": {"type": "integer", "minimum": 1, "maximum": 43200}
                },
                "required": ["id"]
            }),
            is_action: false,
        },
        ToolSpec {
            name: "memory_suggest",
            description: "Suggest a durable fact for your MEMORY.md. The user accepts or dismisses it in the app; do not write it yourself.",
            input_schema: json!({
                "type": "object",
                "properties": {
                    "text": {"type": "string", "description": "The fact, one sentence."},
                    "reason": {"type": "string", "description": "Why you think it is true and useful."}
                },
                "required": ["text", "reason"]
            }),
            is_action: false,
        },
    ]
}

/// `tools/list` entries.
pub fn tool_list() -> Vec<Value> {
    tool_specs()
        .into_iter()
        .map(|s| json!({ "name": s.name, "description": s.description, "inputSchema": s.input_schema }))
        .collect()
}

fn str_arg<'a>(args: &'a Value, key: &str) -> Option<&'a str> {
    args.get(key)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
}

fn json_text(v: &Value) -> Value {
    text_result(serde_json::to_string_pretty(v).unwrap_or_default(), false)
}

fn loop_err(e: LoopError) -> Value {
    match e {
        LoopError::NotFound => text_result("No open loop has this id. Call loop_list.", true),
        LoopError::Invalid(m) | LoopError::Io(m) => text_result(m, true),
    }
}

/// Runs one proactive tool for `bot` and gives the MCP result.
pub fn call(rt: &BotsRuntime, bot: &Bot, name: &str, args: &Value) -> Value {
    let now = rt.supervisor.now_ms();
    let paths = &rt.paths;
    match name {
        "loop_add" => {
            let Some(title) = str_arg(args, "title") else {
                return text_result("title is required.", true);
            };
            let due = match args.get("due").filter(|v| !v.is_null()) {
                Some(v) => match loops::parse_time(v) {
                    Some(t) => Some(t),
                    None => return text_result("due must be a date and time.", true),
                },
                None => None,
            };
            let source = str_arg(args, "source_ref").map(|s| s.chars().take(200).collect());
            match loops::add(paths, &bot.id, title, due, source, now) {
                Ok(l) => json_text(&json!(l)),
                Err(m) => text_result(m, true),
            }
        }
        "loop_list" => {
            let all = str_arg(args, "status") == Some("all");
            let list: Vec<_> = loops::list(paths, &bot.id, now)
                .into_iter()
                .filter(|l| all || l.status != LoopStatus::Done)
                .collect();
            json_text(&json!({ "loops": list }))
        }
        "loop_done" => {
            let Some(id) = str_arg(args, "id") else {
                return text_result("id is required.", true);
            };
            match loops::act(paths, &bot.id, id, LoopAction::Done, now) {
                Ok(l) => json_text(&json!(l)),
                Err(e) => loop_err(e),
            }
        }
        "loop_snooze" => {
            let Some(id) = str_arg(args, "id") else {
                return text_result("id is required.", true);
            };
            let until = if let Some(v) = args.get("until").filter(|v| !v.is_null()) {
                match loops::parse_time(v) {
                    Some(t) => t,
                    None => return text_result("until must be a date and time.", true),
                }
            } else if let Some(m) = args.get("minutes").and_then(Value::as_i64) {
                if !(1..=43_200).contains(&m) {
                    return text_result("minutes must be between 1 and 43200.", true);
                }
                now + m * 60_000
            } else {
                loops::default_snooze(now)
            };
            match loops::act(paths, &bot.id, id, LoopAction::Snooze(until), now) {
                Ok(l) => json_text(&json!(l)),
                Err(e) => loop_err(e),
            }
        }
        "memory_suggest" => {
            let Some(text) = str_arg(args, "text") else {
                return text_result("text is required.", true);
            };
            let reason = str_arg(args, "reason").unwrap_or("");
            match suggestions::suggest(paths, &bot.id, text, reason, now) {
                Ok(s) => text_result(
                    format!(
                        "Suggestion {} saved. The user will accept or dismiss it in the app.",
                        s.id
                    ),
                    false,
                ),
                Err(m) => text_result(m, true),
            }
        }
        _ => text_result(format!("Unknown tool: {name}"), true),
    }
}

/// The same call as [`call`], as the text the model reads and whether it is an error (native
/// engine).
pub fn call_text(rt: &BotsRuntime, bot: &Bot, name: &str, args: &Value) -> (String, bool) {
    let r = call(rt, bot, name, args);
    let text = r["content"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|c| c["text"].as_str())
        .collect::<Vec<_>>()
        .join("\n");
    (text, r["isError"].as_bool().unwrap_or(false))
}
