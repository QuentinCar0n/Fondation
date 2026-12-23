//! Thread, project and worktree MCP tools (`orchestrator`, `thread`, `project` and `worktree` toolkits) beyond the arms of `mcp_bridge.rs`.
//! Dispatched from `mcp_bridge.rs`; `handles` lists exactly the tools `call_tool` runs.
//!
//! Each tool calls the code the apps already use for the same job:
//! - `fondation_thread_handoff`: `thread_handoff::api_start` (move to a linked machine), `load` (status).
//! - `fondation_background_wait`: polls the threads' run state (as `task_status` reads it), bounded.
//! - `fondation_workflow`: the Labs definitions and runs routes (`/api/labs/workflows/...`) on this
//!   daemon's loopback port: list them, or start a run of one definition file.
//! - `fondation_workflow_stop`: the Labs run action route (`/api/labs/workflows/runs/{id}/stop`) on this
//!   daemon's loopback port, or `CancelRun` on a thread and the members of its workflow block.
//! - `fondation_pending_request`: `open_requests` of the orchestrator state; answers with
//!   `RespondApproval` / `RespondUserInput`, only for requests of the caller's descendants.
//! - `fondation_submit_output`: a timeline row in the thread plus the value kept under a KV key.
//! - `fondation_project_read` / `fondation_project_update`: the project row, `GitService::full_status`, the
//!   background clone state; `UpdateProject`.
//! - `fondation_project_clone`: `project_clone::api_clone_background`.
//! - `fondation_thread_import`: a new thread with the session's messages, replayed to the next turn
//!   (`timeline::mark_context_replay`), as `thread_handoff::receive` imports a moved thread.
//! - `fondation_worktree_handoff`: the daemon's `EnsureWorktree` effect, or `requests::api_work_locally`.

use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

use axum::Json;
use axum::extract::{Path as AxumPath, State};
use fondation_orchestrator::OrchestratorState;
use fondation_protocol::{
    ApprovalDecision, CommandEnvelope, DomainEvent, OrchestrationCommand, OutboxEffect, RunState,
    RuntimeMode, TurnItem, TurnItemKind, UserInputAnswer,
};
use serde_json::{Value, json};

use crate::{FondationRuntime, now_ms};

pub fn handles(tool: &str) -> bool {
    matches!(
        tool,
        "fondation_thread_handoff"
            | "fondation_background_wait"
            | "fondation_workflow"
            | "fondation_workflow_stop"
            | "fondation_pending_request"
            | "fondation_submit_output"
            | "fondation_project_read"
            | "fondation_project_update"
            | "fondation_project_clone"
            | "fondation_thread_import"
            | "fondation_worktree_handoff"
    )
}

pub async fn call_tool(
    rt: &Arc<FondationRuntime>,
    tool: &str,
    args: &Value,
) -> Result<Value, String> {
    match tool {
        "fondation_thread_handoff" => thread_handoff(rt, args).await,
        "fondation_background_wait" => background_wait(rt, args).await,
        "fondation_workflow" => workflow(rt, args).await,
        "fondation_workflow_stop" => workflow_stop(rt, args).await,
        "fondation_pending_request" => pending_request(rt, args),
        "fondation_submit_output" => submit_output(rt, args),
        "fondation_project_read" => project_read(rt, args).await,
        "fondation_project_update" => project_update(rt, args),
        "fondation_project_clone" => project_clone(rt, args).await,
        "fondation_thread_import" => thread_import(rt, args),
        "fondation_worktree_handoff" => worktree_handoff(rt, args).await,
        _ => Err(format!("not_implemented: {tool}")),
    }
}

// ── Argument helpers ──

/// First non-empty string among `keys` (aliases, as the arms of `mcp_bridge.rs` accept them).
fn str_arg<'a>(args: &'a Value, keys: &[&str]) -> Option<&'a str> {
    keys.iter()
        .filter_map(|k| args.get(*k).and_then(Value::as_str))
        .map(str::trim)
        .find(|s| !s.is_empty())
}

fn bool_arg(args: &Value, keys: &[&str]) -> Option<bool> {
    keys.iter()
        .find_map(|k| args.get(*k).and_then(Value::as_bool))
}

fn thread_arg(args: &Value) -> Option<&str> {
    str_arg(args, &["thread_id", "threadId", "childThreadId"])
}

/// The thread that calls the tool, used to scope what it may answer.
fn caller_arg(args: &Value) -> Option<&str> {
    str_arg(
        args,
        &["sender_thread_id", "senderThreadId", "parent_thread_id"],
    )
}

fn load_state(rt: &FondationRuntime) -> Result<Arc<OrchestratorState>, String> {
    rt.store
        .load_orchestrator_state()
        .map_err(|e| e.to_string())
}

fn api_err((status, msg): (axum::http::StatusCode, String)) -> String {
    if msg.is_empty() {
        format!("request failed ({status})")
    } else {
        msg
    }
}

/// A run that still works (the same set `thread_handoff` waits on), not counting a request that
/// waits for an answer.
fn is_working(state: &RunState) -> bool {
    matches!(
        state,
        RunState::Starting { .. }
            | RunState::Running { .. }
            | RunState::Compacting { .. }
            | RunState::AwaitingCheckpoint { .. }
    )
}

/// `kind` of the run state as clients read it (`running`, `idle`, `awaiting_input`, ...).
fn run_status(state: &RunState) -> String {
    serde_json::to_value(state)
        .ok()
        .and_then(|v| v.get("kind").and_then(Value::as_str).map(String::from))
        .unwrap_or_else(|| "unknown".into())
}

fn current_run_id(state: &RunState) -> Option<String> {
    serde_json::to_value(state)
        .ok()
        .and_then(|v| v.get("run_id").and_then(Value::as_str).map(String::from))
}

/// Every descendant of `root` (children, grandchildren, ...), without `root`.
fn descendants(state: &OrchestratorState, root: &str) -> HashSet<String> {
    let mut family: HashSet<String> = HashSet::from([root.to_string()]);
    for _ in 0..64 {
        let before = family.len();
        for t in state.threads.values() {
            if t.parent_thread_id
                .as_ref()
                .is_some_and(|p| family.contains(p))
            {
                family.insert(t.id.clone());
            }
        }
        if family.len() == before {
            break;
        }
    }
    family.remove(root);
    family
}

