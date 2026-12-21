//! End to end, fake `claude`: Claude Code's `AskUserQuestion` becomes a question form and the
//! user's answers reach the CLI in the Agent SDK's exact format.
//!
//! The fake speaks the stream-json control protocol (`--permission-prompt-tool stdio`): it asks
//! `can_use_tool` for `AskUserQuestion` with two questions (one multiple choice, one option with a
//! preview), logs the `control_response` it gets, then ends the turn. The test answers through
//! the orchestrator (`RespondUserInput` / `DismissUserInput`), like the apps do, and checks the
//! payload the CLI received. No real provider is called.
// The fake agents are `#!/usr/bin/env python3` scripts: on Windows their tests are
// ignored until the daemon resolves them through a `.cmd` wrapper (Task 8).

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

use fondation_auth::{AssetStore, HostIdentity};
use fondation_protocol::{
    CommandEnvelope, InteractionMode, OrchestrationCommand, RunState, RuntimeMode, TurnItemKind,
    USER_INPUT_CLOSED, UserInputAnswer,
};
use fondation_providers::{ClaudeCliAdapter, ProviderRegistry, claude_questions};
use fondation_remote::FondationRuntime;
use fondation_store::FondationStore;
use serde_json::{Value, json};

const FAKE_CLAUDE: &str = r#"#!/usr/bin/env python3
import json, os, sys
here = os.path.dirname(os.path.abspath(__file__))
log = open(os.path.join(here, "claude.log"), "a")
def rec(o):
    log.write(json.dumps(o) + "\n"); log.flush()
def send(o):
    sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
if sys.argv[1:] == ["--version"]:
    print("2.1.347 (Claude Code)"); sys.exit(0)
prompt = json.loads(sys.stdin.readline())["message"]["content"]
sid = "ask-sid"
Q = {"questions": [
    {"question": "Which sign-in method should the app use?", "header": "Auth", "multiSelect": False,
     "options": [
        {"label": "Passkeys (Recommended)", "description": "Face ID / Touch ID, no password"},
        {"label": "Email link", "description": "Magic link by email",
         "preview": "Subject: Sign in to Fondation\n[ Sign in ]"}]},
    {"question": "Which platforms ship first?", "header": "Platforms", "multiSelect": True,
     "options": [
        {"label": "iOS", "description": "iPhone and iPad"},
        {"label": "macOS", "description": "Mac app"},
        {"label": "Web", "description": "Browser"}]}]}
send({"type": "system", "subtype": "init", "session_id": sid, "permissionMode": "default"})
send({"type": "assistant", "session_id": sid, "message": {"content": [
    {"type": "text", "text": "Two quick questions first."},
    {"type": "tool_use", "id": "toolu_ask", "name": "AskUserQuestion", "input": Q}]}})
send({"type": "control_request", "request_id": "cli-ask-1", "request": {
    "subtype": "can_use_tool", "tool_name": "AskUserQuestion", "input": Q,
    "tool_use_id": "toolu_ask"}})
if "withdraw" in prompt:
    # The CLI withdraws its own question (interrupt), then ends the turn.
    send({"type": "control_cancel_request", "request_id": "cli-ask-1"})
    send({"type": "result", "subtype": "success", "session_id": sid, "result": "stopped"})
    for line in sys.stdin:
        rec(json.loads(line))
    sys.exit(0)
answer = None
for line in sys.stdin:
    m = json.loads(line)
    rec(m)
    if m.get("type") == "control_response" and m["response"]["request_id"] == "cli-ask-1":
        answer = m["response"]["response"]
        break
if answer and answer.get("behavior") == "allow":
    got = answer["updatedInput"]["answers"]
    text = "User has answered your questions: " + ", ".join(
        '"%s"="%s"' % (k, v) for k, v in got.items())
    send({"type": "user", "session_id": sid, "message": {"content": [
        {"type": "tool_result", "tool_use_id": "toolu_ask", "content": text}]}})
else:
    send({"type": "user", "session_id": sid, "message": {"content": [
        {"type": "tool_result", "tool_use_id": "toolu_ask", "is_error": True,
         "content": (answer or {}).get("message", "denied")}]}})
