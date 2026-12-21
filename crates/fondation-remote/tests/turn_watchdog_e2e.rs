//! End to end, fake CLI: a provider that starts, binds its session and then never answers.
//! The turn must fail within the first-event limit with a failure row naming the account,
//! instead of showing "Working" forever. Own test binary: it sets the limit for the process.
// The fake agents are `#!/usr/bin/env python3` scripts: on Windows their tests are
// ignored until the daemon resolves them through a `.cmd` wrapper (Task 8).

use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, Instant};

use fondation_auth::{AssetStore, HostIdentity};
use fondation_protocol::{
    CommandEnvelope, InteractionMode, OrchestrationCommand, ProviderInstanceConfig, RunState,
    RuntimeMode, TurnItemKind,
};
use fondation_providers::{ClaudeCliAdapter, ProviderRegistry};
use fondation_remote::FondationRuntime;
use fondation_store::FondationStore;

/// Fake `claude`: binds its session, then hangs.
const SILENT_CLAUDE: &str = r#"#!/usr/bin/env python3
import json, sys, time
if sys.argv[1:] == ["--version"]:
    print("2.1.346 (Claude Code)"); sys.exit(0)
print(json.dumps({"type": "system", "subtype": "init", "session_id": "sid-silent"})); sys.stdout.flush()
time.sleep(600)
"#;

/// Fake `claude`: a SessionStart hook that runs past the limit, then the reply, then a Stop hook
/// (pilot 2026-12-16: a 105 s hook under a 60 s limit, scaled down).
const SLOW_HOOK_CLAUDE: &str = r#"#!/usr/bin/env python3
import json, sys, time
if sys.argv[1:] == ["--version"]:
    print("2.1.346 (Claude Code)"); sys.exit(0)
assert "--include-hook-events" in sys.argv, sys.argv
def out(v):
    print(json.dumps(v)); sys.stdout.flush()
sys.stdin.readline()
out({"type": "system", "subtype": "hook_started", "hook_id": "h1", "hook_event": "SessionStart", "session_id": "sid-hook"})
time.sleep(3.5)
out({"type": "system", "subtype": "hook_response", "hook_id": "h1", "hook_event": "SessionStart", "session_id": "sid-hook"})
out({"type": "system", "subtype": "init", "session_id": "sid-hook"})
time.sleep(1)
out({"type": "assistant", "session_id": "sid-hook", "message": {"content": [{"type": "text", "text": "done"}]}})
out({"type": "system", "subtype": "hook_started", "hook_id": "h2", "hook_event": "Stop", "session_id": "sid-hook"})
time.sleep(0.5)
out({"type": "system", "subtype": "hook_response", "hook_id": "h2", "hook_event": "Stop", "session_id": "sid-hook"})
out({"type": "result", "subtype": "success", "is_error": False, "result": "done", "session_id": "sid-hook"})
"#;

fn dispatch(rt: &Arc<FondationRuntime>, key: &str, command: OrchestrationCommand) {
    rt.dispatch(CommandEnvelope {
        idempotency_key: key.into(),
        command,
    })
    .unwrap();
}

