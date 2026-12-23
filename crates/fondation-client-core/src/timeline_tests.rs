//! Tests of `timeline.rs`.

use super::*;
use fondation_protocol::ApprovalDecision;
use std::sync::atomic::{AtomicUsize, Ordering::SeqCst};

fn item(id: &str, ordinal: u64, at: i64, kind: TurnItemKind) -> TurnItem {
    TurnItem {
        id: id.into(),
        thread_id: "t1".into(),
        run_id: "r1".into(),
        ordinal,
        created_at_ms: 1,
        updated_at_ms: at,
        kind,
    }
}

fn reply(id: &str, ordinal: u64, at: i64, text: &str) -> TurnItem {
    item(
        id,
        ordinal,
        at,
        TurnItemKind::AssistantMessage {
            text: text.into(),
            streaming: true,
        },
    )
}

fn approval(id: &str, request_id: &str, decision: Option<ApprovalDecision>) -> TurnItem {
    item(
        id,
        5,
        1,
        TurnItemKind::ApprovalRequest {
            request_id: request_id.into(),
            title: "Run".into(),
            command: None,
            hook_digest: None,
            subagent_name: None,
            decision,
            preview_path: None,
            preview_target: None,
        },
    )
}

fn append(item_id: &str, at: i64, offset: u64, text: &str) -> Append {
    Append {
        thread_id: "t1".into(),
        item_id: item_id.into(),
        updated_at_ms: at,
        offset,
        len: offset + text.len() as u64,
        text: text.into(),
    }
}

fn texts(t: &Timelines) -> Vec<String> {
    t.view("t1").into_iter().map(|i| i.text).collect()
}

fn cached_view(id: &str, ordinal: u64, text: &str) -> TimelineItemView {
    TimelineItemView {
        id: id.into(),
        ordinal,
        kind: TimelineKind::Assistant,
        text: text.into(),
        streaming: true,
        cached: false,
        item_type: "assistant_message".into(),
        run_id: "r1".into(),
        created_at_ms: 1,
        updated_at_ms: 1,
        details: None,
    }
}

#[test]
fn a_seeded_page_is_marked_cached_and_dropped_by_the_first_merge() {
    let mut t = Timelines::default();
    t.track("t1");
    assert!(t.seed(
        "t1",
        vec![cached_view("old1", 0, "x"), cached_view("old2", 1, "y")]
    ));
    let shown = t.view("t1");
    assert_eq!(shown.len(), 2);
    assert!(shown.iter().all(|i| i.cached && !i.streaming));

    let update = t.merge_page("t1", &[reply("new", 0, 10, "fresh")], true, false);
    assert!(update.changed);
    let shown = t.view("t1");
    assert_eq!(shown.len(), 1, "seeded items do not survive the page");
    assert_eq!(shown[0].id, "new");
    assert!(!shown[0].cached);
}

#[test]
fn a_live_item_replaces_its_seeded_version() {
    let mut t = Timelines::default();
    t.track("t1");
    t.seed("t1", vec![cached_view("a", 0, "old")]);
    t.apply_item(&reply("a", 0, 5, "live"));
    let shown = t.view("t1");
    assert_eq!(shown[0].text, "live");
    assert!(!shown[0].cached);
}

#[test]
fn seeding_needs_an_open_empty_thread() {
    let mut t = Timelines::default();
    assert!(!t.seed("t1", vec![cached_view("a", 0, "x")]), "not open");
    t.track("t1");
    t.apply_item(&reply("b", 0, 5, "live"));
    assert!(!t.seed("t1", vec![cached_view("a", 1, "x")]), "not empty");
    assert_eq!(texts(&t), vec!["live".to_string()]);
}

#[test]
fn frames_for_unopened_threads_are_dropped() {
    let mut t = Timelines::default();
    assert_eq!(t.apply_item(&reply("a", 1, 1, "x")), Update::default());
    assert_eq!(t.apply_append(&append("a", 2, 1, "y")), Update::default());
    assert!(t.view("t1").is_empty());
}

#[test]
fn appends_extend_and_are_idempotent() {
    let mut t = Timelines::default();
    t.track("t1");
    t.apply_item(&reply("a", 1, 1, "Hel"));
    assert!(t.apply_append(&append("a", 2, 3, "lo")).changed);
    assert_eq!(texts(&t), ["Hello"]);
    // A duplicate adds nothing.
    assert_eq!(t.apply_append(&append("a", 2, 3, "lo")), Update::default());
    assert_eq!(texts(&t), ["Hello"]);
}

