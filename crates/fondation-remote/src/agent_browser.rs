//! Agent browser access.
//!
//! The `preview_*` browser tools reach an agent session only while the setting is on for the
//! thread's project, through a dedicated server, `fondation-browser`, mounted at `/mcp/agent-browser/{thread_id}`:
//!
//! - [`session_for`] decides, per turn, what the agent session gets: the server and a short note
//!   when the setting is on, only a note saying it is off otherwise (no tools);
//! - [`agent_browser_router`] serves MCP streamable HTTP (JSON responses). Calls go to the
//!   daemon's server browser ([`crate::preview_browser`]): a Chromium tab the Mac and iPhone
//!   watch live through `/api/preview-stream`;
//! - the setting is checked again on every call, so turning it off stops a running session.
//!
//! Requests need `Authorization: Bearer <token>`, the per-thread token of `agent_tokens`: a
//! session's token opens its own thread's server only.

use std::sync::Arc;

use axum::extract::{Path as AxumPath, State};
use axum::http::{HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::post;
use axum::{Json, Router};
use fondation_providers::{SessionMcp, SessionMcpServer};
use fondation_store::FondationStore;
use serde_json::{Value, json};

use crate::FondationRuntime;

/// MCP server name the agent sees (`mcp__fondation-browser__preview_open` in Claude).
pub const SERVER_NAME: &str = "fondation-browser";
/// KV key of the global switch (Settings > Agent browser access).
pub const GLOBAL_KEY: &str = "settings.agentBrowserAccess";

/// KV key of a project's override.
pub fn project_key(project_id: &str) -> String {
    format!("settings.project.{project_id}.agentBrowserAccess")
}

/// Session note when the setting is on.
pub const ON_NOTE: &str = "Fondation integrated browser: the `fondation-browser` MCP tools (preview_open, preview_navigate, preview_snapshot, preview_act, ...) drive the browser panel of the Fondation app. The user watches that page live on the Mac and iPhone. When the user asks to open or use a web page or the integrated browser, call preview_open with the URL, then preview_snapshot to read it. On a sign-in page, read `login` in preview_status first: Fondation asks the user to approve a saved login and types it itself. Never ask the user for a password in chat.";

/// Session note, and tool error, when the setting is off.
pub const OFF_MESSAGE: &str = "Agent browser access is off for this project in Fondation (Settings > Agent browser access), so this session has no browser tools. If the user asks you to open or use the integrated browser, tell them to turn on Agent browser access, then send the request again.";

/// Default: on.
const DEFAULT_ON: bool = true;

/// Whether agent browser access is on: project override, else global switch, else on.
pub fn enabled(store: &FondationStore, project_id: Option<&str>) -> bool {
    let mut keys = Vec::new();
    if let Some(p) = project_id.filter(|p| !p.is_empty()) {
        keys.push(project_key(p));
    }
    keys.push(GLOBAL_KEY.to_string());
    for key in keys {
        if let Ok(Some(value)) = store.get_kv(&key)
            && let Some(on) = parse_switch(&value)
        {
            return on;
        }
    }
    DEFAULT_ON
}

fn parse_switch(value: &Value) -> Option<bool> {
    match value {
        Value::Bool(b) => Some(*b),
        Value::Number(n) => n.as_i64().map(|n| n != 0),
        Value::String(s) => match s.trim() {
            "true" | "1" => Some(true),
            "false" | "0" => Some(false),
            _ => None,
        },
        _ => None,
    }
}

/// Endpoint of one thread's server.
pub fn endpoint(http_port: u16, thread_id: &str) -> String {
    format!("http://127.0.0.1:{http_port}/mcp/agent-browser/{thread_id}")
}

/// What one session gets, from the resolved setting (pure: unit-tested).
pub fn session_for_setting(on: bool, http_port: u16, thread_id: &str) -> SessionMcp {
    if !on {
        return SessionMcp {
            servers: Vec::new(),
            notes: vec![OFF_MESSAGE.to_string()],
        };
    }
    SessionMcp {
        servers: vec![SessionMcpServer {
            name: SERVER_NAME.into(),
            url: endpoint(http_port, thread_id),
            headers: vec![(
                "Authorization".into(),
                crate::agent_tokens::bearer_for(thread_id),
            )],
            stdio: None,
        }],
        notes: vec![ON_NOTE.to_string()],
    }
}

/// Project of a thread, from the orchestrator state.
fn project_of(rt: &FondationRuntime, thread_id: &str) -> Option<String> {
    let st = rt.store.load_orchestrator_state().ok()?;
    st.threads.get(thread_id).map(|t| t.project_id.clone())
}

/// What the agent session of `thread_id` gets for its next turn.
pub fn session_for(rt: &FondationRuntime, thread_id: &str) -> SessionMcp {
    let project = project_of(rt, thread_id);
    session_for_setting(
        enabled(&rt.store, project.as_deref()),
        rt.http_port,
        thread_id,
    )
}

/// Removes the shared token file older daemons wrote (SEC1): agent tokens are per thread now.
fn remove_old_token_file(rt: &FondationRuntime) {
    let _ = std::fs::remove_file(rt.store.data_dir().join("agent-browser.token"));
}

pub fn agent_browser_router(rt: Arc<FondationRuntime>) -> Router {
    remove_old_token_file(&rt);
    Router::new()
        .route(
            "/mcp/agent-browser/{thread_id}",
            post(handle).get(no_stream).delete(no_stream),
        )
        .with_state(rt)
}

/// No server-initiated stream (streamable HTTP lets the server answer 405).
async fn no_stream() -> StatusCode {
    StatusCode::METHOD_NOT_ALLOWED
}

async fn handle(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
    headers: HeaderMap,
    Json(body): Json<Value>,
) -> Response {
    if !crate::agent_tokens::authorized(&headers, &thread_id) {
        return crate::agent_tokens::unauthorized();
    }
    // A batch is answered item by item; notifications get 202 with no body.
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

/// One JSON-RPC message. `None` for notifications.
pub async fn rpc(rt: &Arc<FondationRuntime>, thread_id: &str, msg: Value) -> Option<Value> {
    let id = msg.get("id").cloned()?;
    let method = msg.get("method").and_then(Value::as_str).unwrap_or("");
    let params = msg.get("params").cloned().unwrap_or(json!({}));
    let result = match method {
        "initialize" => {
            let asked = params.get("protocolVersion").and_then(Value::as_str);
            let version = asked.unwrap_or("2025-03-26");
            Ok(json!({
                "protocolVersion": version,
                "capabilities": { "tools": { "listChanged": false } },
                "serverInfo": { "name": SERVER_NAME, "version": env!("CARGO_PKG_VERSION") },
                "instructions": ON_NOTE,
            }))
        }
        "ping" => Ok(json!({})),
        "tools/list" => {
            let mut tools = json!(tool_list());
            fondation_providers::session_mcp::declare_reads(
                &mut tools,
                &["preview_status", "preview_list", "preview_snapshot"],
            );
            Ok(json!({ "tools": tools }))
        }
        "tools/call" => Ok(call(rt, thread_id, &params).await),
        other => Err(json!({ "code": -32601, "message": format!("Unknown method: {other}") })),
    };
    Some(match result {
        Ok(r) => json!({ "jsonrpc": "2.0", "id": id, "result": r }),
        Err(e) => json!({ "jsonrpc": "2.0", "id": id, "error": e }),
    })
}

fn text_result(v: &Value, is_error: bool) -> Value {
    let text = match v {
        Value::String(s) => s.clone(),
        other => serde_json::to_string(other).unwrap_or_default(),
    };
    json!({ "content": [{ "type": "text", "text": text }], "isError": is_error })
}

/// `tools/call`: the thread comes from the URL, never from the agent.
pub(crate) async fn call(rt: &Arc<FondationRuntime>, thread_id: &str, params: &Value) -> Value {
    let name = params.get("name").and_then(Value::as_str).unwrap_or("");
    let mut args = params.get("arguments").cloned().unwrap_or(json!({}));
    if !args.is_object() {
        args = json!({});
    }
    if !TOOLS.iter().any(|t| t.0 == name) {
        return text_result(&json!(format!("Unknown tool {name}.")), true);
    }
    if let Some(why) = crate::main_chat::tools::tool_refusal(rt, thread_id, name) {
        return text_result(&json!(why), true);
    }
    let project = project_of(rt, thread_id);
    if !enabled(&rt.store, project.as_deref()) {
        return text_result(&json!(OFF_MESSAGE), true);
    }
    // A tab of another thread is not this agent's.
    if let Some(tab) = args.get("tabId").and_then(Value::as_str)
        && let Some(s) = crate::preview_browser::session(tab)
        && s.thread_id != thread_id
    {
        return text_result(
            &json!(format!("Tab {tab} belongs to another thread.")),
            true,
        );
    }
    args["thread_id"] = json!(thread_id);
    let backend = match name {
        "preview_list" => "fondation_preview_list",
        "preview_close" => "fondation_preview_close",
        n => n,
    };
    let include_image = args.get("includeImage").and_then(Value::as_bool) == Some(true);
    let save = args.get("save").and_then(Value::as_bool) == Some(true);
    match crate::preview_browser::call_tool(rt, backend, &args).await {
        Ok(v) if backend == "preview_snapshot" => snapshot_result(rt, v, include_image, save),
        Ok(v) => text_result(&v, false),
        Err(e) => text_result(&json!(e), true),
    }
}

/// Snapshot text near 20 KB; the PNG only when asked (`includeImage`, `save`).
fn snapshot_result(rt: &FondationRuntime, mut v: Value, include_image: bool, save: bool) -> Value {
    let data = v
        .pointer_mut("/screenshot/data")
        .map(Value::take)
        .and_then(|d| d.as_str().map(String::from));
    if let Some(shot) = v.get_mut("screenshot").and_then(Value::as_object_mut) {
        shot.remove("data");
    }
    if save && let Some(path) = data.as_deref().and_then(|d| save_png(rt, d)) {
        v["screenshotPath"] = json!(path);
    }
    let text = bound_snapshot(v);
    let mut content = vec![json!({ "type": "text", "text": text })];
    if include_image && let Some(d) = data {
        content.push(json!({ "type": "image", "data": d, "mimeType": "image/png" }));
    }
    json!({ "content": content, "isError": false })
}

/// Snapshot JSON near 20 KB: logs go first, then long text is cut.
/// The result stays valid JSON; `omitted` says what was dropped or cut.
fn bound_snapshot(mut v: Value) -> String {
    const CAP: usize = 20_000;
    let len = |v: &Value| serde_json::to_string(v).map(|s| s.len()).unwrap_or(0);
    let mut omitted: Vec<String> = Vec::new();
    for key in ["networkEntries", "actionTimeline", "consoleEntries"] {
        if len(&v) <= CAP {
            break;
        }
        if v.get(key)
            .is_some_and(|x| x.as_array().is_some_and(|a| !a.is_empty()))
        {
            v[key] = json!([]);
            omitted.push(key.to_string());
        }
    }
    for key in ["visibleText", "accessibilityTree"] {
        let over = len(&v).saturating_sub(CAP);
        if over == 0 {
            break;
        }
        let Some(field) = v.get(key) else { continue };
        let s = match field {
            Value::String(s) => s.clone(),
            other => serde_json::to_string(other).unwrap_or_default(),
        };
        // JSON escaping can make the cut cost more than its length: keep a margin.
        let mut cut = s.len().saturating_sub(over + over / 4 + 64);
        while cut > 0 && !s.is_char_boundary(cut) {
            cut -= 1;
        }
        v[key] = json!(format!("{}…", &s[..cut]));
        omitted.push(format!("{key} cut"));
    }
    if !omitted.is_empty() {
        v["omitted"] = json!(omitted);
    }
    serde_json::to_string(&v).unwrap_or_default()
}

fn save_png(rt: &FondationRuntime, b64: &str) -> Option<String> {
    use base64::Engine;
    let png = base64::engine::general_purpose::STANDARD.decode(b64).ok()?;
    let dir = rt.store.data_dir().join("agent-browser-screenshots");
    std::fs::create_dir_all(&dir).ok()?;
    let path = dir.join(format!("snapshot-{}.png", uuid::Uuid::now_v7().simple()));
    std::fs::write(&path, png).ok()?;
    Some(path.display().to_string())
}

/// Tool names and descriptions.
const TOOLS: &[(&str, &str)] = &[
    (
        "preview_status",
        "Status of this thread's browser tabs: url, title, loading, dialog, owner, visible.",
    ),
    (
        "preview_open",
        "Open a URL in the Fondation browser panel the user watches live on the Mac and iPhone. Reuses this thread's tab unless reuseExistingTab is false.",
    ),
    (
        "preview_navigate",
        "Navigate the chosen tab. Pass `url` for a website, or `target:{kind:'environment-port',port}` for a dev server. Exactly one of `url` and `target`.",
    ),
    (
        "preview_snapshot",
        "Returns page state, accessibility tree with refs (e1, e2...), visible text, console, network and screenshot size. Target one element with `locator='aria-ref=<ref>'`. Refs die on navigation. Text caps near 20 KB. `includeImage=true` returns the PNG, `save=true` writes it and returns `screenshotPath`.",
    ),
    (
        "preview_act",
        "Act on the chosen tab: click, type, hover, select, drag, upload, press, scroll. Target with `locator='aria-ref=<ref>'` from preview_snapshot, `text=...`, a CSS selector, or `x` and `y`. type: literal `text`, `clear=true` replaces it. press: one `key` such as 'Enter', with `modifiers`.",
    ),
    (
        "preview_evaluate",
        "Run a JavaScript expression in the page. It can change page state. Returns `{value}`.",
    ),
    (
        "preview_wait_for",
        "Wait until all given locator, selector, text, and urlIncludes conditions match in the chosen tab.",
    ),
    (
        "preview_dialog",
        "Accept or dismiss the open JavaScript dialog (`promptText` for prompts).",
    ),
    (
        "preview_resize",
        "Resize the chosen tab: {mode:'fill'}, {mode:'freeform',width,height}, or {mode:'preset',preset,orientation}.",
    ),
    (
        "preview_set_appearance",
        "Set `prefers-color-scheme` for the chosen tab: 'dark', 'light', or 'system'.",
    ),
    ("preview_recording_start", "Start recording the chosen tab."),
    (
        "preview_recording_stop",
        "Stop recording the chosen tab. Returns a local path to the WebM file.",
    ),
    ("fondation_preview_list", "List this thread's browser tabs."),
    (
        "fondation_preview_close",
        "Close a browser tab of this thread.",
    ),
];

fn schema_for(name: &str) -> Value {
    let tab = json!({ "type": "string", "description": "Tab id from preview_status. Default: this thread's latest tab." });
    let timeout = json!({ "type": "integer", "description": "Milliseconds, default 15000." });
    match name {
        "preview_open" => json!({ "type": "object", "properties": {
            "url": { "type": "string", "description": "Website URL." },
            "target": { "type": "object", "description": "{kind:'environment-port',port,path?,protocol?}" },
            "reuseExistingTab": { "type": "boolean", "description": "Default true." },
            "width": { "type": "integer" }, "height": { "type": "integer" },
            "tabId": tab } }),
        "preview_navigate" => json!({ "type": "object", "properties": {
            "url": { "type": "string" },
            "target": { "type": "object", "description": "{kind:'url',url} or {kind:'environment-port',port,path?,protocol?}" },
            "readiness": { "type": "string", "enum": ["load", "domContentLoaded", "none"] },
            "timeoutMs": timeout, "tabId": tab } }),
        "preview_snapshot" => json!({ "type": "object", "properties": {
            "includeImage": { "type": "boolean", "description": "Default false. True only to see the page." },
            "save": { "type": "boolean", "description": "Write PNG, return `screenshotPath`." },
            "tabId": tab } }),
        "preview_act" => json!({ "type": "object", "required": ["action"], "properties": {
            "action": { "type": "string", "enum": ["click", "type", "hover", "select", "drag", "upload", "press", "scroll"] },
            "locator": { "type": "string", "description": "aria-ref=<ref>, text=..., or a CSS selector." },
            "x": { "type": "number" }, "y": { "type": "number" },
            "text": { "type": "string" }, "clear": { "type": "boolean" },
            "secretRef": { "type": "string", "description": "Type a secret from request_secret instead of text. A saved secret only works on the site it was approved for." },
            "button": { "type": "string", "enum": ["left", "middle", "right"] },
            "clickCount": { "type": "integer", "minimum": 1, "maximum": 3 },
            "values": { "type": "array", "items": { "type": "string" } },
            "source": { "type": "string" }, "target": { "type": "string" },
            "paths": { "type": "array", "items": { "type": "string" } },
            "key": { "type": "string" },
            "modifiers": { "type": "array", "items": { "type": "string", "enum": ["Alt", "Control", "Meta", "Shift"] } },
            "deltaX": { "type": "number" }, "deltaY": { "type": "number" },
            "timeoutMs": timeout, "tabId": tab } }),
        "preview_evaluate" => json!({ "type": "object", "required": ["expression"], "properties": {
            "expression": { "type": "string" },
            "awaitPromise": { "type": "boolean", "description": "Default true." },
            "tabId": tab } }),
        "preview_wait_for" => json!({ "type": "object", "properties": {
            "selector": { "type": "string" }, "locator": { "type": "string" },
            "text": { "type": "string" }, "urlIncludes": { "type": "string" },
            "timeoutMs": timeout, "tabId": tab } }),
        "preview_dialog" => json!({ "type": "object", "required": ["accept"], "properties": {
            "accept": { "type": "boolean" }, "promptText": { "type": "string" }, "tabId": tab } }),
        "preview_resize" => json!({ "type": "object", "properties": {
            "mode": { "type": "string", "enum": ["fill", "freeform", "preset"] },
            "width": { "type": "integer" }, "height": { "type": "integer" },
            "preset": { "type": "string" },
            "orientation": { "type": "string", "enum": ["portrait", "landscape"] },
            "tabId": tab } }),
        "preview_set_appearance" => {
            json!({ "type": "object", "required": ["colorScheme"], "properties": {
            "colorScheme": { "type": "string", "enum": ["system", "light", "dark"] }, "tabId": tab } })
        }
        _ => json!({ "type": "object", "properties": { "tabId": tab } }),
    }
}

pub fn tool_list() -> Vec<Value> {
    TOOLS
        .iter()
        .map(|(name, description)| {
            json!({ "name": name, "description": description, "inputSchema": schema_for(name) })
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn on_gives_the_server_and_off_only_a_note() {
        let on = session_for_setting(true, 50338, "thr_1");
        assert_eq!(on.servers.len(), 1);
        assert_eq!(on.servers[0].name, SERVER_NAME);
        assert_eq!(
            on.servers[0].url,
            "http://127.0.0.1:50338/mcp/agent-browser/thr_1"
        );
        assert!(on.servers[0].headers[0].1.starts_with("Bearer "));

        let off = session_for_setting(false, 50338, "thr_1");
        assert!(off.servers.is_empty());
        assert_eq!(off.notes, vec![OFF_MESSAGE.to_string()]);
    }

    #[test]
    fn claude_args_follow_the_setting() {
        let session = session_for_setting(true, 50338, "thr_1");
        let on = fondation_providers::session_mcp::claude_args(&session, None);
        let config = fondation_providers::session_mcp::claude_config(&session).unwrap();
        assert!(
            config["mcpServers"]["fondation-browser"]["url"]
                .as_str()
                .unwrap()
                .ends_with("/mcp/agent-browser/thr_1")
        );
        assert!(
            on.iter()
                .any(|a| a == "--allowedTools=mcp__fondation-browser")
        );

        let session = session_for_setting(false, 50338, "thr_1");
        let off = fondation_providers::session_mcp::claude_args(&session, None);
        assert!(fondation_providers::session_mcp::claude_config(&session).is_none());
        assert!(!off.iter().any(|a| a.starts_with("--allowedTools")));
        assert!(off.iter().any(|a| a.starts_with("--append-system-prompt=")
            && a.contains("Agent browser access is off")));
    }

    #[test]
    fn tool_surface_is_the_browser_toolkit() {
        let names: Vec<String> = tool_list()
            .iter()
            .map(|t| t["name"].as_str().unwrap().to_string())
            .collect();
        for t in [
            "preview_open",
            "preview_navigate",
            "preview_snapshot",
            "preview_act",
            "preview_evaluate",
            "preview_wait_for",
            "preview_dialog",
            "preview_resize",
            "preview_set_appearance",
            "preview_recording_start",
            "preview_recording_stop",
            "preview_status",
            "fondation_preview_list",
            "fondation_preview_close",
        ] {
            assert!(names.iter().any(|n| n == t), "{t}");
        }
        for t in tool_list() {
            assert_eq!(t["inputSchema"]["type"], "object");
        }
    }

    #[test]
    fn bounded_snapshot_stays_valid_json() {
        let big = "é\"x".repeat(20_000);
        let v = json!({ "url": "https://www.google.com", "visibleText": big, "accessibilityTree": [{ "name": big }], "networkEntries": [big] });
        let text = bound_snapshot(v);
        let parsed: Value = serde_json::from_str(&text).expect("valid JSON");
        assert!(text.len() <= 20_000, "{}", text.len());
        assert_eq!(parsed["url"], "https://www.google.com");
        assert!(parsed["omitted"].as_array().unwrap().len() >= 2);
    }

    #[test]
    fn bearer_check() {
        let mut h = HeaderMap::new();
        assert!(!crate::agent_tokens::authorized(&h, "thr_ab"));
        h.insert(
            axum::http::header::AUTHORIZATION,
            crate::agent_tokens::bearer_for("thr_ab").parse().unwrap(),
        );
        assert!(crate::agent_tokens::authorized(&h, "thr_ab"));
        assert!(!crate::agent_tokens::authorized(&h, "thr_other"));
        h.insert(
            axum::http::header::AUTHORIZATION,
            "Bearer nope".parse().unwrap(),
        );
        assert!(!crate::agent_tokens::authorized(&h, "thr_ab"));
    }
}
