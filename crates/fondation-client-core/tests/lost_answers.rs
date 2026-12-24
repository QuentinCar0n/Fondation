//! Answers lost, cut or late on the way: a TCP relay in front of the real daemon. Nothing the user
//! wrote is lost, and nothing runs twice.
mod support;

use std::collections::{HashMap, VecDeque};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use fondation_client_core::logic::composer::send::{OutgoingTurn, TargetThread};
use fondation_client_core::logic::drivers::MessageOutbox;
use fondation_client_core::logic::state::DeviceState;
use fondation_client_core::{ClientError, SendOptions};
use serde_json::Value;
use support::rig::{Rig, Via, rig};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

#[derive(Debug, Clone, Copy, PartialEq)]
enum Act {
    Pass,
    /// The daemon gets it, the answer never comes back.
    Lose,
    /// The daemon never gets it.
    Cut,
    /// The answer comes this much later.
    Late(u64),
}
#[derive(Clone)]
struct Relay {
    url: String,
    /// Start of the request line, then what to do.
    plan: Arc<Mutex<VecDeque<(&'static str, Act)>>>,
}
impl Relay {
    fn plan(&self, line: &'static str, acts: &[Act]) {
        self.plan
            .lock()
            .unwrap()
            .extend(acts.iter().map(|a| (line, *a)));
    }
}
async fn relay(daemon: &str) -> Relay {
    let to = daemon.trim_start_matches("http://").to_string();
    let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let r = Relay {
        url: format!("http://{}", l.local_addr().unwrap()),
        plan: Arc::default(),
    };
    let me = r.clone();
    tokio::spawn(async move {
        loop {
            let (c, _) = l.accept().await.unwrap();
            let (to, me) = (to.clone(), me.clone());
            tokio::spawn(async move {
                let d = TcpStream::connect(to).await.unwrap();
                let ((mut cr, mut cw), (mut dr, mut dw)) = (c.into_split(), d.into_split());
                let now = Arc::new(Mutex::new(Act::Pass));
                let set = now.clone();
                let up = async move {
                    let mut b = vec![0; 65536];
                    loop {
                        let n = cr.read(&mut b).await.unwrap_or(0);
                        if n == 0 {
                            return;
                        }
                        let line = String::from_utf8_lossy(&b[..n])
                            .lines()
                            .next()
                            .unwrap_or("")
                            .to_string();
                        if line.ends_with("HTTP/1.1") {
                            let act = {
                                let mut p = me.plan.lock().unwrap();
                                match p.front() {
                                    Some((l, _)) if line.starts_with(l) => p.pop_front().unwrap().1,
                                    _ => Act::Pass,
                                }
                            };
                            *set.lock().unwrap() = act;
                            if act == Act::Cut {
                                return;
                            }
                        }
                        if dw.write_all(&b[..n]).await.is_err() {
                            return;
                        }
                    }
                };
                let down = async move {
                    let mut b = vec![0; 65536];
                    loop {
                        let n = dr.read(&mut b).await.unwrap_or(0);
                        if n == 0 {
                            return;
                        }
                        let act = *now.lock().unwrap();
                        match act {
                            Act::Lose => return,
                            Act::Late(ms) => {
                                tokio::time::sleep(Duration::from_millis(ms)).await;
                                *now.lock().unwrap() = Act::Pass;
                            }
                            _ => {}
                        }
                        if cw.write_all(&b[..n]).await.is_err() {
                            return;
                        }
                    }
                };
                tokio::select! { _ = up => {}, _ = down => {} }
            });
        }
    });
    r
}
/// The client goes to the daemon through the relay.
async fn setup() -> (Rig, Relay) {
    let r = rig(Via::Direct).await;
    let p = relay(&r.daemon_url).await;
    r.client
        .attach(p.url.clone(), Some(r.daemon_token.clone()))
        .await
        .unwrap();
    (r, p)
}
const D: &str = "POST /api/dispatch";

async fn get(r: &Rig, path: &str) -> String {
    let url = format!("{}{path}", r.daemon_url);
    let q = reqwest::Client::new().get(url).bearer_auth(&r.daemon_token);
    q.send().await.unwrap().text().await.unwrap()
}
/// Every thread of the daemon with how many user messages have this text, sent and queued.
async fn threads(r: &Rig, text: &str) -> Vec<(String, usize, usize)> {
    let shell: Value = serde_json::from_str(&get(r, "/api/shell").await).unwrap();
    let mut out = vec![];
    for t in shell["active_threads"].as_array().expect("active_threads") {
        let id = t["id"].as_str().unwrap();
        let page: Value =
            serde_json::from_str(&get(r, &format!("/api/threads/{id}")).await).unwrap();
        let q: Value =
            serde_json::from_str(&get(r, &format!("/api/threads/{id}/queue")).await).unwrap();
        let n = page["items"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|i| i["kind"]["type"] == "user_message" && i["kind"]["text"] == text)
            .count();
        let w = q["queued"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|i| i["text"] == text)
            .count();
        out.push((id.to_string(), n, w));
    }
    out
}
fn opts() -> SendOptions {
    SendOptions {
        idempotency_key: Some("0b6f3a52-4f7e-4f2c-9d55-2c1e5d6a7b8c".into()),
        ..Default::default()
    }
}

/// The new chat of Android: the answer of the create is lost, the user taps send again.
#[tokio::test(flavor = "multi_thread")]
async fn a_new_chat_sent_again_keeps_its_message() {
    let (r, p) = setup().await;
    p.plan(D, &[Act::Lose]);
    let go = || {
        r.client
            .create_thread("p1".into(), "replay".into(), "my text".into(), None, opts())
    };
    assert!(go().await.is_err());
    let made = go().await.unwrap();
    assert_eq!(threads(&r, "my text").await, [(made.thread_id, 1, 0)]);
}

/// The link is cut between the create and the first message, or the answer of the message is lost.
#[tokio::test(flavor = "multi_thread")]
async fn a_partial_create_is_finished_with_its_ids() {
    for act in [Act::Cut, Act::Lose] {
        let (r, p) = setup().await;
        p.plan(D, &[Act::Pass, act]);
        let first = r
            .client
            .create_thread("p1".into(), "replay".into(), "my text".into(), None, opts())
            .await;
        let Err(ClientError::PartialCreate {
            thread_id,
            run_id,
            idempotency_key,
            ..
        }) = first
        else {
            panic!("{first:?}")
        };
        let retry = SendOptions {
            run_id: Some(run_id),
            idempotency_key: Some(idempotency_key),
            ..Default::default()
        };
        r.client
            .send_message(thread_id.clone(), "my text".into(), retry)
            .await
            .unwrap();
        assert_eq!(threads(&r, "my text").await, [(thread_id, 1, 0)], "{act:?}");
    }
}

fn turn(text: &str) -> OutgoingTurn {
    OutgoingTurn {
        thread_id: "thr_1".into(),
        text: text.into(),
        ..Default::default()
    }
}
fn target(kind: &str) -> TargetThread {
    TargetThread {
        provider_instance_id: "replay".into(),
        run_kind: kind.into(),
    }
}
fn map(kind: &str) -> HashMap<String, TargetThread> {
    HashMap::from([("thr_1".to_string(), target(kind))])
}
fn copies(all: &[(String, usize, usize)]) -> usize {
    all.iter().map(|t| t.1 + t.2).sum()
}
async fn outbox(r: &Rig) -> MessageOutbox {
    r.online().await;
    MessageOutbox::new(Arc::clone(&r.client), DeviceState::in_memory()).unwrap()
}
const F: &str = "POST /api/threads/thr_1/followup";

/// Windows: three lost answers, the text comes back, the user sends it again with its ids.
#[tokio::test(flavor = "multi_thread")]
async fn the_same_text_sent_again_is_one_message() {
    let (r, p) = setup().await;
    r.create_thread("thr_1").await;
    p.plan(D, &[Act::Lose, Act::Lose, Act::Lose]);
    let first = Arc::clone(&r.client)
        .send_turn(turn("again /hang"), Some(target("idle")))
        .await;
    assert_eq!(first.status, 0);
    let again = OutgoingTurn {
        run_id: first.run_id,
        idempotency_key: first.idempotency_key,
        ..turn("again /hang")
    };
    let second = Arc::clone(&r.client)
        .send_turn(again, Some(target("running")))
        .await;
    assert_eq!(second.failure, None);
    assert_eq!(copies(&threads(&r, "again /hang").await), 1);
}

/// The thread is seen running because of the message itself.
#[tokio::test(flavor = "multi_thread")]
async fn a_queued_message_runs_once() {
    let (r, p) = setup().await;
    r.create_thread("thr_1").await;
    let o = outbox(&r).await;
    p.plan(D, &[Act::Lose, Act::Lose, Act::Lose]);
    o.send("a".into(), turn("deploy /hang"), Some(target("idle")))
        .await
        .unwrap();
    assert!(o.has_queued("a"));
    r.online().await;
    o.flush("a".into(), map("running")).await;
    assert!(!o.has_queued("a"));
    assert_eq!(copies(&threads(&r, "deploy /hang").await), 1);
    // The same for a message typed during that turn, its answer lost.
    p.plan(F, &[Act::Lose]);
    o.send("a".into(), turn("then test"), Some(target("running")))
        .await
        .unwrap();
    assert!(o.has_queued("a"));
    r.online().await;
    o.flush("a".into(), map("running")).await;
    assert!(!o.has_queued("a"));
    assert_eq!(copies(&threads(&r, "then test").await), 1);
}

/// The app saw the thread working, its turn had just ended: the message starts one, the answer
/// is lost, and the thread works again when the message goes once more.
#[tokio::test(flavor = "multi_thread")]
async fn a_follow_up_that_started_a_turn_runs_once() {
    let (r, p) = setup().await;
    r.create_thread("thr_1").await;
    let o = outbox(&r).await;
    p.plan(F, &[Act::Lose]);
    o.send("a".into(), turn("next /hang"), Some(target("running")))
        .await
        .unwrap();
    assert!(o.has_queued("a"));
    r.online().await;
    o.flush("a".into(), map("running")).await;
    assert!(!o.has_queued("a"));
    assert_eq!(copies(&threads(&r, "next /hang").await), 1);
}

/// Three messages written offline for one idle thread: none is refused.
#[tokio::test(flavor = "multi_thread")]
async fn every_message_of_the_queue_goes() {
    let (r, _p) = setup().await;
    r.create_thread("thr_1").await;
    let o = outbox(&r).await;
    let texts = ["one /hang", "two", "three"];
    for t in texts {
        o.enqueue("a", turn(t)).unwrap();
    }
    o.flush("a".into(), map("idle")).await;
    assert!(o.take_rejected("thr_1").unwrap().is_empty() && !o.has_queued("a"));
    for t in texts {
        assert_eq!(copies(&threads(&r, t).await), 1, "{t}");
    }
}

/// "Edit" during a slow send, then a screen that closes during one.
#[tokio::test(flavor = "multi_thread")]
async fn a_message_on_its_way_is_not_given_back_and_never_stays_sending() {
    let (r, p) = setup().await;
    r.create_thread("thr_1").await;
    let o = outbox(&r).await;
    let id = o.enqueue("a", turn("edit me")).unwrap();
    p.plan(D, &[Act::Late(1500)]);
    let edit = async {
        tokio::time::sleep(Duration::from_millis(700)).await;
        o.take(&id).unwrap()
    };
    let (_, back) = tokio::join!(o.flush("a".into(), map("idle")), edit);
    assert_eq!(back, None);
    assert_eq!(copies(&threads(&r, "edit me").await), 1);
    p.plan(D, &[Act::Late(5000)]);
    let cut = tokio::time::timeout(
        Duration::from_millis(700),
        o.send("a".into(), turn("left"), None),
    )
    .await;
    assert!(cut.is_err());
    // The core drops the work a moment after the caller.
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert!(o.has_queued("a"));
    r.online().await;
    o.flush("a".into(), map("running")).await;
    assert_eq!(copies(&threads(&r, "left").await), 1);
}
