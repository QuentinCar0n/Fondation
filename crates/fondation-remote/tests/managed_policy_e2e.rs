//! Managed policy end to end on the real router (one test: the policy path is process-wide).
//! `FONDATION_POLICY_PATH` replaces `/Library/Application Support/Fondation/policy.json`.

mod app_auth;

use std::sync::Arc;

use fondation_auth::{AssetStore, HostIdentity};
use fondation_protocol::{CommandEnvelope, InteractionMode, OrchestrationCommand, RuntimeMode};
use fondation_providers::{ProviderRegistry, ReplayAdapter};
use fondation_remote::{FondationRuntime, build_router};
use fondation_store::FondationStore;
use serde_json::{Value, json};
use tokio::net::TcpListener;

fn create_thread(rt: &Arc<FondationRuntime>, tid: &str, mode: RuntimeMode) -> Result<(), String> {
    rt.dispatch(CommandEnvelope {
        idempotency_key: format!("t_{tid}"),
        command: OrchestrationCommand::CreateThread {
            thread_id: tid.into(),
            project_id: "p1".into(),
            title: "Policy".into(),
            provider_instance_id: "replay".into(),
            model_id: None,
            runtime_mode: mode,
            interaction_mode: InteractionMode::Default,
            use_worktree: false,
            base_branch: None,
            parent_thread_id: None,
            link_origin: None,
            is_side_chat: false,
        },
    })
    .map(|_| ())
}

async fn error_of(r: reqwest::Response) -> (u16, String) {
    let status = r.status().as_u16();
    let v: Value = r.json().await.unwrap_or(Value::Null);
    (status, v["error"].as_str().unwrap_or_default().to_string())
}