send({"type": "assistant", "session_id": sid, "message": {"content": [{"type": "text", "text": "Thanks."}]}})
send({"type": "result", "subtype": "success", "session_id": sid, "result": "Thanks."})
for line in sys.stdin:
    rec(json.loads(line))
"#;

struct Env {
    rt: Arc<FondationRuntime>,
    bin: PathBuf,
    work: PathBuf,
    _dir: tempfile::TempDir,
}

fn runtime() -> Env {
    let dir = tempfile::tempdir().unwrap();
    let bin = dir.path().join("bin");
    let work = dir.path().join("work");
    let cfg = dir.path().join("claude-config");
    for d in [&bin, &work, &cfg] {
        std::fs::create_dir_all(d).unwrap();
    }
    let claude = bin.join("claude");
    std::fs::write(&claude, FAKE_CLAUDE).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&claude, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(&dir.path().join("data")).unwrap());
    let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
    let reg = Arc::new(ProviderRegistry::default());
    reg.register(Arc::new(
        ClaudeCliAdapter::new("claude-test", Some(claude))
            .with_config_dir_from_args(&[format!("CLAUDE_CONFIG_DIR={}", cfg.display())]),
    ));
    let rt = FondationRuntime::new(id, store, assets, reg, 0);
    Env {
        rt,
        bin,
        work,
        _dir: dir,
    }
}

fn dispatch(rt: &Arc<FondationRuntime>, key: &str, command: OrchestrationCommand) {
    rt.dispatch(CommandEnvelope {
        idempotency_key: key.into(),
        command,
    })
    .unwrap();
}

fn start(env: &Env, tid: &str, text: &str) {
    dispatch(
        &env.rt,
        &format!("p_{tid}"),
        OrchestrationCommand::CreateProject {
            project_id: format!("p_{tid}"),
            name: "Questions".into(),
            root_path: env.work.display().to_string(),
        },
    );
    dispatch(
        &env.rt,
        &format!("t_{tid}"),
        OrchestrationCommand::CreateThread {
            thread_id: tid.into(),
            project_id: format!("p_{tid}"),
            title: "Questions".into(),
            provider_instance_id: "claude-test".into(),
            model_id: Some("claude-opus-5-5".into()),
            runtime_mode: RuntimeMode::Supervised,
            interaction_mode: InteractionMode::Default,
            use_worktree: false,
            base_branch: None,
            parent_thread_id: None,
            link_origin: None,
            is_side_chat: false,
        },
    );
    dispatch(
        &env.rt,
        &format!("s_{tid}"),
        OrchestrationCommand::SendTurn {
            sender: None,
            model_options: None,
            thread_id: tid.into(),
            run_id: format!("r_{tid}"),
            text: text.into(),
            attachments: vec![],
            model_id: None,
            provider_instance_id: None,
            runtime_mode: None,
            interaction_mode: None,
        },
    );
}

async fn wait_for<T>(what: &str, mut f: impl FnMut() -> Option<T>) -> T {
    let deadline = Instant::now() + Duration::from_secs(20);
    loop {
        if let Some(v) = f() {
            return v;
        }
        assert!(Instant::now() < deadline, "{what}: not met in 20 s");
        tokio::time::sleep(Duration::from_millis(40)).await;
    }
}

fn items(env: &Env, tid: &str) -> Vec<fondation_protocol::TurnItem> {
    env.rt.store.get_thread_page(tid, None, 200).unwrap().items
}

/// The question card of the thread (request id and kind).
fn card(env: &Env, tid: &str) -> Option<(String, TurnItemKind)> {
    items(env, tid).into_iter().find_map(|i| match &i.kind {
        TurnItemKind::UserInputRequest { request_id, .. } => Some((request_id.clone(), i.kind)),
        _ => None,
    })
}

fn run_state(env: &Env, tid: &str) -> RunState {
    env.rt.store.load_orchestrator_state().unwrap().threads[tid]
        .run_state
        .clone()
}

