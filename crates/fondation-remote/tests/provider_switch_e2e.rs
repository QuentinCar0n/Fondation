//! End to end, fake CLIs: switching provider on an existing thread.
//!
//! Two Claude accounts (`claude-a`, `claude-b`, each with its own CLAUDE_CONFIG_DIR) and a Codex.
//! The fake `claude` hangs when asked to resume a session made under another account, which is
//! what made a switched thread sit on "Working" with no output. A switch must:
//! - start a fresh session on the new provider (no `--resume` of the old account's session),
//! - hand the conversation so far to the new provider in the prompt,
//! - show the handoff inline,
//! - when picked while a turn runs, wait for that turn and then run on the new provider.
// The fake CLIs are `#!/usr/bin/env python3` scripts: on Windows their tests are
// ignored until the daemon resolves them through a `.cmd` wrapper (Task 8).

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

use fondation_auth::{AssetStore, HostIdentity};
use fondation_protocol::{
    CommandEnvelope, InteractionMode, OrchestrationCommand, RunState, RuntimeMode, TurnItem,
    TurnItemKind,
};
use fondation_providers::{ClaudeCliAdapter, CodexAppServerAdapter, ProviderRegistry};
use fondation_remote::FondationRuntime;
use fondation_store::FondationStore;
use serde_json::Value;

/// Fake `claude`: session id named after its account folder; resuming another account's session
/// hangs (a real CLI fails or waits there). Logs account, argv and prompt as one JSON line.
const FAKE_CLAUDE: &str = r#"#!/usr/bin/env python3
import json, os, sys, time
here = os.path.dirname(os.path.abspath(__file__))
args = sys.argv[1:]
if args == ["--version"]:
    print("2.1.346 (Claude Code)"); sys.exit(0)
prompt = ""
if "--input-format" in args:
    try:
        prompt = json.loads(sys.stdin.readline())["message"]["content"]
    except Exception:
        pass
acct = os.path.basename(os.environ.get("CLAUDE_CONFIG_DIR", "none"))
with open(os.path.join(here, "claude.log"), "a") as log:
    log.write(json.dumps({"account": acct, "args": args, "prompt": prompt}) + "\n")
sid = "sid-" + acct
if "--resume" in args:
    asked = args[args.index("--resume") + 1]
    if asked != sid:
        time.sleep(600)
if "slow job" in prompt:
    time.sleep(2)
print(json.dumps({"type": "system", "subtype": "init", "session_id": sid}))
print(json.dumps({"type": "assistant", "session_id": sid,
    "message": {"content": [{"type": "text", "text": "reply from " + acct}]}}))
print(json.dumps({"type": "result", "subtype": "success", "session_id": sid, "result": "reply from " + acct}))
"#;

/// Fake `codex app-server`: logs the `turn/start` prompt, answers one line.
const FAKE_CODEX: &str = r#"#!/usr/bin/env python3
import json, os, sys
here = os.path.dirname(os.path.abspath(__file__))
def send(o):
    sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
for line in sys.stdin:
    try:
        m = json.loads(line)
    except Exception:
        continue
    if m.get("id") == 1:
        send({"jsonrpc": "2.0", "id": 1, "result": {}})
    elif m.get("method") == "thread/start":
        send({"jsonrpc": "2.0", "id": 2, "result": {"thread": {"id": "cx-1"}}})
    elif m.get("method") == "turn/start":
        with open(os.path.join(here, "codex.log"), "a") as log:
            log.write(json.dumps({"prompt": m["params"]["input"][0]["text"]}) + "\n")
        send({"jsonrpc": "2.0", "id": 3, "result": {"turn": {"id": "u1", "status": "inProgress"}}})
        send({"jsonrpc": "2.0", "method": "item/agentMessage/delta",
              "params": {"threadId": "cx-1", "turnId": "u1", "itemId": "m1", "delta": "reply from codex"}})
        send({"jsonrpc": "2.0", "method": "turn/completed",
              "params": {"threadId": "cx-1", "turn": {"id": "u1", "status": "completed", "error": None, "items": []}}})
"#;

fn script(dir: &Path, name: &str, body: &str) -> PathBuf {
    let p = dir.join(name);
    std::fs::write(&p, body).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    p
}

struct Env {
    rt: Arc<FondationRuntime>,
    bin: PathBuf,
    _dir: tempfile::TempDir,
    work: PathBuf,
}

