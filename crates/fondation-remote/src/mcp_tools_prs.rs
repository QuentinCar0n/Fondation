//! Pull request MCP tools (`pullRequests` toolkit) that go beyond the basic list/read/create/merge arms of `mcp_bridge.rs`.
//! Dispatched from `mcp_bridge.rs`; `handles` lists exactly the tools `call_tool` runs.
//!
//! What each tool reuses:
//! - `pull_request_update`, `pull_request_respond`: the `gh` argument builders of the Activity
//!   screen (`fondation_git::forge::GhAction`) and of the Code tab (`pr_code`), run through
//!   `fondation_git::forge::run_gh` like those screens do (GitHub app token included).
//! - `link_pull_requests` / `unlink_pull_requests`: the same `external_links` table as
//!   `link_pull_request` / `unlink_pull_request`.
//! - `watch_pull_request` / `unwatch_pull_request`: the "Watch for changes" flag of
//!   `thread_links` (what the apps show), plus a small poller in this module that tells the
//!   thread when CI finishes, a review lands or the pull request closes (see `watch`).
//! - `ci_rerun`: `gh run list` + `gh run rerun --failed`.
//! - `read_pull_request_guide` / `write_pull_request_guides`: the review guide cache of
//!   `review_guide` (one JSON file per pull request), read and written like the guide screen.

use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use fondation_git::forge::GhAction;
use serde_json::{Value, json};

use crate::FondationRuntime;

pub fn handles(tool: &str) -> bool {
    matches!(
        tool,
        "pull_request_update"
            | "pull_request_respond"
            | "link_pull_requests"
            | "unlink_pull_requests"
            | "watch_pull_request"
            | "unwatch_pull_request"
            | "ci_rerun"
            | "read_pull_request_guide"
            | "write_pull_request_guides"
    )
}

pub async fn call_tool(
    rt: &Arc<FondationRuntime>,
    tool: &str,
    args: &Value,
) -> Result<Value, String> {
    // Watches survive a daemon restart in the KV store; any pull request tool call resumes them.
    watch::ensure_poller(rt);
    match tool {
        "pull_request_update" => pull_request_update(rt, args).await,
        "pull_request_respond" => pull_request_respond(rt, args).await,
        "link_pull_requests" => link_pull_requests(rt, args),
        "unlink_pull_requests" => unlink_pull_requests(rt, args),
        "watch_pull_request" => watch::watch(rt, args).await,
        "unwatch_pull_request" => watch::unwatch(rt, args).await,
        "ci_rerun" => ci_rerun(rt, args).await,
        "read_pull_request_guide" => read_pull_request_guide(rt, args).await,
        "write_pull_request_guides" => write_pull_request_guides(rt, args).await,
        _ => Err(format!("not_implemented: {tool}")),
    }
}

// ── Argument parsing (pure) ──

/// First string among `keys`, trimmed, non-empty.
fn str_arg<'a>(args: &'a Value, keys: &[&str]) -> Option<&'a str> {
    keys.iter()
        .filter_map(|k| args.get(*k).and_then(Value::as_str))
        .map(str::trim)
        .find(|s| !s.is_empty())
}

/// First unsigned number among `keys`, given as a JSON number or a numeric string.
fn u64_arg(args: &Value, keys: &[&str]) -> Option<u64> {
    keys.iter().find_map(|k| match args.get(*k)? {
        Value::Number(n) => n.as_u64(),
        Value::String(s) => s.trim().trim_start_matches('#').parse().ok(),
        _ => None,
    })
}

/// A repository named by a pull request URL.
#[derive(Debug, Clone, PartialEq, Eq)]
struct RepoRef {
    host: String,
    owner: String,
    name: String,
}

impl RepoRef {
    /// `--repo` value for `gh pr` / `gh run`: `owner/name`, or `host/owner/name` off github.com.
    fn gh_repo(&self) -> String {
        if self.host == "github.com" {
            format!("{}/{}", self.owner, self.name)
        } else {
            format!("{}/{}/{}", self.host, self.owner, self.name)
        }
    }
}

/// `https://github.com/o/r/pull/42` -> (o, r, 42). Anything else is `None`.
fn parse_pr_url(url: &str) -> Option<(RepoRef, u64)> {
    let rest = url
        .trim()
        .strip_prefix("https://")
        .or_else(|| url.trim().strip_prefix("http://"))?;
    let parts: Vec<&str> = rest
        .split(['?', '#'])
        .next()?
        .trim_end_matches('/')
        .split('/')
        .collect();
    let ok = |s: &str| {
        !s.is_empty()
            && !s.starts_with('-')
            && s.chars()
                .all(|c| c.is_ascii_alphanumeric() || "._-".contains(c))
    };
    match parts.as_slice() {
        [host, owner, name, "pull", n, ..] if ok(host) && ok(owner) && ok(name) => Some((
            RepoRef {
                host: host.to_string(),
                owner: owner.to_string(),
                name: name.to_string(),
            },
            n.parse().ok()?,
        )),
        _ => None,
    }
}

/// The pull request a call is about: `number` (or `pr_number`), or `url` / `pr_url`.
#[derive(Debug, Clone, PartialEq, Eq)]
struct PrRef {
    number: u64,
    /// Set when the call gave a URL: commands then name the repository explicitly, so a URL of
    /// another repository never acts on the project's own pull request of the same number.
    repo: Option<RepoRef>,
}

fn pr_ref(args: &Value) -> Result<PrRef, String> {
    if let Some(url) = str_arg(args, &["url", "pr_url"]) {
        let (repo, number) =
            parse_pr_url(url).ok_or_else(|| format!("not a pull request URL: {url}"))?;
        if let Some(n) = u64_arg(args, &["number", "pr_number"])
            && n != number
        {
            return Err(format!("number {n} does not match the URL ({number})"));
        }
        return Ok(PrRef {
            number,
            repo: Some(repo),
        });
    }
    let number = u64_arg(args, &["number", "pr_number"])
        .filter(|n| *n > 0)
        .ok_or_else(|| "missing number (or url)".to_string())?;
    Ok(PrRef { number, repo: None })
}

