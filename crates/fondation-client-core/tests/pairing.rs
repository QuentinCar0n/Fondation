mod support;

use std::collections::HashMap;
use std::sync::{Arc, Mutex};

use fondation_client_core::{
    ClientError, ClientEvent, ClientObserver, ConnectionState, FondationClient, LogLevel, Logger,
    PairOutcome, RequestMethod, RequestOptions, SecureStore,
};
use serde_json::{Value, json};

#[derive(Default)]
struct MemStore(Mutex<HashMap<String, String>>);
impl SecureStore for MemStore {
    fn get(&self, key: String) -> Option<String> {
        self.0.lock().unwrap().get(&key).cloned()
    }
    fn set(&self, key: String, value: String) {
        self.0.lock().unwrap().insert(key, value);
    }
    fn remove(&self, key: String) {
        self.0.lock().unwrap().remove(&key);
    }
}
impl MemStore {
    fn keys_with_prefix(&self, p: &str) -> Vec<(String, String)> {
        self.0
            .lock()
            .unwrap()
            .iter()
            .filter(|(k, _)| k.starts_with(p))
            .map(|(k, v)| (k.clone(), v.clone()))
            .collect()
    }
}
#[derive(Default)]
struct Events(Mutex<Vec<ClientEvent>>);
impl ClientObserver for Events {
    fn on_event(&self, e: ClientEvent) {
        self.0.lock().unwrap().push(e);
    }
}
struct NoLog;
impl Logger for NoLog {
    fn log(&self, _: LogLevel, _: String) {}
}

fn client(dir: &std::path::Path) -> (Arc<FondationClient>, Arc<MemStore>, Arc<Events>) {
    client_with(dir, Arc::new(MemStore::default()))
}

fn client_with(
    dir: &std::path::Path,
    store: Arc<MemStore>,
) -> (Arc<FondationClient>, Arc<MemStore>, Arc<Events>) {
    let events = Arc::new(Events::default());
    let c = FondationClient::new(
        dir.to_string_lossy().into_owned(),
        store.clone(),
        events.clone(),
        Arc::new(NoLog),
    )
    .unwrap();
    (c, store, events)
}

async fn mint_link(base: &str, token: &str) -> String {
    let v: Value = reqwest::Client::new()
        .get(format!(
            "{base}/api/pair/scoped?scopes=all&label=phone&host=127.0.0.1"
        ))
        .bearer_auth(token)
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    v["uri"].as_str().unwrap().to_string()
}

fn set_approval(rt: &fondation_remote::FondationRuntime, v: fondation_protocol::DeviceApproval) {
    let mut s = rt.store.get_settings().unwrap();
    s.device_approval = v;
    rt.store.save_settings(&s, 0).unwrap();
}

#[tokio::test(flavor = "multi_thread")]
async fn pair_then_read() {
    let (addr, rt, _dir, token) = support::spawn().await;
    set_approval(&rt, fondation_protocol::DeviceApproval::Never);
    let base = format!("http://{addr}");
    let uri = mint_link(&base, &token).await;
    let data = tempfile::tempdir().unwrap();
    let (c, store, _) = client(data.path());
    let out = c.pair(uri).await.unwrap();
    assert!(matches!(out, PairOutcome::Paired { .. }), "{out:?}");
    let keys = store.keys_with_prefix("client_token:");
    assert_eq!(keys.len(), 1, "{keys:?}");
    assert!(keys[0].1.starts_with("fct_"));
    assert_eq!(
        store.get("current_endpoint".into()).as_deref(),
        Some(base.as_str())
    );
    let env = rt.identity.environment_id.clone();
    assert_eq!(
        store.get("current_env".into()).as_deref(),
        Some(env.as_str())
    );
    assert_eq!(keys[0].0, format!("client_token:{env}"));
    c.refresh_shell().await.unwrap();
    assert!(c.shell().is_some());
}

/// Events reach the observer on a thread of its own: poll until `n` revocations arrived, then
/// check that no further one follows.
async fn wait_revoked(events: &Events, n: usize) {
    let end = std::time::Instant::now() + std::time::Duration::from_secs(5);
    while revoked_count(events) < n {
        assert!(
            std::time::Instant::now() < end,
            "Revoked event not delivered"
        );
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    }
    tokio::time::sleep(std::time::Duration::from_millis(100)).await;
    assert_eq!(revoked_count(events), n);
}

