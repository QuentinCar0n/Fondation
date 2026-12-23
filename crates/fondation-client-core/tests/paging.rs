//! Views, windows of a long thread, several open threads and read state, against a real daemon on
//! both transports. The long thread is written in the daemon's store and announced on its stream,
//! as the daemon does with a turn.

mod support;

use fondation_client_core::{
    ClientError, ClientEvent, ConnectionState, ThreadView, TimelineItemView, TimelineKind,
};
use fondation_orchestrator::Decision;
use fondation_protocol::{DomainEvent, TurnItem, TurnItemKind};
use serde_json::{Value, json};
use support::rig::{BOTH, Rig, Via, new_client, rig, until};

fn item(thread: &str, ordinal: u64, kind: TurnItemKind) -> TurnItem {
    TurnItem {
        id: format!("{thread}_i{ordinal}"),
        thread_id: thread.into(),
        run_id: "run_1".into(),
        ordinal,
        created_at_ms: ordinal as i64,
        updated_at_ms: ordinal as i64,
        kind,
    }
}

fn message(thread: &str, ordinal: u64) -> TurnItem {
    let kind = TurnItemKind::UserMessage {
        text: format!("message {ordinal}"),
        attachments: vec![],
        is_steer: false,
        sender: None,
    };
    item(thread, ordinal, kind)
}

/// Commits events in the daemon's store and sends them on its stream.
fn commit(r: &Rig, events: Vec<DomainEvent>) {
    let decision = Decision {
        events,
        effects: vec![],
        affected_thread_id: None,
    };
    let key = format!("k_{}", uuid::Uuid::new_v4());
    let (_, stored) = r.rt.store.commit_decision(&key, &decision, 1).unwrap();
    for e in stored {
        let _ = r.rt.events_tx.send(e);
    }
}

fn add(r: &Rig, items: Vec<TurnItem>) {
    commit(
        r,
        items
            .into_iter()
            .map(DomainEvent::TurnItemUpserted)
            .collect(),
    );
}

/// The ordinal of the last item the daemon made by itself (a new thread has one or none).
async fn long_thread(r: &Rig, id: &str, last: u64) {
    r.create_thread(id).await;
    let page = r.rt.store.get_thread_page(id, None, 10).unwrap();
    let held = page.items.iter().map(|i| i.ordinal).max().unwrap_or(0);
    add(r, (held + 1..=last).map(|n| message(id, n)).collect());
}

fn ordinals(r: &Rig, id: &str) -> Vec<u64> {
    r.client
        .timeline(id.into())
        .iter()
        .map(|i| i.ordinal)
        .collect()
}

fn range(from: u64, to: u64) -> Vec<u64> {
    (from..=to).collect()
}

#[tokio::test(flavor = "multi_thread")]
async fn a_long_thread_loads_by_windows() {
    for via in BOTH {
        let r = rig(via).await;
        long_thread(&r, "t1", 700).await;
        let c = &r.client;
        assert!(matches!(
            c.load_earlier("t1".into()).await,
            Err(ClientError::ThreadClosed)
        ));
        assert!(c.thread_page("t1".into()).is_none());
        c.open_thread("t1".into()).await.unwrap();
        assert_eq!(ordinals(&r, "t1"), range(621, 700), "{via:?}");
        let page = c.thread_page("t1".into()).unwrap();
        assert_eq!((page.has_earlier, page.total_items), (true, 700));
        assert_eq!(page.thread.unwrap().title, "Thread t1");
        assert!(page.gaps.is_empty() && !page.cached);

        assert!(c.load_earlier("t1".into()).await.unwrap());
        assert_eq!(ordinals(&r, "t1"), range(541, 700));
        // The same window asked twice at once is fetched once, and nothing is doubled.
        let (a, b) = tokio::join!(c.load_earlier("t1".into()), c.load_earlier("t1".into()));
        assert!(a.unwrap() && b.unwrap());
        assert_eq!(ordinals(&r, "t1"), range(461, 700));

        // A jump to an old message leaves a hole, filled 200 at a time.
        c.load_around("t1".into(), 100).await.unwrap();
        assert_eq!(
            ordinals(&r, "t1"),
            [range(91, 110), range(461, 700)].concat()
        );
        let gaps = c.thread_page("t1".into()).unwrap().gaps;
        assert_eq!(gaps.len(), 1);
        assert_eq!(
            (gaps[0].item_id.as_str(), gaps[0].missing),
            ("t1_i461", 350)
        );
        c.load_gap("t1".into(), "t1_i461".into()).await.unwrap();
        let gaps = c.thread_page("t1".into()).unwrap().gaps;
        assert_eq!(
            (gaps[0].item_id.as_str(), gaps[0].missing),
            ("t1_i261", 150)
        );
        c.load_gap("t1".into(), "t1_i261".into()).await.unwrap();
        assert_eq!(ordinals(&r, "t1"), range(91, 700));
        let page = c.thread_page("t1".into()).unwrap();
        assert!(page.gaps.is_empty() && page.has_earlier);

        // The newest page read again keeps the older windows.
        c.open_thread("t1".into()).await.unwrap();
        assert_eq!(ordinals(&r, "t1"), range(91, 700));
        assert!(c.load_earlier("t1".into()).await.unwrap());
        assert!(!c.load_earlier("t1".into()).await.unwrap(), "the beginning");
        assert_eq!(ordinals(&r, "t1").len(), 700);
        assert!(!c.load_earlier("t1".into()).await.unwrap(), "nothing more");
        // A truncation removes items from every window.
        r.online().await;
        commit(
            &r,
            vec![DomainEvent::ThreadTruncated {
                thread_id: "t1".into(),
                from_ordinal: 301,
            }],
        );
        until("truncated", || ordinals(&r, "t1").len() == 300).await;
    }
}

