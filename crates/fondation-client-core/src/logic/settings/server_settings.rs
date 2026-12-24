//! The machine's `/api/settings` (`MacServerSettings`, `SettingsWriteBack.swift`): the rules of
//! [`super::kv_sync`], field by field.
//!
//! Two parts are kept: what the machine last answered, and the fields the user changed that the
//! machine does not have yet. The second is shown on top of the first, and only those fields are
//! sent: another device's change of another field is never undone.

use std::sync::atomic::{AtomicU64, Ordering::SeqCst};
use std::sync::{Arc, Mutex, MutexGuard};

use serde_json::{Map, Value};

use super::kv_sync::{Put, TIMEOUT_MS, TRIES, retry_wait};
use crate::logic::calls::DaemonCalls;
use crate::logic::state::{DeviceState, StateError};
use crate::logic::swift;

type Fields = Map<String, Value>;
const PATH: &str = "/api/settings";

/// The settings of one machine.
pub struct MachineSettingsFields {
    state: Arc<DeviceState>,
    machine: String,
    /// Over each read and change of the two parts together.
    parts: Mutex<()>,
    /// One save at a time: the answers of two would cross.
    saving: tokio::sync::Mutex<()>,
    /// Saves the machine took: a read that began before one is out of date.
    saves: AtomicU64,
}

const CACHE: &str = "serverSettingsCache";
const PENDING: &str = "serverSettingsPending";

impl MachineSettingsFields {
    pub fn new(state: Arc<DeviceState>, machine: &str) -> Self {
        MachineSettingsFields {
            state,
            machine: machine.into(),
            parts: Mutex::default(),
            saving: tokio::sync::Mutex::default(),
            saves: AtomicU64::new(0),
        }
    }