fn revoked_count(events: &Events) -> usize {
    events
        .0
        .lock()
        .unwrap()
        .iter()
        .filter(|e| {
            **e == ClientEvent::ConnectionStateChanged {
                state: ConnectionState::Revoked,
            }
        })
        .count()
}

async fn revoke(base: &str, token: &str, client_id: &str) {
    let resp = reqwest::Client::new()
        .delete(format!("{base}/api/pair/clients/{client_id}"))
        .bearer_auth(token)
        .send()
        .await
        .unwrap();
    assert!(resp.status().is_success(), "{}", resp.status());
}

#[tokio::test(flavor = "multi_thread")]
async fn second_revoke_after_repair_emits_again() {
    let (addr, rt, _dir, token) = support::spawn().await;
    set_approval(&rt, fondation_protocol::DeviceApproval::Never);
    let base = format!("http://{addr}");
    let data = tempfile::tempdir().unwrap();
    let (c, _store, events) = client(data.path());
    for round in 1..=2 {
        let uri = mint_link(&base, &token).await;
        let PairOutcome::Paired { client_id } = c.pair(uri).await.unwrap() else {
            panic!("not paired")
        };
        c.attach(base.clone(), None).await.unwrap();
        revoke(&base, &token, &client_id).await;
        let err = c.refresh_shell().await.unwrap_err();
        assert!(matches!(err, ClientError::Revoked), "{err:?}");
        wait_revoked(&events, round).await;
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn approval_then_resume_pairs() {
    let (addr, rt, _dir, token) = support::spawn().await;
    set_approval(&rt, fondation_protocol::DeviceApproval::Always);
    let base = format!("http://{addr}");
    let uri = mint_link(&base, &token).await;
    let data = tempfile::tempdir().unwrap();
    let (c, store, _) = client(data.path());
    let PairOutcome::PendingApproval { request_id, .. } = c.pair(uri).await.unwrap() else {
        panic!("not pending")
    };
    let resp = reqwest::Client::new()
        .post(format!("{base}/api/pair/requests/{request_id}/approve"))
        .bearer_auth(&token)
        .send()
        .await
        .unwrap();
    assert!(resp.status().is_success(), "{}", resp.status());
    let out = c.resume_pairing(request_id.clone()).await.unwrap();
    assert!(matches!(out, PairOutcome::Paired { .. }), "{out:?}");
    let env = rt.identity.environment_id.clone();
    let stored = store.get(format!("client_token:{env}")).unwrap();
    assert!(stored.starts_with("fct_"));
    // The pending pairing (and its secret) is gone.
    let err = c.resume_pairing(request_id).await.unwrap_err();
    assert!(matches!(err, ClientError::InvalidState { .. }), "{err:?}");
    c.refresh_shell().await.unwrap();
}

#[tokio::test(flavor = "multi_thread")]
async fn reload_uses_stored_token_only_for_paired_endpoint() {
    let (addr, rt, _dir, token) = support::spawn().await;
    set_approval(&rt, fondation_protocol::DeviceApproval::Never);
    let base = format!("http://{addr}");
    let uri = mint_link(&base, &token).await;
    let data = tempfile::tempdir().unwrap();
    let (c, store, _) = client(data.path());
    c.pair(uri).await.unwrap();
    drop(c);

    let (c2, _, _) = client_with(data.path(), store.clone());
    c2.attach(base.clone(), None).await.unwrap();
    assert!(c2.shell().is_some());
    c2.attach(format!("{base}/"), None).await.unwrap();

    // Another daemon: the stored token must not be sent to it (it would answer 401; loopback
    // with no credential is admitted).
    let (other, _rt2, _d2, _t2) = support::spawn().await;
    c2.attach(format!("http://{other}"), None).await.unwrap();
    let err = c2
        .attach("http://127.0.0.1:1".into(), None)
        .await
        .unwrap_err();
    assert!(matches!(err, ClientError::Network { .. }), "{err:?}");
}

#[tokio::test(flavor = "multi_thread")]
async fn pending_when_approval_required() {
    let (addr, rt, _dir, token) = support::spawn().await;
    set_approval(&rt, fondation_protocol::DeviceApproval::Always);
    let uri = mint_link(&format!("http://{addr}"), &token).await;
    let data = tempfile::tempdir().unwrap();
    let (c, store, _) = client(data.path());
    match c.pair(uri).await.unwrap() {
        PairOutcome::PendingApproval {
            request_id,
            verification_code,
        } => {
            assert!(!request_id.is_empty());
            assert!(!verification_code.is_empty());
            // Still pending on a second poll, and nothing stored.
            assert!(matches!(
                c.resume_pairing(request_id).await.unwrap(),
                PairOutcome::PendingApproval { .. }
            ));
        }
        other => panic!("{other:?}"),
    }
    assert!(store.keys_with_prefix("client_token:").is_empty());
}

#[tokio::test(flavor = "multi_thread")]
async fn revoked_clears_token() {
    let (addr, rt, _dir, token) = support::spawn().await;
    set_approval(&rt, fondation_protocol::DeviceApproval::Never);
    let base = format!("http://{addr}");
    let uri = mint_link(&base, &token).await;
    let data = tempfile::tempdir().unwrap();
    let (c, store, events) = client(data.path());
    let PairOutcome::Paired { client_id } = c.pair(uri).await.unwrap() else {
        panic!("not paired")
    };
    c.refresh_shell().await.unwrap();
    let resp = reqwest::Client::new()
        .delete(format!("{base}/api/pair/clients/{client_id}"))
        .bearer_auth(&token)
        .send()
        .await
        .unwrap();
    assert!(resp.status().is_success(), "{}", resp.status());
    for _ in 0..2 {
        let err = c.refresh_shell().await.unwrap_err();
        assert!(matches!(err, ClientError::Revoked), "{err:?}");
    }
    assert!(store.keys_with_prefix("client_token:").is_empty());
    assert_eq!(c.connection_state(), ConnectionState::Revoked);
    wait_revoked(&events, 1).await;
}

#[tokio::test(flavor = "multi_thread")]
async fn attach_leaves_revoked_state() {
    let (addr, rt, _dir, token) = support::spawn().await;
    set_approval(&rt, fondation_protocol::DeviceApproval::Never);
    let base = format!("http://{addr}");
    let uri = mint_link(&base, &token).await;
    let data = tempfile::tempdir().unwrap();
    let (c, _store, _) = client(data.path());
    let PairOutcome::Paired { client_id } = c.pair(uri).await.unwrap() else {
        panic!("not paired")
    };
    revoke(&base, &token, &client_id).await;
    assert!(matches!(c.refresh_shell().await, Err(ClientError::Revoked)));
    assert_eq!(c.connection_state(), ConnectionState::Revoked);
    c.attach(base, Some(token)).await.unwrap();
    assert_ne!(c.connection_state(), ConnectionState::Revoked);
}

#[tokio::test(flavor = "multi_thread")]
async fn denied_clears_pending() {
    let (addr, rt, _dir, token) = support::spawn().await;
    set_approval(&rt, fondation_protocol::DeviceApproval::Always);
    let base = format!("http://{addr}");
    let uri = mint_link(&base, &token).await;
    let data = tempfile::tempdir().unwrap();
    let (c, store, _) = client(data.path());
    let PairOutcome::PendingApproval { request_id, .. } = c.pair(uri).await.unwrap() else {
        panic!("not pending")
    };
    let resp = reqwest::Client::new()
        .post(format!("{base}/api/pair/requests/{request_id}/deny"))
        .bearer_auth(&token)
        .send()
        .await
        .unwrap();
    assert!(resp.status().is_success(), "{}", resp.status());
    let err = c.resume_pairing(request_id.clone()).await.unwrap_err();
    assert!(
        matches!(err, ClientError::Server { code: 403, .. }),
        "{err:?}"
    );
    let err = c.resume_pairing(request_id).await.unwrap_err();
    assert!(matches!(err, ClientError::InvalidState { .. }), "{err:?}");
    assert!(store.keys_with_prefix("client_token:").is_empty());
}

#[tokio::test(flavor = "multi_thread")]
async fn network_error_keeps_pending() {
    let mut d = support::TestDaemon::start().await;
    set_approval(d.runtime(), fondation_protocol::DeviceApproval::Always);
    let base = d.url();
    let uri = mint_link(&base, &d.api_token).await;
    let data = tempfile::tempdir().unwrap();
    let (c, _store, _) = client(data.path());
    let PairOutcome::PendingApproval { request_id, .. } = c.pair(uri).await.unwrap() else {
        panic!("not pending")
    };
    // The stopped daemon keeps its port and drops every connection (`TestDaemon::stop`), so
    // no other test's daemon can answer here.
    d.stop().await;
    for _ in 0..2 {
        let err = c.resume_pairing(request_id.clone()).await.unwrap_err();
        let ClientError::Network { detail } = err else {
            panic!("{err:?}")
        };
        assert!(
            !detail.contains("no pending pairing"),
            "pending was dropped: {detail}"
        );
    }
}

async fn dispatch(base: &str, token: &str, n: u32, command: Value) {
    let resp = reqwest::Client::new()
        .post(format!("{base}/api/dispatch"))
        .bearer_auth(token)
        .json(&json!({
            "idempotency_key": format!("k_00000000-0000-4000-8000-{n:012}"),
            "command": command
        }))
        .send()
        .await
        .unwrap();
    assert!(resp.status().is_success(), "{}", resp.status());
}

/// A daemon with project `name` (id `pid`) and, when `turn`, thread `thr` holding a reply.
async fn daemon_with(
    name: &str,
    pid: &str,
    thr: Option<&str>,
) -> (
    std::net::SocketAddr,
    Arc<fondation_remote::FondationRuntime>,
    tempfile::TempDir,
    String,
) {
    let (addr, rt, dir, token) = support::spawn().await;
    set_approval(&rt, fondation_protocol::DeviceApproval::Never);
    let base = format!("http://{addr}");
    let root = dir.path().join(format!("{pid}-root"));
    std::fs::create_dir(&root).unwrap();
    dispatch(
        &base,
        &token,
        1,
        json!({"type": "create_project", "project_id": pid, "name": name,
               "root_path": root.to_string_lossy()}),
    )
    .await;
    if let Some(thr) = thr {
        dispatch(
            &base,
            &token,
            2,
            json!({"type": "create_thread", "thread_id": thr, "project_id": pid,
                   "title": "T", "provider_instance_id": "replay", "model_id": null,
                   "runtime_mode": "supervised", "interaction_mode": "default",
                   "use_worktree": false, "base_branch": null}),
        )
        .await;
        dispatch(
            &base,
            &token,
            3,
            json!({"type": "send_turn", "thread_id": thr, "run_id": "run_1",
                   "text": "hello", "attachments": []}),
        )
        .await;
    }
    (addr, rt, dir, token)
}

fn project_names(c: &FondationClient) -> Vec<String> {
    c.shell()
        .map(|s| s.projects.into_iter().map(|p| p.name).collect())
        .unwrap_or_default()
}

async fn wait_for(what: &str, mut ok: impl FnMut() -> bool) {
    for _ in 0..200 {
        if ok() {
            return;
        }
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    }
    panic!("timed out: {what}");
}

/// What the cache file holds: the shell keys with their project names, and the thread pages
/// with the key they were saved under. Read after the client was dropped (its writes flushed).
type CacheRows = (Vec<(String, Vec<String>)>, Vec<(String, String)>);

fn cache_rows(dir: &std::path::Path) -> CacheRows {
    let db = rusqlite::Connection::open(dir.join("client-cache.sqlite")).unwrap();
    let mut shells = Vec::new();
    let mut st = db
        .prepare("SELECT env, json FROM shell ORDER BY env")
        .unwrap();
    for row in st
        .query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))
        .unwrap()
    {
        let (env, json) = row.unwrap();
        let v: Value = serde_json::from_str(&json).unwrap();
        let names = v["projects"]
            .as_array()
            .unwrap()
            .iter()
            .map(|p| p["name"].as_str().unwrap().to_string())
            .collect();
        shells.push((env, names));
    }
    let mut pages = Vec::new();
    let mut st = db
        .prepare("SELECT thread_id, json FROM thread_page ORDER BY thread_id")
        .unwrap();
    for row in st
        .query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))
        .unwrap()
    {
        let (thread, json) = row.unwrap();
        let v: Value = serde_json::from_str(&json).unwrap();
        pages.push((thread, v["env"].as_str().unwrap().to_string()));
    }
    (shells, pages)
}

