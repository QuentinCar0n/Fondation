//! Codex approvals and timeline rows, against a fake `codex app-server` that replays the shapes
//! recorded from codex-cli 0.177 (`approvalPolicy: "untrusted"`, E2E pilot 2026-12-15):
//!
//! - an exec approval and a file change approval reach the user as approval cards, and the
//!   user's answer (approve, approve for the session, deny) reaches Codex as its decision;
//! - command, file change, reasoning, plan, MCP call and web search items become the rows Claude
//!   uses, command output deltas reach the output hub, text and tools keep their true order;
//! - a server request Fondation does not show is answered at once (Codex never waits on it);
//! - the approval of an MCP tool (`mcpServer/elicitation/request`, codex-cli 0.178) is a card with
//!   the server and tool names of the protocol; any other elicitation is declined and says so;
//! - Stop while a card is open answers it `cancel`, interrupts the turn, and the turn ends
//!   without a "completed" report.
//!
//! No real provider runs.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use fondation_protocol::{APPROVE_SESSION_TEXT, InteractionMode, RuntimeMode, TurnItemKind};
use fondation_providers::{CodexAppServerAdapter, ProviderAdapter, ProviderEvent, TurnRequest};
use serde_json::{Value, json};

#[path = "../../fondation-remote/src/test_script.rs"]
mod test_script;
use test_script::write_script;

const FAKE_CODEX: &str = r#"#!/usr/bin/env python3
import json, os, sys
mode = os.environ.get("FAKE_MODE", "supervised")
log = open(os.environ["FAKE_LOG"], "a")
T = "cx-thread-1"; TURN = "turn-1"
def send(o):
    sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
def note(o):
    log.write(json.dumps(o) + "\n"); log.flush()
def notify(method, **params):
    params.setdefault("threadId", T); params.setdefault("turnId", TURN)
    send({"jsonrpc": "2.0", "method": method, "params": params})
def item(kind, it, **extra):
    notify("item/" + kind, item=it, **extra)
def read_until(pred):
    for line in sys.stdin:
        m = json.loads(line); note(m)
        if pred(m):
            return m
    sys.exit(0)
def answer(rpc_id):
    m = read_until(lambda m: m.get("id") == rpc_id and "method" not in m)
    return m.get("result", {}).get("decision")
def cmd(cid, command, status="inProgress", **extra):
    it = {"type": "commandExecution", "id": cid, "command": command, "cwd": "/w",
          "status": status, "commandActions": [], "aggregatedOutput": None, "exitCode": None,
          "durationMs": None, "startedAtMs": 1000, "completedAtMs": None}
    it.update(extra); return it
read_until(lambda m: m.get("id") == 1)
send({"jsonrpc": "2.0", "id": 1, "result": {}})
read_until(lambda m: m.get("id") == 2)
send({"jsonrpc": "2.0", "id": 2, "result": {"thread": {"id": T}}})
read_until(lambda m: m.get("method") == "turn/start")
send({"jsonrpc": "2.0", "id": 3, "result": {"turn": {"id": TURN, "status": "inProgress"}}})
notify("turn/started", turn={"id": TURN, "status": "inProgress"})
if mode == "cancel":
    item("started", cmd("exec-1", "/bin/zsh -lc 'rm -rf build'"))
    send({"jsonrpc": "2.0", "id": 0, "method": "item/commandExecution/requestApproval",
          "params": {"threadId": T, "turnId": TURN, "itemId": "exec-1", "startedAtMs": 1000,
                     "command": "/bin/zsh -lc 'rm -rf build'", "cwd": "/w"}})
    answer(0)
    read_until(lambda m: m.get("method") == "turn/interrupt")
    item("completed", cmd("exec-1", "/bin/zsh -lc 'rm -rf build'", status="declined"))
    send({"jsonrpc": "2.0", "method": "turn/completed",
          "params": {"threadId": T, "turn": {"id": TURN, "status": "interrupted", "error": None, "items": []}}})
    for line in sys.stdin:
        note(json.loads(line))
    sys.exit(0)
