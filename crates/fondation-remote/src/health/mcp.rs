//! `fondation-health`: the read-only MCP server agents use to read the user's health summaries
//! (`/mcp/health/{thread_id}`, streamable HTTP JSON-RPC, bearer token shared with the other
//! Fondation session servers). Given to a session only while Health is on and at least one
//! category is allowed; each call is checked again (the user may turn a category off mid-turn)
//! and logged, without values.

use std::sync::Arc;

use axum::Json;
use axum::extract::{Path as AxumPath, State};
use axum::http::{HeaderMap, StatusCode, header};
use axum::response::{IntoResponse, Response};
use fondation_providers::{SessionMcp, SessionMcpServer};
use serde_json::{Value, json};

use super::{CATEGORIES, HealthStore, Read, category, period, store_of, summarize, today};
use crate::{FondationRuntime, now_ms};

pub const SERVER_NAME: &str = "fondation-health";
pub const NOTE: &str = "Fondation Health: the user shared daily summaries of their Apple Health data (read only) through the `fondation-health` MCP tools. Call health_categories to see what you may read, then health_summary for a category and range. Only read health data when the user's request is about their health or fitness. Every read is shown to the user. You are not a doctor: describe trends and suggest seeing a clinician for medical concerns; never diagnose.";

pub fn endpoint(http_port: u16, thread_id: &str) -> String {
    format!("http://127.0.0.1:{http_port}/mcp/health/{thread_id}")
}

/// What one agent session gets: nothing while Health is off or no category is allowed.
pub fn session_for(store: &HealthStore, http_port: u16, thread_id: &str) -> SessionMcp {
    if store.allowed_categories().is_empty() {
        return SessionMcp::default();
    }
    SessionMcp {
        servers: vec![SessionMcpServer {
            name: SERVER_NAME.into(),
            url: endpoint(http_port, thread_id),
            headers: vec![(
                "Authorization".into(),
                format!("Bearer {}", crate::agent_browser::token()),
            )],
            stdio: None,
        }],
        notes: vec![NOTE.into()],
    }
}

pub fn tool_list() -> Value {
    let ids: Vec<&str> = CATEGORIES.iter().map(|c| c.id).collect();
    json!([
        {
            "name": "health_categories",
            "description": "The health categories the user allowed you to read, with their unit and how many days are synced. No values.",
            "inputSchema": { "type": "object", "properties": {} },
            "annotations": { "readOnlyHint": true }
        },
        {
            "name": "health_summary",
            "description": "Daily health summaries over a range: average, low, high, total for daily totals, change against the previous period of the same length, and a series (per day up to a month, per week up to six months, per month beyond). Without `category`: every allowed category.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "category": { "type": "string", "enum": ids },
                    "range": { "type": "string", "enum": ["7d", "30d", "90d", "6m", "1y"], "description": "Ending today. Default 7d." },
                    "from": { "type": "string", "description": "YYYY-MM-DD, instead of range." },
                    "to": { "type": "string", "description": "YYYY-MM-DD, instead of range." },
                    "granularity": { "type": "string", "enum": ["day", "week", "month"] }
                }
            },
            "annotations": { "readOnlyHint": true }
        }
    ])
}

fn text_result(v: &Value, is_error: bool) -> Value {
    let text = match v {
        Value::String(s) => s.clone(),
        other => serde_json::to_string_pretty(other).unwrap_or_default(),
    };
    json!({ "content": [{ "type": "text", "text": text }], "isError": is_error })
}

fn arg<'a>(args: &'a Value, key: &str) -> Option<&'a str> {
    args.get(key)
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
}

