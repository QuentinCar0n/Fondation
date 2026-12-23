//! Issue MCP tools (`issues` toolkit) beyond `list_issues` and `create_issue`.
//! Dispatched from `mcp_bridge.rs`; `handles` lists exactly the tools `call_tool` runs.
//!
//! Every tool runs the GitHub CLI through `fondation_git::forge::run_gh` (same token and PATH
//! handling as the Activity issue routes), in the project folder resolved the same way the
//! bridge resolves it for `create_issue` (`root_path`, `project_id`, `thread_id`, first project).
//! A `repo` slug or an issue `url` adds `--repo`, so an issue of another repository works too.

use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use fondation_git::forge::{GhAction, issue_view_args, parse_issue_detail, run_gh};
use serde_json::{Value, json};

use crate::FondationRuntime;

/// Reads are bounded like the Activity `gh_read` helper.
const READ_TIMEOUT: Duration = Duration::from_secs(60);
/// Writes get the same bound as the Activity issue actions.
const WRITE_TIMEOUT: Duration = Duration::from_secs(180);

pub fn handles(tool: &str) -> bool {
    matches!(tool, "read_issue" | "comment_on_issue" | "set_issue_state")
}

pub async fn call_tool(
    rt: &Arc<FondationRuntime>,
    tool: &str,
    args: &Value,
) -> Result<Value, String> {
    match tool {
        "read_issue" => {
            let target = IssueTarget::from_args(args)?;
            let root = resolve_root(rt, args, target.repo.is_some())?;
            let gh_args = target.with_repo(issue_view_args(target.number));
            let raw = run_blocking(READ_TIMEOUT, move |gh| {
                run_gh(&gh, &root, &gh_args).map_err(|e| e.to_string())
            })
            .await?;
            let v: Value = serde_json::from_str(&raw)
                .map_err(|e| format!("unexpected gh issue view output: {e}"))?;
            let detail = parse_issue_detail(&v);
            serde_json::to_value(detail).map_err(|e| e.to_string())
        }
        "comment_on_issue" => {
            let target = IssueTarget::from_args(args)?;
            let body = comment_body(args)?;
            let internal = args
                .get("internal")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            let action = GhAction::IssueComment {
                number: target.number,
                body,
                internal,
            };
            let out = run_action(rt, args, &target, action).await?;
            // `gh issue comment` prints the new comment URL.
            Ok(json!({
                "commented": true,
                "number": target.number,
                "url": out,
            }))
        }
        "set_issue_state" => {
            let target = IssueTarget::from_args(args)?;
            let wanted = parse_state(args)?;
            let reason = parse_reason(args)?;
            let action = match wanted {
                IssueState::Open => {
                    if reason.is_some() {
                        return Err("reason only applies when closing an issue".into());
                    }
                    GhAction::IssueReopen {
                        number: target.number,
                    }
                }
                IssueState::Closed => GhAction::IssueClose {
                    number: target.number,
                    reason: reason.clone(),
                },
            };
            let out = run_action(rt, args, &target, action).await?;
            Ok(json!({
                "number": target.number,
                "state": wanted.as_str(),
                "reason": reason,
                "output": out,
            }))
        }
        _ => Err(format!("not_implemented: {tool}")),
    }
}

/// Builds the gh arguments of a write action, runs them, and drops the cached issue lists.
async fn run_action(
    rt: &Arc<FondationRuntime>,
    args: &Value,
    target: &IssueTarget,
    action: GhAction,
) -> Result<String, String> {
    let gh_args = target.with_repo(action.args().map_err(|e| e.to_string())?);
    let root = resolve_root(rt, args, target.repo.is_some())?;
    let result = run_blocking(WRITE_TIMEOUT, move |gh| {
        run_gh(&gh, &root, &gh_args).map_err(|e| e.to_string())
    })
    .await;
    // A write was made (or attempted): cached lists are no longer trustworthy.
    crate::mobile_pr::invalidate_lists(rt);
    result.map(|out| out.trim().to_string())
}

