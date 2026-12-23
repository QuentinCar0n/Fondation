//! Turns lists of threads and pull requests into notices (`NoticeSources.swift`): a watcher
//! compares each list with the one before.

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, MutexGuard};

use super::model::{NoticeCategory, NoticeDraft, NoticePriority, NoticeRecord};
use crate::logic::composer::send::is_run_working;
use crate::logic::swift;

/// The part of a thread the watcher reads.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct NoticeThread {
    pub id: String,
    pub project_id: Option<String>,
    pub title: String,
    /// `run_state.kind`.
    pub kind: String,
    pub run_id: Option<String>,
    pub pending_approvals: u32,
    pub pending_request_kind: Option<String>,
    /// `run_state.message` and `duration_ms`.
    pub message: Option<String>,
    pub duration_ms: Option<u64>,
    /// Has a parent and is not a side chat: it speaks only when it waits for the user.
    pub is_child: bool,
}

fn awaits(kind: &str) -> bool {
    matches!(kind, "awaiting_input" | "awaiting_approval")
}

fn attention(id: &str) -> String {
    format!("attention:{id}")
}

/// What a list brought.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct NoticeChange {
    pub drafts: Vec<NoticeDraft>,
    /// Keys whose condition cleared, for `NoticeCenter::resolve`.
    pub resolved: Vec<String>,
}

fn duration(ms: u64) -> String {
    let s = ms / 1000;
    match s {
        0..60 => format!("{s}s"),
        60..3600 => format!("{}m {}s", s / 60, s % 60),
        _ => format!("{}h {}m", s / 3600, s % 3600 / 60),
    }
}

fn thread_draft(before: &str, t: &NoticeThread) -> Option<NoticeDraft> {
    if t.is_child && !awaits(&t.kind) {
        return None;
    }
    let mut occurrence = format!("{}:{}", t.kind, t.run_id.as_deref().unwrap_or_default());
    let (key, category, body) = if awaits(&t.kind) {
        let approval = t.kind == "awaiting_approval"
            || (t.pending_approvals > 0 && t.pending_request_kind.as_deref() != Some("user_input"));
        occurrence.push_str(&format!(":{}", t.pending_approvals));
        if approval {
            (
                attention(&t.id),
                NoticeCategory::Approval,
                "Needs your approval".into(),
            )
        } else {
            (
                attention(&t.id),
                NoticeCategory::Question,
                "Needs your answer".into(),
            )
        }
    } else if t.kind == "paused_usage_limit" {
        (
            format!("limit:{}", t.id),
            NoticeCategory::Error,
            "Usage limit reached".into(),
        )
    } else if matches!(t.kind.as_str(), "failed" | "errored") {
        let body = match swift::trim(t.message.as_deref().unwrap_or_default()) {
            "" => "Failed".into(),
            m => format!("Failed: {m}"),
        };
        (format!("failed:{}", t.id), NoticeCategory::Failed, body)
    } else {
        // A turn the user stopped ends as `interrupted`: nothing to tell.
        let was_busy = is_run_working(before.into()) || awaits(before);
        if !was_busy || !matches!(t.kind.as_str(), "idle" | "completed" | "settled") {
            return None;
        }
        let body = t.duration_ms.map_or_else(
            || "Finished".into(),
            |ms| format!("Finished in {}", duration(ms)),
        );
        (
            format!("finished:{}", t.id),
            NoticeCategory::TurnFinished,
            body,
        )
    };
    let title = if t.title.is_empty() {
        "Untitled thread"
    } else {
        &t.title
    };
    Some(NoticeDraft {
        occurrence: Some(occurrence),
        body,
        thread_id: Some(t.id.clone()),
        project_id: t.project_id.clone(),
        ..NoticeDraft::new(key, category, title)
    })
}

/// Open requests of the history whose thread no longer waits.
pub(super) fn stale_attention(records: &[NoticeRecord], threads: &[NoticeThread]) -> Vec<String> {
    let waiting: HashSet<&str> = threads
        .iter()
        .filter(|t| awaits(&t.kind) || t.pending_approvals > 0)
        .map(|t| t.id.as_str())
        .collect();
    records
        .iter()
        .filter(|r| r.category.stays_open() && !r.resolved)
        .filter(|r| {
            r.key
                .strip_prefix("attention:")
                .is_some_and(|id| !waiting.contains(r.thread_id.as_deref().unwrap_or(id)))
        })
        .map(|r| r.key.clone())
        .collect()
}

