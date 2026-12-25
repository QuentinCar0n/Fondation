//! The nightly pass of the central memory (#15): duplicates merged, episodic memories unused
//! for 90 days hidden ([`fondation_memory::maintain`]).

use std::sync::Arc;
use std::time::{Duration, Instant};

use chrono::{DateTime, Local, NaiveDate, Timelike};
use serde_json::{Value, json};

use super::{Central, shared};
use crate::FondationRuntime;

const KV_LAST: &str = "central_memory.maintained_on";
/// Local hour from which a day's pass may run.
const HOUR: u32 = 3;
/// How often the daemon looks whether the pass is due: a Mac asleep at night runs it on waking.
const CHECK_EVERY: Duration = Duration::from_secs(30 * 60);

/// Due once per local day, from [`HOUR`].
pub fn due(now: DateTime<Local>, last: Option<NaiveDate>) -> bool {
    now.hour() >= HOUR && last.is_none_or(|d| d < now.date_naive())
}

fn last_day(rt: &FondationRuntime) -> Option<NaiveDate> {
    let v = rt.store.get_kv(KV_LAST).ok().flatten()?;
    v.as_str()?.parse().ok()
}

/// Runs the pass when it is due (blocking). Returns whether it ran.
pub fn run_if_due(rt: &Arc<FondationRuntime>, c: &Central, now: DateTime<Local>) -> bool {
    if !due(now, last_day(rt)) {
        return false;
    }
    let started = Instant::now();
    match c.store.maintain(now.timestamp_millis()) {
        Ok(r) => tracing::info!(
            merged = r.merged,
            hidden = r.hidden,
            duration_ms = started.elapsed().as_millis() as u64,
            "memory_maintained"
        ),
        Err(e) => {
            tracing::warn!(error = %e, "memory_maintenance_failed");
            return false;
        }
    }
    let day: Value = json!(now.date_naive().to_string());
    let _ = rt.store.put_kv(KV_LAST, &day, crate::now_ms());
    true
}

pub fn spawn_loop(rt: &Arc<FondationRuntime>) {
    if cfg!(test) || super::background_off() || tokio::runtime::Handle::try_current().is_err() {
        return;
    }
    let weak = Arc::downgrade(rt);
    let stop = rt.shutdown.clone();
    tokio::spawn(async move {
        loop {
            tokio::select! {
                _ = stop.cancelled() => break,
                _ = tokio::time::sleep(CHECK_EVERY) => {}
            }
            let Some(rt) = weak.upgrade() else { break };
            let _ = tokio::task::spawn_blocking(move || {
                if let Some(c) = shared(&rt) {
                    run_if_due(&rt, &c, Local::now());
                }
            })
            .await;
        }
    });
}
