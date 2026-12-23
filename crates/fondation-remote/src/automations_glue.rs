//! Automations runtime on the daemon (docs/automations/SPEC.md section 2): the
//! `fondation-automations` seams implemented with what Fondation already has.
//!
//! - issues: the projects of the orchestrator state and `GitService::list_issues`, the same
//!   `gh issue list` as the Issues tab (`activity.rs`), filtered by label; the Issues tab refresh
//!   also feeds the queues (`on_issues_listed`);
//! - agent: a thread `CreateThread { use_worktree: true, link_origin: "automation" }` in the
//!   issue's project, then `SendTurn`, like the Workflows `agent` step; the worktree comes from
//!   the usual `EnsureWorktree` effect;
//! - workspace: git (commit, merge-base diff, stat);
//! - GitHub: `git push` of `auto/<n>-<slug>` and `gh pr create --draft`, `gh issue comment`. There
//!   is no merge. `FONDATION_AUTOMATIONS_DRY_GITHUB=1` logs the writes instead of sending them;
//! - PDF: `fondation-report-pdf` (apple/Tools/FondationReportPDF), else headless Chrome, else the
//!   same Swift source run by `xcrun swift`;
//! - timer: the scheduler loop of `schedule_options::spawn_time_scheduler` calls
//!   `on_scheduler_tick`, which uses its `fixed_time_due` rule for the start of a night.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::{Arc, OnceLock, Weak};
use std::time::{Duration, Instant};

use axum::Router;
use fondation_automations::{
    AgentHandle, AgentPoll, AgentRunner, ApiState, AutomationStore, AutomationsRuntime, Deps,
    DiffInfo, Digest, Evidence, FixRequest, FoundIssue, GithubWriter, Hooks, IssueSource,
    ListedIssue, PrRequest, ProjectInfo, ProjectKind, SystemClock, TurnUsage, Workspace,
    automations_routes,
};
use fondation_platform::drive_path;
use fondation_protocol::AuthScope;
use fondation_usage::UsageLedger;
use parking_lot::Mutex;

use crate::FondationRuntime;

fn runtimes() -> &'static Mutex<HashMap<PathBuf, Arc<AutomationsRuntime>>> {
    static R: OnceLock<Mutex<HashMap<PathBuf, Arc<AutomationsRuntime>>>> = OnceLock::new();
    R.get_or_init(|| Mutex::new(HashMap::new()))
}

/// The automations runtime of this daemon (one per data folder), once `install` ran.
pub fn runtime(rt: &FondationRuntime) -> Option<Arc<AutomationsRuntime>> {
    runtimes().lock().get(rt.store.data_dir()).cloned()
}

/// Whether the user (or managed policy) left the Automations extension on.
fn enabled(rt: &FondationRuntime) -> bool {
    rt.extensions
        .is_enabled(fondation_automations::extension::ID)
}

/// Builds the runtime on first call (restart recovery included) and returns the routes,
/// relative to their mount point (`/api/automations`).
pub fn install(rt: &Arc<FondationRuntime>) -> Router {
    let key = rt.store.data_dir().to_path_buf();
    let existing = runtimes().lock().get(&key).cloned();
    let art = match existing {
        Some(a) => a,
        None => {
            let weak = Arc::downgrade(rt);
            let deps = Deps {
                issues: Arc::new(RuntimeIssues { rt: weak.clone() }),
                agent: Arc::new(RuntimeAgent { rt: weak }),
                workspace: Arc::new(GitWorkspace),
                github: github_writer(),
                evidence: Arc::new(LocalEvidence),
                hooks: Arc::new(DaemonHooks),
                clock: Arc::new(SystemClock),
                data_root: key.join("automations"),
                poll_interval: Duration::from_secs(5),
                watch_interval: Duration::from_secs(600),
            };
            let art = AutomationsRuntime::new(AutomationStore::new(Arc::clone(&rt.store)), deps);
            match art.recover() {
                Ok(0) => {}
                Ok(n) => tracing::info!(nights = n, "automations_interrupted_by_restart"),
                Err(e) => tracing::warn!(error = %e, "automations_recover_failed"),
            }
            runtimes().lock().insert(key, Arc::clone(&art));
            art
        }
    };
    automations_routes(ApiState {
        rt: art,
        can_write: || crate::connection_scopes::has(AuthScope::OrchestrationOperate),
    })
}

/// Called every scheduler tick (20 s): watcher pass when due, night start when due.
pub fn on_scheduler_tick(rt: &Arc<FondationRuntime>) {
    if !enabled(rt) {
        return;
    }
    let Some(art) = runtime(rt) else { return };
    art.tick(&|trigger, last_start| {
        let opts = crate::schedule_options::ScheduleOptions {
            mode: "fixed_time".into(),
            time_of_day: trigger.time_of_day.clone(),
            weekdays: trigger.weekdays.clone(),
            ..Default::default()
        };
        crate::schedule_options::fixed_time_due(&opts, chrono::Local::now(), last_start)
    });
}