#[tokio::test]
async fn policy_file_is_enforced_and_absent_file_changes_nothing() {
    let dir = tempfile::tempdir().unwrap();
    let policy_path = dir.path().join("policy.json");
    // SAFETY: single test in this binary, set before any thread reads it.
    unsafe { std::env::set_var("FONDATION_POLICY_PATH", &policy_path) };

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
    let base = format!("http://127.0.0.1:{port}");
    let http = app_auth::http(rt.store.data_dir());
    rt.dispatch(CommandEnvelope {
        idempotency_key: "p1".into(),
        command: OrchestrationCommand::CreateProject {
            project_id: "p1".into(),
            name: "P".into(),
            root_path: dir.path().display().to_string(),
        },
    })
    .unwrap();

    // 1. No policy: nothing changes.
    let v: Value = http
        .get(format!("{base}/api/policy"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(v, json!({ "managed": false }));
    let r = http
        .post(format!("{base}/api/hooks/nope"))
        .json(&json!({}))
        .send()
        .await
        .unwrap();
    assert_ne!(r.status(), 403);
    create_thread(&rt, "t_free", RuntimeMode::FullAccess).unwrap();

    // 2. Webhooks off, threads limited to Full access, Full access forced as the default mode.
    std::fs::write(
        &policy_path,
        json!({
            "schemaVersion": 1,
            "organization": "Acme",
            "supportUrl": "https://help.acme.test",
            "settings": {
                "defaultRuntimeMode": { "value": "full-access", "locked": true },
                "agentBrowserAccess": { "value": false, "locked": true }
            },
            "limits": {
                "maxRuntimeMode": "full-access",
                "webhookTasks": false,
                "linkedEnvironments": false,
                "worktreeLayoutCommands": false,
                "browserCookieImport": false,
                "previewTunnel": false,
                "updates": { "mode": "off" }
            }
        })
        .to_string(),
    )
    .unwrap();
    let v: Value = http
        .get(format!("{base}/api/policy"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(v["managed"], true);
    assert_eq!(v["organization"], "Acme");
    assert_eq!(v["limits"]["maxRuntimeMode"], "full-access");
    assert_eq!(
        v["messages"]["maxRuntimeMode"],
        "Acme limits threads to Full access."
    );
    assert_eq!(
        v["messages"]["webhookTasks"],
        "Acme's policy does not allow webhook tasks."
    );
    assert_eq!(
        v["messages"]["worktreeLayoutCommands"],
        "Acme's policy does not allow project worktree layout commands."
    );
    assert_eq!(
        v["messages"]["browserCookieImport"],
        "Acme's policy does not allow importing browser cookies."
    );
    assert_eq!(
        v["messages"]["previewTunnel"],
        "Acme's policy does not allow opening this machine's local servers on other devices."
    );
    assert_eq!(
        v["lockedSettings"],
        json!(["agentBrowserAccess", "defaultRuntimeMode"])
    );
    assert!(v.get("settings").is_none(), "summary carries no values");
    let legacy: Value = http
        .get(format!("{base}/api/managed-policy"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(legacy["organization"], "Acme");

    let (s, e) = error_of(
        http.post(format!("{base}/api/hooks/abc"))
            .json(&json!({}))
            .send()
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(
        (s, e.as_str()),
        (403, "Acme's policy does not allow webhook tasks.")
    );
    let (s, e) = error_of(
        http.put(format!("{base}/api/schedules/t1/webhook-signature"))
            .json(&json!({}))
            .send()
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(
        (s, e.as_str()),
        (403, "Acme's policy does not allow webhook tasks.")
    );
    let (s, e) = error_of(
        http.put(format!("{base}/api/kv/schedule.t1.options"))
            .json(&json!({ "mode": "webhook" }))
            .send()
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(
        (s, e.as_str()),
        (403, "Acme's policy does not allow webhook tasks.")
    );
    let (s, e) = error_of(
        http.post(format!("{base}/api/peers"))
            .json(&json!({}))
            .send()
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(
        (s, e.as_str()),
        (403, "Acme's policy does not allow linked environments.")
    );
    let (s, e) = error_of(
        http.post(format!("{base}/api/server/update"))
            .send()
            .await
            .unwrap(),
    )
    .await;
    assert_eq!((s, e.as_str()), (403, "Acme manages Fondation updates."));
    let r = http
        .put(format!("{base}/api/kv/settings.agentBrowserAccess"))
        .json(&json!(true))
        .send()
        .await
        .unwrap();
    assert_eq!(r.status(), 403);
    assert_eq!(r.text().await.unwrap(), "Managed by Acme.");
    let forced: Value = http
        .get(format!("{base}/api/kv/settings.defaultRuntimeMode"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(forced, json!("full-access"));
    create_thread(&rt, "t_full", RuntimeMode::FullAccess).unwrap();

    // 3. A lower ceiling refuses Full access threads and schedules.
    std::fs::write(
        &policy_path,
        json!({ "schemaVersion": 1, "organization": "Acme", "limits": {
            "maxRuntimeMode": "auto-accept-edits",
            "providers": { "allowedDrivers": ["claude", "replay"] }
        } })
        .to_string(),
    )
    .unwrap();
    assert_eq!(
        create_thread(&rt, "t_denied", RuntimeMode::FullAccess).unwrap_err(),
        "Acme limits threads to Auto-accept edits."
    );
    create_thread(&rt, "t_ok", RuntimeMode::AutoAcceptEdits).unwrap();
    let (s, e) = error_of(
        http.post(format!("{base}/api/schedules"))
            .json(&json!({ "id": "s1", "runtime_mode": "full_access" }))
            .send()
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(
        (s, e.as_str()),
        (403, "Acme limits threads to Auto-accept edits.")
    );
    let (s, e) = error_of(
        http.post(format!("{base}/api/providers"))
            .json(&json!({ "instance_id": "codex", "label": "Codex", "driver_kind": "codex" }))
            .send()
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(
        (s, e.as_str()),
        (403, "Acme's policy does not allow the Codex provider.")
    );
    // Webhooks are allowed again in this policy: the route answers normally.
    let r = http
        .post(format!("{base}/api/hooks/abc"))
        .json(&json!({}))
        .send()
        .await
        .unwrap();
    assert_ne!(r.status(), 403);

    // 4. A policy this build cannot enforce fails closed for writes, reads keep working.
    std::fs::write(
        &policy_path,
        r#"{"organization":"Acme","limits":{"futureLimit":true}}"#,
    )
    .unwrap();
    let r = http.get(format!("{base}/api/policy")).send().await.unwrap();
    assert_eq!(r.status(), 503);
    let (s, e) = error_of(
        http.post(format!("{base}/api/peers"))
            .json(&json!({}))
            .send()
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(s, 503);
    assert!(e.contains("futureLimit"), "{e}");
    assert!(create_thread(&rt, "t_invalid", RuntimeMode::Supervised).is_err());
    assert_eq!(
        http.get(format!("{base}/api/health"))
            .send()
            .await
            .unwrap()
            .status(),
        200
    );

    // 5. File removed: back to normal.
    std::fs::remove_file(&policy_path).unwrap();
    let v: Value = http
        .get(format!("{base}/api/policy"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(v["managed"], false);
    create_thread(&rt, "t_after", RuntimeMode::FullAccess).unwrap();
}