/// `response` of the CLI's `control_response`, once the fake logged it.
fn cli_answer(bin: &Path) -> Option<Value> {
    std::fs::read_to_string(bin.join("claude.log"))
        .ok()?
        .lines()
        .filter_map(|l| serde_json::from_str::<Value>(l).ok())
        .find(|m| m["type"] == "control_response")
        .map(|m| {
            // The envelope answers the CLI's own request id.
            assert_eq!(m["response"]["subtype"], "success");
            assert_eq!(m["response"]["request_id"], "cli-ask-1");
            m["response"]["response"].clone()
        })
}

fn finished(env: &Env, tid: &str) -> bool {
    !matches!(
        run_state(env, tid),
        RunState::Starting { .. } | RunState::Running { .. } | RunState::AwaitingInput { .. }
    )
}

fn fake_questions() -> Value {
    json!([
        {"question": "Which sign-in method should the app use?", "header": "Auth", "multiSelect": false,
         "options": [
            {"label": "Passkeys (Recommended)", "description": "Face ID / Touch ID, no password"},
            {"label": "Email link", "description": "Magic link by email",
             "preview": "Subject: Sign in to Fondation\n[ Sign in ]"}]},
        {"question": "Which platforms ship first?", "header": "Platforms", "multiSelect": true,
         "options": [
            {"label": "iOS", "description": "iPhone and iPad"},
            {"label": "macOS", "description": "Mac app"},
            {"label": "Web", "description": "Browser"}]}
    ])
}

#[tokio::test]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn answers_reach_claude_in_the_sdk_format() {
    let env = runtime();
    start(&env, "ta", "Plan the sign-in work");
    let (req, kind) = wait_for("question card", || card(&env, "ta")).await;
    assert!(req.starts_with("ask_"), "{req}");

    // The card carries every question, option, description, preview and multiSelect.
    let TurnItemKind::UserInputRequest {
        questions,
        dismissible,
        answer,
        prompt,
        ..
    } = kind
    else {
        unreachable!()
    };
    assert!(answer.is_none());
    assert!(dismissible);
    assert_eq!(prompt, "2 questions: Auth · Platforms");
    assert_eq!(questions.len(), 2);
    assert_eq!(questions[0].id, "q1");
    assert_eq!(questions[0].header, "Auth");
    assert!(!questions[0].multi_select);
    assert_eq!(
        questions[0].options[0].description.as_deref(),
        Some("Face ID / Touch ID, no password")
    );
    assert_eq!(
        questions[0].options[1].preview.as_deref(),
        Some("Subject: Sign in to Fondation\n[ Sign in ]")
    );
    assert!(questions[1].multi_select);
    assert_eq!(questions[1].options.len(), 3);
    assert!(matches!(
        run_state(&env, "ta"),
        RunState::AwaitingInput { .. }
    ));
    // The form replaces the tool row: no "AskUserQuestion" tool row in the timeline.
    assert!(!items(&env, "ta").iter().any(
        |i| matches!(&i.kind, TurnItemKind::DynamicTool { name, .. } if name == "AskUserQuestion")
    ));

    // An incomplete form is refused before it reaches Claude.
    let mut partial = BTreeMap::new();
    partial.insert(
        "q1".to_string(),
        UserInputAnswer::Text("Passkeys (Recommended)".into()),
    );
    let refused = env.rt.dispatch(CommandEnvelope {
        idempotency_key: "partial".into(),
        command: OrchestrationCommand::RespondUserInput {
            thread_id: "ta".into(),
            request_id: req.clone(),
            answer: String::new(),
            attachments: vec![],
            answers: partial,
        },
    });
    assert!(refused.is_err(), "{refused:?}");
    assert!(cli_answer(&env.bin).is_none());

    let mut answers = BTreeMap::new();
    answers.insert(
        "q1".to_string(),
        UserInputAnswer::Text("Passkeys (Recommended)".into()),
    );
    answers.insert(
        "q2".to_string(),
        UserInputAnswer::Choices(vec!["iOS".into(), "macOS".into()]),
    );
    dispatch(
        &env.rt,
        "answer",
        OrchestrationCommand::RespondUserInput {
            thread_id: "ta".into(),
            request_id: req.clone(),
            answer: String::new(),
            attachments: vec![],
            answers: answers.clone(),
        },
    );
    let got = wait_for("CLI answer", || cli_answer(&env.bin)).await;
    assert_eq!(
        got,
        json!({
            "behavior": "allow",
            "toolUseID": "toolu_ask",
            "updatedInput": {
                "questions": fake_questions(),
                "answers": {
                    "Which sign-in method should the app use?": "Passkeys (Recommended)",
                    "Which platforms ship first?": "iOS, macOS"
                }
            }
        })
    );

    wait_for("turn end", || finished(&env, "ta").then_some(())).await;
    // The card keeps the answers for the read-only summary.
    let (_, kind) = card(&env, "ta").unwrap();
    let TurnItemKind::UserInputRequest {
        answer,
        answers: kept,
        ..
    } = kind
    else {
        unreachable!()
    };
    assert_eq!(kept, answers);
    assert_eq!(
        answer.as_deref(),
        Some(
            "Which sign-in method should the app use?\nPasskeys (Recommended)\n\nWhich platforms ship first?\niOS, macOS"
        )
    );
    assert!(items(&env, "ta").iter().any(|i| matches!(
        &i.kind,
        TurnItemKind::AssistantMessage { text, .. } if text == "Thanks."
    )));
    // A second answer to the same card is refused.
    let again = env.rt.dispatch(CommandEnvelope {
        idempotency_key: "again".into(),
        command: OrchestrationCommand::RespondUserInput {
            thread_id: "ta".into(),
            request_id: req,
            answer: String::new(),
            attachments: vec![],
            answers,
        },
    });
    assert!(again.is_err());
}

