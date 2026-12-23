//! The machine's `/api/settings` (`MacServerSettings`, `SettingsWriteBack.swift`): the rules of
//! [`super::kv_sync`], field by field. A change made before the first load is kept and applied
//! to it.

use std::sync::{Arc, Mutex, MutexGuard};

use serde_json::{Map, Value};

use super::kv_sync::{TIMEOUT_MS, TRIES, retry_wait};
use crate::logic::calls::DaemonCalls;
use crate::logic::state::{DeviceState, StateError};
use crate::logic::swift;

type Fields = Map<String, Value>;
const PATH: &str = "/api/settings";

#[derive(Default)]
struct Live {
    /// Last answer of the machine, with the user's changes on top.
    settings: Option<Fields>,
    /// What the user wants while some fields wait: a refresh elsewhere does not turn a switch
    /// back.
    desired: Option<Fields>,
    /// Changes made before anything was loaded or cached.
    early: Vec<(String, Value)>,
    restored: bool,
}

/// The settings of one machine.
pub struct MachineSettingsFields {
    state: Arc<DeviceState>,
    machine: String,
    live: Mutex<Live>,
}

const CACHE: &str = "serverSettingsCache";
const PENDING: &str = "serverSettingsPending";

impl MachineSettingsFields {
    pub fn new(state: Arc<DeviceState>, machine: &str) -> Self {
        MachineSettingsFields {
            state,
            machine: machine.into(),
            live: Mutex::new(Live::default()),
        }
    }

