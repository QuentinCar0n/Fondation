//! Auto-settle of inactive threads (T3 Settings > Threads > Auto-settle > "Auto-settle inactive
//! threads" / "Inactive days").
//!
//! A ticker scans the threads and settles each one inactive for longer than the delay, through
//! `OrchestrationCommand::AutoSettleThread` (T3 `thread.auto-settle`). That command commits the same
//! `ThreadUpserted` event as a manual settle, so Mac and iOS move the row to Settled live.
//!
//! Delay, read from the KV store the clients write (`/api/kv/settings.*`):
//! - `settings.project.<project_id>.autoSettleAfterDays` (project override), else
//! - `settings.autoSettleAfterDays` (global), else
//! - T3's default, 7 days (`DEFAULT_SIDEBAR_AUTO_SETTLE_AFTER_DAYS`).
//!
//! A value of `""` or `null` turns auto-settle off (T3 `sidebarAutoSettleAfterDays: null`); a number
//! of days, as a JSON number or string, is clamped to T3's 1...90 range.
//!
//! Merged and closed pull requests (T3 `ThreadSettlementServiceV2` / `resolveAutoSettlementAt`):
//! when a pull request merges or closes through the daemon (Mac/iOS merge and close buttons, agent
//! `pull_request_merge` tool), the threads linked to it, and the agent's own thread, settle through
//! the same `AutoSettleThread` command with `merged_at_ms`, without the inactivity delay. A merge
//! settles only with "Auto-settle merged threads" on (T3 `sidebarAutoSettleOnMerge`, default on); a
//! close always settles (T3 "Closed pull requests still settle automatically"). A thread still
//! working keeps the event pending and settles when that turn ends; a newer turn drops it (T3: the
//! merge must come after the thread's latest resuming message). The switch is
//! `settings.autoSettleMerged` (global) or `settings.project.<id>.autoSettleMerged`, the keys iOS
//! and Mac write. Eligibility: `fondation_orchestrator::merge_settle_eligibility`.
//!
//! Pull requests merged or closed outside Fondation (github.com, `gh` in a terminal): the ticker
//! reads the state of linked pull requests on each scan and settles through the same command, see
//! `crate::pr_poll` (T3 `ThreadSettlementServiceV2.sweep`).
//!
//! "Keep threads with a PR" (T3 `sidebarAutoSettleKeepPullRequests`, default off):
//! `settings.autoSettleKeepPullRequests` or `settings.project.<id>.autoSettleKeepPullRequests`. On,
//! inactivity does not settle a thread with a linked pull request; merge and close still do. As in
//! T3 `resolveAutoSettlementAt`, a linked pull request whose state is not known yet holds the
//! thread back from inactivity settle too.
//!
//! Eligibility is `fondation_orchestrator::auto_settle_eligibility`. Debug builds only:
//! `FONDATION_DEBUG_AUTO_SETTLE_AFTER_MS` replaces the delay and `FONDATION_DEBUG_AUTO_SETTLE_TICK_MS`
//! the scan period, so a test daemon can show a thread settle within seconds.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use fondation_orchestrator::{
    DAY_MS, DEFAULT_AUTO_SETTLE_AFTER_DAYS, MAX_AUTO_SETTLE_AFTER_DAYS, MIN_AUTO_SETTLE_AFTER_DAYS,
    OrchestratorError, auto_settle_eligibility, current_run_id, merge_settle_eligibility,
    merge_settle_retryable,
};
use fondation_protocol::{CommandEnvelope, OrchestrationCommand};
use fondation_store::FondationStore;

use crate::FondationRuntime;

/// KV key of the global "Inactive days" setting.
pub const GLOBAL_KEY: &str = "settings.autoSettleAfterDays";
/// Scan period in release builds.
pub const TICK: Duration = Duration::from_secs(60);

/// KV key of a project's "Inactive days" override.
pub fn project_key(project_id: &str) -> String {
    format!("settings.project.{project_id}.autoSettleAfterDays")
}