#[tokio::test(flavor = "multi_thread")]
async fn pairing_another_daemon_while_streaming_leaks_nothing_of_the_first() {
    let (addr_a, rt_a, _dir_a, token_a) = daemon_with("alpha", "p_a", Some("thr_a")).await;
    let (addr_b, rt_b, _dir_b, token_b) = daemon_with("beta", "p_b", None).await;
    let (base_a, base_b) = (format!("http://{addr_a}"), format!("http://{addr_b}"));
    let env_b = rt_b.identity.environment_id.clone();
    let uri_b = mint_link(&base_b, &token_b).await;

    let data = tempfile::tempdir().unwrap();
    let (c, store, events) = client(data.path());
    c.attach(base_a.clone(), Some(token_a.clone()))
        .await
        .unwrap();
    c.start();
    wait_for("online", || c.connection_state() == ConnectionState::Online).await;
    c.open_thread("thr_a".into()).await.unwrap();
    wait_for("turn finished", || {
        let t = c.timeline("thr_a".into());
        t.len() >= 2 && t.iter().all(|i| !i.streaming)
    })
    .await;
    assert_eq!(project_names(&c), ["alpha"]);

    let seen = events.0.lock().unwrap().len();
    let out = c.pair(uri_b).await.unwrap();
    assert!(matches!(out, PairOutcome::Paired { .. }), "{out:?}");
    // Nothing of A is shown, B's shell is.
    assert!(c.timeline("thr_a".into()).is_empty());
    assert_eq!(project_names(&c), ["beta"]);
    assert_eq!(c.connection_state(), ConnectionState::Offline);

    // A keeps working; the client no longer listens to it. Its first turn must be over on A
    // (the checkpoint after the reply takes a while on a slow disk), or the send is refused.
    wait_for("A's first turn completed", || {
        rt_a.store.load_orchestrator_state().is_ok_and(|s| {
            matches!(
                s.threads.get("thr_a").map(|t| &t.run_state),
                Some(fondation_protocol::RunState::Completed { .. })
            )
        })
    })
    .await;
    dispatch(
        &base_a,
        &token_a,
        50,
        json!({"type": "send_turn", "thread_id": "thr_a", "run_id": "run_2",
               "text": "again", "attachments": []}),
    )
    .await;
    tokio::time::sleep(std::time::Duration::from_millis(1500)).await;
    let late: Vec<ClientEvent> = events.0.lock().unwrap()[seen..].to_vec();
    assert!(
        late.iter().all(|e| matches!(
            e,
            ClientEvent::ConnectionStateChanged {
                state: ConnectionState::Offline
            }
        )),
        "events of A after the pairing: {late:?}"
    );
    assert!(c.timeline("thr_a".into()).is_empty());

    // The cache: A's shell and page under A's key, B's shell under B's key only.
    drop(c);
    let (mut shells, pages) = cache_rows(data.path());
    shells.sort();
    let mut expected = vec![
        (base_a.clone(), vec!["alpha".to_string()]),
        (env_b.clone(), vec!["beta".to_string()]),
    ];
    expected.sort();
    assert_eq!(shells, expected);
    assert_eq!(pages, vec![("thr_a".to_string(), base_a.clone())]);
    // A restart shows B's shell (the paired environment), not A's.
    let (c2, _, _) = client_with(data.path(), store);
    assert_eq!(project_names(&c2), ["beta"]);
}

