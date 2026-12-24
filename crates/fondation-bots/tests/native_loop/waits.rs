//! Calls that wait for the person: the answer goes on with the turn, Stop ends the wait.

use super::*;

fn ask_secret() -> Result<ModelReply, ModelError> {
    tool_reply(vec![custom(
        "t1",
        "request_secret",
        json!({"label": "Stripe API key", "reason": "Create the product"}),
    )])
}

/// `request_secret` waits for the person, in supervised mode too, with no second card.
#[tokio::test]
async fn request_secret_gives_the_answer_of_its_card() {
    let mut r = rig(BotMode::Supervised);
    let saved = r#"{"status":"saved","file":"/tmp/fondation-secrets/d_1/s/secret"}"#;
    *r.gate.secret_answer.lock() = Some(Ok(saved.into()));
    let client = FakeClient::new(vec![ask_secret(), end_reply("ok")]);
    let out = r.run(&client, &CancellationToken::new()).await;
    assert!(matches!(out, TurnOutcome::Done { .. }), "{out:?}");
    assert_eq!(r.gate.secrets.lock()[0]["label"], "Stripe API key");
    let results = tool_results(&client.requests.lock()[1]);
    assert_eq!(results[0].text, saved);
    assert!(!results[0].is_error);
    assert!(r.gate.approvals.lock().is_empty());
    // The card is the only row of the call.
    let rows = format!("{:?}", r.events());
    assert!(!rows.contains("request_secret"), "{rows}");
}

/// Stop ends the wait, and a turn started by a webhook asks nobody.
#[tokio::test]
async fn request_secret_ends_with_the_turn_and_not_for_a_webhook() {
    let r = rig(BotMode::Auto);
    let client = FakeClient::new(vec![ask_secret()]);
    let cancel = CancellationToken::new();
    let c = cancel.clone();
    tokio::spawn(async move {
        tokio::time::sleep(Duration::from_millis(100)).await;
        c.cancel();
    });
    let started = Instant::now();
    assert_eq!(r.run(&client, &cancel).await, TurnOutcome::Interrupted);
    assert!(started.elapsed() < Duration::from_secs(2));
    assert_eq!(r.gate.secrets.lock().len(), 1);

    let mut r = rig(BotMode::Auto);
    r.cfg.origin = InboxOrigin::Webhook;
    let client = FakeClient::new(vec![ask_secret(), end_reply("ok")]);
    r.run(&client, &CancellationToken::new()).await;
    assert!(tool_results(&client.requests.lock()[1])[0].is_error);
    assert!(r.gate.secrets.lock().is_empty());
}

#[tokio::test]
async fn cancel_during_card_wait_and_shell() {
    // Card wait.
    let r = rig(BotMode::Supervised);
    r.gate.approve_hangs.store(true, Ordering::SeqCst);
    let client = FakeClient::new(vec![tool_reply(vec![custom(
        "t1",
        "shell",
        json!({"command": "echo hi"}),
    )])]);
    let cancel = CancellationToken::new();
    let c = cancel.clone();
    tokio::spawn(async move {
        tokio::time::sleep(Duration::from_millis(100)).await;
        c.cancel();
    });
    let started = Instant::now();
    assert_eq!(r.run(&client, &cancel).await, TurnOutcome::Interrupted);
    assert!(started.elapsed() < Duration::from_secs(2));
    assert_eq!(r.gate.approvals.lock().len(), 1);
    assert_eq!(r.gate.journal.lock()[0].outcome, JournalOutcome::Stopped);

    // Shell run.
    let r = rig(BotMode::Auto);
    let client = FakeClient::new(vec![tool_reply(vec![custom(
        "t1",
        "shell",
        json!({"command": "sleep 30"}),
    )])]);
    let cancel = CancellationToken::new();
    let c = cancel.clone();
    tokio::spawn(async move {
        tokio::time::sleep(Duration::from_millis(300)).await;
        c.cancel();
    });
    let started = Instant::now();
    assert_eq!(r.run(&client, &cancel).await, TurnOutcome::Interrupted);
    assert!(started.elapsed() < Duration::from_secs(2));
    assert_eq!(client.sent(), 1);
    assert_eq!(r.gate.journal.lock()[0].outcome, JournalOutcome::Stopped);
}
