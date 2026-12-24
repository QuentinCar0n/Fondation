use std::sync::Arc;

use async_trait::async_trait;
use axum::extract::State;
use axum::routing::post;
use axum::{Json, Router};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

pub mod visual_tools;

/// Bridge implemented by `FondationRuntime` so every catalog tool executes a real daemon operation.
#[async_trait]
pub trait McpRuntimeBridge: Send + Sync {
    async fn call_tool(&self, tool: &str, args: Value) -> Result<Value, String>;
}

/// Prefix of the error a bridge returns for a tool it does not run. `tools/call` answers it
/// with JSON-RPC -32601 (method not found).
pub const NOT_IMPLEMENTED: &str = "not_implemented:";

/// Prefix older daemons and agent prompts used for the `fondation_*` tools. A call that still
/// uses it reaches the same tool.
const LEGACY_TOOL_PREFIX: &str = "t3_";

/// Catalog name of a tool: a legacy-prefixed name maps to its `fondation_*` name.
pub fn canonical_tool_name(name: &str) -> String {
    match name.strip_prefix(LEGACY_TOOL_PREFIX) {
        Some(rest) => format!("fondation_{rest}"),
        None => name.to_string(),
    }
}

#[derive(Clone)]
pub struct McpState {
    pub bridge: Arc<dyn McpRuntimeBridge>,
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

pub struct ToolSpec {
    pub toolkit: &'static str,
    pub name: &'static str,
    pub description: &'static str,
    pub eager: bool,
}

/// The 103 MCP tools across 16 toolkits. Each one has a handler in
/// `fondation-remote/src/mcp_bridge.rs` (checked by `catalog_tools_have_a_handler` there).
pub const TOOL_CATALOG: &[ToolSpec] = &[
    // 1. orchestrator (22)
    ToolSpec {
        toolkit: "orchestrator",
        name: "orchestrator_capabilities",
        description: "List environment capabilities, providers, and models.",
        eager: true,
    },
    ToolSpec {
        toolkit: "orchestrator",
        name: "delegate_task",
        description: "Delegate a task to a child thread/subagent on any provider.",
        eager: true,
    },
    ToolSpec {
        toolkit: "orchestrator",
        name: "task_status",
        description: "Check the run status and latest output of a delegated task.",
        eager: true,
    },
    ToolSpec {
        toolkit: "orchestrator",
        name: "task_cancel",
        description: "Cancel a running delegated child task.",
        eager: true,
    },
    ToolSpec {
        toolkit: "orchestrator",
        name: "create_threads",
        description: "Create one or more top-level threads.",
        eager: false,
    },
    ToolSpec {
        toolkit: "orchestrator",
        name: "fondation_thread_list",
        description: "List active threads in the environment.",
        eager: false,
    },
    ToolSpec {
        toolkit: "orchestrator",
        name: "fondation_thread_read",
        description: "Read bounded timeline page of a thread.",
        eager: false,
    },
    ToolSpec {
        toolkit: "orchestrator",
        name: "fondation_thread_send",
        description: "Send a message to a thread: it starts a turn, or waits after the running turn when the thread is busy.",
        eager: false,
    },
    ToolSpec {
        toolkit: "orchestrator",
        name: "fondation_thread_update",
        description: "Update thread title, pin, or group.",
        eager: false,
    },
    ToolSpec {
        toolkit: "orchestrator",
        name: "fondation_thread_interrupt",
        description: "Gracefully interrupt a running thread turn.",
        eager: false,
    },
    ToolSpec {
        toolkit: "orchestrator",
        name: "fondation_thread_force_stop",
        description: "Force-stop a thread run immediately.",
        eager: false,
    },
    ToolSpec {
        toolkit: "orchestrator",
        name: "fondation_thread_wait",
        description: "Read current completion status of a thread.",
        eager: false,
    },
    ToolSpec {
        toolkit: "orchestrator",
        name: "fondation_thread_handoff",
        description: "Hand off a thread to another linked environment.",
        eager: false,
    },
    ToolSpec {
        toolkit: "orchestrator",
        name: "fondation_background_wait",
        description: "Wait on background activity status.",
        eager: false,
    },
    ToolSpec {
        toolkit: "orchestrator",
        name: "fondation_environment_links",
        description: "List linked peer environments (Mac/VPS).",
        eager: false,
    },
    ToolSpec {
        toolkit: "orchestrator",
        name: "fondation_environment_link",
        description: "Link another machine (Mac/VPS) through its pairing link: pairing_link (fondation://pair?...#secret=...), optional name, endpoint (http(s) address of that machine) and access (read-only, approval-required, auto-accept-edits, auto, full-access). When that machine asks its user to approve, answers status pending with request_id and the verification_code it shows; call again with request_id (and wait_seconds, default 120, max 300) to wait for approval. Answers status linked once approved, an error when declined or expired.",
        eager: false,
    },
    ToolSpec {
        toolkit: "orchestrator",
        name: "fondation_environment_unlink",
        description: "Unlink a peer environment.",
        eager: false,
    },
    ToolSpec {
        toolkit: "orchestrator",
        name: "request_secret",
        description: "Get a secret you need (label, reason, url, item, fields, delivery secretRef|file, timeoutMs). Fondation looks in the user's password managers first and asks the user to approve the use; only a secret nobody saved is typed in a private card. Give url for a site's login, and item (title) when you know the saved item. Waits for the answer; returns a one-use secretRef, a file, or files, never the value. Other statuses say what to do in note: declined, timed_out, source_unavailable, use_manager, site_mismatch.",
        eager: false,
    },
    ToolSpec {
        toolkit: "orchestrator",
        name: "schedule_task",
        description: "Create a scheduled recurring task (an existing id is refused). It runs in the runtime mode of `sender_thread_id` (your thread), Supervised without one.",
        eager: false,
    },
    ToolSpec {
        toolkit: "orchestrator",
        name: "list_scheduled_tasks",
        description: "List all scheduled tasks.",
        eager: false,
    },
    ToolSpec {
        toolkit: "orchestrator",
        name: "delete_scheduled_task",
        description: "Delete a scheduled task.",
        eager: false,
    },
    ToolSpec {
        toolkit: "orchestrator",
        name: "fondation_workflow_stop",
        description: "Stop an active workflow run.",
        eager: false,
    },
    // 2. thread (9)
    ToolSpec {
        toolkit: "thread",
        name: "fondation_thread_organize",
        description: "Settle, unsettle, snooze, or pin a thread.",
        eager: false,
    },
    ToolSpec {
        toolkit: "thread",
        name: "fondation_thread_configure",
        description: "Configure provider, model, runtime mode, or plan mode.",
        eager: false,
    },
    ToolSpec {
        toolkit: "thread",
        name: "fondation_thread_search",
        description: "Full-text tantivy search across all threads.",
        eager: false,
    },
    ToolSpec {
        toolkit: "thread",
        name: "fondation_thread_group",
        description: "Assign a thread to a named group.",
        eager: false,
    },
    ToolSpec {
        toolkit: "thread",
        name: "fondation_thread_transfer",
        description: "Fork or transfer a thread to another workspace.",
        eager: false,
    },
    ToolSpec {
        toolkit: "thread",
        name: "fondation_pending_request",
        description: "Inspect or answer pending approval/input requests.",
        eager: false,
    },
    ToolSpec {
        toolkit: "thread",
        name: "fondation_queue",
        description: "Queue a follow-up turn on a busy thread.",
        eager: false,
    },
    ToolSpec {
        toolkit: "thread",
        name: "fondation_submit_output",
        description: "Submit structured output item to the thread.",
        eager: false,
    },
    ToolSpec {
        toolkit: "thread",
        name: "run_scheduled_task_now",
        description: "Trigger a scheduled task immediately.",
        eager: false,
    },
    // 3. project (8)
    ToolSpec {
        toolkit: "project",
        name: "fondation_project_list",
        description: "List registered projects.",
        eager: false,
    },
    ToolSpec {
        toolkit: "project",
        name: "fondation_project_read",
        description: "Read project metadata and git status.",
        eager: false,
    },
    ToolSpec {
        toolkit: "project",
        name: "fondation_project_create",
        description: "Register a local folder as a project.",
        eager: false,
    },
    ToolSpec {
        toolkit: "project",
        name: "fondation_project_update",
        description: "Update project defaults and setup scripts.",
        eager: false,
    },
    ToolSpec {
        toolkit: "project",
        name: "fondation_project_delete",
        description: "Remove a project from Fondation.",
        eager: false,
    },
    ToolSpec {
        toolkit: "project",
        name: "fondation_project_clone",
        description: "Clone a remote git repository into a project.",
        eager: false,
    },
    ToolSpec {
        toolkit: "project",
        name: "fondation_thread_launch",
        description: "Launch a new thread with an initial prompt. It runs in the runtime mode of `sender_thread_id` (your thread), Supervised without one.",
        eager: false,
    },
    ToolSpec {
        toolkit: "project",
        name: "fondation_thread_import",
        description: "Import an external agent session into a thread.",
        eager: false,
    },
    // 4. worktree (3)
    ToolSpec {
        toolkit: "worktree",
        name: "fondation_worktree_list",
        description: "List git worktrees for a project.",
        eager: false,
    },
    ToolSpec {
        toolkit: "worktree",
        name: "fondation_worktree_status",
        description: "Read git status and diff stats for a worktree.",
        eager: false,
    },
    ToolSpec {
        toolkit: "worktree",
        name: "fondation_worktree_handoff",
        description: "Create or hand off a git worktree for a thread.",
        eager: false,
    },
    // 5. pullRequests (18)
    ToolSpec {
        toolkit: "pullRequests",
        name: "pull_request_list",
        description: "List GitHub pull requests for a project.",
        eager: false,
    },
    ToolSpec {
        toolkit: "pullRequests",
        name: "pull_request_read",
        description: "Read PR details, checks, and comments.",
        eager: false,
    },
    ToolSpec {
        toolkit: "pullRequests",
        name: "pull_request_create",
        description: "Create a new GitHub pull request.",
        eager: false,
    },
    ToolSpec {
        toolkit: "pullRequests",
        name: "pull_request_update",
        description: "Update PR title, body, or draft state.",
        eager: false,
    },
    ToolSpec {
        toolkit: "pullRequests",
        name: "pull_request_merge",
        description: "Merge a pull request (squash/merge/rebase). Requires expected_head_sha (the headRefOid you read); refused if the pull request changed.",
        eager: false,
    },
    ToolSpec {
        toolkit: "pullRequests",
        name: "pull_request_review",
        description: "Submit an approval, comment, or change request on a PR.",
        eager: false,
    },
    ToolSpec {
        toolkit: "pullRequests",
        name: "pull_request_respond",
        description: "Reply to a PR comment.",
        eager: false,
    },
    ToolSpec {
        toolkit: "pullRequests",
        name: "link_pull_request",
        description: "Link a PR URL to a thread.",
        eager: false,
    },
    ToolSpec {
        toolkit: "pullRequests",
        name: "link_pull_requests",
        description: "Link multiple PR URLs to a thread.",
        eager: false,
    },
    ToolSpec {
        toolkit: "pullRequests",
        name: "unlink_pull_request",
        description: "Unlink a PR URL from a thread.",
        eager: false,
    },
    ToolSpec {
        toolkit: "pullRequests",
        name: "unlink_pull_requests",
        description: "Unlink multiple PR URLs from a thread.",
        eager: false,
    },
    ToolSpec {
        toolkit: "pullRequests",
        name: "list_thread_pull_requests",
        description: "List PRs linked to a thread.",
        eager: false,
    },
    ToolSpec {
        toolkit: "pullRequests",
        name: "watch_pull_request",
        description: "Watch a PR for CI and review updates.",
        eager: false,
    },
    ToolSpec {
        toolkit: "pullRequests",
        name: "unwatch_pull_request",
        description: "Stop watching a PR.",
        eager: false,
    },
    ToolSpec {
        toolkit: "pullRequests",
        name: "ci_logs",
        description: "Fetch failed GitHub Actions CI logs.",
        eager: false,
    },
    ToolSpec {
        toolkit: "pullRequests",
        name: "ci_rerun",
        description: "Re-run failed GitHub Actions workflows.",
        eager: false,
    },
    ToolSpec {
        toolkit: "pullRequests",
        name: "read_pull_request_guide",
        description: "Read review guide for a PR.",
        eager: false,
    },
    ToolSpec {
        toolkit: "pullRequests",
        name: "write_pull_request_guides",
        description: "Save review guide annotations for a PR.",
        eager: false,
    },
    // 6. issues (8)
    ToolSpec {
        toolkit: "issues",
        name: "list_issues",
        description: "List repository issues.",
        eager: false,
    },
    ToolSpec {
        toolkit: "issues",
        name: "read_issue",
        description: "Read issue details and comments.",
        eager: false,
    },
    ToolSpec {
        toolkit: "issues",
        name: "create_issue",
        description: "Create a new GitHub issue.",
        eager: false,
    },
    ToolSpec {
        toolkit: "issues",
        name: "comment_on_issue",
        description: "Post a comment on an issue.",
        eager: false,
    },
    ToolSpec {
        toolkit: "issues",
        name: "set_issue_state",
        description: "Open or close an issue.",
        eager: false,
    },
    ToolSpec {
        toolkit: "issues",
        name: "link_issue",
        description: "Link an issue URL to a thread.",
        eager: false,
    },
    ToolSpec {
        toolkit: "issues",
        name: "unlink_issue",
        description: "Unlink an issue URL from a thread.",
        eager: false,
    },
    ToolSpec {
        toolkit: "issues",
        name: "list_thread_issues",
        description: "List issues linked to a thread.",
        eager: false,
    },
    // 7-8. preview & previewControls (14)
    ToolSpec {
        toolkit: "preview",
        name: "preview_status",
        description: "Status of the server browser tabs of this thread: url, title, loading, dialog, control owner, visible.",
        eager: false,
    },
    ToolSpec {
        toolkit: "preview",
        name: "preview_open",
        description: "Open a URL in a headless browser tab the user can watch and take over from the Mac and iPhone.",
        eager: false,
    },
    ToolSpec {
        toolkit: "preview",
        name: "preview_navigate",
        description: "Navigate the preview tab (url or target, readiness load|domContentLoaded|none).",
        eager: false,
    },
    ToolSpec {
        toolkit: "preview",
        name: "preview_snapshot",
        description: "Accessibility tree with refs (e1, e2...), visible text, console, network and a PNG screenshot.",
        eager: false,
    },
    ToolSpec {
        toolkit: "preview",
        name: "preview_act",
        description: "Page action: click, type (text or secretRef), hover, select, drag, upload, press, scroll. Target by locator ref, text=..., selector, or x/y.",
        eager: false,
    },
    ToolSpec {
        toolkit: "preview",
        name: "preview_evaluate",
        description: "Evaluate a JavaScript expression in the preview tab.",
        eager: false,
    },
    ToolSpec {
        toolkit: "preview",
        name: "preview_dialog",
        description: "Accept or dismiss the open JavaScript dialog (promptText for prompt).",
        eager: false,
    },
    ToolSpec {
        toolkit: "preview",
        name: "preview_resize",
        description: "Resize the viewport: fill, freeform width/height, or a device preset.",
        eager: false,
    },
    ToolSpec {
        toolkit: "preview",
        name: "preview_set_appearance",
        description: "Set prefers-color-scheme: system, light or dark.",
        eager: false,
    },
    ToolSpec {
        toolkit: "preview",
        name: "preview_wait_for",
        description: "Wait for a selector, locator, text or urlIncludes (timeoutMs, default 15000).",
        eager: false,
    },
    ToolSpec {
        toolkit: "preview",
        name: "preview_recording_start",
        description: "Start recording the preview tab.",
        eager: false,
    },
    ToolSpec {
        toolkit: "preview",
        name: "preview_recording_stop",
        description: "Stop the recording and save it as a WebM file.",
        eager: false,
    },
    ToolSpec {
        toolkit: "previewControls",
        name: "fondation_preview_list",
        description: "List all managed browser preview tabs.",
        eager: false,
    },
    ToolSpec {
        toolkit: "previewControls",
        name: "fondation_preview_close",
        description: "Close a managed preview tab.",
        eager: false,
    },
    // 9. device (4)
    ToolSpec {
        toolkit: "device",
        name: "device_list",
        description: "List available iOS Simulators and Android Emulators.",
        eager: false,
    },
    ToolSpec {
        toolkit: "device",
        name: "device_open",
        description: "Boot/open an iOS Simulator for interactive inspection.",
        eager: false,
    },
    ToolSpec {
        toolkit: "device",
        name: "device_screenshot",
        description: "Capture a PNG screenshot of a booted iOS Simulator.",
        eager: false,
    },
    ToolSpec {
        toolkit: "device",
        name: "device_close",
        description: "Shutdown an iOS Simulator session.",
        eager: false,
    },
    // 10. environment (4)
    ToolSpec {
        toolkit: "environment",
        name: "fondation_environment_read",
        description: "Read host environment descriptor and diagnostics.",
        eager: false,
    },
    ToolSpec {
        toolkit: "environment",
        name: "fondation_environment_preferences_update",
        description: "Update server settings.",
        eager: false,
    },
    ToolSpec {
        toolkit: "environment",
        name: "fondation_mcp_servers_read",
        description: "Read configured external MCP servers.",
        eager: false,
    },
    ToolSpec {
        toolkit: "environment",
        name: "fondation_mcp_server_update",
        description: "Add, update, or remove an external MCP server.",
        eager: false,
    },
    // 11. attachment (4)
    ToolSpec {
        toolkit: "attachment",
        name: "fondation_attachment_prepare_upload",
        description: "Prepare content-addressed BLAKE3 upload endpoint.",
        eager: false,
    },
    ToolSpec {
        toolkit: "attachment",
        name: "fondation_attachment_discard",
        description: "Discard an unreferenced attachment.",
        eager: false,
    },
    ToolSpec {
        toolkit: "attachment",
        name: "fondation_thread_send_attachments",
        description: "Attach persisted assets to a thread message.",
        eager: false,
    },
    ToolSpec {
        toolkit: "attachment",
        name: "media_send",
        description: visual_tools::description(visual_tools::Tool::Media),
        eager: true,
    },
    // 12. html (3)
    ToolSpec {
        toolkit: "html",
        name: "html_preview",
        description: "Check an HTML page before html_render. Without html: the markup of the built-in blocks (charts, tables, diagrams, metrics, timelines, forms).",
        eager: false,
    },
    ToolSpec {
        toolkit: "html",
        name: "html_render",
        description: visual_tools::description(visual_tools::Tool::Render),
        eager: true,
    },
    ToolSpec {
        toolkit: "html",
        name: "html_read",
        description: visual_tools::description(visual_tools::Tool::Read),
        eager: false,
    },
    // 13-16. workflow (1), feedback (1), theme (2), toolSearch (2)
    ToolSpec {
        toolkit: "workflow",
        name: "fondation_workflow",
        description: "List or execute declarative multi-step workflows.",
        eager: false,
    },
    ToolSpec {
        toolkit: "feedback",
        name: "fondation_feedback",
        description: "Request structured feedback from the user.",
        eager: false,
    },
    ToolSpec {
        toolkit: "theme",
        name: "fondation_theme_read",
        description: "Read current theme and translucent sidebar preference.",
        eager: false,
    },
    ToolSpec {
        toolkit: "theme",
        name: "fondation_theme_set",
        description: "Update theme (dark/light/system) and sidebar translucency.",
        eager: false,
    },
    ToolSpec {
        toolkit: "toolSearch",
        name: "tool_search",
        description: "Search deferred MCP tools by name or description.",
        eager: true,
    },
    ToolSpec {
        toolkit: "toolSearch",
        name: "tool_call",
        description: "Invoke any deferred MCP tool by name and arguments.",
        eager: true,
    },
];

pub fn mcp_router(state: McpState) -> Router {
    Router::new()
        .route("/mcp", post(handle_mcp))
        .with_state(state)
}

/// One JSON-RPC request to the Fondation MCP server (the `/mcp` route, and the bots' own path).
pub async fn handle_mcp(
    State(st): State<McpState>,
    Json(req): Json<JsonRpcReq>,
) -> Json<JsonRpcResp> {
    let id = req.id.unwrap_or(Value::Null);
    let result = match req.method.as_str() {
        "initialize" => json!({
            "protocolVersion": "2025-03-26",
            "capabilities": { "tools": { "listChanged": false } },
            "serverInfo": {
                "name": "fondation-ultra-mcp",
                "version": env!("CARGO_PKG_VERSION"),
                "toolkits": 16,
                "totalTools": TOOL_CATALOG.len()
            }
        }),
        "tools/list" => {
            let tools: Vec<Value> = TOOL_CATALOG
                .iter()
                .filter(|t| t.eager)
                .map(|t| {
                    json!({
                        "name": t.name,
                        "description": t.description,
                        "inputSchema": visual_tools::input_schema(t.name).unwrap_or_else(
                            || json!({ "type": "object", "properties": {}, "additionalProperties": true })
                        )
                    })
                })
                .collect();
            json!({ "tools": tools })
        }
        "tools/call" => {
            let params = req.params.unwrap_or_default();
            let raw_name = params.get("name").and_then(Value::as_str).unwrap_or("");
            let raw_args = params.get("arguments").cloned().unwrap_or(json!({}));

            if raw_name == "tool_search" {
                let q = raw_args
                    .get("query")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_lowercase();
                let matched: Vec<Value> = TOOL_CATALOG
                    .iter()
                    .filter(|t| {
                        q.is_empty()
                            || t.name.to_lowercase().contains(&q)
                            || t.description.to_lowercase().contains(&q)
                            || t.toolkit.to_lowercase().contains(&q)
                    })
                    .map(|t| {
                        json!({
                            "name": t.name,
                            "toolkit": t.toolkit,
                            "description": t.description,
                            "inputSchema": visual_tools::input_schema(t.name)
                                .unwrap_or_else(|| json!({ "type": "object", "additionalProperties": true }))
                        })
                    })
                    .collect();
                json!({
                    "content": [{ "type": "text", "text": serde_json::to_string(&json!({ "tools": matched })).unwrap_or_default() }]
                })
            } else {
                let (effective_tool, effective_args) = if raw_name == "tool_call" {
                    let target = raw_args.get("name").and_then(Value::as_str).unwrap_or("");
                    let args = raw_args.get("arguments").cloned().unwrap_or(json!({}));
                    (target.to_string(), args)
                } else {
                    (raw_name.to_string(), raw_args)
                };

                let normalized = canonical_tool_name(&effective_tool);
                let known = TOOL_CATALOG
                    .iter()
                    .any(|t| t.name == effective_tool || t.name == normalized);
                if !known {
                    return Json(JsonRpcResp {
                        jsonrpc: "2.0",
                        id,
                        result: None,
                        error: Some(json!({
                            "code": -32601,
                            "message": format!("Unknown MCP tool: {effective_tool}")
                        })),
                    });
                }

                match st.bridge.call_tool(&normalized, effective_args).await {
                    Ok(val) => json!({
                        "content": [{ "type": "text", "text": serde_json::to_string(&val).unwrap_or_default() }]
                    }),
                    Err(e) => {
                        // A listed tool the daemon has no handler for is "method not found",
                        // never a success and never a generic failure the agent may retry.
                        let code = if e.starts_with(NOT_IMPLEMENTED) {
                            -32601
                        } else {
                            -32000
                        };
                        return Json(JsonRpcResp {
                            jsonrpc: "2.0",
                            id,
                            result: None,
                            error: Some(json!({ "code": code, "message": e })),
                        });
                    }
                }
            }
        }
        other => {
            return Json(JsonRpcResp {
                jsonrpc: "2.0",
                id,
                result: None,
                error: Some(
                    json!({ "code": -32601, "message": format!("Unknown method: {other}") }),
                ),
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn catalog_covers_all_103_tools_across_16_toolkits() {
        assert_eq!(TOOL_CATALOG.len(), 103);
        let mut toolkits: std::collections::HashSet<&str> = std::collections::HashSet::new();
        for t in TOOL_CATALOG {
            toolkits.insert(t.toolkit);
        }
        assert_eq!(toolkits.len(), 16);
    }

    /// Bridge that runs nothing, like the daemon's fallback arm.
    struct NothingRuns;

    #[async_trait]
    impl McpRuntimeBridge for NothingRuns {
        async fn call_tool(&self, tool: &str, _args: Value) -> Result<Value, String> {
            Err(format!(
                "{NOT_IMPLEMENTED} {tool} is not available on this daemon"
            ))
        }
    }

    /// Runs the handler to completion: it awaits nothing but the bridge, which is ready.
    fn call(name: &str) -> JsonRpcResp {
        let st = McpState {
            bridge: Arc::new(NothingRuns),
        };
        let req = JsonRpcReq {
            jsonrpc: "2.0".into(),
            id: Some(json!(1)),
            method: "tools/call".into(),
            params: Some(json!({ "name": name, "arguments": {} })),
        };
        let mut fut = std::pin::pin!(handle_mcp(State(st), Json(req)));
        let mut cx = std::task::Context::from_waker(std::task::Waker::noop());
        match fut.as_mut().poll(&mut cx) {
            std::task::Poll::Ready(Json(resp)) => resp,
            std::task::Poll::Pending => panic!("handler should not wait"),
        }
    }

    #[test]
    fn legacy_prefix_reaches_the_same_tool() {
        assert_eq!(canonical_tool_name("t3_theme_read"), "fondation_theme_read");
        assert_eq!(canonical_tool_name("delegate_task"), "delegate_task");
        let err = call("t3_theme_read").error.unwrap();
        let msg = err["message"].as_str().unwrap();
        assert!(
            msg.starts_with(NOT_IMPLEMENTED),
            "known tool, no handler: {msg}"
        );
        assert!(msg.contains("fondation_theme_read"));
    }

    #[test]
    fn unknown_tool_is_method_not_found() {
        let resp = call("no_such_tool");
        assert!(resp.result.is_none());
        assert_eq!(resp.error.unwrap()["code"], -32601);
    }

    #[test]
    fn listed_tool_without_handler_is_method_not_found_not_ok() {
        let resp = call("fondation_theme_read");
        assert!(resp.result.is_none(), "no fake success");
        let err = resp.error.unwrap();
        assert_eq!(err["code"], -32601);
        assert!(
            err["message"]
                .as_str()
                .unwrap()
                .starts_with(NOT_IMPLEMENTED)
        );
    }
}