#[tokio::test(flavor = "multi_thread")]
async fn pairing_the_attached_daemon_under_its_environment_resets_what_is_shown() {
    let (addr, _rt, _dir, token) = daemon_with("alpha", "p_a", Some("thr_a")).await;
    let base = format!("http://{addr}");
    let uri = mint_link(&base, &token).await;
    let data = tempfile::tempdir().unwrap();
    let (c, _store, _) = client(data.path());
    c.attach(base.clone(), Some(token)).await.unwrap();
    c.open_thread("thr_a".into()).await.unwrap();
    assert!(!c.timeline("thr_a".into()).is_empty());
    // Same daemon, but the cache key moves from the URL to the environment id.
    c.pair(uri).await.unwrap();
    assert!(c.timeline("thr_a".into()).is_empty());
    assert_eq!(project_names(&c), ["alpha"]);
}

#[tokio::test(flavor = "multi_thread")]
async fn several_machines_stay_paired_until_they_are_forgotten() {
    let (addr_a, rt_a, _dir_a, token_a) = daemon_with("alpha", "p_a", None).await;
    let (addr_b, rt_b, _dir_b, token_b) = daemon_with("beta", "p_b", None).await;
    let (a, b) = (format!("http://{addr_a}"), format!("http://{addr_b}"));
    let data = tempfile::tempdir().unwrap();
    let (c, store, _) = client(data.path());
    c.pair(mint_link(&a, &token_a).await).await.unwrap();
    // An install made before there was a list has the current machine only.
    store.remove("paired_machines".into());
    assert_eq!(c.paired_machines().len(), 1);
    c.pair(mint_link(&b, &token_b).await).await.unwrap();
    let envs: Vec<_> = c
        .paired_machines()
        .into_iter()
        .map(|m| m.environment_id)
        .collect();
    let id = |rt: &Arc<fondation_remote::FondationRuntime>| rt.identity.environment_id.clone();
    assert_eq!(envs, [id(&rt_a), id(&rt_b)]);
    assert_eq!(project_names(&c), ["beta"]);

    let up = c.machine_health(format!("{a}/")).await;
    assert_eq!((up.status, up.error), (Some(200), None));
    assert!(up.version.is_some());
    assert_eq!(up.environment_id, Some(id(&rt_a)));
    let down = c.machine_health("http://127.0.0.1:9".into()).await;
    assert_eq!(down.status, None);
    assert!(!down.error.unwrap().contains("127.0.0.1"));

    // Back to the first one with its own token: no new pairing.
    assert!(c.use_paired_machine(format!("{a}/")));
    c.attach(a.clone(), None).await.unwrap();
    assert_eq!(project_names(&c), ["alpha"]);
    assert_eq!(store.get("current_env".into()), Some(id(&rt_a)));
    assert!(!c.use_paired_machine("http://192.0.2.1:1".into()));
    assert_eq!(
        store.get("current_env".into()),
        Some(id(&rt_a)),
        "nothing changed"
    );

    // The current one moved to another address of the same machine; `b` is taken.
    assert!(!c.move_paired_machine(a.clone(), b.clone()).await);
    let nobody = "http://127.0.0.1:9".to_string();
    assert!(!c.move_paired_machine(nobody.clone(), a.clone()).await);
    assert!(!c.move_paired_machine(a.clone(), nobody).await, "no answer");
    let other = b.replace("127.0.0.1", "localhost");
    assert!(
        !c.move_paired_machine(a.clone(), other).await,
        "another machine answers"
    );
    assert_eq!(store.get("current_endpoint".into()), Some(a.clone()));
    let moved = a.replace("127.0.0.1", "localhost");
    assert!(c.move_paired_machine(a.clone(), format!("{moved}/")).await);
    assert_eq!(store.get("current_endpoint".into()), Some(moved.clone()));
    c.attach(moved, None).await.unwrap();
    assert_eq!(project_names(&c), ["alpha"], "the token moved with it");
    let a = c.paired_machines()[0].endpoint.clone();

    c.forget_paired_machine(b.clone());
    assert_eq!(c.paired_machines().len(), 1);
    assert!(store.get(format!("client_token:{}", id(&rt_b))).is_none());
    assert!(!c.use_paired_machine(b));
    assert_eq!(project_names(&c), ["alpha"], "the machine on screen stays");
    c.forget_paired_machine(a);
    assert!(c.paired_machines().is_empty() && c.shell().is_none());
    assert!(store.keys_with_prefix("client_token:").is_empty());
    assert!(store.get("current_endpoint".into()).is_none());
}