fn parse_runtime_mode(s: &str) -> Result<RuntimeMode, String> {
    match s {
        "supervised" => Ok(RuntimeMode::Supervised),
        "auto_accept_edits" => Ok(RuntimeMode::AutoAcceptEdits),
        "auto" => Ok(RuntimeMode::Auto),
        "full_access" => Ok(RuntimeMode::FullAccess),
        other => Err(format!(
            "unknown runtime mode {other} (supervised, auto_accept_edits, auto, full_access)"
        )),
    }
}

/// Project named by `project_id`, else the project of `thread_id`, else the default project.
fn resolve_project(
    rt: &FondationRuntime,
    state: &OrchestratorState,
    args: &Value,
) -> Result<fondation_protocol::Project, String> {
    if let Some(pid) = str_arg(args, &["project_id", "projectId"]) {
        return state
            .projects
            .get(pid)
            .cloned()
            .ok_or_else(|| format!("project not found: {pid}"));
    }
    if let Some(tid) = thread_arg(args) {
        let t = state
            .threads
            .get(tid)
            .ok_or_else(|| format!("thread not found: {tid}"))?;
        return state
            .projects
            .get(&t.project_id)
            .cloned()
            .ok_or_else(|| format!("project not found: {}", t.project_id));
    }
    if let Some(root) = str_arg(args, &["root_path"]) {
        return state
            .projects
            .values()
            .find(|p| p.root_path == root)
            .cloned()
            .ok_or_else(|| format!("no project at {root}"));
    }
    let shell = rt
        .store
        .get_shell_snapshot(rt.descriptor())
        .map_err(|e| e.to_string())?;
    fondation_orchestrator::default_project(&shell.projects, &|id: &str| rt.is_reserved_project(id))
        .cloned()
        .ok_or_else(|| "no project registered; pass project_id".to_string())
}

// ── fondation_thread_handoff ──

async fn thread_handoff(rt: &Arc<FondationRuntime>, args: &Value) -> Result<Value, String> {
    let tid = thread_arg(args)
        .ok_or_else(|| "missing thread_id".to_string())?
        .to_string();
    let action = str_arg(args, &["action"]).unwrap_or("start");
    if action == "status" {
        return Ok(json!({
            "handoff": crate::thread_handoff::load(rt, &tid),
            "arrival": crate::thread_handoff::load_arrival(rt, &tid),
        }));
    }
    if action != "start" {
        return Err(format!("unknown action {action} (start, status)"));
    }
    let Some(env) = str_arg(
        args,
        &["environment_id", "environmentId", "target_environment_id"],
    ) else {
        let peers = rt.store.list_peer_links().map_err(|e| e.to_string())?;
        let names: Vec<String> = peers
            .iter()
            .map(|p| format!("{} ({})", p.environment_id, p.name))
            .collect();
        return Err(if names.is_empty() {
            "missing environment_id: no environment is linked to this one".into()
        } else {
            format!(
                "missing environment_id; linked environments: {}",
                names.join(", ")
            )
        });
    };
    let body: crate::thread_handoff::StartBody = serde_json::from_value(json!({
        "environment_id": env,
        "project_id": str_arg(args, &["project_id", "projectId"]),
        "add_project": bool_arg(args, &["add_project", "addProject"]).unwrap_or(false),
    }))
    .map_err(|e| e.to_string())?;
    let Json(out) =
        crate::thread_handoff::api_start(State(Arc::clone(rt)), AxumPath(tid.clone()), Json(body))
            .await
            .map_err(api_err)?;
    // `departed` is done; `pending` departs when the running turn ends; `failed` carries why.
    let state = out
        .pointer("/handoff/state")
        .and_then(Value::as_str)
        .unwrap_or("unknown")
        .to_string();
    if state == "failed" {
        let why = out
            .pointer("/handoff/last_error")
            .and_then(Value::as_str)
            .unwrap_or("the move failed");
        return Err(format!("handoff_failed: {why}"));
    }
    Ok(json!({ "thread_id": tid, "state": state, "handoff": out.get("handoff") }))
}

// ── fondation_background_wait ──

const WAIT_DEFAULT_MS: u64 = 30_000;
const WAIT_MAX_MS: u64 = 45_000;
const WAIT_POLL_MS: u64 = 250;

fn wait_timeout(args: &Value) -> Duration {
    let ms = ["timeout_ms", "timeoutMs"]
        .iter()
        .find_map(|k| args.get(*k).and_then(Value::as_u64))
        .unwrap_or(WAIT_DEFAULT_MS)
        .min(WAIT_MAX_MS);
    Duration::from_millis(ms)
}

/// Threads to wait on: the ones named, else the descendants (delegated tasks) of the caller.
fn wait_targets(state: &OrchestratorState, args: &Value) -> Result<Vec<String>, String> {
    let mut ids: Vec<String> = args
        .get("thread_ids")
        .or_else(|| args.get("threadIds"))
        .and_then(Value::as_array)
        .map(|a| {
            a.iter()
                .filter_map(Value::as_str)
                .map(String::from)
                .collect()
        })
        .unwrap_or_default();
    if let Some(t) = thread_arg(args) {
        ids.push(t.to_string());
    }
    if ids.is_empty() {
        let parent = caller_arg(args).ok_or_else(|| {
            "missing thread_id (or sender_thread_id to wait on its delegated tasks)".to_string()
        })?;
        if !state.threads.contains_key(parent) {
            return Err(format!("thread not found: {parent}"));
        }
        let mut kids: Vec<String> = descendants(state, parent).into_iter().collect();
        kids.sort();
        if kids.is_empty() {
            return Err(format!("thread {parent} has no delegated tasks"));
        }
        ids = kids;
    }
    ids.dedup();
    if let Some(missing) = ids.iter().find(|t| !state.threads.contains_key(*t)) {
        return Err(format!("thread not found: {missing}"));
    }
    Ok(ids)
}

/// Overall status of a wait: `running` while one thread still works (or, with `any`, while none
/// has stopped), `needs_input` when one waits for an answer, else `settled`.
fn wait_status(states: &[&RunState], any: bool) -> &'static str {
    let working = states.iter().filter(|s| is_working(s)).count();
    let input = states
        .iter()
        .any(|s| matches!(s, RunState::AwaitingInput { .. }));
    let done = if any {
        working < states.len()
    } else {
        working == 0
    };
    match (done, input) {
        (false, _) => "running",
        (true, true) => "needs_input",
        (true, false) => "settled",
    }
}