/// The Issues tab just read these issues: labeled ones join the queues.
pub fn on_issues_listed(rt: &FondationRuntime, items: &[crate::activity::AggregatedIssue]) {
    if !enabled(rt) {
        return;
    }
    let Some(art) = runtime(rt) else { return };
    let list: Vec<ListedIssue> = items
        .iter()
        .map(|i| ListedIssue {
            project_id: i.project.project_id.clone(),
            project_name: i.project.project_name.clone(),
            number: i.issue.number,
            title: i.issue.title.clone(),
            url: i.issue.url.clone(),
            labels: i.issue.labels.clone(),
            open: i.issue.state.eq_ignore_ascii_case("open"),
        })
        .collect();
    if let Err(e) = art.ingest_listed(&list) {
        tracing::warn!(error = %e, "automations_ingest_failed");
    }
}

// ── Issues ──

struct RuntimeIssues {
    rt: Weak<FondationRuntime>,
}

/// `owner/repo` of the `origin` remote.
pub fn repo_slug(root: &Path) -> Option<String> {
    let out = fondation_git::git_command(root)
        .args(["config", "--get", "remote.origin.url"])
        .output()
        .ok()?;
    let url = String::from_utf8_lossy(&out.stdout).trim().to_string();
    parse_repo_slug(&url)
}

pub fn parse_repo_slug(url: &str) -> Option<String> {
    let rest = url
        .strip_prefix("git@github.com:")
        .or_else(|| url.split_once("github.com/").map(|(_, r)| r))?;
    let slug = rest.trim_end_matches('/').trim_end_matches(".git");
    let mut parts = slug.split('/');
    let (o, r) = (parts.next()?, parts.next()?);
    (!o.is_empty() && !r.is_empty()).then(|| format!("{o}/{r}"))
}

/// What UI a project has: Apple (Xcode, SwiftPM, xcodegen), web (package.json with a front-end
/// framework), else other.
pub fn project_kind(root: &Path) -> ProjectKind {
    // Windows: no link of the project to a share is followed (a route reads this without a token).
    let known = [root.to_path_buf()];
    let reachable = |p: &str| {
        let p = root.join(p);
        drive_path::check(&p, &known).is_ok().then_some(p)
    };
    let has = |p: &str| reachable(p).is_some_and(|p| p.exists());
    let xcode = std::fs::read_dir(root)
        .map(|rd| {
            rd.filter_map(|e| e.ok()).any(|e| {
                let n = e.file_name().to_string_lossy().to_string();
                n.ends_with(".xcodeproj") || n.ends_with(".xcworkspace")
            })
        })
        .unwrap_or(false);
    if xcode || has("project.yml") || has("Package.swift") || has("apple") || has("ios") {
        return ProjectKind::Apple;
    }
    if let Some(pkg) = reachable("package.json").and_then(|p| std::fs::read_to_string(p).ok()) {
        let web = [
            "\"react\"",
            "\"vue\"",
            "\"svelte\"",
            "\"next\"",
            "\"vite\"",
            "\"@angular/core\"",
            "\"astro\"",
        ];
        if web.iter().any(|w| pkg.contains(w)) {
            return ProjectKind::Web;
        }
    }
    ProjectKind::Other
}

impl IssueSource for RuntimeIssues {
    fn projects(&self) -> Vec<ProjectInfo> {
        let Some(rt) = self.rt.upgrade() else {
            return vec![];
        };
        let Ok(st) = rt.store.load_orchestrator_state() else {
            return vec![];
        };
        let mut seen = HashSet::new();
        let mut out: Vec<ProjectInfo> = st
            .projects
            .values()
            .filter(|p| !p.id.starts_with("prj_bot_"))
            .filter(|p| Path::new(&p.root_path).join(".git").exists())
            .filter(|p| seen.insert(p.root_path.clone()))
            .map(|p| {
                let root = PathBuf::from(&p.root_path);
                ProjectInfo {
                    id: p.id.clone(),
                    name: p.name.clone(),
                    repo: repo_slug(&root),
                    default_branch: p.default_branch.clone(),
                    kind: project_kind(&root),
                    root,
                }
            })
            .collect();
        out.sort_by(|a, b| a.name.cmp(&b.name));
        out
    }

    fn labeled_issues(&self, p: &ProjectInfo, label: &str) -> Result<Vec<FoundIssue>, String> {
        let rt = self.rt.upgrade().ok_or("daemon stopping")?;
        if !crate::forge_cache::has_git_remote(&p.root) {
            return Ok(vec![]);
        }
        if crate::activity::find_binary("gh").is_none() {
            return Err("GitHub CLI (gh) not found on this machine".into());
        }
        let list = rt
            .git
            .list_issues(&p.root, "open", 200)
            .map_err(|e| e.to_string())?;
        Ok(list
            .into_iter()
            .filter(|i| i.labels.iter().any(|l| l.eq_ignore_ascii_case(label)))
            .map(|i| FoundIssue {
                project_id: p.id.clone(),
                project_name: p.name.clone(),
                number: i.number,
                title: i.title,
                url: i.url,
            })
            .collect())
    }
}

// ── Agent ──

struct RuntimeAgent {
    rt: Weak<FondationRuntime>,
}

impl RuntimeAgent {
    fn rt(&self) -> Result<Arc<FondationRuntime>, String> {
        self.rt
            .upgrade()
            .ok_or_else(|| "daemon stopping".to_string())
    }