/// Appends `--repo=` to a `gh pr` / `gh run` command when the pull request came as a URL.
fn with_repo(mut args: Vec<String>, repo: Option<&RepoRef>) -> Vec<String> {
    if let Some(r) = repo {
        args.push(format!("--repo={}", r.gh_repo()));
    }
    args
}

/// Fills `{owner}/{repo}` of a `gh api` path and adds `--hostname` off github.com.
fn api_with_repo(mut args: Vec<String>, repo: Option<&RepoRef>) -> Vec<String> {
    if let Some(r) = repo {
        for a in args.iter_mut() {
            if a.contains("{owner}/{repo}") {
                *a = a.replace("{owner}/{repo}", &format!("{}/{}", r.owner, r.name));
            }
        }
        if r.host != "github.com" && args.first().is_some_and(|a| a == "api") {
            args.insert(1, format!("--hostname={}", r.host));
        }
    }
    args
}

/// URLs of a plural link call: `urls` (or `pull_requests`, `pr_urls`), strings or `{ url }`
/// objects, plus a single `url`. Trimmed, without blanks or repeats, in order.
fn url_list(args: &Value) -> Vec<String> {
    let mut out: Vec<String> = vec![];
    let mut push = |s: &str| {
        let s = s.trim();
        if !s.is_empty() && !out.iter().any(|u| u == s) {
            out.push(s.to_string());
        }
    };
    for k in ["urls", "pull_requests", "pr_urls"] {
        if let Some(arr) = args.get(k).and_then(Value::as_array) {
            for v in arr {
                match v {
                    Value::String(s) => push(s),
                    Value::Object(_) => {
                        if let Some(s) = v
                            .get("url")
                            .or_else(|| v.get("pr_url"))
                            .and_then(Value::as_str)
                        {
                            push(s)
                        }
                    }
                    _ => {}
                }
            }
        }
    }
    if let Some(s) = args.get("url").and_then(Value::as_str) {
        push(s);
    }
    out
}

// ── Runtime helpers ──

/// Same order as `McpBridge::resolve_project_root`: `root_path`, `project_id`, the thread's
/// folder, then the only registered project. With several projects and no hint this refuses
/// rather than guessing.
fn project_root(rt: &FondationRuntime, args: &Value) -> Result<PathBuf, String> {
    if let Some(p) = str_arg(args, &["root_path"]) {
        return Ok(PathBuf::from(p));
    }
    if let Some(pid) = str_arg(args, &["project_id"]) {
        return rt
            .resolve_project_root(pid)
            .ok_or_else(|| format!("unknown project: {pid}"));
    }
    if let Some(tid) = str_arg(args, &["thread_id"])
        && let Some(cwd) = rt.resolve_thread_cwd(tid)
    {
        return Ok(cwd);
    }
    let st = rt
        .store
        .load_orchestrator_state()
        .map_err(|e| e.to_string())?;
    let mut roots = st
        .projects
        .values()
        .filter(|p| !fondation_bots::guard::is_bot_project(&p.id));
    match (roots.next(), roots.next()) {
        (Some(p), None) => Ok(PathBuf::from(&p.root_path)),
        (None, _) => Err("no project registered".into()),
        _ => Err("several projects: pass project_id or thread_id".into()),
    }
}

/// Folder `gh` runs in: the project, or (for a URL that names its repository) any folder.
fn gh_cwd(rt: &FondationRuntime, args: &Value, pr: &PrRef) -> Result<PathBuf, String> {
    match project_root(rt, args) {
        Ok(p) if p.is_dir() => Ok(p),
        Ok(p) if pr.repo.is_none() => Err(format!("project folder missing: {}", p.display())),
        Err(e) if pr.repo.is_none() => Err(e),
        _ => Ok(std::env::temp_dir()),
    }
}

/// Runs `gh` with `args` in `cwd` off the async runtime, with a time limit.
async fn gh(cwd: PathBuf, args: Vec<String>, timeout_s: u64) -> Result<String, String> {
    let bin = crate::activity::find_binary("gh")
        .ok_or_else(|| "GitHub CLI (gh) not found on this machine".to_string())?;
    let job = tokio::task::spawn_blocking(move || {
        fondation_git::forge::run_gh(&bin, &cwd, &args).map_err(|e| e.to_string())
    });
    tokio::time::timeout(Duration::from_secs(timeout_s), job)
        .await
        .map_err(|_| "gh timed out".to_string())?
        .map_err(|e| e.to_string())?
}

fn gh_action_args(action: GhAction, repo: Option<&RepoRef>) -> Result<Vec<String>, String> {
    Ok(with_repo(action.args().map_err(|e| e.to_string())?, repo))
}

// ── pull_request_update ──

/// The `gh` commands of an update, in order: title, body, then draft state.
fn update_commands(
    pr: &PrRef,
    title: Option<&str>,
    body: Option<&str>,
    draft: Option<bool>,
) -> Result<Vec<(&'static str, Vec<String>)>, String> {
    let n = pr.number;
    let repo = pr.repo.as_ref();
    let mut out = vec![];
    if let Some(t) = title {
        let action = GhAction::PrEditTitle {
            number: n,
            title: t.to_string(),
        };
        out.push(("title", gh_action_args(action, repo)?));
    }
    if let Some(b) = body {
        let action = GhAction::PrEditBody {
            number: n,
            body: b.to_string(),
        };
        out.push(("body", gh_action_args(action, repo)?));
    }
    if let Some(d) = draft {
        let action = if d {
            GhAction::PrConvertToDraft { number: n }
        } else {
            GhAction::PrReady { number: n }
        };
        out.push(("draft", gh_action_args(action, repo)?));
    }
    if out.is_empty() {
        return Err("nothing to update: pass title, body or draft".into());
    }
    Ok(out)
}

