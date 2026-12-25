//! Per-thread bearer tokens of the agent MCP servers (audit SEC1).
//!
//! Every agent session gets, in its MCP entries, a random token tied to its own thread. The
//! daemon's agent servers (`/mcp/agent-browser`, `/mcp/agent-devices`, `/mcp/widgets`,
//! `/mcp/health`, `/mcp/memory`, `/mcp/secrets`, `/mcp/visuals`, `/mcp/bot`, and `/mcp` itself) accept a
//! token only for the thread it was issued to, and `/mcp` takes the calling thread (`sender_thread_id`) from the
//! token, never from the arguments. Agents never receive the API token. Tokens live in memory
//! for the daemon's run: a new run gives every session a new token on its next turn.

use std::collections::HashMap;
use std::sync::{Arc, LazyLock};

use axum::extract::State;
use axum::http::{HeaderMap, StatusCode, header};
use axum::response::{IntoResponse, Response};
use futures_util::future::BoxFuture;
use parking_lot::Mutex;
use serde_json::{Value, json};

use crate::FondationRuntime;
use crate::local_guard::{current_request_auth, with_auth};
use crate::mcp_wait::reply_when_ready;

/// thread id -> token.
static TOKENS: LazyLock<Mutex<HashMap<String, String>>> = LazyLock::new(Default::default);

tokio::task_local! {
    static CALLING_THREAD: String;
}

/// The thread's token (64 hex characters), created the first time.
pub fn token_for(thread_id: &str) -> String {
    TOKENS
        .lock()
        .entry(thread_id.to_string())
        .or_insert_with(|| {
            let bytes: [u8; 32] = rand::random();
            bytes.iter().map(|b| format!("{b:02x}")).collect()
        })
        .clone()
}

/// `Authorization` header value for the thread's MCP entries.
pub fn bearer_for(thread_id: &str) -> String {
    format!("Bearer {}", token_for(thread_id))
}

fn constant_eq(a: &[u8], b: &[u8]) -> bool {
    a.len() == b.len() && a.iter().zip(b).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0
}

fn presented(headers: &HeaderMap) -> Option<&str> {
    headers
        .get(header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("Bearer "))
        .map(str::trim)
        .filter(|t| !t.is_empty())
}

/// True only for the token issued to `thread_id`.
pub fn verify(thread_id: &str, token: &str) -> bool {
    TOKENS
        .lock()
        .get(thread_id)
        .is_some_and(|want| constant_eq(want.as_bytes(), token.as_bytes()))
}

/// The thread a token was issued to.
pub fn thread_of(token: &str) -> Option<String> {
    TOKENS
        .lock()
        .iter()
        .find(|(_, t)| constant_eq(t.as_bytes(), token.as_bytes()))
        .map(|(id, _)| id.clone())
}

/// The request carries the token of `thread_id`.
pub fn authorized(headers: &HeaderMap, thread_id: &str) -> bool {
    presented(headers).is_some_and(|t| verify(thread_id, t))
}

/// The thread whose agent token authenticated the MCP call in progress, if any.
pub fn calling_thread() -> Option<String> {
    CALLING_THREAD.try_with(Clone::clone).ok()
}

/// Runs `f` as an MCP call of `thread_id`'s agent session.
pub async fn as_calling_thread<F: std::future::Future>(thread_id: String, f: F) -> F::Output {
    CALLING_THREAD.scope(thread_id, f).await
}

/// Binds the caller fields of an MCP call to the calling thread (`sender_thread_id`, the parent
/// of a delegated task, the chat a secret or a new browser tab is asked for), whatever the agent
/// wrote. Unchanged outside an agent call.
pub fn bind_caller(tool: &str, mut args: Value) -> Value {
    let Some(thread) = calling_thread() else {
        return args;
    };
    if !args.is_object() {
        args = Value::Object(Default::default());
    }
    if let Some(obj) = args.as_object_mut() {
        obj.remove("senderThreadId");
        obj.insert("sender_thread_id".into(), Value::String(thread.clone()));
        if tool == "delegate_task" {
            obj.insert("parent_thread_id".into(), Value::String(thread));
        } else if matches!(
            tool,
            "request_secret" | "preview_open" | "html_render" | "html_read" | "media_send"
        ) {
            // The approvals of saved secrets belong to that chat's project, bot or automation.
            // A page or a file is shown in the chat that made it, never in another one.
            obj.remove("threadId");
            obj.insert("thread_id".into(), Value::String(thread));
        }
    }
    args
}

/// Who may call `/mcp`: the API token (or the tunnel, or a full client) runs as the app; an
/// agent token runs as that thread's agent. Anything else is refused.
pub enum McpCaller {
    App,
    Agent(String),
}

pub fn mcp_caller(headers: &HeaderMap) -> Option<McpCaller> {
    if current_request_auth().is_some_and(|a| a.counts_as_token()) {
        return Some(McpCaller::App);
    }
    presented(headers).and_then(thread_of).map(McpCaller::Agent)
}

/// `POST /mcp`: the Fondation MCP server, for the app (API token) or an agent (its token).
pub async fn mcp_route(
    State(rt): State<Arc<FondationRuntime>>,
    headers: HeaderMap,
    body: axum::Json<fondation_mcp::JsonRpcReq>,
) -> Response {
    match mcp_caller(&headers) {
        Some(McpCaller::App) => answer_mcp(rt, &headers, body, None, None).await,
        Some(McpCaller::Agent(thread)) => answer_mcp(rt, &headers, body, Some(thread), None).await,
        None => unauthorized(),
    }
}

