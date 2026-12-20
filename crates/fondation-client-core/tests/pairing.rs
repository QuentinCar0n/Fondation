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
    let store = Arc::new(MemStore::default());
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
        .get(format!("{base}/api/pair/scoped?scopes=all&label=phone&host=127.0.0.1"))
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
    c.refresh_shell().await.unwrap();
    assert!(c.shell().is_some());
}

#[tokio::test(flavor = "multi_thread")]
async fn pending_when_approval_required() {
    let (addr, rt, _dir, token) = support::spawn().await;
    set_approval(&rt, fondation_protocol::DeviceApproval::Always);
    let uri = mint_link(&format!("http://{addr}"), &token).await;
    let data = tempfile::tempdir().unwrap();
    let (c, store, _) = client(data.path());
    match c.pair(uri).await.unwrap() {
        PairOutcome::PendingApproval { request_id, verification_code } => {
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
    let n = events
        .0
        .lock()
        .unwrap()
        .iter()
        .filter(|e| **e == ClientEvent::ConnectionStateChanged { state: ConnectionState::Revoked })
        .count();
    assert_eq!(n, 1);
}
