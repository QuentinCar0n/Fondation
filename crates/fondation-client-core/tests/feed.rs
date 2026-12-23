//! `feed_timeline`: the rows a `TimelineModel` gives follow the open thread of the client, and only
//! what changed is given again.

mod support;

use std::sync::Arc;
use std::time::{Duration, Instant};

use fondation_client_core::TimelineFeed;
use fondation_client_core::logic::timeline::{
    TimelineCard, TimelineFolds, TimelineModel, TimelineOptions, TimelineRow, TimelineRowContent,
};
use fondation_orchestrator::Decision;
use fondation_protocol::{DomainEvent, TurnItem, TurnItemKind};
use serde_json::json;
use support::rig::{Rig, Via, new_client, rig, until};

const OPEN: TimelineFeed = TimelineFeed {
    open: true,
    cached: false,
};

fn message(thread: &str, ordinal: u64) -> TurnItem {
    TurnItem {
        id: format!("{thread}_i{ordinal}"),
        thread_id: thread.into(),
        run_id: "run_1".into(),
        ordinal,
        created_at_ms: ordinal as i64,
        updated_at_ms: ordinal as i64,
        kind: TurnItemKind::UserMessage {
            text: format!("message {ordinal}"),
            attachments: vec![],
            is_steer: false,
            sender: None,
        },
    }
}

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

fn add(r: &Rig, ordinals: std::ops::RangeInclusive<u64>) {
    let item = |n| DomainEvent::TurnItemUpserted(message("t1", n));
    commit(r, ordinals.map(item).collect());
}

fn model() -> Arc<TimelineModel> {
    let folds = Arc::new(TimelineFolds::new());
    Arc::new(TimelineModel::new(TimelineOptions::default(), folds))
}

fn text(row: &TimelineRow) -> String {
    match &row.content {
        TimelineRowContent::Item { entry } => match &entry.card {
            TimelineCard::User { message } => message.text.clone(),
            TimelineCard::Assistant { reply } => reply.text.clone(),
            other => format!("{other:?}"),
        },
        other => format!("{other:?}"),
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn a_model_follows_the_thread_window_by_window() {
    let r = rig(Via::Direct).await;
    r.create_thread("t1").await;
    let held = r.rt.store.get_thread_page("t1", None, 10).unwrap();
    let held = held.items.iter().map(|i| i.ordinal).max().unwrap_or(0);
    add(&r, held + 1..=700);
    let (c, m) = (&r.client, model());
    let closed = TimelineFeed {
        open: false,
        cached: false,
    };
    assert_eq!(c.feed_timeline("t1".into(), m.clone()), closed);
    c.open_thread("t1".into()).await.unwrap();
    assert_eq!(c.feed_timeline("t1".into(), m.clone()), OPEN);
    let first = m.update();
    assert_eq!((first.from, first.rows.len()), (0, 80));
    assert!(first.has_earlier && first.total_items == 700);

    // Nothing new: nothing given.
    c.feed_timeline("t1".into(), m.clone());
    assert!(m.update().rows.is_empty());

    // Older items come before, a jump leaves a hole.
    c.load_earlier("t1".into()).await.unwrap();
    c.load_around("t1".into(), 100).await.unwrap();
    c.feed_timeline("t1".into(), m.clone());
    let all = m.rows();
    assert_eq!(all.total, 180);
    let holes: Vec<_> = all.rows.iter().filter(|r| r.gap.is_some()).collect();
    assert_eq!(holes.len(), 1);
    assert_eq!(holes[0].first_ordinal, 541);

    // One more message is one more row; a truncation takes rows away.
    r.online().await;
    add(&r, 701..=701);
    until("the new message", || {
        c.feed_timeline("t1".into(), m.clone());
        let u = m.update();
        u.total == 181 && {
            assert_eq!((u.from, u.removed), (180, 0));
            assert_eq!(u.rows.iter().map(text).collect::<Vec<_>>(), ["message 701"]);
            true
        }
    })
    .await;
    let cut = DomainEvent::ThreadTruncated {
        thread_id: "t1".into(),
        from_ordinal: 691,
    };
    commit(&r, vec![cut]);
    until("truncated", || {
        c.feed_timeline("t1".into(), m.clone());
        m.update().total == 170
    })
    .await;
}

#[tokio::test(flavor = "multi_thread")]
async fn the_offline_copy_gives_the_same_rows_marked_as_cached() {
    let r = rig(Via::Direct).await;
    r.create_thread("t1").await;
    r.dispatch(
        json!({"type": "send_turn", "thread_id": "t1", "run_id": "run_1",
        "text": "hello cache", "attachments": []}),
    )
    .await;
    let m = model();
    r.client.open_thread("t1".into()).await.unwrap();
    let end = Instant::now() + Duration::from_secs(20);
    let settled = || {
        let page = r.client.thread_page("t1".into());
        let status = page.and_then(|p| p.thread).map(|t| t.status);
        let items = r.client.timeline("t1".into());
        let answered = items
            .iter()
            .any(|i| i.item_type == "assistant_message" && !i.streaming);
        answered && !matches!(status.as_deref(), Some("running" | "starting"))
    };
    while !settled() {
        assert!(Instant::now() < end);
        r.client.open_thread("t1".into()).await.unwrap();
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert_eq!(r.client.feed_timeline("t1".into(), m.clone()), OPEN);
    let live: Vec<_> = m.rows().rows.iter().map(text).collect();
    let data = r.data;
    drop(r.client);

    let (b, ..) = new_client(data.path());
    assert!(b.open_thread("t1".into()).await.is_err());
    let m = model();
    let feed = b.feed_timeline("t1".into(), m.clone());
    assert!(feed.open && feed.cached);
    let cached: Vec<_> = m.rows().rows.iter().map(text).collect();
    assert!(cached.iter().any(|t| t == "hello cache"));
    assert_eq!(cached, live);
}
