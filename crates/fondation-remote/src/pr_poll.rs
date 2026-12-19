//! Linked pull requests merged or closed outside Fondation (on GitHub, or with `gh` in a terminal).
//!
//! T3 `ThreadSettlementServiceV2.sweep` reads the state of every pull request linked to an
//! auto-settle candidate on each full sweep (once a minute, `Schedule.spaced("1 minute")`), then
//! applies `resolveAutoSettlementAt`. This module does the same in the daemon, on the auto-settle
//! ticker:
//!
//! - candidates are the threads `merge_settle_eligibility` accepts (T3 `isAutoSettlementCandidate`:
//!   not settled, not un-settled by the user, not "Never", not pinned, no turn, approval or queue);
//! - each pull request linked to a candidate is read through a [`PrStateSource`] (`gh pr view <url>`
//!   in production, a fake in the tests). Snapshots persist in the KV entry [`SNAPSHOTS_KEY`];
//! - quiet reads (T3 `quietReadKey`): an open pull request whose last update is at least 30 minutes
//!   older than the read is not read again for 5 minutes. Any other pull request is read on every
//!   sweep. A failed read skips the thread for this sweep (T3 "automatic thread settlement skipped")
//!   and is retried on the next one;
//! - [`pull_request_verdict`] is T3 `settlementPullRequestLinks` + `resolveAutoSettlementAt` +
//!   `pullRequestSettles`: a link with no snapshot yet holds the thread; any open linked pull request
//!   keeps it; else the latest terminal one settles it when it closed, or merged with "Auto-settle
//!   merged threads" on, after the thread's creation and latest user message. A link made after its
//!   pull request was already terminal does not count.
//!
//! A settling thread goes through the same `OrchestrationCommand::AutoSettleThread` as a merge in
//! Fondation, with `merged_at_ms` = the merge or close time.

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;
use std::sync::Arc;

use serde::{Deserialize, Serialize};
use serde_json::Value;

use fondation_orchestrator::merge_settle_eligibility;
use fondation_protocol::{CommandEnvelope, OrchestrationCommand, ThreadSummary};
use fondation_store::FondationStore;

use crate::FondationRuntime;

/// KV entry holding the last known state of each linked pull request, by URL.
pub const SNAPSHOTS_KEY: &str = "auto_settle.pr_snapshots";
/// T3: an open pull request untouched for this long before the read is "quiet" (`18e5`).
pub const QUIET_AFTER_MS: i64 = 30 * 60_000;
/// T3: a quiet pull request is not read again for this long (`3e5`).
pub const QUIET_FOR_MS: i64 = 5 * 60_000;

/// One read of a pull request.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PrRead {
    /// `open`, `merged` or `closed`.
    pub state: String,
    pub merged_at_ms: Option<i64>,
    pub closed_at_ms: Option<i64>,
    pub updated_at_ms: Option<i64>,
}

/// A stored read, with the time it was made.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PrSnapshot {
    #[serde(flatten)]
    pub read: PrRead,
    pub read_at_ms: i64,
}

impl PrRead {
    pub fn is_open(&self) -> bool {
        self.state == "open"
    }
    /// T3 `linkTerminalAtMs`: merge time of a merged pull request, close time of a closed one.
    pub fn terminal_at_ms(&self) -> Option<i64> {
        match self.state.as_str() {
            "merged" => self.merged_at_ms,
            "closed" => self.closed_at_ms,
            _ => None,
        }
    }
}

impl PrSnapshot {
    /// T3 quiet read: open, last updated 30 minutes or more before the read, read under 5 minutes ago.
    pub fn is_quiet(&self, now_ms: i64) -> bool {
        self.read.is_open()
            && self
                .read
                .updated_at_ms
                .is_some_and(|u| self.read_at_ms - u >= QUIET_AFTER_MS)
            && now_ms - self.read_at_ms < QUIET_FOR_MS
    }
}

/// Where pull request states come from.
pub trait PrStateSource: Send + Sync {
    fn read(&self, root: &Path, url: &str) -> Result<PrRead, String>;
}

/// Production source: `gh pr view <url> --json state,mergedAt,closedAt,updatedAt` in the project.
pub struct GhSource {
    pub program: std::path::PathBuf,
}