async fn pull_request_update(rt: &Arc<FondationRuntime>, args: &Value) -> Result<Value, String> {
    let pr = pr_ref(args)?;
    let title = args.get("title").and_then(Value::as_str);
    let body = args
        .get("body")
        .or_else(|| args.get("description"))
        .and_then(Value::as_str);
    let draft = args
        .get("draft")
        .or_else(|| args.get("is_draft"))
        .and_then(Value::as_bool);
    let commands = update_commands(&pr, title, body, draft)?;
    let cwd = gh_cwd(rt, args, &pr)?;
    let mut done: Vec<&str> = vec![];
    for (what, cmd) in commands {
        let r = gh(cwd.clone(), cmd, 60).await;
        if !done.is_empty() || r.is_ok() {
            crate::mobile_pr::invalidate_lists(rt);
        }
        if let Err(e) = r {
            return Err(if done.is_empty() {
                format!("could not update the {what}: {e}")
            } else {
                format!(
                    "updated {} but could not update the {what}: {e}",
                    done.join(", ")
                )
            });
        }
        done.push(what);
    }
    Ok(json!({ "updated": true, "number": pr.number, "changed": done }))
}

// ── pull_request_respond ──

/// Where a reply goes.
#[derive(Debug, Clone, PartialEq, Eq)]
enum ReplyTarget {
    /// A diff review thread, by GraphQL node id (`PRRT_...`).
    ReviewThread(String),
    /// A diff review comment, by REST id: the reply joins its thread.
    ReviewComment(u64),
    /// No comment named: a new comment on the pull request conversation.
    Conversation,
}

fn reply_target(args: &Value) -> Result<ReplyTarget, String> {
    let node = str_arg(args, &["review_thread_id", "thread_node_id"]).or_else(|| {
        // `thread_id` is a Fondation thread elsewhere; only a GitHub node id counts here.
        str_arg(args, &["thread_id"]).filter(|t| t.starts_with("PRRT_"))
    });
    if let Some(id) = node {
        if !crate::pr_code::valid_node_id(id) {
            return Err(format!("not a review thread id: {id}"));
        }
        return Ok(ReplyTarget::ReviewThread(id.to_string()));
    }
    if let Some(id) = u64_arg(args, &["comment_id", "in_reply_to", "reply_to"]) {
        return Ok(ReplyTarget::ReviewComment(id));
    }
    if str_arg(args, &["comment_id", "in_reply_to", "reply_to"]).is_some() {
        return Err("comment_id must be the numeric id of a review comment".into());
    }
    Ok(ReplyTarget::Conversation)
}

fn reply_args(target: &ReplyTarget, pr: Option<&PrRef>, body: &str) -> Result<Vec<String>, String> {
    match target {
        ReplyTarget::ReviewThread(id) => crate::pr_code::thread_action_args(id, "reply", body)
            .map(|a| api_with_repo(a, pr.and_then(|p| p.repo.as_ref())))
            .ok_or_else(|| "unknown thread action".into()),
        ReplyTarget::ReviewComment(id) => {
            let pr = pr.ok_or("missing number (or url) of the pull request")?;
            Ok(api_with_repo(
                vec![
                    "api".into(),
                    "-X".into(),
                    "POST".into(),
                    format!(
                        "repos/{{owner}}/{{repo}}/pulls/{}/comments/{id}/replies",
                        pr.number
                    ),
                    "-f".into(),
                    format!("body={body}"),
                ],
                pr.repo.as_ref(),
            ))
        }
        ReplyTarget::Conversation => {
            let pr = pr.ok_or("missing number (or url) of the pull request")?;
            gh_action_args(
                GhAction::PrComment {
                    number: pr.number,
                    body: body.to_string(),
                },
                pr.repo.as_ref(),
            )
        }
    }
}

async fn pull_request_respond(rt: &Arc<FondationRuntime>, args: &Value) -> Result<Value, String> {
    let body = args
        .get("body")
        .or_else(|| args.get("text"))
        .or_else(|| args.get("reply"))
        .and_then(Value::as_str)
        .filter(|b| !b.trim().is_empty())
        .ok_or_else(|| "missing body".to_string())?;
    let target = reply_target(args)?;
    let pr = pr_ref(args).ok();
    let cmd = reply_args(&target, pr.as_ref(), body)?;
    let cwd = match &pr {
        Some(p) => gh_cwd(rt, args, p)?,
        // A review thread id is global; the project only gives `gh` its host.
        None => project_root(rt, args)
            .ok()
            .filter(|p| p.is_dir())
            .unwrap_or_else(std::env::temp_dir),
    };
    let out = gh(cwd, cmd, 60).await;
    crate::mobile_pr::invalidate_lists(rt);
    let out = out.map_err(|e| match target {
        ReplyTarget::ReviewComment(_) => format!(
            "{e} (comment_id must be a diff review comment; omit it to comment on the conversation)"
        ),
        _ => e,
    })?;
    let kind = match target {
        ReplyTarget::ReviewThread(_) => "review_thread",
        ReplyTarget::ReviewComment(_) => "review_comment",
        ReplyTarget::Conversation => "conversation",
    };
    let parsed: Option<Value> = serde_json::from_str(out.trim()).ok();
    let url = parsed
        .as_ref()
        .and_then(|v| v.get("html_url").and_then(Value::as_str).map(String::from))
        .or_else(|| {
            let t = out.trim();
            t.starts_with("http").then(|| t.to_string())
        });
    Ok(json!({ "replied": true, "kind": kind, "url": url }))
}

// ── link_pull_requests / unlink_pull_requests ──