/// KV key of the global "Auto-settle merged threads" switch.
pub const ON_MERGE_KEY: &str = "settings.autoSettleMerged";
/// Internal KV entry: merges waiting for their thread to be idle, `{thread_id: merged_at_ms}`.
pub const MERGED_PENDING_KEY: &str = "auto_settle.merged_pending";

/// KV key of the global "Keep threads with a PR" switch.
pub const KEEP_PRS_KEY: &str = "settings.autoSettleKeepPullRequests";

/// KV key of a project's "Keep threads with a PR" override.
pub fn project_keep_prs_key(project_id: &str) -> String {
    format!("settings.project.{project_id}.autoSettleKeepPullRequests")
}

/// Whether "Keep threads with a PR" is on for a project (override, else global, else T3's `false`).
pub fn keep_pull_requests(store: &FondationStore, project_id: &str) -> bool {
    for key in [project_keep_prs_key(project_id), KEEP_PRS_KEY.to_string()] {
        if let Ok(Some(value)) = store.get_kv(&key)
            && let Some(on) = parse_switch(&value)
        {
            return on;
        }
    }
    false
}

/// KV key of a project's "Auto-settle merged threads" override.
pub fn project_on_merge_key(project_id: &str) -> String {
    format!("settings.project.{project_id}.autoSettleMerged")
}

/// Reads a stored switch: JSON bool, or the strings `true`/`false`/`1`/`0`. `None` = not set.
fn parse_switch(value: &serde_json::Value) -> Option<bool> {
    match value {
        serde_json::Value::Bool(b) => Some(*b),
        serde_json::Value::Number(n) => n.as_i64().map(|n| n != 0),
        serde_json::Value::String(s) => match s.trim() {
            "true" | "1" => Some(true),
            "false" | "0" => Some(false),
            _ => None,
        },
        _ => None,
    }
}

/// Whether merged threads of a project auto-settle (project override, else global, else T3's `true`).
pub fn on_merge(store: &FondationStore, project_id: &str) -> bool {
    for key in [project_on_merge_key(project_id), ON_MERGE_KEY.to_string()] {
        if let Ok(Some(value)) = store.get_kv(&key)
            && let Some(on) = parse_switch(&value)
        {
            return on;
        }
    }
    true
}

/// Reads one stored value: `Some(None)` = off, `Some(Some(days))` = on, `None` = not a valid value.
fn parse_days(value: &serde_json::Value) -> Option<Option<i64>> {
    let days = match value {
        serde_json::Value::Null => return Some(None),
        serde_json::Value::String(s) if s.trim().is_empty() => return Some(None),
        serde_json::Value::String(s) => s.trim().parse::<f64>().ok()?,
        serde_json::Value::Number(n) => n.as_f64()?,
        _ => return None,
    };
    if !days.is_finite() {
        return None;
    }
    Some(Some((days.round() as i64).clamp(
        MIN_AUTO_SETTLE_AFTER_DAYS,
        MAX_AUTO_SETTLE_AFTER_DAYS,
    )))
}

/// The delay in days for a project's threads, or `None` when auto-settle is off for it.
pub fn after_days(store: &FondationStore, project_id: &str) -> Option<i64> {
    for key in [project_key(project_id), GLOBAL_KEY.to_string()] {
        if let Ok(Some(value)) = store.get_kv(&key)
            && let Some(days) = parse_days(&value)
        {
            return days;
        }
    }
    Some(DEFAULT_AUTO_SETTLE_AFTER_DAYS)
}

#[cfg(debug_assertions)]
fn debug_ms(var: &str) -> Option<i64> {
    std::env::var(var)
        .ok()?
        .trim()
        .parse::<i64>()
        .ok()
        .filter(|ms| *ms > 0)
}
#[cfg(not(debug_assertions))]
fn debug_ms(_var: &str) -> Option<i64> {
    None
}

/// Delay in milliseconds for a project's threads, or `None` when auto-settle is off for it.
fn after_ms(store: &FondationStore, project_id: &str) -> Option<i64> {
    let days = after_days(store, project_id)?;
    Some(debug_ms("FONDATION_DEBUG_AUTO_SETTLE_AFTER_MS").unwrap_or(days * DAY_MS))
}

