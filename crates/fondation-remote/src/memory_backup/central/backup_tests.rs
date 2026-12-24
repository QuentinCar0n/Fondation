//! The encrypted copy of the memories in the conversation backup (#15).

use fondation_memory::{Kind, NewMemory};

use super::inject_tests::{runtime, thread};
use super::{backup, shared};
use crate::memory_backup::global;

fn write(rt: &std::sync::Arc<crate::FondationRuntime>, scope: &str, text: &str, source: &str) {
    let m = NewMemory::new(scope, Kind::Semantic, text).source(source);
    shared(rt).unwrap().write(m).unwrap();
}

#[tokio::test]
async fn using_a_memory_does_not_write_the_file_again() {
    let dir = tempfile::tempdir().unwrap();
    let repo = dir.path().join("repo");
    let rt = runtime(&dir.path().join("a"));
    write(&rt, "user", "Prefers dark mode.", "user");
    backup::sync_repo(&rt, &repo);
    let file = || std::fs::read(repo.join(backup::FILE)).unwrap();
    let before = file();
    let c = shared(&rt).unwrap();
    let ids: Vec<String> = c
        .store
        .export_all()
        .unwrap()
        .into_iter()
        .map(|m| m.id)
        .collect();
    c.store.touch_used(&ids, 99).unwrap();
    backup::sync_repo(&rt, &repo);
    assert_eq!(file(), before);
    write(&rt, "user", "Lives in Lyon.", "user");
    backup::sync_repo(&rt, &repo);
    assert_ne!(file(), before);
}

#[tokio::test]
async fn a_mac_with_another_key_says_so_and_still_saves_its_own_memories() {
    let dir = tempfile::tempdir().unwrap();
    let repo = dir.path().join("repo");
    std::fs::create_dir_all(repo.join("memory")).unwrap();
    let other = backup::seal(b"{\"memories\":[]}", &[9u8; 32]).unwrap();
    std::fs::write(repo.join(backup::FILE), &other).unwrap();
    let a = runtime(&dir.path().join("a"));
    write(&a, "user", "Prefers dark mode.", "user");
    backup::sync_repo(&a, &repo);
    let problem = shared(&a).unwrap().backup_problem.lock().clone().unwrap();
    assert!(problem.contains("another Mac"), "{problem}");
    assert_eq!(
        std::fs::read(repo.join(backup::FILE)).unwrap(),
        other,
        "the other copy is left alone"
    );
    // Reinstalled with the same key: its own copy comes back.
    let b = runtime(&dir.path().join("b"));
    backup::sync_repo(&b, &repo);
    let got = shared(&b).unwrap().store.export_all().unwrap();
    assert_eq!(got.len(), 1);
    assert_eq!(got[0].text, "Prefers dark mode.");
}

#[tokio::test]
async fn what_is_left_out_of_the_backup_takes_its_memories_along() {
    let dir = tempfile::tempdir().unwrap();
    let repo = dir.path().join("repo");
    let a = runtime(&dir.path().join("a"));
    thread(&a, dir.path(), "prj_client", "thr_client");
    thread(&a, dir.path(), "prj_open", "thr_open");
    thread(&a, dir.path(), "prj_open", "thr_private");
    write(&a, "project:prj_client", "The client is slow.", "user");
    write(&a, "user", "Learned at the client.", "thr_client");
    write(&a, "user", "Learned in the private chat.", "thr_private");
    write(&a, "project:prj_open", "The open one is fast.", "thr_open");
    let svc = global(&a);
    let mut cfg = svc.config();
    cfg.excluded_projects = vec!["prj_client".into()];
    cfg.excluded_threads = vec!["thr_private".into()];
    svc.save_config(&cfg);
    backup::sync_repo(&a, &repo);
    let b = runtime(&dir.path().join("b"));
    backup::sync_repo(&b, &repo);
    let got = shared(&b).unwrap().store.export_all().unwrap();
    assert_eq!(got.len(), 1, "{got:?}");
    assert_eq!(got[0].text, "The open one is fast.");
}