/// Fondation thread of a link call; `default` like `link_pull_request`.
fn link_thread(args: &Value) -> &str {
    str_arg(args, &["thread_id"]).unwrap_or("default")
}

fn link_pull_requests(rt: &Arc<FondationRuntime>, args: &Value) -> Result<Value, String> {
    let tid = link_thread(args);
    let urls = url_list(args);
    if urls.is_empty() {
        return Err("missing urls".into());
    }
    let now = crate::now_ms();
    let mut linked = vec![];
    for url in &urls {
        rt.store
            .link_external(tid, "pr", url, now)
            .map_err(|e| format!("linked {linked:?}, then failed on {url}: {e}"))?;
        linked.push(url.clone());
    }
    Ok(json!({ "linked": true, "thread_id": tid, "urls": linked }))
}

fn unlink_pull_requests(rt: &Arc<FondationRuntime>, args: &Value) -> Result<Value, String> {
    let tid = link_thread(args);
    let urls = url_list(args);
    if urls.is_empty() {
        return Err("missing urls".into());
    }
    let present = rt
        .store
        .list_external_links(tid, "pr")
        .map_err(|e| e.to_string())?;
    let (mut unlinked, mut not_linked) = (vec![], vec![]);
    for url in urls {
        if !present.contains(&url) {
            not_linked.push(url);
            continue;
        }
        rt.store
            .unlink_external(tid, "pr", &url)
            .map_err(|e| format!("unlinked {unlinked:?}, then failed on {url}: {e}"))?;
        // Like the app's Unlink: an unlinked pull request is no longer watched from this thread.
        let _ = rt
            .store
            .delete_kv(&crate::thread_links::watch_key(tid, &url));
        let _ = rt.store.delete_kv(&watch::entry_key(tid, &url));
        unlinked.push(url);
    }
    Ok(json!({
        "unlinked": !unlinked.is_empty(),
        "thread_id": tid,
        "urls": unlinked,
        "not_linked": not_linked,
    }))
}

// ── ci_rerun ──

/// Conclusions GitHub's "Re-run failed jobs" acts on.
const RERUNNABLE: [&str; 4] = ["failure", "cancelled", "timed_out", "startup_failure"];

/// From `gh run list --json databaseId,workflowName,status,conclusion,headSha` (newest first):
/// the failed runs of `head` (else of the newest commit listed), one per workflow, newest first.
fn pick_failed_runs(runs: &Value, head: Option<&str>) -> Vec<(u64, String)> {
    let Some(arr) = runs.as_array() else {
        return vec![];
    };
    let head = head
        .map(str::to_string)
        .or_else(|| {
            arr.first()
                .and_then(|r| r.get("headSha").and_then(Value::as_str))
                .map(String::from)
        })
        .unwrap_or_default();
    let mut seen: Vec<String> = vec![];
    let mut out = vec![];
    for r in arr {
        if r.get("headSha").and_then(Value::as_str) != Some(head.as_str()) {
            continue;
        }
        let workflow = r
            .get("workflowName")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_string();
        if seen.contains(&workflow) {
            // An older run of a workflow already rerun or newer; skip it.
            continue;
        }
        seen.push(workflow.clone());
        let conclusion = r
            .get("conclusion")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_ascii_lowercase();
        if RERUNNABLE.contains(&conclusion.as_str())
            && let Some(id) = r.get("databaseId").and_then(Value::as_u64)
        {
            out.push((id, workflow));
        }
    }
    out
}

/// Run id given as a number or a string of digits.
fn run_id_arg(args: &Value) -> Result<Option<u64>, String> {
    match args.get("run_id").or_else(|| args.get("runId")) {
        None | Some(Value::Null) => Ok(None),
        Some(v) => u64_arg(&json!({ "id": v }), &["id"])
            .map(Some)
            .ok_or_else(|| "run_id must be a number".into()),
    }
}

async fn ci_rerun(rt: &Arc<FondationRuntime>, args: &Value) -> Result<Value, String> {
    let failed_only = args
        .get("failed_only")
        .and_then(Value::as_bool)
        .unwrap_or(true);
    let pr = pr_ref(args).ok();
    let repo = pr.as_ref().and_then(|p| p.repo.clone());
    let cwd = match &pr {
        Some(p) => gh_cwd(rt, args, p)?,
        None => project_root(rt, args)?,
    };
    let rerun_args = |id: u64| {
        let mut a = vec!["run".to_string(), "rerun".into(), id.to_string()];
        if failed_only {
            a.push("--failed".into());
        }
        with_repo(a, repo.as_ref())
    };
    if let Some(id) = run_id_arg(args)? {
        gh(cwd, rerun_args(id), 60).await?;
        return Ok(json!({ "rerun": [{ "run_id": id }], "failed_only": failed_only }));
    }
    // Branch and head commit: the pull request's, else the folder's current branch.
    let (branch, head) = if let Some(p) = &pr {
        let raw = gh(
            cwd.clone(),
            with_repo(
                vec![
                    "pr".into(),
                    "view".into(),
                    p.number.to_string(),
                    "--json".into(),
                    "headRefName,headRefOid".into(),
                ],
                repo.as_ref(),
            ),
            60,
        )
        .await?;
        let v: Value = serde_json::from_str(&raw).map_err(|e| e.to_string())?;
        (
            v.get("headRefName")
                .and_then(Value::as_str)
                .unwrap_or_default()
                .to_string(),
            v.get("headRefOid")
                .and_then(Value::as_str)
                .map(String::from),
        )
    } else {
        let c = cwd.clone();
        let out = tokio::task::spawn_blocking(move || {
            fondation_git::git_command(&c)
                .args(["rev-parse", "--abbrev-ref", "HEAD"])
                .output()
        })
        .await
        .map_err(|e| e.to_string())?
        .map_err(|e| e.to_string())?;
        let b = String::from_utf8_lossy(&out.stdout).trim().to_string();
        if !out.status.success() || b.is_empty() || b == "HEAD" {
            return Err("no current branch: pass run_id, number or url".into());
        }
        (b, None)
    };
    if branch.is_empty() {
        return Err("could not read the pull request's branch".into());
    }
    let raw = gh(
        cwd.clone(),
        with_repo(
            vec![
                "run".into(),
                "list".into(),
                format!("--branch={branch}"),
                "--limit=40".into(),
                "--json".into(),
                "databaseId,workflowName,status,conclusion,headSha".into(),
            ],
            repo.as_ref(),
        ),
        60,
    )
    .await?;
    let runs: Value = serde_json::from_str(&raw).map_err(|e| e.to_string())?;
    let failed = pick_failed_runs(&runs, head.as_deref());
    if failed.is_empty() {
        return Ok(json!({
            "rerun": [],
            "branch": branch,
            "message": "No failed workflow run on the latest commit; nothing was rerun.",
        }));
    }
    let mut done = vec![];
    for (id, workflow) in failed {
        if let Err(e) = gh(cwd.clone(), rerun_args(id), 60).await {
            return Err(if done.is_empty() {
                format!("could not rerun {workflow} ({id}): {e}")
            } else {
                format!("reran {done:?} but could not rerun {workflow} ({id}): {e}")
            });
        }
        done.push(json!({ "run_id": id, "workflow": workflow }));
    }
    Ok(json!({ "rerun": done, "branch": branch, "failed_only": failed_only }))
}

