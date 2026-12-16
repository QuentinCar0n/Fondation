//! End to end, fake CLI: a provider that starts, binds its session and then never answers.
//! The turn must fail within the first-event limit with a failure row naming the account,
//! instead of showing "Working" forever. Own test binary: it sets the limit for the process.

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

fn dispatch(rt: &Arc<FondationRuntime>, key: &str, command: OrchestrationCommand) {
    rt.dispatch(CommandEnvelope {
        idempotency_key: key.into(),
        command,
    })
    .unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn silent_provider_turn_fails_with_a_reason_instead_of_working_forever() {
    // SAFETY: set before any thread of this test binary reads it.
    unsafe { std::env::set_var("FONDATION_FIRST_EVENT_TIMEOUT_SECS", "2") };

    let dir = tempfile::tempdir().unwrap();
    let bin: PathBuf = dir.path().join("claude");
    std::fs::write(&bin, SILENT_CLAUDE).unwrap();
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(&bin, std::fs::Permissions::from_mode(0o755)).unwrap();
    let work = dir.path().join("work");
    std::fs::create_dir_all(&work).unwrap();

    let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(&dir.path().join("data")).unwrap());
    store
        .upsert_provider_config(
            &ProviderInstanceConfig {
                instance_id: "claude-ska".into(),
                label: "Claude SKA".into(),
                driver_kind: "claude".into(),
                // The runtime builds the adapter from this config: without the path it would run
                // whatever `claude` is on PATH (none on CI, a real signed-in one on a dev Mac).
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
    reg.register(Arc::new(ClaudeCliAdapter::new("claude-ska", Some(bin))));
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
            provider_instance_id: "claude-ska".into(),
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
    assert!(message.contains("No response from Claude SKA"), "{message}");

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
