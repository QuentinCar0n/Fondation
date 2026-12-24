//! Cross-device notification presence (design/notifications/inventory.md).
//!
//! Each app (Mac, iPhone, iPad) reports here whether it is in the foreground and which thread it
//! shows. Before a device raises a system alert for a thread, it reads the snapshot: when another
//! device is active, the user is looking there, so this device stays quiet (it only records the
//! notice in its history). When the user opens a thread on one device, that device marks the
//! thread read here, and the other devices remove the alerts they already showed for it.
//!
//! Kept in RAM, like extension statuses: a daemon restart starts with no presence, which only
//! means every device alerts once until the next heartbeat.

use std::collections::{BTreeMap, HashMap};
use std::sync::{Arc, OnceLock};

use axum::extract::{Path, State};
use axum::http::StatusCode;
use axum::routing::{get, post, put};
use axum::{Json, Router};
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};

use crate::FondationRuntime;

/// A device that has not reported for this long counts as away (apps send a heartbeat every
/// 30 seconds while in the foreground, and one report when they go to the background).
pub const STALE_MS: i64 = 75_000;
/// Presence and read marks older than this are dropped.
const FORGET_MS: i64 = 24 * 60 * 60 * 1000;
const MAX_DEVICES: usize = 32;
const MAX_READS: usize = 512;
const MAX_ID: usize = 128;