// ── Review guides ──

/// Project id of the guide cache key: `project_id`, the thread's project, or the only project.
fn guide_project(rt: &FondationRuntime, args: &Value) -> Result<String, String> {
    if let Some(pid) = str_arg(args, &["project_id"]) {
        return Ok(pid.to_string());
    }
    let st = rt
        .store
        .load_orchestrator_state()
        .map_err(|e| e.to_string())?;
    if let Some(tid) = str_arg(args, &["thread_id"])
        && let Some(t) = st.threads.get(tid)
    {
        return Ok(t.project_id.clone());
    }
    let mut ids = st
        .projects
        .keys()
        .filter(|p| !fondation_bots::guard::is_bot_project(p));
    match (ids.next(), ids.next()) {
        (Some(p), None) => Ok(p.clone()),
        (None, _) => Err("no project registered".into()),
        _ => Err("several projects: pass project_id or thread_id".into()),
    }
}

/// Current head commit of the pull request (`headRefOid`), or `None` when `gh` cannot say.
async fn current_head(rt: &Arc<FondationRuntime>, pid: &str, number: u64) -> Option<String> {
    let root = rt.resolve_project_root(pid).filter(|p| p.is_dir())?;
    let git = Arc::clone(&rt.git);
    let job = tokio::task::spawn_blocking(move || git.get_pull_request(&root, number).ok());
    tokio::time::timeout(Duration::from_secs(60), job)
        .await
        .ok()
        .and_then(|r| r.ok())
        .flatten()
        .and_then(|d| d.head_sha)
}

async fn read_pull_request_guide(
    rt: &Arc<FondationRuntime>,
    args: &Value,
) -> Result<Value, String> {
    let pr = pr_ref(args)?;
    let pid = guide_project(rt, args)?;
    let enabled = crate::review_guide::load_settings(rt.store.data_dir()).enabled;
    let head = current_head(rt, &pid, pr.number).await;
    let k = crate::review_guide::key(&pid, pr.number);
    let r = crate::review_guide::result_for(rt, &k, head.clone(), enabled);
    let stale = match (&r.guide, &head) {
        (Some(g), Some(h)) => Some(g.head_sha != *h),
        _ => None,
    };
    let mut v = serde_json::to_value(&r).map_err(|e| e.to_string())?;
    v["project_id"] = json!(pid);
    v["number"] = json!(pr.number);
    v["stale"] = json!(stale);
    Ok(v)
}

/// One guide of a write call: `{ number | url, stops, head_sha? }`.
#[derive(Debug)]
struct GuideInput {
    number: u64,
    head_sha: Option<String>,
    stops: Vec<crate::review_guide::GuideStop>,
}

/// `guides: [...]`, or a single guide at the top level. Stops are checked and cleaned with the
/// same rules as a generated guide (`review_guide::parse_answer`).
fn guide_inputs(args: &Value) -> Result<Vec<GuideInput>, String> {
    let items: Vec<&Value> = match args.get("guides").and_then(Value::as_array) {
        Some(arr) => arr.iter().collect(),
        None => vec![args],
    };
    if items.is_empty() {
        return Err("missing guides".into());
    }
    items
        .into_iter()
        .map(|g| {
            let pr = pr_ref(g)?;
            let stops = g
                .get("stops")
                .or_else(|| g.pointer("/guide/stops"))
                .filter(|s| s.is_array())
                .ok_or_else(|| format!("missing stops for #{}", pr.number))?;
            let text = json!({ "stops": stops }).to_string();
            let stops = crate::review_guide::parse_answer(&text)
                .map_err(|e| format!("#{}: {e}", pr.number))?;
            Ok(GuideInput {
                number: pr.number,
                head_sha: str_arg(g, &["head_sha"]).map(String::from),
                stops,
            })
        })
        .collect()
}

