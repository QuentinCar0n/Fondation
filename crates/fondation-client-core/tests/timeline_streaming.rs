//! Replies written in small chunks: the daemon sends appends and periodic whole snapshots, and
//! the timeline must end with exactly the final text. Alone in its binary because it sets an
//! environment variable of the replay provider.

mod support;

use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use fondation_client_core::logic::timeline::{
    TimelineCard, TimelineFolds, TimelineModel, TimelineOptions, TimelineRow, TimelineRowContent,
};
use fondation_client_core::{
    ClientEvent, ClientObserver, ConnectionState, FondationClient, LogLevel, Logger, SecureStore,
    TimelineKind,
};
use serde_json::json;

struct NoStore;
impl SecureStore for NoStore {
    fn get(&self, _: String) -> Option<String> {
        None
    }
    fn set(&self, _: String, _: String) {}
    fn remove(&self, _: String) {}
}
struct Quiet(Mutex<usize>);
impl ClientObserver for Quiet {
    fn on_event(&self, e: ClientEvent) {
        if matches!(e, ClientEvent::TimelineDelta { .. }) {
            *self.0.lock().unwrap() += 1;
        }
    }
}
struct NoLog;
impl Logger for NoLog {
    fn log(&self, _: LogLevel, _: String) {}
}

async fn dispatch(base: &str, token: &str, n: usize, command: serde_json::Value) {
    let resp = reqwest::Client::new()
        .post(format!("{base}/api/dispatch"))
        .bearer_auth(token)
        .json(
            &json!({"idempotency_key": format!("k_00000000-0000-4000-8000-{n:012}"),
                      "command": command}),
        )
        .send()
        .await
        .unwrap();
    assert!(resp.status().is_success(), "{}", resp.status());
}

#[tokio::test(flavor = "multi_thread")]
async fn chunked_reply_ends_complete() {
    // Single test of this binary: nothing else reads the variables.
    unsafe {
        std::env::set_var("FONDATION_REPLAY_STREAM_CHARS", "7");
        std::env::set_var("FONDATION_REPLAY_STREAM_DELAY_MS", "15");
    }
    let daemon = support::TestDaemon::start().await;
    let (base, token) = (daemon.url(), daemon.api_token.clone());
    let root = daemon.dir.path().join("proj");
    std::fs::create_dir_all(&root).unwrap();
    dispatch(
        &base,
        &token,
        1,
        json!({"type": "create_project", "project_id": "p1", "name": "demo",
               "root_path": root.to_string_lossy()}),
    )
    .await;
    dispatch(
        &base,
        &token,
        2,
        json!({"type": "create_thread", "thread_id": "thr_1", "project_id": "p1",
               "title": "T", "provider_instance_id": "replay", "model_id": null,
               "runtime_mode": "supervised", "interaction_mode": "default",
               "use_worktree": false, "base_branch": null}),
    )
    .await;
    let data = tempfile::tempdir().unwrap();
    let obs = Arc::new(Quiet(Mutex::new(0)));
    let c = FondationClient::new(
        data.path().to_string_lossy().into_owned(),
        Arc::new(NoStore),
        obs.clone(),
        Arc::new(NoLog),
    )
    .unwrap();
    c.attach(base.clone(), Some(token.clone())).await.unwrap();
    c.start();
    let end = Instant::now() + Duration::from_secs(5);
    while c.connection_state() != ConnectionState::Online {
        assert!(Instant::now() < end, "not online");
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    c.open_thread("thr_1".into()).await.unwrap();

    // Long enough for the daemon to send a whole snapshot among the appends (every 64th).
    let reply: String = (0..140)
        .map(|n| format!("mot{n} é🚀 "))
        .collect::<String>()
        .trim_end()
        .to_string();
    dispatch(
        &base,
        &token,
        3,
        json!({"type": "send_turn", "thread_id": "thr_1", "run_id": "run_1",
               "text": format!("/echo {reply}"), "attachments": []}),
    )
    .await;
    let end = Instant::now() + Duration::from_secs(30);
    let model = Arc::new(TimelineModel::new(
        TimelineOptions::default(),
        Arc::new(TimelineFolds::new()),
    ));
    let mut rows: Vec<TimelineRow> = Vec::new();
    // Updates that gave one row alone: a piece of the reply.
    let mut alone = 0;
    let mut follow = || {
        c.feed_timeline("thr_1".into(), model.clone());
        let u = model.update();
        alone += usize::from(u.rows.len() == 1 && u.removed == 1);
        let from = u.from as usize;
        rows.splice(from..from + u.removed as usize, u.rows);
        assert_eq!(rows.len(), u.total as usize);
        rows.iter()
            .filter_map(|r| match &r.content {
                TimelineRowContent::Item { entry } => match &entry.card {
                    TimelineCard::Assistant { reply } => Some(reply.text.clone()),
                    _ => None,
                },
                _ => None,
            })
            .next_back()
    };
    loop {
        let shown = follow();
        let items = c.timeline("thr_1".into());
        // The reply ends a moment before its turn, and has its own row once the turn ended.
        if shown.as_deref() == Some(reply.as_str())
            && items
                .iter()
                .any(|i| i.kind == TimelineKind::Assistant && !i.streaming && i.text == reply)
        {
            break;
        }
        assert!(
            Instant::now() < end,
            "final text not reached: {:?}",
            items.iter().map(|i| i.text.len()).collect::<Vec<_>>()
        );
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert_eq!(follow().as_deref(), Some(reply.as_str()));
    assert!(alone > 5, "{alone} pieces came alone");
    assert!(*obs.0.lock().unwrap() >= 1);
    c.stop();
}
