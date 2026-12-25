//! `fondation-visuals` (#29 to #32): the MCP server with the tools that show something in a chat
//! (`html_render`, `html_preview`, `html_read`, `media_send`), for every chat, automation and
//! scheduled task (`/mcp/visuals/{thread_id}`, streamable HTTP JSON-RPC, the thread's agent bearer
//! token).
//!
//! A page or a file goes to the chat of the path, checked against the token, whatever the
//! arguments say. A native bot has no MCP session: it gets the same tools from its engine.

use std::sync::Arc;

use axum::extract::{Path as AxumPath, State};
use axum::http::{HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::post;
use axum::{Json, Router};
use fondation_ext_api::TurnCtx;
use fondation_mcp::visual_tools::{DESIGN_RULES, native_specs};
use fondation_providers::session_mcp::VISUALS_SERVER_NAME;
use fondation_providers::{SessionMcp, SessionMcpServer};
use serde_json::{Value, json};

use crate::FondationRuntime;
use crate::mcp_wait::reply_when_ready;

fn endpoint(http_port: u16, thread_id: &str) -> String {
    format!("http://127.0.0.1:{http_port}/mcp/visuals/{thread_id}")
}

/// What a turn of an agent that takes session servers gets: the tools, and the short design rules
/// (#32), the same for every provider. Never the rules without the tools.
pub(crate) fn session_for(rt: &FondationRuntime, ctx: &TurnCtx) -> SessionMcp {
    if ctx.native || !crate::coordinator_mcp::takes_server(rt, &ctx.thread_id) {
        return SessionMcp::default();
    }
    SessionMcp {
        servers: vec![SessionMcpServer {
            name: VISUALS_SERVER_NAME.into(),
            url: endpoint(ctx.http_port, &ctx.thread_id),
            headers: vec![(
                "Authorization".into(),
                crate::agent_tokens::bearer_for(&ctx.thread_id),
            )],
            stdio: None,
        }],
        notes: vec![DESIGN_RULES.into()],
    }
}

pub(crate) async fn call(rt: Arc<FondationRuntime>, thread_id: String, params: Value) -> Value {
    let name = params.get("name").and_then(Value::as_str).unwrap_or("");
    let out = if !native_specs().iter().any(|(tool, ..)| *tool == name) {
        Err(format!("Unknown tool: {name}"))
    } else if let Some(why) = crate::main_chat::tools::tool_refusal(&rt, &thread_id, name) {
        Err(why)
    } else {
        let mut args = match params.get("arguments") {
            Some(Value::Object(o)) => o.clone(),
            _ => Default::default(),
        };
        args.remove("threadId");
        crate::artifacts::show_for_bot(Ok(rt), &thread_id, name, Value::Object(args)).await
    };
    let is_error = out.is_err();
    let text = out.unwrap_or_else(|e| e);
    json!({ "content": [{ "type": "text", "text": text }], "isError": is_error })
}

async fn handle(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
    headers: HeaderMap,
    Json(msg): Json<Value>,
) -> Response {
    if !crate::agent_tokens::authorized(&headers, &thread_id) {
        return crate::agent_tokens::unauthorized();
    }
    let Some(id) = msg.get("id").cloned() else {
        return StatusCode::ACCEPTED.into_response();
    };
    let params = msg.get("params").cloned().unwrap_or_default();
    let result = match msg.get("method").and_then(Value::as_str).unwrap_or("") {
        "initialize" => json!({
            "protocolVersion": params.get("protocolVersion").and_then(Value::as_str).unwrap_or("2025-03-26"),
            "capabilities": { "tools": { "listChanged": false } },
            "serverInfo": { "name": VISUALS_SERVER_NAME, "version": env!("CARGO_PKG_VERSION") },
        }),
        "ping" => json!({}),
        "tools/list" => {
            let tools: Vec<Value> = native_specs()
                .into_iter()
                .map(|(name, description, schema)| {
                    // They show something in the chat of the session and change nothing else.
                    let reads = matches!(name, "html_preview" | "html_read");
                    json!({
                        "name": name, "description": description, "inputSchema": schema,
                        "annotations": {
                            "readOnlyHint": reads, "destructiveHint": false, "openWorldHint": false
                        },
                    })
                })
                .collect();
            json!({ "tools": tools })
        }
        // A long video takes a while to copy: the answer starts at once.
        "tools/call" => {
            let answer = async move {
                let result = call(rt, thread_id, params).await;
                json!({ "jsonrpc": "2.0", "id": id, "result": result })
            };
            return reply_when_ready(&headers, &msg, answer).await;
        }
        other => {
            let error = json!({ "code": -32601, "message": format!("Unknown method: {other}") });
            return Json(json!({ "jsonrpc": "2.0", "id": id, "error": error })).into_response();
        }
    };
    Json(json!({ "jsonrpc": "2.0", "id": id, "result": result })).into_response()
}

async fn no_stream() -> StatusCode {
    StatusCode::METHOD_NOT_ALLOWED
}

pub(crate) fn router() -> Router<Arc<FondationRuntime>> {
    Router::new().route(
        "/mcp/visuals/{thread_id}",
        post(handle).get(no_stream).delete(no_stream),
    )
}

#[cfg(test)]
#[path = "visual_mcp_tests.rs"]
mod tests;