#[test]
fn gap_or_unknown_item_asks_for_a_reload() {
    let mut t = Timelines::default();
    t.track("t1");
    assert!(
        t.apply_append(&append("a", 1, 3, "lo")).refetch,
        "unknown item"
    );
    t.apply_item(&reply("a", 1, 1, "He"));
    assert!(t.apply_append(&append("a", 2, 5, "x")).refetch, "gap");
    assert_eq!(texts(&t), ["He"]);
}

#[test]
fn items_come_out_in_ordinal_order_whatever_the_arrival_order() {
    let mut t = Timelines::default();
    t.track("t1");
    t.apply_item(&reply("c", 30, 1, "third"));
    t.apply_item(&reply("a", 10, 1, "first"));
    t.merge_page("t1", &[reply("b", 20, 1, "second")], true, false);
    assert_eq!(texts(&t), ["first", "second", "third"]);
}

#[test]
fn a_stale_page_does_not_undo_newer_text() {
    let mut t = Timelines::default();
    t.track("t1");
    // The page of the opening: it says that older items exist, which is a change by itself.
    t.merge_page("t1", &[reply("a", 1, 1, "")], true, false);
    t.apply_item(&reply("a", 1, 1, "He"));
    t.apply_append(&append("a", 5, 2, "llo"));
    let u = t.merge_page("t1", &[reply("a", 1, 1, "He")], true, true);
    assert!(!u.changed);
    assert_eq!(texts(&t), ["Hello"]);
    let u = t.merge_page("t1", &[reply("a", 1, 9, "Hello world")], true, true);
    assert!(u.changed);
    assert_eq!(texts(&t), ["Hello world"]);
}

#[test]
fn an_approval_is_announced_once() {
    let mut t = Timelines::default();
    t.track("t1");
    let u = t.apply_item(&approval("i1", "r1", None));
    assert_eq!(u.approvals, ["r1"]);
    // The same request again (an update, then a page reload): no second announcement.
    assert!(
        t.apply_item(&approval("i1", "r1", None))
            .approvals
            .is_empty()
    );
    assert!(
        t.merge_page("t1", &[approval("i1", "r1", None)], true, true)
            .approvals
            .is_empty()
    );
    // A decided request is not announced.
    let decided = Some(ApprovalDecision::ApproveOnce);
    assert!(
        t.apply_item(&approval("i2", "r2", decided))
            .approvals
            .is_empty()
    );
}

#[test]
fn an_approval_in_a_thread_that_is_not_open_is_announced_once() {
    let mut t = Timelines::default();
    // Not tracked: nothing is kept, the approval is still announced.
    let u = t.apply_item(&approval("i1", "r1", None));
    assert_eq!(u.approvals, ["r1"]);
    assert!(!u.changed);
    assert!(!t.is_open("t1"));
    assert!(
        t.apply_item(&approval("i1", "r1", None))
            .approvals
            .is_empty()
    );
    // Opening the thread afterwards does not announce it again, nor does a page reload.
    t.track("t1");
    assert!(
        t.merge_page("t1", &[approval("i1", "r1", None)], true, true)
            .approvals
            .is_empty()
    );
    // A decided request is not announced, tracked or not.
    let decided = Some(ApprovalDecision::ApproveOnce);
    assert!(
        t.apply_item(&approval("i9", "r9", decided))
            .approvals
            .is_empty()
    );
}

#[test]
fn announced_requests_are_remembered_up_to_a_bound() {
    let mut a = Announced::default();
    assert!(a.insert("first"));
    assert!(!a.insert("first"));
    for n in 0..MAX_ANNOUNCED {
        a.insert(&format!("r{n}"));
    }
    assert!(a.seen.len() <= MAX_ANNOUNCED);
    // The oldest was forgotten, the newest is kept.
    assert!(a.insert("first"));
    assert!(!a.insert(&format!("r{}", MAX_ANNOUNCED - 1)));
}

#[test]
fn opening_a_thread_remembers_pending_approvals_without_announcing() {
    let mut t = Timelines::default();
    t.track("t1");
    let u = t.merge_page("t1", &[approval("i1", "r1", None)], true, false);
    assert!(u.approvals.is_empty());
    assert!(
        t.apply_item(&approval("i1", "r1", None))
            .approvals
            .is_empty()
    );
}