/// Offline for more than a page: the reconnection shows the newest items, keeps the older ones
/// and marks what is missing in between.
#[tokio::test(flavor = "multi_thread")]
async fn a_long_absence_leaves_a_gap_and_not_a_silent_hole() {
    let r = rig(Via::Direct).await;
    long_thread(&r, "t1", 50).await;
    r.client.open_thread("t1".into()).await.unwrap();
    add(&r, (51..=300).map(|n| message("t1", n)).collect());
    r.online().await;
    until("the newest page", || {
        ordinals(&r, "t1").last() == Some(&300)
    })
    .await;
    assert_eq!(ordinals(&r, "t1"), [range(1, 50), range(221, 300)].concat());
    let page = r.client.thread_page("t1".into()).unwrap();
    assert!(!page.has_earlier);
    assert_eq!((page.gaps[0].missing, page.total_items), (170, 300));
    r.client
        .load_gap("t1".into(), page.gaps[0].item_id.clone())
        .await
        .unwrap();
    assert_eq!(ordinals(&r, "t1"), range(1, 300));
}

#[tokio::test(flavor = "multi_thread")]
async fn several_threads_live_at_the_same_time_and_close_alone() {
    for via in BOTH {
        let r = rig(via).await;
        for id in ["a", "b", "c"] {
            long_thread(&r, id, 5).await;
        }
        r.online().await;
        for id in ["a", "b", "c"] {
            r.client.open_thread(id.into()).await.unwrap();
        }
        let mut open = r.client.open_threads();
        open.sort();
        assert_eq!(open, ["a", "b", "c"]);
        for id in ["a", "b", "c"] {
            add(&r, vec![message(id, 6)]);
        }
        until("all three live", || {
            ["a", "b", "c"].iter().all(|id| ordinals(&r, id).len() == 6)
        })
        .await;
        r.client.close_thread("b".into());
        for id in ["a", "b", "c"] {
            add(&r, vec![message(id, 7)]);
        }
        until("two still live", || {
            ordinals(&r, "a").len() == 7 && ordinals(&r, "c").len() == 7
        })
        .await;
        assert!(r.client.timeline("b".into()).is_empty(), "{via:?}");
        r.client.open_thread("b".into()).await.unwrap();
        assert_eq!(ordinals(&r, "b").len(), 7);
    }
}

fn find(r: &Rig, id: &str) -> Option<TimelineItemView> {
    r.client.timeline_item("t1".into(), id.into())
}