/// Settles every eligible thread at `now_ms`. Returns the ids of the threads it settled.
pub fn settle_due(rt: &Arc<FondationRuntime>, now_ms: i64) -> Vec<String> {
    let Ok(state) = rt.store.load_orchestrator_state() else {
        return vec![];
    };
    let snaps = crate::pr_poll::load_snapshots(&rt.store);
    let mut settled = vec![];
    let mut threads: Vec<_> = state.threads.values().collect();
    threads.sort_by(|a, b| a.id.cmp(&b.id));
    for thread in threads {
        let Some(after) = after_ms(&rt.store, &thread.project_id) else {
            continue;
        };
        // A bot's home thread never settles (its guard refuses it too): deleting the bot is the
        // only path that archives it.
        if auto_settle_eligibility(thread, after, now_ms).is_err()
            || fondation_bots::guard::is_bot_home_thread(thread)
        {
            continue;
        }
        // T3 `resolveAutoSettlementAt`: an unknown linked pull request holds the thread, and "Keep
        // threads with a PR" keeps one that has a pull request.
        let verdict = crate::pr_poll::thread_verdict(rt, thread, &snaps);
        if verdict == crate::pr_poll::PrVerdict::Unknown
            || verdict.has_pull_request() && keep_pull_requests(&rt.store, &thread.project_id)
        {
            continue;
        }
        let ok = rt.dispatch(CommandEnvelope {
            idempotency_key: format!("auto_settle_{}_{}", thread.id, thread.updated_at_ms),
            command: OrchestrationCommand::AutoSettleThread {
                thread_id: thread.id.clone(),
                snapshot_at_ms: now_ms,
                snapshot_updated_at_ms: thread.updated_at_ms,
                after_ms: after,
                merged_at_ms: None,
            },
        });
        if ok.is_ok() {
            settled.push(thread.id.clone());
        }
    }
    settled
}

/// A merged or closed pull request waiting to settle one thread.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PendingTerminal {
    pub at_ms: i64,
    /// `true` = merged (needs the switch), `false` = closed (always settles).
    pub merged: bool,
    /// The run the thread was on or had last finished when the pull request merged: a newer run
    /// means the user resumed the thread after the merge, which keeps it active.
    pub run_id: Option<String>,
}

fn load_pending(store: &FondationStore) -> BTreeMap<String, PendingTerminal> {
    store
        .get_kv(MERGED_PENDING_KEY)
        .ok()
        .flatten()
        .and_then(|v| serde_json::from_value(v).ok())
        .unwrap_or_default()
}

fn save_pending(store: &FondationStore, pending: &BTreeMap<String, PendingTerminal>, now_ms: i64) {
    let _ = if pending.is_empty() {
        store.delete_kv(MERGED_PENDING_KEY)
    } else {
        store.put_kv(MERGED_PENDING_KEY, &serde_json::json!(pending), now_ms)
    };
}

/// Records that the pull request of `thread_ids` merged (`merged`) or closed at `at_ms`, then
/// settles those that may settle now. Returns the ids it settled.
pub fn note_terminal(
    rt: &Arc<FondationRuntime>,
    thread_ids: &[String],
    merged: bool,
    at_ms: i64,
) -> Vec<String> {
    if thread_ids.is_empty() {
        return vec![];
    }
    let Ok(state) = rt.store.load_orchestrator_state() else {
        return vec![];
    };
    let mut pending = load_pending(&rt.store);
    for id in thread_ids {
        let Some(thread) = state.threads.get(id) else {
            continue;
        };
        let run_id = current_run_id(&thread.run_state).map(str::to_string);
        pending.insert(
            id.clone(),
            PendingTerminal {
                at_ms,
                merged,
                run_id,
            },
        );
    }
    save_pending(&rt.store, &pending, at_ms);
    settle_merged_due(rt, at_ms)
}