#[test]
fn only_the_most_recent_threads_are_kept() {
    let mut t = Timelines::default();
    for n in 0..=MAX_OPEN {
        t.track(&format!("t{n}"));
    }
    assert_eq!(t.open_ids().len(), MAX_OPEN);
    assert!(!t.open_ids().contains(&"t0".to_string()));
}

#[test]
fn refetch_runs_are_coalesced() {
    let mut t = Timelines::default();
    t.track("t1");
    assert!(t.begin_refetch("t1"));
    assert!(!t.begin_refetch("t1"));
    assert!(!t.begin_refetch("t1"));
    assert!(!t.end_refetch("t1"), "asked again meanwhile: one more run");
    assert!(t.end_refetch("t1"));
    assert!(t.begin_refetch("t1"));
}

#[test]
fn invalid_thread_ids_are_refused() {
    assert!(valid_thread_id("thr_0198-a.b"));
    assert!(!valid_thread_id(""));
    assert!(!valid_thread_id("a/../b"));
    assert!(!valid_thread_id("a?x=1"));
}

fn decided(id: &str, request_id: &str) -> TurnItem {
    let mut i = approval(id, request_id, Some(ApprovalDecision::ApproveOnce));
    i.updated_at_ms = 2;
    i
}

#[test]
fn a_decision_and_the_end_of_streaming_are_changes() {
    let mut t = Timelines::default();
    t.track("t1");
    t.apply_item(&approval("i1", "r1", None));
    assert!(matches!(
        t.view("t1")[0].kind,
        TimelineKind::Approval { pending: true, .. }
    ));
    let u = t.apply_item(&decided("i1", "r1"));
    assert!(u.changed && u.approvals.is_empty());
    assert!(matches!(
        t.view("t1")[0].kind,
        TimelineKind::Approval { pending: false, .. }
    ));
    // Same text, streaming off.
    t.apply_item(&reply("a", 9, 1, "done"));
    assert!(t.view("t1").iter().any(|i| i.id == "a" && i.streaming));
    let mut fin = reply("a", 9, 2, "done");
    fin.kind = TurnItemKind::AssistantMessage {
        text: "done".into(),
        streaming: false,
    };
    assert!(t.apply_item(&fin).changed);
    assert!(t.view("t1").iter().any(|i| i.id == "a" && !i.streaming));
}

#[test]
fn truncate_during_a_page_fetch_runs_one_more_fetch() {
    let mut t = Timelines::default();
    t.track("thr");
    assert!(t.begin_refetch("thr"));
    t.apply_truncate("thr", 3);
    assert!(!t.end_refetch("thr"), "a second run is due");
    assert!(t.end_refetch("thr"));
    // Without a fetch in flight nothing is owed.
    t.apply_truncate("thr", 1);
    assert!(t.begin_refetch("thr"));
    assert!(t.end_refetch("thr"));
}

#[test]
fn truncation_marks_never_repeat_across_a_re_track() {
    let mut t = Timelines::default();
    assert_eq!(t.truncation_mark("thr"), None);
    t.track("thr");
    let opened = t.truncation_mark("thr").unwrap();
    t.track("thr"); // already open: unchanged
    assert_eq!(t.truncation_mark("thr"), Some(opened));
    t.apply_truncate("thr", 0);
    let first = t.truncation_mark("thr").unwrap();
    assert!(first > opened);
    // Dropped and opened again (no truncation in between): still a new mark.
    t.remove_thread("thr");
    t.track("thr");
    let again = t.truncation_mark("thr").unwrap();
    assert!(again > first);
    t.apply_truncate("thr", 0);
    assert!(t.truncation_mark("thr").unwrap() > again);
    // Other threads do not matter to this one's mark being different from before.
    t.apply_truncate("other", 0);
    assert!(t.truncation_mark("other").is_none());
}

#[test]
fn a_page_for_a_thread_no_longer_open_is_not_kept() {
    let mut t = Timelines::default();
    t.track("thr");
    t.remove_thread("thr");
    let up = t.merge_page("thr", &[reply("a", 1, 1, "x")], false, true);
    assert_eq!(up, Update::default());
    assert!(!t.is_open("thr"));
    assert!(t.view("thr").is_empty());
}

#[test]
fn truncate_drops_items_from_the_ordinal() {
    let mut t = Timelines::default();
    t.track("t1");
    for (n, o) in [("a", 1), ("b", 2), ("c", 3)] {
        t.apply_item(&reply(n, o, 1, n));
    }
    let u = t.apply_truncate("t1", 2);
    assert!(u.changed);
    assert_eq!(texts(&t), ["a"]);
    assert!(!t.apply_truncate("t1", 2).changed);
    assert!(!t.apply_truncate("other", 0).changed);
    assert!(t.remove_thread("t1"));
    assert!(!t.remove_thread("t1"));
}

