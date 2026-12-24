//! A password in a plain sentence stays out, whichever way it comes in (#15). Made-up values.

use fondation_memory::{Kind, ListFilter, NewMemory, Status};
use rusqlite::params;
use serde_json::json;

use super::inject_tests::{runtime, thread};
use super::{api, extract, import, inject, shared, tests::call, tools};

const SECRET: &str = "The staging password is Sunflower!2026.";
const VALUE: &str = "Sunflower";

#[tokio::test]
async fn every_way_in_refuses_a_password() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(&dir.path().join("data"));
    let proj = dir.path().join("proj");
    std::fs::create_dir_all(&proj).unwrap();
    thread(&rt, &proj, "prj_a", "thr_a");
    let c = shared(&rt).unwrap();

    // An agent, in the text or in the subject.
    for args in [
        json!({ "text": SECRET, "subject": "staging access" }),
        json!({ "text": "Use it on staging.", "subject": "password Sunflower!2026" }),
    ] {
        let why = tools::run(&rt, "thr_a", "memory_remember", &args).unwrap_err();
        assert!(why.contains("password") && !why.contains(VALUE), "{why}");
    }
    // Extraction.
    let ops = [json!({ "op": "add", "scope": "user", "subject": "staging", "text": SECRET })];
    assert_eq!(extract::apply(&c, "thr_a", Some("prj_a"), &ops), 0);
    // Import.
    std::fs::write(
        proj.join("CLAUDE.md"),
        "- Test account: demo@example.com / Sunflower!2026\n- The login page asks for a password.\n",
    )
    .unwrap();
    let report = import::run_in(&rt, true, &[], &dir.path().join("home")).unwrap();
    assert_eq!((report.added, report.refused), (1, 1));
    // The person, typing and editing.
    let app = api::router(rt.clone());
    let body = json!({ "scope": "user", "text": SECRET });
    let (status, v) = call(&app, "POST", "/api/memories", Some(body)).await;
    assert_eq!(status, 400, "{v}");
    let why = v["error"].as_str().unwrap();
    assert!(why.contains("password") && !why.contains(VALUE), "{why}");
    let body = json!({ "scope": "user", "text": "Staging is slow." });
    let (_, v) = call(&app, "POST", "/api/memories", Some(body)).await;
    let id = v["memory"]["id"].as_str().unwrap().to_string();
    let uri = format!("/api/memories/{id}");
    let (status, v) = call(&app, "PATCH", &uri, Some(json!({ "text": SECRET }))).await;
    assert_eq!(status, 400, "{v}");
    // A note goes to a readable file of the backup.
    let backup = super::super::global(&rt);
    let args = json!({ "title": "Staging", "text": SECRET });
    let r = super::super::mcp::call_tool(&backup, "thr_a", "memory_note", &args).await;
    assert!(r["isError"].as_bool().unwrap(), "{r}");
    assert!(r.to_string().contains("password"), "{r}");

    let all = c.store.export_all().unwrap();
    assert!(all.iter().all(|m| !m.text.contains(VALUE)), "{all:?}");
}

#[tokio::test]
async fn a_search_that_holds_a_password_is_not_logged() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    thread(&rt, dir.path(), "prj_a", "thr_a");
    let args = json!({ "query": "is the staging password Sunflower!2026 still right" });
    tools::run(&rt, "thr_a", "memory_recall", &args).unwrap();
    let log = json!(super::super::global(&rt).access_log()).to_string();
    assert!(
        log.contains("memory_recall") && !log.contains(VALUE),
        "{log}"
    );
}

#[tokio::test]
async fn a_password_stored_before_reaches_no_model() {
    let dir = tempfile::tempdir().unwrap();
    // The file of an earlier version, with a password in it.
    let data = dir.path().join("db");
    let store = fondation_memory::MemoryStore::open(&data.join("memory.sqlite")).unwrap();
    let old = store
        .add(
            NewMemory::new("user", Kind::Semantic, "Old fact.").pinned(true),
            1,
        )
        .unwrap()
        .memory;
    drop(store);
    rusqlite::Connection::open(data.join("memory.sqlite"))
        .unwrap()
        .execute("DROP TRIGGER memories_au", [])
        .unwrap();
    rusqlite::Connection::open(data.join("memory.sqlite"))
        .unwrap()
        .execute("UPDATE memories SET text = ?1", params![SECRET])
        .unwrap();

    let rt = runtime(dir.path());
    thread(&rt, dir.path(), "prj_a", "thr_old_secret");
    let c = shared(&rt).unwrap();
    assert_eq!(c.store.get(&old.id).unwrap().status, Status::Pending);
    assert!(
        inject::for_turn(&rt, "thr_old_secret", "what is the staging password?", true).is_none()
    );
    // Waiting memories are shown to the extraction model, this one is not.
    let known = extract::known_memories(&c, "staging", vec!["user".into()]);
    assert!(known.is_empty(), "{known:?}");
    let waiting = ListFilter {
        status: Some(Status::Pending),
        ..Default::default()
    };
    assert_eq!(c.store.list(&waiting).unwrap().len(), 1, "still there");
}