async fn write_pull_request_guides(
    rt: &Arc<FondationRuntime>,
    args: &Value,
) -> Result<Value, String> {
    use crate::review_guide::{ModelSelection, ReviewGuide};
    let inputs = guide_inputs(args)?;
    let pid = guide_project(rt, args)?;
    // The guide records who wrote it: the calling thread's provider and model when known.
    let (instance_id, model) = str_arg(args, &["thread_id"])
        .and_then(|tid| {
            let st = rt.store.load_orchestrator_state().ok()?;
            let t = st.threads.get(tid)?;
            Some((
                t.provider_instance_id.clone(),
                t.model_id.clone().unwrap_or_default(),
            ))
        })
        .unwrap_or_else(|| ("agent".into(), String::new()));
    let mut saved = vec![];
    for g in inputs {
        let head = match g.head_sha {
            Some(h) => h,
            None => current_head(rt, &pid, g.number).await.ok_or_else(|| {
                format!(
                    "could not read the head commit of #{}: pass head_sha",
                    g.number
                )
            })?,
        };
        let k = crate::review_guide::key(&pid, g.number);
        let mut cached = crate::review_guide::load_cached(rt, &k);
        let guide = ReviewGuide {
            head_sha: head.clone(),
            generated_at: chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Millis, true),
            model_selection: ModelSelection {
                instance_id: instance_id.clone(),
                model: model.clone(),
            },
            stops: g.stops,
        };
        cached.guide = Some(guide.clone());
        cached.failed = None;
        crate::review_guide::save_cached(rt, &k, &cached);
        // `save_cached` does not report errors: read the file back before claiming success.
        if crate::review_guide::load_cached(rt, &k).guide.as_ref() != Some(&guide) {
            return Err(format!(
                "could not save the guide of #{} (saved so far: {saved:?})",
                g.number
            ));
        }
        saved.push(json!({ "number": g.number, "head_sha": head, "stops": guide.stops.len() }));
    }
    let enabled = crate::review_guide::load_settings(rt.store.data_dir()).enabled;
    Ok(json!({
        "saved": saved,
        "project_id": pid,
        // Clients show guides only when review guides are on in Settings.
        "review_guides_enabled": enabled,
    }))
}

// ── Watches ──

/// "Watch for changes" on a pull request, for agents.
///
/// The apps already store a watch flag per thread and pull request (`thread_links`), but nothing
/// in the daemon acted on it. This module adds the smallest real delivery: each watch made here
/// is a KV entry (`mcp_pr_watch:<thread>:<url>`) holding the last state read from GitHub. A
/// poller reads every watched pull request every [`watch::POLL`] and queues a message to the
/// thread when CI finishes (passing or failing), the review decision changes, a new review lands
/// or the pull request merges or closes. A merged or closed pull request ends its watch, and so
/// does "Stop watching" in the apps (the shared flag is checked on each sweep) or a deleted
/// thread. The poller starts on the first pull request tool call after the daemon starts.
pub(crate) mod watch {
    use std::path::PathBuf;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::{Arc, Weak};
    use std::time::Duration;

    use fondation_protocol::{CommandEnvelope, OrchestrationCommand, QueuedSender};
    use serde::{Deserialize, Serialize};
    use serde_json::{Value, json};

    use super::{PrRef, gh, gh_cwd, pr_ref, str_arg, with_repo};
    use crate::FondationRuntime;
    use crate::thread_links::{branch_watch_key, branch_watched, watch_key};

    pub(super) const POLL: Duration = Duration::from_secs(120);
    const PREFIX: &str = "mcp_pr_watch:";

    pub(super) fn entry_key(thread_id: &str, url: &str) -> String {
        format!("{PREFIX}{thread_id}:{url}")
    }

    /// What a sweep compares.
    #[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
    pub(super) struct Snapshot {
        /// OPEN | MERGED | CLOSED
        pub state: String,
        pub review_decision: Option<String>,
        /// none | pending | passing | failing
        pub ci: String,
        pub failed_checks: Vec<String>,
        /// `author:STATE:submittedAt` of the latest review of each reviewer.
        pub reviews: Vec<String>,
    }

    #[derive(Debug, Clone, Serialize, Deserialize)]
    pub(super) struct Entry {
        pub thread_id: String,
        pub url: String,
        pub root: String,
        pub snapshot: Snapshot,
        pub since_ms: i64,
    }

    pub(super) const VIEW_FIELDS: &str = "url,state,reviewDecision,statusCheckRollup,latestReviews";

    /// Snapshot from `gh pr view --json VIEW_FIELDS`.
    pub(super) fn parse_snapshot(v: &Value) -> Snapshot {
        let s = |v: &Value, k: &str| {
            v.get(k)
                .and_then(Value::as_str)
                .unwrap_or_default()
                .to_ascii_uppercase()
        };
        let (mut pending, mut failed, mut total) = (false, vec![], 0);
        for c in v
            .get("statusCheckRollup")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
        {
            total += 1;
            let name = c
                .get("name")
                .or_else(|| c.get("context"))
                .and_then(Value::as_str)
                .unwrap_or("check")
                .to_string();
            // CheckRun: status + conclusion. StatusContext: state.
            let (done, verdict) = if c.get("status").is_some() {
                (s(c, "status") == "COMPLETED", s(c, "conclusion"))
            } else {
                let st = s(c, "state");
                (!matches!(st.as_str(), "PENDING" | "EXPECTED" | ""), st)
            };
            if !done {
                pending = true;
            } else if matches!(
                verdict.as_str(),
                "FAILURE"
                    | "ERROR"
                    | "TIMED_OUT"
                    | "CANCELLED"
                    | "STARTUP_FAILURE"
                    | "ACTION_REQUIRED"
            ) {
                failed.push(name);
            }
        }
        failed.sort();
        failed.dedup();
        let ci = if total == 0 {
            "none"
        } else if pending {
            "pending"
        } else if failed.is_empty() {
            "passing"
        } else {
            "failing"
        };
        let mut reviews: Vec<String> = v
            .get("latestReviews")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .map(|r| {
                format!(
                    "{}:{}:{}",
                    r.pointer("/author/login")
                        .and_then(Value::as_str)
                        .unwrap_or("someone"),
                    s(r, "state"),
                    r.get("submittedAt")
                        .and_then(Value::as_str)
                        .unwrap_or_default()
                )
            })
            .collect();
        reviews.sort();
        Snapshot {
            state: s(v, "state"),
            review_decision: Some(s(v, "reviewDecision")).filter(|d| !d.is_empty()),
            ci: ci.into(),
            failed_checks: if pending { vec![] } else { failed },
            reviews,
        }
    }

