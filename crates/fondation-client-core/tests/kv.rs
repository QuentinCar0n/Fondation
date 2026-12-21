mod support;

use std::sync::Arc;

use fondation_client_core::{
    ClientError, ClientEvent, ClientObserver, FondationClient, LogLevel, Logger, SecureStore,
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
struct NoObs;
impl ClientObserver for NoObs {
    fn on_event(&self, _: ClientEvent) {}
}
struct NoLog;
impl Logger for NoLog {
    fn log(&self, _: LogLevel, _: String) {}
}

fn client(dir: &std::path::Path) -> Arc<FondationClient> {
    FondationClient::new(
        dir.to_string_lossy().into_owned(),
        Arc::new(NoStore),
        Arc::new(NoObs),
        Arc::new(NoLog),
    )
    .unwrap()
}

/// The phone registration an Android install writes is stored as sent, under its key.
#[tokio::test(flavor = "multi_thread")]
async fn put_kv_writes_the_daemon_entry() {
    let (addr, rt, _dir, token) = support::spawn().await;
    let data = tempfile::tempdir().unwrap();
    let c = client(data.path());
    c.attach(format!("http://{addr}"), Some(token))
        .await
        .unwrap();
    let key = "notifications.devices.0b6f3a52-4f7e-4f2c-9d55-2c1e5d6a7b8c";
    let body = json!({"platform": "android", "onlyWhenNeeded": true, "push": true,
                      "accountDeviceId": "dev_x", "pushTitles": false});
    c.put_kv(key.into(), body.to_string()).await.unwrap();
    assert_eq!(rt.store.get_kv(key).unwrap(), Some(body));
}

#[tokio::test(flavor = "multi_thread")]
async fn put_kv_refuses_bad_input_and_needs_attach() {
    let data = tempfile::tempdir().unwrap();
    let c = client(data.path());
    let not_attached = c.put_kv("a.b".into(), "{}".into()).await;
    assert!(matches!(
        not_attached,
        Err(ClientError::InvalidState { .. })
    ));
    let bad_key = c.put_kv("../shell".into(), "{}".into()).await;
    assert!(matches!(
        bad_key,
        Err(ClientError::Server { code: 400, .. })
    ));
    let bad_json = c.put_kv("a.b".into(), "{nope".into()).await;
    assert!(matches!(
        bad_json,
        Err(ClientError::Server { code: 400, .. })
    ));
    assert_eq!(c.account_device_id(), None);
}
