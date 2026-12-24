//! Settings kept on the machine, read and written through `/api/kv/{key}` (APPLOGIC-004:
//! `MacKV` in `MacSettingsSync.swift`, `MSServerPrefs` on the phone).
//!
//! - The last known value shows at once.
//! - Read: 2xx is the value, 404 the default, anything else keeps what is shown.
//! - Write: 3 tries; a write that did not leave waits on disk and goes before the next read.
//! - A key the user changed during a read is never overwritten by its answer.
//! - A write the machine refuses is dropped: kept, it would hide the real value for ever.
//! - A value removed while the machine is away stays removed: the removal waits too.
//! - A value with secrets waits in the secure store of the platform, never in the state file.

use std::collections::HashSet;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;

use serde_json::Value;

use crate::logic::calls::DaemonCalls;
use crate::logic::state::{DeviceState, StateError};
use crate::platform::SecureStore;

pub(crate) const TIMEOUT_MS: u64 = 15_000;
pub(crate) const TRIES: u32 = 3;

/// Wait after a failed try (0, 1, 2).
pub(crate) fn retry_wait(attempt: u32) -> Duration {
    Duration::from_millis(600 * u64::from(attempt + 1))
}

/// What the machine did of a write.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Put {
    Sent,
    /// Refused for good: trying again gives the same answer.
    Refused,
    /// No answer, a busy machine, or a session to renew.
    Later,
}

impl Put {
    pub fn of(status: u16) -> Self {
        match status {
            200..300 => Put::Sent,
            401 | 408 | 425 | 429 => Put::Later,
            400..500 => Put::Refused,
            _ => Put::Later,
        }
    }
}

/// The keys whose values are secrets: the variables of a provider (API keys).
fn is_secret(key: &str) -> bool {
    key.starts_with("provider-env.")
}

/// The answer of a read.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum MachineValue {
    /// JSON text.
    Value { json: String },
    /// The machine has none: show the default.
    Absent,
    /// The machine could not be read: keep what is shown.
    Failed,
}

/// The `/api/kv` values of one machine.
pub struct MachineKv {
    state: Arc<DeviceState>,
    secrets: Arc<dyn SecureStore>,
    machine: String,
    cache: String,
    pending: String,
    /// Keys to remove from the machine.
    removed: String,
    /// Keys written since the read under way began.
    touched: Mutex<HashSet<String>>,
}

/// `/api/kv/<key>`, the key escaped as one path segment.
pub(crate) fn kv_path(key: &str) -> String {
    format!("/api/kv/{}", crate::logic::percent::encode(key, "-._~:@"))
}

impl MachineKv {
    /// `machine`: what names the machine for good (its base URL, or its host id over Connect).
    pub fn new(state: Arc<DeviceState>, secrets: Arc<dyn SecureStore>, machine: &str) -> Self {
        MachineKv {
            state,
            secrets,
            machine: machine.into(),
            removed: format!("kvRemoved.{machine}"),
            cache: format!("kvCache.{machine}"),
            pending: format!("kvPending.{machine}"),
            touched: Mutex::new(HashSet::new()),
        }
    }

