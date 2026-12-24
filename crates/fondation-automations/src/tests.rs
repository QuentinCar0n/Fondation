//! End-to-end tests of the runner with a fake of every seam: two fake projects, a scripted
//! agent, a fake git workspace, a fake GitHub writer that records what it would have sent, a
//! fake PDF renderer and a settable clock. Nothing here touches GitHub, git or a provider.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use axum::body::Body;
use axum::http::{Request, StatusCode};
use chrono::{NaiveDate, NaiveDateTime};
use fondation_store::FondationStore;
use parking_lot::Mutex;
use tower::ServiceExt;

use crate::api::{ApiState, automations_router};
use crate::host::*;
use crate::model::*;
use crate::runner::{AutomationsRuntime, RunOptions};
use crate::store::{AutomationStore, FoundIssue};

// ── Fakes ──

pub struct FakeIssues {
    pub projects: Vec<ProjectInfo>,
    pub labeled: Mutex<HashMap<String, Vec<FoundIssue>>>,
}

impl IssueSource for FakeIssues {
    fn projects(&self) -> Vec<ProjectInfo> {
        self.projects.clone()
    }
    fn labeled_issues(&self, p: &ProjectInfo, label: &str) -> Result<Vec<FoundIssue>, String> {
        // Issues carry the default label only.
        if label != "fondation:auto" {
            return Ok(vec![]);
        }
        Ok(self.labeled.lock().get(&p.id).cloned().unwrap_or_default())
    }
}