/// The newest assistant text of `tid`, and whether its row is still being written (a Claude
/// reply shows while it is written: a wait that times out may read it half done).
fn last_assistant_text(rt: &FondationRuntime, tid: &str) -> Option<(String, bool)> {
    let page = rt.store.get_thread_page(tid, None, 20).ok()?;
    page.items.iter().rev().find_map(|i| match &i.kind {
        TurnItemKind::AssistantMessage { text, streaming } if !text.trim().is_empty() => {
            Some((text.clone(), *streaming))
        }
        _ => None,
    })
}

async fn background_wait(rt: &Arc<FondationRuntime>, args: &Value) -> Result<Value, String> {
    let timeout = wait_timeout(args);
    let any = str_arg(args, &["wait_for", "mode"]) == Some("any");
    let started = Instant::now();
    let ids = wait_targets(&*load_state(rt)?, args)?;
    let (state, status) = loop {
        let state = load_state(rt)?;
        let runs: Vec<&RunState> = ids
            .iter()
            .filter_map(|t| state.threads.get(t).map(|x| &x.run_state))
            .collect();
        let status = wait_status(&runs, any);
        if status != "running" || started.elapsed() >= timeout {
            break (state, status);
        }
        tokio::time::sleep(Duration::from_millis(WAIT_POLL_MS)).await;
    };
    let threads: Vec<Value> = ids
        .iter()
        .filter_map(|t| state.threads.get(t))
        .map(|t| {
            let last = last_assistant_text(rt, &t.id);
            let mut v = json!({
                "thread_id": t.id,
                "title": t.title,
                "status": run_status(&t.run_state),
                "working": is_working(&t.run_state),
                "pending_request_kind": t.pending_request_kind,
                "queued_turns": t.queued_turns,
                "last_assistant_message": last.as_ref().map(|(text, _)| text),
                "output": rt.store.get_kv(&output_key(&t.id)).ok().flatten(),
            });
            // Only for a reply still being written; nothing else changes for the callers.
            if last.is_some_and(|(_, streaming)| streaming) {
                v["last_assistant_streaming"] = json!(true);
            }
            v
        })
        .collect();
    Ok(json!({
        "status": status,
        "timed_out": status == "running",
        "waited_ms": started.elapsed().as_millis() as u64,
        "threads": threads,
    }))
}

// ── fondation_workflow_stop ──

fn workflow_action(args: &Value) -> Result<&'static str, String> {
    match str_arg(args, &["action"]).unwrap_or("stop") {
        "stop" => Ok("stop"),
        "cancel" => Ok("cancel"),
        other => Err(format!("unknown action {other} (stop, cancel)")),
    }
}

async fn workflow_stop(rt: &Arc<FondationRuntime>, args: &Value) -> Result<Value, String> {
    let action = workflow_action(args)?;
    if let Some(run_id) = str_arg(args, &["run_id", "runId", "workflow_run_id"]) {
        return stop_labs_run(rt, run_id, action).await;
    }
    let tid = thread_arg(args)
        .ok_or_else(|| "missing run_id (Labs workflow run) or thread_id".to_string())?;
    stop_thread_workflow(rt, tid)
}

/// Labs runs live in the router state of `workflows_labs.rs`: the stop goes through its route on
/// this daemon's loopback port, with the API token (`local_guard.rs`).
async fn stop_labs_run(rt: &FondationRuntime, run_id: &str, action: &str) -> Result<Value, String> {
    if run_id.contains('/') || run_id.contains("..") {
        return Err(format!("invalid run_id: {run_id}"));
    }
    let run = labs_request(
        rt,
        reqwest::Method::POST,
        &format!("runs/{run_id}/{action}"),
        Some(json!({})),
    )
    .await
    .map_err(|e| format!("workflow_stop_failed: {e}"))?;
    Ok(json!({
        "run_id": run_id,
        "action": action,
        "status": run.get("status"),
        "run": run,
    }))
}

/// One request to the Labs workflow routes (`/api/labs/workflows/{path}`) on the loopback port.
async fn labs_request(
    rt: &FondationRuntime,
    method: reqwest::Method,
    path: &str,
    body: Option<Value>,
) -> Result<Value, String> {
    let port = rt.http_port;
    if port == 0 {
        return Err("workflows_unavailable: this daemon has no HTTP port".into());
    }
    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(10))
        .no_proxy()
        .build()
        .map_err(|e| e.to_string())?;
    let mut req = client.request(
        method,
        format!("http://127.0.0.1:{port}/api/labs/workflows/{path}"),
    );
    // Local writes and admin reads need the API token (SEC1).
    if let Ok(token) = crate::local_guard::ensure_token(rt.store.data_dir()) {
        req = req.bearer_auth(token);
    }
    if let Some(body) = body {
        req = req.json(&body);
    }
    let resp = req.send().await.map_err(|e| e.to_string())?;
    let status = resp.status();
    let text = resp.text().await.unwrap_or_default();
    if !status.is_success() {
        return Err(format!("({status}): {}", text.trim().trim_matches('"')));
    }
    Ok(serde_json::from_str(&text).unwrap_or(Value::Null))
}

/// `fondation_workflow`: `action` list (default) gives the definition files and the runs; run (or
/// start, execute) starts the definition `file`.
async fn workflow(rt: &Arc<FondationRuntime>, args: &Value) -> Result<Value, String> {
    match str_arg(args, &["action", "op"]).unwrap_or("list") {
        "list" => {
            let defs = labs_request(rt, reqwest::Method::GET, "definitions", None)
                .await
                .map_err(|e| format!("workflow_list_failed: {e}"))?;
            let runs = labs_request(rt, reqwest::Method::GET, "runs", None)
                .await
                .map_err(|e| format!("workflow_list_failed: {e}"))?;
            Ok(json!({
                "dir": defs.get("dir"),
                "definitions": defs.get("files").cloned().unwrap_or_else(|| json!([])),
                "runs": runs,
            }))
        }
        "run" | "start" | "execute" => {
            let file = workflow_file(args)?;
            let mut body = json!({ "file": file });
            if let Some(subject) = args.get("subject").filter(|v| v.is_object()) {
                body["subject"] = subject.clone();
            }
            let run = labs_request(rt, reqwest::Method::POST, "runs", Some(body))
                .await
                .map_err(|e| format!("workflow_start_failed: {e}"))?;
            Ok(json!({
                "started": true,
                "run_id": run.get("id"),
                "file": file,
                "run": run,
            }))
        }
        other => Err(format!("unknown action {other} (list, run)")),
    }
}