#[tokio::test(flavor = "multi_thread")]
async fn items_carry_their_fields_and_their_json() {
    for via in BOTH {
        let r = rig(via).await;
        long_thread(&r, "t1", 3).await;
        r.online().await;
        r.client.open_thread("t1".into()).await.unwrap();
        let command = |exit_code| {
            let mut i = item(
                "t1",
                4,
                TurnItemKind::CommandExecution {
                    command_id: "c1".into(),
                    command: "cargo test".into(),
                    cwd: Some("/w".into()),
                    exit_code,
                    duration_ms: exit_code.map(|_| 1200),
                },
            );
            i.updated_at_ms += i64::from(exit_code.is_some());
            i
        };
        add(&r, vec![command(None)]);
        until("the command", || find(&r, "t1_i4").is_some()).await;
        let v = find(&r, "t1_i4").unwrap();
        assert_eq!(v.kind, TimelineKind::Tool);
        assert_eq!(
            (v.item_type.as_str(), v.run_id.as_str()),
            ("command_execution", "run_1")
        );
        assert_eq!(v.details.as_ref().unwrap().exit_code, None);
        // The end of the command changes no text; it is still announced.
        let before = r.events.all().len();
        add(&r, vec![command(Some(1))]);
        until("the exit code", || {
            find(&r, "t1_i4").unwrap().details.unwrap().exit_code == Some(1)
        })
        .await;
        until("a delta", || {
            r.events.all()[before..]
                .iter()
                .any(|e| matches!(e, ClientEvent::TimelineDelta { thread_id } if thread_id == "t1"))
        })
        .await;
        // A page and an event give the same JSON of the item.
        let json = |id: &str| -> Value {
            let text = r.client.timeline_item_json("t1".into(), id.into()).unwrap();
            serde_json::from_str(&text).unwrap()
        };
        let live = json("t1_i4");
        assert_eq!(live["kind"]["cwd"], "/w");
        assert!(live.get("type").is_none());
        r.client.close_thread("t1".into());
        r.client.open_thread("t1".into()).await.unwrap();
        assert_eq!(json("t1_i4"), live, "{via:?}");
        // What is too heavy for the list is in the JSON.
        let visual = TurnItemKind::HtmlVisual {
            title: "Chart".into(),
            html: "<b>x</b>".into(),
            height_px: 300,
        };
        add(&r, vec![item("t1", 5, visual)]);
        until("the visual", || find(&r, "t1_i5").is_some()).await;
        assert_eq!(
            find(&r, "t1_i5").unwrap().details.unwrap().height_px,
            Some(300)
        );
        assert_eq!(json("t1_i5")["kind"]["html"], "<b>x</b>");
    }
}

fn listed(r: &Rig, id: &str) -> ThreadView {
    let shell = r.client.shell().unwrap();
    shell
        .active_threads
        .into_iter()
        .find(|t| t.id == id)
        .unwrap()
}

#[tokio::test(flavor = "multi_thread")]
async fn the_shell_carries_what_the_lists_show() {
    let r = rig(Via::Bridge).await;
    r.create_thread("t1").await;
    r.dispatch(json!({"type": "update_thread", "thread_id": "t1", "pinned": true}))
        .await;
    r.client.refresh_shell().await.unwrap();
    let shell = r.client.shell().unwrap();
    let env = shell.environment.unwrap();
    assert_eq!(env.name, shell.environment_name);
    assert!(!env.environment_id.is_empty() && !env.daemon_version.is_empty());
    let project = shell.projects.iter().find(|p| p.id == "p1").unwrap();
    assert!(!project.monogram.is_empty() && !project.is_no_project);
    let t = listed(&r, "t1");
    assert_eq!((t.status.as_str(), t.mode.as_str()), ("idle", "normal"));
    assert_eq!(t.runtime_mode, "auto");
    assert_eq!(t.interaction_mode, "default");
    assert_eq!(t.provider_instance_id, "replay");
    assert!(t.pinned && t.last_seq > 0);
}