    fn live(&self) -> MutexGuard<'_, Live> {
        self.live.lock().unwrap_or_else(|p| p.into_inner())
    }

    fn stored(&self, bucket: &str) -> Option<Fields> {
        match self.state.get(bucket, &self.machine) {
            Some(Value::Object(o)) => Some(o),
            _ => None,
        }
    }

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

    fn remember(&self, s: &Fields) -> Result<(), StateError> {
        self.state.put(CACHE, &self.machine, s.clone().into())
    }

    fn base(&self, live: &Live) -> Option<Fields> {
        live.desired
            .clone()
            .or_else(|| live.settings.clone())
            .or_else(|| self.stored(CACHE))
    }

    /// The settings shown: what the user wants, else the last answer, else the cache. `None`:
    /// nothing known yet, show the defaults.
    pub fn current(&self) -> Option<Fields> {
        let mut live = self.live();
        if !live.restored {
            // Changes of an earlier session that never reached the machine are wanted again.
            live.restored = true;
            let p = self.pending();
            if !p.is_empty()
                && let Some(mut s) = live.settings.clone().or_else(|| self.stored(CACHE))
            {
                s.extend(p);
                live.desired = Some(s);
            }
        }
        self.base(&live)
    }

    /// Changes one field. `true`: run `save` next; `false`: nothing is loaded yet, `load` sends
    /// it.
    pub fn set(&self, field: &str, value: Value) -> Result<bool, StateError> {
        self.current();
        let mut live = self.live();
        let Some(mut s) = self.base(&live) else {
            live.early.push((field.into(), value));
            return Ok(false);
        };
        if s.get(field) != Some(&value) {
            let mut p = self.pending();
            p.insert(field.into(), value.clone());
            self.set_pending(p)?;
        }
        s.insert(field.into(), value);
        live.settings = Some(s.clone());
        live.desired = Some(s.clone());
        self.remember(&s)?;
        Ok(true)
    }

    async fn put(&self, calls: &dyn DaemonCalls, s: &Fields) -> bool {
        let body = Value::Object(s.clone()).to_string();
        let answer = calls.call("PUT", PATH.into(), Some(body), TIMEOUT_MS).await;
        if !answer.ok() {
            return false;
        }
        let mut live = self.live();
        if let Some(saved) = swift::json_object(&answer.body) {
            live.settings = Some(saved);
        }
        // Fields confirmed and not changed since are done.
        let mut p = self.pending();
        p.retain(|k, v| s.get(k) != Some(v));
        if p.is_empty() {
            live.desired = None;
        }
        let _ = self.set_pending(p);
        if let Some(cur) = &live.settings {
            let _ = self.remember(cur);
        }
        true
    }

    /// Sends the settings shown, 3 times at most. `false`: the changed fields wait on disk and
    /// go after the next `load`.
    pub async fn save(&self, calls: &dyn DaemonCalls) -> bool {
        let Some(s) = self.current() else {
            return true;
        };
        for attempt in 0..TRIES {
            if self.put(calls, &s).await {
                return true;
            }
            if attempt + 1 < TRIES {
                tokio::time::sleep(retry_wait(attempt)).await;
            }
        }
        false
    }

    /// Reads the machine, puts the fields that wait on top and sends them. `false`: the machine
    /// did not answer, what is shown stays.
    pub async fn load(&self, calls: &dyn DaemonCalls) -> Result<bool, StateError> {
        let answer = calls.call("GET", PATH.into(), None, TIMEOUT_MS).await;
        let read = answer
            .ok()
            .then(|| swift::json_object(&answer.body))
            .flatten();
        let ok = read.is_some();
        let resend = {
            let mut live = self.live();
            // The fresh answer is the base, not the old wish: another device may have changed
            // the fields that do not wait here.
            let Some(mut s) = read.or_else(|| self.base(&live)) else {
                return Ok(ok);
            };
            let mut p = self.pending();
            s.extend(p.clone());
            for (k, v) in std::mem::take(&mut live.early) {
                if s.get(&k) != Some(&v) {
                    p.insert(k.clone(), v.clone());
                }
                s.insert(k, v);
            }
            self.set_pending(p.clone())?;
            live.restored = true;
            live.desired = (!p.is_empty()).then(|| s.clone());
            self.remember(&s)?;
            live.settings = Some(s);
            ok && !p.is_empty()
        };
        if resend {
            self.save(calls).await;
        }
        Ok(ok)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::logic::calls::testing::Script;
    use serde_json::json;

    const GET: &str = "GET /api/settings";
    const PUT: &str = "PUT /api/settings";
    fn new(d: &Arc<DeviceState>) -> MachineSettingsFields {
        MachineSettingsFields::new(d.clone(), "http://mac")
    }
    fn shown(s: &MachineSettingsFields, field: &str) -> Option<Value> {
        s.current()?.get(field).cloned()
    }

    #[tokio::test]
    async fn a_change_before_the_first_load_is_applied_to_it() {
        let d = DeviceState::in_memory();
        let s = new(&d);
        assert!(!s.set("theme", json!("dark")).unwrap());
        assert_eq!(s.current(), None);
        let calls = Script::new([
            (
                GET,
                200,
                r#"{"theme":"system","follow_up_mode":"ask"}"#.to_string(),
            ),
            (
                PUT,
                200,
                r#"{"theme":"dark","follow_up_mode":"ask"}"#.into(),
            ),
        ]);
        assert!(s.load(&calls).await.unwrap());
        calls.done();
        assert_eq!(shown(&s, "theme"), Some(json!("dark")));
        assert!(s.pending().is_empty());
        // Known at the next launch before any answer.
        assert_eq!(shown(&new(&d), "follow_up_mode"), Some(json!("ask")));
    }

    #[tokio::test(start_paused = true)]
    async fn fields_that_did_not_leave_come_back_after_a_relaunch() {
        let d = DeviceState::in_memory();
        let s = new(&d);
        let calls = Script::new([
            (GET, 200, r#"{"a":1,"b":1}"#.to_string()),
            (PUT, 0, String::new()),
            (PUT, 0, String::new()),
            (PUT, 503, String::new()),
        ]);
        s.load(&calls).await.unwrap();
        assert!(s.set("a", json!(2)).unwrap());
        assert!(!s.save(&calls).await);

        let s = new(&d);
        assert_eq!(shown(&s, "a"), Some(json!(2)));
        // The machine moved `b` meanwhile: only `a` is ours.
        let calls = Script::new([
            (GET, 0, String::new()),
            (GET, 200, r#"{"a":1,"b":5}"#.into()),
            (PUT, 200, r#"{"a":2,"b":5}"#.into()),
        ]);
        assert!(!s.load(&calls).await.unwrap());
        assert_eq!(shown(&s, "a"), Some(json!(2)));
        assert!(s.load(&calls).await.unwrap());
        let sent = calls.bodies.lock().unwrap().pop().unwrap().unwrap();
        assert_eq!(
            serde_json::from_str::<Value>(&sent).unwrap(),
            json!({"a":2,"b":5})
        );
        assert_eq!(shown(&s, "b"), Some(json!(5)));
        assert!(s.pending().is_empty());
    }

    #[tokio::test]
    async fn an_unchanged_value_does_not_wait() {
        let d = DeviceState::in_memory();
        let s = new(&d);
        let calls = Script::new([(GET, 200, r#"{"a":1}"#.to_string())]);
        s.load(&calls).await.unwrap();
        s.set("a", json!(1)).unwrap();
        assert!(s.pending().is_empty());
    }
}