if mode == "tools":
    def ask(rpc_id, server, meta, **extra):
        p = {"threadId": T, "turnId": TURN, "serverName": server, "mode": "form", "_meta": meta,
             "message": "Allow a harmless look?",
             "requestedSchema": {"type": "object", "properties": {}}}
        p.update(extra)
        send({"jsonrpc": "2.0", "id": rpc_id, "method": "mcpServer/elicitation/request", "params": p})
        read_until(lambda m: m.get("id") == rpc_id and "method" not in m)
    def tool(name, persist, **params):
        return {"codex_approval_kind": "mcp_tool_call", "tool_name": name, "persist": persist,
                "tool_title": "A harmless look", "tool_description": "Reads one line.",
                "tool_params": params}
    ask(10, "fondation-agents", tool("agent_start", ["session", "always"], task="Check the links"))
    ask(11, "fondation-mail", tool("mail_send", "always", to="a@example.com"))
    ask(12, "fondation-browser", tool("preview_open", ["session", "always"]))
    ask(13, "tracker", None, mode="url", url="https://example.com/login", elicitationId="e1")
    ask(14, "tracker", {}, requestedSchema={"type": "object", "properties": {"team": {"type": "string"}}})
    send({"jsonrpc": "2.0", "method": "turn/completed",
          "params": {"threadId": T, "turn": {"id": TURN, "status": "completed", "error": None, "items": []}}})
    for line in sys.stdin:
        note(json.loads(line))
    sys.exit(0)
# An empty reasoning (Codex sends many): no row.
item("started", {"type": "reasoning", "id": "rs_0", "summary": [], "content": []})
item("completed", {"type": "reasoning", "id": "rs_0", "summary": [], "content": [],
                   "startedAtMs": 1000, "completedAtMs": 1700})
# A reasoning with a summary.
item("started", {"type": "reasoning", "id": "rs_1", "summary": [], "content": []})
notify("item/reasoning/summaryTextDelta", itemId="rs_1", delta="Listing first.", summaryIndex=0)
item("completed", {"type": "reasoning", "id": "rs_1", "summary": ["Listing first."], "content": [],
                   "startedAtMs": 1000, "completedAtMs": 1400})
for d in ("Plan: list, ", "then write."):
    notify("item/agentMessage/delta", itemId="msg_1", delta=d)
item("completed", {"type": "agentMessage", "id": "msg_1", "text": "Plan: list, then write.", "phase": "commentary"})
notify("turn/plan/updated", plan=[{"step": "List files", "status": "inProgress"},
                                  {"step": "Write note", "status": "pending"}])
item("started", cmd("exec-1", "/bin/zsh -lc 'ls -la'"))
send({"jsonrpc": "2.0", "id": 0, "method": "item/commandExecution/requestApproval",
      "params": {"kind": "command", "threadId": T, "turnId": TURN, "itemId": "exec-1",
                 "startedAtMs": 1000, "command": "/bin/zsh -lc 'ls -la'", "cwd": "/w",
                 "availableDecisions": ["accept", "cancel"]}})
d0 = answer(0)
notify("serverRequest/resolved", requestId=0)
notify("item/commandExecution/outputDelta", itemId="exec-1", delta="calc.py\n")
item("completed", cmd("exec-1", "/bin/zsh -lc 'ls -la'", status="completed", exitCode=0,
                      durationMs=12, aggregatedOutput="calc.py\n"))
changes = [{"path": "/w/calc.py", "kind": {"type": "update", "move_path": None},
            "diff": "@@ -1 +1,2 @@\n-print(1)\n+print(2)\n+print(3)\n"},
           {"path": "/w/note.txt", "kind": {"type": "add"}, "diff": "hello\n"}]
item("started", {"type": "fileChange", "id": "patch-1", "changes": changes, "status": "inProgress"})
send({"jsonrpc": "2.0", "id": 1, "method": "item/fileChange/requestApproval",
      "params": {"threadId": T, "turnId": TURN, "itemId": "patch-1", "startedAtMs": 1000,
                 "reason": None, "grantRoot": None}})
d1 = answer(1)
item("completed", {"type": "fileChange", "id": "patch-1", "changes": changes,
                   "status": "completed" if d1.startswith("accept") else "declined"})
# A request Fondation does not show: answered at once.
send({"jsonrpc": "2.0", "id": 7, "method": "item/tool/requestUserInput",
      "params": {"threadId": T, "turnId": TURN, "itemId": "q", "questions": [], "isBlocking": True}})