    fn send(rt: &Arc<FondationRuntime>, thread_id: &str, text: &str) -> Result<String, String> {
        use fondation_protocol::{CommandEnvelope, OrchestrationCommand};
        let run_id = format!("run_{}", uuid::Uuid::now_v7().simple());
        rt.dispatch(CommandEnvelope {
            idempotency_key: format!("aut_st_{run_id}"),
            command: OrchestrationCommand::SendTurn {
                sender: None,
                model_options: None,
                thread_id: thread_id.to_string(),
                run_id: run_id.clone(),
                text: text.to_string(),
                attachments: vec![],
                model_id: None,
                provider_instance_id: None,
                runtime_mode: None,
                interaction_mode: None,
            },
        })
        .map_err(|e| e.to_string())?;
        Ok(run_id)
    }
}

impl AgentRunner for RuntimeAgent {
    fn start(&self, req: &FixRequest) -> Result<AgentHandle, String> {
        use fondation_protocol::{
            CommandEnvelope, InteractionMode, OrchestrationCommand, RuntimeMode,
        };
        let rt = self.rt()?;
        let st = rt
            .store
            .load_orchestrator_state()
            .map_err(|e| e.to_string())?;
        let project = st
            .projects
            .get(&req.project.id)
            .ok_or_else(|| format!("unknown project {}", req.project.id))?;
        let provider = req
            .provider
            .clone()
            .filter(|p| !p.is_empty())
            .unwrap_or_else(|| project.default_provider_instance_id.clone());
        let model = req
            .model
            .clone()
            .or_else(|| project.default_model_id.clone());
        let tid = format!("thr_{}", uuid::Uuid::now_v7().simple());
        rt.dispatch(CommandEnvelope {
            idempotency_key: format!("aut_ct_{tid}"),
            command: OrchestrationCommand::CreateThread {
                thread_id: tid.clone(),
                project_id: req.project.id.clone(),
                title: req.thread_title.clone(),
                provider_instance_id: provider,
                model_id: model,
                // Nobody approves anything at night: the agent works inside its own worktree.
                runtime_mode: RuntimeMode::Auto,
                interaction_mode: InteractionMode::Default,
                use_worktree: true,
                base_branch: project.default_branch.clone(),
                parent_thread_id: None,
                link_origin: Some("automation".into()),
                is_side_chat: false,
            },
        })
        .map_err(|e| e.to_string())?;
        let run_id = Self::send(&rt, &tid, &req.prompt)?;
        Ok(AgentHandle {
            thread_id: tid,
            run_id,
        })
    }

    fn follow_up(&self, h: &AgentHandle, prompt: &str) -> Result<AgentHandle, String> {
        let rt = self.rt()?;
        let run_id = Self::send(&rt, &h.thread_id, prompt)?;
        Ok(AgentHandle {
            thread_id: h.thread_id.clone(),
            run_id,
        })
    }

    fn poll(&self, h: &AgentHandle) -> AgentPoll {
        use fondation_protocol::{RunState, TurnItemKind};
        let Ok(rt) = self.rt() else {
            return AgentPoll::Failed("daemon stopping".into());
        };
        let Ok(page) = rt.store.get_thread_page(&h.thread_id, None, 60) else {
            return AgentPoll::Running;
        };
        // A row whose text was taken back (a dropped attempt) is no answer.
        let said = || {
            page.items
                .iter()
                .rev()
                .find_map(|i| match &i.kind {
                    TurnItemKind::AssistantMessage {
                        text,
                        streaming: false,
                    } if i.run_id == h.run_id && !text.trim().is_empty() => Some(text.clone()),
                    _ => None,
                })
                .unwrap_or_default()
        };
        match &page.thread.run_state {
            RunState::Completed { run_id, .. } if *run_id == h.run_id => AgentPoll::Done(said()),
            RunState::Failed { run_id, code, .. } if *run_id == h.run_id => {
                AgentPoll::Failed(code.clone())
            }
            RunState::Cancelled { run_id } if *run_id == h.run_id => {
                AgentPoll::Failed("the turn was stopped".into())
            }
            // Waiting on a person at night: nobody will answer.
            RunState::AwaitingInput { run_id, .. } if *run_id == h.run_id => AgentPoll::Failed(
                "the agent asked a question or an approval; nobody answers at night".into(),
            ),
            _ => AgentPoll::Running,
        }
    }

    fn cancel(&self, h: &AgentHandle) {
        use fondation_protocol::{CommandEnvelope, OrchestrationCommand};
        let Ok(rt) = self.rt() else { return };
        let _ = rt.dispatch(CommandEnvelope {
            idempotency_key: format!("aut_cancel_{}_{}", h.thread_id, crate::now_ms()),
            command: OrchestrationCommand::CancelRun {
                thread_id: h.thread_id.clone(),
                reason: "automation_stop".into(),
            },
        });
    }

    fn worktree(&self, h: &AgentHandle) -> Option<PathBuf> {
        let rt = self.rt().ok()?;
        let st = rt.store.load_orchestrator_state().ok()?;
        st.threads
            .get(&h.thread_id)?
            .worktree_path
            .clone()
            .map(PathBuf::from)
            .filter(|p| p.is_dir())
    }

