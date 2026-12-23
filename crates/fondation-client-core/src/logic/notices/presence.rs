//! Which device the user is on (`NoticePresence.swift`): each app tells the machine whether it is
//! in front and which thread it shows, and reads the other devices back.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard};

use serde::Deserialize;
use serde_json::json;

use super::model::NoticePeer;
use crate::logic::calls::DaemonCalls;
use crate::logic::percent;
use crate::logic::state::{DeviceState, StateError};

const DEVICE_KEY: &str = "fondation.notices.deviceId";
/// Report this often, even without a change.
pub const HEARTBEAT_MS: u32 = 30_000;
/// Read again before a decision when the last read is older.
const STALE_MS: i64 = 10_000;

/// Id of this device for the presence, made once.
#[uniffi::export]
pub fn notice_device_id(state: &DeviceState) -> Result<String, StateError> {
    if let Some(id) = state.pref_str(DEVICE_KEY) {
        return Ok(id);
    }
    // 12 characters of a UUID, its dash included, as in Swift.
    let id = format!("dev-{}", &uuid::Uuid::new_v4().to_string()[..12]);
    state.set_pref(DEVICE_KEY, id.as_str().into())?;
    Ok(id)
}

#[derive(Deserialize)]
struct Device {
    device_id: String,
    platform: String,
    active: bool,
    viewing_thread_id: Option<String>,
    #[serde(rename = "at_ms")]
    _at_ms: i64,
}

#[derive(Deserialize)]
struct Read {
    at_ms: i64,
    device_id: Option<String>,
}

#[derive(Deserialize)]
struct Snapshot {
    now_ms: i64,
    devices: Vec<Device>,
    reads: HashMap<String, Read>,
    /// Older daemons do not send it.
    #[serde(default)]
    remote_push: Option<bool>,
}

/// A thread read on another device, in the clock of this one.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct RemoteRead {
    pub thread_id: String,
    pub at_ms: i64,
}

/// What the machine answered: give `peers` to `NoticeCenter::set_peers` and each read to
/// `thread_read_elsewhere`.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PresenceUpdate {
    pub peers: Vec<NoticePeer>,
    pub reads: Vec<RemoteRead>,
    /// The machine pushes the alerts of threads to the registered phones.
    pub remote_push: bool,
}

#[derive(Default)]
struct Sync {
    last_report: Option<(bool, Option<String>)>,
    last_fetch_ms: Option<i64>,
    /// Read marks applied already, in the machine's clock.
    applied: HashMap<String, i64>,
}

/// Talks to one machine about the presence of this device.
pub struct PresenceSync {
    device_id: String,
    /// `android`, `windows`, `ios`, `macos`.
    platform: String,
    sync: Mutex<Sync>,
}

impl PresenceSync {
    pub fn new(state: &Arc<DeviceState>, platform: &str) -> Result<Self, StateError> {
        Ok(PresenceSync {
            device_id: notice_device_id(state)?,
            platform: platform.into(),
            sync: Mutex::default(),
        })
    }

