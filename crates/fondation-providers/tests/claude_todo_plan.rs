//! Claude's to-do calls (`TaskCreate`, `TaskUpdate`, `TaskList`, `TodoWrite`) show as one plan per
//! turn, updated in place, and never as tool rows. The lines below are what Claude Code 2.1.348
//! prints for these calls. A fake `claude` replays them. No real provider runs.

use std::path::{Path, PathBuf};
use std::time::Duration;

use fondation_protocol::{InteractionMode, RuntimeMode, TurnItemKind};
use fondation_providers::{ClaudeCliAdapter, ProviderAdapter, ProviderEvent, TurnRequest};

/// Plays the script named by the prompt: `create`, `continue` or `write`. The reply is the value of
/// `CLAUDE_CODE_ENABLE_TODO_TOOLS`, without which recent models get no to-do tool at all.
const FAKE_CLAUDE: &str = r##"#!/usr/bin/env python3
import json, os, sys
if sys.argv[1:] == ["--version"]:
    print("2.1.348 (Claude Code)"); sys.exit(0)
prompt = sys.stdin.readline()
out = sys.stdout.buffer
def emit(obj):
    obj["session_id"] = "sid"
    out.write((json.dumps(obj) + "\n").encode()); out.flush()
n = 0
def call(name, inp, text, result, error=False):
    global n
    n += 1
    tid = "toolu_%s_%d" % (os.getpid(), n)
    emit({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": tid, "name": name, "input": inp}]}})
    block = {"tool_use_id": tid, "type": "tool_result", "content": text}
    if error: block["is_error"] = True
    emit({"type": "user", "message": {"content": [block]}, "tool_use_result": result})
def create(i, subject):
    call("TaskCreate", {"subject": subject, "description": "d"},
         "Task #%s created successfully: %s" % (i, subject), {"task": {"id": i, "subject": subject}})
def update(i, status):
    call("TaskUpdate", {"taskId": i, "status": status}, "Updated task #%s status" % i,
         {"success": True, "taskId": i, "updatedFields": ["status"]})
emit({"type": "system", "subtype": "init"})
if "create" in prompt:
    create("1", "Read link"); create("2", "Measure speed"); update("1", "in_progress")
    call("TaskCreate", {"subject": "Refused", "description": "d"}, "hook said no", "Error: hook said no", True)
elif "continue" in prompt:
    call("TaskList", {}, "#1 [in_progress] Read link\n#2 [pending] Measure speed",
         {"tasks": [{"id": "1", "subject": "Read link", "status": "in_progress"},
                    {"id": "2", "subject": "Measure speed", "status": "pending"}]})
    update("1", "completed"); update("2", "in_progress")
else:
    todos = [{"content": "One", "status": "completed", "activeForm": "Doing one"},
             {"content": "Two", "status": "in_progress", "activeForm": "Doing two"}]
    call("TodoWrite", {"todos": todos}, "Todos have been modified successfully.", {"oldTodos": [], "newTodos": todos})
say = "todo tools " + os.environ.get("CLAUDE_CODE_ENABLE_TODO_TOOLS", "unset")
emit({"type": "assistant", "message": {"content": [{"type": "text", "text": say}]}})
emit({"type": "result", "subtype": "success", "result": say})
"##;

struct TempDir(PathBuf);

impl TempDir {
    fn new() -> Self {
        let p = std::env::temp_dir().join(format!(
            "fu-claude-todos-{}-{}",
            std::process::id(),
            uuid::Uuid::now_v7().simple()
        ));
        std::fs::create_dir_all(&p).unwrap();
        Self(p)
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn fake(dir: &Path) -> PathBuf {
    let p = dir.join("claude");
    std::fs::write(&p, FAKE_CLAUDE).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    p
}

/// Rows of one turn, in the order they first appear, with their run and latest content.
async fn turn(
    adapter: &ClaudeCliAdapter,
    dir: &Path,
    run: &str,
    text: &str,
    session: Option<&str>,
    env: Vec<(String, String)>,
) -> Vec<(String, TurnItemKind)> {
    let req = TurnRequest {
        thread_id: "t".into(),
        run_id: run.into(),
        cwd: dir.to_path_buf(),
        text: text.into(),
        model_id: Some("claude-opus-5-6".into()),
        provider_session_id: session.map(Into::into),
        runtime_mode: RuntimeMode::Auto,
        interaction_mode: InteractionMode::Default,
        mcp_endpoint_url: None,
        session_mcp: Default::default(),
        handoff_context: None,
        memory_context: None,
        model_options: None,
        env,
        lost_session_replay: None,
    };
    let (tx, mut rx) = fondation_providers::event_channel();
    tokio::time::timeout(Duration::from_secs(20), adapter.run_turn(req, tx))
        .await
        .expect("turn ends")
        .expect("turn runs");
    let mut order: Vec<String> = Vec::new();
    let mut latest: std::collections::HashMap<String, (String, TurnItemKind)> = Default::default();
    while let Ok(e) = rx.try_recv() {
        if let ProviderEvent::ItemUpserted(it) = e {
            if !order.contains(&it.id) {
                order.push(it.id.clone());
            }
            latest.insert(it.id, (it.run_id, it.kind));
        }
    }
    order.iter().map(|id| latest[id].clone()).collect()
}

fn plan(kind: &TurnItemKind) -> Vec<(&str, &str)> {
    match kind {
        TurnItemKind::TodoList { items } => items
            .iter()
            .map(|e| (e.title.as_str(), e.status.as_str()))
            .collect(),
        other => panic!("not a plan: {other:?}"),
    }
}

fn reply(kind: &TurnItemKind) -> &str {
    match kind {
        TurnItemKind::AssistantMessage { text, .. } => text,
        other => panic!("not a reply: {other:?}"),
    }
}

#[tokio::test]
async fn task_calls_make_one_plan_that_the_next_turn_continues() {
    let dir = TempDir::new();
    let adapter = ClaudeCliAdapter::new("claude-default", Some(fake(&dir.0)));

    let first = turn(&adapter, &dir.0, "r1", "create", None, vec![]).await;
    assert_eq!(first.len(), 2, "the plan and the reply only: {first:?}");
    assert_eq!(
        plan(&first[0].1),
        [("Read link", "in_progress"), ("Measure speed", "pending")]
    );
    assert_eq!(reply(&first[1].1), "todo tools 1");

    let next = turn(&adapter, &dir.0, "r2", "continue", Some("sid"), vec![]).await;
    assert_eq!(next.len(), 2, "{next:?}");
    assert_eq!(next[0].0, "r2", "the new turn has its own plan row");
    assert_eq!(
        plan(&next[0].1),
        [("Read link", "completed"), ("Measure speed", "in_progress")]
    );
}

#[tokio::test]
async fn todo_write_replaces_the_whole_plan() {
    let dir = TempDir::new();
    let adapter = ClaudeCliAdapter::new("claude-default", Some(fake(&dir.0)));
    let rows = turn(&adapter, &dir.0, "r1", "write", None, vec![]).await;
    assert_eq!(rows.len(), 2, "{rows:?}");
    assert_eq!(
        plan(&rows[0].1),
        [("One", "completed"), ("Two", "in_progress")]
    );
}

#[tokio::test]
async fn an_instance_can_turn_the_todo_tools_off() {
    let dir = TempDir::new();
    let adapter = ClaudeCliAdapter::new("claude-default", Some(fake(&dir.0)));
    let env = vec![("CLAUDE_CODE_ENABLE_TODO_TOOLS".into(), "0".into())];
    let rows = turn(&adapter, &dir.0, "r1", "write", None, env).await;
    assert_eq!(reply(&rows[1].1), "todo tools 0");
}
