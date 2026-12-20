mod support;

use std::collections::HashMap;
use std::sync::{Arc, Mutex};

use fondation_client_core::{
    ClientError, ClientEvent, ClientObserver, ConnectionState, FondationClient, LogLevel, Logger,
    PairOutcome, SecureStore,
};
use serde_json::Value;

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
    assert!(matches!(err, ClientError::Network { .. }), "{err:?}");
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
    assert!(matches!(err, ClientError::Network { .. }), "{err:?}");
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