/// The definition file a `fondation_workflow` run names; `workflows_labs::safe_file` checks it and adds
/// `.json` when missing.
fn workflow_file(args: &Value) -> Result<String, String> {
    let name = str_arg(args, &["file", "workflow", "name", "id"])
        .ok_or_else(|| "missing file (a workflow definition from action list)".to_string())?;
    crate::workflows_labs::safe_file(name).map_err(|_| format!("invalid workflow file: {name}"))
}

/// Child threads of the latest workflow block of a thread that still run.
fn workflow_members(items: &[TurnItem]) -> Option<Vec<String>> {
    items.iter().rev().find_map(|i| match &i.kind {
        TurnItemKind::WorkflowOpening { workflow } => Some(
            workflow
                .phases
                .iter()
                .flat_map(|p| p.members.iter())
                .chain(workflow.unphased_members.iter())
                .filter(|m| !m.is_settled())
                .filter_map(|m| m.child_thread_id.clone())
                .collect(),
        ),
        _ => None,
    })
}

fn stop_thread_workflow(rt: &Arc<FondationRuntime>, tid: &str) -> Result<Value, String> {
    let state = load_state(rt)?;
    let thread = state
        .threads
        .get(tid)
        .ok_or_else(|| format!("thread not found: {tid}"))?;
    let page = rt
        .store
        .get_thread_page(tid, None, 200)
        .map_err(|e| e.to_string())?;
    let members = workflow_members(&page.items);
    let mut targets: Vec<String> = members.clone().unwrap_or_default();
    if is_working(&thread.run_state) || matches!(thread.run_state, RunState::AwaitingInput { .. }) {
        targets.push(tid.to_string());
    }
    targets.retain(|t| {
        state.threads.get(t).is_some_and(|x| {
            is_working(&x.run_state) || matches!(x.run_state, RunState::AwaitingInput { .. })
        })
    });
    if targets.is_empty() {
        return Err(match members {
            None => format!("no active workflow in thread {tid}"),
            Some(_) => format!("the workflow of thread {tid} is not running"),
        });
    }
    let now = now_ms();
    let mut cancelled = vec![];
    let mut failed = vec![];
    for t in targets {
        match rt.dispatch(CommandEnvelope {
            idempotency_key: format!("wf_stop_{t}_{now}"),
            command: OrchestrationCommand::CancelRun {
                thread_id: t.clone(),
                reason: "mcp_workflow_stop".into(),
            },
        }) {
            Ok(_) => cancelled.push(t),
            Err(e) => failed.push(json!({ "thread_id": t, "error": e })),
        }
    }
    if cancelled.is_empty() {
        return Err(format!("workflow_stop_failed: {}", json!(failed)));
    }
    Ok(json!({ "thread_id": tid, "cancelled_threads": cancelled, "failed": failed }))
}

// ── fondation_pending_request ──

fn request_type(kind: &TurnItemKind) -> &'static str {
    match kind {
        TurnItemKind::ApprovalRequest { .. } => "approval",
        TurnItemKind::UserInputRequest { .. } => "user_input",
        TurnItemKind::SecretRequest { .. } => "secret",
        TurnItemKind::LinkRequest { .. } => "link",
        TurnItemKind::HandoffRequest { .. } => "handoff",
        TurnItemKind::FeedbackRequest { .. } => "feedback",
        TurnItemKind::BrowserIntervention { .. } => "browser_intervention",
        _ => "other",
    }
}

/// `ProviderApprovalDecision` names and the protocol's own.
fn parse_decision(s: &str, feedback: Option<&str>) -> Result<ApprovalDecision, String> {
    match s {
        "accept" | "approve" | "approve_once" | "allow" => Ok(ApprovalDecision::ApproveOnce),
        "acceptForSession" | "approve_session" | "accept_for_session" => {
            Ok(ApprovalDecision::ApproveSession)
        }
        "decline" | "deny" | "reject" => Ok(ApprovalDecision::Deny {
            feedback: feedback.map(String::from),
        }),
        other => Err(format!(
            "unknown decision {other} (accept, acceptForSession, decline)"
        )),
    }
}

/// Answers keyed by question id: a text, or a list of checked options.
fn parse_answers(
    v: Option<&Value>,
) -> Result<std::collections::BTreeMap<String, UserInputAnswer>, String> {
    match v {
        None | Some(Value::Null) => Ok(Default::default()),
        Some(v) => serde_json::from_value(v.clone())
            .map_err(|_| "answers must map question ids to a text or a list of options".into()),
    }
}