#[derive(Default)]
struct Threads {
    kinds: HashMap<String, String>,
    primed: bool,
}

/// Watches the thread list. The first list only sets the base.
#[derive(Default, uniffi::Object)]
pub struct ThreadNoticeWatcher {
    last: Mutex<Threads>,
}

impl ThreadNoticeWatcher {
    fn last(&self) -> MutexGuard<'_, Threads> {
        self.last.lock().unwrap_or_else(|p| p.into_inner())
    }
}

#[uniffi::export]
impl ThreadNoticeWatcher {
    /// `kinds`: the states kept from the last run (the phone), or empty.
    #[uniffi::constructor]
    pub fn new(kinds: HashMap<String, String>) -> Arc<Self> {
        Arc::new(ThreadNoticeWatcher {
            last: Mutex::new(Threads {
                primed: !kinds.is_empty(),
                kinds,
            }),
        })
    }

    /// The states to keep for the next run.
    pub fn kinds(&self) -> HashMap<String, String> {
        self.last().kinds.clone()
    }

    pub fn update(&self, threads: Vec<NoticeThread>) -> NoticeChange {
        let mut last = self.last();
        let first = !std::mem::replace(&mut last.primed, true);
        let mut out = NoticeChange::default();
        for t in &threads {
            let before = last.kinds.insert(t.id.clone(), t.kind.clone());
            if first {
                continue;
            }
            let Some(before) = before else {
                // First seen already waiting: the user is needed all the same. Another state of
                // an unknown thread may be old news.
                if awaits(&t.kind) {
                    out.drafts.extend(thread_draft("", t));
                }
                continue;
            };
            if before == t.kind {
                continue;
            }
            if awaits(&before) && !awaits(&t.kind) {
                out.resolved.push(attention(&t.id));
            }
            if before == "paused_usage_limit" {
                out.resolved.push(format!("limit:{}", t.id));
            }
            // Runs again: an earlier failure is old news.
            if is_run_working(t.kind.clone()) {
                out.resolved.push(format!("failed:{}", t.id));
            }
            out.drafts.extend(thread_draft(&before, t));
        }
        let live: HashSet<&str> = threads.iter().map(|t| t.id.as_str()).collect();
        // A thread that left the list while waiting waits for nobody any more.
        let mut gone: Vec<&String> = last
            .kinds
            .iter()
            .filter(|(id, kind)| !live.contains(id.as_str()) && awaits(kind))
            .map(|(id, _)| id)
            .collect();
        gone.sort();
        out.resolved
            .extend(gone.into_iter().map(|id| attention(id)));
        last.kinds.retain(|id, _| live.contains(id.as_str()));
        out
    }
}

/// The part of a pull request the watcher reads.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct NoticePullRequest {
    pub repository: String,
    pub number: u64,
    pub title: String,
    pub project_id: Option<String>,
    pub checks_state: Option<String>,
    pub review_decision: Option<String>,
    /// Its author is the signed-in user; `false` when that user is unknown.
    pub mine: bool,
    pub review_requested: bool,
}

/// Watches the user's pull requests. The first list only sets the base.
#[derive(Default, uniffi::Object)]
pub struct PullRequestNoticeWatcher {
    last: Mutex<Option<HashMap<String, NoticePullRequest>>>,
}

fn pull_request_drafts(old: Option<&NoticePullRequest>, p: &NoticePullRequest) -> Vec<NoticeDraft> {
    let draft = |occurrence: &str, body: &str, priority| NoticeDraft {
        occurrence: Some(occurrence.into()),
        body: body.into(),
        priority,
        project_id: p.project_id.clone(),
        ..NoticeDraft::new(
            key_of(p),
            NoticeCategory::PullRequest,
            format!("#{} {}", p.number, p.title),
        )
    };
    let mut out = Vec::new();
    if let Some(old) = old.filter(|_| p.mine) {
        if p.checks_state != old.checks_state {
            match (p.checks_state.as_deref(), old.checks_state.as_deref()) {
                (Some("failing"), _) => out.push(draft(
                    "checks:failing",
                    "Checks failed",
                    Some(NoticePriority::High),
                )),
                (Some("passing"), Some("pending")) => {
                    out.push(draft("checks:passing", "Checks passed", None));
                }
                _ => {}
            }
        }
        if p.review_decision != old.review_decision {
            match p.review_decision.as_deref() {
                Some("approved") => out.push(draft("review:approved", "Approved", None)),
                Some("changes-requested") => {
                    out.push(draft("review:changes", "Changes requested", None));
                }
                _ => {}
            }
        }
    }
    if p.review_requested && !old.is_some_and(|o| o.review_requested) {
        out.push(draft("review:requested", "Your review is requested", None));
    }
    out
}

