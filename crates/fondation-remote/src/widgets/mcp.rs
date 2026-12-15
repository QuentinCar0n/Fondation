//! `fondation-widgets`: the MCP server agents use to make Home Screen widgets
//! (`/mcp/widgets/{thread_id}`, streamable HTTP JSON-RPC, bearer token shared with the other
//! Fondation session servers). Given to every agent session of every provider.

use std::sync::Arc;

use axum::Json;
use axum::extract::{Path as AxumPath, State};
use axum::http::{HeaderMap, StatusCode, header};
use axum::response::{IntoResponse, Response};
use fondation_providers::{SessionMcp, SessionMcpServer};
use serde_json::{Value, json};

use super::spec::{self, Widget};
use super::{save_and_resolve, store_of, templates};
use crate::FondationRuntime;

pub const SERVER_NAME: &str = "fondation-widgets";
pub const NOTE: &str = "Fondation widgets: when the user asks for a Home Screen widget (iPhone or iPad), use the `fondation-widgets` MCP tools. Read widget_spec first, start from widget_templates when one is close, check with widget_preview, save with widget_save, then tell the user to add the Fondation \"Custom widget\" on the Home Screen and pick it. A widget is declarative JSON; its data comes from sources the daemon reads on the Mac (static values, public HTTP APIs, shell commands such as `gh`, or Fondation threads). Never put a secret in a widget.";

pub fn endpoint(http_port: u16, thread_id: &str) -> String {
    format!("http://127.0.0.1:{http_port}/mcp/widgets/{thread_id}")
}