fn pending_request(rt: &Arc<FondationRuntime>, args: &Value) -> Result<Value, String> {
    let state = load_state(rt)?;
    let request_id = str_arg(args, &["request_id", "requestId"]);
    let answering = request_id.is_some()
        && (args.get("decision").is_some()
            || args.get("answer").is_some()
            || args.get("answers").is_some());
    if !answering {
        // Inspect: the thread's own requests and those of its descendants (all when unscoped).
        let scope = thread_arg(args).or(caller_arg(args));
        let family: Option<HashSet<String>> = scope.map(|t| {
            let mut f = descendants(&state, t);
            f.insert(t.to_string());
            f
        });
        let mut list: Vec<&TurnItem> = state
            .open_requests
            .values()
            .filter(|i| family.as_ref().is_none_or(|f| f.contains(&i.thread_id)))
            .filter(|i| request_id.is_none_or(|r| i.id == r || item_request_id(i) == Some(r)))
            .collect();
        list.sort_by_key(|i| (i.created_at_ms, i.id.clone()));
        let out: Vec<Value> = list
            .into_iter()
            .map(|i| {
                json!({
                    "request_id": item_request_id(i),
                    "thread_id": i.thread_id,
                    "thread_title": state.threads.get(&i.thread_id).map(|t| t.title.clone()),
                    "type": request_type(&i.kind),
                    "item": i,
                })
            })
            .collect();
        return Ok(json!({ "requests": out }));
    }
    let request_id = request_id.unwrap_or_default();
    let item = state
        .open_requests
        .get(request_id)
        .or_else(|| {
            state
                .open_requests
                .values()
                .find(|i| item_request_id(i) == Some(request_id))
        })
        .ok_or_else(|| format!("no open request {request_id}"))?;
    let req_id = item_request_id(item).unwrap_or(request_id).to_string();
    // An agent answers for its delegated threads only; its own
    // requests are the user's to answer.
    let caller = caller_arg(args).ok_or_else(|| {
        "answering needs sender_thread_id: the thread whose delegated task asked".to_string()
    })?;
    if !descendants(&state, caller).contains(&item.thread_id) {
        return Err(format!(
            "request {req_id} belongs to thread {}, which is not a delegated task of {caller}; the user answers it",
            item.thread_id
        ));
    }
    let command = match &item.kind {
        TurnItemKind::ApprovalRequest { .. } => {
            let d = str_arg(args, &["decision"]).ok_or_else(|| {
                "missing decision (accept, acceptForSession, decline)".to_string()
            })?;
            OrchestrationCommand::RespondApproval {
                thread_id: item.thread_id.clone(),
                request_id: req_id.clone(),
                decision: parse_decision(d, str_arg(args, &["feedback", "reason"]))?,
            }
        }
        TurnItemKind::UserInputRequest { .. } => {
            let answers = parse_answers(args.get("answers"))?;
            let answer = str_arg(args, &["answer", "text"])
                .unwrap_or_default()
                .to_string();
            if answer.is_empty() && answers.is_empty() {
                return Err("missing answer (or answers by question id)".into());
            }
            OrchestrationCommand::RespondUserInput {
                thread_id: item.thread_id.clone(),
                request_id: req_id.clone(),
                answer,
                attachments: vec![],
                answers,
            }
        }
        other => {
            return Err(format!(
                "a {} request cannot be answered by an agent",
                request_type(other)
            ));
        }
    };
    let receipt = rt.dispatch(CommandEnvelope {
        idempotency_key: format!("mcp_req_{req_id}"),
        command,
    })?;
    Ok(
        json!({ "answered": true, "request_id": req_id, "thread_id": item.thread_id, "receipt": receipt }),
    )
}

fn item_request_id(item: &TurnItem) -> Option<&str> {
    match &item.kind {
        TurnItemKind::ApprovalRequest { request_id, .. }
        | TurnItemKind::UserInputRequest { request_id, .. }
        | TurnItemKind::SecretRequest { request_id, .. }
        | TurnItemKind::LinkRequest { request_id, .. }
        | TurnItemKind::HandoffRequest { request_id, .. }
        | TurnItemKind::FeedbackRequest { request_id, .. }
        | TurnItemKind::BrowserIntervention { request_id, .. } => Some(request_id),
        _ => None,
    }
}

// ── fondation_submit_output ──

/// KV key of the last output a thread submitted (read back by `fondation_background_wait`).
pub fn output_key(thread_id: &str) -> String {
    format!("mcp.submitted_output:{thread_id}")
}

/// Text shown in the timeline row: a string as is, anything else as pretty JSON.
fn output_summary(output: &Value) -> String {
    match output {
        Value::String(s) => s.clone(),
        v => serde_json::to_string_pretty(v).unwrap_or_default(),
    }
}

fn submit_output(rt: &Arc<FondationRuntime>, args: &Value) -> Result<Value, String> {
    let tid = str_arg(args, &["thread_id", "threadId", "sender_thread_id"])
        .ok_or_else(|| "missing thread_id".to_string())?
        .to_string();
    let output = ["output", "data", "result", "text"]
        .iter()
        .find_map(|k| args.get(*k).filter(|v| !v.is_null()))
        .cloned()
        .ok_or_else(|| "missing output".to_string())?;
    let name = str_arg(args, &["title", "name"])
        .unwrap_or("Output")
        .to_string();
    let now = now_ms();
    let item_id = format!("itm_{}", uuid::Uuid::now_v7().simple());
    let summary = output_summary(&output);
    rt.commit_projection(
        &format!("mcp_output_{item_id}"),
        &tid,
        |state| {
            let thread = state
                .threads
                .get(&tid)
                .ok_or_else(|| format!("thread not found: {tid}"))?;
            let last = rt
                .store
                .get_thread_page(&tid, None, 1)
                .ok()
                .and_then(|p| p.items.last().map(|i| i.ordinal))
                .unwrap_or(0);
            let ordinal = state
                .next_ordinal
                .get(&tid)
                .copied()
                .unwrap_or(1)
                .max(last + 1);
            Ok(vec![DomainEvent::TurnItemUpserted(TurnItem {
                id: item_id.clone(),
                thread_id: tid.clone(),
                run_id: current_run_id(&thread.run_state).unwrap_or_else(|| "submit_output".into()),
                ordinal,
                created_at_ms: now,
                updated_at_ms: now,
                kind: TurnItemKind::DynamicTool {
                    name: name.clone(),
                    summary,
                    status: "completed".into(),
                    server: Some("fondation".into()),
                    app_html: None,
                },
            })])
        },
        |e| e,
    )?;
    rt.store
        .put_kv(
            &output_key(&tid),
            &json!({ "item_id": item_id, "name": name, "output": output, "submitted_at_ms": now }),
            now,
        )
        .map_err(|e| e.to_string())?;
    Ok(json!({ "submitted": true, "thread_id": tid, "item_id": item_id }))
}

// ── fondation_project_read / fondation_project_update ──

async fn project_read(rt: &Arc<FondationRuntime>, args: &Value) -> Result<Value, String> {
    let state = load_state(rt)?;
    let project = resolve_project(rt, &state, args)?;
    let root = PathBuf::from(&project.root_path);
    let git = Arc::clone(&rt.git);
    let exists = root.is_dir();
    let status = if exists {
        let r = root.clone();
        tokio::task::spawn_blocking(move || git.full_status(&r, None))
            .await
            .ok()
            .and_then(|s| serde_json::to_value(s).ok())
    } else {
        None
    };
    let threads = state
        .threads
        .values()
        .filter(|t| t.project_id == project.id && t.archived_at_ms.is_none())
        .count();
    Ok(json!({
        "project": project,
        "folder_exists": exists,
        "git_status": status,
        "clone": crate::project_clone::clone_status(&project.id),
        "thread_count": threads,
    }))
}