impl GhSource {
    /// `None` when `gh` is not installed.
    pub fn find() -> Option<Self> {
        crate::activity::find_binary("gh").map(|program| Self { program })
    }
}

pub fn pr_state_args(url: &str) -> Vec<String> {
    [
        "pr",
        "view",
        url,
        "--json",
        "state,mergedAt,closedAt,updatedAt",
    ]
    .iter()
    .map(|s| s.to_string())
    .collect()
}

fn parse_time(v: &Value, key: &str) -> Option<i64> {
    let s = v.get(key)?.as_str()?;
    chrono::DateTime::parse_from_rfc3339(s)
        .ok()
        .map(|d| d.timestamp_millis())
}

/// Parses `gh pr view --json state,mergedAt,closedAt,updatedAt`.
pub fn parse_pr_state(raw: &str) -> Result<PrRead, String> {
    let v: Value = serde_json::from_str(raw).map_err(|e| e.to_string())?;
    let state = v
        .get("state")
        .and_then(Value::as_str)
        .ok_or("missing state")?
        .to_ascii_lowercase();
    if !matches!(state.as_str(), "open" | "merged" | "closed") {
        return Err(format!("unknown pull request state: {state}"));
    }
    Ok(PrRead {
        state,
        merged_at_ms: parse_time(&v, "mergedAt"),
        closed_at_ms: parse_time(&v, "closedAt"),
        updated_at_ms: parse_time(&v, "updatedAt"),
    })
}

impl PrStateSource for GhSource {
    fn read(&self, root: &Path, url: &str) -> Result<PrRead, String> {
        let raw = fondation_git::forge::run_gh(&self.program, root, &pr_state_args(url))
            .map_err(|e| e.to_string())?;
        parse_pr_state(&raw)
    }
}

/// What a thread's linked pull requests say about settling it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PrVerdict {
    /// No linked pull request that counts.
    NoPullRequest,
    /// A counted link has no snapshot yet: T3 settles nothing (`snapshot === null`).
    Unknown,
    /// A linked pull request is still open.
    Open,
    /// The latest terminal pull request does not settle the thread (merge with the switch off, or
    /// before the latest user message).
    Kept,
    /// Settles at once: `merged` or closed at `at_ms`.
    Settles { merged: bool, at_ms: i64 },
}

impl PrVerdict {
    /// T3 `o`: whether the thread counts as having a pull request ("Keep threads with a PR").
    pub fn has_pull_request(&self) -> bool {
        !matches!(self, PrVerdict::NoPullRequest)
    }
}

/// T3 `settlementPullRequestLinks` + the pull request part of `resolveAutoSettlementAt` and
/// `pullRequestSettles`. `links` = (linked_at_ms, snapshot) for each pull request linked to the
/// thread; `resumed_at_ms` = later of the thread's creation and its latest user message.
pub fn pull_request_verdict(
    links: &[(i64, Option<&PrRead>)],
    resumed_at_ms: Option<i64>,
    on_merge: bool,
) -> PrVerdict {
    let counted: Vec<&(i64, Option<&PrRead>)> = links
        .iter()
        .filter(|(linked_at, snap)| match snap {
            None => true,
            Some(r) if r.is_open() => true,
            // A terminal pull request counts only if it ended after it was linked. A missing time
            // reads as -inf (T3), so it never counts.
            Some(r) => r.terminal_at_ms().is_some_and(|t| t >= *linked_at),
        })
        .collect();
    if counted.iter().any(|(_, s)| s.is_none()) {
        return PrVerdict::Unknown;
    }
    if counted.iter().any(|(_, s)| s.is_some_and(PrRead::is_open)) {
        return PrVerdict::Open;
    }
    let Some(latest) = counted
        .iter()
        .filter_map(|(_, s)| *s)
        .max_by_key(|r| r.terminal_at_ms())
    else {
        return PrVerdict::NoPullRequest;
    };
    let merged = latest.state == "merged";
    if !merged && latest.state != "closed" || merged && !on_merge {
        return PrVerdict::Kept;
    }
    match (latest.terminal_at_ms(), resumed_at_ms) {
        (Some(at), Some(resumed)) if at >= resumed => PrVerdict::Settles { merged, at_ms: at },
        _ => PrVerdict::Kept,
    }
}

