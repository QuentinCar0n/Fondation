//! The order in which answers and events arrive, against a stand-in daemon whose delays the test
//! chooses: an older answer never replaces newer state, and nothing that changed goes unsaid.
use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering::SeqCst};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use axum::extract::ws::{Message, WebSocketUpgrade};
use axum::extract::{Path, State};
use axum::response::IntoResponse;
use axum::routing::get;
use fondation_client_core::*;
use serde_json::{Value, json};

struct Mem(Mutex<HashMap<String, String>>);
impl SecureStore for Mem {
    fn get(&self, k: String) -> Option<String> {
        self.0.lock().unwrap().get(&k).cloned()
    }
    fn set(&self, k: String, v: String) {
        self.0.lock().unwrap().insert(k, v);
    }
    fn remove(&self, k: String) {
        self.0.lock().unwrap().remove(&k);
    }
}
#[derive(Default)]
struct Events {
    all: Mutex<Vec<ClientEvent>>,
}
impl ClientObserver for Events {
    fn on_event(&self, e: ClientEvent) {
        self.all.lock().unwrap().push(e);
    }
}
impl Events {
    fn count(&self, f: impl Fn(&ClientEvent) -> bool) -> usize {
        self.all.lock().unwrap().iter().filter(|e| f(e)).count()
    }
    fn clear(&self) {
        self.all.lock().unwrap().clear()
    }
}
struct NoLog;
impl Logger for NoLog {
    fn log(&self, _: LogLevel, _: String) {}
}

#[derive(Default)]
struct D {
    page: Mutex<Value>,
    page_delay_ms: AtomicU64,
    pages: AtomicUsize,
    /// The next shells: (delay, body); the last one stays.
    shells: Mutex<Vec<(u64, String)>>,
    socks: Mutex<Vec<tokio::sync::mpsc::UnboundedSender<String>>>,
    refuse_pages: AtomicBool,
}
type S = Arc<D>;
async fn ws(State(d): State<S>, up: WebSocketUpgrade) -> impl IntoResponse {
    up.on_upgrade(move |mut s| async move {
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<String>();
        let _ = tx.send(json!({"protocol_version":2,"request_id":null,"payload":{"frame":"shell"}}).to_string());
        d.socks.lock().unwrap().push(tx);
        loop {
            tokio::select! {
                m = rx.recv() => match m { Some(t) => if s.send(Message::Text(t.into())).await.is_err() { return }, None => return },
                m = s.recv() => match m { Some(Ok(_)) => {}, _ => return },
            }
        }
    })
}
async fn thread(State(d): State<S>, Path(_id): Path<String>) -> axum::response::Response {
    d.pages.fetch_add(1, SeqCst);
    if d.refuse_pages.load(SeqCst) {
        return axum::http::StatusCode::SERVICE_UNAVAILABLE.into_response();
    }
    // The daemon reads its state now, the answer takes time on the way.
    let page = d.page.lock().unwrap().to_string();
    tokio::time::sleep(Duration::from_millis(d.page_delay_ms.load(SeqCst))).await;
    ([("content-type", "application/json")], page).into_response()
}
async fn shell(State(d): State<S>) -> impl IntoResponse {
    let (ms, body) = {
        let mut s = d.shells.lock().unwrap();
        if s.len() > 1 {
            s.remove(0)
        } else {
            s[0].clone()
        }
    };
    tokio::time::sleep(Duration::from_millis(ms)).await;
    ([("content-type", "application/json")], body)
}
/// The page past the shell: one thread, `far`.
async fn active(State(d): State<S>) -> axum::response::Response {
    if d.refuse_pages.load(SeqCst) {
        return axum::http::StatusCode::SERVICE_UNAVAILABLE.into_response();
    }
    axum::Json(json!({"threads": [summary("far", 1, "idle")], "total": 1001})).into_response()
}
async fn serve() -> (String, S) {
    let d: S = Arc::new(D::default());
    d.shells.lock().unwrap().push((0, shell_body("one", 0)));
    *d.page.lock().unwrap() = page(1, "running", vec![item("a", 1, 1, user("hello"))]);
    let app = axum::Router::new()
        .route("/ws-json", get(ws))
        .route("/api/shell", get(shell))
        .route("/api/shell/active", get(active))
        .route("/api/threads/{id}", get(thread))
        .with_state(d.clone());
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", l.local_addr().unwrap());
    tokio::spawn(async move { axum::serve(l, app).await.unwrap() });
    (url, d)
}
/// A thread summary, made from a real daemon type so that every field is right.
fn summary(id: &str, seq: u64, state: &str) -> Value {
    let kind = match state {
        "running" => {
            json!({"kind": "running", "run_id": "r1", "started_at_ms": 1, "pending_steers": []})
        }
        "completed" => json!({"kind": "completed", "run_id": "r1", "duration_ms": 1000}),
        _ => json!({"kind": state}),
    };
    json!({"id": id, "project_id": "p1", "title": "T", "provider_instance_id": "x", "run_state": kind, "created_at_ms": 1, "updated_at_ms": seq,
        "last_seq": seq, "pending_approvals": 0, "runtime_mode": "auto", "interaction_mode": "default", "diff_added": 0, "diff_removed": 0})
}
fn shell_body(name: &str, threads: usize) -> String {
    let t: Vec<Value> = (0..threads)
        .map(|i| summary(&format!("t{i}"), 1, "idle"))
        .collect();
    json!({"environment": {"environment_id": "env1", "name": name, "daemon_version": "1", "protocol_version": 2, "min_protocol_version": 1, "os": "linux", "arch": "x", "hostname": "h", "always_on": true, "idle_rss_kb": 1, "routes": [], "capabilities": [], "extensions": []},
        "projects": [], "active_threads": t, "settled_count": 0, "cursor_seq": 1}).to_string()
}
fn user(t: &str) -> Value {
    json!({"type": "user_message", "text": t, "attachments": [], "is_steer": false})
}
fn item(id: &str, ordinal: u64, at: i64, kind: Value) -> Value {
    json!({"id": id, "thread_id": "t1", "run_id": "r1", "ordinal": ordinal, "created_at_ms": 1, "updated_at_ms": at, "kind": kind})
}
fn page(seq: u64, state: &str, items: Vec<Value>) -> Value {
    json!({"thread": summary("t1", seq, state), "total_items": items.len(), "items": items, "has_earlier": false})
}
fn delta(event: Value) -> String {
    json!({"protocol_version":2,"request_id":null,"payload":{"frame":"event_delta","seq":1,"event":event}}).to_string()
}
fn upserted(v: Value, ty: &str) -> String {
    let mut v = v;
    v["type"] = json!(ty);
    delta(v)
}
impl D {
    fn say(&self, m: String) {
        self.socks.lock().unwrap().last().unwrap().send(m).unwrap()
    }
}