    fn parts(&self) -> MutexGuard<'_, ()> {
        self.parts.lock().unwrap_or_else(|p| p.into_inner())
    }

    fn stored(&self, bucket: &str) -> Option<Fields> {
        match self.state.get(bucket, &self.machine) {
            Some(Value::Object(o)) => Some(o),
            _ => None,
        }
    }

    /// The fields that wait for the machine.
    fn pending(&self) -> Fields {
        self.stored(PENDING).unwrap_or_default()
    }

    fn set_pending(&self, p: Fields) -> Result<(), StateError> {
        if p.is_empty() {
            self.state.delete(PENDING, &self.machine)
        } else {
            self.state.put(PENDING, &self.machine, p.into())
        }
    }

    /// Fields the machine took or refused, unless the user changed them since.
    fn drop_pending(&self, done: &Fields) {
        let mut p = self.pending();
        p.retain(|k, v| done.get(k) != Some(v));
        if let Err(e) = self.set_pending(p) {
            tracing::error!("machine settings: {e}");
        }
    }

    fn remember(&self, s: Fields) -> Result<(), StateError> {
        self.state.put(CACHE, &self.machine, s.into())
    }

    /// The settings shown: the last answer of the machine with the user's changes on top.
    /// `None`: the machine never answered, show the defaults.
    pub fn current(&self) -> Option<Fields> {
        let _parts = self.parts();
        let mut s = self.stored(CACHE)?;
        s.extend(self.pending());
        Some(s)
    }

    /// Changes one field. `true`: run `save` next; `false`: the machine never answered, `load`
    /// sends it.
    pub fn set(&self, field: &str, value: Value) -> Result<bool, StateError> {
        let _parts = self.parts();
        let known = self.stored(CACHE);
        let mut p = self.pending();
        let same = known.as_ref().and_then(|s| s.get(field)) == Some(&value);
        // Back to the machine's value while the other one is on its way: that must be sent.
        if !same || p.contains_key(field) {
            p.insert(field.into(), value);
            self.set_pending(p)?;
        }
        Ok(known.is_some())
    }

    /// Whether the machine keeps the fields a request leaves out. One that does also says which
    /// protocol versions it takes (both came with 43367a4c). `None`: no answer.
    async fn merges(&self, calls: &dyn DaemonCalls) -> Option<bool> {
        let a = calls
            .call("GET", "/api/health".into(), None, TIMEOUT_MS)
            .await;
        let health = a.ok().then(|| swift::json_object(&a.body)).flatten()?;
        Some(health.contains_key("min_protocol_version"))
    }

    /// Sends these fields alone; to an older machine, on top of what it has at this moment.
    async fn put(&self, calls: &dyn DaemonCalls, fields: &Fields) -> Put {
        let body = match self.merges(calls).await {
            None => return Put::Later,
            Some(true) => fields.clone(),
            Some(false) => {
                let a = calls.call("GET", PATH.into(), None, TIMEOUT_MS).await;
                let Some(mut now) = a.ok().then(|| swift::json_object(&a.body)).flatten() else {
                    return Put::Later;
                };
                now.extend(fields.clone());
                now
            }
        };
        let body = Value::Object(body).to_string();
        let answer = calls.call("PUT", PATH.into(), Some(body), TIMEOUT_MS).await;
        let put = Put::of(answer.status);
        if put == Put::Sent {
            self.saves.fetch_add(1, SeqCst);
            let _parts = self.parts();
            let saved = swift::json_object(&answer.body).or_else(|| {
                let mut s = self.stored(CACHE)?;
                s.extend(fields.clone());
                Some(s)
            });
            if let Some(Err(e)) = saved.map(|s| self.remember(s)) {
                tracing::error!("machine settings: {e}");
            }
            self.drop_pending(fields);
        }
        put
    }

    /// `put`, and what the machine refuses is dropped: kept, it would hide the real value and
    /// make every later save fail. Of several fields, only the refused ones go.
    async fn put_or_drop(&self, calls: &dyn DaemonCalls, fields: Fields) -> Put {
        let first = self.put(calls, &fields).await;
        if first != Put::Refused {
            return first;
        }
        let one_by_one: Vec<Fields> = if fields.len() > 1 {
            fields.into_iter().map(|f| Fields::from_iter([f])).collect()
        } else {
            let _parts = self.parts();
            self.drop_pending(&fields);
            return Put::Refused;
        };
        let mut end = Put::Sent;
        for field in one_by_one {
            match self.put(calls, &field).await {
                Put::Sent => {}
                Put::Later => return Put::Later,
                Put::Refused => {
                    let _parts = self.parts();
                    self.drop_pending(&field);
                    end = Put::Refused;
                }
            }
        }
        end
    }

    /// Sends the fields that wait, 3 times at most. `false`: they wait on disk and go after the
    /// next `load`, or the machine refused one of them: `current` then shows what it has.
    pub async fn save(&self, calls: &dyn DaemonCalls) -> bool {
        let _saving = self.saving.lock().await;
        for attempt in 0..TRIES {
            // Read at each try: a retry never carries the older value of a field.
            let fields = {
                let _parts = self.parts();
                self.pending()
            };
            if fields.is_empty() {
                return true;
            }
            match self.put_or_drop(calls, fields).await {
                Put::Sent => return true,
                Put::Refused => return false,
                Put::Later => {}
            }
            if attempt + 1 < TRIES {
                tokio::time::sleep(retry_wait(attempt)).await;
            }
        }
        false
    }

    /// Reads the machine and sends the fields that wait. `false`: the machine did not answer,
    /// what is shown stays.
    pub async fn load(&self, calls: &dyn DaemonCalls) -> Result<bool, StateError> {
        let saves = self.saves.load(SeqCst);
        let answer = calls.call("GET", PATH.into(), None, TIMEOUT_MS).await;
        let read = answer
            .ok()
            .then(|| swift::json_object(&answer.body))
            .flatten();
        let Some(s) = read else {
            return Ok(false);
        };
        let waits = {
            let _parts = self.parts();
            // A save answered meanwhile: its answer is newer than this one.
            if self.saves.load(SeqCst) == saves {
                self.remember(s)?;
            }
            !self.pending().is_empty()
        };
        if waits {
            self.save(calls).await;
        }
        Ok(true)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::logic::calls::testing::Script;
    use serde_json::json;

    const GET: &str = "GET /api/settings";
    const PUT: &str = "PUT /api/settings";
    const HEALTH: &str = "GET /api/health";
    const NEW: &str = r#"{"min_protocol_version":1}"#;

    fn new(d: &Arc<DeviceState>) -> MachineSettingsFields {
        MachineSettingsFields::new(d.clone(), "http://mac")
    }
    fn shown(s: &MachineSettingsFields, field: &str) -> Option<Value> {
        s.current()?.get(field).cloned()
    }
    fn sent(calls: &Script) -> Vec<Value> {
        let bodies = calls.bodies.lock().unwrap();
        let sent = bodies.iter().flatten();
        sent.map(|b| serde_json::from_str(b).unwrap()).collect()
    }
    fn script<const N: usize>(steps: [(&'static str, u16, &str); N]) -> Script {
        Script::new(steps.map(|(r, status, body)| (r, status, body.to_string())))
    }

    #[tokio::test]
    async fn a_change_before_the_first_load_is_applied_to_it() {
        let d = DeviceState::in_memory();
        let s = new(&d);
        assert!(!s.set("theme", json!("dark")).unwrap());
        assert_eq!(s.current(), None);
        let calls = script([
            (GET, 200, r#"{"theme":"system","follow_up_mode":"ask"}"#),
            (HEALTH, 200, NEW),
            (PUT, 200, r#"{"theme":"dark","follow_up_mode":"ask"}"#),
        ]);
        assert!(s.load(&calls).await.unwrap());
        calls.done();
        assert_eq!(sent(&calls), [json!({"theme": "dark"})]);
        assert_eq!(shown(&s, "theme"), Some(json!("dark")));
        assert!(s.pending().is_empty());
        // Known at the next launch before any answer.
        assert_eq!(shown(&new(&d), "follow_up_mode"), Some(json!("ask")));
    }

    #[tokio::test(start_paused = true)]
    async fn fields_that_did_not_leave_come_back_after_a_relaunch() {
        let d = DeviceState::in_memory();
        let s = new(&d);
        let calls = script([
            (GET, 200, r#"{"a":1,"b":1}"#),
            (HEALTH, 0, ""),
            (HEALTH, 200, NEW),
            (PUT, 0, ""),
            (HEALTH, 200, NEW),
            (PUT, 503, ""),
        ]);
        s.load(&calls).await.unwrap();
        assert!(s.set("a", json!(2)).unwrap());
        assert!(!s.save(&calls).await);

        let s = new(&d);
        assert_eq!(shown(&s, "a"), Some(json!(2)));
        // The machine moved `b` meanwhile: only `a` is ours.
        let calls = script([
            (GET, 0, ""),
            (GET, 200, r#"{"a":1,"b":5}"#),
            (HEALTH, 200, NEW),
            (PUT, 200, r#"{"a":2,"b":5}"#),
        ]);
        assert!(!s.load(&calls).await.unwrap());
        assert_eq!(shown(&s, "a"), Some(json!(2)));
        assert!(s.load(&calls).await.unwrap());
        assert_eq!(sent(&calls), [json!({"a": 2})]);
        assert_eq!(shown(&s, "b"), Some(json!(5)));
        assert!(s.pending().is_empty());
    }

    /// A machine that takes a request for the whole settings gets the whole, read just before.
    #[tokio::test]
    async fn an_older_machine_loses_no_field() {
        let d = DeviceState::in_memory();
        let s = new(&d);
        s.remember(Fields::from_iter([("b".to_string(), json!(1))]))
            .unwrap();
        s.set("a", json!(2)).unwrap();
        let calls = script([
            (HEALTH, 200, r#"{"protocol_version":2}"#),
            (GET, 200, r#"{"a":1,"b":21}"#),
            (PUT, 200, r#"{"a":2,"b":21}"#),
        ]);
        assert!(s.save(&calls).await);
        assert_eq!(sent(&calls), [json!({"a": 2, "b": 21})]);
        assert_eq!(shown(&s, "b"), Some(json!(21)));
    }

    /// Runs `now` before it answers the call number `at`.
    struct Meanwhile<'a>(Script, &'a (dyn Fn() + Send + Sync), usize);
    impl DaemonCalls for Meanwhile<'_> {
        fn call<'a>(
            &'a self,
            method: &'static str,
            path: String,
            body: Option<String>,
            timeout_ms: u64,
        ) -> crate::logic::calls::CallFuture<'a> {
            Box::pin(async move {
                let answer = self.0.call(method, path, body, timeout_ms).await;
                if self.0.bodies.lock().unwrap().len() == self.2 {
                    (self.1)();
                }
                answer
            })
        }
    }

    #[tokio::test(start_paused = true)]
    async fn a_late_retry_does_not_carry_the_old_value_of_another_field() {
        let d = DeviceState::in_memory();
        let s = new(&d);
        s.remember(Fields::from_iter([("b".to_string(), json!(14))]))
            .unwrap();
        s.set("a", json!(true)).unwrap();
        let change = || {
            s.set("b", json!(9)).unwrap();
        };
        let steps = script([
            (HEALTH, 200, NEW),
            (PUT, 0, ""),
            (HEALTH, 200, NEW),
            (PUT, 200, r#"{"a":true,"b":9}"#),
        ]);
        let calls = Meanwhile(steps, &change, 2);
        assert!(s.save(&calls).await);
        assert_eq!(sent(&calls.0)[1], json!({"a": true, "b": 9}));
        assert_eq!(shown(&s, "b"), Some(json!(9)));
    }

    #[tokio::test]
    async fn a_slow_load_does_not_cover_a_change() {
        let d = DeviceState::in_memory();
        let s = new(&d);
        s.remember(Fields::from_iter([("b".to_string(), json!(14))]))
            .unwrap();
        // Changed and saved while the answer of the load is on its way.
        let change = || {
            s.set("b", json!(11)).unwrap();
            let calls = script([(HEALTH, 200, NEW), (PUT, 200, r#"{"b":11}"#)]);
            let save = s.save(&calls);
            assert!(
                futures_util::FutureExt::now_or_never(async {
                    tokio::pin!(save);
                    loop {
                        if let std::task::Poll::Ready(sent) = futures_util::poll!(&mut save) {
                            break sent;
                        }
                    }
                })
                .unwrap()
            );
        };
        let calls = Meanwhile(script([(GET, 200, r#"{"b":14}"#)]), &change, 1);
        assert!(s.load(&calls).await.unwrap());
        assert_eq!(shown(&s, "b"), Some(json!(11)));
        assert!(s.pending().is_empty());
    }

    /// A refused field goes; the others are saved, now and later.
    #[tokio::test]
    async fn a_refused_field_does_not_hold_the_others() {
        let d = DeviceState::in_memory();
        let s = new(&d);
        s.remember(Fields::from_iter([
            ("bad".to_string(), json!(1)),
            ("theme".to_string(), json!("system")),
        ]))
        .unwrap();
        s.set("bad", json!("text")).unwrap();
        s.set("theme", json!("dark")).unwrap();
        let calls = script([
            (HEALTH, 200, NEW),
            (PUT, 422, "no"),
            (HEALTH, 200, NEW),
            (PUT, 422, "no"),
            (HEALTH, 200, NEW),
            (PUT, 200, r#"{"bad":1,"theme":"dark"}"#),
        ]);
        assert!(!s.save(&calls).await);
        calls.done();
        assert!(s.pending().is_empty());
        assert_eq!(shown(&s, "bad"), Some(json!(1)));
        assert_eq!(shown(&s, "theme"), Some(json!("dark")));
    }

    #[tokio::test]
    async fn an_unchanged_value_does_not_wait() {
        let d = DeviceState::in_memory();
        let s = new(&d);
        let calls = script([(GET, 200, r#"{"a":1}"#)]);
        s.load(&calls).await.unwrap();
        s.set("a", json!(1)).unwrap();
        assert!(s.pending().is_empty());
    }
}
