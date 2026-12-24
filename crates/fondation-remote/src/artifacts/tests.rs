use super::*;
use axum::body::Body;
use axum::http::Request;
use fondation_auth::{AssetStore, HostIdentity};
use fondation_orchestrator::decide;
use fondation_protocol::{
    ArtifactCard, CommandEnvelope, InteractionMode, OrchestrationCommand, RuntimeMode,
};
use fondation_providers::ProviderRegistry;
use fondation_store::FondationStore;
use tower::ServiceExt;

struct Fixture {
    _dir: tempfile::TempDir,
    rt: Arc<FondationRuntime>,
}

fn fixture() -> Fixture {
    let dir = tempfile::tempdir().unwrap();
    let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(&dir.path().join("db")).unwrap());
    let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
    let rt = FondationRuntime::new(id, store, assets, Arc::new(ProviderRegistry::default()), 0);
    commit(
        &rt,
        OrchestrationCommand::CreateProject {
            project_id: "p".into(),
            name: "P".into(),
            root_path: dir.path().to_string_lossy().into_owned(),
        },
    );
    thread(&rt, "a");
    Fixture { _dir: dir, rt }
}

fn commit(rt: &FondationRuntime, command: OrchestrationCommand) {
    let state = rt.store.load_orchestrator_state().unwrap();
    let decision = decide(&state, command, 100).unwrap();
    let key = uuid::Uuid::new_v4().to_string();
    rt.store.commit_decision(&key, &decision, 100).unwrap();
}