pub fn load_snapshots(store: &FondationStore) -> BTreeMap<String, PrSnapshot> {
    store
        .get_kv(SNAPSHOTS_KEY)
        .ok()
        .flatten()
        .and_then(|v| serde_json::from_value(v).ok())
        .unwrap_or_default()
}

fn save_snapshots(store: &FondationStore, snaps: &BTreeMap<String, PrSnapshot>, now_ms: i64) {
    let _ = if snaps.is_empty() {
        store.delete_kv(SNAPSHOTS_KEY)
    } else {
        store.put_kv(SNAPSHOTS_KEY, &serde_json::json!(snaps), now_ms)
    };
}

/// Pull request links per thread: thread_id -> [(url, linked_at_ms)].
fn links_by_thread(store: &FondationStore) -> BTreeMap<String, Vec<(String, i64)>> {
    let mut out: BTreeMap<String, Vec<(String, i64)>> = BTreeMap::new();
    for (tid, url, at) in store
        .list_all_external_links_with_time("pr")
        .unwrap_or_default()
    {
        out.entry(tid).or_default().push((url, at));
    }
    out
}

/// The verdict for one thread from the stored snapshots.
pub fn thread_verdict(
    rt: &FondationRuntime,
    thread: &ThreadSummary,
    snaps: &BTreeMap<String, PrSnapshot>,
) -> PrVerdict {
    let links = rt
        .store
        .list_all_external_links_with_time("pr")
        .unwrap_or_default();
    let mine: Vec<(i64, Option<&PrRead>)> = links
        .iter()
        .filter(|(tid, _, _)| tid == &thread.id)
        .map(|(_, url, at)| (*at, snaps.get(url).map(|s| &s.read)))
        .collect();
    if mine.is_empty() {
        return PrVerdict::NoPullRequest;
    }
    let resumed = rt.store.thread_resumed_at_ms(&thread.id).ok().flatten();
    pull_request_verdict(
        &mine,
        resumed,
        crate::auto_settle::on_merge(&rt.store, &thread.project_id),
    )
}

/// One sweep: reads the pull requests linked to auto-settle candidates, stores their state, and
/// settles the threads whose pull requests say so. Returns the ids it settled.
pub fn poll_linked_pull_requests(
    rt: &Arc<FondationRuntime>,
    source: &dyn PrStateSource,
    now_ms: i64,
) -> Vec<String> {
    let Ok(state) = rt.store.load_orchestrator_state() else {
        return vec![];
    };
    let links = links_by_thread(&rt.store);
    let mut snaps = load_snapshots(&rt.store);
    // Forget pull requests no thread links any more.
    let linked: BTreeSet<&String> = links.values().flatten().map(|(u, _)| u).collect();
    snaps.retain(|url, _| linked.contains(url));

    let mut candidates: Vec<&ThreadSummary> = links
        .keys()
        .filter_map(|tid| state.threads.get(tid))
        .filter(|t| {
            merge_settle_eligibility(t, now_ms).is_ok()
                && !fondation_bots::guard::is_bot_home_thread(t)
        })
        .collect();
    candidates.sort_by(|a, b| a.id.cmp(&b.id));

    let mut failed: BTreeSet<String> = BTreeSet::new();
    let mut read: BTreeSet<String> = BTreeSet::new();
    for thread in &candidates {
        let Some(root) = rt.resolve_project_root(&thread.project_id) else {
            continue;
        };
        for (url, _) in &links[&thread.id] {
            if read.contains(url) || failed.contains(url) {
                continue;
            }
            if snaps.get(url).is_some_and(|s| s.is_quiet(now_ms)) {
                continue;
            }
            match source.read(&root, url) {
                Ok(r) => {
                    snaps.insert(
                        url.clone(),
                        PrSnapshot {
                            read: r,
                            read_at_ms: now_ms,
                        },
                    );
                    read.insert(url.clone());
                }
                Err(e) => {
                    tracing::warn!(thread_id = %thread.id, url = %url, error = %e, "linked_pull_request_read_failed");
                    failed.insert(url.clone());
                }
            }
        }
    }
    save_snapshots(&rt.store, &snaps, now_ms);

    let mut settled = vec![];
    for thread in candidates {
        let thread_links = &links[&thread.id];
        if thread_links.iter().any(|(u, _)| failed.contains(u)) {
            continue;
        }
        let mine: Vec<(i64, Option<&PrRead>)> = thread_links
            .iter()
            .map(|(u, at)| (*at, snaps.get(u).map(|s| &s.read)))
            .collect();
        let resumed = rt.store.thread_resumed_at_ms(&thread.id).ok().flatten();
        let on_merge = crate::auto_settle::on_merge(&rt.store, &thread.project_id);
        let PrVerdict::Settles { at_ms, .. } = pull_request_verdict(&mine, resumed, on_merge)
        else {
            continue;
        };
        let res = rt.dispatch(CommandEnvelope {
            idempotency_key: format!(
                "auto_settle_prpoll_{}_{}_{}",
                thread.id, at_ms, thread.updated_at_ms
            ),
            command: OrchestrationCommand::AutoSettleThread {
                thread_id: thread.id.clone(),
                snapshot_at_ms: now_ms,
                snapshot_updated_at_ms: thread.updated_at_ms,
                after_ms: 0,
                merged_at_ms: Some(at_ms),
            },
        });
        match res {
            Ok(_) => settled.push(thread.id.clone()),
            Err(e) => {
                tracing::debug!(thread_id = %thread.id, error = %e, "linked_pull_request_settle_rejected")
            }
        }
    }
    settled
}