/// `UpdateProject` from the tool's arguments; `None` when nothing would change.
fn project_update_command(
    project_id: &str,
    args: &Value,
) -> Result<Option<OrchestrationCommand>, String> {
    let mode = str_arg(args, &["default_runtime_mode", "runtime_mode"])
        .map(parse_runtime_mode)
        .transpose()?;
    let cmd = OrchestrationCommand::UpdateProject {
        project_id: project_id.to_string(),
        name: str_arg(args, &["name"]).map(String::from),
        default_branch: str_arg(args, &["default_branch", "base_branch"]).map(String::from),
        default_provider_instance_id: str_arg(
            args,
            &["default_provider_instance_id", "provider_instance_id"],
        )
        .map(String::from),
        default_runtime_mode: mode,
        // An empty script clears it, so it is read as is (not through `str_arg`).
        setup_script: args
            .get("setup_script")
            .or_else(|| args.get("setupScript"))
            .and_then(Value::as_str)
            .map(String::from),
        auto_pull: bool_arg(args, &["auto_pull", "autoPull"]),
        root_path: None,
    };
    let OrchestrationCommand::UpdateProject {
        name,
        default_branch,
        default_provider_instance_id,
        default_runtime_mode,
        setup_script,
        auto_pull,
        ..
    } = &cmd
    else {
        unreachable!()
    };
    let empty = name.is_none()
        && default_branch.is_none()
        && default_provider_instance_id.is_none()
        && default_runtime_mode.is_none()
        && setup_script.is_none()
        && auto_pull.is_none();
    Ok((!empty).then_some(cmd))
}

fn project_update(rt: &Arc<FondationRuntime>, args: &Value) -> Result<Value, String> {
    let state = load_state(rt)?;
    let project = resolve_project(rt, &state, args)?;
    let cmd = project_update_command(&project.id, args)?.ok_or_else(|| {
        "nothing to update (name, default_branch, default_provider_instance_id, default_runtime_mode, setup_script, auto_pull)"
            .to_string()
    })?;
    if let OrchestrationCommand::UpdateProject {
        default_runtime_mode: Some(mode),
        ..
    } = &cmd
    {
        // H3: an agent cannot give new threads more access than it has itself.
        let bot = crate::bots_glue::calling_bot();
        let ceiling = crate::mcp_bridge::caller_runtime_mode(rt, bot.as_deref(), args);
        if *mode > ceiling {
            return Err(format!(
                "default_runtime_mode {mode:?} is above the caller's mode {ceiling:?}; pass sender_thread_id, or ask the user to change it in project settings"
            ));
        }
    }
    let receipt = rt.dispatch(CommandEnvelope {
        idempotency_key: format!("mcp_upd_prj_{}_{}", project.id, now_ms()),
        command: cmd,
    })?;
    let updated = load_state(rt)?.projects.get(&project.id).cloned();
    Ok(json!({ "project": updated, "receipt": receipt }))
}

// ── fondation_project_clone ──

/// The folders a path from an agent may be on a share in: the projects, the worktrees, the home.
fn known_and_home(rt: &FondationRuntime) -> Vec<PathBuf> {
    let mut known = rt.known_folders();
    known.extend(fondation_platform::paths::home_dir());
    known
}

/// Windows: what git opens itself for `url`, a folder or `file://host/share` (which git reads as
/// `//host/share`). `None` for a remote reached through its own protocol.
fn local_source(url: &str) -> Option<PathBuf> {
    let url = url.trim();
    let path = match url.get(..7) {
        Some(s) if s.eq_ignore_ascii_case("file://") => {
            let rest = &url[7..];
            // `file:///C:/x` is a drive path, `file://host/x` a share.
            let drive = rest.trim_start_matches(['/', '\\']);
            if drive.as_bytes().get(1) == Some(&b':') {
                drive.to_string()
            } else {
                format!("//{drive}")
            }
        }
        _ => url.to_string(),
    };
    let path = PathBuf::from(path);
    (path.is_absolute() || path.has_root()).then_some(path)
}

async fn project_clone(rt: &Arc<FondationRuntime>, args: &Value) -> Result<Value, String> {
    let url = str_arg(args, &["url", "repository_url", "remote_url", "repo"])
        .ok_or_else(|| "missing url".to_string())?;
    let name = match str_arg(args, &["name", "folder_name"]) {
        Some(n) => n.to_string(),
        None => fondation_git::sources::repo_name_from_url(url)
            .ok_or_else(|| format!("cannot name a folder for {url}"))?,
    };
    // Same default place as a cloned handoff project (`thread_handoff::clone_project`).
    let parent = match str_arg(args, &["parent", "directory", "destination", "parent_dir"]) {
        Some(p) => PathBuf::from(p),
        None => std::env::var_os("HOME")
            .map(|h| PathBuf::from(h).join("Fondation"))
            .ok_or_else(|| "missing parent folder".to_string())?,
    };
    if !parent.is_absolute() {
        return Err(format!(
            "parent must be an absolute folder: {}",
            parent.display()
        ));
    }
    // An agent chose both: neither may lead git to a share outside the projects. The user adds
    // such a project himself, from the app.
    let known = known_and_home(rt);
    fondation_platform::drive_path::check(&parent, &known)
        .map_err(|e| format!("parent {}: {e}", parent.display()))?;
    if cfg!(windows)
        && let Some(source) = local_source(url)
    {
        fondation_platform::drive_path::check(&source, &known)
            .map_err(|e| format!("url {url}: {e}"))?;
    }
    let req: crate::project_clone::BackgroundCloneReq = serde_json::from_value(json!({
        "url": url,
        "parent": parent.to_string_lossy(),
        "name": name,
    }))
    .map_err(|e| e.to_string())?;
    let Json(added) = crate::project_clone::api_clone_background(State(Arc::clone(rt)), Json(req))
        .await
        .map_err(api_err)?;
    Ok(json!({
        "project": added,
        "clone": crate::project_clone::clone_status(&added.project_id),
        "next": "the clone runs in the background; fondation_project_read shows clone.phase",
    }))
}

