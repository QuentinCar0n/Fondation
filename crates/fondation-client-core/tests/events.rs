//! `subscribe_events` and `StreamResynced` against a real daemon, directly and through the
//! Connect bridge.

mod support;

use fondation_client_core::ClientEvent;
use fondation_protocol::DomainEvent;
use serde_json::{Value, json};
use support::rig::{BOTH, Rig, rig, until};

fn raw(r: &Rig) -> Vec<(String, Option<String>, Value)> {
    r.events
        .all()
        .into_iter()
        .filter_map(|e| match e {
            ClientEvent::StreamEvent {
                name,
                thread_id,
                payload_json,
            } => Some((
                name,
                thread_id,
                serde_json::from_str(&payload_json).unwrap(),
            )),
            _ => None,
        })
        .collect()
}

fn resyncs(r: &Rig) -> usize {
    r.events
        .all()
        .iter()
        .filter(|e| **e == ClientEvent::StreamResynced)
        .count()
}

fn journal(n: usize) -> DomainEvent {
    DomainEvent::BotJournal {
        bot_id: "b1".into(),
        entry: json!({ "n": n }),
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn chosen_events_come_in_order_and_the_others_not_at_all() {
    for via in BOTH {
        let r = rig(via).await;
        r.client
            .subscribe_events(vec!["bot.*".into(), "thread_upserted".into()]);
        r.online().await;
        until("first resync", || resyncs(&r) == 1).await;
        r.create_thread("t1").await;
        for n in 0..500 {
            r.rt.events_tx.send((0, journal(n))).unwrap();
        }
        r.rt.events_tx
            .send((0, DomainEvent::BotsStopped { stopped: true }))
            .unwrap();
        r.rt.events_tx.send((0, journal(500))).unwrap();
        until("all events", || {
            raw(&r).iter().any(|(_, _, p)| p["entry"]["n"] == 500)
        })
        .await;
        let got = raw(&r);
        let ns: Vec<u64> = got
            .iter()
            .filter(|(n, ..)| n == "bot.journal")
            .map(|(_, _, p)| p["entry"]["n"].as_u64().unwrap())
            .collect();
        assert_eq!(ns, (0..=500).collect::<Vec<_>>(), "{via:?}");
        assert!(got.iter().all(|(n, ..)| n != "bots.stopped"));
        let thread = got.iter().find(|(n, ..)| n == "thread_upserted").unwrap();
        assert_eq!(thread.1.as_deref(), Some("t1"));
        assert_eq!(thread.2["title"], "Thread t1");
        // Nothing wanted: nothing comes.
        r.client.subscribe_events(vec![]);
        let before = raw(&r).len();
        r.rt.events_tx.send((0, journal(501))).unwrap();
        tokio::time::sleep(std::time::Duration::from_millis(300)).await;
        assert_eq!(raw(&r).len(), before);
    }
}

/// The terminal's screen is pushed as frames that are no events.
#[tokio::test(flavor = "multi_thread")]
async fn terminal_frames_come_by_their_frame_name() {
    use fondation_client_core::{RequestMethod, RequestOptions};
    for via in BOTH {
        let r = rig(via).await;
        r.client.subscribe_events(vec!["terminal_grid_diff".into()]);
        r.online().await;
        let post = |path: &str, body: Value| {
            r.client.request(
                RequestMethod::Post,
                path.into(),
                vec![],
                Some(body.to_string()),
                RequestOptions::default(),
            )
        };
        let cwd = r.daemon_dir.path().join("demo-root");
        post(
            "/api/terminals",
            json!({"terminal_id": "term1", "cwd": cwd.to_string_lossy(), "cols": 80, "rows": 24}),
        )
        .await
        .unwrap();
        until("a grid diff", || {
            raw(&r).iter().any(|(n, _, p)| {
                n == "terminal_grid_diff" && p["terminal_id"] == "term1" && p["cols"] == 80
            })
        })
        .await;
    }
}

/// The rule of a reconnection: what happened in between is lost, and `StreamResynced` says so
/// before any newer event.
#[tokio::test(flavor = "multi_thread")]
async fn a_reconnection_is_announced_before_the_events_that_follow_it() {
    let r = rig(support::rig::Via::Bridge).await;
    r.client.subscribe_events(vec!["*".into()]);
    r.online().await;
    until("first resync", || resyncs(&r) == 1).await;
    r.rt.events_tx.send((0, journal(1))).unwrap();
    until("event 1", || raw(&r).len() == 1).await;
    r.fake.as_ref().unwrap().kill_links();
    until("second resync", || resyncs(&r) == 2).await;
    r.rt.events_tx.send((0, journal(2))).unwrap();
    until("event 2", || raw(&r).len() == 2).await;
    let order: Vec<_> = r
        .events
        .all()
        .into_iter()
        .filter_map(|e| match e {
            ClientEvent::StreamResynced => Some("resync".to_string()),
            ClientEvent::StreamEvent { name, .. } => Some(name),
            _ => None,
        })
        .collect();
    assert_eq!(order, ["resync", "bot.journal", "resync", "bot.journal"]);
}