fn client(dir: &std::path::Path) -> (Arc<FondationClient>, Arc<Events>) {
    let e = Arc::new(Events::default());
    (
        FondationClient::new(
            dir.to_string_lossy().into_owned(),
            Arc::new(Mem(Mutex::default())),
            e.clone(),
            Arc::new(NoLog),
        )
        .unwrap(),
        e,
    )
}
async fn until(what: &str, mut f: impl FnMut() -> bool) {
    let end = Instant::now() + Duration::from_secs(10);
    while !f() {
        assert!(Instant::now() < end, "timeout: {what}");
        tokio::time::sleep(Duration::from_millis(10)).await
    }
}
async fn ms(n: u64) {
    tokio::time::sleep(Duration::from_millis(n)).await
}
async fn online(c: &FondationClient, e: &Events) {
    until("online", || c.connection_state() == ConnectionState::Online).await;
    until("shell", || e.count(|e| *e == ClientEvent::ShellChanged) > 0).await;
}
fn is_delta(e: &ClientEvent) -> bool {
    matches!(e, ClientEvent::TimelineDelta { .. })
}

#[tokio::test(flavor = "multi_thread")]
async fn a_page_of_a_former_stream_is_read_again_by_the_new_one() {
    let (url, d) = serve().await;
    let t = tempfile::tempdir().unwrap();
    let (c, e) = client(t.path());
    c.attach(url, Some("invented".into())).await.unwrap();
    c.open_thread("t1".into()).await.unwrap();
    // While away: a reply and an approval.
    *d.page.lock().unwrap() = page(
        5,
        "running",
        vec![
            item("a", 1, 1, user("hello")),
            item("b", 2, 2, user("new")),
            item(
                "ask",
                3,
                3,
                json!({"type": "approval_request", "request_id": "req1", "title": "Run", "command": "ls", "decision": null}),
            ),
        ],
    );
    d.page_delay_ms.store(600, SeqCst);
    let before = d.pages.load(SeqCst);
    c.start();
    until("reload under way", || d.pages.load(SeqCst) > before).await;
    ms(50).await;
    c.stop();
    c.start();
    let asked = || e.count(|e| matches!(e, ClientEvent::ApprovalRequested { .. }));
    until("the approval is announced", || asked() == 1).await;
    assert!(e.count(is_delta) >= 1);
    assert_eq!(c.timeline("t1".into()).len(), 3);
}