fn key_of(p: &NoticePullRequest) -> String {
    format!("pr:{}#{}", p.repository, p.number)
}

#[uniffi::export]
impl PullRequestNoticeWatcher {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Default::default()
    }

    pub fn update(&self, pull_requests: Vec<NoticePullRequest>) -> Vec<NoticeDraft> {
        let mut last = self.last.lock().unwrap_or_else(|p| p.into_inner());
        let out = last.as_ref().map_or_else(Vec::new, |old| {
            pull_requests
                .iter()
                .flat_map(|p| pull_request_drafts(old.get(&key_of(p)), p))
                .collect()
        });
        *last = Some(pull_requests.into_iter().map(|p| (key_of(&p), p)).collect());
        out
    }
}

#[cfg(test)]
mod tests {
    use super::super::engine::Engine;
    use super::super::model::{NoticeContext, NoticePreferences};
    use super::*;

    fn st(id: &str, kind: &str) -> NoticeThread {
        NoticeThread {
            id: id.into(),
            title: format!("Thread {id}"),
            kind: kind.into(),
            run_id: Some("r1".into()),
            duration_ms: Some(65_000),
            ..Default::default()
        }
    }
    fn asks(id: &str, request: &str, approvals: u32) -> NoticeThread {
        NoticeThread {
            pending_approvals: approvals,
            pending_request_kind: Some(request.into()),
            ..st(id, "awaiting_input")
        }
    }
    fn child(t: NoticeThread) -> NoticeThread {
        NoticeThread {
            is_child: true,
            ..t
        }
    }
    fn watcher(first: Vec<NoticeThread>) -> Arc<ThreadNoticeWatcher> {
        let w = ThreadNoticeWatcher::new(HashMap::new());
        assert_eq!(w.update(first), NoticeChange::default());
        w
    }
    fn categories(c: &NoticeChange) -> Vec<NoticeCategory> {
        c.drafts.iter().map(|d| d.category).collect()
    }

    #[test]
    fn run_to_idle_is_finished() {
        let c = watcher(vec![st("a", "running")]).update(vec![st("a", "idle")]);
        assert_eq!(categories(&c), [NoticeCategory::TurnFinished]);
        assert_eq!(c.drafts[0].body, "Finished in 1m 5s");
        assert_eq!(c.drafts[0].occurrence.as_deref(), Some("idle:r1"));
        // The user stopped it.
        let c = watcher(vec![st("a", "running")]).update(vec![st("a", "interrupted")]);
        assert!(c.drafts.is_empty());
        assert_eq!([duration(45_000), duration(7_440_000)], ["45s", "2h 4m"]);
    }

    #[test]
    fn approval_then_answer_resolves() {
        let w = watcher(vec![st("a", "running")]);
        let ask = w.update(vec![asks("a", "approval", 1)]);
        assert_eq!(categories(&ask), [NoticeCategory::Approval]);
        assert_eq!(
            ask.drafts[0].occurrence.as_deref(),
            Some("awaiting_input:r1:1")
        );
        let back = w.update(vec![st("a", "running")]);
        assert!(back.resolved.contains(&"attention:a".to_string()));
        assert!(back.drafts.is_empty());
    }

    #[test]
    fn thread_leaving_the_list_while_waiting_resolves() {
        let w = watcher(vec![st("a", "running"), st("b", "running")]);
        w.update(vec![asks("a", "approval", 1), st("b", "idle")]);
        assert_eq!(w.update(vec![st("b", "idle")]).resolved, ["attention:a"]);
        assert!(w.update(vec![]).resolved.is_empty());
    }

