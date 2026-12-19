//! End to end, replay provider: a turn that reports tokens (`/tokens`) lands in the usage
//! ledger, `GET /api/usage` counts it, and deleting the thread (then its project) keeps the
//! totals. The deleted thread shows as "Deleted conversation". No real provider runs.

use std::sync::Arc;
use std::time::{Duration, Instant};

use fondation_auth::{AssetStore, HostIdentity};
use fondation_protocol::{CommandEnvelope, InteractionMode, OrchestrationCommand, RuntimeMode};
use fondation_providers::{ProviderRegistry, ReplayAdapter};
use fondation_remote::{FondationRuntime, build_router};
use fondation_store::FondationStore;
use fondation_usage::UsageLedger;
use serde_json::Value;
use tokio::net::TcpListener;

async fn server() -> (String, tempfile::TempDir, Arc<FondationRuntime>) {
    let dir = tempfile::tempdir().unwrap();
    let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(dir.path()).unwrap());
    let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
    let reg = Arc::new(ProviderRegistry::default());
    reg.register(Arc::new(ReplayAdapter::new("replay")));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let rt = FondationRuntime::new(id, store, assets, reg, port);
    let app = build_router(Arc::clone(&rt));
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    (format!("http://127.0.0.1:{port}"), dir, rt)
}

fn dispatch(rt: &Arc<FondationRuntime>, key: &str, command: OrchestrationCommand) {
    rt.dispatch(CommandEnvelope {
        idempotency_key: key.into(),
        command,
    })
    .unwrap();
}

async fn wait_for<T>(mut f: impl FnMut() -> Option<T>) -> T {
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        if let Some(v) = f() {
            return v;
        }
        assert!(Instant::now() < deadline, "condition not met in 10 s");
        tokio::time::sleep(Duration::from_millis(30)).await;
    }
}

async fn usage(base: &str) -> Value {
    reqwest::Client::new()
        .get(format!("{base}/api/usage?days=7"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap()
}

#[tokio::test]
async fn replayed_turn_tokens_survive_thread_and_project_delete() {
    let (base, dir, rt) = server().await;
    dispatch(
        &rt,
        "p",
        OrchestrationCommand::CreateProject {
            project_id: "pu".into(),
            name: "Usage".into(),
            root_path: dir.path().display().to_string(),
        },
    );
    dispatch(
        &rt,
        "t",
        OrchestrationCommand::CreateThread {
            thread_id: "tu".into(),
            project_id: "pu".into(),
            title: "Ledger".into(),
            provider_instance_id: "replay".into(),
            model_id: Some("replay-v1".into()),
            runtime_mode: RuntimeMode::Auto,
            interaction_mode: InteractionMode::Default,
            use_worktree: false,
            base_branch: None,
            parent_thread_id: None,
            link_origin: None,
            is_side_chat: false,
        },
    );
    dispatch(
        &rt,
        "r1",
        OrchestrationCommand::SendTurn {
            sender: None,
            model_options: None,
            thread_id: "tu".into(),
            run_id: "r1".into(),
            text: "Count this turn /tokens".into(),
            attachments: vec![],
            model_id: None,
            provider_instance_id: None,
            runtime_mode: None,
            interaction_mode: None,
        },
    );
    let row = wait_for(|| {
        rt.store
            .ledger_row("r1")
            .unwrap()
            .filter(|r| r.status == "completed" && r.input_tokens > 0)
    })
    .await;
    assert_eq!(row.thread_id, "tu");
    assert_eq!(row.project_id.as_deref(), Some("pu"));
    assert_eq!(row.provider_instance_id, "replay");
    assert_eq!(row.model.as_deref(), Some("claude-sonnet-4-5"));
    assert_eq!(
        (
            row.input_tokens,
            row.output_tokens,
            row.cache_read_tokens,
            row.cache_write_tokens
        ),
        (1_200, 340, 8_000, 500)
    );

    let before = usage(&base).await;
    assert_eq!(before["totals"]["runs"], 1, "{before}");
    assert_eq!(before["totals"]["input_tokens"], 1_200, "{before}");
    assert!(before["totals"]["cost_usd"].as_f64().unwrap() > 0.0);
    let thread = &before["by_thread"][0];
    assert_eq!(thread["title"], "Ledger");
    assert_eq!(thread["deleted"], false);

    dispatch(
        &rt,
        "del_t",
        OrchestrationCommand::DeleteThread {
            thread_id: "tu".into(),
        },
    );
    dispatch(
        &rt,
        "del_p",
        OrchestrationCommand::DeleteProject {
            project_id: "pu".into(),
        },
    );
    assert!(
        rt.store
            .load_orchestrator_state()
            .unwrap()
            .threads
            .is_empty()
    );

    let after = usage(&base).await;
    assert_eq!(after["totals"], before["totals"], "{after}");
    assert_eq!(after["by_model"], before["by_model"]);
    let thread = &after["by_thread"][0];
    assert_eq!(thread["title"], "Deleted conversation");
    assert_eq!(thread["deleted"], true);
    assert_eq!(thread["input_tokens"], 1_200);
    assert_eq!(after["by_project"][0]["name"], "Deleted project");
}