#[cfg(test)]
mod tests {
    use super::*;
    use fondation_auth::{AssetStore, HostIdentity};
    use fondation_protocol::{InteractionMode, RuntimeMode};
    use fondation_providers::ProviderRegistry;
    use parking_lot::Mutex;

    /// Fake forge: answers from a table, counts reads, can fail.
    #[derive(Default)]
    struct FakeForge {
        states: Mutex<BTreeMap<String, Result<PrRead, String>>>,
        reads: Mutex<Vec<String>>,
    }
    impl FakeForge {
        fn set(&self, url: &str, r: Result<PrRead, String>) {
            self.states.lock().insert(url.into(), r);
        }
        fn reads(&self) -> Vec<String> {
            self.reads.lock().clone()
        }
    }
    impl PrStateSource for FakeForge {
        fn read(&self, _root: &Path, url: &str) -> Result<PrRead, String> {
            self.reads.lock().push(url.into());
            self.states
                .lock()
                .get(url)
                .cloned()
                .unwrap_or_else(|| Err("not found".into()))
        }
    }

    fn open(updated: i64) -> PrRead {
        PrRead {
            state: "open".into(),
            merged_at_ms: None,
            closed_at_ms: None,
            updated_at_ms: Some(updated),
        }
    }
    fn merged(at: i64) -> PrRead {
        PrRead {
            state: "merged".into(),
            merged_at_ms: Some(at),
            closed_at_ms: Some(at),
            updated_at_ms: Some(at),
        }
    }
    fn closed(at: i64) -> PrRead {
        PrRead {
            state: "closed".into(),
            merged_at_ms: None,
            closed_at_ms: Some(at),
            updated_at_ms: Some(at),
        }
    }

    fn runtime(dir: &Path) -> Arc<FondationRuntime> {
        let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
        FondationRuntime::new(id, store, assets, Arc::new(ProviderRegistry::default()), 0)
    }