/// Finds `gh`, then runs `f` off the async runtime within `limit`.
async fn run_blocking<F>(limit: Duration, f: F) -> Result<String, String>
where
    F: FnOnce(PathBuf) -> Result<String, String> + Send + 'static,
{
    let gh = crate::activity::gh_program().map_err(|(_, msg)| msg)?;
    tokio::time::timeout(limit, tokio::task::spawn_blocking(move || f(gh)))
        .await
        .map_err(|_| "gh timed out".to_string())?
        .map_err(|e| e.to_string())?
}

/// Same order as `RuntimeMcpBridge::resolve_project_root`. With an explicit repository the
/// folder only serves as working directory, so a machine without projects still works.
fn resolve_root(rt: &FondationRuntime, args: &Value, has_repo: bool) -> Result<PathBuf, String> {
    if let Some(p) = args.get("root_path").and_then(Value::as_str) {
        return crate::mcp_bridge::given_root(rt, p);
    }
    let st = rt
        .store
        .load_orchestrator_state()
        .map_err(|e| e.to_string())?;
    if let Some(pid) = args.get("project_id").and_then(Value::as_str) {
        if let Some(proj) = st.projects.get(pid) {
            return Ok(PathBuf::from(&proj.root_path));
        }
        if !has_repo {
            return Err(format!("unknown project: {pid}"));
        }
    }
    if let Some(tid) = args.get("thread_id").and_then(Value::as_str)
        && let Some(cwd) = rt.resolve_thread_cwd(tid)
    {
        return Ok(cwd);
    }
    if let Some(p) = st.projects.values().next() {
        return Ok(PathBuf::from(&p.root_path));
    }
    if has_repo {
        return Ok(std::env::temp_dir());
    }
    Err("no project registered".to_string())
}

/// Which issue a call is about: its number and, when given, its repository.
#[derive(Debug, Clone, PartialEq, Eq)]
struct IssueTarget {
    number: u64,
    /// `OWNER/REPO` or `HOST/OWNER/REPO`, passed to gh as `--repo`.
    repo: Option<String>,
}

impl IssueTarget {
    fn from_args(args: &Value) -> Result<Self, String> {
        let from_url = match args.get("url").and_then(Value::as_str) {
            Some(u) if !u.trim().is_empty() => Some(parse_issue_url(u)?),
            _ => None,
        };
        let number = ["number", "issue_number", "issueNumber"]
            .iter()
            .find_map(|k| args.get(*k).filter(|v| !v.is_null()))
            .map(parse_number)
            .transpose()?;
        let repo = ["repo", "repository"]
            .iter()
            .find_map(|k| args.get(*k).and_then(Value::as_str))
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(validate_repo)
            .transpose()?;
        let (number, repo) = match (from_url, number) {
            (Some(u), Some(n)) if u.number != n => {
                return Err(format!(
                    "number {n} does not match the issue url (#{})",
                    u.number
                ));
            }
            (Some(u), _) => (u.number, repo.or(u.repo)),
            (None, Some(n)) => (n, repo),
            (None, None) => return Err("missing number (or issue url)".into()),
        };
        Ok(Self { number, repo })
    }

    fn with_repo(&self, mut args: Vec<String>) -> Vec<String> {
        if let Some(r) = &self.repo {
            args.push(format!("--repo={r}"));
        }
        args
    }
}

fn parse_number(v: &Value) -> Result<u64, String> {
    let n = match v {
        Value::Number(n) => n.as_u64(),
        Value::String(s) => s.trim().trim_start_matches('#').parse::<u64>().ok(),
        _ => None,
    };
    n.filter(|n| *n > 0)
        .ok_or_else(|| format!("invalid issue number: {v}"))
}