    fn usage(&self, h: &AgentHandle) -> TurnUsage {
        let Ok(rt) = self.rt() else {
            return TurnUsage::default();
        };
        match rt.store.ledger_rows_for_thread(&h.thread_id) {
            Ok(rows) if rows.iter().any(|r| r.has_tokens()) => usage_from_ledger(&rows),
            // No provider usage recorded (provider that reports none): estimate from the text.
            _ => TurnUsage {
                cost_usd: None,
                approx_tokens: transcript_chars(&rt, &h.thread_id) / 4,
            },
        }
    }
}

/// Characters of every item of the thread (C13: a page is capped at 200 and undercounted long
/// threads).
fn transcript_chars(rt: &FondationRuntime, thread_id: &str) -> u64 {
    use fondation_protocol::TurnItemKind;
    let Ok(items) = rt.store.load_items(thread_id, None) else {
        return 0;
    };
    items
        .iter()
        .map(|i| match &i.kind {
            TurnItemKind::AssistantMessage { text, .. } => text.len(),
            TurnItemKind::UserMessage { text, .. } => text.len(),
            other => serde_json::to_string(other).map(|s| s.len()).unwrap_or(0),
        })
        .sum::<usize>() as u64
}

/// Usage of a fix from the token ledger the daemon writes for every provider turn (Claude,
/// Codex, ACP): the provider's own cost when it reports one, else tokens × the model's price.
pub fn usage_from_ledger(rows: &[fondation_usage::ledger::LedgerRow]) -> TurnUsage {
    let mut cost = 0.0;
    let mut tokens = 0u64;
    for r in rows {
        tokens += r.input_tokens + r.output_tokens + r.cache_read_tokens + r.cache_write_tokens;
        cost += if r.cost_usd > 0.0 {
            r.cost_usd
        } else {
            let (input, output, cache_read, cache_write) =
                fondation_usage::scan::price_per_mtok(r.model.as_deref().unwrap_or(""));
            (r.input_tokens as f64 * input
                + r.output_tokens as f64 * output
                + r.cache_read_tokens as f64 * cache_read
                + r.cache_write_tokens as f64 * cache_write)
                / 1_000_000.0
        };
    }
    TurnUsage {
        cost_usd: Some(cost),
        approx_tokens: tokens,
    }
}

// ── Workspace ──

struct GitWorkspace;

fn git(dir: &Path, args: &[&str]) -> Result<String, String> {
    fondation_git::git_stdout(dir, args).map_err(fondation_git::GitError::message)
}

impl Workspace for GitWorkspace {
    fn finalize(&self, wt: &Path, base: Option<&str>, message: &str) -> Result<DiffInfo, String> {
        git(wt, &["add", "-A"])?;
        let staged = !fondation_git::git_command(wt)
            .args(["diff", "--cached", "--quiet"])
            .status()
            .map_err(|e| e.to_string())?
            .success();
        if staged {
            let has_identity = git(wt, &["config", "user.email"]).is_ok();
            let mut args = vec![];
            if !has_identity {
                args.extend([
                    "-c",
                    "user.name=Fondation Automations",
                    "-c",
                    "user.email=automations@fondation.local",
                ]);
            }
            args.extend(["commit", "--no-verify", "-q", "-m", message]);
            git(wt, &args)?;
        }
        let base = base.unwrap_or("main");
        let base_ref = [format!("origin/{base}"), base.to_string()]
            .into_iter()
            .find(|r| git(wt, &["rev-parse", "--verify", "-q", r]).is_ok())
            .ok_or_else(|| format!("base branch {base} not found"))?;
        let mb = git(wt, &["merge-base", "HEAD", &base_ref])?
            .trim()
            .to_string();
        let range = format!("{mb}..HEAD");
        let files: Vec<String> = git(wt, &["diff", "--name-only", &range])?
            .lines()
            .filter(|l| !l.is_empty())
            .map(String::from)
            .collect();
        let (mut added, mut removed) = (0u64, 0u64);
        for l in git(wt, &["diff", "--numstat", &range])?.lines() {
            let mut p = l.split('\t');
            added += p.next().and_then(|x| x.parse().ok()).unwrap_or(0);
            removed += p.next().and_then(|x| x.parse().ok()).unwrap_or(0);
        }
        let stat = git(wt, &["diff", "--stat", &range])?;
        let excerpt: String = git(wt, &["diff", "--unified=2", &range])?
            .lines()
            .take(160)
            .collect::<Vec<_>>()
            .join("\n");
        Ok(DiffInfo {
            files,
            added,
            removed,
            stat,
            excerpt,
            base: base_ref,
        })
    }
}

// ── GitHub ──

fn github_writer() -> Arc<dyn GithubWriter> {
    if std::env::var("FONDATION_AUTOMATIONS_DRY_GITHUB").is_ok_and(|v| v == "1") {
        Arc::new(DryGithub)
    } else {
        Arc::new(GhWriter)
    }
}

/// Logs what would be sent. For trying the pipeline without writing to GitHub.
struct DryGithub;

