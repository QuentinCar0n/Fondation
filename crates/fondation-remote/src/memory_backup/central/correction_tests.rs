//! A correction is never lost (#15): saved from one provider's thread, replaced from another's,
//! recalled in a fresh thread of the same project.

use std::path::Path;
use std::sync::Arc;

use serde_json::{Value, json};

use super::audience_tests::says;
use super::inject_tests::{runtime, thread};
use super::{inject, shared, tools};
use crate::FondationRuntime;

/// A data directory whose embedding model is the real one, when its files are on disk:
/// `FONDATION_E5_DIR=<dir holding multilingual-e5-small>`.
pub(super) fn with_real_model(dir: &Path) -> bool {
    let Some(models) = std::env::var_os("FONDATION_E5_DIR") else {
        return false;
    };
    let data = dir.join("db");
    std::fs::create_dir_all(&data).unwrap();
    std::os::unix::fs::symlink(models, data.join("models")).unwrap();
    true
}

/// The person asks for it, so the memory is active at once.
fn remember(rt: &Arc<FondationRuntime>, tid: &str, args: Value) -> String {
    says(rt, tid, "Remember this for the next chats.");
    tools::run(rt, tid, "memory_remember", &args).unwrap()
}

fn recalled(rt: &Arc<FondationRuntime>, tid: &str) -> Vec<String> {
    let r = tools::run(
        rt,
        tid,
        "memory_recall",
        &json!({ "query": "how to run the tests" }),
    )
    .unwrap();
    let v: Value = serde_json::from_str(&r).unwrap();
    v["memories"]
        .as_array()
        .unwrap()
        .iter()
        .map(|m| m["text"].as_str().unwrap().to_string())
        .collect()
}

#[tokio::test]
async fn near_identical_correction_replaces_the_old_fact_with_the_real_model() {
    let dir = tempfile::tempdir().unwrap();
    if !with_real_model(dir.path()) {
        return;
    }
    let rt = runtime(dir.path());
    for t in ["thr_claude", "thr_codex", "thr_opencode"] {
        thread(&rt, dir.path(), "prj_a", t);
    }
    assert!(shared(&rt).unwrap().embedder.available());
    let subject = "test command";
    remember(
        &rt,
        "thr_claude",
        json!({ "text": "Run the tests with make test-a.", "subject": subject }),
    );
    let r = remember(
        &rt,
        "thr_codex",
        json!({ "text": "Run the tests with make test-b.", "subject": subject }),
    );
    assert!(r.contains("replaces"), "{r}");
    assert_eq!(
        recalled(&rt, "thr_opencode"),
        ["Run the tests with make test-b."]
    );
    let block = inject::for_turn(&rt, "thr_opencode", "how do I run the tests?", true).unwrap();
    assert!(block.contains("test-b") && !block.contains("test-a"));
}

/// Vectors as close as the real model gives two sentences that differ by one word.
fn embed_alike(rt: &Arc<FondationRuntime>) {
    let c = shared(rt).unwrap();
    for (i, (id, _)) in c.store.unembedded(100).unwrap().iter().enumerate() {
        let mut v = vec![0.0; fondation_memory::EMBEDDING_DIMS];
        v[0] = 1.0;
        v[1] = 0.01 * i as f32;
        c.store.set_embedding(id, &v).unwrap();
    }
}

fn threads(rt: &Arc<FondationRuntime>, dir: &Path) {
    for t in ["thr_claude", "thr_codex", "thr_opencode"] {
        thread(rt, dir, "prj_a", t);
    }
}

fn id_in(reply: &str) -> String {
    let at = reply.find("mem_").unwrap();
    reply[at..]
        .chars()
        .take_while(|c| c.is_alphanumeric() || *c == '_')
        .collect()
}