fn runtime() -> Env {
    let dir = tempfile::tempdir().unwrap();
    let bin = dir.path().join("bin");
    let work = dir.path().join("work");
    std::fs::create_dir_all(&bin).unwrap();
    std::fs::create_dir_all(&work).unwrap();
    let claude = script(&bin, "claude", FAKE_CLAUDE);
    let codex = script(&bin, "codex", FAKE_CODEX);
    let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(&dir.path().join("data")).unwrap());
    let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
    let reg = Arc::new(ProviderRegistry::default());
    for acct in ["a", "b"] {
        let cfg = dir.path().join(format!("acct-{acct}"));
        std::fs::create_dir_all(&cfg).unwrap();
        reg.register(Arc::new(
            ClaudeCliAdapter::new(format!("claude-{acct}"), Some(claude.clone()))
                .with_config_dir_from_args(&[format!("CLAUDE_CONFIG_DIR={}", cfg.display())]),
        ));
    }
    reg.register(Arc::new(CodexAppServerAdapter::new(
        "codex-default",
        Some(codex),
    )));
    let rt = FondationRuntime::new(id, store, assets, reg, 0);
    Env {
        rt,
        bin,
        _dir: dir,
        work,
    }
}

fn dispatch(rt: &Arc<FondationRuntime>, key: &str, command: OrchestrationCommand) {
    rt.dispatch(CommandEnvelope {
        idempotency_key: key.into(),
        command,
    })
    .unwrap();
}

fn setup(env: &Env, tid: &str) {
    dispatch(
        &env.rt,
        &format!("p_{tid}"),
        OrchestrationCommand::CreateProject {
            project_id: format!("p_{tid}"),
            name: "Switch".into(),
            root_path: env.work.display().to_string(),
        },
    );
    dispatch(
        &env.rt,
        &format!("t_{tid}"),
        OrchestrationCommand::CreateThread {
            thread_id: tid.into(),
            project_id: format!("p_{tid}"),
            title: "Switch".into(),
            provider_instance_id: "claude-a".into(),
            model_id: Some("claude-haiku-5-5".into()),
            runtime_mode: RuntimeMode::FullAccess,
            interaction_mode: InteractionMode::Default,
            use_worktree: false,
            base_branch: None,
            parent_thread_id: None,
            link_origin: None,
            is_side_chat: false,
        },
    );
}

fn send(rt: &Arc<FondationRuntime>, tid: &str, run: &str, text: &str, provider: Option<&str>) {
    dispatch(
        rt,
        &format!("s_{run}"),
        OrchestrationCommand::SendTurn {
            sender: None,
            model_options: None,
            thread_id: tid.into(),
            run_id: run.into(),
            text: text.into(),
            attachments: vec![],
            model_id: None,
            provider_instance_id: provider.map(String::from),
            runtime_mode: None,
            interaction_mode: None,
        },
    );
}