#[derive(Debug, Clone, Deserialize)]
pub struct PresenceReport {
    pub platform: String,
    pub active: bool,
    #[serde(default)]
    pub viewing_thread_id: Option<String>,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct DevicePresence {
    pub device_id: String,
    pub platform: String,
    /// In the foreground and reported less than `STALE_MS` ago.
    pub active: bool,
    pub viewing_thread_id: Option<String>,
    pub at_ms: i64,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct ReadMark {
    pub at_ms: i64,
    pub device_id: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct ReadReport {
    pub thread_id: String,
    #[serde(default)]
    pub device_id: Option<String>,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct PresenceSnapshot {
    pub now_ms: i64,
    pub stale_ms: i64,
    pub devices: Vec<DevicePresence>,
    pub reads: BTreeMap<String, ReadMark>,
    /// This machine pushes alerts to the registered phones through the account service
    /// (`mobile_push`): a phone in the background leaves thread alerts to the push.
    #[serde(default)]
    pub remote_push: bool,
}

#[derive(Debug, Default)]
pub struct PresenceTable {
    devices: HashMap<String, DevicePresence>,
    reads: HashMap<String, ReadMark>,
}

fn valid_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= MAX_ID
        && id
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.' | ':'))
}

impl PresenceTable {
    /// Stores a device report. False when the ids are not acceptable.
    pub fn report(&mut self, device_id: &str, r: &PresenceReport, now_ms: i64) -> bool {
        if !valid_id(device_id) || r.platform.len() > 32 {
            return false;
        }
        let viewing = r
            .viewing_thread_id
            .as_deref()
            .filter(|t| valid_id(t))
            .map(str::to_string);
        self.forget(now_ms);
        if !self.devices.contains_key(device_id) && self.devices.len() >= MAX_DEVICES {
            // Make room by dropping the device that reported least recently.
            if let Some(oldest) = self
                .devices
                .values()
                .min_by_key(|d| d.at_ms)
                .map(|d| d.device_id.clone())
            {
                self.devices.remove(&oldest);
            }
        }
        self.devices.insert(
            device_id.to_string(),
            DevicePresence {
                device_id: device_id.to_string(),
                platform: r.platform.clone(),
                active: r.active,
                viewing_thread_id: viewing,
                at_ms: now_ms,
            },
        );
        true
    }

    /// Marks a thread read now. False when the ids are not acceptable.
    pub fn mark_read(&mut self, r: &ReadReport, now_ms: i64) -> bool {
        if !valid_id(&r.thread_id) || r.device_id.as_deref().is_some_and(|d| !valid_id(d)) {
            return false;
        }
        self.forget(now_ms);
        if !self.reads.contains_key(&r.thread_id)
            && self.reads.len() >= MAX_READS
            && let Some(oldest) = self
                .reads
                .iter()
                .min_by_key(|(_, m)| m.at_ms)
                .map(|(k, _)| k.clone())
        {
            self.reads.remove(&oldest);
        }
        self.reads.insert(
            r.thread_id.clone(),
            ReadMark {
                at_ms: now_ms,
                device_id: r.device_id.clone(),
            },
        );
        true
    }

    pub fn snapshot(&self, now_ms: i64) -> PresenceSnapshot {
        let mut devices: Vec<DevicePresence> = self
            .devices
            .values()
            .filter(|d| now_ms - d.at_ms < FORGET_MS)
            .map(|d| DevicePresence {
                active: d.active && now_ms - d.at_ms < STALE_MS,
                ..d.clone()
            })
            .collect();
        devices.sort_by(|a, b| a.device_id.cmp(&b.device_id));
        let reads = self
            .reads
            .iter()
            .filter(|(_, m)| now_ms - m.at_ms < FORGET_MS)
            .map(|(k, v)| (k.clone(), v.clone()))
            .collect();
        PresenceSnapshot {
            now_ms,
            stale_ms: STALE_MS,
            devices,
            reads,
            remote_push: false,
        }
    }

    fn forget(&mut self, now_ms: i64) {
        self.devices.retain(|_, d| now_ms - d.at_ms < FORGET_MS);
        self.reads.retain(|_, m| now_ms - m.at_ms < FORGET_MS);
    }
}

fn table() -> &'static Mutex<PresenceTable> {
    static T: OnceLock<Mutex<PresenceTable>> = OnceLock::new();
    T.get_or_init(Default::default)
}

fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

/// The snapshot now (used by `mobile_push` before it alerts a phone).
pub fn current() -> PresenceSnapshot {
    table().lock().snapshot(now_ms())
}

async fn api_snapshot(State(rt): State<Arc<FondationRuntime>>) -> Json<PresenceSnapshot> {
    let mut s = current();
    s.remote_push = crate::mobile_push::alerts_active(&rt);
    Json(s)
}

async fn api_report(
    State(rt): State<Arc<FondationRuntime>>,
    Path(device_id): Path<String>,
    Json(r): Json<PresenceReport>,
) -> Result<Json<PresenceSnapshot>, StatusCode> {
    let now = now_ms();
    let mut s = {
        let mut t = table().lock();
        if !t.report(&device_id, &r, now) {
            return Err(StatusCode::BAD_REQUEST);
        }
        t.snapshot(now)
    };
    s.remote_push = crate::mobile_push::alerts_active(&rt);
    crate::main_chat::presence_changed(&rt);
    Ok(Json(s))
}

async fn api_read(Json(r): Json<ReadReport>) -> StatusCode {
    if table().lock().mark_read(&r, now_ms()) {
        StatusCode::NO_CONTENT
    } else {
        StatusCode::BAD_REQUEST
    }
}

/// What `PUT /api/notifications/presence/{device_id}` does, for the tests of other modules.
#[cfg(test)]
pub(crate) fn report_for_tests(device_id: &str, r: &PresenceReport, now: i64) -> bool {
    table().lock().report(device_id, r, now)
}

pub fn notice_presence_router() -> Router<Arc<FondationRuntime>> {
    Router::new()
        .route("/api/notifications/presence", get(api_snapshot))
        .route("/api/notifications/presence/{device_id}", put(api_report))
        .route("/api/notifications/read", post(api_read))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn rep(active: bool, viewing: Option<&str>) -> PresenceReport {
        PresenceReport {
            platform: "ios".into(),
            active,
            viewing_thread_id: viewing.map(str::to_string),
        }
    }

    #[test]
    fn report_then_snapshot_keeps_active_device() {
        let mut t = PresenceTable::default();
        assert!(t.report("mac-1", &rep(true, Some("thr_a")), 1_000));
        let s = t.snapshot(2_000);
        assert_eq!(s.devices.len(), 1);
        assert!(s.devices[0].active);
        assert_eq!(s.devices[0].viewing_thread_id.as_deref(), Some("thr_a"));
    }

    #[test]
    fn stale_device_reads_as_away() {
        let mut t = PresenceTable::default();
        t.report("mac-1", &rep(true, None), 1_000);
        let s = t.snapshot(1_000 + STALE_MS + 1);
        assert!(!s.devices[0].active);
    }

    #[test]
    fn old_entries_are_forgotten() {
        let mut t = PresenceTable::default();
        t.report("mac-1", &rep(false, None), 0);
        t.mark_read(
            &ReadReport {
                thread_id: "thr_a".into(),
                device_id: None,
            },
            0,
        );
        let s = t.snapshot(FORGET_MS + 1);
        assert!(s.devices.is_empty());
        assert!(s.reads.is_empty());
    }

    #[test]
    fn rejects_bad_ids() {
        let mut t = PresenceTable::default();
        assert!(!t.report("", &rep(true, None), 0));
        assert!(!t.report("a/b", &rep(true, None), 0));
        assert!(!t.mark_read(
            &ReadReport {
                thread_id: "x y".into(),
                device_id: None
            },
            0
        ));
        // A bad viewing id is dropped, the report itself is kept.
        assert!(t.report("ok", &rep(true, Some("../etc")), 0));
        assert_eq!(t.snapshot(1).devices[0].viewing_thread_id, None);
    }

    #[test]
    fn read_marks_update_in_place() {
        let mut t = PresenceTable::default();
        let r = ReadReport {
            thread_id: "thr_a".into(),
            device_id: Some("ipad".into()),
        };
        t.mark_read(&r, 10);
        t.mark_read(&r, 20);
        let s = t.snapshot(30);
        assert_eq!(s.reads.len(), 1);
        assert_eq!(s.reads["thr_a"].at_ms, 20);
    }

    #[test]
    fn device_table_is_bounded() {
        let mut t = PresenceTable::default();
        for i in 0..(MAX_DEVICES + 5) {
            t.report(&format!("d{i}"), &rep(true, None), i as i64);
        }
        let s = t.snapshot(100);
        assert_eq!(s.devices.len(), MAX_DEVICES);
        assert!(!s.devices.iter().any(|d| d.device_id == "d0"));
    }
}
