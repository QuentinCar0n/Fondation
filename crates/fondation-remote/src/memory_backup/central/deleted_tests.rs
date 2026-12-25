//! A deleted memory stays deleted (#15): the encrypted copy and the import do not bring it back.

use fondation_memory::{Kind, NewMemory};

use super::inject_tests::{runtime, thread};
use super::{api, backup, import, shared, tests::call};

fn texts(rt: &std::sync::Arc<crate::FondationRuntime>) -> Vec<String> {
    let mut v: Vec<String> = shared(rt)
        .unwrap()
        .store
        .export_all()
        .unwrap()
        .into_iter()
        .map(|m| m.text)
        .collect();
    v.sort();
    v
}

#[tokio::test]
async fn a_deleted_memory_does_not_come_back_with_the_backup() {
    let dir = tempfile::tempdir().unwrap();
    let repo = dir.path().join("repo");
    let a = runtime(&dir.path().join("a"));
    let c = shared(&a).unwrap();
    let write = |scope: &str, text: &str| {
        c.write(NewMemory::new(scope, Kind::Semantic, text))
            .unwrap()
            .memory
            .id
    };
    let gone = write("user", "Prefers dark mode.");
    write("user", "Lives in Lyon.");
    write("project:prj_a", "Staging is slow.");
    write("project:prj_a", "Production is fast.");
    backup::sync_repo(&a, &repo);
    let b = runtime(&dir.path().join("b"));
    backup::sync_repo(&b, &repo);
    assert_eq!(texts(&b).len(), 4);

    let app = api::router(a.clone());
    call(&app, "DELETE", &format!("/api/memories/{gone}"), None).await;
    call(&app, "DELETE", "/api/memories?scope=project:prj_a", None).await;
    backup::sync_repo(&a, &repo);
    backup::sync_repo(&a, &repo);
    assert_eq!(texts(&a), ["Lives in Lyon."]);
    // The other Mac follows, and does not send them again.
    backup::sync_repo(&b, &repo);
    assert_eq!(texts(&b), ["Lives in Lyon."]);
    backup::sync_repo(&a, &repo);
    assert_eq!(texts(&a), ["Lives in Lyon."]);
    // A new one only sees what is left.
    let d = runtime(&dir.path().join("d"));
    backup::sync_repo(&d, &repo);
    assert_eq!(texts(&d), ["Lives in Lyon."]);
}

#[tokio::test]
async fn a_deleted_line_is_not_imported_again() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(&dir.path().join("data"));
    let proj = dir.path().join("proj");
    std::fs::create_dir_all(&proj).unwrap();
    thread(&rt, &proj, "prj_a", "thr_a");
    std::fs::write(
        proj.join("AGENTS.md"),
        "- Run cargo fmt before every commit.\n- Staging deploys on Friday.\n",
    )
    .unwrap();
    let home = dir.path().join("home");
    assert_eq!(import::run_in(&rt, true, &[], &home).unwrap().added, 2);
    let c = shared(&rt).unwrap();
    let all = c.store.export_all().unwrap();
    let friday = all.iter().find(|m| m.text.contains("Friday")).unwrap();
    c.store.delete(&friday.id).unwrap();
    for apply in [false, true] {
        let again = import::run_in(&rt, apply, &[], &home).unwrap();
        assert!(again.candidates.is_empty(), "{:?}", again.candidates);
        assert_eq!((again.added, again.already), (0, 2));
    }
    // The whole project, then another import.
    c.store.delete_scope("project:prj_a").unwrap();
    assert_eq!(import::run_in(&rt, true, &[], &home).unwrap().added, 0);
    assert!(texts(&rt).is_empty());
}

#[tokio::test]
async fn a_deleted_past_memory_does_not_come_back() {
    let dir = tempfile::tempdir().unwrap();
    let repo = dir.path().join("repo");
    let a = runtime(&dir.path().join("a"));
    let proj = dir.path().join("proj");
    std::fs::create_dir_all(&proj).unwrap();
    thread(&a, &proj, "prj_a", "thr_a");
    let home = dir.path().join("home");
    let line = |text: &str| {
        std::fs::write(proj.join("AGENTS.md"), text).unwrap();
        import::run_in(&a, true, &[], &home).unwrap();
    };
    line("- Staging deploys on Friday.\n");
    line("- Staging deploys on Monday.\n");
    let c = shared(&a).unwrap();
    let closed = c.store.export_all().unwrap();
    let closed = closed.iter().find(|m| m.valid_to.is_some()).unwrap();
    assert_eq!(closed.text, "Staging deploys on Friday.");
    // Nothing replaced this one: it was marked no longer true.
    let forgotten = NewMemory::new("user", Kind::Semantic, "The API is frozen.");
    let forgotten = c.write(forgotten).unwrap().memory.id;
    c.store.forget(&forgotten, 5).unwrap();
    backup::sync_repo(&a, &repo);
    let b = runtime(&dir.path().join("b"));
    backup::sync_repo(&b, &repo);
    assert_eq!(texts(&b).len(), 3);

    let app = api::router(a.clone());
    for id in [&closed.id, &forgotten] {
        call(&app, "DELETE", &format!("/api/memories/{id}"), None).await;
    }
    for rt in [&a, &b, &a] {
        backup::sync_repo(rt, &repo);
        assert_eq!(texts(rt), ["Staging deploys on Monday."]);
    }
    // The line is written in its file again: the person deleted it.
    line("- Staging deploys on Friday.\n- Staging deploys on Monday.\n");
    assert_eq!(texts(&a), ["Staging deploys on Monday."]);
}