#[tokio::test(flavor = "multi_thread")]
async fn an_address_and_a_code_pair_like_the_link() {
    let (addr, rt, _dir, token) = daemon_with("alpha", "p_a", None).await;
    let data = tempfile::tempdir().unwrap();
    let (c, store, _) = client(data.path());
    let link = mint_link(&format!("http://{addr}"), &token).await;
    let code = link.split_once("#secret=").unwrap().1.to_string();
    let paired = c.pair_with_code(format!(" {addr}/ "), code.clone()).await;
    assert!(
        matches!(paired, Ok(PairOutcome::Paired { .. })),
        "{paired:?}"
    );
    let env = rt.identity.environment_id.clone();
    assert_eq!(store.get("current_env".into()), Some(env.clone()));
    assert_eq!(
        c.paired_machines()[0].environment_id,
        env,
        "read from the machine"
    );
    assert_eq!(project_names(&c), ["alpha"]);
    // The code is spent, and a text that is not an address asks nobody.
    assert!(c.pair_with_code(addr.to_string(), code).await.is_err());
    assert!(
        c.pair_with_code("not an address".into(), "x".into())
            .await
            .is_err()
    );
}

#[test]
fn a_typed_address_becomes_a_url() {
    let url = |t: &str| fondation_client_core::typed_address(t.into());
    assert_eq!(url(" 192.0.2.7:7433 ").unwrap(), "http://192.0.2.7:7433");
    assert_eq!(url("https://mac.example/").unwrap(), "https://mac.example");
    for bad in ["", "  ", "ftp://mac", "a b"] {
        assert_eq!(url(bad), None, "{bad}");
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn revoked_deletes_the_cache_and_forgets_the_environment() {
    let (addr, _rt, _dir, token) = daemon_with("alpha", "p_a", Some("thr_a")).await;
    let base = format!("http://{addr}");
    let uri = mint_link(&base, &token).await;
    let data = tempfile::tempdir().unwrap();
    let (c, store, events) = client(data.path());
    let PairOutcome::Paired { client_id } = c.pair(uri).await.unwrap() else {
        panic!("not paired")
    };
    c.start();
    wait_for("online", || c.connection_state() == ConnectionState::Online).await;
    c.open_thread("thr_a".into()).await.unwrap();
    wait_for("turn finished", || {
        let t = c.timeline("thr_a".into());
        t.len() >= 2 && t.iter().all(|i| !i.streaming)
    })
    .await;
    assert_eq!(project_names(&c), ["alpha"]);
    c.stop();

    revoke(&base, &token, &client_id).await;
    assert!(matches!(c.refresh_shell().await, Err(ClientError::Revoked)));
    wait_revoked(&events, 1).await;
    // Memory: nothing of the environment is shown.
    assert!(c.shell().is_none());
    assert!(c.timeline("thr_a".into()).is_empty());
    // SecureStore: the token and the pointers to the environment are gone.
    assert!(store.keys_with_prefix("client_token:").is_empty());
    assert!(store.get("current_env".into()).is_none());
    assert!(store.get("current_endpoint".into()).is_none());
    // Disk: no shell, no page. The writer is asynchronous: wait until the rows are gone.
    drop(c);
    let (shells, pages) = cache_rows(data.path());
    assert!(shells.is_empty(), "{shells:?}");
    assert!(pages.is_empty(), "{pages:?}");
    // The next start does not show the revoked environment.
    let (c2, _, _) = client_with(data.path(), store);
    assert!(c2.shell().is_none());
}

/// A setting written on every computer: the call goes to the other machine with its own token, and
/// the client stays where it is.
#[tokio::test(flavor = "multi_thread")]
async fn a_call_reaches_a_paired_machine_that_is_not_attached() {
    let app = axum::Router::new().fallback(
        |m: axum::http::Method, u: axum::http::Uri, h: axum::http::HeaderMap, b: String| async move {
            let token = h["authorization"].to_str().unwrap().to_string();
            if token != "Bearer other-token" {
                return (axum::http::StatusCode::UNAUTHORIZED, String::new());
            }
            (axum::http::StatusCode::OK, json!(format!("{m} {u} {b}")).to_string())
        },
    );
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", l.local_addr().unwrap());
    tokio::spawn(async move {
        let _ = axum::serve(l, app).await;
    });
    let d = tempfile::tempdir().unwrap();
    let store = Arc::new(MemStore::default());
    let list = json!([{"environment_id": "other", "endpoint": url}]);
    store.set("paired_machines".into(), list.to_string());
    store.set("client_token:other".into(), "other-token".into());
    let (c, store, events) = client_with(d.path(), store);
    let put = |endpoint: &str| {
        c.request_paired_machine(
            endpoint.into(),
            RequestMethod::Put,
            "/api/kv/settings.autoSettleMerged".into(),
            vec![],
            Some("false".into()),
            RequestOptions::default(),
        )
    };
    let answer = put(&format!("{url}/")).await.unwrap();
    let said: String = serde_json::from_str(&answer.body_json.unwrap()).unwrap();
    assert_eq!(said, "PUT /api/kv/settings.autoSettleMerged false");
    // A place this device is not paired with gets nothing, not even the call.
    assert!(matches!(
        put("http://127.0.0.1:1").await,
        Err(ClientError::InvalidState { .. })
    ));
    // A token refused there is an error of the call, the client and the pairing stay as they are.
    store.set("client_token:other".into(), "old".into());
    assert!(put(&url).await.is_err());
    assert_eq!(c.connection_state(), ConnectionState::Offline);
    assert_eq!(c.paired_machines().len(), 1);
    assert!(events.0.lock().unwrap().is_empty());
}