/// Threads linked to pull request `number` of the repository at `root`, plus `caller` (the thread
/// whose agent merged it).
pub fn threads_for_pull_request(
    rt: &FondationRuntime,
    root: &Path,
    number: u64,
    caller: Option<&str>,
) -> Vec<String> {
    let Ok(state) = rt.store.load_orchestrator_state() else {
        return vec![];
    };
    let same_root = |tid: &str| {
        state.threads.get(tid).is_some_and(|t| {
            rt.resolve_project_root(&t.project_id)
                .is_some_and(|r| r == root)
        })
    };
    let mut ids: Vec<String> = rt
        .store
        .list_all_external_links("pr")
        .unwrap_or_default()
        .into_iter()
        .filter(|(tid, url)| {
            crate::thread_links::link_number(url) == Some(number) && same_root(tid)
        })
        .map(|(tid, _)| tid)
        .collect();
    if let Some(c) = caller.filter(|c| state.threads.contains_key(*c)) {
        ids.push(c.to_string());
    }
    ids.sort();
    ids.dedup();
    ids
}

/// Pull request `number` of `root` merged (`merged`) or closed through the daemon.
pub fn note_pull_request_terminal(
    rt: &Arc<FondationRuntime>,
    root: &Path,
    number: u64,
    merged: bool,
    caller: Option<&str>,
) -> Vec<String> {
    let ids = threads_for_pull_request(rt, root, number, caller);
    note_terminal(rt, &ids, merged, crate::now_ms())
}

/// Settles the pending threads that may settle at `now_ms`; drops the events that can no longer
/// settle a thread (merge with the switch off, "Never", user un-settle, resumed since, gone, settled).
pub fn settle_merged_due(rt: &Arc<FondationRuntime>, now_ms: i64) -> Vec<String> {
    let pending = load_pending(&rt.store);
    if pending.is_empty() {
        return vec![];
    }
    let Ok(state) = rt.store.load_orchestrator_state() else {
        return vec![];
    };
    let mut settled = vec![];
    let mut keep = BTreeMap::new();
    for (thread_id, ev) in &pending {
        let Some(thread) = state.threads.get(thread_id) else {
            continue;
        };
        if ev.merged && !on_merge(&rt.store, &thread.project_id) {
            continue;
        }
        if current_run_id(&thread.run_state) != ev.run_id.as_deref() {
            continue;
        }
        // Not retryable: a bot's home thread never settles.
        if fondation_bots::guard::is_bot_home_thread(thread) {
            continue;
        }
        if let Err(reason) = merge_settle_eligibility(thread, now_ms) {
            if merge_settle_retryable(reason) {
                keep.insert(thread_id.clone(), ev.clone());
            }
            continue;
        }
        let res = rt.dispatch(CommandEnvelope {
            idempotency_key: format!(
                "auto_settle_pr_{}_{}_{}",
                thread.id, ev.at_ms, thread.updated_at_ms
            ),
            command: OrchestrationCommand::AutoSettleThread {
                thread_id: thread.id.clone(),
                snapshot_at_ms: now_ms,
                snapshot_updated_at_ms: thread.updated_at_ms,
                after_ms: 0,
                merged_at_ms: Some(ev.at_ms),
            },
        });
        let changed =
            OrchestratorError::AutoSettleRejected("thread changed since the scan").to_string();
        match res {
            Ok(_) => settled.push(thread_id.clone()),
            Err(e) if e.contains(&changed) => {
                keep.insert(thread_id.clone(), ev.clone());
            }
            Err(_) => {}
        }
    }
    // Events noted while this pass ran stay pending; the ones this pass handled keep its verdict.
    let mut latest = load_pending(&rt.store);
    for id in pending.keys() {
        if latest.get(id) == pending.get(id) {
            match keep.remove(id) {
                Some(ev) => latest.insert(id.clone(), ev),
                None => latest.remove(id),
            };
        }
    }
    save_pending(&rt.store, &latest, now_ms);
    settled
}

