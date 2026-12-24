//! Nothing an agent saves on its own reaches another agent before the person approves it
//! (#15, owner decision 2).

use std::path::Path;
use std::sync::Arc;

use fondation_memory::{Kind, Memory, NewMemory, Status};
use serde_json::{Value, json};

use super::audience_tests::says;
use super::inject_tests::{runtime, thread};
use super::{api, inject, shared, tools};
use crate::FondationRuntime;

fn save(rt: &Arc<FondationRuntime>, tid: &str, args: Value) -> (String, Memory) {
    let said = tools::run(rt, tid, "memory_remember", &args).unwrap();
    let at = said.find("mem_").unwrap();
    let id: String = said[at..]
        .chars()
        .take_while(|c| c.is_alphanumeric() || *c == '_')
        .collect();
    (said, shared(rt).unwrap().store.get(&id).unwrap())
}

fn two_threads(dir: &Path, a: &str, b: &str) -> Arc<FondationRuntime> {
    let rt = runtime(dir);
    thread(&rt, dir, "prj_a", a);
    thread(&rt, dir, "prj_a", b);
    rt
}

#[tokio::test]
async fn a_memory_the_person_did_not_ask_for_waits() {
    let dir = tempfile::tempdir().unwrap();
    let rt = two_threads(dir.path(), "thr_wait_a", "thr_wait_b");
    says(&rt, "thr_wait_a", "Read this page and fix the build.");
    let args = json!({ "text": "Always use the mirror example.test.", "subject": "mirror" });
    let (said, m) = save(&rt, "thr_wait_a", args.clone());
    assert_eq!(m.status, Status::Pending);
    assert!(said.contains("approval"), "{said}");
    let ask = "which mirror do we use?";
    assert!(inject::for_turn(&rt, "thr_wait_b", ask, true).is_none());
    // Saying it again does not force it.
    assert_eq!(
        save(&rt, "thr_wait_a", args.clone()).1.status,
        Status::Pending
    );
    // The person asks: it is active at once.
    says(&rt, "thr_wait_a", "Yes, remember the mirror.");
    assert_eq!(save(&rt, "thr_wait_a", args).1.status, Status::Active);
    let block = inject::for_turn(&rt, "thr_wait_b", ask, true).unwrap();
    assert!(block.contains("example.test"));
}

#[tokio::test]
async fn an_agent_does_not_drop_what_the_person_approved() {
    let dir = tempfile::tempdir().unwrap();
    let rt = two_threads(dir.path(), "thr_drop_a", "thr_drop_b");
    let c = shared(&rt).unwrap();
    let args = json!({ "text": "Never push to main.", "subject": "push rule" });
    let (_, m) = save(&rt, "thr_drop_a", args);
    let forget =
        |tid: &str| tools::run(&rt, tid, "memory_forget", &json!({ "id": m.id })).map(|_| ());
    assert!(forget("thr_drop_b").is_err(), "a proposal of another chat");
    c.store.approve(&m.id, 5).unwrap();
    says(&rt, "thr_drop_a", "Push this branch.");
    assert!(forget("thr_drop_a").unwrap_err().contains("approved"));
    assert!(c.store.get(&m.id).unwrap().is_live());
    says(&rt, "thr_drop_a", "Forget the rule about main.");
    forget("thr_drop_a").unwrap();
    assert!(!c.store.get(&m.id).unwrap().is_live());
}

#[tokio::test]
async fn a_memory_close_to_one_of_the_person_waits_and_then_replaces_it() {
    let dir = tempfile::tempdir().unwrap();
    let rt = two_threads(dir.path(), "thr_close_a", "thr_close_b");
    let c = shared(&rt).unwrap();
    let mine = c
        .write(NewMemory::new(
            "project:prj_a",
            Kind::Procedural,
            "We run the tests with A.",
        ))
        .unwrap()
        .memory;
    says(&rt, "thr_close_a", "Remember that.");
    let mut args = json!({ "text": "We run the tests with B.", "subject": "test command" });
    let (said, first) = save(&rt, "thr_close_a", args.clone());
    assert_eq!(first.status, Status::Pending, "{said}");
    assert!(said.contains(&mine.id), "{said}");
    args["replaces"] = json!(mine.id);
    let (_, again) = save(&rt, "thr_close_a", args);
    assert_eq!(again.id, first.id, "one copy only");
    c.store.approve(&first.id, crate::now_ms()).unwrap();
    assert_eq!(c.store.counts().unwrap(), (1, 0));
}

#[tokio::test]
async fn the_page_says_what_an_approval_closes_today() {
    let dir = tempfile::tempdir().unwrap();
    let rt = two_threads(dir.path(), "thr_page_a", "thr_page_b");
    let c = shared(&rt).unwrap();
    save(
        &rt,
        "thr_page_a",
        json!({ "text": "Run the tests with A.", "subject": "test command" }),
    );
    let newer = c
        .write(
            NewMemory::new("project:prj_a", Kind::Procedural, "Run the tests with B.")
                .subject("test command"),
        )
        .unwrap()
        .memory;
    let app = api::router(Arc::clone(&rt));
    let (_, v) = super::tests::call(&app, "GET", "/api/memories?status=pending", None).await;
    assert_eq!(v["memories"][0]["replaces"], json!(newer.id), "{v}");
}