    #[test]
    fn waiting_thread_gone_since_last_launch_resolves() {
        let kinds = [("a", "awaiting_input"), ("b", "idle")].map(|(k, v)| (k.into(), v.into()));
        let w = ThreadNoticeWatcher::new(HashMap::from(kinds));
        assert_eq!(w.update(vec![st("b", "idle")]).resolved, ["attention:a"]);
        assert_eq!(w.kinds().len(), 1);
    }

    #[test]
    fn question_and_failure_and_limit() {
        let w = watcher(vec![
            st("a", "running"),
            st("b", "running"),
            st("c", "running"),
        ]);
        let mut failed = st("b", "failed");
        failed.message = Some(" No tokens ".into());
        let c = w.update(vec![
            asks("a", "user_input", 0),
            failed,
            st("c", "paused_usage_limit"),
        ]);
        use NoticeCategory::*;
        assert_eq!(categories(&c), [Question, Failed, Error]);
        assert_eq!(c.drafts[1].body, "Failed: No tokens");
        assert_eq!(
            w.update(vec![st("c", "idle")]).resolved,
            ["limit:c", "attention:a"]
        );
    }

    #[test]
    fn child_only_when_waiting() {
        let w = watcher(vec![child(st("a", "running")), child(st("b", "running"))]);
        let c = w.update(vec![
            child(st("a", "idle")),
            child(asks("b", "approval", 1)),
        ]);
        assert_eq!(c.drafts.len(), 1);
        assert_eq!(c.drafts[0].thread_id.as_deref(), Some("b"));
    }

    #[test]
    fn new_thread_already_waiting_notifies() {
        let w = watcher(vec![st("a", "idle")]);
        let mut b = asks("b", "approval", 1);
        b.title.clear();
        let c = w.update(vec![st("a", "idle"), b, st("c", "failed")]);
        assert_eq!(categories(&c), [NoticeCategory::Approval]);
        assert_eq!(c.drafts[0].title, "Untitled thread");
    }

    #[test]
    fn restarted_run_resolves_failure() {
        let c = watcher(vec![st("a", "failed")]).update(vec![st("a", "running")]);
        assert_eq!(c.resolved, ["failed:a"]);
    }

    #[test]
    fn stale_requests_are_found() {
        let mut e = Engine::new(vec![], vec![]);
        for id in ["t1", "t2", "t9"] {
            let d = thread_draft("", &asks(id, "approval", 1)).unwrap();
            e.submit(
                &d,
                &NoticePreferences::default(),
                &NoticeContext::default(),
                0,
            );
        }
        let threads = [st("t1", "running"), asks("t2", "approval", 1)];
        assert_eq!(
            stale_attention(&e.history, &threads),
            ["attention:t9", "attention:t1"]
        );
        e.resolve("attention:t9");
        assert_eq!(stale_attention(&e.history, &threads), ["attention:t1"]);
    }

    fn pr(checks: &str, review: Option<&str>, requested: bool, mine: bool) -> NoticePullRequest {
        NoticePullRequest {
            repository: "o/r".into(),
            number: 7,
            title: "Fix".into(),
            project_id: None,
            checks_state: Some(checks.into()),
            review_decision: review.map(Into::into),
            mine,
            review_requested: requested,
        }
    }

    #[test]
    fn pull_request_changes() {
        let w = PullRequestNoticeWatcher::new();
        let up = |p| {
            w.update(vec![p])
                .into_iter()
                .map(|d| d.body)
                .collect::<Vec<_>>()
        };
        assert!(up(pr("pending", None, false, true)).is_empty());
        assert_eq!(up(pr("failing", None, false, true)), ["Checks failed"]);
        assert!(up(pr("pending", None, false, true)).is_empty());
        assert_eq!(up(pr("passing", None, false, true)), ["Checks passed"]);
        assert_eq!(
            up(pr("passing", Some("approved"), false, true)),
            ["Approved"]
        );
        assert_eq!(
            up(pr("passing", Some("changes-requested"), false, true)),
            ["Changes requested"]
        );
        let w = PullRequestNoticeWatcher::new();
        let up = |p| {
            w.update(vec![p])
                .into_iter()
                .map(|d| d.body)
                .collect::<Vec<_>>()
        };
        up(pr("pending", None, false, false));
        assert!(up(pr("failing", None, false, false)).is_empty());
        assert_eq!(
            up(pr("failing", None, true, false)),
            ["Your review is requested"]
        );
        assert!(up(pr("failing", None, true, false)).is_empty());
    }
}