// ── fondation_thread_import ──

const IMPORT_MAX_MESSAGES: usize = 2000;

/// Text of a message `content`: a string, or the `text` blocks of a block list (Claude
/// `text`, Codex `input_text` / `output_text`). Tool calls and results are left out.
fn content_text(content: &Value) -> Option<String> {
    let text = match content {
        Value::String(s) => s.clone(),
        Value::Array(blocks) => blocks
            .iter()
            .filter(|b| {
                matches!(
                    b.get("type").and_then(Value::as_str),
                    Some("text" | "input_text" | "output_text") | None
                )
            })
            .filter_map(|b| b.get("text").and_then(Value::as_str))
            .collect::<Vec<_>>()
            .join("\n"),
        _ => return None,
    };
    let text = text.trim().to_string();
    (!text.is_empty()).then_some(text)
}

/// One message of a session line: a Claude Code transcript line (`type` user / assistant with a
/// `message`), a Codex rollout line (`response_item` with a `message` payload), or a plain
/// `{ role, content | text }`.
fn session_message(line: &Value) -> Option<(String, String)> {
    if line.get("isMeta").and_then(Value::as_bool) == Some(true)
        || line.get("isSidechain").and_then(Value::as_bool) == Some(true)
    {
        return None;
    }
    let msg = if let Some(m) = line.get("message").filter(|m| m.is_object()) {
        m
    } else if line.get("type").and_then(Value::as_str) == Some("response_item") {
        line.get("payload")
            .filter(|p| p.get("type").and_then(Value::as_str) == Some("message"))?
    } else {
        line
    };
    let role = msg.get("role").and_then(Value::as_str)?;
    if role != "user" && role != "assistant" {
        return None;
    }
    let text = msg
        .get("content")
        .and_then(content_text)
        .or_else(|| msg.get("text").and_then(content_text))?;
    // Codex injects its environment and instructions as user messages.
    if text.starts_with("<environment_context>") || text.starts_with("<user_instructions>") {
        return None;
    }
    Some((role.to_string(), text))
}

/// Messages of a session file: JSON Lines, or one JSON array / `{ messages: [...] }`.
fn parse_session(content: &str) -> Vec<(String, String)> {
    let whole: Option<Value> = serde_json::from_str(content).ok();
    let lines: Vec<Value> = match whole {
        Some(Value::Array(a)) => a,
        Some(Value::Object(o)) if o.get("messages").is_some_and(Value::is_array) => {
            o["messages"].as_array().cloned().unwrap_or_default()
        }
        Some(v @ Value::Object(_)) => vec![v],
        _ => content
            .lines()
            .filter_map(|l| serde_json::from_str(l.trim()).ok())
            .collect(),
    };
    lines.iter().filter_map(session_message).collect()
}

/// Session file of a session id: Claude Code `~/.claude/projects/*/<id>.jsonl`, or a Codex
/// rollout `~/.codex/sessions/**/rollout-*<id>.jsonl`.
fn find_session_file(home: &Path, session_id: &str) -> Option<PathBuf> {
    if session_id.is_empty() || session_id.contains('/') || session_id.contains("..") {
        return None;
    }
    let claude = home.join(".claude/projects");
    if let Ok(dirs) = std::fs::read_dir(&claude) {
        for d in dirs.flatten() {
            let f = d.path().join(format!("{session_id}.jsonl"));
            if f.is_file() {
                return Some(f);
            }
        }
    }
    fn walk(dir: &Path, id: &str, depth: u8) -> Option<PathBuf> {
        for e in std::fs::read_dir(dir).ok()?.flatten() {
            let p = e.path();
            if p.is_dir() && depth > 0 {
                if let Some(f) = walk(&p, id, depth - 1) {
                    return Some(f);
                }
            } else if p
                .file_name()
                .map(|n| n.to_string_lossy())
                .is_some_and(|n| n.starts_with("rollout-") && n.ends_with(&format!("{id}.jsonl")))
            {
                return Some(p);
            }
        }
        None
    }
    walk(&home.join(".codex/sessions"), session_id, 4)
}

/// Messages to import: `messages`, else the file at `path`, else the session `session_id`.
fn import_messages(
    args: &Value,
    home: &Path,
    known: &[PathBuf],
) -> Result<(Vec<(String, String)>, String), String> {
    if let Some(list) = args.get("messages").and_then(Value::as_array) {
        let msgs: Vec<_> = list.iter().filter_map(session_message).collect();
        return Ok((msgs, "messages".into()));
    }
    let path = match str_arg(args, &["path", "session_path", "file"]) {
        Some(p) => PathBuf::from(p),
        None => {
            let sid = str_arg(args, &["session_id", "sessionId"])
                .ok_or_else(|| "missing messages, path or session_id".to_string())?;
            find_session_file(home, sid)
                .ok_or_else(|| format!("no Claude Code or Codex session {sid} on this machine"))?
        }
    };
    let ext = path.extension().and_then(|e| e.to_str()).unwrap_or("");
    if ext != "jsonl" && ext != "json" {
        return Err(format!(
            "not a session file (.jsonl or .json): {}",
            path.display()
        ));
    }
    if cfg!(windows) {
        std::path::absolute(&path)
            .map_err(|e| e.to_string())
            .and_then(|p| fondation_platform::drive_path::check(&p, known))
            .map_err(|e| format!("cannot read {}: {e}", path.display()))?;
    }
    let content = std::fs::read_to_string(&path)
        .map_err(|e| format!("cannot read {}: {e}", path.display()))?;
    Ok((parse_session(&content), path.display().to_string()))
}