/// `https://github.com/OWNER/REPO/issues/N` (query, fragment and trailing parts ignored).
fn parse_issue_url(url: &str) -> Result<IssueTarget, String> {
    let bad = || format!("not an issue url: {url}");
    let rest = url
        .trim()
        .strip_prefix("https://")
        .or_else(|| url.trim().strip_prefix("http://"))
        .ok_or_else(bad)?;
    let rest = rest.split(['?', '#']).next().unwrap_or_default();
    let parts: Vec<&str> = rest.split('/').filter(|p| !p.is_empty()).collect();
    let [host, owner, name, kind, num, ..] = parts.as_slice() else {
        return Err(bad());
    };
    if *kind != "issues" {
        return Err(bad());
    }
    let number = num.parse::<u64>().ok().filter(|n| *n > 0).ok_or_else(bad)?;
    let slug =
        if host.eq_ignore_ascii_case("github.com") || host.eq_ignore_ascii_case("www.github.com") {
            format!("{owner}/{name}")
        } else {
            format!("{host}/{owner}/{name}")
        };
    Ok(IssueTarget {
        number,
        repo: Some(validate_repo(&slug)?),
    })
}

/// Accepts `OWNER/REPO` or `HOST/OWNER/REPO` with safe characters only (no flag injection).
fn validate_repo(slug: &str) -> Result<String, String> {
    let slug = slug.trim().trim_end_matches(".git");
    let parts: Vec<&str> = slug.split('/').collect();
    let ok = (2..=3).contains(&parts.len())
        && parts.iter().all(|p| {
            !p.is_empty()
                && !p.starts_with('-')
                && *p != "."
                && *p != ".."
                && p.chars()
                    .all(|c| c.is_ascii_alphanumeric() || "-_.".contains(c))
        });
    if ok {
        Ok(slug.to_string())
    } else {
        Err(format!("invalid repo (expected OWNER/REPO): {slug}"))
    }
}

fn comment_body(args: &Value) -> Result<String, String> {
    ["body", "comment", "text"]
        .iter()
        .find_map(|k| args.get(*k).and_then(Value::as_str))
        .filter(|b| !b.trim().is_empty())
        .map(String::from)
        .ok_or_else(|| "missing body".to_string())
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum IssueState {
    Open,
    Closed,
}

impl IssueState {
    fn as_str(self) -> &'static str {
        match self {
            Self::Open => "open",
            Self::Closed => "closed",
        }
    }
}

fn parse_state(args: &Value) -> Result<IssueState, String> {
    let raw = args
        .get("state")
        .and_then(Value::as_str)
        .ok_or_else(|| "missing state (open or closed)".to_string())?;
    match raw.trim().to_ascii_lowercase().as_str() {
        "open" | "opened" | "reopen" | "reopened" => Ok(IssueState::Open),
        "closed" | "close" => Ok(IssueState::Closed),
        other => Err(format!("invalid state: {other} (expected open or closed)")),
    }
}