/// Starts the ticker (only inside a Tokio runtime): one scan at start, then one per period.
pub fn spawn_ticker(rt: Arc<FondationRuntime>) {
    let Ok(handle) = tokio::runtime::Handle::try_current() else {
        return;
    };
    let period = debug_ms("FONDATION_DEBUG_AUTO_SETTLE_TICK_MS")
        .map(|ms| Duration::from_millis(ms as u64))
        .unwrap_or(TICK);
    handle.spawn(async move {
        let mut every = tokio::time::interval(period);
        loop {
            if rt.until_shutdown(every.tick()).await.is_none() {
                break;
            }
            let now = crate::now_ms();
            settle_merged_due(&rt, now);
            poll_pull_requests(&rt).await;
            settle_due(&rt, crate::now_ms());
        }
    });
}

/// Reads linked pull requests with `gh` off the async runtime (bounded like the other `gh` reads).
async fn poll_pull_requests(rt: &Arc<FondationRuntime>) {
    use std::sync::atomic::{AtomicBool, Ordering};
    // A sweep that outlived its timeout is still running: do not start a second one.
    static RUNNING: AtomicBool = AtomicBool::new(false);
    let Some(source) = crate::pr_poll::GhSource::find() else {
        return;
    };
    if RUNNING.swap(true, Ordering::AcqRel) {
        return;
    }
    let rt = Arc::clone(rt);
    let job = tokio::task::spawn_blocking(move || {
        let ids = crate::pr_poll::poll_linked_pull_requests(&rt, &source, crate::now_ms());
        RUNNING.store(false, Ordering::Release);
        ids
    });
    match tokio::time::timeout(Duration::from_secs(120), job).await {
        Ok(Ok(ids)) if !ids.is_empty() => {
            tracing::info!(count = ids.len(), "linked_pull_requests_settled")
        }
        Ok(_) => {}
        Err(_) => tracing::warn!("linked_pull_request_poll_timed_out"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use fondation_auth::{AssetStore, HostIdentity};
    use fondation_protocol::{InteractionMode, RunState, RuntimeMode};
    use fondation_providers::ProviderRegistry;
    use std::path::Path;

    fn runtime(dir: &Path) -> Arc<FondationRuntime> {
        let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
        FondationRuntime::new(id, store, assets, Arc::new(ProviderRegistry::default()), 0)
    }

    fn thread(rt: &Arc<FondationRuntime>, pid: &str, tid: &str) -> i64 {
        if !rt
            .store
            .load_orchestrator_state()
            .unwrap()
            .projects
            .contains_key(pid)
        {
            rt.dispatch(CommandEnvelope {
                idempotency_key: format!("cp_{pid}"),
                command: OrchestrationCommand::CreateProject {
                    project_id: pid.into(),
                    name: "p".into(),
                    root_path: std::env::temp_dir().to_string_lossy().into(),
                },
            })
            .unwrap();
        }
        rt.dispatch(CommandEnvelope {
            idempotency_key: format!("ct_{tid}"),
            command: OrchestrationCommand::CreateThread {
                thread_id: tid.into(),
                project_id: pid.into(),
                title: tid.into(),
                provider_instance_id: "replay".into(),
                model_id: None,
                runtime_mode: RuntimeMode::Auto,
                interaction_mode: InteractionMode::Default,
                use_worktree: false,
                base_branch: None,
                parent_thread_id: None,
                link_origin: None,
                is_side_chat: false,
            },
        })
        .unwrap();
        rt.store.load_orchestrator_state().unwrap().threads[tid].updated_at_ms
    }

    fn settled_at(rt: &Arc<FondationRuntime>, tid: &str) -> Option<i64> {
        rt.store.load_orchestrator_state().unwrap().threads[tid].settled_at_ms
    }

    #[test]
    fn default_seven_days_settles_only_inactive_threads_and_skips_never() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        let t0 = thread(&rt, "p1", "t_old");
        thread(&rt, "p1", "t_never");
        rt.dispatch(CommandEnvelope {
            idempotency_key: "never".into(),
            command: OrchestrationCommand::SetThreadAutoSettle {
                thread_id: "t_never".into(),
                disabled: true,
            },
        })
        .unwrap();
        // Six days later: nothing is due.
        assert!(settle_due(&rt, t0 + 6 * DAY_MS).is_empty());
        // Eight days later: the inactive thread settles, the "Never" one does not.
        assert_eq!(settle_due(&rt, t0 + 8 * DAY_MS), vec!["t_old".to_string()]);
        assert!(settled_at(&rt, "t_old").is_some());
        assert_eq!(settled_at(&rt, "t_never"), None);
        // A second pass does nothing more.
        assert!(settle_due(&rt, t0 + 9 * DAY_MS).is_empty());
    }

    #[test]
    fn global_setting_off_or_shorter_and_project_override() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        let t0 = thread(&rt, "p1", "t1");
        thread(&rt, "p2", "t2");
        // "Auto-settle inactive threads" off.
        rt.store
            .put_kv(GLOBAL_KEY, &serde_json::json!(""), 0)
            .unwrap();
        assert_eq!(after_days(&rt.store, "p1"), None);
        assert!(settle_due(&rt, t0 + 60 * DAY_MS).is_empty());
        // Global 2 days, project p2 overrides to off.
        rt.store
            .put_kv(GLOBAL_KEY, &serde_json::json!("2"), 0)
            .unwrap();
        rt.store
            .put_kv(&project_key("p2"), &serde_json::Value::Null, 0)
            .unwrap();
        assert!(settle_due(&rt, t0 + DAY_MS).is_empty());
        assert_eq!(settle_due(&rt, t0 + 3 * DAY_MS), vec!["t1".to_string()]);
        assert_eq!(settled_at(&rt, "t2"), None);
        // Out-of-range values clamp to T3's 1...90.
        rt.store
            .put_kv(GLOBAL_KEY, &serde_json::json!(500), 0)
            .unwrap();
        assert_eq!(after_days(&rt.store, "p1"), Some(90));
    }

    #[tokio::test]
    async fn active_thread_is_not_settled_and_activity_wakes_a_settled_one() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        let t0 = thread(&rt, "p1", "t1");
        assert_eq!(settle_due(&rt, t0 + 8 * DAY_MS), vec!["t1".to_string()]);
        // New activity: a turn un-settles the thread (T3 "Any new activity un-settles").
        rt.dispatch(CommandEnvelope {
            idempotency_key: "send1".into(),
            command: OrchestrationCommand::SendTurn {
                sender: None,
                model_options: None,
                thread_id: "t1".into(),
                run_id: "r1".into(),
                text: "go".into(),
                attachments: vec![],
                model_id: None,
                provider_instance_id: None,
                runtime_mode: None,
                interaction_mode: None,
            },
        })
        .unwrap();
        let t = rt.store.load_orchestrator_state().unwrap().threads["t1"].clone();
        assert_eq!(t.settled_at_ms, None);
        // While the turn runs, even a long-idle clock does not settle it.
        if matches!(
            t.run_state,
            RunState::Starting { .. } | RunState::Running { .. }
        ) {
            assert!(settle_due(&rt, t0 + 30 * DAY_MS).is_empty());
        } else {
            panic!("expected a running turn, got {:?}", t.run_state);
        }
    }

    #[test]
    fn user_unsettle_keeps_a_thread_active_until_new_activity() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        let t0 = thread(&rt, "p1", "t1");
        assert_eq!(settle_due(&rt, t0 + 8 * DAY_MS), vec!["t1".to_string()]);
        rt.dispatch(CommandEnvelope {
            idempotency_key: "unsettle".into(),
            command: OrchestrationCommand::SettleThread {
                thread_id: "t1".into(),
                settled: false,
            },
        })
        .unwrap();
        assert_eq!(settled_at(&rt, "t1"), None);
        assert!(settle_due(&rt, t0 + 400 * DAY_MS).is_empty());
    }

    #[test]
    fn merged_pull_request_settles_its_linked_threads_at_once_by_default() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        thread(&rt, "p1", "t_linked");
        thread(&rt, "p1", "t_other");
        thread(&rt, "p1", "t_never");
        rt.store
            .link_external("t_linked", "pr", "https://github.com/o/r/pull/42", 1)
            .unwrap();
        rt.store
            .link_external("t_other", "pr", "https://github.com/o/r/pull/7", 1)
            .unwrap();
        rt.store
            .link_external("t_never", "pr", "https://github.com/o/r/pull/42", 1)
            .unwrap();
        rt.dispatch(CommandEnvelope {
            idempotency_key: "never".into(),
            command: OrchestrationCommand::SetThreadAutoSettle {
                thread_id: "t_never".into(),
                disabled: true,
            },
        })
        .unwrap();
        let root = rt.resolve_project_root("p1").unwrap();
        assert_eq!(
            threads_for_pull_request(&rt, &root, 42, None),
            vec!["t_linked".to_string(), "t_never".to_string()]
        );
        // Default on (T3 `sidebarAutoSettleOnMerge: true`), no inactivity delay.
        assert!(on_merge(&rt.store, "p1"));
        assert_eq!(
            note_pull_request_terminal(&rt, &root, 42, true, None),
            vec!["t_linked".to_string()]
        );
        assert!(settled_at(&rt, "t_linked").is_some());
        assert_eq!(settled_at(&rt, "t_other"), None);
        assert_eq!(settled_at(&rt, "t_never"), None);
        // "Never" drops the merge: nothing stays pending.
        assert!(load_pending(&rt.store).is_empty());
    }

    #[test]
    fn merged_threads_switch_off_globally_or_per_project() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        thread(&rt, "p1", "t1");
        thread(&rt, "p2", "t2");
        rt.store
            .put_kv(ON_MERGE_KEY, &serde_json::json!(false), 0)
            .unwrap();
        rt.store
            .put_kv(&project_on_merge_key("p2"), &serde_json::json!("true"), 0)
            .unwrap();
        assert!(!on_merge(&rt.store, "p1"));
        assert!(on_merge(&rt.store, "p2"));
        let now = crate::now_ms();
        assert_eq!(
            note_terminal(&rt, &["t1".to_string(), "t2".to_string()], true, now),
            vec!["t2".to_string()]
        );
        assert_eq!(settled_at(&rt, "t1"), None);
        assert!(load_pending(&rt.store).is_empty());
        // A closed pull request settles even with the switch off (T3 "Closed pull requests still
        // settle automatically").
        assert_eq!(
            note_terminal(&rt, &["t1".to_string()], false, now),
            vec!["t1".to_string()]
        );
    }

    #[test]
    fn keep_threads_with_a_pr_blocks_inactivity_only_and_unknown_state_holds() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        let t0 = thread(&rt, "p1", "t_pr");
        thread(&rt, "p1", "t_plain");
        thread(&rt, "p2", "t_pr2");
        let url = "https://github.com/o/r/pull/5";
        rt.store.link_external("t_pr", "pr", url, 1).unwrap();
        rt.store.link_external("t_pr2", "pr", url, 1).unwrap();
        // Default off (T3 `sidebarAutoSettleKeepPullRequests: false`).
        assert!(!keep_pull_requests(&rt.store, "p1"));
        // State not read yet: T3 holds the thread (`snapshot === null`).
        assert_eq!(
            settle_due(&rt, t0 + 8 * DAY_MS),
            vec!["t_plain".to_string()]
        );
        // Known open pull request, keep on globally, p2 overrides to off.
        let snap = crate::pr_poll::PrSnapshot {
            read: crate::pr_poll::PrRead {
                state: "open".into(),
                merged_at_ms: None,
                closed_at_ms: None,
                updated_at_ms: Some(t0),
            },
            read_at_ms: t0,
        };
        rt.store
            .put_kv(
                crate::pr_poll::SNAPSHOTS_KEY,
                &serde_json::json!({ url: snap }),
                0,
            )
            .unwrap();
        rt.store
            .put_kv(KEEP_PRS_KEY, &serde_json::json!(true), 0)
            .unwrap();
        rt.store
            .put_kv(&project_keep_prs_key("p2"), &serde_json::json!(false), 0)
            .unwrap();
        assert!(keep_pull_requests(&rt.store, "p1"));
        assert!(!keep_pull_requests(&rt.store, "p2"));
        assert_eq!(settle_due(&rt, t0 + 9 * DAY_MS), vec!["t_pr2".to_string()]);
        assert_eq!(settled_at(&rt, "t_pr"), None);
        // Merge and close still settle with keep on.
        assert_eq!(
            note_terminal(&rt, &["t_pr".to_string()], false, crate::now_ms()),
            vec!["t_pr".to_string()]
        );
        // Keep off: inactivity settles a thread with a known open pull request.
        rt.store
            .put_kv(KEEP_PRS_KEY, &serde_json::json!(false), 0)
            .unwrap();
        assert!(!keep_pull_requests(&rt.store, "p1"));
    }

    #[tokio::test]
    async fn a_working_thread_settles_when_its_turn_ends() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        thread(&rt, "p1", "t1");
        rt.dispatch(CommandEnvelope {
            idempotency_key: "send1".into(),
            command: OrchestrationCommand::SendTurn {
                sender: None,
                model_options: None,
                thread_id: "t1".into(),
                run_id: "r1".into(),
                text: "merge it".into(),
                attachments: vec![],
                model_id: None,
                provider_instance_id: None,
                runtime_mode: None,
                interaction_mode: None,
            },
        })
        .unwrap();
        // The agent merged its pull request mid-turn: the merge waits for the turn.
        let root = rt.resolve_project_root("p1").unwrap();
        assert!(note_pull_request_terminal(&rt, &root, 9, true, Some("t1")).is_empty());
        assert_eq!(
            load_pending(&rt.store).keys().cloned().collect::<Vec<_>>(),
            vec!["t1".to_string()]
        );
        rt.dispatch(CommandEnvelope {
            idempotency_key: "done1".into(),
            command: OrchestrationCommand::ProviderTurnCompleted {
                thread_id: "t1".into(),
                run_id: "r1".into(),
            },
        })
        .unwrap();
        // Still finishing (checkpoint pending): not yet.
        assert_eq!(settled_at(&rt, "t1"), None);
        rt.dispatch(CommandEnvelope {
            idempotency_key: "ckpt1".into(),
            command: OrchestrationCommand::CheckpointCaptured {
                thread_id: "t1".into(),
                run_id: "r1".into(),
                checkpoint_id: "c1".into(),
                git_ref: "refs/x".into(),
                added: 0,
                removed: 0,
            },
        })
        .unwrap();
        assert!(settled_at(&rt, "t1").is_some());
        assert!(load_pending(&rt.store).is_empty());
    }

    #[test]
    fn a_turn_newer_than_the_merge_or_a_user_unsettle_keeps_the_thread_active() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        thread(&rt, "p1", "t1");
        thread(&rt, "p1", "t2");
        let now = crate::now_ms();
        // Merged during run r0; the thread has since moved to another run (here: none/idle).
        let mut pending = BTreeMap::new();
        pending.insert(
            "t1".to_string(),
            PendingTerminal {
                at_ms: now,
                merged: true,
                run_id: Some("r0".into()),
            },
        );
        save_pending(&rt.store, &pending, now);
        assert!(settle_merged_due(&rt, now).is_empty());
        assert_eq!(settled_at(&rt, "t1"), None);
        assert!(load_pending(&rt.store).is_empty());
        // User un-settle (T3 `settledOverride: "active"`) wins over a later merge.
        rt.dispatch(CommandEnvelope {
            idempotency_key: "unsettle".into(),
            command: OrchestrationCommand::SettleThread {
                thread_id: "t2".into(),
                settled: false,
            },
        })
        .unwrap();
        assert!(note_terminal(&rt, &["t2".to_string()], true, crate::now_ms()).is_empty());
        assert_eq!(settled_at(&rt, "t2"), None);
    }
}