/// The app opens a thread again at each connection: what that finds is announced too.
#[tokio::test(flavor = "multi_thread")]
async fn opening_again_announces_an_approval() {
    let (url, d) = serve().await;
    let t = tempfile::tempdir().unwrap();
    let (c, e) = client(t.path());
    c.attach(url, Some("invented".into())).await.unwrap();
    c.open_thread("t1".into()).await.unwrap();
    *d.page.lock().unwrap() = page(
        5,
        "running",
        vec![
            item("a", 1, 1, user("hello")),
            item(
                "ask",
                3,
                3,
                json!({"type": "approval_request", "request_id": "req1", "title": "Run", "command": "ls", "decision": null}),
            ),
        ],
    );
    c.open_thread("t1".into()).await.unwrap();
    until("announced", || {
        e.count(|e| matches!(e, ClientEvent::ApprovalRequested { .. })) == 1
    })
    .await;
}

/// The end of the turn comes on the socket while an older page is on its way.
#[tokio::test(flavor = "multi_thread")]
async fn an_older_page_does_not_put_the_working_state_back() {
    let (url, d) = serve().await;
    let t = tempfile::tempdir().unwrap();
    let (c, e) = client(t.path());
    c.attach(url, Some("invented".into())).await.unwrap();
    c.start();
    online(&c, &e).await;
    d.page_delay_ms.store(400, SeqCst);
    let (c2, d2) = (c.clone(), d.clone());
    let opening = tokio::spawn(async move { c2.open_thread("t1".into()).await });
    until("page asked", || d2.pages.load(SeqCst) > 0).await;
    ms(100).await;
    d.say(upserted(summary("t1", 9, "completed"), "thread_upserted"));
    opening.await.unwrap().unwrap();
    let state = |c: &FondationClient| {
        let t = c.thread_page("t1".into()).unwrap().thread.unwrap();
        (t.status, t.last_seq)
    };
    assert_eq!(state(&c), ("completed".to_string(), 9));
    // A machine whose folder was restored counts lower: a new connection takes its word.
    *d.page.lock().unwrap() = page(3, "idle", vec![item("a", 1, 1, user("hello"))]);
    d.socks.lock().unwrap().clear();
    until("the state of the machine", || {
        state(&c) == ("idle".to_string(), 3)
    })
    .await;
}

/// Only the state of the thread changed while the link was down.
#[tokio::test(flavor = "multi_thread")]
async fn a_reload_that_changes_only_the_state_is_told() {
    let (url, d) = serve().await;
    let t = tempfile::tempdir().unwrap();
    let (c, e) = client(t.path());
    c.attach(url, Some("invented".into())).await.unwrap();
    c.start();
    online(&c, &e).await;
    c.open_thread("t1".into()).await.unwrap();
    ms(800).await;
    e.clear();
    *d.page.lock().unwrap() = page(9, "completed", vec![item("a", 1, 1, user("hello"))]);
    d.socks.lock().unwrap().clear();
    until("a delta", || e.count(is_delta) > 0).await;
    assert_eq!(
        c.thread_page("t1".into()).unwrap().thread.unwrap().status,
        "completed"
    );
}

/// `open_thread` dropped just after its first step, then again while the daemon is away.
#[tokio::test(flavor = "multi_thread")]
async fn a_cancelled_open_does_not_hide_the_offline_copy() {
    use futures_util::FutureExt;
    let (url, d) = serve().await;
    let t = tempfile::tempdir().unwrap();
    {
        let (c, _) = client(t.path());
        c.attach(url.clone(), Some("invented".into()))
            .await
            .unwrap();
        c.open_thread("t1".into()).await.unwrap();
        ms(300).await;
    }
    d.refuse_pages.store(true, SeqCst);
    let (c, _) = client(t.path());
    c.attach(url, Some("invented".into())).await.unwrap();
    assert!(c.open_thread("t1".into()).now_or_never().is_none());
    assert!(c.open_thread("t1".into()).await.is_err());
    assert_eq!(c.timeline("t1".into()).len(), 1);
}

/// Two refreshes: the older answer arrives last.
#[tokio::test(flavor = "multi_thread")]
async fn the_newer_shell_stays() {
    let (url, d) = serve().await;
    let t = tempfile::tempdir().unwrap();
    let (c, _) = client(t.path());
    c.attach(url, Some("invented".into())).await.unwrap();
    *d.shells.lock().unwrap() = vec![(500, shell_body("old", 0)), (0, shell_body("new", 0))];
    let c2 = c.clone();
    let first = tokio::spawn(async move { c2.refresh_shell().await });
    ms(100).await;
    c.refresh_shell().await.unwrap();
    first.await.unwrap().unwrap();
    assert_eq!(c.shell().unwrap().environment_name, "new");
}