fn thread(rt: &FondationRuntime, id: &str) {
    commit(
        rt,
        OrchestrationCommand::CreateThread {
            thread_id: id.into(),
            project_id: "p".into(),
            title: "Work".into(),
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
    );
}

fn show(f: &Fixture, thread: &str, mut args: Value) -> Result<Value, String> {
    args["thread_id"] = json!(thread);
    render(&f.rt, &args)
}

/// Item id, title, page and card of every visual of a thread.
fn cards(f: &Fixture, thread: &str) -> Vec<(String, String, String, ArtifactCard)> {
    f.rt.store
        .load_items(thread, None)
        .unwrap()
        .into_iter()
        .filter_map(|i| match i.kind {
            TurnItemKind::HtmlVisual {
                title,
                html,
                artifact: Some(a),
                ..
            } => Some((i.id, title, html, a)),
            _ => None,
        })
        .collect()
}

fn id_of(v: &Value) -> String {
    v["artifact_id"].as_str().unwrap().to_string()
}

#[test]
fn an_update_by_id_changes_the_same_card_and_adds_a_version() {
    let f = fixture();
    let first = show(
        &f,
        "a",
        json!({ "title": "Focus", "kind": "chart", "html": "<p>one</p>" }),
    )
    .unwrap();
    let id = id_of(&first);
    assert_eq!(
        (&first["version"], &first["state"]),
        (&json!(1), &json!("ready"))
    );

    // Announced: the page stays while the next version is written.
    show(&f, "a", json!({ "artifact_id": id })).unwrap();
    let c = cards(&f, "a");
    assert_eq!((c[0].3.state.as_str(), c[0].3.version), ("updating", 1));
    assert!(c[0].2.ends_with("<p>one</p>"));

    let second = show(
        &f,
        "a",
        json!({ "artifact_id": id, "html": "<p>two</p>", "note": "Added Sunday" }),
    )
    .unwrap();
    assert_eq!(id_of(&second), id);
    let after = cards(&f, "a");
    assert_eq!(after.len(), 1, "never a second card");
    assert_eq!(after[0].0, c[0].0, "the same row");
    assert_eq!(after[0].1, "Focus", "the title stays");
    assert_eq!(after[0].3.kind, "chart");
    assert_eq!((after[0].3.version, after[0].3.version_count), (2, 2));
    assert!(after[0].2.ends_with("<p>two</p>"));

    // The same page again is not a version.
    show(&f, "a", json!({ "artifact_id": id, "html": "<p>two</p>" })).unwrap();
    assert_eq!(cards(&f, "a")[0].3.version, 2);

    let old = read(
        &f.rt,
        &json!({ "thread_id": "a", "artifact_id": id, "version": 1 }),
    )
    .unwrap();
    assert_eq!(
        old["html"], "<p>one</p>",
        "the source, without the app's sheet"
    );
    assert_eq!(old["versions"][1]["note"], "Added Sunday");
}

#[test]
fn a_failed_update_keeps_the_last_good_version() {
    let f = fixture();
    let id = id_of(&show(&f, "a", json!({ "title": "T", "html": "<p>good</p>" })).unwrap());
    let err = show(
        &f,
        "a",
        json!({ "artifact_id": id, "title": "Bad", "html": "<p>x</p><script>let a" }),
    )
    .unwrap_err();
    assert!(err.contains("<script>"), "the agent learns why: {err}");
    let c = &cards(&f, "a")[0];
    assert_eq!((c.3.state.as_str(), c.3.version), ("failed", 1));
    assert_eq!(c.3.error.as_deref(), Some(REFUSED));
    assert_eq!(c.1, "T");
    assert!(c.2.ends_with("<p>good</p>"));

    show(
        &f,
        "a",
        json!({ "artifact_id": id, "failed_reason": "No data for May." }),
    )
    .unwrap();
    assert_eq!(
        cards(&f, "a")[0].3.error.as_deref(),
        Some("No data for May.")
    );

    show(
        &f,
        "a",
        json!({ "artifact_id": id, "html": "<p>better</p>" }),
    )
    .unwrap();
    let c = &cards(&f, "a")[0];
    assert_eq!(
        (c.3.state.as_str(), c.3.version, &c.3.error),
        ("ready", 2, &None)
    );

    // A page refused with no artifact to update leaves nothing behind.
    assert!(show(&f, "a", json!({ "title": "N", "html": "text" })).is_err());
    assert_eq!(cards(&f, "a").len(), 1);
}

#[test]
fn a_turn_that_ends_closes_what_it_announced() {
    let f = fixture();
    show(&f, "a", json!({ "title": "Report", "kind": "report" })).unwrap();
    let c = &cards(&f, "a")[0];
    assert_eq!((c.3.state.as_str(), c.3.version), ("creating", 0));
    assert!(
        c.2.contains("This page is being made."),
        "older apps show this"
    );
    settle_thread(&f.rt, "another");
    assert_eq!(cards(&f, "a")[0].3.state, "creating");
    settle_thread(&f.rt, "a");
    let c = &cards(&f, "a")[0];
    assert_eq!(c.3.state, "failed");
    assert_eq!(c.3.error.as_deref(), Some(STOPPED));
    assert!(show(&f, "a", json!({})).is_err(), "nothing to announce");
}

#[tokio::test]
async fn the_end_of_a_turn_reaches_the_artifacts() {
    let f = fixture();
    commit(
        &f.rt,
        OrchestrationCommand::SendTurn {
            sender: None,
            model_options: None,
            thread_id: "a".into(),
            run_id: "r1".into(),
            text: "Go".into(),
            attachments: vec![],
            model_id: None,
            provider_instance_id: None,
            runtime_mode: None,
            interaction_mode: None,
        },
    );
    show(&f, "a", json!({ "title": "Report" })).unwrap();
    f.rt.dispatch(CommandEnvelope {
        idempotency_key: "end".into(),
        command: OrchestrationCommand::ProviderTurnFailed {
            thread_id: "a".into(),
            run_id: "r1".into(),
            code: "x".into(),
            message: "x".into(),
            detail: None,
        },
    })
    .unwrap();
    assert_eq!(cards(&f, "a")[0].3.state, "failed");
}

#[test]
fn retention_drops_the_oldest_versions_and_never_the_current_one() {
    let f = fixture();
    let id = id_of(&show(&f, "a", json!({ "title": "T", "html": "<p>1</p>" })).unwrap());
    for n in 2..=store::MAX_VERSIONS + 3 {
        show(
            &f,
            "a",
            json!({ "artifact_id": id, "html": format!("<p>{n}</p>") }),
        )
        .unwrap();
    }
    let s = store_of(&f.rt);
    let index = s.load(&id).unwrap();
    assert_eq!(index.versions.len(), store::MAX_VERSIONS);
    assert_eq!(index.versions[0].version, 4);
    assert!(s.html(&id, 3).is_none(), "its file is gone");
    assert_eq!(index.current as usize, store::MAX_VERSIONS + 3);

    // By size: a page of nearly 1 MiB each, 16 MiB at most.
    let big = "x".repeat(1_000_000);
    for n in 0..store::MAX_VERSIONS {
        show(
            &f,
            "a",
            json!({ "artifact_id": id, "html": format!("<p>{n}{big}</p>") }),
        )
        .unwrap();
    }
    let index = s.load(&id).unwrap();
    assert!(index.versions.iter().map(|v| v.bytes).sum::<u64>() <= store::MAX_ARTIFACT_BYTES);
    s.trim_total(1);
    let index = s.load(&id).unwrap();
    assert_eq!(index.versions.len(), 1);
    assert_eq!(index.versions[0].version, index.current);
    assert!(s.html(&id, index.current).is_some());
}

#[test]
fn a_deleted_chat_takes_its_artifacts_unless_a_fork_shows_them() {
    let f = fixture();
    let gone = id_of(&show(&f, "a", json!({ "title": "T", "html": "<p>1</p>" })).unwrap());
    let s = store_of(&f.rt);
    let mut orphan = s.load(&gone).unwrap();
    // Two artifacts of a chat that is gone: one a card still shows, one nothing names.
    orphan.thread_id = "deleted".into();
    s.save(&orphan).unwrap();
    let lost = s.copy(&orphan, "deleted", "itm_x").unwrap();
    sweep(&f.rt);
    assert!(s.load(&gone).is_some());
    assert!(s.load(&lost.id).is_none());
}

#[test]
fn another_chat_cannot_touch_an_artifact_and_a_fork_gets_its_own() {
    let f = fixture();
    let id = id_of(&show(&f, "a", json!({ "title": "T", "html": "<p>a</p>" })).unwrap());
    thread(&f.rt, "b");
    for r in [
        show(&f, "b", json!({ "artifact_id": id, "html": "<p>b</p>" })),
        read(&f.rt, &json!({ "thread_id": "b", "artifact_id": id })),
        show(
            &f,
            "a",
            json!({ "artifact_id": "../../etc", "html": "<p>b</p>" }),
        ),
    ] {
        assert!(r.unwrap_err().starts_with("artifact_not_found"));
    }
    // A fork copies the rows: the card names the same artifact under another row.
    let mut row = card_item(&f.rt, "a", &id).unwrap();
    row.id = "itm_fork".into();
    row.thread_id = "b".into();
    commit(
        &f.rt,
        OrchestrationCommand::ProviderItemUpserted { item: row },
    );
    let new = show(&f, "b", json!({ "artifact_id": id, "html": "<p>b</p>" })).unwrap();
    assert_ne!(id_of(&new), id);
    assert_eq!(new["version"], 2);
    let (a, b) = (cards(&f, "a"), cards(&f, "b"));
    assert_eq!((a.len(), b.len()), (1, 1));
    assert!(a[0].2.ends_with("<p>a</p>") && b[0].2.ends_with("<p>b</p>"));
    assert_eq!(b[0].0, "itm_fork");
}

#[test]
fn an_agent_shows_pages_in_its_own_chat_only() {
    let args = json!({ "thread_id": "other", "threadId": "other", "html": "<p>x</p>" });
    let bound =
        tokio::runtime::Runtime::new()
            .unwrap()
            .block_on(crate::agent_tokens::as_calling_thread(
                "mine".into(),
                async {
                    ["html_render", "html_read", "media_send"]
                        .map(|t| crate::agent_tokens::bind_caller(t, args.clone()))
                },
            ));
    for b in bound {
        assert_eq!(b["thread_id"], "mine");
        assert!(b.get("threadId").is_none());
    }
}

/// A native bot reads its page back, changes it, and stays in its own chat (#30).
#[tokio::test]
async fn a_native_bot_reads_and_changes_its_own_artifact() {
    let f = fixture();
    thread(&f.rt, "b");
    let call = async |thread: &str, tool: &str, args: Value| {
        show_for_bot(Ok(f.rt.clone()), thread, tool, args)
            .await
            .map(|t| serde_json::from_str::<Value>(&t).unwrap())
    };
    let made = call(
        "a",
        "html_render",
        json!({ "title": "Week", "html": "<p>one</p>" }),
    )
    .await
    .unwrap();
    let id = id_of(&made);
    let read = call("a", "html_read", json!({ "artifact_id": id }))
        .await
        .unwrap();
    assert_eq!(read["html"], "<p>one</p>");
    assert_eq!(read["version"], 1);
    let changed = call(
        "a",
        "html_render",
        json!({ "artifact_id": id, "html": "<p>two</p>" }),
    )
    .await
    .unwrap();
    assert_eq!(changed["version"], 2);
    assert_eq!(cards(&f, "a").len(), 1);

    let other = json!({ "artifact_id": id, "thread_id": "a" });
    let refused = call("b", "html_read", other).await.unwrap_err();
    assert!(refused.starts_with("artifact_not_found"), "{refused}");
    let guide = call("a", "html_preview", json!({})).await.unwrap();
    assert!(guide["guide"].as_str().unwrap().contains("fd-chart"));
    assert!(call("a", "delegate_task", json!({})).await.is_err());
}

#[tokio::test]
async fn routes_list_and_read_versions_and_never_serve_a_page_as_html() {
    let f = fixture();
    let id = id_of(&show(&f, "a", json!({ "title": "T", "html": "<p>1</p>" })).unwrap());
    show(&f, "a", json!({ "artifact_id": id, "html": "<p>2</p>" })).unwrap();
    let app = artifacts_router(Arc::clone(&f.rt));
    let get = |uri: String| {
        let app = app.clone();
        async move {
            let r = app
                .oneshot(Request::get(uri).body(Body::empty()).unwrap())
                .await
                .unwrap();
            let status = r.status();
            let kind = r.headers()[header::CONTENT_TYPE]
                .to_str()
                .unwrap()
                .to_string();
            let sniff = r.headers().get(header::X_CONTENT_TYPE_OPTIONS).is_some();
            let body = axum::body::to_bytes(r.into_body(), usize::MAX)
                .await
                .unwrap();
            let body: Value = serde_json::from_slice(&body).unwrap_or_default();
            (status, kind, sniff, body)
        }
    };
    let (status, kind, sniff, body) = get(format!("/api/artifacts/{id}")).await;
    assert_eq!((status, sniff), (StatusCode::OK, true));
    assert_eq!(kind, "application/json");
    assert_eq!(body["versions"].as_array().unwrap().len(), 2);
    assert!(body.get("html").is_none());

    let (status, kind, sniff, body) = get(format!("/api/artifacts/{id}/versions/1")).await;
    assert_eq!((status, sniff), (StatusCode::OK, true));
    assert_eq!(kind, "application/json");
    let page = body["html"].as_str().unwrap();
    assert!(page.ends_with("<p>1</p>") && page.contains("Content-Security-Policy"));

    for uri in [
        format!("/api/artifacts/{id}/versions/9"),
        "/api/artifacts/art_00000000000000000000000000000000".into(),
        "/api/artifacts/..%2F..%2Fid.json".into(),
    ] {
        assert_eq!(get(uri).await.0, StatusCode::NOT_FOUND);
    }
}

#[test]
fn the_policy_closes_the_network_and_comes_first() {
    let page = compose("<p>x</p>", DESIGN_FONDATION);
    let policy_at = page.find("Content-Security-Policy").unwrap();
    assert!(policy_at < page.find("<style>").unwrap());
    for rule in [
        "default-src 'none'",
        "connect-src 'none'",
        "frame-src 'none'",
        "form-action 'none'",
        "base-uri 'none'",
    ] {
        assert!(page.contains(rule), "{rule}");
    }
    assert!(!policy_of(&page).contains("https:"));
    // A link is not a resource; a named resource opens https for resources, nothing else.
    let link = compose("<a href=\"https://example.com\">x</a>", DESIGN_FONDATION);
    assert!(!policy_of(&link).contains("https:"));
    let cdn = compose(
        "<script src=\"https://cdn.example/a.js\"></script>",
        DESIGN_OWN,
    );
    assert!(policy_of(&cdn).contains("script-src 'unsafe-inline' https:"));
    assert!(policy_of(&cdn).contains("connect-src 'none'"));
    assert!(!policy_of(&cdn).contains("http:"));
}

fn policy_of(page: &str) -> &str {
    let at = page.find("default-src").unwrap();
    &page[at..at + page[at..].find('"').unwrap()]
}

#[test]
fn a_page_carries_the_blocks_it_uses_and_its_own_identity_drops_the_sheet() {
    let plain = compose("<p>x</p>", DESIGN_FONDATION);
    assert!(plain.contains("--fd-card") && !plain.contains(".fd-chart{"));
    let block = compose("<div class=\"fd-card\">x</div>", DESIGN_FONDATION);
    assert!(block.contains(".fd-chart{"));
    let own = compose("<p>x</p>", DESIGN_OWN);
    assert!(!own.contains("--fd-") && own.contains("Content-Security-Policy"));
    // The sheet travels in every card: it stays small, with no request of its own.
    let sheet = block.len();
    assert!(sheet < 22_000, "{sheet}");
    for banned in ["@import", "url(", "https://", "fetch("] {
        assert!(!block.contains(banned), "{banned}");
    }
}

/// `design/artifacts/blocks.html` shows every block; it is made of the sheet above. To write it
/// again: `FONDATION_RECORD_FIXTURES=1 cargo test -p fondation-remote blocks_page`.
#[test]
fn the_blocks_page_is_up_to_date() {
    let path =
        std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../design/artifacts/blocks.html");
    let want = compose(include_str!("web/blocks-page.html"), DESIGN_FONDATION);
    if std::env::var("FONDATION_RECORD_FIXTURES").is_ok_and(|v| v == "1") {
        std::fs::write(&path, &want).unwrap();
    }
    let have = std::fs::read_to_string(&path).unwrap_or_default();
    assert!(
        have == want,
        "design/artifacts/blocks.html is stale, record it again"
    );
}
