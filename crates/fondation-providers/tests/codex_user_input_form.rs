//! Codex's question form (`item/tool/requestUserInput`, codex-cli 0.178 schema) against a fake
//! `codex app-server`: the questions reach the user as a form card, the answers reach Codex as
//! `{ "answers": { <id>: { "answers": [..] } } }`, and Stop closes the card and answers it with no
//! answers. No real provider runs.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use fondation_protocol::{
    InteractionMode, RuntimeMode, TurnItemKind, USER_INPUT_CLOSED, UserInputAnswer,
};
use fondation_providers::{CodexAppServerAdapter, ProviderAdapter, ProviderEvent, TurnRequest};
use serde_json::{Value, json};

const FAKE_CODEX: &str = r#"#!/usr/bin/env python3
import json, os, sys
mode = os.environ.get("FAKE_MODE", "answer")
log = open(os.environ["FAKE_LOG"], "a")
T = "cx-thread-1"; TURN = "turn-1"
def send(o):
    sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
def note(o):
    log.write(json.dumps(o) + "\n"); log.flush()
def read_until(pred):
    for line in sys.stdin:
        m = json.loads(line); note(m)
        if pred(m):
            return m
    sys.exit(0)
read_until(lambda m: m.get("id") == 1)
send({"jsonrpc": "2.0", "id": 1, "result": {}})
read_until(lambda m: m.get("id") == 2)
send({"jsonrpc": "2.0", "id": 2, "result": {"thread": {"id": T}}})
read_until(lambda m: m.get("method") == "turn/start")
send({"jsonrpc": "2.0", "id": 3, "result": {"turn": {"id": TURN, "status": "inProgress"}}})
send({"jsonrpc": "2.0", "id": 9, "method": "item/tool/requestUserInput",
      "params": {"threadId": T, "turnId": TURN, "itemId": "ask-1", "isBlocking": True,
                 "questions": [
                    {"id": "env", "header": "Target", "question": "Deploy where?", "isOther": True,
                     "options": [{"label": "Staging", "description": "Safe to break"},
                                 {"label": "Production", "description": "Live users"}]},
                    {"id": "note", "header": "Note", "question": "Release note?", "options": None}]}})
read_until(lambda m: m.get("id") == 9 and "method" not in m)
if mode == "stop":
    read_until(lambda m: m.get("method") == "turn/interrupt")
    send({"jsonrpc": "2.0", "method": "turn/completed",
          "params": {"threadId": T, "turn": {"id": TURN, "status": "interrupted", "error": None, "items": []}}})
else:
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

fn setup(mode: &str) -> (TempDir, TurnRequest, PathBuf) {
    let d = std::env::temp_dir().join(format!("fu-codex-form-{}", uuid::Uuid::now_v7().simple()));
    std::fs::create_dir_all(&d).unwrap();
    let bin = d.join("codex");
    std::fs::write(&bin, FAKE_CODEX).unwrap();
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(&bin, std::fs::Permissions::from_mode(0o755)).unwrap();
    let req = TurnRequest {
        thread_id: "t".into(),
        run_id: "r".into(),
        cwd: d.clone(),
        text: "Deploy".into(),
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
            ("FAKE_LOG".into(), d.join("in.log").display().to_string()),
        ],
        lost_session_replay: None,
    };
    (TempDir(d.clone()), req, bin)
}

fn answer_to_9(dir: &Path) -> Option<Value> {
    std::fs::read_to_string(dir.join("in.log"))
        .unwrap_or_default()
        .lines()
        .filter_map(|l| serde_json::from_str::<Value>(l).ok())
        .find(|m| m.get("id") == Some(&json!(9)) && m.get("method").is_none())
}

/// Runs the turn; on the form card, `on_card` answers it. Returns every event.
async fn run(
    mode: &str,
    on_card: impl Fn(Arc<CodexAppServerAdapter>, String) -> tokio::task::JoinHandle<()>,
) -> (Vec<ProviderEvent>, TempDir) {
    let (dir, req, bin) = setup(mode);
    let adapter = Arc::new(CodexAppServerAdapter::new("codex-default", Some(bin)));
    let (tx, mut rx) = fondation_providers::event_channel();
    let a = Arc::clone(&adapter);
    let turn = tokio::spawn(async move { a.run_turn(req, tx).await });
    let mut events = Vec::new();
    let collect = async {
        while let Some(e) = rx.recv().await {
            if let ProviderEvent::RequestOpened { item, .. } = &e
                && let TurnItemKind::UserInputRequest { request_id, .. } = &item.kind
            {
                on_card(Arc::clone(&adapter), request_id.clone())
                    .await
                    .unwrap();
            }
            events.push(e);
        }
    };
    tokio::time::timeout(Duration::from_secs(20), collect)
        .await
        .expect("turn ends");
    turn.await.unwrap().expect("turn runs");
    (events, dir)
}

#[tokio::test]
async fn codex_form_answers_reach_codex_by_question_id() {
    let (events, dir) = run("answer", |a, rid| {
        tokio::spawn(async move {
            let mut answers = BTreeMap::new();
            answers.insert("env".to_string(), UserInputAnswer::Text("Staging".into()));
            answers.insert(
                "note".to_string(),
                UserInputAnswer::Text("First public beta".into()),
            );
            a.resolve_user_input("t", &rid, &answers, Some("formatted".into()))
                .await
                .unwrap();
        })
    })
    .await;
    let card = events
        .iter()
        .find_map(|e| match e {
            ProviderEvent::RequestOpened { item, .. } => Some(item.kind.clone()),
            _ => None,
        })
        .expect("form card");
    let TurnItemKind::UserInputRequest {
        questions,
        dismissible,
        ..
    } = card
    else {
        unreachable!()
    };
    assert!(dismissible);
    assert_eq!(questions.len(), 2);
    assert_eq!(questions[0].id, "env");
    assert_eq!(questions[0].header, "Target");
    assert_eq!(
        questions[0].options[1].description.as_deref(),
        Some("Live users")
    );
    assert_eq!(questions[1].allow_custom_answer, Some(true));
    assert_eq!(
        answer_to_9(&dir.0).unwrap()["result"],
        json!({ "answers": {
            "env": { "answers": ["Staging"] },
            "note": { "answers": ["First public beta"] }
        } })
    );
}

#[tokio::test]
async fn stop_closes_an_open_codex_form() {
    let (events, dir) = run("stop", |a, _rid| {
        tokio::spawn(async move {
            a.cancel_turn("t").await.unwrap();
        })
    })
    .await;
    assert_eq!(
        answer_to_9(&dir.0).unwrap()["result"],
        json!({ "answers": {} })
    );
    let closed = events.iter().any(|e| {
        matches!(e, ProviderEvent::ItemUpserted(i) if matches!(
            &i.kind,
            TurnItemKind::UserInputRequest { answer: Some(a), .. } if a == USER_INPUT_CLOSED
        ))
    });
    assert!(closed, "the card shows as closed");
}
