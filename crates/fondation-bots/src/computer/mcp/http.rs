//! The HTTP route of the `fondation-computer` server.

use axum::body::Bytes;
use axum::extract::{Path as AxumPath, State};
use axum::http::{HeaderMap, StatusCode, header};
use axum::response::{IntoResponse, Response};
use axum::routing::post;
use axum::{Json, Router};
use fondation_mcp::wait::reply_when_ready;
use serde_json::{Value, json};

use super::rpc;
use crate::BotsRuntime;
use crate::computer::gateway::NOT_HOME_THREAD;

/// Only the bearer token issued to this home thread opens its route.
fn authorized(rt: &BotsRuntime, thread_id: &str, headers: &HeaderMap) -> bool {
    headers
        .get(header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("Bearer "))
        .is_some_and(|t| rt.mcp_tokens.verify(thread_id, t))
}

async fn mcp_handle(
    State(rt): State<BotsRuntime>,
    AxumPath(thread_id): AxumPath<String>,
    headers: HeaderMap,
    body: Bytes,
) -> Response {
    if !authorized(&rt, &thread_id, &headers) {
        return (StatusCode::UNAUTHORIZED, "missing or wrong bearer token").into_response();
    }
    match rt.store.bot_by_home_thread(&thread_id) {
        Ok(Some(_)) => {}
        Ok(None) => return (StatusCode::FORBIDDEN, NOT_HOME_THREAD).into_response(),
        Err(e) => {
            tracing::warn!(error = %e, "bot_lookup_failed");
            return (StatusCode::INTERNAL_SERVER_ERROR, "bot store unavailable").into_response();
        }
    }
    let Ok(body) = serde_json::from_slice::<Value>(&body) else {
        let err = json!({
            "jsonrpc": "2.0",
            "id": null,
            "error": { "code": -32700, "message": "Parse error" },
        });
        return (StatusCode::BAD_REQUEST, Json(err)).into_response();
    };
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
    if body.get("id").is_none() {
        return StatusCode::ACCEPTED.into_response();
    }
    // An approval card waits up to `approval_timeout_secs`.
    let call = body.clone();
    let answer = async move { rpc(&rt, &thread_id, body).await.unwrap_or_default() };
    reply_when_ready(&headers, &call, answer).await
}

async fn no_stream() -> StatusCode {
    StatusCode::METHOD_NOT_ALLOWED
}

/// `POST /mcp/computer/{thread_id}`; `GET` and `DELETE` answer 405 (no SSE stream).
pub fn mcp_routes() -> Router<BotsRuntime> {
    Router::new().route(
        "/mcp/computer/{thread_id}",
        post(mcp_handle).get(no_stream).delete(no_stream),
    )
}