impl GithubWriter for DryGithub {
    fn open_pull_request(&self, req: &PrRequest) -> Result<String, String> {
        tracing::info!(project = %req.project.id, head = %req.head_branch, draft = req.draft, "automations_dry_pull_request");
        Ok(format!(
            "https://github.com/{}/pull/dry-run",
            req.project.repo.as_deref().unwrap_or("unknown/unknown")
        ))
    }
    fn comment_issue(&self, p: &ProjectInfo, n: u64, _body: &str) -> Result<(), String> {
        tracing::info!(project = %p.id, issue = n, "automations_dry_issue_comment");
        Ok(())
    }
}

struct GhWriter;

impl GithubWriter for GhWriter {
    fn open_pull_request(&self, req: &PrRequest) -> Result<String, String> {
        let gh = crate::activity::find_binary("gh").ok_or("GitHub CLI (gh) not found")?;
        // Never force: a branch of the same name already on the remote is an error.
        git(
            &req.worktree,
            &[
                "push",
                "-u",
                "origin",
                &format!("HEAD:refs/heads/{}", req.head_branch),
            ],
        )?;
        let mut args: Vec<String> = vec![
            "pr".into(),
            "create".into(),
            "--head".into(),
            req.head_branch.clone(),
            "--title".into(),
            req.title.clone(),
            "--body".into(),
            req.body.clone(),
        ];
        if let Some(b) = &req.base {
            args.extend(["--base".into(), b.clone()]);
        }
        if req.draft {
            args.push("--draft".into());
        }
        let out =
            fondation_git::forge::run_gh(&gh, &req.worktree, &args).map_err(|e| e.to_string())?;
        out.lines()
            .rev()
            .find(|l| l.starts_with("https://"))
            .map(|l| l.trim().to_string())
            .ok_or_else(|| format!("unexpected gh output: {}", out.trim()))
    }

    fn comment_issue(&self, p: &ProjectInfo, n: u64, body: &str) -> Result<(), String> {
        let gh = crate::activity::find_binary("gh").ok_or("GitHub CLI (gh) not found")?;
        let args: Vec<String> = vec![
            "issue".into(),
            "comment".into(),
            n.to_string(),
            "--body".into(),
            body.to_string(),
        ];
        fondation_git::forge::run_gh(&gh, &p.root, &args)
            .map(|_| ())
            .map_err(|e| e.to_string())
    }
}

// ── Evidence and PDF ──

struct LocalEvidence;

/// Runs `cmd`, killed after `limit` (on Windows with every process it started, in any case).
fn run_limited(mut cmd: Command, limit: Duration) -> Result<(), String> {
    cmd.stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped());
    #[cfg(windows)]
    let (mut child, _tree) =
        fondation_platform::process::spawn_tree_std(&mut cmd).map_err(|e| e.to_string())?;
    #[cfg(not(windows))]
    let mut child = cmd.spawn().map_err(|e| e.to_string())?;
    let started = Instant::now();
    loop {
        match child.try_wait() {
            Ok(Some(s)) if s.success() => return Ok(()),
            Ok(Some(s)) => {
                let err = child
                    .stderr
                    .take()
                    .map(fondation_platform::lines::read_text)
                    .unwrap_or_default();
                return Err(format!("exit {s}: {}", err.trim()));
            }
            Ok(None) if started.elapsed() > limit => {
                let _ = child.kill();
                return Err("timed out".into());
            }
            Ok(None) => std::thread::sleep(Duration::from_millis(100)),
            Err(e) => return Err(e.to_string()),
        }
    }
}

/// `FONDATION_REPORT_PDF_HELPER`, else `fondation-report-pdf` next to the daemon (app
/// `Contents/Helpers`), else `~/.fondation/report-pdf/fondation-report-pdf` (developer install).
pub fn pdf_helper_path() -> Option<PathBuf> {
    if let Ok(p) = std::env::var("FONDATION_REPORT_PDF_HELPER") {
        let p = PathBuf::from(p);
        return p.is_file().then_some(p);
    }
    let mut candidates = Vec::new();
    if let Some(dir) = std::env::current_exe()
        .ok()
        .and_then(|e| e.parent().map(PathBuf::from))
    {
        candidates.push(dir.join("fondation-report-pdf"));
        candidates.push(dir.join("../Helpers/fondation-report-pdf"));
    }
    if let Ok(home) = std::env::var("HOME") {
        candidates.push(PathBuf::from(home).join(".fondation/report-pdf/fondation-report-pdf"));
    }
    candidates.into_iter().find(|p| p.is_file())
}

/// The browser of the previews.
#[cfg(windows)]
fn chrome_path() -> Option<PathBuf> {
    fondation_browser::find_browser().map(|b| b.path)
}

#[cfg(not(windows))]
fn chrome_path() -> Option<PathBuf> {
    [
        "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
        "/Applications/Chromium.app/Contents/MacOS/Chromium",
        "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
        "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
    ]
    .into_iter()
    .map(PathBuf::from)
    .find(|p| p.is_file())
}

