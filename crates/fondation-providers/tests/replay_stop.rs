//! Stop ends a replay `/longturn` at once, with no completion, like a real provider process.
//! A stopped long turn used to stream for its whole length and complete 30 s later, which turned
//! the stopped thread into a completed one and reordered the thread list under the next test.
use std::sync::Arc;
use std::time::{Duration, Instant};

use fondation_protocol::{InteractionMode, RuntimeMode};
use fondation_providers::{ProviderAdapter, ProviderEvent, ReplayAdapter, TurnRequest};
use tokio::sync::mpsc;

fn req(thread_id: &str, text: &str) -> TurnRequest {
    TurnRequest {
        thread_id: thread_id.into(),
        run_id: format!("run_{thread_id}"),
        cwd: std::env::temp_dir(),
        text: text.into(),
        model_id: None,
        provider_session_id: None,
        runtime_mode: RuntimeMode::Auto,
        interaction_mode: InteractionMode::Default,
        mcp_endpoint_url: None,
        session_mcp: Default::default(),
        handoff_context: None,
        memory_context: None,
        model_options: None,
        env: vec![],
        lost_session_replay: None,
    }
}

fn completed(rx: &mut mpsc::Receiver<ProviderEvent>) -> bool {
    let mut done = false;
    while let Ok(ev) = rx.try_recv() {
        done |= matches!(ev, ProviderEvent::TurnCompleted { .. });
    }
    done
}

#[tokio::test]
async fn stop_ends_a_long_turn_without_completion() {
    let adapter = Arc::new(ReplayAdapter::new("replay"));
    let (tx, mut rx) = fondation_providers::event_channel();
    let a = adapter.clone();
    let turn = tokio::spawn(async move { a.run_turn(req("t1", "/longturn 30"), tx).await });
    tokio::time::sleep(Duration::from_millis(700)).await;

    let stopped_at = Instant::now();
    adapter.cancel_turn("t1").await.unwrap();
    tokio::time::timeout(Duration::from_secs(2), turn)
        .await
        .expect("the long turn ends on Stop")
        .unwrap()
        .unwrap();
    assert!(stopped_at.elapsed() < Duration::from_secs(1));
    assert!(!completed(&mut rx), "a stopped turn reports no completion");
}

#[tokio::test]
async fn stop_of_another_thread_leaves_the_long_turn_running() {
    let adapter = Arc::new(ReplayAdapter::new("replay"));
    let (tx, mut rx) = fondation_providers::event_channel();
    // A Stop before the turn starts is a no-op: it must not stop a later turn.
    adapter.cancel_turn("t1").await.unwrap();
    let a = adapter.clone();
    let turn = tokio::spawn(async move { a.run_turn(req("t1", "/longturn 1"), tx).await });
    tokio::time::sleep(Duration::from_millis(200)).await;
    adapter.cancel_turn("t2").await.unwrap();
    tokio::time::timeout(Duration::from_secs(5), turn)
        .await
        .expect("the long turn ends")
        .unwrap()
        .unwrap();
    assert!(completed(&mut rx), "the turn of t1 completes");
}
