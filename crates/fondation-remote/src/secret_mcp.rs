//! `fondation-secrets` (#2): the MCP server with `request_secret` alone, for every chat, bot,
//! automation and scheduled task (`/mcp/secrets/{thread_id}`, streamable HTTP JSON-RPC, the
//! thread's agent bearer token).
//!
//! The chat a request belongs to comes from the path, checked against the token: its approvals
//! are those of its own project, bot, automation or task. A native bot has no MCP session: it
//! gets the same tool from its engine ([`request_for_bot`]).

use std::sync::Arc;

use axum::extract::{Path as AxumPath, State};
use axum::http::{HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::post;
use axum::{Json, Router};
use fondation_ext_api::TurnCtx;
use fondation_mcp::secret_tool::{self, MAX_WAIT_MS, NAME, NOTE};
use fondation_providers::session_mcp::SECRETS_SERVER_NAME;
use fondation_providers::{SessionMcp, SessionMcpServer};
use serde_json::{Map, Value, json};

use crate::FondationRuntime;
use crate::mcp_wait::reply_when_ready;

fn endpoint(http_port: u16, thread_id: &str) -> String {
    format!("http://127.0.0.1:{http_port}/mcp/secrets/{thread_id}")
}

/// What every turn with an MCP session gets.
pub(crate) fn session_for(ctx: &TurnCtx) -> SessionMcp {
    if ctx.native {
        return SessionMcp::default();
    }
    SessionMcp {
        servers: vec![SessionMcpServer {
            name: SECRETS_SERVER_NAME.into(),
            url: endpoint(ctx.http_port, &ctx.thread_id),
            headers: vec![(
                "Authorization".into(),
                crate::agent_tokens::bearer_for(&ctx.thread_id),
            )],
            stdio: None,
        }],
        notes: vec![NOTE.into()],
    }
}

/// The arguments of the agent, for the chat `thread_id` whatever they say. A `value` is dropped:
/// an agent that already has one needs no card.
fn arguments(thread_id: &str, args: &Value) -> Map<String, Value> {
    let mut args = args.as_object().cloned().unwrap_or_default();
    for key in ["value", "threadId"] {
        args.remove(key);
    }
    args.insert("thread_id".into(), json!(thread_id));
    if let Some(ms) = args.get("timeoutMs").and_then(Value::as_u64) {
        args.insert("timeoutMs".into(), json!(ms.min(MAX_WAIT_MS)));
    }
    args
}

async fn request(rt: &Arc<FondationRuntime>, args: Map<String, Value>) -> Result<Value, String> {
    if args
        .get("label")
        .and_then(Value::as_str)
        .is_none_or(str::is_empty)
    {
        return Err("label is required".into());
    }
    crate::secret_requests::request_secret(rt.core(), &Value::Object(args)).await
}

/// `request_secret` of a native bot. It has no browser tools: a value is always a file.
pub(crate) fn request_for_bot(
    rt: Result<Arc<FondationRuntime>, String>,
    thread_id: &str,
    args: &Value,
) -> fondation_bots::host::ShowFuture {
    let mut args = arguments(thread_id, args);
    args.insert("delivery".into(), json!("file"));
    Box::pin(async move { Ok(request(&rt?, args).await?.to_string()) })
}

pub(crate) async fn call(rt: Arc<FondationRuntime>, thread_id: String, params: Value) -> Value {
    let name = params.get("name").and_then(Value::as_str).unwrap_or("");
    let out = if let Some(why) = crate::main_chat::tools::tool_refusal(&rt, &thread_id, name) {
        Err(why)
    } else if name == NAME {
        request(&rt, arguments(&thread_id, &params["arguments"])).await
    } else {
        Err(format!("Unknown tool: {name}"))
    };
    let is_error = out.is_err();
    let text = out.map_or_else(|e| e, |v| v.to_string());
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
            "serverInfo": { "name": SECRETS_SERVER_NAME, "version": env!("CARGO_PKG_VERSION") },
            "instructions": NOTE,
        }),
        "ping" => json!({}),
        "tools/list" => json!({ "tools": [{
            "name": NAME,
            "description": secret_tool::DESC,
            "inputSchema": secret_tool::input_schema(),
        }] }),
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
        "/mcp/secrets/{thread_id}",
        post(handle).get(no_stream).delete(no_stream),
    )
}

#[cfg(test)]
#[path = "secret_mcp_tests.rs"]
mod tests;
