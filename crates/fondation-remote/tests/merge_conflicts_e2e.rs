//! Résolution de conflits de bout en bout sur le vrai routeur, avec un vrai dépôt temporaire.

mod app_auth;

use std::path::Path;
use std::process::Command;
use std::sync::Arc;

use fondation_auth::{AssetStore, HostIdentity};
use fondation_protocol::{CommandEnvelope, InteractionMode, OrchestrationCommand, RuntimeMode};
use fondation_providers::{ProviderRegistry, ReplayAdapter};
use fondation_remote::{FondationRuntime, build_router};
use fondation_store::FondationStore;
use serde_json::{Value, json};
use tokio::net::TcpListener;

fn sh(dir: &Path, args: &[&str]) {
    let out = Command::new("git")
        .current_dir(dir)
        .args(args)
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "git {args:?}: {}",
        String::from_utf8_lossy(&out.stderr)
    );
}

#[tokio::test]
async fn conflicts_routes_merge_view_resolve_continue_and_abort() {
    let data = tempfile::tempdir().unwrap();
    let repo = tempfile::tempdir().unwrap();
    let p = repo.path();
    sh(p, &["init", "-q", "-b", "main"]);
    // LF files whatever the system `core.autocrlf` (Git for Windows installs `true`).
    sh(p, &["config", "core.autocrlf", "false"]);
    sh(p, &["config", "core.eol", "lf"]);
    sh(p, &["config", "user.name", "t"]);
    sh(p, &["config", "user.email", "t@example.invalid"]);
    sh(p, &["config", "commit.gpgsign", "false"]);
    std::fs::write(p.join("a.txt"), "1\n2\n3\n").unwrap();
    sh(p, &["add", "."]);
    sh(p, &["commit", "-qm", "base"]);
    sh(p, &["checkout", "-qb", "feature"]);
    std::fs::write(p.join("a.txt"), "1\nF\n3\n").unwrap();
    sh(p, &["commit", "-qam", "f"]);
    sh(p, &["checkout", "-q", "main"]);
    std::fs::write(p.join("a.txt"), "1\nM\n3\n").unwrap();
    sh(p, &["commit", "-qam", "m"]);

    let id = HostIdentity::load_or_create(&data.path().join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(data.path()).unwrap());
    let assets = Arc::new(AssetStore::new(data.path().join("assets")).unwrap());
    let reg = Arc::new(ProviderRegistry::default());
    reg.register(Arc::new(ReplayAdapter::new("replay")));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let rt = FondationRuntime::new(id, store, assets, reg, port);
    let app = build_router(Arc::clone(&rt));
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    rt.dispatch(CommandEnvelope {
        idempotency_key: "p1".into(),
        command: OrchestrationCommand::CreateProject {
            project_id: "p1".into(),
            name: "P".into(),
            root_path: p.display().to_string(),
        },
    })
    .unwrap();
    rt.dispatch(CommandEnvelope {
        idempotency_key: "t1".into(),
        command: OrchestrationCommand::CreateThread {
            thread_id: "t1".into(),
            project_id: "p1".into(),
            title: "Conflicts".into(),
            provider_instance_id: "replay".into(),
            model_id: None,
            runtime_mode: RuntimeMode::FullAccess,
            interaction_mode: InteractionMode::Default,
            use_worktree: false,
            base_branch: None,
            parent_thread_id: None,
            link_origin: None,
            is_side_chat: false,
        },
    })
    .unwrap();
    let base = format!("http://127.0.0.1:{port}/api/threads/t1/conflicts");
    let http = app_auth::http(rt.store.data_dir());

    let v: Value = http.get(&base).send().await.unwrap().json().await.unwrap();
    assert_eq!(v["operation"], Value::Null);
    assert_eq!(v["files"], json!([]));

    let r = http
        .post(format!("{base}/start"))
        .json(&json!({ "operation": "merge", "reference": "feature" }))
        .send()
        .await
        .unwrap();
    assert_eq!(r.status(), 200);
    let v: Value = r.json().await.unwrap();
    assert_eq!(v["outcome"], "conflicts");
    assert_eq!(v["message"], "Merge conflicts with feature");
    assert_eq!(v["state"]["operation"], "merge");
    assert_eq!(v["state"]["files"][0]["kind"], "both-modified");

    let f: Value = http
        .get(format!("{base}/file?path=a.txt"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(f["ours"], "1\nM\n3\n");
    assert_eq!(f["theirs"], "1\nF\n3\n");
    assert_eq!(f["base"], "1\n2\n3\n");
    assert_eq!(f["conflict_count"], 1);
    assert_eq!(f["segments"][1]["kind"], "conflict");

    // Continuer trop tôt : 409.
    let r = http.post(format!("{base}/continue")).send().await.unwrap();
    assert_eq!(r.status(), 409);
    // Marquer résolu un fichier qui garde ses marqueurs : 409.
    let r = http
        .post(format!("{base}/resolve"))
        .json(&json!({ "path": "a.txt", "mark_only": true }))
        .send()
        .await
        .unwrap();
    assert_eq!(r.status(), 409);
    // Bloc : custom.
    let v: Value = http
        .post(format!("{base}/resolve"))
        .json(&json!({ "path": "a.txt", "choices": ["custom"], "custom": { "0": "both\n" } }))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(v["can_continue"], true);
    assert_eq!(
        std::fs::read_to_string(p.join("a.txt")).unwrap(),
        "1\nboth\n3\n"
    );
    let v: Value = http
        .post(format!("{base}/continue"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(v["outcome"], "done");

    // Nouveau merge puis abort.
    sh(p, &["checkout", "-qb", "other", "HEAD~1"]);
    std::fs::write(p.join("a.txt"), "1\nO\n3\n").unwrap();
    sh(p, &["commit", "-qam", "o"]);
    sh(p, &["checkout", "-q", "main"]);
    let v: Value = http
        .post(format!("{base}/start"))
        .json(&json!({ "operation": "merge", "reference": "other" }))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(v["outcome"], "conflicts");
    let v: Value = http
        .post(format!("{base}/abort"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(v["state"]["operation"], Value::Null);
    assert_eq!(
        std::fs::read_to_string(p.join("a.txt")).unwrap(),
        "1\nboth\n3\n"
    );
    // Chemin hors dépôt : 400. Fil inconnu : 404.
    let r = http
        .get(format!("{base}/file?path=../x"))
        .send()
        .await
        .unwrap();
    assert_eq!(r.status(), 400);
    let r = http
        .get(format!(
            "http://127.0.0.1:{port}/api/threads/nope/conflicts"
        ))
        .send()
        .await
        .unwrap();
    assert_eq!(r.status(), 404);
}