    /// Lines worth telling the thread, from `old` to `new`. A CI run in progress says nothing;
    /// its end does.
    pub(super) fn changes(old: &Snapshot, new: &Snapshot) -> Vec<String> {
        let mut out = vec![];
        if new.state != old.state && !new.state.is_empty() {
            out.push(format!(
                "The pull request is now {}.",
                new.state.to_lowercase()
            ));
        }
        let ci_moved = new.ci != old.ci || new.failed_checks != old.failed_checks;
        match new.ci.as_str() {
            "passing" if ci_moved => out.push("CI passed.".into()),
            "failing" if ci_moved => {
                out.push(format!("CI failed: {}.", new.failed_checks.join(", ")))
            }
            _ => {}
        }
        if new.review_decision != old.review_decision
            && let Some(d) = &new.review_decision
        {
            out.push(format!(
                "Review decision: {}.",
                d.to_lowercase().replace('_', " ")
            ));
        }
        for r in new.reviews.iter().filter(|r| !old.reviews.contains(r)) {
            let mut parts = r.splitn(3, ':');
            let who = parts.next().unwrap_or("someone");
            let state = parts.next().unwrap_or("").to_lowercase().replace('_', " ");
            out.push(format!("New review from {who}: {state}."));
        }
        out
    }

    pub(super) fn message(url: &str, lines: &[String]) -> String {
        let mut m = format!("Watched pull request {url} changed:\n");
        for l in lines {
            m.push_str("- ");
            m.push_str(l);
            m.push('\n');
        }
        m.push_str("Use pull_request_read or ci_logs for details.");
        m
    }

    fn is_terminal(s: &Snapshot) -> bool {
        matches!(s.state.as_str(), "MERGED" | "CLOSED")
    }

    async fn read(root: PathBuf, selector: String, pr: Option<&PrRef>) -> Result<Value, String> {
        let args = with_repo(
            vec![
                "pr".into(),
                "view".into(),
                selector,
                "--json".into(),
                VIEW_FIELDS.into(),
            ],
            pr.and_then(|p| p.repo.as_ref()),
        );
        let raw = gh(root, args, 60).await?;
        serde_json::from_str(&raw).map_err(|e| e.to_string())
    }

    /// The shared "Watch for changes" flag, the way `thread_links::api_watch` stores it: on the
    /// link when the pull request is linked to the thread, else in the thread's branch list.
    fn linked(rt: &FondationRuntime, tid: &str, url: &str) -> bool {
        rt.store
            .list_external_links(tid, "pr")
            .unwrap_or_default()
            .iter()
            .any(|u| u == url)
    }

    fn set_flag(rt: &FondationRuntime, tid: &str, url: &str, on: bool) -> Result<(), String> {
        let now = crate::now_ms();
        if linked(rt, tid, url) {
            let k = watch_key(tid, url);
            if on {
                rt.store.put_kv(&k, &json!(true), now)
            } else {
                rt.store.delete_kv(&k)
            }
            .map_err(|e| e.to_string())
        } else {
            let mut list = branch_watched(rt, tid);
            let had = list.iter().any(|u| u == url);
            if had == on {
                return Ok(());
            }
            list.retain(|u| u != url);
            if on {
                list.push(url.to_string());
            }
            rt.store
                .put_kv(&branch_watch_key(tid), &json!(list), now)
                .map_err(|e| e.to_string())
        }
    }

    fn flag_on(rt: &FondationRuntime, tid: &str, url: &str) -> bool {
        if linked(rt, tid, url) {
            rt.store
                .get_kv(&watch_key(tid, url))
                .ok()
                .flatten()
                .is_some()
        } else {
            branch_watched(rt, tid).iter().any(|u| u == url)
        }
    }

    fn thread_arg(args: &Value) -> Result<String, String> {
        str_arg(args, &["thread_id"])
            .map(String::from)
            .ok_or_else(|| "missing thread_id (the thread to notify)".into())
    }

    pub(super) async fn watch(rt: &Arc<FondationRuntime>, args: &Value) -> Result<Value, String> {
        let tid = thread_arg(args)?;
        let exists = rt
            .store
            .load_orchestrator_state()
            .map_err(|e| e.to_string())?
            .threads
            .contains_key(&tid);
        if !exists {
            return Err(format!("unknown thread: {tid}"));
        }
        let pr = pr_ref(args)?;
        let root = gh_cwd(rt, args, &pr)?;
        let v = read(root.clone(), pr.number.to_string(), Some(&pr)).await?;
        let url = v
            .get("url")
            .and_then(Value::as_str)
            .filter(|u| !u.is_empty())
            .ok_or("gh did not return the pull request URL")?
            .to_string();
        let snapshot = parse_snapshot(&v);
        if is_terminal(&snapshot) {
            return Err(format!(
                "{url} is already {}; there is nothing to watch",
                snapshot.state.to_lowercase()
            ));
        }
        let entry = Entry {
            thread_id: tid.clone(),
            url: url.clone(),
            root: root.to_string_lossy().into_owned(),
            snapshot: snapshot.clone(),
            since_ms: crate::now_ms(),
        };
        rt.store
            .put_kv(
                &entry_key(&tid, &url),
                &serde_json::to_value(&entry).map_err(|e| e.to_string())?,
                crate::now_ms(),
            )
            .map_err(|e| e.to_string())?;
        if let Err(e) = set_flag(rt, &tid, &url, true) {
            let _ = rt.store.delete_kv(&entry_key(&tid, &url));
            return Err(e);
        }
        ensure_poller(rt);
        Ok(json!({
            "watching": true,
            "thread_id": tid,
            "url": url,
            "current": snapshot,
            "poll_interval_seconds": POLL.as_secs(),
            "delivery": "a message is queued to this thread when CI finishes, the review decision changes, a review lands, or the pull request merges or closes",
        }))
    }