#[test]
fn a_page_drops_items_it_no_longer_lists_inside_its_range() {
    let mut t = Timelines::default();
    t.track("t1");
    for (n, o) in [("a", 1), ("b", 2), ("c", 3), ("d", 4)] {
        t.apply_item(&reply(n, o, 1, n));
    }
    // Page of 2..=3 with earlier items: "c" is gone, "a" (below) and "d" (above) stay.
    let page = [reply("b", 2, 1, "b"), reply("e", 3, 1, "e")];
    let u = t.merge_page("t1", &page, true, true);
    assert!(u.changed);
    assert_eq!(texts(&t), ["a", "b", "e", "d"]);
    // Without earlier items the range starts at 0: "a" goes too.
    t.merge_page("t1", &page, false, true);
    assert_eq!(texts(&t), ["b", "e", "d"]);
    // An empty page proves nothing.
    assert!(!t.merge_page("t1", &[] as &[TurnItem], false, true).changed);
}

#[test]
fn use_keeps_a_thread_from_being_evicted() {
    let mut t = Timelines::default();
    t.track("hot");
    for n in 0..MAX_OPEN - 1 {
        t.track(&format!("t{n}"));
    }
    t.apply_item(&{
        let mut i = reply("a", 1, 1, "x");
        i.thread_id = "hot".into();
        i
    });
    t.track("newcomer");
    assert!(t.open_ids().contains(&"hot".to_string()));
    assert!(!t.open_ids().contains(&"t0".to_string()));
}

/// Fetches that keep being asked for: spaced by 500 ms, three in a row at most.
#[tokio::test(start_paused = true)]
async fn refetches_are_spaced_and_capped() {
    let timelines = Mutex::new(Timelines::default());
    lock(&timelines).track("t1");
    let calls = Arc::new(AtomicUsize::new(0));
    let started = Instant::now();
    let stamps = Mutex::new(Vec::new());
    assert!(lock(&timelines).begin_refetch("t1"));
    let fetch = || {
        calls.fetch_add(1, SeqCst);
        lock(&stamps).push(started.elapsed());
        // Asked again while this one runs.
        lock(&timelines).begin_refetch("t1");
        async { Ok::<Page, ClientError>(Page::default()) }
    };
    refetch_loop(&timelines, "t1", fetch, |_| {}).await;
    assert_eq!(calls.load(SeqCst), REFETCH_STREAK as usize);
    let stamps = lock(&stamps).clone();
    for w in stamps.windows(2) {
        assert!(w[1] - w[0] >= REFETCH_MIN_INTERVAL, "{stamps:?}");
    }
    // The cap holds until something applies, then fetches work again.
    assert!(lock(&timelines).begin_refetch("t1"));
    let before = calls.load(SeqCst);
    refetch_loop(
        &timelines,
        "t1",
        || {
            calls.fetch_add(1, SeqCst);
            async { Ok::<Page, ClientError>(Page::default()) }
        },
        |_| {},
    )
    .await;
    assert_eq!(calls.load(SeqCst), before, "capped: no fetch");
    lock(&timelines).apply_item(&reply("a", 1, 1, "x"));
    assert!(lock(&timelines).begin_refetch("t1"));
    refetch_loop(
        &timelines,
        "t1",
        || {
            calls.fetch_add(1, SeqCst);
            async { Ok::<Page, ClientError>(Page::default()) }
        },
        |_| {},
    )
    .await;
    assert_eq!(calls.load(SeqCst), before + 1);
}