/// One tool call, gated by the user's settings. The thread comes from the URL.
pub fn call(store: &HealthStore, thread_id: &str, name: &str, args: &Value) -> Value {
    let log = |categories: Vec<String>, range: String, allowed: bool| {
        store.log_read(Read {
            at_ms: now_ms(),
            thread_id: Some(thread_id.to_string()),
            tool: name.to_string(),
            categories,
            range,
            allowed,
        });
    };
    if !store.enabled() {
        log(Vec::new(), String::new(), false);
        return text_result(
            &json!("Health is off in Fondation. The user can turn it on in the Health section."),
            true,
        );
    }
    let allowed = store.allowed_categories();
    match name {
        "health_categories" => {
            log(Vec::new(), String::new(), true);
            let list: Vec<Value> = allowed
                .iter()
                .filter_map(|id| category(id))
                .map(|c| {
                    let days = store.days(c.id);
                    json!({
                        "category": c.id,
                        "label": c.label,
                        "unit": c.unit,
                        "daysSynced": days.len(),
                        "firstDate": days.first().map(|d| d.date.clone()),
                        "lastDate": days.last().map(|d| d.date.clone()),
                    })
                })
                .collect();
            let (last_sync, _) = store.last_sync();
            text_result(
                &json!({ "categories": list, "lastSyncMs": last_sync }),
                false,
            )
        }
        "health_summary" => {
            let range = arg(args, "range").unwrap_or("7d").to_string();
            let p = match period(&range, arg(args, "from"), arg(args, "to"), today()) {
                Ok(p) => p,
                Err(e) => return text_result(&json!(e), true),
            };
            let granularity =
                arg(args, "granularity").filter(|g| ["day", "week", "month"].contains(g));
            let requested: Vec<&str> = match arg(args, "category") {
                Some(id) => {
                    if category(id).is_none() {
                        return text_result(&json!(format!("Unknown category {id}.")), true);
                    }
                    if !allowed.contains(&id) {
                        log(vec![id.to_string()], range, false);
                        return text_result(
                            &json!(format!(
                                "The user has not allowed agents to read {id}. They can allow it in Health, Accounts."
                            )),
                            true,
                        );
                    }
                    vec![id]
                }
                None => allowed.clone(),
            };
            log(
                requested.iter().map(|c| c.to_string()).collect(),
                range,
                true,
            );
            let list: Vec<Value> = requested
                .iter()
                .filter_map(|id| category(id))
                .map(|c| summarize(c, &store.days(c.id), p, granularity))
                .collect();
            text_result(&json!({ "summaries": list }), false)
        }
        other => text_result(&json!(format!("Unknown tool {other}.")), true),
    }
}

/// One JSON-RPC message. `None` for notifications.
pub fn rpc(store: &HealthStore, thread_id: &str, msg: Value) -> Option<Value> {
    let id = msg.get("id").cloned()?;
    let method = msg.get("method").and_then(Value::as_str).unwrap_or("");
    let params = msg.get("params").cloned().unwrap_or(json!({}));
    let result = match method {
        "initialize" => {
            let version = params
                .get("protocolVersion")
                .and_then(Value::as_str)
                .unwrap_or("2025-03-26");
            Ok(json!({
                "protocolVersion": version,
                "capabilities": { "tools": { "listChanged": false } },
                "serverInfo": { "name": SERVER_NAME, "version": env!("CARGO_PKG_VERSION") },
                "instructions": NOTE,
            }))
        }
        "ping" => Ok(json!({})),
        "tools/list" => Ok(json!({ "tools": tool_list() })),
        "tools/call" => {
            let name = params.get("name").and_then(Value::as_str).unwrap_or("");
            let mut args = params.get("arguments").cloned().unwrap_or(json!({}));
            if !args.is_object() {
                args = json!({});
            }
            Ok(call(store, thread_id, name, &args))
        }
        other => Err(json!({ "code": -32601, "message": format!("Unknown method: {other}") })),
    };
    Some(match result {
        Ok(r) => json!({ "jsonrpc": "2.0", "id": id, "result": r }),
        Err(e) => json!({ "jsonrpc": "2.0", "id": id, "error": e }),
    })
}

fn authorized(headers: &HeaderMap) -> bool {
    let want = crate::agent_browser::token().as_bytes();
    headers
        .get(header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("Bearer "))
        .is_some_and(|t| {
            let t = t.as_bytes();
            t.len() == want.len() && t.iter().zip(want).fold(0u8, |a, (x, y)| a | (x ^ y)) == 0
        })
}

pub async fn no_stream() -> StatusCode {
    StatusCode::METHOD_NOT_ALLOWED
}

pub async fn handle(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
    headers: HeaderMap,
    Json(body): Json<Value>,
) -> Response {
    if !authorized(&headers) {
        return (StatusCode::UNAUTHORIZED, "missing or wrong bearer token").into_response();
    }
    let store = store_of(&rt);
    if let Value::Array(items) = body {
        let out: Vec<Value> = items
            .into_iter()
            .filter_map(|item| rpc(&store, &thread_id, item))
            .collect();
        return if out.is_empty() {
            StatusCode::ACCEPTED.into_response()
        } else {
            Json(Value::Array(out)).into_response()
        };
    }
    match rpc(&store, &thread_id, body) {
        Some(r) => Json(r).into_response(),
        None => StatusCode::ACCEPTED.into_response(),
    }
}