read_until(lambda m: m.get("id") == 7)
item("started", cmd("exec-2", "/bin/zsh -lc 'git push'"))
send({"jsonrpc": "2.0", "id": "req-2", "method": "item/commandExecution/requestApproval",
      "params": {"threadId": T, "turnId": TURN, "itemId": "exec-2", "startedAtMs": 1000,
                 "command": "/bin/zsh -lc 'git push'", "reason": "needs network"}})
d2 = answer("req-2")
item("completed", cmd("exec-2", "/bin/zsh -lc 'git push'",
                      status="declined" if d2 == "decline" else "completed", completedAtMs=1000))
item("started", {"type": "mcpToolCall", "id": "mcp-1", "server": "fondation-browser",
                 "tool": "open_tab", "arguments": {"url": "https://example.com"}, "status": "inProgress"})
item("completed", {"type": "mcpToolCall", "id": "mcp-1", "server": "fondation-browser",
                   "tool": "open_tab", "arguments": {"url": "https://example.com"}, "status": "completed"})
item("completed", {"type": "webSearch", "id": "ws-1", "query": "codex app-server schema"})
notify("turn/plan/updated", plan=[{"step": "List files", "status": "completed"},
                                  {"step": "Write note", "status": "completed"}])
notify("item/agentMessage/delta", itemId="msg_2", delta="Done")
item("completed", {"type": "agentMessage", "id": "msg_2", "text": "Done: note.txt written.", "phase": "final_answer"})
send({"jsonrpc": "2.0", "method": "turn/completed",
      "params": {"threadId": T, "turn": {"id": TURN, "status": "completed", "error": None, "items": []}}})
for line in sys.stdin:
    note(json.loads(line))
"#;

struct TempDir(PathBuf);

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn temp_dir() -> TempDir {
    let d = std::env::temp_dir().join(format!("fu-codex-apr-{}", uuid::Uuid::now_v7().simple()));
    std::fs::create_dir_all(&d).unwrap();
    TempDir(d)
}

fn fake(dir: &Path) -> PathBuf {
    let p = dir.join("codex");
    write_script(&p, FAKE_CODEX);
    p
}

fn request(dir: &Path, mode: &str) -> TurnRequest {
    TurnRequest {
        thread_id: "t".into(),
        run_id: "r".into(),
        cwd: dir.to_path_buf(),
        text: "List the files, then write note.txt.".into(),
        model_id: Some("gpt-6.3-astra".into()),
        provider_session_id: None,
        runtime_mode: RuntimeMode::Supervised,
        interaction_mode: InteractionMode::Default,
        mcp_endpoint_url: None,
        session_mcp: Default::default(),
        handoff_context: None,
        memory_context: None,
        model_options: None,
        env: vec![
            ("FAKE_MODE".into(), mode.into()),
            ("FAKE_LOG".into(), dir.join("in.log").display().to_string()),
        ],
        lost_session_replay: None,
    }
}

/// What the fake received, one JSON message per line.
fn received(dir: &Path) -> Vec<Value> {
    std::fs::read_to_string(dir.join("in.log"))
        .unwrap_or_default()
        .lines()
        .filter_map(|l| serde_json::from_str(l).ok())
        .collect()
}

fn answer_to(dir: &Path, id: Value) -> Option<Value> {
    received(dir)
        .into_iter()
        .find(|m| m.get("id") == Some(&id) && m.get("method").is_none())
}