#[tokio::test]
async fn a_correction_under_another_subject_is_settled_by_the_agent() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    threads(&rt, dir.path());
    let a = remember(
        &rt,
        "thr_claude",
        json!({ "text": "Run tests with A.", "subject": "test command" }),
    );
    let correction =
        json!({ "text": "Run tests with B.", "subject": "how to launch checks", "scope": "user" });
    let r = remember(&rt, "thr_codex", correction.clone());
    // Saved, never "already remembered", and the agent is shown the one it may have outdated.
    assert!(r.starts_with("Saved as"), "{r}");
    assert!(r.contains(&id_in(&a)) && r.contains("replaces"), "{r}");
    let mut again = correction;
    again["replaces"] = json!(id_in(&a));
    let r = remember(&rt, "thr_codex", again);
    assert!(r.contains(&format!("it replaces {}", id_in(&a))), "{r}");
    assert_eq!(recalled(&rt, "thr_opencode"), ["Run tests with B."]);
}

#[tokio::test]
async fn independent_look_alikes_never_overwrite_each_other() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    threads(&rt, dir.path());
    let c = shared(&rt).unwrap();
    for (text, subject) in [
        ("Staging tests run on port 5432.", "staging port"),
        ("Production tests run on port 5433.", "production port"),
    ] {
        let r = remember(
            &rt,
            "thr_claude",
            json!({ "text": text, "subject": subject }),
        );
        assert!(
            r.starts_with("Saved as") && !r.contains("it replaces"),
            "{r}"
        );
        embed_alike(&rt);
    }
    let mut both = recalled(&rt, "thr_opencode");
    both.sort();
    assert_eq!(both.len(), 2, "{both:?}");
    // The nightly pass leaves them alone too, and runs once a day.
    let night = crate::schedule_options::local_at(2026, 12, 24, 3, 5);
    assert!(super::maintain::run_if_due(&rt, &c, night));
    assert!(!super::maintain::run_if_due(&rt, &c, night));
    assert_eq!(recalled(&rt, "thr_opencode").len(), 2);
}

#[test]
fn the_nightly_pass_waits_for_the_night() {
    let at = |d, h| crate::schedule_options::local_at(2026, 12, d, h, 0);
    let last = Some(at(23, 4).date_naive());
    assert!(!super::maintain::due(at(24, 1), last));
    assert!(super::maintain::due(at(24, 3), last));
    assert!(super::maintain::due(at(24, 15), last), "asleep at night");
    assert!(super::maintain::due(at(24, 3), None));
}

#[tokio::test]
async fn a_subject_is_required_unless_the_replaced_memory_has_one() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    threads(&rt, dir.path());
    thread(&rt, dir.path(), "prj_b", "thr_b");
    let run = |tid: &str, args: Value| tools::run(&rt, tid, "memory_remember", &args);
    let e = run("thr_claude", json!({ "text": "Run tests with A." })).unwrap_err();
    assert!(e.contains("subject"), "{e}");
    let a = remember(
        &rt,
        "thr_claude",
        json!({ "text": "Run tests with A.", "subject": "test command" }),
    );
    let by_id = json!({ "text": "Run tests with B.", "replaces": id_in(&a) });
    assert!(run("thr_b", by_id.clone()).is_err(), "another project");
    says(&rt, "thr_codex", "Remember that it is B now.");
    assert!(run("thr_codex", by_id).unwrap().contains("it replaces"));
    assert_eq!(recalled(&rt, "thr_opencode"), ["Run tests with B."]);
}

#[tokio::test]
async fn an_agent_cannot_replace_what_the_user_wrote() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    threads(&rt, dir.path());
    let c = shared(&rt).unwrap();
    let mine = c
        .write(fondation_memory::NewMemory::new(
            "project:prj_a",
            fondation_memory::Kind::Procedural,
            "Run tests with A.",
        ))
        .unwrap()
        .memory;
    let r = remember(
        &rt,
        "thr_codex",
        json!({ "text": "Run tests with B.", "subject": "test command", "replaces": mine.id }),
    );
    assert!(r.contains("waiting for the user's approval"), "{r}");
    assert_eq!(recalled(&rt, "thr_opencode"), ["Run tests with A."]);
    c.store.approve(&id_in(&r), crate::now_ms()).unwrap();
    assert_eq!(recalled(&rt, "thr_opencode"), ["Run tests with B."]);
}