#[tokio::test]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn other_free_text_is_sent_as_the_answer() {
    let env = runtime();
    start(&env, "to", "Plan the sign-in work");
    let (req, _) = wait_for("question card", || card(&env, "to")).await;
    let mut answers = BTreeMap::new();
    answers.insert(
        "q1".to_string(),
        UserInputAnswer::Text("  Sign in with Apple  ".into()),
    );
    answers.insert(
        "q2".to_string(),
        UserInputAnswer::Choices(vec!["Web".into()]),
    );
    dispatch(
        &env.rt,
        "answer",
        OrchestrationCommand::RespondUserInput {
            thread_id: "to".into(),
            request_id: req,
            answer: String::new(),
            attachments: vec![],
            answers,
        },
    );
    let got = wait_for("CLI answer", || cli_answer(&env.bin)).await;
    assert_eq!(
        got["updatedInput"]["answers"],
        json!({
            "Which sign-in method should the app use?": "Sign in with Apple",
            "Which platforms ship first?": "Web"
        })
    );
    wait_for("turn end", || finished(&env, "to").then_some(())).await;
}

#[tokio::test]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn dismissing_the_form_tells_claude() {
    let env = runtime();
    start(&env, "td", "Plan the sign-in work");
    let (req, _) = wait_for("question card", || card(&env, "td")).await;
    dispatch(
        &env.rt,
        "dismiss",
        OrchestrationCommand::DismissUserInput {
            thread_id: "td".into(),
            request_id: req,
        },
    );
    let got = wait_for("CLI answer", || cli_answer(&env.bin)).await;
    assert_eq!(
        got,
        json!({
            "behavior": "deny",
            "toolUseID": "toolu_ask",
            "message": claude_questions::DISMISSED_MESSAGE
        })
    );
    wait_for("turn end", || finished(&env, "td").then_some(())).await;
    let (_, kind) = card(&env, "td").unwrap();
    assert!(matches!(
        kind,
        TurnItemKind::UserInputRequest { answer: Some(a), .. }
            if a == fondation_protocol::USER_INPUT_DISMISSED
    ));
}

#[tokio::test]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn a_question_the_cli_withdraws_closes_its_card() {
    let env = runtime();
    start(&env, "tw", "withdraw");
    wait_for("turn end", || finished(&env, "tw").then_some(())).await;
    let (_, kind) = wait_for("closed card", || {
        card(&env, "tw").filter(|(_, k)| {
            matches!(
                k,
                TurnItemKind::UserInputRequest {
                    answer: Some(_),
                    ..
                }
            )
        })
    })
    .await;
    assert!(matches!(
        kind,
        TurnItemKind::UserInputRequest { answer: Some(a), .. } if a == USER_INPUT_CLOSED
    ));
    assert!(cli_answer(&env.bin).is_none());
}