/// The foreign `Logger` runs inside `tracing` events: none may fire under the timelines lock.
#[tokio::test(start_paused = true)]
async fn a_failed_reload_logs_after_the_timelines_lock_is_released() {
    use tracing_subscriber::layer::SubscriberExt;
    struct Probe {
        timelines: Arc<Mutex<Timelines>>,
        held: Arc<AtomicUsize>,
        seen: Arc<AtomicUsize>,
    }
    impl<S: tracing::Subscriber> tracing_subscriber::Layer<S> for Probe {
        fn on_event(&self, _: &tracing::Event<'_>, _: tracing_subscriber::layer::Context<'_, S>) {
            self.seen.fetch_add(1, SeqCst);
            if self.timelines.try_lock().is_err() {
                self.held.fetch_add(1, SeqCst);
            }
        }
    }
    let timelines = Arc::new(Mutex::new(Timelines::default()));
    let (held, seen) = (Arc::new(AtomicUsize::new(0)), Arc::new(AtomicUsize::new(0)));
    let probe = Probe {
        timelines: Arc::clone(&timelines),
        held: Arc::clone(&held),
        seen: Arc::clone(&seen),
    };
    let _default = tracing::subscriber::set_default(tracing_subscriber::registry().with(probe));
    lock(&timelines).track("t1");
    assert!(lock(&timelines).begin_refetch("t1"));
    refetch_loop(
        &timelines,
        "t1",
        || async {
            Err::<Page, ClientError>(ClientError::Network {
                detail: "down".into(),
            })
        },
        |_| {},
    )
    .await;
    assert!(seen.load(SeqCst) >= 1, "the failure is logged");
    assert_eq!(held.load(SeqCst), 0, "logged while the lock was held");
}

#[test]
fn describe_has_text_for_every_row_kind() {
    let todo = TurnItemKind::TodoList {
        items: vec![
            fondation_protocol::TodoEntry {
                title: "a".into(),
                status: "completed".into(),
            },
            fondation_protocol::TodoEntry {
                title: "b".into(),
                status: "pending".into(),
            },
        ],
    };
    assert_eq!(describe(&todo).text, "Todo list: 1/2 done");
    let sub = TurnItemKind::Subagent {
        subagent_id: "s1".into(),
        role: "reviewer".into(),
        child_thread_id: None,
        status: "running".into(),
        title: None,
        started_at_ms: None,
        ended_at_ms: None,
        pending_request_kind: None,
    };
    assert_eq!(describe(&sub).text, "Subagent reviewer (running)");
    let report = TurnItemKind::SubagentReport {
        child_thread_id: "c1".into(),
        title: "Check the tests".into(),
        outcome: "completed".into(),
        summary: "All pass.".into(),
    };
    assert_eq!(
        describe(&report).text,
        "Check the tests (completed): All pass."
    );
    let q = TurnItemKind::UserInputRequest {
        request_id: "q1".into(),
        prompt: "Which one?".into(),
        options: vec![],
        answer: None,
        answer_attachments: vec![],
        multi_select: false,
        questions: vec![],
        answers: Default::default(),
        dismissible: false,
    };
    let d = describe(&q);
    assert_eq!(d.text, "Which one?");
    assert_eq!(
        d.kind,
        TimelineKind::Question {
            request_id: "q1".into(),
            pending: true
        }
    );
}

fn wire_item(id: &str, ordinal: u64) -> Value {
    serde_json::json!({"id": id, "thread_id": "t1", "run_id": "r1", "ordinal": ordinal, "created_at_ms": 0,
        "updated_at_ms": 1, "kind": {"type": "user_message", "text": "x", "attachments": [], "is_steer": false}})
}
fn wire_thread() -> Value {
    serde_json::json!({"id":"t1","project_id":"p","title":"T","provider_instance_id":"claude-default",
        "runtime_mode":"full_access","interaction_mode":"default","run_state":{"kind":"idle"},
        "last_seq":1,"pending_approvals":0,"diff_added":0,"diff_removed":0,"updated_at_ms":0})
}

#[test]
fn a_page_skips_the_items_it_cannot_read_instead_of_failing() {
    let mut bad = wire_item("bad", 2);
    bad["kind"] = serde_json::json!({"type": 42});
    let page = serde_json::json!({"thread": wire_thread(), "items": [wire_item("a", 1), bad, "not an item", null, wire_item("c", 3)],
        "has_earlier": true, "gap_before_ordinal": null, "total_items": 9});
    let p = Page::from(serde_json::from_str::<WirePage>(&page.to_string()).unwrap());
    let ids: Vec<&str> = p.items.iter().map(|i| i.item.id.as_str()).collect();
    assert_eq!(
        (ids, p.has_earlier, p.total_items),
        (vec!["a", "c"], true, 9)
    );
    // An older machine: no list, no count.
    let p = Page::from(
        serde_json::from_str::<WirePage>(&serde_json::json!({"thread": wire_thread()}).to_string())
            .unwrap(),
    );
    assert_eq!((p.items.len(), p.has_earlier, p.total_items), (0, false, 0));
    assert!(serde_json::from_str::<WirePage>(r#"{"items": []}"#).is_err());
}
