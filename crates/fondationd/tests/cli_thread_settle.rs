//! `fondationd thread settle <id>` runs the real binary. A refused settle prints the daemon's
//! message on stderr and exits 1; it never panics.

use std::path::Path;
use std::process::{Command, Output};
use std::sync::Arc;

use fondation_auth::{AssetStore, HostIdentity};
use fondation_protocol::{CommandEnvelope, InteractionMode, OrchestrationCommand, RuntimeMode};
use fondation_providers::ProviderRegistry;
use fondation_remote::FondationRuntime;
use fondation_store::FondationStore;

/// The data directory layout of `init_runtime`, with a thread `tid` in project `project_id`.
/// Seeded through the bots runtime path, the only one allowed to make a bot's project.
fn seed_thread(dir: &Path, project_id: &str, tid: &str, link_origin: Option<&str>) {
    let id = HostIdentity::load_or_create(&dir.join("identity.json")).unwrap();
    let store = Arc::new(FondationStore::open(dir).unwrap());
    let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
    let rt = FondationRuntime::new(id, store, assets, Arc::new(ProviderRegistry::default()), 0);
    rt.dispatch_bot_runtime(CommandEnvelope {
        idempotency_key: format!("cp_{tid}"),
        command: OrchestrationCommand::CreateProject {
            project_id: project_id.into(),
            name: "p".into(),
            root_path: dir.to_string_lossy().into(),
        },
    })
    .unwrap();
    rt.dispatch_bot_runtime(CommandEnvelope {
        idempotency_key: format!("ct_{tid}"),
        command: OrchestrationCommand::CreateThread {
            thread_id: tid.into(),
            project_id: project_id.into(),
            title: "New thread".into(),
            provider_instance_id: "replay".into(),
            model_id: None,
            runtime_mode: RuntimeMode::Auto,
            interaction_mode: InteractionMode::Default,
            use_worktree: false,
            base_branch: None,
            parent_thread_id: None,
            link_origin: link_origin.map(str::to_string),
            is_side_chat: false,
        },
    })
    .unwrap();
}

fn settle(dir: &Path, tid: &str) -> Output {
    Command::new(env!("CARGO_BIN_EXE_fondationd"))
        .arg("--data-dir")
        .arg(dir)
        .args(["thread", "settle", tid])
        .env("HOME", dir)
        .env("FONDATION_MODEL_MANIFEST_REFRESH", "0")
        .output()
        .expect("run fondationd")
}

#[test]
fn settle_of_a_bot_home_thread_prints_the_refusal_and_exits_1() {
    let dir = tempfile::tempdir().unwrap();
    seed_thread(dir.path(), "prj_bot_x", "thr_home", Some("bot:bot_x"));
    seed_thread(dir.path(), "prj_plain", "thr_plain", None);

    let out = settle(dir.path(), "thr_home");
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert_eq!(out.status.code(), Some(1), "stderr: {stderr}");
    assert!(
        stderr
            .contains("A bot's home thread cannot be settled or archived. Delete the bot instead."),
        "{stderr}"
    );
    assert!(!stderr.contains("panicked"), "{stderr}");
    assert!(!String::from_utf8_lossy(&out.stdout).contains("Settled"));

    let out = settle(dir.path(), "thr_missing");
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert_eq!(out.status.code(), Some(1), "stderr: {stderr}");
    assert!(
        stderr.contains("thr_missing") && !stderr.contains("panicked"),
        "{stderr}"
    );

    let out = settle(dir.path(), "thr_plain");
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    assert!(String::from_utf8_lossy(&out.stdout).contains("Settled thr_plain"));
}
