//! What a chat already received follows the store and the life of its session (#15).

use std::sync::Arc;

use fondation_memory::{Kind, Memory, MemoryPatch, NewMemory};
use fondation_protocol::{CommandEnvelope, OrchestrationCommand};
use fondation_store::MEMORIES_GIVEN_KEY;

use super::inject_tests::{runtime, thread};
use super::{inject, shared};
use crate::FondationRuntime;

const ASK: &str = "when does staging deploy?";

fn add(rt: &Arc<FondationRuntime>, text: &str, subject: &str) -> Memory {
    let m = NewMemory::new("project:prj_a", Kind::Semantic, text).subject(subject);
    shared(rt).unwrap().write(m).unwrap().memory
}

#[tokio::test]
async fn a_corrected_or_deleted_memory_is_told_to_the_chat_that_has_it() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    let tid = "thr_told";
    thread(&rt, dir.path(), "prj_a", tid);
    let c = shared(&rt).unwrap();
    let m = add(&rt, "Staging deploys on Friday.", "staging day");
    let next = |text: &str| inject::for_turn(&rt, tid, text, false);
    assert!(
        inject::for_turn(&rt, tid, ASK, true)
            .unwrap()
            .contains("Friday")
    );
    assert!(next(ASK).is_none());
    // Edited on the page: given again, whatever the message is about.
    let p = MemoryPatch {
        text: Some("Staging deploys on Monday.".into()),
        ..Default::default()
    };
    c.store.update(&m.id, &p, 5).unwrap();
    let block = next("thanks, fix the typo").unwrap();
    assert!(
        block.contains("Monday") && !block.contains("Friday"),
        "{block}"
    );
    assert!(next(ASK).is_none(), "told once");
    // Replaced by another one: the new one comes with the end of the old one.
    let newer = add(&rt, "Staging deploys on Tuesday.", "staging day");
    let block = next("thanks").unwrap();
    assert!(
        block.contains("Tuesday") && block.contains("No longer true"),
        "{block}"
    );
    assert!(block.contains(&m.id), "{block}");
    // Deleted: its id is named, once, and its text is not said again.
    c.store.delete(&newer.id).unwrap();
    let block = next(ASK).unwrap();
    assert!(block.contains(&newer.id), "{block}");
    assert!(!block.contains("Tuesday"), "{block}");
    assert!(next(ASK).is_none());
}

#[tokio::test]
async fn a_compacted_or_lost_session_gets_its_memories_again() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    let tid = "thr_compacted";
    thread(&rt, dir.path(), "prj_a", tid);
    let c = shared(&rt).unwrap();
    let m = NewMemory::new("user", Kind::Semantic, "Always answer in French.").pinned(true);
    c.write(m).unwrap();
    add(&rt, "Staging deploys on Friday.", "staging day");
    let first = inject::for_turn(&rt, tid, "hello there", true).unwrap();
    assert!(first.contains("French"));
    inject::session_lost(&rt.store, tid);
    let again = inject::for_turn(&rt, tid, "hello there", false).unwrap();
    assert!(again.contains("French"), "after a compaction");

    // The session is refused while the turn runs: the replay brings what the turn did not.
    let delta = inject::for_turn(&rt, tid, ASK, false).unwrap();
    assert!(delta.contains("Friday") && !delta.contains("French"));
    let replay = inject::with_replay(&rt, tid, ASK, Some("Earlier: hello.".into())).unwrap();
    assert!(
        replay.contains("French") && replay.contains("Earlier: hello."),
        "{replay}"
    );
    assert!(
        !replay.contains("Friday"),
        "the turn has it already: {replay}"
    );
    assert!(inject::for_turn(&rt, tid, ASK, false).is_none());
}

#[tokio::test]
async fn a_turn_that_never_started_received_nothing() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    let tid = "thr_never";
    thread(&rt, dir.path(), "prj_a", tid);
    add(&rt, "Staging deploys on Friday.", "staging day");
    assert!(inject::for_turn(&rt, tid, ASK, false).is_some());
    inject::turn_not_started(&rt.store, tid);
    assert!(inject::for_turn(&rt, tid, ASK, false).is_some());
}

#[tokio::test]
async fn after_a_restart_a_chat_still_hears_what_changed_in_its_memories() {
    let dir = tempfile::tempdir().unwrap();
    let tid = "thr_restart";
    let row = format!("{MEMORIES_GIVEN_KEY}{tid}");
    let rt = runtime(dir.path());
    let (corrected, deleted) = {
        thread(&rt, dir.path(), "prj_a", tid);
        let corrected = add(&rt, "Staging deploys on Friday.", "staging day");
        let deleted = add(
            &rt,
            "Staging deploys from the main branch.",
            "staging branch",
        );
        let block = inject::for_turn(&rt, tid, ASK, true).unwrap();
        assert!(block.contains("Friday") && block.contains("main branch"));
        inject::turn_ended(&rt.store, tid);
        let kept = rt.store.get_kv(&row).unwrap().unwrap().to_string();
        assert!(kept.contains(&deleted.id), "{kept}");
        assert!(
            !kept.contains("Friday") && !kept.contains("branch"),
            "{kept}"
        );
        (corrected, deleted)
    };
    inject::restart(tid);
    assert!(
        inject::for_turn(&rt, tid, ASK, false).is_none(),
        "nothing new"
    );
    let c = shared(&rt).unwrap();
    let p = MemoryPatch {
        text: Some("Staging deploys on Monday.".into()),
        ..Default::default()
    };
    c.store.update(&corrected.id, &p, 5).unwrap();
    c.store.delete(&deleted.id).unwrap();
    inject::restart(tid);
    let block = inject::for_turn(&rt, tid, "thanks", false).unwrap();
    assert!(
        block.contains("Monday") && block.contains(&deleted.id),
        "{block}"
    );
    inject::turn_ended(&rt.store, tid);
    inject::restart(tid);
    assert!(
        inject::for_turn(&rt, tid, "thanks", false).is_none(),
        "told once"
    );

    rt.dispatch(CommandEnvelope {
        idempotency_key: "delete_chat".into(),
        command: OrchestrationCommand::DeleteThread {
            thread_id: tid.into(),
        },
    })
    .unwrap();
    assert!(
        rt.store.get_kv(&row).unwrap().is_none(),
        "gone with the chat"
    );
}

#[tokio::test]
async fn a_turn_cut_by_a_restart_gives_its_memories_again() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    let tid = "thr_cut";
    thread(&rt, dir.path(), "prj_a", tid);
    add(&rt, "Staging deploys on Friday.", "staging day");
    assert!(inject::for_turn(&rt, tid, ASK, false).is_some());
    inject::restart(tid);
    assert!(inject::for_turn(&rt, tid, ASK, false).is_some());
}

#[tokio::test]
async fn a_command_goes_first_and_the_memories_wait_for_the_next_message() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    let tid = "thr_command";
    thread(&rt, dir.path(), "prj_a", tid);
    let m = NewMemory::new("user", Kind::Semantic, "Always answer in French.").pinned(true);
    shared(&rt).unwrap().write(m).unwrap();
    assert!(inject::for_turn(&rt, tid, "/release 1.2", true).is_none());
    assert!(inject::for_turn(&rt, tid, "and now?", false).is_some());
}