/// K3: more than 1000 threads, one is archived, then the page past the shell cannot be read.
#[tokio::test(flavor = "multi_thread")]
async fn an_archived_thread_does_not_come_back_when_a_page_fails() {
    let (url, d) = serve().await;
    *d.shells.lock().unwrap() = vec![(0, shell_body("x", 1000))];
    let t = tempfile::tempdir().unwrap();
    let (c, e) = client(t.path());
    c.attach(url, Some("invented".into())).await.unwrap();
    c.start();
    online(&c, &e).await;
    let listed = |c: &FondationClient| {
        c.shell()
            .unwrap()
            .active_threads
            .iter()
            .any(|t| t.id == "far")
    };
    assert!(listed(&c));
    d.refuse_pages.store(true, SeqCst);
    // The page fails: it stays listed.
    c.refresh_shell().await.unwrap();
    assert!(listed(&c));
    let mut gone = summary("far", 2, "idle");
    gone["archived_at_ms"] = json!(5);
    d.say(upserted(gone, "thread_upserted"));
    until("left out", || !listed(&c)).await;
    c.refresh_shell().await.unwrap();
    assert!(!listed(&c));
}

/// A download cancelled from the last step of its progress.
#[tokio::test(flavor = "multi_thread")]
async fn a_download_cancelled_at_its_end_leaves_no_file() {
    struct P(Mutex<Option<Arc<Transfer>>>);
    impl TransferObserver for P {
        fn on_progress(&self, p: TransferPhase, done: u64, total: Option<u64>) {
            if p == TransferPhase::Receiving && Some(done) == total {
                std::thread::sleep(Duration::from_millis(50));
                if let Some(t) = self.0.lock().unwrap().as_ref() {
                    t.cancel()
                }
            }
        }
    }
    let (url, _d) = serve().await;
    let t = tempfile::tempdir().unwrap();
    let (c, _) = client(t.path());
    c.attach(url, Some("invented".into())).await.unwrap();
    let folder = t.path().join("dl");
    for _ in 0..5 {
        let p = Arc::new(P(Mutex::new(None)));
        let tr = Transfer::new(Some(p.clone()));
        *p.0.lock().unwrap() = Some(tr.clone());
        let o = BytesOptions {
            folder: Some(folder.to_string_lossy().into_owned()),
            max_in_memory: Some(0),
            ..Default::default()
        };
        let r = c
            .request_bytes(
                RequestMethod::Get,
                "/api/shell".into(),
                vec![],
                None,
                o,
                Some(tr),
            )
            .await;
        assert!(r.is_err());
    }
    ms(200).await;
    assert_eq!(
        std::fs::read_dir(&folder).map(|d| d.count()).unwrap_or(0),
        0
    );
}

/// A secure store that throws (a foreign exception in a callback without an error type is a panic).
#[tokio::test(flavor = "multi_thread")]
async fn a_store_that_throws_does_not_keep_the_conversations_of_a_revoked_machine() {
    struct Bad(Mutex<HashMap<String, String>>);
    impl SecureStore for Bad {
        fn get(&self, k: String) -> Option<String> {
            self.0.lock().unwrap().get(&k).cloned()
        }
        fn set(&self, _: String, _: String) {
            panic!("KeyStoreException")
        }
        fn remove(&self, _: String) {
            panic!("KeyStoreException")
        }
    }
    let (url, d) = serve().await;
    let t = tempfile::tempdir().unwrap();
    let e = Arc::new(Events::default());
    let store = Bad(Mutex::new(HashMap::from([
        ("current_endpoint".to_string(), url.clone()),
        ("current_env".into(), "env1".into()),
        ("client_token:env1".into(), "invented".into()),
    ])));
    let c = FondationClient::new(
        t.path().to_string_lossy().into_owned(),
        Arc::new(store),
        e.clone(),
        Arc::new(NoLog),
    )
    .unwrap();
    c.attach(url.clone(), None).await.unwrap();
    c.start();
    online(&c, &e).await;
    d.say(json!({"protocol_version":2,"payload":{"frame":"error","code":"client_revoked","message":""}}).to_string());
    until("revoked", || {
        c.connection_state() == ConnectionState::Revoked
    })
    .await;
    ms(300).await;
    assert!(c.shell().is_none());
    drop(c);
    ms(300).await;
    let (c, _) = client(t.path());
    assert!(c.shell().is_none(), "nothing of it at the next start");
}

/// The text of a conversation is never in an error, which goes to the log of the app.
#[tokio::test(flavor = "multi_thread")]
async fn an_answer_of_another_shape_is_not_quoted() {
    let (url, d) = serve().await;
    let t = tempfile::tempdir().unwrap();
    let (c, _) = client(t.path());
    c.attach(url, Some("invented".into())).await.unwrap();
    *d.page.lock().unwrap() =
        json!({"thread": summary("t1", 1, "idle"), "items": "PRIVATE MESSAGE TEXT"});
    let e = c.open_thread("t1".into()).await.unwrap_err().to_string();
    assert!(
        e.contains("invalid response") && !e.contains("PRIVATE"),
        "{e}"
    );
}