/// Maps the close reason to the values `gh issue close --reason` accepts.
fn parse_reason(args: &Value) -> Result<Option<String>, String> {
    let Some(raw) = ["reason", "state_reason", "stateReason"]
        .iter()
        .find_map(|k| args.get(*k).and_then(Value::as_str))
    else {
        return Ok(None);
    };
    let norm = raw.trim().to_ascii_lowercase().replace(['_', '-'], " ");
    match norm.as_str() {
        "" => Ok(None),
        "completed" | "complete" | "done" => Ok(Some("completed".into())),
        "not planned" | "notplanned" | "wontfix" | "won't fix" => Ok(Some("not planned".into())),
        _ => Err(format!(
            "invalid reason: {raw} (expected completed or not_planned)"
        )),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn target(v: Value) -> Result<IssueTarget, String> {
        IssueTarget::from_args(&v)
    }

    #[test]
    fn number_aliases_and_forms() {
        assert_eq!(target(json!({"number": 7})).unwrap().number, 7);
        assert_eq!(target(json!({"issue_number": "12"})).unwrap().number, 12);
        assert_eq!(target(json!({"issueNumber": "#3"})).unwrap().number, 3);
        assert!(target(json!({})).is_err());
        assert!(target(json!({"number": 0})).is_err());
        assert!(target(json!({"number": "abc"})).is_err());
    }

    #[test]
    fn url_gives_number_and_repo() {
        let t =
            target(json!({"url": "https://github.com/acme/app/issues/42#issuecomment-1"})).unwrap();
        assert_eq!(
            t,
            IssueTarget {
                number: 42,
                repo: Some("acme/app".into())
            }
        );
        let t = target(json!({"url": "https://ghe.corp.io/acme/app/issues/5"})).unwrap();
        assert_eq!(t.repo.as_deref(), Some("ghe.corp.io/acme/app"));
        assert!(target(json!({"url": "https://github.com/acme/app/pull/42"})).is_err());
        assert!(target(json!({"url": "github.com/acme/app/issues/42"})).is_err());
        // A number that contradicts the url is refused.
        assert!(target(json!({"url": "https://github.com/a/b/issues/1", "number": 2})).is_err());
        assert!(target(json!({"url": "https://github.com/a/b/issues/1", "number": 1})).is_ok());
    }

    #[test]
    fn explicit_repo_wins_and_is_validated() {
        let t = target(json!({"repo": "acme/app", "number": 1})).unwrap();
        assert_eq!(t.repo.as_deref(), Some("acme/app"));
        assert!(target(json!({"repo": "--evil", "number": 1})).is_err());
        assert!(target(json!({"repo": "acme", "number": 1})).is_err());
        assert!(target(json!({"repo": "a/b c", "number": 1})).is_err());
        assert!(target(json!({"repo": "a/../b", "number": 1})).is_err());
        assert_eq!(validate_repo("acme/app.git").unwrap(), "acme/app");
    }

    #[test]
    fn repo_flag_is_appended() {
        let t = IssueTarget {
            number: 9,
            repo: Some("acme/app".into()),
        };
        assert_eq!(
            t.with_repo(issue_view_args(9)).last().map(String::as_str),
            Some("--repo=acme/app")
        );
        let t = IssueTarget {
            number: 9,
            repo: None,
        };
        assert_eq!(t.with_repo(issue_view_args(9)), issue_view_args(9));
    }

    #[test]
    fn state_and_reason_parsing() {
        assert_eq!(
            parse_state(&json!({"state": "Closed"})).unwrap(),
            IssueState::Closed
        );
        assert_eq!(
            parse_state(&json!({"state": "open"})).unwrap(),
            IssueState::Open
        );
        assert!(parse_state(&json!({"state": "merged"})).is_err());
        assert!(parse_state(&json!({})).is_err());
        assert_eq!(parse_reason(&json!({})).unwrap(), None);
        assert_eq!(
            parse_reason(&json!({"reason": "not_planned"}))
                .unwrap()
                .as_deref(),
            Some("not planned")
        );
        assert_eq!(
            parse_reason(&json!({"reason": "COMPLETED"}))
                .unwrap()
                .as_deref(),
            Some("completed")
        );
        assert!(parse_reason(&json!({"reason": "duplicate"})).is_err());
    }

    #[test]
    fn gh_arguments_for_actions() {
        let t = IssueTarget {
            number: 4,
            repo: Some("acme/app".into()),
        };
        let close = GhAction::IssueClose {
            number: 4,
            reason: Some("not planned".into()),
        };
        assert_eq!(
            t.with_repo(close.args().unwrap()),
            [
                "issue",
                "close",
                "4",
                "--reason=not planned",
                "--repo=acme/app"
            ]
        );
        let reopen = GhAction::IssueReopen { number: 4 };
        assert_eq!(reopen.args().unwrap(), ["issue", "reopen", "4"]);
        let comment = GhAction::IssueComment {
            number: 4,
            body: "hello".into(),
            internal: false,
        };
        assert_eq!(
            comment.args().unwrap(),
            ["issue", "comment", "4", "--body=hello"]
        );
    }

    #[test]
    fn comment_body_is_required() {
        assert_eq!(comment_body(&json!({"body": "hi"})).unwrap(), "hi");
        assert_eq!(comment_body(&json!({"comment": "yo"})).unwrap(), "yo");
        assert!(comment_body(&json!({"body": "   "})).is_err());
        assert!(comment_body(&json!({})).is_err());
    }
}