    fn sync(&self) -> MutexGuard<'_, Sync> {
        self.sync.lock().unwrap_or_else(|p| p.into_inner())
    }

    fn apply(&self, body: &str, now: i64) -> Option<PresenceUpdate> {
        let snap: Snapshot = serde_json::from_str(body).ok()?;
        let mut sync = self.sync();
        sync.last_fetch_ms = Some(now);
        // The two clocks may differ: shift by the gap this answer shows.
        let skew = now - snap.now_ms;
        let mut reads = Vec::new();
        for (thread_id, r) in snap.reads {
            let seen = sync.applied.get(&thread_id).copied().unwrap_or(0);
            if r.device_id.as_ref() == Some(&self.device_id) || r.at_ms <= seen {
                continue;
            }
            sync.applied.insert(thread_id.clone(), r.at_ms);
            reads.push(RemoteRead {
                thread_id,
                at_ms: r.at_ms + skew,
            });
        }
        Some(PresenceUpdate {
            peers: snap
                .devices
                .into_iter()
                .filter(|d| d.device_id != self.device_id)
                .map(|d| NoticePeer {
                    device_id: d.device_id,
                    platform: d.platform,
                    active: d.active,
                    viewing_thread_id: d.viewing_thread_id,
                })
                .collect(),
            reads,
            remote_push: snap.remote_push.unwrap_or(false),
        })
    }

    /// Tells the machine where the user is. `force`: the heartbeat; otherwise only a change is
    /// sent.
    pub async fn report(
        &self,
        calls: &dyn DaemonCalls,
        active: bool,
        viewing: Option<String>,
        force: bool,
        now_ms: i64,
    ) -> Option<PresenceUpdate> {
        {
            let mut sync = self.sync();
            let now = Some((active, viewing.clone()));
            if !force && sync.last_report == now {
                return None;
            }
            sync.last_report = now;
        }
        let mut body = json!({ "platform": self.platform, "active": active });
        if let Some(v) = viewing {
            body["viewing_thread_id"] = v.into();
        }
        let id = percent::encode(&self.device_id, "-._~");
        let path = format!("/api/notifications/presence/{id}");
        let a = calls.call("PUT", path, Some(body.to_string()), 5_000).await;
        (a.status == 200).then(|| self.apply(&a.body, now_ms))?
    }

    /// Reads the other devices before a decision, unless they were read less than 10 s ago.
    pub async fn refresh_if_stale(
        &self,
        calls: &dyn DaemonCalls,
        now_ms: i64,
    ) -> Option<PresenceUpdate> {
        let fresh = |t: i64| now_ms - t < STALE_MS;
        if self.sync().last_fetch_ms.is_some_and(fresh) {
            return None;
        }
        let path = "/api/notifications/presence".into();
        let a = calls.call("GET", path, None, 3_000).await;
        (a.status == 200).then(|| self.apply(&a.body, now_ms))?
    }

    /// Tells the other devices a thread was read here (`NoticeEffects::tell_read`). A failure
    /// is ignored: the next notice tells again.
    pub async fn tell_read(&self, calls: &dyn DaemonCalls, thread_id: &str) {
        let body = json!({ "thread_id": thread_id, "device_id": self.device_id });
        let path = "/api/notifications/read".into();
        calls
            .call("POST", path, Some(body.to_string()), 5_000)
            .await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::logic::calls::testing::Script;

    fn sync() -> PresenceSync {
        let d = DeviceState::in_memory();
        d.set_pref(DEVICE_KEY, "me".into()).unwrap();
        PresenceSync::new(&d, "android").unwrap()
    }
    const SNAP: &str = r#"{"now_ms": 1000, "stale_ms": 75000,
     "devices": [{"device_id": "me", "platform": "ios", "active": false, "viewing_thread_id": null, "at_ms": 900},
                 {"device_id": "mac", "platform": "macos", "active": true, "viewing_thread_id": "t1", "at_ms": 990}],
     "reads": {"t1": {"at_ms": 950, "device_id": "mac"}, "t2": {"at_ms": 960, "device_id": "me"}}}"#;

    #[test]
    fn the_device_id_is_made_once() {
        let d = DeviceState::in_memory();
        let id = notice_device_id(&d).unwrap();
        assert!(id.starts_with("dev-") && id.len() == 16);
        assert_eq!(notice_device_id(&d).unwrap(), id);
    }

    #[test]
    fn peer_presence_decodes() {
        let s = sync();
        // This device's clock is 500 ms ahead.
        let u = s.apply(SNAP, 1500).unwrap();
        assert_eq!(u.peers.len(), 1);
        assert_eq!(
            (
                u.peers[0].device_id.as_str(),
                u.peers[0].viewing_thread_id.as_deref()
            ),
            ("mac", Some("t1"))
        );
        assert_eq!(
            u.reads,
            [RemoteRead {
                thread_id: "t1".into(),
                at_ms: 1450
            }]
        );
        assert!(!u.remote_push);
        // A read is applied once.
        assert!(s.apply(SNAP, 1500).unwrap().reads.is_empty());
        let with = r#"{"now_ms":1,"devices":[],"reads":{},"remote_push":true}"#;
        assert!(s.apply(with, 1).unwrap().remote_push);
        assert!(s.apply("{}", 1).is_none());
    }

    /// Written from `NoticePresenceSync`.
    #[tokio::test]
    async fn only_changes_and_heartbeats_are_sent() {
        let s = sync();
        let put = "PUT /api/notifications/presence/me";
        let calls = Script::new([
            (put, 200, SNAP.to_string()),
            (put, 200, SNAP.into()),
            (put, 0, String::new()),
            ("GET /api/notifications/presence", 200, SNAP.into()),
            ("POST /api/notifications/read", 0, String::new()),
        ]);
        let t1 = || Some("t1".to_string());
        assert!(s.report(&calls, true, t1(), false, 0).await.is_some());
        assert!(s.report(&calls, true, t1(), false, 0).await.is_none());
        assert!(s.report(&calls, true, t1(), true, 0).await.is_some());
        assert!(s.report(&calls, true, None, false, 0).await.is_none());
        assert!(s.refresh_if_stale(&calls, 9_999).await.is_none());
        assert!(s.refresh_if_stale(&calls, 10_000).await.is_some());
        s.tell_read(&calls, "t1").await;
        calls.done();
        let sent = calls.bodies.lock().unwrap();
        assert_eq!(
            sent[2].as_deref(),
            Some(r#"{"active":true,"platform":"android"}"#)
        );
        assert_eq!(
            sent[4].as_deref(),
            Some(r#"{"device_id":"me","thread_id":"t1"}"#)
        );
    }
}