/// What one agent session gets.
pub fn session_for(http_port: u16, thread_id: &str) -> SessionMcp {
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
    let widget_schema = json!({
        "type": "object",
        "description": "A widget in Fondation widget spec v1 (see widget_spec).",
        "properties": {
            "id": { "type": "string" },
            "name": { "type": "string" },
            "description": { "type": "string" },
            "refreshMinutes": { "type": "integer", "minimum": 5 },
            "style": { "type": "object" },
            "state": { "type": "object" },
            "sources": { "type": "object" },
            "actions": { "type": "object" },
            "layouts": { "type": "object" }
        },
        "required": ["name", "layouts"]
    });
    json!([
        {
            "name": "widget_spec",
            "description": "The Fondation widget format (JSON nodes, bindings, sources, actions, sizes). Read it before writing a widget.",
            "inputSchema": { "type": "object", "properties": {} }
        },
        {
            "name": "widget_templates",
            "description": "Finished widgets to start from (world clocks, tides, trip countdown, sprint status, workout, unread, agents). Each has its full JSON.",
            "inputSchema": { "type": "object", "properties": { "id": { "type": "string", "description": "Only this template, with its JSON." } } }
        },
        {
            "name": "widget_list",
            "description": "The user's saved widgets: id, name, description, sources and their last errors.",
            "inputSchema": { "type": "object", "properties": {} }
        },
        {
            "name": "widget_get",
            "description": "One saved widget, its full JSON and last data.",
            "inputSchema": { "type": "object", "properties": { "id": { "type": "string" } }, "required": ["id"] }
        },
        {
            "name": "widget_preview",
            "description": "Validates a widget and reads its sources without saving. Returns errors to fix and the data each source returned.",
            "inputSchema": { "type": "object", "properties": { "widget": widget_schema }, "required": ["widget"] }
        },
        {
            "name": "widget_save",
            "description": "Saves a widget (with `id`: replaces that widget; without: creates one). It appears on the user's phone within a minute. Returns the saved widget, its data, and source errors.",
            "inputSchema": { "type": "object", "properties": { "widget": widget_schema }, "required": ["widget"] }
        },
        {
            "name": "widget_delete",
            "description": "Deletes a saved widget. Only when the user asks.",
            "inputSchema": { "type": "object", "properties": { "id": { "type": "string" } }, "required": ["id"] }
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

fn summary(w: &Widget) -> Value {
    json!({
        "id": w.id,
        "name": w.name,
        "description": w.description,
        "template": w.template,
        "families": w.layouts.keys().collect::<Vec<_>>(),
        "sources": w.sources.keys().collect::<Vec<_>>(),
        "errors": w.resolved.errors,
        "updatedAtMs": w.updated_at_ms,
    })
}

fn parse_widget(args: &Value) -> Result<Widget, String> {
    let raw = args.get("widget").cloned().unwrap_or_else(|| args.clone());
    // Some agents send the JSON as a string.
    let raw = match raw {
        Value::String(s) => {
            serde_json::from_str(&s).map_err(|e| format!("widget is not JSON: {e}"))?
        }
        v => v,
    };
    Widget::from_value(raw)
}

/// One tool call. The thread comes from the URL, never from the agent.
pub async fn call(rt: &Arc<FondationRuntime>, thread_id: &str, name: &str, args: &Value) -> Value {
    let store = store_of(rt);
    match name {
        "widget_spec" => text_result(&json!(spec::SPEC_TEXT), false),
        "widget_templates" => {
            let all = templates::all();
            match args.get("id").and_then(Value::as_str) {
                Some(id) => match all.iter().find(|t| t.id == id) {
                    Some(t) => text_result(&templates::to_json(t), false),
                    None => text_result(&json!(format!("No template {id}.")), true),
                },
                None => text_result(
                    &json!(all.iter().map(templates::to_json).collect::<Vec<_>>()),
                    false,
                ),
            }
        }
        "widget_list" => text_result(
            &json!(store.list().iter().map(summary).collect::<Vec<_>>()),
            false,
        ),
        "widget_get" => match args
            .get("id")
            .and_then(Value::as_str)
            .and_then(|id| store.get(id))
        {
            Some(w) => text_result(&json!(w), false),
            None => text_result(&json!("No such widget."), true),
        },
        "widget_preview" => {
            let mut w = match parse_widget(args) {
                Ok(w) => w,
                Err(e) => return text_result(&json!({ "valid": false, "errors": [e] }), true),
            };
            let errors = spec::validate(&w);
            if !errors.is_empty() {
                return text_result(&json!({ "valid": false, "errors": errors }), true);
            }
            let data = super::fondation_data(rt);
            super::resolve::resolve_all(&mut w, &data, crate::now_ms()).await;
            text_result(
                &json!({ "valid": true, "data": w.resolved.data, "sourceErrors": w.resolved.errors }),
                false,
            )
        }
        "widget_save" => {
            let mut w = match parse_widget(args) {
                Ok(w) => w,
                Err(e) => return text_result(&json!({ "saved": false, "errors": [e] }), true),
            };
            if !w.id.is_empty() && store.get(&w.id).is_none() {
                return text_result(
                    &json!({ "saved": false, "errors": [format!("no saved widget {}: leave id out to create one", w.id)] }),
                    true,
                );
            }
            w.thread_id = Some(thread_id.to_string());
            match save_and_resolve(rt, w).await {
                Ok(w) => text_result(
                    &json!({
                        "saved": true,
                        "id": w.id,
                        "name": w.name,
                        "data": w.resolved.data,
                        "sourceErrors": w.resolved.errors,
                        "next": "Tell the user: long-press the Home Screen, tap Edit, Add Widget, Fondation, Custom widget, then pick this widget (or open Settings, Customize, Widgets in the Fondation app)."
                    }),
                    false,
                ),
                Err(errors) => text_result(&json!({ "saved": false, "errors": errors }), true),
            }
        }
        "widget_delete" => match args.get("id").and_then(Value::as_str) {
            Some(id) if store.delete(id) => text_result(&json!({ "deleted": id }), false),
            _ => text_result(&json!("No such widget."), true),
        },
        other => text_result(&json!(format!("Unknown tool {other}.")), true),
    }
}

/// One JSON-RPC message. `None` for notifications.
pub async fn rpc(rt: &Arc<FondationRuntime>, thread_id: &str, msg: Value) -> Option<Value> {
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
            Ok(call(rt, thread_id, name, &args).await)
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
    if let Value::Array(items) = body {
        let mut out = Vec::new();
        for item in items {
            if let Some(r) = rpc(&rt, &thread_id, item).await {
                out.push(r);
            }
        }
        return if out.is_empty() {
            StatusCode::ACCEPTED.into_response()
        } else {
            Json(Value::Array(out)).into_response()
        };
    }
    match rpc(&rt, &thread_id, body).await {
        Some(r) => Json(r).into_response(),
        None => StatusCode::ACCEPTED.into_response(),
    }
}
