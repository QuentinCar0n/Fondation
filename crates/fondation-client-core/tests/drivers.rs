//! The objects of `logic::drivers` against a real daemon, on a direct attach and through the
//! Connect bridge.

mod support;

use std::collections::HashMap;
use std::sync::Arc;

use fondation_client_core::logic::composer::send::{NewThread, OutgoingTurn, TargetThread};
use fondation_client_core::logic::drivers::{
    MachineSettings, MachineValues, MessageOutbox, NoticePresence,
};
use fondation_client_core::logic::outbox::send_state::MessageSendOutcome;
use fondation_client_core::logic::settings::kv_sync::MachineValue;
use fondation_client_core::logic::state::DeviceState;
use serde_json::Value;
use support::rig::{BOTH, Rig, Via, rig};

fn turn(thread: &str, text: &str) -> OutgoingTurn {
    OutgoingTurn {
        thread_id: thread.into(),
        text: text.into(),
        ..Default::default()
    }
}

fn new_thread(id: &str) -> NewThread {
    NewThread {
        project_id: "p1".into(),
        title: "From the driver".into(),
        provider: Some("replay".into()),
        model: None,
        runtime_mode: None,
        interaction_mode: None,
        use_worktree: false,
        base_branch: None,
        is_side_chat: false,
        parent_thread_id: None,
        thread_id: Some(id.into()),
        idempotency_key: None,
    }
}

async fn thread_text(r: &Rig, id: &str) -> String {
    let url = format!("{}/api/threads/{id}", r.daemon_url);
    let req = reqwest::Client::new().get(url).bearer_auth(&r.daemon_token);
    req.send().await.unwrap().text().await.unwrap()
}

#[tokio::test(flavor = "multi_thread")]
async fn values_and_settings_of_the_machine_are_shared_by_the_devices() {
    for via in BOTH {
        let r = rig(via).await;
        let kv = |state| MachineValues::new(Arc::clone(&r.client), state, "m1".into());
        let key = || "pref.models.recent".to_string();
        let phone = kv(DeviceState::in_memory());
        assert_eq!(phone.read(key()).await, MachineValue::Absent, "{via:?}");
        assert!(phone.write(key(), r#"["opus"]"#.into()).await.unwrap());
        assert!(!phone.is_pending(&key()));
        let json = r#"["opus"]"#.to_string();
        let tablet = kv(DeviceState::in_memory());
        assert_eq!(tablet.read(key()).await, MachineValue::Value { json });
        assert!(tablet.remove(key()).await.unwrap());
        assert_eq!(phone.read(key()).await, MachineValue::Absent);

        let state = DeviceState::in_memory();
        let s = MachineSettings::new(Arc::clone(&r.client), state, "m1".into());
        assert!(s.current().is_none());
        assert!(s.load().await.unwrap());
        let field = || "stream_reasoning".to_string();
        let shown = |s: &MachineSettings| -> Value {
            serde_json::from_str::<Value>(&s.current().unwrap()).unwrap()["stream_reasoning"].take()
        };
        let flipped = Value::Bool(!shown(&s).as_bool().unwrap());
        assert!(s.set(field(), flipped.to_string()).await.unwrap());
        assert!(s.set(field(), "not json".into()).await.is_err());
        let other =
            MachineSettings::new(Arc::clone(&r.client), DeviceState::in_memory(), "m1".into());
        assert!(other.load().await.unwrap());
        assert_eq!(shown(&other), flipped);
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn messages_are_sent_refused_or_kept_for_their_machine() {
    let r = rig(Via::Direct).await;
    let made = Arc::clone(&r.client).create_thread_with(new_thread("thr_1"));
    let made = made.await.unwrap();
    assert_eq!((made.thread_id.as_str(), made.failure), ("thr_1", None));

    let outbox = MessageOutbox::new(Arc::clone(&r.client), DeviceState::in_memory()).unwrap();
    let send = |machine: &str, t| outbox.send(machine.into(), t, None);
    let sent = send("a", turn("thr_1", "hello driver")).await.unwrap();
    assert_eq!(sent.outcome, MessageSendOutcome::Delivered, "{sent:?}");
    assert!(thread_text(&r, "thr_1").await.contains("hello driver"));
    let lost = send("a", turn("thr_gone", "nobody")).await.unwrap();
    assert_eq!(lost.outcome, MessageSendOutcome::Refuse, "{lost:?}");
    assert!(lost.result.failure.is_some());

    // One message waits for machine `a`, the client is on `b`: it stays.
    outbox.enqueue("a", turn("thr_1", "for a only")).unwrap();
    r.online().await;
    outbox.flush("b".into(), HashMap::new()).await;
    assert!(outbox.has_queued("a"));
    // The app says which threads work: the daemon refuses a plain send to a busy one.
    let target = TargetThread {
        provider_instance_id: "replay".into(),
        run_kind: "running".into(),
    };
    let threads = HashMap::from([("thr_1".to_string(), target)]);
    outbox.flush("a".into(), threads).await;
    assert!(!outbox.has_queued("a"));
    assert_eq!(outbox.take_rejected("thr_1").unwrap(), []);
    // The daemon starts it once the first turn is over.
    let mut tries = 0;
    while !thread_text(&r, "thr_1").await.contains("for a only") {
        tries += 1;
        assert!(tries < 200, "the message never reached the thread");
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn nothing_attached_queues_the_message() {
    let dir = tempfile::tempdir().unwrap();
    let (client, ..) = support::rig::new_client(dir.path());
    let state = || DeviceState::open(dir.path().to_string_lossy().into_owned()).unwrap();
    let outbox = MessageOutbox::new(Arc::clone(&client), state()).unwrap();
    let sent = outbox.send("a".into(), turn("t", "later"), None);
    assert_eq!(sent.await.unwrap().outcome, MessageSendOutcome::Queue);
    drop(outbox);
    // It is still there after the app was closed.
    let outbox = MessageOutbox::new(client, state()).unwrap();
    assert!(outbox.has_queued("a") && outbox.holds("t"));
}

#[tokio::test(flavor = "multi_thread")]
async fn devices_see_each_other() {
    let r = rig(Via::Direct).await;
    let device = |platform: &str| {
        NoticePresence::new(
            Arc::clone(&r.client),
            DeviceState::in_memory(),
            platform.into(),
        )
        .unwrap()
    };
    let (phone, pc) = (device("android"), device("windows"));
    let now = 1_800_000_000_000;
    pc.report(true, Some("t1".into()), false, now)
        .await
        .unwrap();
    pc.tell_read("t1".into()).await;
    let seen = phone.report(true, None, false, now).await.unwrap();
    assert_eq!(seen.peers.len(), 1);
    assert_eq!(seen.peers[0].platform, "windows");
    assert_eq!(seen.peers[0].viewing_thread_id.as_deref(), Some("t1"));
    assert_eq!(seen.reads.len(), 1);
    // Read just before.
    assert!(phone.refresh_if_stale(now + 1).await.is_none());
}
