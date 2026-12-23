//! Settings kept on the machine, read and written through `/api/kv/{key}` (APPLOGIC-004:
//! `MacKV` in `MacSettingsSync.swift`, `MSServerPrefs` on the phone).
//!
//! - The last known value shows at once.
//! - Read: 2xx is the value, 404 the default, anything else keeps what is shown.
//! - Write: 3 tries; a write that did not leave waits on disk and goes before the next read.
//! - A key the user changed during a read is never overwritten by its answer.

use std::collections::HashSet;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;

use serde_json::Value;

use crate::logic::calls::DaemonCalls;
use crate::logic::state::{DeviceState, StateError};

pub(crate) const TIMEOUT_MS: u64 = 15_000;
pub(crate) const TRIES: u32 = 3;

/// Wait after a failed try (0, 1, 2).
pub(crate) fn retry_wait(attempt: u32) -> Duration {
    Duration::from_millis(600 * u64::from(attempt + 1))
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
    cache: String,
    pending: String,
    /// Keys written since the read under way began.
    touched: Mutex<HashSet<String>>,
}

/// `/api/kv/<key>`, the key escaped as one path segment.
pub(crate) fn kv_path(key: &str) -> String {
    format!("/api/kv/{}", crate::logic::percent::encode(key, "-._~:@"))
}

impl MachineKv {
    /// `machine`: what names the machine for good (its base URL, or its host id over Connect).
    pub fn new(state: Arc<DeviceState>, machine: &str) -> Self {
        MachineKv {
            state,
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

    /// Whether a write still waits for the machine.
    pub fn is_pending(&self, key: &str) -> bool {
        self.state.get(&self.pending, key).is_some()
    }

    fn drop_pending(&self, key: &str, sent: &Value) {
        // A newer write may have replaced ours: only ours is done.
        if self.state.get(&self.pending, key).as_ref() == Some(sent) {
            let _ = self.state.delete(&self.pending, key);
        }
    }

    async fn put(&self, calls: &dyn DaemonCalls, key: &str, value: &Value) -> bool {
        let sent = calls
            .call("PUT", kv_path(key), Some(value.to_string()), TIMEOUT_MS)
            .await
            .ok();
        if sent {
            self.drop_pending(key, value);
        }
        sent
    }

    /// Reads a key. A write that waits is sent first, and is the value.
    pub async fn read(&self, calls: &dyn DaemonCalls, key: &str) -> MachineValue {
        self.touched().remove(key);
        if let Some(p) = self.state.get(&self.pending, key) {
            self.put(calls, key, &p).await;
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
        if key.starts_with("provider-env.") {
            self.state.delete(&self.cache, key)?;
        } else {
            self.state.put(&self.cache, key, value.clone())?;
        }
        self.state.put(&self.pending, key, value)
    }

    /// Sends the write that waits, 3 times at most. `false`: it goes again before the next read.
    pub async fn flush(&self, calls: &dyn DaemonCalls, key: &str) -> bool {
        let Some(value) = self.state.get(&self.pending, key) else {
            return true;
        };
        for attempt in 0..TRIES {
            if self.put(calls, key, &value).await {
                return true;
            }
            if attempt + 1 < TRIES {
                tokio::time::sleep(retry_wait(attempt)).await;
            }
            // A newer write took over: its own flush sends it.
            if self.state.get(&self.pending, key).as_ref() != Some(&value) {
                return true;
            }
        }
        false
    }

    /// Back to the default (a project override that inherits again).
    pub async fn remove(&self, calls: &dyn DaemonCalls, key: &str) -> Result<bool, StateError> {
        self.touched().insert(key.to_string());
        self.state.delete(&self.cache, key)?;
        self.state.delete(&self.pending, key)?;
        Ok(calls
            .call("DELETE", kv_path(key), None, TIMEOUT_MS)
            .await
            .ok())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::logic::calls::testing::Script;
    use crate::logic::calls::{Answer, CallFuture};

    fn kv() -> (Arc<DeviceState>, MachineKv) {
        let d = DeviceState::in_memory();
        (d.clone(), MachineKv::new(d, "http://mac"))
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
        let k = MachineKv::new(d.clone(), "http://mac");
        assert_eq!(k.cached("settings.a").as_deref(), Some("1"));
        let calls = Script::new([(PUT, 0, String::new()), (PUT, 200, String::new())]);
        assert_eq!(k.read(&calls, "settings.a").await, value("1"));
        assert!(k.is_pending("settings.a"));
        assert_eq!(k.read(&calls, "settings.a").await, value("1"));
        assert!(!k.is_pending("settings.a"));
        // Another machine has its own values.
        assert_eq!(MachineKv::new(d, "http://other").cached("settings.a"), None);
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