/// Runs a turn, answering each approval card with the next of `answers` (`approved`, `text`),
/// or pressing Stop when `answers` runs out and `stop_on_card` is set. Returns every event.
async fn run(
    dir: &Path,
    mode: &str,
    mut answers: Vec<(bool, Option<&'static str>)>,
    stop_on_card: bool,
) -> (Vec<ProviderEvent>, Arc<CodexAppServerAdapter>) {
    let adapter = Arc::new(CodexAppServerAdapter::new("codex-default", Some(fake(dir))));
    let (tx, mut rx) = fondation_providers::event_channel();
    let a = Arc::clone(&adapter);
    let req = request(dir, mode);
    let turn = tokio::spawn(async move { a.run_turn(req, tx).await });
    let mut events = Vec::new();
    answers.reverse();
    let collect = async {
        while let Some(e) = rx.recv().await {
            if let ProviderEvent::RequestOpened { item, .. } = &e
                && let TurnItemKind::ApprovalRequest { request_id, .. } = &item.kind
            {
                assert_eq!(adapter.open_approvals("t"), 1, "one open card");
                match answers.pop() {
                    Some((approved, text)) => adapter
                        .resolve_request("t", request_id, approved, text.map(String::from))
                        .await
                        .unwrap(),
                    None if stop_on_card => adapter.cancel_turn("t").await.unwrap(),
                    None => panic!("unexpected card"),
                }
            }
            events.push(e);
        }
    };
    tokio::time::timeout(Duration::from_secs(20), collect)
        .await
        .expect("turn ends");
    turn.await.unwrap().expect("turn runs");
    (events, adapter)
}

/// Rows in the order they first appear, with their latest content.
fn rows(events: &[ProviderEvent]) -> Vec<TurnItemKind> {
    let mut order: Vec<String> = Vec::new();
    let mut latest: HashMap<String, TurnItemKind> = HashMap::new();
    for e in events {
        let item = match e {
            ProviderEvent::ItemUpserted(it) => it,
            ProviderEvent::RequestOpened { item, .. } => item,
            _ => continue,
        };
        if !order.contains(&item.id) {
            order.push(item.id.clone());
        }
        latest.insert(item.id.clone(), item.kind.clone());
    }
    order.iter().map(|id| latest[id].clone()).collect()
}

#[tokio::test]
async fn supervised_codex_turn_asks_and_continues_with_the_answers() {
    let dir = temp_dir();
    let (events, adapter) = run(
        &dir.0,
        "supervised",
        vec![
            (true, None),
            (true, Some(APPROVE_SESSION_TEXT)),
            (false, Some("not now")),
        ],
        false,
    )
    .await;

    // Decisions in Codex's words.
    assert_eq!(
        answer_to(&dir.0, 0.into()).unwrap()["result"]["decision"],
        "accept"
    );
    assert_eq!(
        answer_to(&dir.0, 1.into()).unwrap()["result"]["decision"],
        "acceptForSession"
    );
    assert_eq!(
        answer_to(&dir.0, "req-2".into()).unwrap()["result"]["decision"],
        "decline"
    );
    // The unsupported request got an error answer, not silence.
    assert!(answer_to(&dir.0, 7.into()).unwrap().get("error").is_some());
    assert_eq!(adapter.open_approvals("t"), 0);
    assert!(
        events
            .iter()
            .any(|e| matches!(e, ProviderEvent::TurnCompleted { .. })),
        "{events:?}"
    );

    let rows = rows(&events);
    let summary: Vec<String> = rows
        .iter()
        .map(|k| match k {
            TurnItemKind::Reasoning {
                text, duration_ms, ..
            } => {
                format!("reasoning:{text}:{duration_ms:?}")
            }
            TurnItemKind::AssistantMessage { text, streaming } => {
                format!("text:{text}:{streaming}")
            }
            TurnItemKind::TodoList { items } => format!(
                "todo:{}",
                items
                    .iter()
                    .map(|i| format!("{}={}", i.title, i.status))
                    .collect::<Vec<_>>()
                    .join(",")
            ),
            TurnItemKind::CommandExecution {
                command,
                exit_code,
                duration_ms,
                ..
            } => format!("cmd:{command}:{exit_code:?}:{duration_ms:?}"),
            TurnItemKind::ApprovalRequest { title, command, .. } => {
                format!("card:{title}:{}", command.clone().unwrap_or_default())
            }
            TurnItemKind::FileChange {
                path,
                added,
                removed,
                status,
            } => format!("file:{path}:+{added}-{removed}:{status}"),
            TurnItemKind::DynamicTool {
                name,
                status,
                server,
                ..
            } => format!(
                "tool:{name}:{status}:{}",
                server.clone().unwrap_or_default()
            ),
            TurnItemKind::WebSearch { query, .. } => format!("web:{query}"),
            other => format!("{other:?}"),
        })
        .collect();
    assert_eq!(
        summary,
        vec![
            "reasoning:Listing first.:Some(400)",
            "text:Plan: list, then write.:false",
            "todo:List files=completed,Write note=completed",
            "cmd:ls -la:Some(0):Some(12)",
            "card:Run command:ls -la",
            "file:/w/calc.py:+2-1:modified",
            "file:/w/note.txt:+1-0:added",
            "card:Edit files:/w/calc.py\n/w/note.txt",
            "cmd:git push:Some(1):Some(0)",
            "card:Run command:git push\n\nneeds network",
            "tool:open_tab:completed:fondation-browser",
            "web:codex app-server schema",
            "text:Done: note.txt written.:false",
        ],
    );
    // The output delta reached the output hub once (not again from the completed item).
    let outputs: Vec<_> = events
        .iter()
        .filter_map(|e| match e {
            ProviderEvent::CommandOutput { command_id, data } => Some((
                command_id.clone(),
                String::from_utf8_lossy(data).to_string(),
            )),
            _ => None,
        })
        .collect();
    assert_eq!(
        outputs,
        vec![("exec-1".to_string(), "calc.py\n".to_string())]
    );
}

/// The names on the card are those of the protocol, never the title or the message a server wrote.
/// "Allow for this session" is sent only when Codex offers it, and never becomes "always".
#[tokio::test]
async fn an_mcp_tool_asks_with_a_card_and_other_elicitations_say_they_were_declined() {
    let dir = temp_dir();
    let session = Some(APPROVE_SESSION_TEXT);
    let answers = vec![(true, session), (true, session), (false, None)];
    let (events, adapter) = run(&dir.0, "tools", answers, false).await;

    let rows: Vec<String> = rows(&events)
        .iter()
        .map(|k| match k {
            TurnItemKind::ApprovalRequest { title, command, .. } => {
                format!("card:{title}:{}", command.clone().unwrap_or_default())
            }
            TurnItemKind::SystemNotice { message, .. } => format!("notice:{message}"),
            other => format!("{other:?}"),
        })
        .collect();
    let declined =
        "notice:tracker asked for something Fondation cannot show, so the answer was no.";
    assert_eq!(
        rows,
        vec![
            r#"card:Use agent_start from fondation-agents:{"task":"Check the links"}"#,
            r#"card:Use mail_send from fondation-mail:{"to":"a@example.com"}"#,
            "card:Use preview_open from fondation-browser:",
            declined,
            declined,
        ]
    );
    let result = |id: i64| answer_to(&dir.0, id.into()).unwrap()["result"].clone();
    assert_eq!(
        result(10),
        json!({ "action": "accept", "content": {}, "_meta": { "persist": "session" } })
    );
    assert_eq!(result(11), json!({ "action": "accept", "content": {} }));
    for id in 12..=14 {
        assert_eq!(result(id), json!({ "action": "decline", "content": null }));
    }
    assert_eq!(adapter.open_approvals("t"), 0);
}

#[tokio::test]
async fn stop_while_a_card_is_open_cancels_it_and_interrupts_the_turn() {
    let dir = temp_dir();
    let (events, adapter) = run(&dir.0, "cancel", vec![], true).await;

    assert_eq!(
        answer_to(&dir.0, 0.into()).unwrap()["result"]["decision"],
        "cancel"
    );
    let interrupt = received(&dir.0)
        .into_iter()
        .find(|m| m["method"] == "turn/interrupt")
        .expect("turn/interrupt sent");
    assert_eq!(interrupt["params"]["threadId"], "cx-thread-1");
    assert_eq!(interrupt["params"]["turnId"], "turn-1");
    assert_eq!(adapter.open_approvals("t"), 0);
    assert!(
        !events
            .iter()
            .any(|e| matches!(e, ProviderEvent::TurnCompleted { .. })),
        "a stopped turn is never completed: {events:?}"
    );
    assert!(
        events.iter().any(|e| matches!(
            e,
            ProviderEvent::TurnFailed { code, .. } if code == "interrupted"
        )),
        "{events:?}"
    );
    // The declined command row ended.
    assert!(rows(&events).iter().any(|k| matches!(
        k,
        TurnItemKind::CommandExecution {
            exit_code: Some(1),
            ..
        }
    )));
}