    pub(super) async fn unwatch(rt: &Arc<FondationRuntime>, args: &Value) -> Result<Value, String> {
        let tid = thread_arg(args)?;
        let pr = pr_ref(args)?;
        // The watch is keyed by the canonical URL: find it among this thread's watches first.
        let mine: Vec<Entry> = rt
            .store
            .list_kv_prefix(&format!("{PREFIX}{tid}:"))
            .map_err(|e| e.to_string())?
            .into_iter()
            .filter_map(|(_, v)| serde_json::from_value(v).ok())
            .collect();
        let given = str_arg(args, &["url", "pr_url"]).map(|u| u.trim_end_matches('/').to_string());
        let matches: Vec<&Entry> = mine
            .iter()
            .filter(|e| match &given {
                Some(u) => e.url.trim_end_matches('/') == u,
                None => crate::thread_links::link_number(&e.url) == Some(pr.number),
            })
            .collect();
        let url = match (matches.as_slice(), &given) {
            ([e], _) => e.url.clone(),
            ([], Some(u)) => u.clone(),
            _ => {
                let root = gh_cwd(rt, args, &pr)?;
                let v = read(root, pr.number.to_string(), Some(&pr)).await?;
                v.get("url")
                    .and_then(Value::as_str)
                    .ok_or("gh did not return the pull request URL")?
                    .to_string()
            }
        };
        let had_entry = rt
            .store
            .get_kv(&entry_key(&tid, &url))
            .ok()
            .flatten()
            .is_some();
        let had_flag = flag_on(rt, &tid, &url);
        rt.store
            .delete_kv(&entry_key(&tid, &url))
            .map_err(|e| e.to_string())?;
        set_flag(rt, &tid, &url, false)?;
        Ok(json!({
            "watching": false,
            "was_watching": had_entry || had_flag,
            "thread_id": tid,
            "url": url,
        }))
    }

    static RUNNING: AtomicBool = AtomicBool::new(false);

    /// Starts the poller once per daemon (no-op when it runs, or outside a tokio runtime).
    pub(crate) fn ensure_poller(rt: &Arc<FondationRuntime>) {
        if tokio::runtime::Handle::try_current().is_err() {
            return;
        }
        if RUNNING
            .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
            .is_err()
        {
            return;
        }
        let weak: Weak<FondationRuntime> = Arc::downgrade(rt);
        tokio::spawn(async move {
            loop {
                tokio::time::sleep(POLL).await;
                let Some(rt) = weak.upgrade() else { break };
                if !sweep(&rt).await {
                    // No watch left: stop, unless one was added meanwhile.
                    RUNNING.store(false, Ordering::SeqCst);
                    let again = rt
                        .store
                        .list_kv_prefix(PREFIX)
                        .map(|l| !l.is_empty())
                        .unwrap_or(false);
                    if !again
                        || RUNNING
                            .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
                            .is_err()
                    {
                        return;
                    }
                }
            }
            RUNNING.store(false, Ordering::SeqCst);
        });
    }

    /// One pass over every watch; `false` when none is left.
    async fn sweep(rt: &Arc<FondationRuntime>) -> bool {
        let entries: Vec<(String, Entry)> = rt
            .store
            .list_kv_prefix(PREFIX)
            .unwrap_or_default()
            .into_iter()
            .filter_map(|(k, v)| Some((k, serde_json::from_value(v).ok()?)))
            .collect();
        if entries.is_empty() {
            return false;
        }
        let state = match rt.store.load_orchestrator_state() {
            Ok(st) => st,
            Err(_) => return true,
        };
        let threads = &state.threads;
        for (key, mut e) in entries {
            // Gone thread, or "Stop watching" in the apps: the watch ends.
            if !threads.contains_key(&e.thread_id) || !flag_on(rt, &e.thread_id, &e.url) {
                let _ = rt.store.delete_kv(&key);
                continue;
            }
            let root = PathBuf::from(&e.root);
            let root = if root.is_dir() {
                root
            } else {
                std::env::temp_dir()
            };
            // A URL selector names its repository, so any folder works.
            let Ok(v) = read(root, e.url.clone(), None).await else {
                continue;
            };
            let new = parse_snapshot(&v);
            let lines = changes(&e.snapshot, &new);
            if !lines.is_empty() {
                let run_id = format!("run_{}", uuid::Uuid::now_v7().simple());
                let sent = rt.dispatch(CommandEnvelope {
                    idempotency_key: format!("prwatch_{run_id}"),
                    command: OrchestrationCommand::QueueTurn {
                        choices: Default::default(),
                        thread_id: e.thread_id.clone(),
                        run_id,
                        text: message(&e.url, &lines),
                        attachments: vec![],
                        sender: Some(QueuedSender {
                            attribution: "app".into(),
                            label: None,
                            thread_id: None,
                            task_id: None,
                        }),
                    },
                });
                if let Err(err) = sent {
                    // Keep the old snapshot so the next sweep tries again.
                    tracing::warn!(url = %e.url, "pull request watch could not notify: {err}");
                    continue;
                }
            }
            if is_terminal(&new) {
                let _ = rt.store.delete_kv(&key);
                let _ = set_flag(rt, &e.thread_id, &e.url, false);
                continue;
            }
            if new != e.snapshot {
                e.snapshot = new;
                if let Ok(v) = serde_json::to_value(&e) {
                    let _ = rt.store.put_kv(&key, &v, crate::now_ms());
                }
            }
        }
        true
    }
}

#[cfg(test)]
mod tests;