#[tokio::test(flavor = "multi_thread")]
async fn read_state_follows_the_activity_and_survives_a_restart() {
    let r = rig(Via::Direct).await;
    long_thread(&r, "t1", 3).await;
    r.online().await;
    until("activity listed", || {
        r.client
            .shell()
            .is_some_and(|s| s.active_threads.iter().any(|t| t.id == "t1" && t.unread))
    })
    .await;
    r.client.refresh_shell().await.unwrap();
    r.client.mark_thread_visited("t1".into());
    let t = listed(&r, "t1");
    assert!(!t.unread && !t.marked_unread);
    r.client.mark_thread_unread("t1".into());
    let t = listed(&r, "t1");
    assert!(t.unread && t.marked_unread);
    r.client.mark_thread_visited("t1".into());
    // Something happens in it: unread again, without a mark.
    r.dispatch(json!({"type": "update_thread", "thread_id": "t1", "title": "Renamed"}))
        .await;
    until("unread again", || listed(&r, "t1").unread).await;
    assert!(!listed(&r, "t1").marked_unread);
    assert!(!r.client.is_thread_unread("t1".into(), 1));
    r.client.mark_thread_unread("t1".into());

    // Another client on the same folder, as the app started again: the cached shell shows it.
    until("the shell is cached", || {
        std::fs::metadata(r.data.path().join("client-cache.sqlite")).is_ok_and(|m| m.len() > 0)
    })
    .await;
    r.client.stop();
    let copy = tempfile::tempdir().unwrap();
    std::fs::copy(
        r.data.path().join("thread-visits.json"),
        copy.path().join("thread-visits.json"),
    )
    .unwrap();
    let (again, ..) = new_client(copy.path());
    again
        .attach(r.daemon_url.clone(), Some(r.daemon_token.clone()))
        .await
        .unwrap();
    assert_eq!(again.connection_state(), ConnectionState::Offline);
    let t = again.shell().unwrap().active_threads;
    assert!(t.iter().any(|t| t.id == "t1" && t.marked_unread));
}

/// Steers the agent has not read, checkpoints that can be restored, and the thread's own state
/// from its events.
#[tokio::test(flavor = "multi_thread")]
async fn a_page_tells_the_markers_of_its_rows() {
    use fondation_protocol::RunState;
    let r = rig(Via::Direct).await;
    long_thread(&r, "t1", 2).await;
    r.online().await;
    r.client.open_thread("t1".into()).await.unwrap();
    let steer = |n| {
        item(
            "t1",
            n,
            TurnItemKind::UserMessage {
                text: "steer".into(),
                attachments: vec![],
                is_steer: true,
                sender: None,
            },
        )
    };
    let mark = |n, git_ref: &str| {
        let kind = TurnItemKind::Checkpoint {
            checkpoint_id: format!("cp{n}"),
            git_ref: git_ref.into(),
            added: 0,
            removed: 0,
        };
        item("t1", n, kind)
    };
    add(&r, vec![mark(3, "none"), mark(4, "abc"), steer(5)]);
    let page = || r.client.thread_page("t1".into()).unwrap();
    until("items", || ordinals(&r, "t1").len() == 5).await;
    assert_eq!(page().checkpoint_ordinals, [4]);
    assert!(page().unread_steer_ids.is_empty(), "no turn is running");
    let mut thread = r.rt.store.get_thread_page("t1", None, 1).unwrap().thread;
    thread.run_state = RunState::Running {
        run_id: "run_1".into(),
        started_at_ms: 42,
        pending_steers: vec![],
    };
    commit(&r, vec![DomainEvent::ThreadUpserted(thread)]);
    until("running", || {
        page().thread.is_some_and(|t| t.status == "running")
    })
    .await;
    assert_eq!(page().thread.unwrap().run_started_at_ms, Some(42));
    assert_eq!(page().unread_steer_ids, ["t1_i5"]);
    let reply = TurnItemKind::AssistantMessage {
        text: "read".into(),
        streaming: false,
    };
    add(&r, vec![item("t1", 6, reply)]);
    until("the steer is read", || page().unread_steer_ids.is_empty()).await;
}

/// One shell carries 1000 active threads: the rest is paged.
#[tokio::test(flavor = "multi_thread")]
async fn the_shell_lists_every_active_thread_past_its_cap() {
    let r = rig(Via::Bridge).await;
    r.create_thread("t0").await;
    let thread = r.rt.store.get_thread_page("t0", None, 1).unwrap().thread;
    let more = (1..1705)
        .map(|n| {
            let mut t = thread.clone();
            t.id = format!("t{n}");
            DomainEvent::ThreadUpserted(t)
        })
        .collect();
    commit(&r, more);
    r.client.refresh_shell().await.unwrap();
    let mut ids: Vec<String> = r
        .client
        .shell()
        .unwrap()
        .active_threads
        .into_iter()
        .map(|t| t.id)
        .collect();
    ids.sort();
    ids.dedup();
    assert_eq!(ids.len(), 1705);
}
