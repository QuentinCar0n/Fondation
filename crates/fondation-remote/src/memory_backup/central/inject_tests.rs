//! Injection at turn start and the agents' memory tools, on a real runtime.

use std::path::Path;
use std::sync::Arc;

use fondation_auth::{AssetStore, HostIdentity};
use fondation_memory::{Kind, NewMemory, Status};
use fondation_protocol::{CommandEnvelope, InteractionMode, OrchestrationCommand, RuntimeMode};
use fondation_providers::ProviderRegistry;
use fondation_store::FondationStore;
use serde_json::json;

use super::audience_tests::says;
use super::{inject, shared, tools};
use crate::FondationRuntime;

pub(super) fn runtime(dir: &Path) -> Arc<FondationRuntime> {
    let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(&dir.join("db")).unwrap());
    let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
    FondationRuntime::new(id, store, assets, Arc::new(ProviderRegistry::default()), 0)
}

pub(super) fn thread(rt: &Arc<FondationRuntime>, dir: &Path, project: &str, tid: &str) {
    let _ = rt.dispatch(CommandEnvelope {
        idempotency_key: format!("cp_{project}"),
        command: OrchestrationCommand::CreateProject {
            project_id: project.into(),
            name: project.into(),
            root_path: dir.to_string_lossy().into(),
        },
    });
    rt.dispatch(CommandEnvelope {
        idempotency_key: format!("ct_{tid}"),
        command: OrchestrationCommand::CreateThread {
            thread_id: tid.into(),
            project_id: project.into(),
            title: "t".into(),
            provider_instance_id: "replay".into(),
            model_id: None,
            runtime_mode: RuntimeMode::Auto,
            interaction_mode: InteractionMode::Default,
            use_worktree: false,
            base_branch: None,
            parent_thread_id: None,
            link_origin: None,
            is_side_chat: false,
        },
    })
    .unwrap();
}

#[tokio::test]
async fn turn_gets_its_project_and_user_memories_once_per_session() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    thread(&rt, dir.path(), "prj_a", "thr_a");
    thread(&rt, dir.path(), "prj_b", "thr_b");
    let c = shared(&rt).unwrap();
    c.write(
        NewMemory::new(
            "project:prj_a",
            Kind::Procedural,
            "Run the tests with cargo nextest.",
        )
        .subject("test command"),
    )
    .unwrap();
    c.write(
        NewMemory::new(
            "project:prj_b",
            Kind::Procedural,
            "Run the tests with pytest.",
        )
        .subject("test command"),
    )
    .unwrap();
    c.write(NewMemory::new("user", Kind::Semantic, "Answers in French.").pinned(true))
        .unwrap();
    c.write(
        NewMemory::new(
            "user",
            Kind::Semantic,
            "Prefers the tests to run in CI too.",
        )
        .source("thr_z")
        .status(Status::Pending),
    )
    .unwrap();
    let block = inject::for_turn(&rt, "thr_a", "how do I run the tests?", true).unwrap();
    assert!(block.contains("cargo nextest"), "{block}");
    assert!(block.contains("Answers in French."), "{block}");
    assert!(!block.contains("pytest"), "{block}");
    assert!(!block.contains("in CI too"), "pending stays out: {block}");
    // Same session, nothing new: no block. A fresh session gets it again.
    assert!(inject::for_turn(&rt, "thr_a", "how do I run the tests?", false).is_none());
    assert!(inject::for_turn(&rt, "thr_a", "tests again", true).is_some());
    let log = super::super::global(&rt).access_log();
    assert_eq!(log[0].tool, "memory_injected");
    // Off in settings: nothing.
    let mut cfg = c.config();
    cfg.inject = false;
    c.save_config(&cfg);
    assert!(inject::for_turn(&rt, "thr_b", "tests", true).is_none());
}

#[tokio::test]
async fn correction_from_another_provider_replaces_the_fact() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    thread(&rt, dir.path(), "prj_a", "thr_claude");
    thread(&rt, dir.path(), "prj_a", "thr_codex");
    thread(&rt, dir.path(), "prj_a", "thr_opencode");
    let remember = |tid: &str, text: &str| {
        says(&rt, tid, "Remember how we run the tests.");
        tools::run(
            &rt,
            tid,
            "memory_remember",
            &json!({ "text": text, "subject": "test command", "kind": "procedural" }),
        )
        .unwrap()
    };
    remember("thr_claude", "Run the tests with make test-a.");
    let r = remember("thr_codex", "Run the tests with make test-b.");
    assert!(r.contains("replaces"), "{r}");
    let block = inject::for_turn(&rt, "thr_opencode", "what is the test command?", true).unwrap();
    assert!(block.contains("make test-b"), "{block}");
    assert!(!block.contains("make test-a"), "{block}");
    let recalled = tools::run(
        &rt,
        "thr_opencode",
        "memory_recall",
        &json!({ "query": "test command" }),
    )
    .unwrap();
    assert!(recalled.contains("thr_codex"), "source shown: {recalled}");
    assert!(!recalled.contains("test-a"), "{recalled}");
}

#[tokio::test]
async fn tools_guard_scope_and_user_memories() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    thread(&rt, dir.path(), "prj_a", "thr_a");
    thread(&rt, dir.path(), "prj_b", "thr_b");
    let c = shared(&rt).unwrap();
    let mine = c
        .write(NewMemory::new("user", Kind::Semantic, "Name is Quentin."))
        .unwrap()
        .memory;
    assert!(tools::run(&rt, "thr_a", "memory_forget", &json!({ "id": mine.id })).is_err());
    let other = c
        .write(NewMemory::new("project:prj_b", Kind::Semantic, "B uses yarn.").source("thr_b"))
        .unwrap()
        .memory;
    assert!(tools::run(&rt, "thr_a", "memory_forget", &json!({ "id": other.id })).is_err());
    says(&rt, "thr_b", "Forget that we use yarn.");
    assert!(tools::run(&rt, "thr_b", "memory_forget", &json!({ "id": other.id })).is_ok());
    assert!(
        tools::run(
            &rt,
            "thr_a",
            "memory_remember",
            &json!({ "text": "Takes medication daily." })
        )
        .is_err()
    );
    assert!(
        tools::run(
            &rt,
            "thr_a",
            "memory_remember",
            &json!({ "text": "x", "scope": "agent" })
        )
        .is_err()
    );
}