    fn thread(rt: &Arc<FondationRuntime>, tid: &str) {
        if !rt
            .store
            .load_orchestrator_state()
            .unwrap()
            .projects
            .contains_key("p1")
        {
            rt.dispatch(CommandEnvelope {
                idempotency_key: "cp".into(),
                command: OrchestrationCommand::CreateProject {
                    project_id: "p1".into(),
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
                project_id: "p1".into(),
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
    }

    fn settled_at(rt: &Arc<FondationRuntime>, tid: &str) -> Option<i64> {
        rt.store.load_orchestrator_state().unwrap().threads[tid].settled_at_ms
    }

    const A: &str = "https://github.com/o/r/pull/1";
    const B: &str = "https://github.com/o/r/pull/2";

    #[test]
    fn parses_gh_state_json() {
        let r = parse_pr_state(r#"{"state":"MERGED","mergedAt":"2026-12-13T09:00:00Z","closedAt":"2026-12-13T09:00:00Z","updatedAt":"2026-12-13T09:00:01Z"}"#).unwrap();
        assert_eq!(r.state, "merged");
        assert_eq!(r.terminal_at_ms(), Some(1_797_152_400_000));
        let o = parse_pr_state(r#"{"state":"OPEN","mergedAt":null,"closedAt":null,"updatedAt":"2026-12-13T09:00:01Z"}"#).unwrap();
        assert!(o.is_open() && o.terminal_at_ms().is_none());
        assert!(parse_pr_state(r#"{"state":"DRAFT"}"#).is_err());
        assert_eq!(
            pr_state_args(A),
            [
                "pr",
                "view",
                A,
                "--json",
                "state,mergedAt,closedAt,updatedAt"
            ]
        );
    }

    #[test]
    fn verdict_follows_t3_resolve_auto_settlement_at() {
        let (m, c, o) = (merged(500), closed(600), open(100));
        // Unknown snapshot holds everything.
        assert_eq!(
            pull_request_verdict(&[(0, None), (0, Some(&m))], Some(10), true),
            PrVerdict::Unknown
        );
        // Any other linked pull request still open keeps the thread.
        assert_eq!(
            pull_request_verdict(&[(0, Some(&m)), (0, Some(&o))], Some(10), true),
            PrVerdict::Open
        );
        // Merge settles with the switch on, not with it off; a close always settles.
        assert_eq!(
            pull_request_verdict(&[(0, Some(&m))], Some(10), true),
            PrVerdict::Settles {
                merged: true,
                at_ms: 500
            }
        );
        assert_eq!(
            pull_request_verdict(&[(0, Some(&m))], Some(10), false),
            PrVerdict::Kept
        );
        assert_eq!(
            pull_request_verdict(&[(0, Some(&c))], Some(10), false),
            PrVerdict::Settles {
                merged: false,
                at_ms: 600
            }
        );
        // Latest terminal pull request wins.
        assert_eq!(
            pull_request_verdict(&[(0, Some(&m)), (0, Some(&c))], Some(10), false),
            PrVerdict::Settles {
                merged: false,
                at_ms: 600
            }
        );
        // A user message after the merge keeps the thread (T3 latestResumingMessageAt).
        assert_eq!(
            pull_request_verdict(&[(0, Some(&m))], Some(501), true),
            PrVerdict::Kept
        );
        // A pull request linked after it merged does not count.
        assert_eq!(
            pull_request_verdict(&[(900, Some(&m))], Some(10), true),
            PrVerdict::NoPullRequest
        );
        assert!(!pull_request_verdict(&[], None, true).has_pull_request());
        assert!(PrVerdict::Open.has_pull_request());
    }

    #[test]
    fn merged_on_github_settles_through_the_poll() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        thread(&rt, "t1");
        rt.store.link_external("t1", "pr", A, 1).unwrap();
        let forge = FakeForge::default();
        let now = crate::now_ms();
        forge.set(A, Ok(open(now)));
        assert!(poll_linked_pull_requests(&rt, &forge, now).is_empty());
        assert_eq!(settled_at(&rt, "t1"), None);
        // Merged on github.com one minute later.
        forge.set(A, Ok(merged(now + 1_000)));
        assert_eq!(
            poll_linked_pull_requests(&rt, &forge, now + 60_000),
            vec!["t1".to_string()]
        );
        assert!(settled_at(&rt, "t1").is_some());
        assert_eq!(load_snapshots(&rt.store)[A].read.state, "merged");
        // Settled: no longer a candidate, so no more reads.
        let n = forge.reads().len();
        assert!(poll_linked_pull_requests(&rt, &forge, now + 120_000).is_empty());
        assert_eq!(forge.reads().len(), n);
    }

    #[test]
    fn another_open_pull_request_or_switch_off_keeps_the_thread_and_close_always_settles() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        thread(&rt, "t1");
        thread(&rt, "t2");
        rt.store.link_external("t1", "pr", A, 1).unwrap();
        rt.store.link_external("t1", "pr", B, 1).unwrap();
        rt.store.link_external("t2", "pr", B, 1).unwrap();
        let forge = FakeForge::default();
        let now = crate::now_ms();
        forge.set(A, Ok(merged(now)));
        forge.set(B, Ok(open(now)));
        assert!(poll_linked_pull_requests(&rt, &forge, now + 1).is_empty());
        assert_eq!(settled_at(&rt, "t1"), None);
        // Switch off: B merged does not settle; then B closed settles t2 (always).
        rt.store
            .put_kv(
                crate::auto_settle::ON_MERGE_KEY,
                &serde_json::json!(false),
                0,
            )
            .unwrap();
        forge.set(B, Ok(merged(now + 5)));
        assert!(poll_linked_pull_requests(&rt, &forge, now + 10).is_empty());
        forge.set(B, Ok(closed(now + 20)));
        assert_eq!(
            poll_linked_pull_requests(&rt, &forge, now + 30),
            vec!["t1".to_string(), "t2".to_string()]
        );
    }

    #[test]
    fn never_unsettle_and_failed_reads_do_not_settle() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        thread(&rt, "t_never");
        thread(&rt, "t_fail");
        rt.store.link_external("t_never", "pr", A, 1).unwrap();
        rt.store.link_external("t_fail", "pr", B, 1).unwrap();
        rt.dispatch(CommandEnvelope {
            idempotency_key: "never".into(),
            command: OrchestrationCommand::SetThreadAutoSettle {
                thread_id: "t_never".into(),
                disabled: true,
            },
        })
        .unwrap();
        let forge = FakeForge::default();
        let now = crate::now_ms();
        forge.set(A, Ok(merged(now)));
        forge.set(B, Err("gh: HTTP 502".into()));
        assert!(poll_linked_pull_requests(&rt, &forge, now + 1).is_empty());
        // "Never" is not a candidate: not even read.
        assert_eq!(forge.reads(), vec![B.to_string()]);
        assert!(!load_snapshots(&rt.store).contains_key(B));
        // Next sweep retries the failed read.
        forge.set(B, Ok(closed(now)));
        assert_eq!(
            poll_linked_pull_requests(&rt, &forge, now + 60_000),
            vec!["t_fail".to_string()]
        );
    }

    #[test]
    fn quiet_open_pull_request_is_read_again_after_five_minutes() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        thread(&rt, "t1");
        rt.store.link_external("t1", "pr", A, 1).unwrap();
        let forge = FakeForge::default();
        let now = crate::now_ms();
        // Last updated an hour before the read: quiet.
        forge.set(A, Ok(open(now - 60 * 60_000)));
        poll_linked_pull_requests(&rt, &forge, now);
        poll_linked_pull_requests(&rt, &forge, now + 60_000);
        poll_linked_pull_requests(&rt, &forge, now + 4 * 60_000);
        assert_eq!(forge.reads().len(), 1);
        // Someone commented on it meanwhile: the read after five minutes sees a fresh update.
        forge.set(A, Ok(open(now + QUIET_FOR_MS - 1)));
        poll_linked_pull_requests(&rt, &forge, now + QUIET_FOR_MS);
        assert_eq!(forge.reads().len(), 2);
        // A recently updated open pull request is read on every sweep.
        poll_linked_pull_requests(&rt, &forge, now + QUIET_FOR_MS + 1);
        poll_linked_pull_requests(&rt, &forge, now + QUIET_FOR_MS + 60_000);
        assert_eq!(forge.reads().len(), 4);
    }

    #[test]
    fn a_message_after_the_merge_keeps_the_thread() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        thread(&rt, "t1");
        rt.store.link_external("t1", "pr", A, 1).unwrap();
        let forge = FakeForge::default();
        // Merged long before the thread existed (and so before its latest resuming point).
        forge.set(A, Ok(merged(2)));
        assert!(poll_linked_pull_requests(&rt, &forge, crate::now_ms()).is_empty());
        assert_eq!(settled_at(&rt, "t1"), None);
    }
}