/// Runs one request to the Fondation MCP server as `agent`'s thread and as `bot`, when it is one
/// of theirs. Some tools wait for the person.
pub(crate) async fn answer_mcp(
    rt: Arc<FondationRuntime>,
    headers: &HeaderMap,
    axum::Json(req): axum::Json<fondation_mcp::JsonRpcReq>,
    agent: Option<String>,
    bot: Option<String>,
) -> Response {
    let call = json!({ "params": req.params });
    let state = fondation_mcp::McpState {
        bridge: Arc::new(crate::mcp_bridge::RuntimeMcpBridge { rt }),
    };
    let mut answer: BoxFuture<'static, Value> = Box::pin(async move {
        let axum::Json(answer) = fondation_mcp::handle_mcp(State(state), axum::Json(req)).await;
        json!(answer)
    });
    if let Some(bot) = bot {
        answer = Box::pin(crate::bots_glue::as_calling_bot(bot, answer));
    }
    if let Some(thread) = agent {
        answer = Box::pin(as_calling_thread(thread, answer));
    }
    reply_when_ready(headers, &call, with_auth(answer)).await
}

/// 401 of an agent route called without its thread's token.
pub fn unauthorized() -> Response {
    (StatusCode::UNAUTHORIZED, "missing or wrong bearer token").into_response()
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::http::HeaderValue;
    use serde_json::json;

    fn auth(token: &str) -> HeaderMap {
        let mut h = HeaderMap::new();
        h.insert(
            header::AUTHORIZATION,
            HeaderValue::from_str(&format!("Bearer {token}")).unwrap(),
        );
        h
    }

    #[test]
    fn a_token_opens_its_own_thread_only() {
        let a = token_for("thr_tok_a");
        let b = token_for("thr_tok_b");
        assert_eq!(a.len(), 64);
        assert_eq!(token_for("thr_tok_a"), a);
        assert_ne!(a, b);
        assert!(authorized(&auth(&a), "thr_tok_a"));
        assert!(!authorized(&auth(&a), "thr_tok_b"));
        assert!(!authorized(&auth(&b), "thr_tok_a"));
        assert!(!authorized(&HeaderMap::new(), "thr_tok_a"));
        assert!(!authorized(&auth(""), "thr_tok_a"));
        assert!(!authorized(&auth(&a[..63]), "thr_tok_a"));
        assert!(!authorized(&auth(&a), "thr_never_issued"));
        assert_eq!(thread_of(&a).as_deref(), Some("thr_tok_a"));
        assert_eq!(thread_of("nope"), None);
    }

    /// Every agent MCP route takes only the token of the thread in its path.
    #[tokio::test]
    async fn agent_routes_take_only_their_own_threads_token() {
        use fondation_auth::{AssetStore, HostIdentity};
        use fondation_providers::ProviderRegistry;
        use fondation_store::FondationStore;
        use tower::ServiceExt;
        let dir = tempfile::tempdir().unwrap();
        let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.path().join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
        let rt = FondationRuntime::new(id, store, assets, Arc::new(ProviderRegistry::default()), 0);
        let init = json!({ "jsonrpc": "2.0", "id": 1, "method": "initialize" }).to_string();
        for server in [
            "agent-browser",
            "agent-devices",
            "widgets",
            "health",
            "memory",
            "secrets",
            "visuals",
        ] {
            for (auth, want_ok) in [
                (None, false),
                (Some(bearer_for("thr_route_b")), false),
                (Some(bearer_for("thr_route_a")), true),
            ] {
                let mut req = axum::http::Request::post(format!("/mcp/{server}/thr_route_a"))
                    .header("Host", "127.0.0.1")
                    .header("Content-Type", "application/json");
                if let Some(a) = &auth {
                    req = req.header("Authorization", a);
                }
                let req = req.body(axum::body::Body::from(init.clone())).unwrap();
                let resp = crate::build_router(Arc::clone(&rt))
                    .oneshot(req)
                    .await
                    .unwrap();
                let refused = resp.status() == StatusCode::UNAUTHORIZED;
                assert_eq!(!refused, want_ok, "{server} {auth:?} {}", resp.status());
            }
        }
    }

    #[tokio::test]
    async fn caller_comes_from_the_token_not_the_arguments() {
        let args = json!({ "sender_thread_id": "thr_other", "senderThreadId": "thr_x", "decision": "accept" });
        // Outside an agent call nothing changes.
        assert_eq!(bind_caller("fondation_pending_request", args.clone()), args);
        let bound = as_calling_thread("thr_me".into(), async {
            bind_caller("fondation_pending_request", args.clone())
        })
        .await;
        assert_eq!(bound["sender_thread_id"], "thr_me");
        assert!(bound.get("senderThreadId").is_none());
        assert_eq!(bound["decision"], "accept");
        // The chat whose approvals of saved secrets apply.
        for tool in ["request_secret", "preview_open"] {
            let asked = as_calling_thread("thr_me".into(), async {
                bind_caller(
                    tool,
                    json!({ "thread_id": "thr_other", "threadId": "thr_x" }),
                )
            })
            .await;
            assert_eq!(asked["thread_id"], "thr_me", "{tool}");
            assert!(asked.get("threadId").is_none());
        }
        let d = as_calling_thread("thr_me".into(), async {
            bind_caller(
                "delegate_task",
                json!({ "parent_thread_id": "thr_other", "task": "t" }),
            )
        })
        .await;
        assert_eq!(d["parent_thread_id"], "thr_me");
    }
}