/// What the agent does on one try.
#[derive(Clone)]
pub enum Try {
    /// Finishes with this summary JSON in its last message.
    Says(&'static str),
    /// The turn fails.
    Fails,
    /// Never finishes (stop / timeout tests).
    Hangs,
    /// Opens a card and waits; says this once the user answered (`FakeAgent::answered`).
    Asks(&'static str),
}

pub const FIXED: &str = r#"{"status":"fixed","cause":"The ring read cached limits before the tunnel reconnected.","changes":[{"file":"Sources/UsageStore.swift","what":"wait for connected"}],"tests":{"command":"swift test","passed":312,"failed":0,"total":312},"risk":"low","risk_notes":"reconnect path only","flow":[{"label":"Relay tunnel"},{"label":"UsageStore","changed":true,"note":"waits for connected"},{"label":"/api/usage/limits"},{"label":"Usage ring"}],"pr_title":"Keep the last usage value while reconnecting"}"#;
pub const FAILED_TESTS: &str = r#"{"status":"fixed","cause":"x","tests":{"command":"cargo test","passed":8,"failed":2,"total":10}}"#;
pub const BLOCKED: &str = r#"{"status":"blocked","blocked_reason":"needs a Telegram test token"}"#;

pub struct FakeAgent {
    /// Tries per issue number, in order.
    pub scripts: Mutex<HashMap<u64, Vec<Try>>>,
    /// thread_id -> (issue number, try index)
    pub threads: Mutex<HashMap<String, (u64, usize)>>,
    pub polls: Mutex<HashMap<String, u32>>,
    pub starts: Mutex<Vec<FixRequest>>,
    pub follow_ups: Mutex<Vec<String>>,
    pub cancels: Mutex<Vec<String>>,
    pub worktree: PathBuf,
    /// Cost of each issue's thread (provider usage).
    pub cost: Option<f64>,
    /// Advances the clock by this much on every poll.
    pub clock: Option<(Arc<FakeClock>, chrono::Duration)>,
    /// Who the store says each turn works for, read as the turn starts.
    pub store: AutomationStore,
    pub owners: Mutex<Vec<Option<String>>>,
    pub answered: std::sync::atomic::AtomicBool,
}

impl FakeAgent {
    fn note_owner(&self, thread_id: &str) {
        let owner = self.store.automation_of_thread(thread_id).unwrap();
        self.owners.lock().push(owner);
    }

    fn current(&self, h: &AgentHandle) -> Try {
        let (n, i) = self.threads.lock()[&h.run_id];
        self.scripts
            .lock()
            .get(&n)
            .and_then(|s| s.get(i).cloned())
            .unwrap_or(Try::Fails)
    }
}

impl AgentRunner for FakeAgent {
    fn start(&self, req: &FixRequest) -> Result<AgentHandle, String> {
        self.starts.lock().push(req.clone());
        let tid = req.thread_id.clone();
        self.note_owner(&tid);
        let run = format!("{tid}_0");
        self.threads.lock().insert(run.clone(), (req.number, 0));
        Ok(AgentHandle {
            thread_id: tid,
            run_id: run,
        })
    }
    fn follow_up(&self, h: &AgentHandle, prompt: &str) -> Result<AgentHandle, String> {
        self.follow_ups.lock().push(prompt.to_string());
        self.note_owner(&h.thread_id);
        let (n, i) = self.threads.lock()[&h.run_id];
        let run = format!("{}_{}", h.thread_id, i + 1);
        self.threads.lock().insert(run.clone(), (n, i + 1));
        Ok(AgentHandle {
            thread_id: h.thread_id.clone(),
            run_id: run,
        })
    }
    fn poll(&self, h: &AgentHandle) -> AgentPoll {
        if let Some((c, step)) = &self.clock {
            c.advance(*step);
        }
        let mut polls = self.polls.lock();
        let n = polls.entry(h.run_id.clone()).or_default();
        *n += 1;
        if *n == 1 {
            return AgentPoll::Running;
        }
        match self.current(h) {
            Try::Says(json) => AgentPoll::Done(format!("Done.\n```json\n{json}\n```")),
            Try::Fails => AgentPoll::Failed("provider_error".into()),
            Try::Hangs => AgentPoll::Running,
            Try::Asks(json) => {
                if self.answered.load(std::sync::atomic::Ordering::SeqCst) {
                    AgentPoll::Done(format!("Done.\n```json\n{json}\n```"))
                } else {
                    AgentPoll::Waiting
                }
            }
        }
    }
    fn cancel(&self, h: &AgentHandle) {
        self.cancels.lock().push(h.thread_id.clone());
    }
    fn worktree(&self, _h: &AgentHandle) -> Option<PathBuf> {
        Some(self.worktree.clone())
    }
    fn usage(&self, _h: &AgentHandle) -> TurnUsage {
        TurnUsage {
            cost_usd: self.cost,
            approx_tokens: 40_000,
        }
    }
}

pub struct FakeWorkspace;

impl Workspace for FakeWorkspace {
    fn finalize(&self, _wt: &Path, base: Option<&str>, message: &str) -> Result<DiffInfo, String> {
        assert!(message.starts_with("Fix #"));
        Ok(DiffInfo {
            files: vec![
                "Sources/UsageStore.swift".into(),
                "Tests/UsageStoreTests.swift".into(),
            ],
            added: 38,
            removed: 11,
            stat: " 2 files changed".into(),
            excerpt: "--- a/Sources/UsageStore.swift\n+++ b/Sources/UsageStore.swift\n@@ -10,3 +10,3 @@\n-    let limits = cache.limits ?? .empty\n+    guard tunnel.isConnected else { return keepLastValue() }\n".into(),
            base: base.unwrap_or("main").into(),
        })
    }
}

#[derive(Default)]
pub struct FakeGithub {
    pub prs: Mutex<Vec<PrRequest>>,
    pub comments: Mutex<Vec<(String, u64, String)>>,
}

impl GithubWriter for FakeGithub {
    fn open_pull_request(&self, req: &PrRequest) -> Result<String, String> {
        let mut prs = self.prs.lock();
        prs.push(req.clone());
        Ok(format!(
            "https://github.com/{}/pull/{}",
            req.project.repo.clone().unwrap_or_default(),
            230 + prs.len()
        ))
    }
    fn comment_issue(&self, p: &ProjectInfo, n: u64, body: &str) -> Result<(), String> {
        self.comments
            .lock()
            .push((p.id.clone(), n, body.to_string()));
        Ok(())
    }
}

pub struct FakeEvidence;

impl Evidence for FakeEvidence {
    fn capture_url(&self, _url: &str, out: &Path) -> Result<(), String> {
        std::fs::write(out, b"png").map_err(|e| e.to_string())
    }
    fn render_pdf(&self, html: &Path, pdf: &Path) -> Result<String, String> {
        let h = std::fs::read_to_string(html).map_err(|e| e.to_string())?;
        assert!(h.contains("4. Verification"));
        std::fs::write(pdf, b"%PDF-1.4 fake").map_err(|e| e.to_string())?;
        Ok("fake".into())
    }
}

#[derive(Default)]
pub struct FakeHooks {
    pub digests: Mutex<Vec<Digest>>,
}

impl Hooks for FakeHooks {
    fn notify(&self, d: &Digest) {
        self.digests.lock().push(d.clone());
    }
}

pub struct FakeClock {
    pub now: Mutex<NaiveDateTime>,
}

impl FakeClock {
    pub fn at(d: u32, h: u32, m: u32) -> Arc<Self> {
        Arc::new(Self {
            now: Mutex::new(local(d, h, m)),
        })
    }
    pub fn set(&self, t: NaiveDateTime) {
        *self.now.lock() = t;
    }
    pub fn advance(&self, d: chrono::Duration) {
        let mut n = self.now.lock();
        *n += d;
    }
}

impl Clock for FakeClock {
    fn now_ms(&self) -> i64 {
        self.now.lock().and_utc().timestamp_millis()
    }
    fn now_local(&self) -> NaiveDateTime {
        *self.now.lock()
    }
    fn local_to_ms(&self, t: NaiveDateTime) -> i64 {
        t.and_utc().timestamp_millis()
    }
}

pub fn local(d: u32, h: u32, m: u32) -> NaiveDateTime {
    NaiveDate::from_ymd_opt(2026, 12, d)
        .unwrap()
        .and_hms_opt(h, m, 0)
        .unwrap()
}

fn project(id: &str) -> ProjectInfo {
    ProjectInfo {
        id: id.into(),
        name: id.into(),
        root: PathBuf::from(format!("/fake/{id}")),
        repo: Some(format!("owner/{id}")),
        default_branch: Some("main".into()),
        kind: ProjectKind::Other,
    }
}

fn issue(p: &str, n: u64) -> FoundIssue {
    FoundIssue {
        project_id: p.into(),
        project_name: p.into(),
        number: n,
        title: format!("Issue {n} in {p}"),
        url: format!("https://github.com/owner/{p}/issues/{n}"),
    }
}

pub struct Harness {
    pub _dir: tempfile::TempDir,
    pub db: Arc<FondationStore>,
    pub rt: Arc<AutomationsRuntime>,
    pub issues: Arc<FakeIssues>,
    pub agent: Arc<FakeAgent>,
    pub github: Arc<FakeGithub>,
    pub hooks: Arc<FakeHooks>,
    pub clock: Arc<FakeClock>,
}

pub fn harness(
    scripts: Vec<(u64, Vec<Try>)>,
    cost: Option<f64>,
    step: Option<chrono::Duration>,
) -> Harness {
    let dir = tempfile::tempdir().unwrap();
    let store = Arc::new(FondationStore::open(&dir.path().join("db")).unwrap());
    let clock = FakeClock::at(17, 1, 0);
    let issues = Arc::new(FakeIssues {
        projects: vec![project("alpha"), project("beta")],
        labeled: Mutex::new(HashMap::new()),
    });
    let agent = Arc::new(FakeAgent {
        scripts: Mutex::new(scripts.into_iter().collect()),
        threads: Mutex::new(HashMap::new()),
        polls: Mutex::new(HashMap::new()),
        starts: Mutex::new(vec![]),
        follow_ups: Mutex::new(vec![]),
        cancels: Mutex::new(vec![]),
        worktree: dir.path().join("wt"),
        cost,
        clock: step.map(|s| (Arc::clone(&clock), s)),
        store: AutomationStore::new(Arc::clone(&store)),
        owners: Mutex::new(vec![]),
        answered: Default::default(),
    });
    let github = Arc::new(FakeGithub::default());
    let hooks = Arc::new(FakeHooks::default());
    let deps = Deps {
        issues: issues.clone(),
        agent: agent.clone(),
        workspace: Arc::new(FakeWorkspace),
        github: github.clone(),
        evidence: Arc::new(FakeEvidence),
        hooks: hooks.clone(),
        clock: clock.clone(),
        data_root: dir.path().join("automations"),
        poll_interval: Duration::from_millis(1),
        watch_interval: Duration::from_secs(600),
    };
    let rt = AutomationsRuntime::new(AutomationStore::new(Arc::clone(&store)), deps);
    Harness {
        _dir: dir,
        db: store,
        rt,
        issues,
        agent,
        github,
        hooks,
        clock,
    }
}

impl Harness {
    fn label(&self, p: &str, numbers: &[u64]) {
        self.issues
            .labeled
            .lock()
            .insert(p.into(), numbers.iter().map(|n| issue(p, *n)).collect());
    }
    fn nightly(&self) -> Automation {
        self.rt
            .create(
                AutomationTemplate::NightlyIssueFixer,
                None,
                None,
                None,
                None,
            )
            .unwrap()
    }
    fn queue_keys(&self, id: &str) -> Vec<String> {
        self.rt
            .store
            .queue(id, true)
            .unwrap()
            .iter()
            .map(|q| q.key())
            .collect()
    }
}

const NEVER: &dyn Fn(&Trigger, Option<i64>) -> bool = &|_, _| false;

// ── Tests ──

#[tokio::test]
async fn queue_collects_labeled_issues_across_two_projects_and_honours_the_scope() {
    let h = harness(vec![], None, None);
    h.label("alpha", &[12, 7]);
    h.label("beta", &[3]);
    let a = h.nightly();
    let (added, _) = h.rt.collect(&a.id).await.unwrap();
    assert_eq!(added, 3);
    assert_eq!(h.queue_keys(&a.id), ["alpha:12", "alpha:7", "beta:3"]);

    // Scope narrowed to beta: alpha's queued issues leave.
    let mut a2 = a.clone();
    a2.scope = Scope::Projects {
        project_ids: vec!["beta".into()],
    };
    h.rt.store.update(&a2).unwrap();
    h.rt.collect(&a.id).await.unwrap();
    assert_eq!(h.queue_keys(&a.id), ["beta:3"]);

    // The label comes off beta#3: it leaves the queue on the next pass.
    h.label("beta", &[]);
    let (_, dropped) = h.rt.collect(&a.id).await.unwrap();
    assert_eq!(dropped, 1);
    assert!(h.queue_keys(&a.id).is_empty());
}

#[tokio::test]
async fn issues_tab_refresh_feeds_the_queue_without_dropping() {
    let h = harness(vec![], None, None);
    let a = h.nightly();
    let listed = |n: u64, labels: &[&str]| ListedIssue {
        project_id: "alpha".into(),
        project_name: "alpha".into(),
        number: n,
        title: "t".into(),
        url: "u".into(),
        labels: labels.iter().map(|s| s.to_string()).collect(),
        open: true,
    };
    let added =
        h.rt.ingest_listed(&[listed(1, &["bug", "fondation:auto"]), listed(2, &["bug"])])
            .unwrap();
    assert_eq!(added, 1);
    assert_eq!(h.queue_keys(&a.id), ["alpha:1"]);
}

#[tokio::test]
async fn a_fix_opens_a_draft_pr_comments_the_issue_and_writes_the_report() {
    let h = harness(
        vec![(12, vec![Try::Says(super::tests::FIXED)])],
        Some(1.25),
        None,
    );
    h.label("alpha", &[12]);
    let a = h.nightly();
    let run = h.rt.run_to_end(&a.id, RunOptions::default()).await.unwrap();
    assert_eq!(run.stop_reason, Some(StopReason::QueueEmpty));
    assert!((run.spent_usd - 1.25).abs() < 1e-9);

    let prs = h.github.prs.lock().clone();
    assert_eq!(prs.len(), 1, "one pull request");
    let pr = &prs[0];
    assert!(pr.draft, "always a draft");
    assert_eq!(pr.head_branch, "auto/12-issue-12-in-alpha");
    assert_eq!(pr.base.as_deref(), Some("main"));
    assert_eq!(pr.title, "Keep the last usage value while reconnecting");
    assert!(pr.body.contains("Fixes #12"));
    assert!(pr.body.contains("```mermaid"));
    let comments = h.github.comments.lock().clone();
    assert_eq!(comments.len(), 1);
    assert_eq!((comments[0].0.as_str(), comments[0].1), ("alpha", 12));
    assert!(
        comments[0]
            .2
            .contains("https://github.com/owner/alpha/pull/231")
    );

    let items = h.rt.store.run_items(&run.id).unwrap();
    assert_eq!(items.len(), 1);
    let item = &items[0];
    assert_eq!(item.status, ItemStatus::Fixed);
    assert_eq!(item.tries, 1);
    assert_eq!(item.cost_source, CostSource::Provider);
    assert_eq!(
        item.pr_url.as_deref(),
        Some("https://github.com/owner/alpha/pull/231")
    );
    let pdf = PathBuf::from(item.report_path.as_deref().unwrap());
    assert!(pdf.ends_with("alpha-12.pdf"), "{}", pdf.display());
    assert!(pdf.starts_with(h.rt.run_dir(&a.id, &run.id)));
    let html = std::fs::read_to_string(pdf.with_extension("html")).unwrap();
    for section in [
        "1. Cause",
        "2. What changed",
        "<svg",
        "3. Before / after",
        "4. Verification",
        "draft PR <b>#231</b>",
    ] {
        assert!(html.contains(section), "report misses {section}");
    }
    // Done: the issue does not come back on the next pass, and the digest went out.
    h.rt.collect(&a.id).await.unwrap();
    assert!(h.queue_keys(&a.id).is_empty());
    let d = h.hooks.digests.lock();
    assert_eq!((d.len(), d[0].fixed), (1, 1));
    assert_eq!(h.rt.store.needs_review(&a.id).unwrap().len(), 1);
}

#[tokio::test]
async fn two_tries_then_failed_without_any_github_write() {
    let h = harness(
        vec![
            (1, vec![Try::Says(super::tests::FAILED_TESTS), Try::Fails]),
            (2, vec![Try::Says(super::tests::BLOCKED)]),
        ],
        None,
        None,
    );
    h.label("alpha", &[1, 2]);
    let a = h.nightly();
    let run = h.rt.run_to_end(&a.id, RunOptions::default()).await.unwrap();
    let items = h.rt.store.run_items(&run.id).unwrap();
    let one = items.iter().find(|i| i.number == 1).unwrap();
    assert_eq!(one.status, ItemStatus::Failed);
    assert_eq!(one.tries, 2, "max tries = 2");
    assert!(one.log.contains("2 of 10 tests still fail"));
    // The second try is a follow-up in the same thread, told why.
    let fu = h.agent.follow_ups.lock();
    assert_eq!(fu.len(), 1);
    assert!(fu[0].contains("2 of 10 tests still fail"));
    // Blocked: no second try.
    let two = items.iter().find(|i| i.number == 2).unwrap();
    assert_eq!(two.status, ItemStatus::Blocked);
    assert_eq!(two.tries, 1);
    assert!(h.github.prs.lock().is_empty());
    assert!(h.github.comments.lock().is_empty());
    // Both have a report (HTML kept next to the fake PDF) and need review.
    assert!(one.report_path.is_some() && two.report_path.is_some());
    assert_eq!(h.rt.store.needs_review(&a.id).unwrap().len(), 2);
    // Estimated cost: no provider usage.
    assert_eq!(one.cost_source, CostSource::Estimate);
    assert!(one.cost_usd > 0.0);
}

#[tokio::test]
async fn budget_stops_starting_new_issues() {
    let h = harness(
        vec![
            (1, vec![Try::Says(super::tests::FIXED)]),
            (2, vec![Try::Says(super::tests::FIXED)]),
            (3, vec![Try::Says(super::tests::FIXED)]),
        ],
        Some(6.0),
        None,
    );
    h.label("alpha", &[1, 2, 3]);
    let a = h.nightly();
    let run = h.rt.run_to_end(&a.id, RunOptions::default()).await.unwrap();
    assert_eq!(run.stop_reason, Some(StopReason::Budget));
    assert_eq!(h.rt.store.run_items(&run.id).unwrap().len(), 2);
    assert_eq!(h.queue_keys(&a.id), ["alpha:3"]);
    // A second night in the same window starts with tonight's spend: nothing more.
    let run2 = h.rt.run_to_end(&a.id, RunOptions::default()).await.unwrap();
    assert_eq!(run2.stop_reason, Some(StopReason::Budget));
    assert!(h.rt.store.run_items(&run2.id).unwrap().is_empty());
}

/// The chat of an item is known before its first turn, for a second try in the same chat, and for
/// an issue that is queued again.
#[tokio::test]
async fn every_turn_finds_its_automation_when_it_starts() {
    let fixed = Try::Says(super::tests::FIXED);
    let h = harness(vec![(1, vec![Try::Fails, fixed])], Some(0.1), None);
    h.label("alpha", &[1]);
    let a = h.nightly();
    let first = h.rt.run_to_end(&a.id, RunOptions::default()).await.unwrap();
    assert!(h.rt.store.requeue(&a.id, "alpha", 1).unwrap());
    let second = h.rt.run_to_end(&a.id, RunOptions::default()).await.unwrap();
    let owner = Some(a.id.clone());
    assert_eq!(h.agent.follow_ups.lock().len(), 2);
    assert_eq!(*h.agent.owners.lock(), vec![owner; 4]);
    let chat = |run: &Run| h.rt.store.run_items(&run.id).unwrap()[0].thread_id.clone();
    let started: Vec<_> = h
        .agent
        .starts
        .lock()
        .iter()
        .map(|r| Some(r.thread_id.clone()))
        .collect();
    assert_eq!(started, [chat(&first), chat(&second)]);
    assert_ne!(started[0], started[1]);
}

/// A chat that cannot be tied to its automation gets no turn, and the item says why.
#[tokio::test]
async fn no_turn_starts_in_a_chat_that_could_not_be_saved() {
    use crate::store_tables::AutomationTables;
    let fixed = Try::Says(super::tests::FIXED);
    let h = harness(vec![(1, vec![fixed])], None, None);
    h.label("alpha", &[1]);
    let a = h.nightly();
    h.db.with_automation_tables(|tx| {
        tx.execute_batch(
            "CREATE TRIGGER no_chat BEFORE UPDATE ON automation_run_items \
             WHEN NEW.thread_id IS NOT NULL BEGIN SELECT RAISE(ABORT, 'the disk is full'); END",
        )
    })
    .unwrap();
    let run = h.rt.run_to_end(&a.id, RunOptions::default()).await.unwrap();
    assert!(h.agent.starts.lock().is_empty(), "no agent");
    let items = h.rt.store.run_items(&run.id).unwrap();
    assert_eq!(items.len(), 1);
    assert_eq!(items[0].status, ItemStatus::Failed);
    assert_eq!(items[0].thread_id, None);
    let why = "could not start the agent: its chat could not be saved";
    assert!(items[0].log.contains(why), "{}", items[0].log);
    assert!(h.queue_keys(&a.id).is_empty(), "not tried in a loop");
}

#[tokio::test]
async fn window_end_finishes_the_current_issue_and_starts_no_new_one() {
    // Every poll moves the clock 50 minutes: the first issue ends after 06:00.
    let h = harness(
        vec![
            (1, vec![Try::Says(super::tests::FIXED)]),
            (2, vec![Try::Says(super::tests::FIXED)]),
        ],
        Some(0.1),
        Some(chrono::Duration::minutes(50)),
    );
    h.label("alpha", &[1, 2]);
    let a = h.nightly();
    let mut a2 = a.clone();
    a2.settings.issue_timeout_minutes = 600;
    h.rt.store.update(&a2).unwrap();
    h.clock.set(local(17, 5, 0));
    let run = h.rt.run_to_end(&a.id, RunOptions::default()).await.unwrap();
    assert_eq!(run.stop_reason, Some(StopReason::WindowEnd));
    let items = h.rt.store.run_items(&run.id).unwrap();
    assert_eq!(items.len(), 1);
    assert_eq!(
        items[0].status,
        ItemStatus::Fixed,
        "the current issue finished"
    );
    assert_eq!(h.queue_keys(&a.id), ["alpha:2"]);
}

#[tokio::test]
async fn tick_starts_a_night_inside_the_window_once() {
    let h = harness(
        vec![(1, vec![Try::Says(super::tests::FIXED)])],
        Some(0.1),
        None,
    );
    h.label("alpha", &[1]);
    let a = h.nightly();
    h.rt.collect(&a.id).await.unwrap();
    // 23:00: outside the window.
    h.clock.set(local(16, 23, 0));
    assert!(!h.rt.should_start(&a, NEVER));
    // 01:20 and nothing ran since 01:00 (Mac asleep at 01:00): catch-up.
    h.clock.set(local(17, 1, 20));
    assert!(h.rt.should_start(&a, NEVER));
    let run = h.rt.run_to_end(&a.id, RunOptions::default()).await.unwrap();
    assert_eq!(run.stop_reason, Some(StopReason::QueueEmpty));
    // Queue empty: nothing to start.
    assert!(!h.rt.should_start(&a, NEVER));
    // A new labeled issue later that night: the night picks up again.
    h.label("alpha", &[1, 5]);
    h.rt.collect(&a.id).await.unwrap();
    assert!(h.rt.should_start(&a, NEVER));
    // Disabled or globally stopped: never.
    h.rt.stop_all().unwrap();
    assert!(!h.rt.should_start(&a, NEVER));
    h.rt.resume_all().unwrap();
    // The scheduler's fixed-time rule is honoured inside the window.
    let always: &dyn Fn(&Trigger, Option<i64>) -> bool = &|t, _| t.time_of_day == "01:00";
    assert!(h.rt.should_start(&a, always));
}

#[tokio::test]
async fn restart_marks_the_night_interrupted_and_requeues_the_issue_first() {
    restart_during(ItemStatus::Running).await;
}

#[tokio::test]
async fn an_item_that_waited_when_the_daemon_stopped_is_tried_again() {
    restart_during(ItemStatus::Waiting).await;
}

async fn restart_during(status: ItemStatus) {
    let h = harness(vec![], None, None);
    h.label("alpha", &[1, 2]);
    let a = h.nightly();
    h.rt.collect(&a.id).await.unwrap();
    // A previous daemon was working on alpha#2 (one try spent) when it died.
    let run = Run {
        id: "arun_old".into(),
        automation_id: a.id.clone(),
        started_at: h.rt.now_ms() - 60_000,
        ended_at: None,
        status: RunStatus::Running,
        stop_reason: None,
        manual: false,
        spent_usd: 0.5,
        digest_seen: false,
    };
    h.rt.store.insert_run(&run).unwrap();
    h.rt.store.add_attempts(&a.id, "alpha", 2, 1).unwrap();
    h.rt.store
        .insert_item(&RunItem {
            id: "aitem_old".into(),
            run_id: run.id.clone(),
            automation_id: a.id.clone(),
            project_id: "alpha".into(),
            project_name: "alpha".into(),
            number: 2,
            title: "t".into(),
            url: "u".into(),
            status,
            tries: 1,
            started_at: Some(run.started_at),
            ended_at: None,
            duration_ms: None,
            cost_usd: 0.0,
            cost_source: CostSource::Estimate,
            branch: None,
            pr_url: None,
            report_path: None,
            thread_id: Some("thr_x".into()),
            summary: None,
            log: String::new(),
            reviewed: false,
        })
        .unwrap();
    assert_eq!(h.rt.recover().unwrap(), 1);
    let r = h.rt.store.get_run("arun_old").unwrap().unwrap();
    assert_eq!(r.status, RunStatus::Interrupted);
    assert_eq!(r.stop_reason, Some(StopReason::Interrupted));
    let it = h.rt.store.get_item("aitem_old").unwrap().unwrap();
    assert_eq!(it.status, ItemStatus::Failed);
    assert!(it.log.contains("daemon restart"));
    assert_eq!(h.queue_keys(&a.id), ["alpha:2", "alpha:1"]);
    // Still inside the window: the next tick resumes.
    assert!(h.rt.should_start(&a, NEVER));
    // The resumed night has one try left for alpha#2.
    h.agent
        .scripts
        .lock()
        .insert(2, vec![Try::Fails, Try::Says(super::tests::FIXED)]);
    let run2 =
        h.rt.run_to_end(
            &a.id,
            RunOptions {
                limit: Some(1),
                ..RunOptions::default()
            },
        )
        .await
        .unwrap();
    let items = h.rt.store.run_items(&run2.id).unwrap();
    assert_eq!(items[0].number, 2);
    assert_eq!(items[0].tries, 1);
    assert_eq!(items[0].status, ItemStatus::Failed);
}

#[tokio::test]
async fn global_stop_cancels_the_running_turn_and_keeps_the_issue_queued() {
    let h = harness(vec![(1, vec![Try::Hangs])], None, None);
    h.label("alpha", &[1]);
    let a = h.nightly();
    let rt = Arc::clone(&h.rt);
    let id = a.id.clone();
    let task = tokio::spawn(async move { rt.run_to_end(&id, RunOptions::default()).await });
    // Wait for the turn to start, then stop everything.
    for _ in 0..200 {
        if !h.agent.starts.lock().is_empty() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
    h.rt.stop_all().unwrap();
    let run = task.await.unwrap().unwrap();
    assert_eq!(run.stop_reason, Some(StopReason::Stopped));
    let chat = h.agent.starts.lock()[0].thread_id.clone();
    assert_eq!(h.agent.cancels.lock().as_slice(), [chat]);
    assert_eq!(h.queue_keys(&a.id), ["alpha:1"]);
    assert!(h.github.prs.lock().is_empty());
    // A stopped daemon refuses a new night until resumed.
    assert!(h.rt.run_to_end(&a.id, RunOptions::default()).await.is_err());
}

/// An open card is no failed try: the item says that it waits, the next issue goes on, and the
/// same turn ends once the user answered.
#[tokio::test]
async fn an_item_waits_for_the_user_and_the_queue_goes_on() {
    let asks = Try::Asks(super::tests::FIXED);
    let fixed = Try::Says(super::tests::FIXED);
    let scripts = vec![(1, vec![asks]), (2, vec![fixed.clone()]), (3, vec![fixed])];
    let h = harness(scripts, Some(0.5), None);
    h.label("alpha", &[1, 2, 3]);
    let a = h.nightly();
    let (rt, id) = (Arc::clone(&h.rt), a.id.clone());
    let night = tokio::spawn(async move { rt.run_to_end(&id, RunOptions::default()).await });
    let status = || {
        let items = h.rt.store.items(&a.id, 10).unwrap();
        let mut all: Vec<_> = items.iter().map(|i| (i.number, i.status)).collect();
        all.sort_by_key(|(n, _)| *n);
        all
    };
    let expected = [
        (1, ItemStatus::Waiting),
        (2, ItemStatus::Fixed),
        (3, ItemStatus::Fixed),
    ];
    for _ in 0..400 {
        if status() == expected {
            break;
        }
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
    assert_eq!(status(), expected);
    assert!(!night.is_finished(), "the night waits for its item");
    let attempts = |n| {
        let q = h.rt.store.queue_item(&a.id, "alpha", n).unwrap();
        q.unwrap().attempts
    };
    assert_eq!(attempts(1), 0);
    h.agent
        .answered
        .store(true, std::sync::atomic::Ordering::SeqCst);
    let run = night.await.unwrap().unwrap();
    assert_eq!(run.stop_reason, Some(StopReason::QueueEmpty));
    assert!((run.spent_usd - 1.5).abs() < 1e-9);
    assert_eq!(status()[0], (1, ItemStatus::Fixed));
    assert_eq!(attempts(1), 1);
    assert!(h.agent.follow_ups.lock().is_empty(), "no second try");
    assert_eq!(h.agent.starts.lock().len(), 3, "each issue once");
}

/// Nobody answers: the item ends at the time limit of the issue, without a try used up.
#[tokio::test]
async fn an_item_that_nobody_answers_ends_with_the_reason() {
    let h = harness(
        vec![(1, vec![Try::Asks(super::tests::FIXED)])],
        None,
        Some(chrono::Duration::minutes(30)),
    );
    h.label("alpha", &[1]);
    let a = h.nightly();
    let options = RunOptions {
        ignore_window: true,
        ..RunOptions::default()
    };
    let run = h.rt.run_to_end(&a.id, options).await.unwrap();
    let it = &h.rt.store.run_items(&run.id).unwrap()[0];
    assert_eq!(it.status, ItemStatus::Blocked);
    let why = "needed your answer, and none came within 90 minutes";
    assert!(it.log.contains(why), "{}", it.log);
    assert_eq!(h.agent.cancels.lock().len(), 1, "the card closes");
    let q = h.rt.store.queue_item(&a.id, "alpha", 1).unwrap().unwrap();
    assert_eq!(q.attempts, 0);
}

/// Each waiting issue keeps its agent: a night does not pile them up.
#[tokio::test]
async fn only_some_items_wait_at_the_same_time() {
    let scripts = (1..=8).map(|n| (n, vec![Try::Asks(super::tests::FIXED)]));
    let h = harness(scripts.collect(), None, None);
    h.label("alpha", &[1, 2, 3, 4, 5, 6, 7, 8]);
    let a = h.nightly();
    let (rt, id) = (Arc::clone(&h.rt), a.id.clone());
    let night = tokio::spawn(async move { rt.run_to_end(&id, RunOptions::default()).await });
    tokio::time::sleep(Duration::from_millis(400)).await;
    assert_eq!(h.agent.starts.lock().len(), crate::places::MAX_WAITING + 1);
    h.rt.stop(&a.id);
    let run = night.await.unwrap().unwrap();
    assert_eq!(run.stop_reason, Some(StopReason::Stopped));
    assert!(
        h.rt.store
            .run_items(&run.id)
            .unwrap()
            .iter()
            .all(|i| !i.status.is_open())
    );
}

#[tokio::test]
async fn a_try_that_runs_too_long_is_stopped_and_counted() {
    let h = harness(
        vec![(1, vec![Try::Hangs, Try::Hangs])],
        None,
        Some(chrono::Duration::minutes(30)),
    );
    h.label("alpha", &[1]);
    let a = h.nightly();
    let run =
        h.rt.run_to_end(
            &a.id,
            RunOptions {
                ignore_window: true,
                ..RunOptions::default()
            },
        )
        .await
        .unwrap();
    let it = &h.rt.store.run_items(&run.id).unwrap()[0];
    assert_eq!(it.status, ItemStatus::Failed);
    assert_eq!(it.tries, 2);
    assert!(it.log.contains("ran past 90 minutes"));
    assert_eq!(h.agent.cancels.lock().len(), 2);
}

// ── API ──

fn api(h: &Harness, can_write: fn() -> bool) -> axum::Router {
    automations_router(ApiState {
        rt: Arc::clone(&h.rt),
        can_write,
    })
}

async fn call(
    app: &axum::Router,
    method: &str,
    uri: &str,
    body: Option<serde_json::Value>,
) -> (StatusCode, serde_json::Value) {
    let mut req = Request::builder().method(method).uri(uri);
    if body.is_some() {
        req = req.header("content-type", "application/json");
    }
    let req = req
        .body(match body {
            Some(b) => Body::from(b.to_string()),
            None => Body::empty(),
        })
        .unwrap();
    let resp = app.clone().oneshot(req).await.unwrap();
    let status = resp.status();
    let bytes = axum::body::to_bytes(resp.into_body(), 10 << 20)
        .await
        .unwrap();
    let v = serde_json::from_slice(&bytes)
        .unwrap_or_else(|_| serde_json::Value::String(String::from_utf8_lossy(&bytes).into()));
    (status, v)
}

#[tokio::test]
async fn api_creates_from_template_lists_and_guards_writes() {
    let h = harness(
        vec![(4, vec![Try::Says(super::tests::FIXED)])],
        Some(0.3),
        None,
    );
    h.label("beta", &[4]);
    let app = api(&h, || true);

    let (s, v) = call(&app, "GET", "/api/automations/templates", None).await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(v.as_array().unwrap().len(), 6);

    let (s, v) = call(
        &app,
        "POST",
        "/api/automations",
        Some(serde_json::json!({"template": "ci_failure_triage"})),
    )
    .await;
    assert_eq!(s, StatusCode::BAD_REQUEST, "{v}");
    assert!(v.as_str().unwrap().contains("coming soon"));

    let (s, v) = call(
        &app,
        "POST",
        "/api/automations",
        Some(
            serde_json::json!({"template": "nightly_issue_fixer", "settings": {"budget_usd": 4.0}}),
        ),
    )
    .await;
    assert_eq!(s, StatusCode::CREATED, "{v}");
    let id = v["id"].as_str().unwrap().to_string();
    assert_eq!(v["settings"]["budget_usd"], 4.0);
    assert_eq!(v["settings"]["label"], "fondation:auto");
    assert_eq!(v["glyph"], "🌙");

    let (s, v) = call(
        &app,
        "POST",
        &format!("/api/automations/{id}/queue/refresh"),
        None,
    )
    .await;
    assert_eq!(s, StatusCode::OK, "{v}");
    assert_eq!(v["queue"][0]["number"], 4);

    let (s, v) = call(
        &app,
        "PATCH",
        &format!("/api/automations/{id}"),
        Some(serde_json::json!({"trigger": {"timeOfDay": "02:00"}, "settings": {"max_tries": 3}})),
    )
    .await;
    assert_eq!(s, StatusCode::OK, "{v}");
    assert_eq!(v["trigger"]["timeOfDay"], "02:00");
    assert_eq!(v["trigger"]["endTime"], "06:00");
    assert_eq!(v["settings"]["max_tries"], 3);
    assert_eq!(v["settings"]["label"], "fondation:auto");
    let (s, _) = call(
        &app,
        "PATCH",
        &format!("/api/automations/{id}"),
        Some(serde_json::json!({"trigger": {"timeOfDay": "25:00"}})),
    )
    .await;
    assert_eq!(s, StatusCode::BAD_REQUEST);

    let (s, v) = call(&app, "GET", "/api/automations", None).await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(v["automations"][0]["queued"], 1);
    assert_eq!(v["stopped"], false);

    // Run now, wait for the night, then read the report and the detail.
    let (s, v) = call(
        &app,
        "POST",
        &format!("/api/automations/{id}/run-now"),
        Some(serde_json::json!({})),
    )
    .await;
    assert_eq!(s, StatusCode::ACCEPTED, "{v}");
    for _ in 0..400 {
        if !h.rt.is_active(&id) {
            break;
        }
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
    let (s, v) = call(&app, "GET", &format!("/api/automations/{id}"), None).await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(v["review"].as_array().unwrap().len(), 1, "{v}");
    assert_eq!(v["stats"]["fixed_this_week"], 1);
    assert_eq!(v["projects"].as_array().unwrap().len(), 2);
    assert_eq!(v["automation"]["unseen_digest"]["fixed"], 1);
    let item = v["review"][0]["id"].as_str().unwrap().to_string();
    let run = v["last_run"]["id"].as_str().unwrap().to_string();

    let req = Request::builder()
        .uri(format!("/api/automations/{id}/items/{item}/report.pdf"))
        .body(Body::empty())
        .unwrap();
    let resp = app.clone().oneshot(req).await.unwrap();
    assert_eq!(resp.status(), StatusCode::OK);
    assert_eq!(resp.headers()["content-type"], "application/pdf");

    let (s, _) = call(
        &app,
        "POST",
        &format!("/api/automations/{id}/runs/{run}/seen"),
        None,
    )
    .await;
    assert_eq!(s, StatusCode::NO_CONTENT);
    let (s, _) = call(
        &app,
        "POST",
        &format!("/api/automations/{id}/review/{item}/retry"),
        None,
    )
    .await;
    assert_eq!(s, StatusCode::OK);
    let (_, v) = call(&app, "GET", &format!("/api/automations/{id}"), None).await;
    assert!(v["automation"]["unseen_digest"].is_null());
    assert_eq!(v["review"].as_array().unwrap().len(), 0);
    assert_eq!(
        v["queue"][0]["number"], 4,
        "Retry puts it back in the queue"
    );

    // A read-only connection cannot change anything.
    let ro = api(&h, || false);
    let (s, v) = call(&ro, "POST", &format!("/api/automations/{id}/run-now"), None).await;
    assert_eq!(s, StatusCode::FORBIDDEN);
    assert_eq!(v, crate::api::SCOPE_REFUSAL);
    let (s, _) = call(&ro, "GET", "/api/automations", None).await;
    assert_eq!(s, StatusCode::OK);

    let (s, _) = call(&app, "DELETE", &format!("/api/automations/{id}"), None).await;
    assert_eq!(s, StatusCode::NO_CONTENT);
    let (s, _) = call(&app, "GET", &format!("/api/automations/{id}"), None).await;
    assert_eq!(s, StatusCode::NOT_FOUND);
}

// ── Sample report (docs/automations/proofs) ──

/// Renders with the real Swift helper (`fondation-report-pdf`), like the daemon's LocalEvidence.
struct HelperEvidence(PathBuf);

impl Evidence for HelperEvidence {
    fn capture_url(&self, _url: &str, _out: &Path) -> Result<(), String> {
        Err("no preview in the sample".into())
    }
    fn render_pdf(&self, html: &Path, pdf: &Path) -> Result<String, String> {
        let out = std::process::Command::new(&self.0)
            .arg(html)
            .arg(pdf)
            .output()
            .map_err(|e| e.to_string())?;
        if !out.status.success() {
            return Err(String::from_utf8_lossy(&out.stderr).into_owned());
        }
        Ok("swift helper".into())
    }
}

/// The scripted agent, plus the screenshots a real agent would save in the evidence folder.
struct ShootingAgent {
    inner: Arc<FakeAgent>,
    shots: PathBuf,
}

impl AgentRunner for ShootingAgent {
    fn start(&self, req: &FixRequest) -> Result<AgentHandle, String> {
        // The prompt names the evidence folder: "... `<dir>` (outside the repository)".
        let dir = req
            .prompt
            .split("` (outside the repository)")
            .next()
            .and_then(|s| s.rsplit('`').next())
            .ok_or("no evidence folder in the prompt")?;
        for e in std::fs::read_dir(&self.shots).map_err(|e| e.to_string())? {
            let p = e.map_err(|e| e.to_string())?.path();
            if p.extension().is_some_and(|x| x == "png") {
                std::fs::copy(&p, Path::new(dir).join(p.file_name().unwrap()))
                    .map_err(|e| e.to_string())?;
            }
        }
        self.inner.start(req)
    }
    fn follow_up(&self, h: &AgentHandle, prompt: &str) -> Result<AgentHandle, String> {
        self.inner.follow_up(h, prompt)
    }
    fn poll(&self, h: &AgentHandle) -> AgentPoll {
        self.inner.poll(h)
    }
    fn cancel(&self, h: &AgentHandle) {
        self.inner.cancel(h)
    }
    fn worktree(&self, h: &AgentHandle) -> Option<PathBuf> {
        self.inner.worktree(h)
    }
    fn usage(&self, h: &AgentHandle) -> TurnUsage {
        self.inner.usage(h)
    }
}

/// Writes a real sample report from a fake night: real runner, report and PDF helper; fake
/// issues, agent, git and GitHub. Run by hand:
/// `FONDATION_REPORT_PDF_HELPER=<helper> AUTOMATIONS_SAMPLE_SHOTS=<dir of before-/after-*.png>
///  AUTOMATIONS_SAMPLE_OUT=<dir> cargo test -p fondation-automations sample_report -- --ignored`
#[tokio::test]
#[ignore = "needs the Swift PDF helper; writes docs/automations/proofs"]
async fn sample_report_for_the_docs() {
    let env = |k: &str| std::env::var(k).unwrap_or_else(|_| panic!("set {k}"));
    let (helper, shots, out) = (
        PathBuf::from(env("FONDATION_REPORT_PDF_HELPER")),
        PathBuf::from(env("AUTOMATIONS_SAMPLE_SHOTS")),
        PathBuf::from(env("AUTOMATIONS_SAMPLE_OUT")),
    );
    let dir = tempfile::tempdir().unwrap();
    let store = Arc::new(FondationStore::open(&dir.path().join("db")).unwrap());
    let clock = FakeClock::at(17, 1, 0);
    let project = ProjectInfo {
        id: "fondation".into(),
        name: "fondation-ultra".into(),
        root: PathBuf::from("/fake/fondation"),
        repo: Some("owner/fondation".into()),
        default_branch: Some("main".into()),
        kind: ProjectKind::Apple,
    };
    let issues = Arc::new(FakeIssues {
        projects: vec![project],
        labeled: Mutex::new(HashMap::from([(
            "fondation".to_string(),
            vec![FoundIssue {
                project_id: "fondation".into(),
                project_name: "fondation-ultra".into(),
                number: 212,
                title: "Usage ring shows 0% after reconnect".into(),
                url: "https://github.com/owner/fondation/issues/212".into(),
            }],
        )])),
    });
    let agent = Arc::new(FakeAgent {
        scripts: Mutex::new(HashMap::from([(212, vec![Try::Says(FIXED)])])),
        threads: Mutex::new(HashMap::new()),
        polls: Mutex::new(HashMap::new()),
        starts: Mutex::new(vec![]),
        follow_ups: Mutex::new(vec![]),
        cancels: Mutex::new(vec![]),
        worktree: dir.path().join("wt"),
        cost: Some(1.42),
        clock: Some((Arc::clone(&clock), chrono::Duration::minutes(6))),
        store: AutomationStore::new(Arc::clone(&store)),
        owners: Mutex::new(vec![]),
        answered: Default::default(),
    });
    let github = Arc::new(FakeGithub::default());
    let deps = Deps {
        issues,
        agent: Arc::new(ShootingAgent {
            inner: agent,
            shots,
        }),
        workspace: Arc::new(FakeWorkspace),
        github: github.clone(),
        evidence: Arc::new(HelperEvidence(helper)),
        hooks: Arc::new(FakeHooks::default()),
        clock,
        data_root: dir.path().join("automations"),
        poll_interval: Duration::from_millis(1),
        watch_interval: Duration::from_secs(600),
    };
    let rt = AutomationsRuntime::new(AutomationStore::new(store), deps);
    let a = rt
        .create(
            AutomationTemplate::NightlyIssueFixer,
            None,
            None,
            None,
            None,
        )
        .unwrap();
    let run = rt.run_to_end(&a.id, RunOptions::default()).await.unwrap();
    let items = rt.store.run_items(&run.id).unwrap();
    assert_eq!(items[0].status, ItemStatus::Fixed, "{}", items[0].log);
    let pdf = PathBuf::from(items[0].report_path.clone().unwrap());
    assert_eq!(pdf.extension().unwrap(), "pdf", "rendered by the helper");
    std::fs::create_dir_all(&out).unwrap();
    std::fs::copy(&pdf, out.join("sample-report.pdf")).unwrap();
    std::fs::copy(pdf.with_extension("html"), out.join("sample-report.html")).unwrap();
    let pr = github.prs.lock()[0].clone();
    std::fs::write(out.join("sample-pr-body.md"), &pr.body).unwrap();
    std::fs::write(
        out.join("sample-issue-comment.md"),
        &github.comments.lock()[0].2,
    )
    .unwrap();
}
