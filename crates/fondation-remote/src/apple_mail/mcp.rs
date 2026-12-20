//! `fondation-mail`: the MCP server of Apple Mail (`/mcp/mail/{thread_id}`, streamable HTTP
//! JSON-RPC, bearer token of the thread like the other Fondation session servers).

use std::sync::Arc;

use axum::Json;
use axum::extract::{Path as AxumPath, State};
use axum::http::{HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use serde_json::{Value, json};

use super::tools::{self, MailCtx};
use super::{APPROVAL_WAIT, CardApprover, NOTE, SERVER_NAME, settings};
use crate::FondationRuntime;

const OFF_TEXT: &str = "Apple Mail is off. The user can turn it on in Fondation Settings > Connectors > Email on their Mac.";

fn text_result(text: String, is_error: bool) -> Value {
    json!({ "content": [{ "type": "text", "text": text }], "isError": is_error })
}

/// One tool call. The thread comes from the URL (checked against its token), never from the
/// agent's arguments.
pub async fn call(rt: &Arc<FondationRuntime>, thread_id: &str, name: &str, args: &Value) -> Value {
    let s = settings(rt);
    if !s.enabled {
        return text_result(OFF_TEXT.into(), true);
    }
    let Some(bots) = rt.bots() else {
        return text_result(
            "Apple Mail is not reachable: Fondation Computer Helper is not running on this Mac."
                .into(),
            true,
        );
    };
    let approver = CardApprover {
        rt: Arc::clone(rt),
        wait: APPROVAL_WAIT,
    };
    let ctx = MailCtx {
        helper: bots.helper.as_ref(),
        settings: &s,
        approver: &approver,
        thread_id,
    };
    let (text, is_error) = tools::call(&ctx, name, args).await;
    text_result(text, is_error)
}

/// One JSON-RPC message. `None` for notifications.
pub async fn rpc(rt: &Arc<FondationRuntime>, thread_id: &str, msg: Value) -> Option<Value> {
    let id = msg.get("id").cloned()?;
    let method = msg.get("method").and_then(Value::as_str).unwrap_or("");
    let params = msg.get("params").cloned().unwrap_or(json!({}));
    let result = match method {
        "initialize" => Ok(json!({
            "protocolVersion": params.get("protocolVersion").and_then(Value::as_str).unwrap_or("2025-03-26"),
            "capabilities": { "tools": { "listChanged": false } },
            "serverInfo": { "name": SERVER_NAME, "version": env!("CARGO_PKG_VERSION") },
            "instructions": NOTE,
        })),
        "ping" => Ok(json!({})),
        "tools/list" => Ok(json!({ "tools": tools::tool_list() })),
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

pub async fn no_stream() -> StatusCode {
    StatusCode::METHOD_NOT_ALLOWED
}

pub async fn handle(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
    headers: HeaderMap,
    Json(body): Json<Value>,
) -> Response {
    if !crate::agent_tokens::authorized(&headers, &thread_id) {
        return crate::agent_tokens::unauthorized();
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