    fn touched(&self) -> MutexGuard<'_, HashSet<String>> {
        self.touched.lock().unwrap_or_else(|p| p.into_inner())
    }

    /// The last value written or read, to show before any answer.
    pub fn cached(&self, key: &str) -> Option<String> {
        self.state.get(&self.cache, key).map(|v| v.to_string())
    }

    /// Whether a change still waits for the machine.
    pub fn is_pending(&self, key: &str) -> bool {
        self.state.get(&self.pending, key).is_some() || self.is_removed(key)
    }

    fn is_removed(&self, key: &str) -> bool {
        self.state.get(&self.removed, key).is_some()
    }

    /// Where the secure store keeps a value that waits. A hash: the names of machines and keys
    /// have characters some stores refuse.
    fn secret_name(&self, key: &str) -> String {
        let name = format!("{}\n{key}", self.machine);
        format!("kv_pending_{}", crate::connect::certs::fingerprint(&name))
    }

    /// The write that waits.
    fn waiting(&self, key: &str) -> Option<Value> {
        let held = self.state.get(&self.pending, key)?;
        if !is_secret(key) {
            return Some(held);
        }
        let secret = self.secrets.get(self.secret_name(key))?;
        serde_json::from_str(&secret).ok()
    }

    fn keep_waiting(&self, key: &str, value: Value) -> Result<(), StateError> {
        if !is_secret(key) {
            return self.state.put(&self.pending, key, value);
        }
        let (name, text) = (self.secret_name(key), value.to_string());
        self.secrets.set(name.clone(), text.clone());
        // `set` reports nothing: a store that drops writes is an error, not a silent loss.
        if self.secrets.get(name).as_ref() != Some(&text) {
            return Err(StateError::Storage {
                detail: "the secure store did not keep the value".into(),
            });
        }
        // The state file only knows that something waits.
        self.state.put(&self.pending, key, Value::Bool(true))
    }

    fn forget_waiting(&self, key: &str) -> Result<(), StateError> {
        self.state.delete(&self.pending, key)?;
        if is_secret(key) {
            self.secrets.remove(self.secret_name(key));
        }
        Ok(())
    }

    fn drop_pending(&self, key: &str, sent: &Value) {
        // A newer write may have replaced ours: only ours is done.
        if self.waiting(key).as_ref() == Some(sent)
            && let Err(e) = self.forget_waiting(key)
        {
            tracing::error!("machine value: {e}");
        }
    }

    /// A write the machine took or refused no longer waits. Refused, it no longer shows either.
    async fn put(&self, calls: &dyn DaemonCalls, key: &str, value: &Value) -> Put {
        let answer = calls
            .call("PUT", kv_path(key), Some(value.to_string()), TIMEOUT_MS)
            .await;
        let put = Put::of(answer.status);
        if put == Put::Refused {
            tracing::warn!(status = answer.status, "the machine refused a value");
            if self.waiting(key).as_ref() == Some(value) {
                let _ = self.state.delete(&self.cache, key);
            }
        }
        if put != Put::Later {
            self.drop_pending(key, value);
        }
        put
    }

    /// Sends a removal that waits. A key the machine does not have is removed.
    async fn send_removal(&self, calls: &dyn DaemonCalls, key: &str) -> Put {
        let answer = calls.call("DELETE", kv_path(key), None, TIMEOUT_MS).await;
        let put = match answer.status {
            404 => Put::Sent,
            s => Put::of(s),
        };
        if put != Put::Later {
            let _ = self.state.delete(&self.removed, key);
        }
        put
    }

    /// Reads a key. A write that waits is sent first, and is the value.
    pub async fn read(&self, calls: &dyn DaemonCalls, key: &str) -> MachineValue {
        self.touched().remove(key);
        if self.is_removed(key) && self.send_removal(calls, key).await != Put::Refused {
            return MachineValue::Absent;
        }
        if let Some(p) = self.waiting(key)
            && self.put(calls, key, &p).await != Put::Refused
        {
            return MachineValue::Value {
                json: p.to_string(),
            };
        }
        let answer = calls.call("GET", kv_path(key), None, TIMEOUT_MS).await;
        if self.touched().contains(key)
            && let Some(json) = self.cached(key)
        {
            return MachineValue::Value { json };
        }
        if answer.ok() {
            if let Ok(v) = serde_json::from_str(&answer.body) {
                let _ = self.state.put(&self.cache, key, v);
            }
            return MachineValue::Value { json: answer.body };
        }
        if answer.status == 404 {
            let _ = self.state.delete(&self.cache, key);
            return MachineValue::Absent;
        }
        MachineValue::Failed
    }

    /// Records a change: it shows and waits on disk from now on. Run `flush` next.
    pub fn write(&self, key: &str, json: &str) -> Result<(), StateError> {
        let value: Value = serde_json::from_str(json).map_err(|_| StateError::InvalidValue {
            key: key.to_string(),
        })?;
        self.touched().insert(key.to_string());
        // Variables of a provider: no copy of their values in the cache. The next read puts
        // the machine's masked version there.
        if is_secret(key) {
            self.state.delete(&self.cache, key)?;
        } else {
            self.state.put(&self.cache, key, value.clone())?;
        }
        self.keep_waiting(key, value)?;
        self.state.delete(&self.removed, key)
    }

    /// Sends the write that waits, 3 times at most. `false`: it goes again before the next read,
    /// or the machine refused it (`is_pending` is then false): its own value shows again.
    pub async fn flush(&self, calls: &dyn DaemonCalls, key: &str) -> bool {
        let Some(value) = self.waiting(key) else {
            return true;
        };
        for attempt in 0..TRIES {
            match self.put(calls, key, &value).await {
                Put::Sent => return true,
                Put::Refused => {
                    self.read(calls, key).await;
                    return false;
                }
                Put::Later => {}
            }
            if attempt + 1 < TRIES {
                tokio::time::sleep(retry_wait(attempt)).await;
            }
            // A newer write took over: its own flush sends it.
            if self.waiting(key).as_ref() != Some(&value) {
                return true;
            }
        }
        false
    }

    /// Back to the default (a project override that inherits again). `false`: the machine did not
    /// answer, the removal goes again before the next read.
    pub async fn remove(&self, calls: &dyn DaemonCalls, key: &str) -> Result<bool, StateError> {
        self.touched().insert(key.to_string());
        self.state.delete(&self.cache, key)?;
        self.forget_waiting(key)?;
        self.state.put(&self.removed, key, Value::Bool(true))?;
        Ok(self.send_removal(calls, key).await == Put::Sent)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::logic::calls::testing::Script;
    use crate::logic::calls::{Answer, CallFuture};

    #[derive(Default)]
    struct Vault(Mutex<std::collections::HashMap<String, String>>);
    impl SecureStore for Vault {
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

    fn on(d: &Arc<DeviceState>, machine: &str) -> MachineKv {
        MachineKv::new(d.clone(), Arc::new(Vault::default()), machine)
    }
    fn kv() -> (Arc<DeviceState>, MachineKv) {
        let d = DeviceState::in_memory();
        (d.clone(), on(&d, "http://mac"))
    }
    fn value(json: &str) -> MachineValue {
        MachineValue::Value { json: json.into() }
    }
    const GET: &str = "GET /api/kv/settings.a";
    const PUT: &str = "PUT /api/kv/settings.a";

    #[tokio::test]
    async fn answers_update_clear_or_keep_the_cache() {
        let (_, k) = kv();
        let calls = Script::new([
            (GET, 200, "true".to_string()),
            (GET, 0, String::new()),
            (GET, 403, "no".into()),
            (GET, 404, String::new()),
        ]);
        assert_eq!(k.read(&calls, "settings.a").await, value("true"));
        for _ in 0..2 {
            assert_eq!(k.read(&calls, "settings.a").await, MachineValue::Failed);
            assert_eq!(k.cached("settings.a").as_deref(), Some("true"));
        }
        assert_eq!(k.read(&calls, "settings.a").await, MachineValue::Absent);
        assert_eq!(k.cached("settings.a"), None);
    }

    #[tokio::test(start_paused = true)]
    async fn a_write_that_did_not_leave_goes_before_the_next_read_and_wins() {
        let (d, k) = kv();
        k.write("settings.a", "1").unwrap();
        let calls = Script::new([
            (PUT, 0, String::new()),
            (PUT, 500, String::new()),
            (PUT, 0, String::new()),
        ]);
        assert!(!k.flush(&calls, "settings.a").await);
        calls.done();
        // After a restart of the app too.
        let k = on(&d, "http://mac");
        assert_eq!(k.cached("settings.a").as_deref(), Some("1"));
        let calls = Script::new([(PUT, 0, String::new()), (PUT, 200, String::new())]);
        assert_eq!(k.read(&calls, "settings.a").await, value("1"));
        assert!(k.is_pending("settings.a"));
        assert_eq!(k.read(&calls, "settings.a").await, value("1"));
        assert!(!k.is_pending("settings.a"));
        // Another machine has its own values.
        assert_eq!(on(&d, "http://other").cached("settings.a"), None);
    }

    /// Answers a read only after the user changed the key.
    struct ChangeDuringRead<'k>(&'k MachineKv);
    impl DaemonCalls for ChangeDuringRead<'_> {
        fn call<'a>(
            &'a self,
            _: &'static str,
            _: String,
            _: Option<String>,
            _: u64,
        ) -> CallFuture<'a> {
            Box::pin(async {
                self.0.write("settings.a", "\"mine\"").unwrap();
                Answer::new(200, "\"theirs\"")
            })
        }
    }

    #[tokio::test]
    async fn a_key_changed_during_a_read_keeps_the_users_value() {
        let (_, k) = kv();
        let got = k.read(&ChangeDuringRead(&k), "settings.a").await;
        assert_eq!(got, value("\"mine\""));
        assert_eq!(k.cached("settings.a").as_deref(), Some("\"mine\""));
    }

    #[tokio::test]
    async fn provider_variables_are_not_cached_in_clear() {
        let (d, k) = kv();
        k.write("provider-env.claude", r#"{"KEY":"s"}"#).unwrap();
        assert_eq!(k.cached("provider-env.claude"), None);
        let calls = Script::new([("PUT /api/kv/provider-env.claude", 200, String::new())]);
        assert!(k.flush(&calls, "provider-env.claude").await);
        assert!(d.all("kvPending.http://mac").is_empty());
    }

    /// K1: what waits is nowhere on the disk, whatever happens to the send.
    #[tokio::test(start_paused = true)]
    async fn provider_variables_that_wait_are_in_the_secure_store_only() {
        const KEY: &str = "provider-env.claude";
        const PUT: &str = "PUT /api/kv/provider-env.claude";
        let dir = tempfile::tempdir().unwrap();
        let d = DeviceState::open(dir.path().to_string_lossy().into()).unwrap();
        let vault = Arc::new(Vault::default());
        let new = || MachineKv::new(d.clone(), vault.clone(), "http://mac");
        let k = new();
        k.write(KEY, r#"{"KEY":"INVENTED-SECRET-VALUE"}"#).unwrap();
        assert!(
            !k.flush(
                &Script::new([(PUT, 0, ""), (PUT, 0, ""), (PUT, 0, "")].map(|(r, s, b)| (
                    r,
                    s,
                    b.to_string()
                ))),
                KEY
            )
            .await
        );
        for f in std::fs::read_dir(dir.path()).unwrap() {
            let bytes = std::fs::read(f.unwrap().path()).unwrap();
            assert!(!bytes.windows(15).any(|w| w == b"INVENTED-SECRET"));
        }
        // After a restart it still goes, then it is gone from the vault too.
        let k = new();
        assert!(k.is_pending(KEY));
        let calls = Script::new([(PUT, 200, String::new())]);
        k.read(&calls, KEY).await;
        assert!(
            calls.bodies.lock().unwrap()[0]
                .as_ref()
                .unwrap()
                .contains("INVENTED")
        );
        assert!(!k.is_pending(KEY) && vault.0.lock().unwrap().is_empty());
        // A vault that keeps nothing says so.
        struct Leaky;
        impl SecureStore for Leaky {
            fn get(&self, _: String) -> Option<String> {
                None
            }
            fn set(&self, _: String, _: String) {}
            fn remove(&self, _: String) {}
        }
        let k = MachineKv::new(d.clone(), Arc::new(Leaky), "http://mac");
        assert!(k.write(KEY, "{}").is_err() && !k.is_pending(KEY));
    }

    #[tokio::test]
    async fn a_refused_write_is_dropped_and_the_machine_read_again() {
        let (_, k) = kv();
        k.write("settings.a", "\"bad\"").unwrap();
        let calls = Script::new([(PUT, 400, "no".to_string()), (GET, 200, "7".to_string())]);
        assert!(!k.flush(&calls, "settings.a").await);
        calls.done();
        assert!(!k.is_pending("settings.a"));
        assert_eq!(k.cached("settings.a").as_deref(), Some("7"));
    }

    #[tokio::test]
    async fn a_value_removed_offline_does_not_come_back() {
        const DELETE: &str = "DELETE /api/kv/settings.a";
        let (_, k) = kv();
        k.write("settings.a", "1").unwrap();
        let calls = Script::new([
            (DELETE, 0, String::new()),
            (DELETE, 0, String::new()),
            (DELETE, 200, String::new()),
            (GET, 404, String::new()),
        ]);
        assert!(!k.remove(&calls, "settings.a").await.unwrap());
        assert!(k.is_pending("settings.a"));
        for _ in 0..3 {
            assert_eq!(k.read(&calls, "settings.a").await, MachineValue::Absent);
        }
        calls.done();
        // A new value takes the place of the removal.
        assert!(
            !k.remove(&Script::new([(DELETE, 0, String::new())]), "settings.a")
                .await
                .unwrap()
        );
        k.write("settings.a", "2").unwrap();
        assert!(
            k.flush(&Script::new([(PUT, 200, String::new())]), "settings.a")
                .await
        );
        assert!(!k.is_pending("settings.a"));
    }

    #[tokio::test]
    async fn remove_clears_everything_then_deletes() {
        let (_, k) = kv();
        k.write("settings.a", "1").unwrap();
        let calls = Script::new([("DELETE /api/kv/settings.a", 200, String::new())]);
        assert!(k.remove(&calls, "settings.a").await.unwrap());
        assert_eq!(k.cached("settings.a"), None);
        assert!(!k.is_pending("settings.a"));
    }

    #[test]
    fn keys_are_one_path_segment() {
        assert_eq!(
            kv_path("settings.project.a b/c"),
            "/api/kv/settings.project.a%20b%2Fc"
        );
    }
}
