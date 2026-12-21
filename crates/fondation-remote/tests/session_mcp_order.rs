//! Plan task 1.7c: the Fondation MCP servers a turn gets keep their order while the thread
//! cluster moves to `fondation-runtime` and the servers come from session MCP providers.
//! Characterization test, recorded before the move: a recording agent captures the
//! `session_mcp` of a real turn, through the real turn path of the runtime.
//!
//! `FONDATION_RECORD_FIXTURES=1` re-records `tests/fixtures/session_mcp_order.json`.

use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use fondation_auth::{AssetStore, HostIdentity};
use fondation_protocol::{
    CommandEnvelope, InteractionMode, ModelDescriptor, OrchestrationCommand, ProviderCapabilities,
    RuntimeMode,
};
use fondation_providers::{
    ProviderAdapter, ProviderError, ProviderEvent, ProviderRegistry, ReplayAdapter, TurnRequest,
};
use fondation_remote::{FondationRuntime, build_router};
use fondation_store::FondationStore;
use parking_lot::Mutex;
use serde_json::{Value, json};
use tokio::net::TcpListener;
use tokio::sync::mpsc;

/// The replay agent, recording each turn's session MCP (server names, then notes).
struct Recorder {
    inner: ReplayAdapter,
    seen: Arc<Mutex<Vec<Value>>>,
}

#[async_trait]
impl ProviderAdapter for Recorder {
    fn instance_id(&self) -> &str {
        self.inner.instance_id()
    }
    fn label(&self) -> &str {
        self.inner.label()
    }
    fn driver_kind(&self) -> &str {
        self.inner.driver_kind()
    }
    fn default_model(&self) -> Option<String> {
        self.inner.default_model()
    }
    fn models(&self) -> Vec<ModelDescriptor> {
        self.inner.models()
    }
    fn capabilities(&self) -> ProviderCapabilities {
        self.inner.capabilities()
    }
    async fn health_check(&self) -> (bool, Option<String>) {
        (true, None)
    }
    async fn run_turn(
        &self,
        req: TurnRequest,
        tx: mpsc::Sender<ProviderEvent>,
    ) -> Result<(), ProviderError> {
        let servers: Vec<&str> = req
            .session_mcp
            .servers
            .iter()
            .map(|s| s.name.as_str())
            .collect();
        self.seen.lock().push(json!({
            "servers": servers,
            "notes": req.session_mcp.notes.len(),
            "primary_mcp": req.mcp_endpoint_url.is_some(),
        }));
        self.inner.run_turn(req, tx).await
    }
    async fn cancel_turn(&self, thread_id: &str) -> Result<(), ProviderError> {
        self.inner.cancel_turn(thread_id).await
    }
}

/// Fake `simctl` (no simulators) and no Android SDK, as device_mcp_injection.rs: the device
/// server joins the session without touching real device tools.
fn hermetic_devices(dir: &Path) {
    let simctl = dir.join("fake-simctl");
    std::fs::write(&simctl, "#!/bin/sh\necho '{\"devices\":{}}'\n").unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&simctl, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    let home = dir.join("home");
    std::fs::create_dir_all(&home).unwrap();
    // SAFETY: the only test of this binary, before the runtime or any reader thread starts.
    unsafe {
        std::env::set_var("FONDATION_SIMCTL", &simctl);
        std::env::set_var("HOME", home);
        std::env::remove_var("ANDROID_HOME");
        std::env::remove_var("ANDROID_SDK_ROOT");
    }
}

fn dispatch(rt: &Arc<FondationRuntime>, key: &str, command: OrchestrationCommand) {
    rt.dispatch(CommandEnvelope {
        idempotency_key: key.into(),
        command,
    })
    .unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn session_mcp_order_is_unchanged() {
    let dir = tempfile::tempdir().unwrap();
    hermetic_devices(dir.path());
    let seen = Arc::new(Mutex::new(Vec::new()));
    let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(dir.path()).unwrap());
    let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
    let reg = Arc::new(ProviderRegistry::default());
    reg.register(Arc::new(Recorder {
        inner: ReplayAdapter::new("rec"),
        seen: Arc::clone(&seen),
    }));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let rt = FondationRuntime::new(id, store, assets, reg, port);
    let app = build_router(Arc::clone(&rt));
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });

    let root = dir.path().join("proj");
    std::fs::create_dir_all(&root).unwrap();
    dispatch(
        &rt,
        "p",
        OrchestrationCommand::CreateProject {
            project_id: "p_s".into(),
            name: "S".into(),
            root_path: root.display().to_string(),
        },
    );
    dispatch(
        &rt,
        "t",
        OrchestrationCommand::CreateThread {
            thread_id: "t_s".into(),
            project_id: "p_s".into(),
            title: "Session".into(),
            provider_instance_id: "rec".into(),
            model_id: None,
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
        "send",
        OrchestrationCommand::SendTurn {
            sender: None,
            model_options: None,
            thread_id: "t_s".into(),
            run_id: "run_s1".into(),
            text: "hello".into(),
            attachments: vec![],
            model_id: None,
            provider_instance_id: None,
            runtime_mode: None,
            interaction_mode: None,
        },
    );
    let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
    while seen.lock().is_empty() {
        assert!(
            tokio::time::Instant::now() < deadline,
            "no turn reached the agent"
        );
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let got = json!({ "normal_thread_defaults": seen.lock()[0].clone() });

    let fixture = concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/tests/fixtures/session_mcp_order.json"
    );
    if std::env::var("FONDATION_RECORD_FIXTURES").is_ok_and(|v| v == "1") {
        std::fs::write(fixture, serde_json::to_string_pretty(&got).unwrap() + "\n").unwrap();
        return;
    }
    #[allow(unused_mut)]
    let mut want: Value = serde_json::from_str(&std::fs::read_to_string(fixture).unwrap()).unwrap();
    // The fixture is the Unix session. Windows has no device server (nor its note).
    #[cfg(not(unix))]
    {
        let d = &mut want["normal_thread_defaults"];
        d["servers"]
            .as_array_mut()
            .unwrap()
            .retain(|s| s != "fondation-devices");
        d["notes"] = json!(d["notes"].as_u64().unwrap() - 1);
    }
    assert_eq!(got, want);
}