async fn wait_completed(rt: &Arc<FondationRuntime>, tid: &str, run: &str) {
    let deadline = Instant::now() + Duration::from_secs(20);
    loop {
        let st = rt.store.load_orchestrator_state().unwrap();
        match &st.threads[tid].run_state {
            RunState::Completed { run_id, .. } if run_id == run => return,
            RunState::Failed { message, .. } => panic!("turn failed: {message}"),
            other => {
                assert!(Instant::now() < deadline, "{run} still {other:?}");
            }
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

fn items(rt: &Arc<FondationRuntime>, tid: &str) -> Vec<TurnItem> {
    rt.store.get_thread_page(tid, None, 500).unwrap().items
}

fn replies(rt: &Arc<FondationRuntime>, tid: &str) -> Vec<String> {
    items(rt, tid)
        .into_iter()
        .filter_map(|i| match i.kind {
            TurnItemKind::AssistantMessage { text, .. } => Some(text),
            _ => None,
        })
        .collect()
}

fn handoffs(rt: &Arc<FondationRuntime>, tid: &str) -> Vec<(String, String)> {
    items(rt, tid)
        .into_iter()
        .filter_map(|i| match i.kind {
            TurnItemKind::Handoff {
                from_provider,
                to_provider,
                ..
            } if from_provider != to_provider => Some((from_provider, to_provider)),
            _ => None,
        })
        .collect()
}

fn log(bin: &Path, name: &str) -> Vec<Value> {
    std::fs::read_to_string(bin.join(name))
        .unwrap_or_default()
        .lines()
        .map(|l| serde_json::from_str(l).unwrap())
        .collect()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn switch_between_claude_accounts_then_to_codex_hands_off_the_conversation() {
    let env = runtime();
    let rt = &env.rt;
    setup(&env, "t1");

    send(rt, "t1", "r1", "Remember the word pelican.", None);
    wait_completed(rt, "t1", "r1").await;

    // Claude account A to account B: fresh session under B, conversation handed over.
    send(rt, "t1", "r2", "Which word?", Some("claude-b"));
    wait_completed(rt, "t1", "r2").await;
    let calls = log(&env.bin, "claude.log");
    let b = calls.last().unwrap();
    assert_eq!(b["account"], "acct-b");
    let args: Vec<&str> = b["args"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(Value::as_str)
        .collect();
    assert!(
        !args.contains(&"--resume"),
        "account A's session is never resumed under B: {args:?}"
    );
    let prompt = b["prompt"].as_str().unwrap();
    assert!(
        prompt.starts_with("Portable context handoff from claude-a to claude-b"),
        "{prompt}"
    );
    assert!(
        prompt.contains("User: Remember the word pelican."),
        "{prompt}"
    );
    assert!(prompt.contains("Assistant: reply from acct-a"), "{prompt}");
    assert!(prompt.ends_with("Which word?"), "{prompt}");
    assert_eq!(
        replies(rt, "t1"),
        vec!["reply from acct-a", "reply from acct-b"]
    );
    assert_eq!(
        handoffs(rt, "t1"),
        vec![("claude-a".to_string(), "claude-b".to_string())]
    );
    let st = rt.store.load_orchestrator_state().unwrap();
    assert_eq!(st.threads["t1"].provider_instance_id, "claude-b");
    assert_eq!(
        st.threads["t1"].provider_session_id.as_deref(),
        Some("sid-acct-b")
    );

    // Claude to Codex: Codex gets the whole conversation too.
    send(rt, "t1", "r3", "And now?", Some("codex-default"));
    wait_completed(rt, "t1", "r3").await;
    let cx = log(&env.bin, "codex.log");
    let prompt = cx.last().unwrap()["prompt"].as_str().unwrap().to_string();
    assert!(prompt.starts_with("Portable context handoff from claude-b to codex-default"));
    assert!(prompt.contains("User: Remember the word pelican."));
    assert!(prompt.contains("Assistant: reply from acct-b"));
    assert!(prompt.ends_with("And now?"));
    assert_eq!(replies(rt, "t1").last().unwrap(), "reply from codex");
    assert_eq!(handoffs(rt, "t1").len(), 2);
}

/// The reported bug: provider picked while a turn runs, then sent. It waits for the running turn,
/// then runs on the picked provider with the handoff instead of being lost.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn provider_switch_sent_while_a_turn_runs_starts_after_it_on_the_new_provider() {
    let env = runtime();
    let rt = &env.rt;
    setup(&env, "t2");

    send(rt, "t2", "r1", "Start the slow job.", None);
    // Wait until the slow turn really runs, then switch.
    let deadline = Instant::now() + Duration::from_secs(10);
    while !log(&env.bin, "claude.log")
        .iter()
        .any(|c| c["prompt"].as_str().unwrap_or("").contains("slow job"))
    {
        assert!(Instant::now() < deadline, "slow turn never started");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    send(rt, "t2", "r2", "Continue there.", Some("claude-b"));
    let st = rt.store.load_orchestrator_state().unwrap();
    assert_eq!(st.threads["t2"].queued_turns, 1, "queued, not lost");
    assert_eq!(st.threads["t2"].provider_instance_id, "claude-a");

    wait_completed(rt, "t2", "r2").await;
    let calls = log(&env.bin, "claude.log");
    let b = calls.last().unwrap();
    assert_eq!(b["account"], "acct-b");
    let prompt = b["prompt"].as_str().unwrap();
    assert!(prompt.contains("User: Start the slow job."), "{prompt}");
    assert!(prompt.contains("Assistant: reply from acct-a"), "{prompt}");
    assert!(prompt.ends_with("Continue there."), "{prompt}");
    assert_eq!(
        handoffs(rt, "t2"),
        vec![("claude-a".to_string(), "claude-b".to_string())]
    );
}

/// Switch from the thread settings (`update_thread`), then a plain send: the session of account A
/// is dropped, the next turn runs on B with the conversation.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn update_thread_switch_then_send_runs_fresh_on_the_new_account() {
    let env = runtime();
    let rt = &env.rt;
    setup(&env, "t3");
    send(rt, "t3", "r1", "Remember the word heron.", None);
    wait_completed(rt, "t3", "r1").await;

    dispatch(
        rt,
        "u_t3",
        OrchestrationCommand::UpdateThread {
            thread_id: "t3".into(),
            title: None,
            provider_instance_id: Some("claude-b".into()),
            model_id: None,
            runtime_mode: None,
            interaction_mode: None,
            pinned: None,
            group_name: None,
            project_id: None,
        },
    );
    assert_eq!(handoffs(rt, "t3").len(), 1, "switch shown inline at once");

    send(rt, "t3", "r2", "Which word?", None);
    wait_completed(rt, "t3", "r2").await;
    let calls = log(&env.bin, "claude.log");
    let b = calls.last().unwrap();
    assert_eq!(b["account"], "acct-b");
    assert!(
        !b["args"]
            .as_array()
            .unwrap()
            .iter()
            .any(|a| a == "--resume")
    );
    let prompt = b["prompt"].as_str().unwrap();
    assert!(
        prompt.contains("User: Remember the word heron."),
        "{prompt}"
    );
    assert!(prompt.ends_with("Which word?"), "{prompt}");
}
