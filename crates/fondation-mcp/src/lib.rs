use std::sync::Arc;

use axum::extract::State;
use axum::routing::post;
use axum::{Json, Router};
use fondation_protocol::EnvironmentDescriptor;
use fondation_store::FondationStore;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

#[derive(Clone)]
pub struct McpState {
    pub store: Arc<FondationStore>,
    pub environment: EnvironmentDescriptor,
}

#[derive(Deserialize)]
pub struct JsonRpcReq {
    pub jsonrpc: String,
    pub id: Option<Value>,
    pub method: String,
    pub params: Option<Value>,
}

#[derive(Serialize)]
pub struct JsonRpcResp {
    pub jsonrpc: &'static str,
    pub id: Value,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub result: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<Value>,
}

pub fn mcp_router(state: McpState) -> Router {
    Router::new()
        .route("/mcp", post(handle_mcp))
        .with_state(state)
}

async fn handle_mcp(State(st): State<McpState>, Json(req): Json<JsonRpcReq>) -> Json<JsonRpcResp> {
    let id = req.id.unwrap_or(Value::Null);
    let result = match req.method.as_str() {
        "initialize" => json!({
            "protocolVersion": "2025-03-26",
            "capabilities": { "tools": { "listChanged": false } },
            "serverInfo": { "name": "fondation-ultra-mcp", "version": "0.1.0" }
        }),
        "tools/list" => json!({
            "tools": [
                { "name": "orchestrator_capabilities", "description": "List Fondation Ultra environment capabilities and active providers.", "inputSchema": { "type": "object", "properties": {} } },
                { "name": "fondation_thread_list", "description": "List active threads in this Fondation Ultra environment.", "inputSchema": { "type": "object", "properties": {} } },
                { "name": "fondation_thread_read", "description": "Read bounded timeline page of a thread.", "inputSchema": { "type": "object", "properties": { "thread_id": { "type": "string" } }, "required": ["thread_id"] } },
                { "name": "fondation_search", "description": "Full-text tantivy search across all local threads.", "inputSchema": { "type": "object", "properties": { "query": { "type": "string" } }, "required": ["query"] } }
            ]
        }),
        "tools/call" => {
            let params = req.params.unwrap_or_default();
            let tool = params.get("name").and_then(Value::as_str).unwrap_or("");
            let args = params.get("arguments").cloned().unwrap_or(json!({}));
            match tool {
                "orchestrator_capabilities" => json!({
                    "content": [{ "type": "text", "text": serde_json::to_string(&st.environment).unwrap_or_default() }]
                }),
                "fondation_thread_list" => {
                    let shell = st.store.get_shell_snapshot(st.environment.clone()).ok();
                    json!({ "content": [{ "type": "text", "text": serde_json::to_string(&shell).unwrap_or_default() }] })
                }
                "fondation_thread_read" => {
                    let tid = args.get("thread_id").and_then(Value::as_str).unwrap_or("");
                    let page = st.store.get_thread_page(tid, None, 50).ok();
                    json!({ "content": [{ "type": "text", "text": serde_json::to_string(&page).unwrap_or_default() }] })
                }
                "fondation_search" => {
                    let q = args.get("query").and_then(Value::as_str).unwrap_or("");
                    let hits = st.store.search(q, 20).unwrap_or_default();
                    json!({ "content": [{ "type": "text", "text": serde_json::to_string(&hits).unwrap_or_default() }] })
                }
                _ => {
                    return Json(JsonRpcResp {
                        jsonrpc: "2.0",
                        id,
                        result: None,
                        error: Some(json!({ "code": -32601, "message": format!("Unknown MCP tool: {tool}") })),
                    });
                }
            }
        }
        other => {
            return Json(JsonRpcResp {
                jsonrpc: "2.0",
                id,
                result: None,
                error: Some(json!({ "code": -32601, "message": format!("Unknown method: {other}") })),
            });
        }
    };

    Json(JsonRpcResp {
        jsonrpc: "2.0",
        id,
        result: Some(result),
        error: None,
    })
}