/// A runtime with project "p" and thread "t" on the fake CLI `script`, turn "r1" sent.
fn start_turn(dir: &tempfile::TempDir, script: &str) -> (Arc<FondationRuntime>, Instant) {
    // SAFETY: every test of this binary sets the same value before its runtime starts.
    unsafe { std::env::set_var("FONDATION_FIRST_EVENT_TIMEOUT_SECS", "2") };
    let bin: PathBuf = dir.path().join("claude");
    std::fs::write(&bin, script).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&bin, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    let work = dir.path().join("work");
    std::fs::create_dir_all(&work).unwrap();

    let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(&dir.path().join("data")).unwrap());
    store
        .upsert_provider_config(
            &ProviderInstanceConfig {
                instance_id: "claude-personal".into(),
                label: "Claude Personal".into(),
                driver_kind: "claude".into(),
                // The runtime builds its adapters from these configs: without the path it would
                // start the real `claude` on PATH.
                binary_path: Some(bin.display().to_string()),
                args: vec![],
                default_model: None,
                enabled: true,
                appearance: Default::default(),
            },
            0,
        )
        .unwrap();
    let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
    let reg = Arc::new(ProviderRegistry::default());
    reg.register(Arc::new(ClaudeCliAdapter::new(
        "claude-personal",
        Some(bin),
    )));
    let rt = FondationRuntime::new(id, store, assets, reg, 0);

    dispatch(
        &rt,
        "p",
        OrchestrationCommand::CreateProject {
            project_id: "p".into(),
            name: "Silent".into(),
            root_path: work.display().to_string(),
        },
    );
    dispatch(
        &rt,
        "t",
        OrchestrationCommand::CreateThread {
            thread_id: "t".into(),
            project_id: "p".into(),
            title: "Silent".into(),
            provider_instance_id: "claude-personal".into(),
            model_id: None,
            runtime_mode: RuntimeMode::FullAccess,
            interaction_mode: InteractionMode::Default,
            use_worktree: false,
            base_branch: None,
            parent_thread_id: None,
            link_origin: None,
            is_side_chat: false,
        },
    );
    let sent = Instant::now();
    dispatch(
        &rt,
        "s",
        OrchestrationCommand::SendTurn {
            sender: None,
            model_options: None,
            thread_id: "t".into(),
            run_id: "r1".into(),
            text: "hello".into(),
            attachments: vec![],
            model_id: None,
            provider_instance_id: None,
            runtime_mode: None,
            interaction_mode: None,
        },
    );
    (rt, sent)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn silent_provider_turn_fails_with_a_reason_instead_of_working_forever() {
    let dir = tempfile::tempdir().unwrap();
    let (rt, sent) = start_turn(&dir, SILENT_CLAUDE);

    let (code, message) = loop {
        let st = rt.store.load_orchestrator_state().unwrap();
        if let RunState::Failed { code, message, .. } = &st.threads["t"].run_state {
            break (code.clone(), message.clone());
        }
        assert!(
            sent.elapsed() < Duration::from_secs(15),
            "still {:?}",
            st.threads["t"].run_state
        );
        tokio::time::sleep(Duration::from_millis(50)).await;
    };
    assert!(
        sent.elapsed() >= Duration::from_secs(2),
        "not before the limit: {code}: {message}"
    );
    assert_eq!(code, "provider_no_output");
    assert!(
        message.contains("No response from Claude Personal"),
        "{message}"
    );

    // One failure row, even after the stopped CLI exits.
    tokio::time::sleep(Duration::from_millis(800)).await;
    let errors = rt
        .store
        .get_thread_page("t", None, 100)
        .unwrap()
        .items
        .into_iter()
        .filter(|i| matches!(i.kind, TurnItemKind::Error { .. }))
        .count();
    assert_eq!(errors, 1);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[cfg_attr(windows, ignore = "Task 8: python shebang fakes need .cmd resolution")]
async fn a_hook_longer_than_the_limit_does_not_fail_the_turn() {
    let dir = tempfile::tempdir().unwrap();
    let (rt, sent) = start_turn(&dir, SLOW_HOOK_CLAUDE);

    let mut saw_stop_hook = false;
    loop {
        let st = rt.store.load_orchestrator_state().unwrap();
        match &st.threads["t"].run_state {
            RunState::Failed { code, message, .. } => panic!("failed: {code} {message}"),
            RunState::Starting { .. } | RunState::Running { .. } => {}
            _ => break,
        }
        saw_stop_hook |= fondation_remote::extension_status::statuses("t")
            .iter()
            .any(|s| s.text == "Running Stop hook");
        assert!(sent.elapsed() < Duration::from_secs(20), "turn never ended");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert!(sent.elapsed() >= Duration::from_secs(4), "hook did not run");
    assert!(saw_stop_hook, "the Stop hook was not shown while it ran");
    assert!(
        fondation_remote::extension_status::statuses("t").is_empty(),
        "the hook status must be gone once the turn ends"
    );
    let page = rt.store.get_thread_page("t", None, 100).unwrap();
    let texts: Vec<_> = page
        .items
        .iter()
        .filter_map(|i| match &i.kind {
            TurnItemKind::AssistantMessage { text, streaming } => Some((text.clone(), *streaming)),
            _ => None,
        })
        .collect();
    assert_eq!(texts, vec![("done".to_string(), false)]);
}