fn thread_import(rt: &Arc<FondationRuntime>, args: &Value) -> Result<Value, String> {
    let home = fondation_platform::paths::home_dir_or("/");
    let (mut messages, source) = import_messages(args, &home, &known_and_home(rt))?;
    if messages.is_empty() {
        return Err(format!("no user or assistant message found in {source}"));
    }
    let truncated = messages.len() > IMPORT_MAX_MESSAGES;
    if truncated {
        messages.drain(..messages.len() - IMPORT_MAX_MESSAGES);
    }
    let state = load_state(rt)?;
    // The new thread's project: named, else the caller's, else the default one.
    let scope = json!({
        "project_id": str_arg(args, &["project_id", "projectId"]),
        "thread_id": caller_arg(args),
    });
    let project = resolve_project(rt, &state, &scope)?;
    let provider = str_arg(args, &["provider_instance_id"])
        .map(String::from)
        .unwrap_or_else(|| project.default_provider_instance_id.clone());
    let title = str_arg(args, &["title"])
        .map(String::from)
        .unwrap_or_else(|| "Imported session".into());
    let bot = crate::bots_glue::calling_bot();
    let runtime_mode = crate::mcp_bridge::caller_runtime_mode(rt, bot.as_deref(), args);
    let tid = format!("thr_{}", uuid::Uuid::now_v7().simple());
    rt.dispatch(CommandEnvelope {
        idempotency_key: format!("import_create_{tid}"),
        command: OrchestrationCommand::CreateThread {
            thread_id: tid.clone(),
            project_id: project.id.clone(),
            title: title.clone(),
            provider_instance_id: provider,
            model_id: str_arg(args, &["model_id"]).map(String::from),
            runtime_mode,
            interaction_mode: Default::default(),
            use_worktree: false,
            base_branch: None,
            parent_thread_id: None,
            link_origin: Some("mcp_import".into()),
            is_side_chat: false,
        },
    })?;
    let now = now_ms();
    let count = messages.len();
    rt.commit_projection(
        &format!("import_items_{tid}"),
        &tid,
        |state| {
            let base = state.next_ordinal.get(&tid).copied().unwrap_or(1);
            Ok::<_, String>(
                messages
                    .iter()
                    .enumerate()
                    .map(|(i, (role, text))| {
                        DomainEvent::TurnItemUpserted(TurnItem {
                            id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                            thread_id: tid.clone(),
                            run_id: "run_import".into(),
                            ordinal: base + i as u64,
                            created_at_ms: now,
                            updated_at_ms: now,
                            kind: if role == "user" {
                                TurnItemKind::UserMessage {
                                    text: text.clone(),
                                    attachments: vec![],
                                    is_steer: false,
                                    sender: None,
                                }
                            } else {
                                TurnItemKind::AssistantMessage {
                                    text: text.clone(),
                                    streaming: false,
                                }
                            },
                        })
                    })
                    .collect(),
            )
        },
        |e| e,
    )?;
    // The first turn starts a fresh provider session: it receives the imported conversation.
    crate::timeline::mark_context_replay(&rt.store, &tid);
    Ok(json!({
        "thread_id": tid,
        "project_id": project.id,
        "imported_messages": count,
        "truncated": truncated,
        "source": source,
        "link": format!("[{title}](fondation://thread/{tid})"),
    }))
}

// ── fondation_worktree_handoff ──

async fn worktree_handoff(rt: &Arc<FondationRuntime>, args: &Value) -> Result<Value, String> {
    let tid = thread_arg(args)
        .or(caller_arg(args))
        .ok_or_else(|| "missing thread_id".to_string())?
        .to_string();
    let target = str_arg(args, &["target", "to", "mode"]).unwrap_or("worktree");
    let state = load_state(rt)?;
    let thread = state
        .threads
        .get(&tid)
        .cloned()
        .ok_or_else(|| format!("thread not found: {tid}"))?;
    match target {
        "local" => {
            let Json(r) = crate::requests::api_work_locally(
                State(Arc::clone(rt.core())),
                AxumPath(tid.clone()),
            )
            .await
            .map_err(api_err)?;
            Ok(json!({
                "thread_id": tid,
                "target": "local",
                "changed": r.changed,
                "note": "the worktree folder and branch are kept on disk; the thread now works in the project checkout",
            }))
        }
        "worktree" => {
            if let Some(path) = &thread.worktree_path {
                return Ok(json!({
                    "thread_id": tid,
                    "target": "worktree",
                    "created": false,
                    "worktree_path": path,
                    "branch": thread.branch,
                    "note": "the thread already works in this worktree",
                }));
            }
            if fondation_bots::guard::is_bot_home_thread(&thread) {
                return Err("a bot's home thread stays in its own folder".into());
            }
            let project = state
                .projects
                .get(&thread.project_id)
                .ok_or_else(|| format!("project not found: {}", thread.project_id))?;
            if !Path::new(&project.root_path).is_dir() {
                return Err(format!(
                    "the project folder is missing: {}",
                    project.root_path
                ));
            }
            // The daemon binds a thread's worktree once per thread (`wt_<thread>` receipt).
            if rt
                .store
                .get_receipt(&format!("wt_{tid}"))
                .ok()
                .flatten()
                .is_some()
            {
                return Err(format!(
                    "thread {tid} had a worktree before and was moved back to the checkout; start a new worktree thread instead (fondation_thread_launch with use_worktree)"
                ));
            }
            let base = str_arg(args, &["base_branch", "base"])
                .map(String::from)
                .or_else(|| project.default_branch.clone());
            // Same path as a new worktree thread: fetch, checkout, submodules, then the setup
            // script in the background (worktree_setup.rs tracks each stage).
            Arc::clone(rt)
                .execute_effect(OutboxEffect::EnsureWorktree {
                    thread_id: tid.clone(),
                    project_root: project.root_path.clone(),
                    base_branch: base.clone(),
                })
                .await;
            let after = load_state(rt)?.threads.get(&tid).cloned();
            let setup = crate::worktree_setup::snapshot(&tid);
            match after.and_then(|t| t.worktree_path.clone().map(|p| (p, t.branch))) {
                Some((path, branch)) => Ok(json!({
                    "thread_id": tid,
                    "target": "worktree",
                    "created": true,
                    "worktree_path": path,
                    "branch": branch,
                    "base_branch": base,
                    "applies_from_next_turn": is_working(&thread.run_state),
                    "uncommitted_changes_moved": false,
                    "setup": setup,
                })),
                None => Err(format!(
                    "worktree_failed: {}",
                    setup
                        .and_then(|s| s.error)
                        .unwrap_or_else(|| "the worktree could not be created".into())
                )),
            }
        }
        other => Err(format!("unknown target {other} (worktree, local)")),
    }
}

#[cfg(test)]
mod tests;