/// Runs headless `chrome` with `args`. Windows: with a profile of its own, removed afterwards. With
/// the user's profile, a browser that is already open would take the request and nothing is
/// written.
fn run_chrome(chrome: &Path, args: &[&str], limit: Duration) -> Result<(), String> {
    let mut cmd = Command::new(chrome);
    cmd.arg("--headless=new");
    #[cfg(windows)]
    let profile = {
        let dir = tempfile::Builder::new()
            .prefix("fondation-browser-")
            .tempdir()
            .map_err(|e| e.to_string())?;
        cmd.args(["--no-first-run", "--no-default-browser-check"])
            .arg(format!("--user-data-dir={}", dir.path().display()));
        dir
    };
    cmd.args(args);
    let done = run_limited(cmd, limit);
    #[cfg(windows)]
    fondation_browser::remove_folders(
        &[profile.path().to_path_buf()],
        Instant::now() + Duration::from_secs(5),
        Duration::ZERO,
    );
    done
}

/// The `file://` address of `path`: `file:///C:/a%20b.html` on Windows.
fn file_url(path: &Path) -> Result<String, String> {
    #[cfg(windows)]
    {
        reqwest::Url::from_file_path(path)
            .map(String::from)
            .map_err(|()| format!("not a full path: {}", path.display()))
    }
    #[cfg(not(windows))]
    Ok(format!("file://{}", path.display()))
}

const PDF_SWIFT_SOURCE: &str =
    include_str!("../../../apple/Tools/FondationReportPDF/Sources/FondationReportPDF/main.swift");

impl Evidence for LocalEvidence {
    fn capture_url(&self, url: &str, out: &Path) -> Result<(), String> {
        if !(url.starts_with("http://localhost")
            || url.starts_with("http://127.0.0.1")
            || url.starts_with("http://[::1]"))
        {
            return Err("only local preview URLs are captured".into());
        }
        let chrome = chrome_path().ok_or("no Chrome-based browser for a headless capture")?;
        let screenshot = format!("--screenshot={}", out.display());
        run_chrome(
            &chrome,
            &[
                "--hide-scrollbars",
                "--window-size=1280,800",
                &screenshot,
                url,
            ],
            Duration::from_secs(60),
        )?;
        out.is_file()
            .then_some(())
            .ok_or_else(|| "the browser wrote no screenshot".into())
    }

    fn render_pdf(&self, html: &Path, pdf: &Path) -> Result<String, String> {
        let mut errors = Vec::new();
        if let Some(helper) = pdf_helper_path() {
            let mut cmd = Command::new(helper);
            cmd.arg(html).arg(pdf);
            match run_limited(cmd, Duration::from_secs(90)) {
                Ok(()) if pdf.is_file() => return Ok("fondation-report-pdf".into()),
                Ok(()) => errors.push("helper wrote nothing".to_string()),
                Err(e) => errors.push(format!("helper: {e}")),
            }
        }
        if let Some(chrome) = chrome_path() {
            let print = format!("--print-to-pdf={}", pdf.display());
            let done = file_url(html).and_then(|url| {
                run_chrome(
                    &chrome,
                    &["--no-pdf-header-footer", &print, &url],
                    Duration::from_secs(90),
                )
            });
            match done {
                Ok(()) if pdf.is_file() => return Ok("headless chrome".into()),
                Ok(()) => errors.push("chrome wrote nothing".to_string()),
                Err(e) => errors.push(format!("chrome: {e}")),
            }
        }
        if Path::new("/usr/bin/xcrun").is_file() {
            let script = std::env::temp_dir().join("fondation-report-pdf.swift");
            if std::fs::write(&script, PDF_SWIFT_SOURCE).is_ok() {
                let mut cmd = Command::new("/usr/bin/xcrun");
                cmd.arg("swift").arg(&script).arg(html).arg(pdf);
                match run_limited(cmd, Duration::from_secs(180)) {
                    Ok(()) if pdf.is_file() => return Ok("xcrun swift".into()),
                    Ok(()) => errors.push("swift script wrote nothing".to_string()),
                    Err(e) => errors.push(format!("swift script: {e}")),
                }
            }
        }
        if errors.is_empty() {
            errors.push("no PDF renderer on this machine".into());
        }
        Err(errors.join("; "))
    }
}

// ── Hooks ──

struct DaemonHooks;

impl Hooks for DaemonHooks {
    fn notify(&self, d: &Digest) {
        // The apps show the notification from `unseen_digest` (GET /api/automations).
        tracing::info!(automation = %d.automation_id, run = %d.run_id, fixed = d.fixed, failed = d.failed, blocked = d.blocked, "automations_night_digest");
    }

    fn keep_awake(&self) -> Option<Box<dyn Send>> {
        Some(Box::new(crate::turn_effects::KeepAwake::start(true)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(windows)]
    #[test]
    fn a_windows_path_has_its_file_address() {
        let url = file_url(Path::new(r"C:\Users\Zoé B\a#1.html")).unwrap();
        assert_eq!(url, "file:///C:/Users/Zo%C3%A9%20B/a%231.html");
        assert!(file_url(Path::new("a.html")).is_err());
    }

    /// The real browser of this host writes the screenshot and the PDF. Each of the two ends its
    /// browser when it takes too long (`run_limited`).
    #[cfg(windows)]
    #[tokio::test]
    async fn the_installed_browser_captures_and_prints_windows() {
        if fondation_browser::test_support::browser_or_skip().is_none() {
            return;
        }
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!(
            "http://127.0.0.1:{}/",
            listener.local_addr().unwrap().port()
        );
        std::thread::spawn(move || {
            use std::io::{Read, Write};
            for mut s in listener.incoming().flatten() {
                std::thread::spawn(move || {
                    let mut b = [0u8; 4096];
                    if s.read(&mut b).unwrap_or(0) > 0 {
                        let _ = s.write_all(
                            b"HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello",
                        );
                    }
                });
            }
        });
        let dir = tempfile::tempdir().unwrap();
        let folder = dir.path().join("rapport é #1");
        std::fs::create_dir_all(&folder).unwrap();
        let png = folder.join("page.png");
        LocalEvidence.capture_url(&url, &png).unwrap();
        assert!(std::fs::read(&png).unwrap().starts_with(b"\x89PNG"));
        let (html, pdf) = (folder.join("r.html"), folder.join("r.pdf"));
        std::fs::write(&html, "<h1>Rapport</h1>").unwrap();
        assert_eq!(
            LocalEvidence.render_pdf(&html, &pdf).unwrap(),
            "headless chrome"
        );
        assert!(std::fs::read(&pdf).unwrap().starts_with(b"%PDF"));
    }

    #[test]
    fn repo_slugs_from_remote_urls() {
        assert_eq!(
            parse_repo_slug("git@github.com:QuentinCar0n/fondation.git").as_deref(),
            Some("QuentinCar0n/fondation")
        );
        assert_eq!(
            parse_repo_slug("https://github.com/o/r").as_deref(),
            Some("o/r")
        );
        assert_eq!(parse_repo_slug("https://gitlab.com/o/r"), None);
    }

    #[test]
    fn usage_prices_tokens_when_the_provider_reports_no_cost() {
        use fondation_usage::ledger::LedgerRow;
        let codex = LedgerRow {
            model: Some("claude-sonnet-4-5".into()),
            input_tokens: 1_000_000,
            output_tokens: 100_000,
            ..LedgerRow::default()
        };
        let claude = LedgerRow {
            cost_usd: 0.25,
            input_tokens: 10,
            ..LedgerRow::default()
        };
        let u = usage_from_ledger(&[codex, claude]);
        // Sonnet: 3 USD / Mtok in, 15 USD / Mtok out, plus the reported 0.25.
        assert!(
            (u.cost_usd.unwrap() - 4.75).abs() < 1e-9,
            "{:?}",
            u.cost_usd
        );
        assert_eq!(u.approx_tokens, 1_100_010);
    }

    #[test]
    fn project_kinds() {
        let d = tempfile::tempdir().unwrap();
        assert_eq!(project_kind(d.path()), ProjectKind::Other);
        std::fs::write(
            d.path().join("package.json"),
            r#"{"dependencies":{"react":"19"}}"#,
        )
        .unwrap();
        assert_eq!(project_kind(d.path()), ProjectKind::Web);
        std::fs::write(d.path().join("Package.swift"), "").unwrap();
        assert_eq!(project_kind(d.path()), ProjectKind::Apple);
    }

    #[test]
    fn git_workspace_commits_and_measures_against_the_base() {
        let d = tempfile::tempdir().unwrap();
        let r = d.path();
        let g = |args: &[&str]| git(r, args).unwrap();
        g(&["init", "-q", "-b", "main"]);
        g(&["config", "user.email", "t@t"]);
        g(&["config", "user.name", "t"]);
        std::fs::write(r.join("a.txt"), "one\n").unwrap();
        g(&["add", "-A"]);
        g(&["commit", "-qm", "init"]);
        g(&["checkout", "-qb", "fondation/thr_x"]);
        std::fs::write(r.join("a.txt"), "one\ntwo\n").unwrap();
        std::fs::write(r.join("b.txt"), "new\n").unwrap();
        let d = GitWorkspace.finalize(r, Some("main"), "Fix #1: t").unwrap();
        assert_eq!(d.files, ["a.txt", "b.txt"]);
        assert_eq!((d.added, d.removed), (2, 0));
        assert_eq!(d.base, "main");
        assert!(d.excerpt.contains("+two"));
        assert!(
            git(r, &["log", "-1", "--format=%s"])
                .unwrap()
                .starts_with("Fix #1")
        );
    }

    #[tokio::test]
    async fn daemon_router_serves_automations_and_lists_projects() {
        use crate::{AssetStore, FondationStore, HostIdentity, ProviderRegistry, build_router};
        use tower::ServiceExt;
        let dir = tempfile::tempdir().unwrap();
        let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.path().join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
        let rt = FondationRuntime::new(id, store, assets, Arc::new(ProviderRegistry::default()), 0);
        let app = build_router(Arc::clone(&rt));
        let call = |method: &str, uri: &str, body: Option<&str>| {
            let mut b = crate::local_guard::app_request(rt.store.data_dir())
                .method(method)
                .uri(uri);
            if body.is_some() {
                b = b.header("content-type", "application/json");
            }
            b.body(axum::body::Body::from(body.unwrap_or("").to_string()))
                .unwrap()
        };
        let resp = app
            .clone()
            .oneshot(call(
                "POST",
                "/api/automations",
                Some(r#"{"template":"nightly_issue_fixer"}"#),
            ))
            .await
            .unwrap();
        assert_eq!(resp.status(), axum::http::StatusCode::CREATED);
        let resp = app
            .clone()
            .oneshot(call("GET", "/api/automations", None))
            .await
            .unwrap();
        assert_eq!(resp.status(), axum::http::StatusCode::OK);
        let b = axum::body::to_bytes(resp.into_body(), 1 << 20)
            .await
            .unwrap();
        let v: serde_json::Value = serde_json::from_slice(&b).unwrap();
        assert_eq!(v["automations"][0]["settings"]["label"], "fondation:auto");
        assert_eq!(v["automations"][0]["trigger"]["timeOfDay"], "01:00");
        // A second router build (tests, reconnect) reuses the same runtime.
        assert!(runtime(&rt).is_some());
        let again = build_router(Arc::clone(&rt));
        let resp = again
            .oneshot(call("GET", "/api/automations", None))
            .await
            .unwrap();
        let b = axum::body::to_bytes(resp.into_body(), 1 << 20)
            .await
            .unwrap();
        let v: serde_json::Value = serde_json::from_slice(&b).unwrap();
        assert_eq!(v["automations"].as_array().unwrap().len(), 1);
    }

    /// An attempt the CLI dropped leaves an empty row, last when the next one only ran a tool: what
    /// a bot reports, an automation reads and a workflow step says is the last text there is.
    #[test]
    fn the_last_reply_is_the_last_one_with_text() {
        use crate::workflows_labs::WfAgentHost as _;
        use fondation_bots::host::BotHost as _;
        use fondation_protocol::{OrchestrationCommand as C, TurnItem, TurnItemKind};
        let dir = tempfile::tempdir().unwrap();
        let id = fondation_auth::HostIdentity::load_or_create(&dir.path().join("id.json"));
        let store = fondation_store::FondationStore::open(&dir.path().join("db")).unwrap();
        let assets = fondation_auth::AssetStore::new(dir.path().join("assets")).unwrap();
        let providers = Arc::new(fondation_providers::ProviderRegistry::default());
        let rt =
            FondationRuntime::new(id.unwrap(), Arc::new(store), Arc::new(assets), providers, 0);
        let mut n = 0;
        let mut commit = |cmd: C| {
            n += 1;
            let st = rt.store.load_orchestrator_state().unwrap();
            let d = fondation_orchestrator::decide(&st, cmd, n).unwrap();
            rt.store.commit_decision(&format!("k{n}"), &d, n).unwrap();
        };
        let (t, r) = ("thr".to_string(), "run".to_string());
        commit(C::CreateProject {
            project_id: "p".into(),
            name: "P".into(),
            root_path: dir.path().display().to_string(),
        });
        let json = |v: serde_json::Value| serde_json::from_value::<C>(v).unwrap();
        commit(json(serde_json::json!({
            "type": "create_thread", "thread_id": t, "project_id": "p", "title": "T",
            "provider_instance_id": "replay", "model_id": null, "runtime_mode": "supervised",
            "interaction_mode": "default", "use_worktree": false, "base_branch": null,
        })));
        commit(json(serde_json::json!({
            "type": "send_turn", "thread_id": t, "run_id": r, "text": "go", "attachments": [],
        })));
        commit(C::ProviderTurnStarted {
            thread_id: t.clone(),
            run_id: r.clone(),
        });
        for (n, text) in ["Le rapport.", "", " \n"].into_iter().enumerate() {
            commit(C::ProviderItemUpserted {
                item: TurnItem {
                    id: format!("itm_{n}"),
                    thread_id: t.clone(),
                    run_id: r.clone(),
                    ordinal: 10 + n as u64,
                    created_at_ms: 1,
                    updated_at_ms: 1,
                    kind: TurnItemKind::AssistantMessage {
                        text: text.into(),
                        streaming: false,
                    },
                },
            });
        }
        commit(C::ProviderTurnCompleted {
            thread_id: t.clone(),
            run_id: r.clone(),
        });
        commit(C::CheckpointCaptured {
            thread_id: t.clone(),
            run_id: r.clone(),
            checkpoint_id: "c".into(),
            git_ref: String::new(),
            added: 0,
            removed: 0,
        });
        let bot = crate::bots_glue::RuntimeBotHost::new(&rt).poll_turn(&t, &r);
        assert!(
            matches!(&bot, fondation_bots::host::TurnPoll::Done { report: Some(s) } if s == "Le rapport."),
            "bot: {bot:?}"
        );
        let step = crate::workflows_labs::RuntimeAgentHost {
            rt: Arc::clone(&rt),
        }
        .poll(&t, &r);
        assert!(
            matches!(&step, crate::workflows_labs::AgentPoll::Done(Some(s)) if s == "Le rapport."),
            "workflow"
        );
        let agent = RuntimeAgent {
            rt: Arc::downgrade(&rt),
        };
        let handle = AgentHandle {
            thread_id: t,
            run_id: r,
        };
        let said = agent.poll(&handle);
        assert!(
            matches!(&said, AgentPoll::Done(s) if s == "Le rapport."),
            "automation"
        );
    }
}
