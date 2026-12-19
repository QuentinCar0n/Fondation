//! `worktreeLayout` of a project's `t3.json` (T3 `t3ProjectFile.ts`, ProjectWorktreeLayoutSettings).
//!
//! A project tracking several repositories can lay out a worktree thread's folder itself:
//! `worktreeLayout.create` replaces Fondation's own `git worktree add`, `worktreeLayout.remove` takes
//! the folder down. Both run on this machine with the user's permissions, so a command runs only
//! once approved in Settings > Projects, and only while its text is the one approved: an edited
//! command needs approval again. Approvals live in the KV row `worktreeLayout.approved.<project>`
//! (`{"create": "<text>", "remove": "<text>"}`); the managed policy `worktreeLayoutCommands: false`
//! turns them all off.
//!
//! Also here: the submodules mode of a new worktree, from the project override, the environment
//! setting, then the repository's `t3.json` (`worktreeSubmodules`), then `recursive`.

use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::Arc;
use std::time::{Duration, Instant};

use axum::extract::{Path as AxumPath, State};
use axum::http::StatusCode;
use axum::routing::{get, post};
use axum::{Json, Router};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::CoreRuntime;

/// T3: the create command has ten minutes.
pub const CREATE_TIMEOUT: Duration = Duration::from_secs(600);

pub fn worktree_layout_router() -> Router<Arc<CoreRuntime>> {
    Router::new()
        .route("/api/projects/{project_id}/layout-commands", get(api_list))
        .route(
            "/api/projects/{project_id}/layout-commands/approve",
            post(api_approve),
        )
}

pub fn approvals_key(project_id: &str) -> String {
    format!("worktreeLayout.approved.{project_id}")
}

fn read_t3_json(root: &Path) -> Option<Value> {
    let text = std::fs::read_to_string(root.join("t3.json")).ok()?;
    serde_json::from_str(&text).ok()
}

/// Commands the project's `t3.json` declares, as `(kind, command)`, create first.
pub fn declared(root: &Path) -> Vec<(String, String)> {
    let Some(v) = read_t3_json(root) else {
        return vec![];
    };
    let layout = &v["worktreeLayout"];
    ["create", "remove"]
        .into_iter()
        .filter_map(|k| {
            let c = layout[k].as_str()?.trim();
            (!c.is_empty()).then(|| (k.to_string(), c.to_string()))
        })
        .collect()
}

/// `worktreeSubmodules` of the repository's `t3.json`, when valid.
pub fn t3_json_submodules(root: &Path) -> Option<String> {
    let v = read_t3_json(root)?;
    let s = v["worktreeSubmodules"].as_str()?;
    matches!(s, "recursive" | "top-level" | "none").then(|| s.to_string())
}

/// Submodules mode: project override, environment setting, `t3.json`, then `recursive`.
pub fn resolve_submodules(
    kv: impl Fn(&str) -> Option<Value>,
    project_id: Option<&str>,
    root: &Path,
) -> String {
    let as_str = |v: Option<Value>| v.and_then(|v| v.as_str().map(str::to_string));
    project_id
        .and_then(|p| as_str(kv(&format!("settings.project.{p}.worktreeSubmodules"))))
        .or_else(|| as_str(kv("settings.worktreeSubmodules")))
        .or_else(|| t3_json_submodules(root))
        .unwrap_or_else(|| "recursive".into())
}

/// The command of `kind` that may run now: declared, approved with this exact text, policy on.
pub fn runnable(root: &Path, approvals: &Value, kind: &str) -> Option<String> {
    if crate::server::managed_policy::capability_denial(
        crate::server::managed_policy::Capability::WorktreeLayoutCommands,
    )
    .is_some()
    {
        return None;
    }
    let (_, cmd) = declared(root).into_iter().find(|(k, _)| k == kind)?;
    (approvals[kind].as_str() == Some(cmd.as_str())).then_some(cmd)
}

/// Variables T3 gives the layout commands.
pub struct LayoutEnv<'a> {
    pub project_root: &'a Path,
    pub worktree_root: &'a Path,
    pub branch: &'a str,
    pub base: Option<&'a str>,
    pub repositories: &'a [String],
}

/// Runs a layout command in the project folder. Output lines go to `log`. `Err` carries why it failed.
pub fn run(
    cmd: &str,
    env: &LayoutEnv<'_>,
    timeout: Duration,
    mut log: impl FnMut(String),
) -> Result<(), String> {
    log(format!("> {cmd}"));
    let mut child = Command::new("/bin/sh")
        .arg("-c")
        .arg(format!("{cmd} 2>&1"))
        .current_dir(env.project_root)
        .env("T3_PROJECT_ROOT", env.project_root)
        .env("T3_WORKTREE_ROOT", env.worktree_root)
        .env("T3_WORKTREE_PROJECT_PATH", env.worktree_root)
        .env("T3_WORKTREE_BRANCH", env.branch)
        .env("T3_WORKTREE_BASE", env.base.unwrap_or(""))
        .env("T3_WORKTREE_REPOSITORIES", env.repositories.join("\n"))
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|e| e.to_string())?;
    let out = child.stdout.take();
    let reader = std::thread::spawn(move || {
        use std::io::BufRead;
        out.map(|o| {
            std::io::BufReader::new(o)
                .lines()
                .map_while(Result::ok)
                .collect::<Vec<_>>()
        })
        .unwrap_or_default()
    });
    let start = Instant::now();
    let status = loop {
        if let Some(s) = child.try_wait().map_err(|e| e.to_string())? {
            break s;
        }
        if start.elapsed() > timeout {
            let _ = child.kill();
            let _ = child.wait();
            return Err(format!(
                "The worktree layout command ran longer than {} minutes.",
                timeout.as_secs() / 60
            ));
        }
        std::thread::sleep(Duration::from_millis(50));
    };
    for line in reader.join().unwrap_or_default() {
        log(line);
    }
    if status.success() {
        Ok(())
    } else {
        Err(format!(
            "The worktree layout command exited with {}.",
            status.code().map_or("a signal".into(), |c| c.to_string())
        ))
    }
}

#[derive(Debug, Serialize, PartialEq)]
pub struct LayoutCommand {
    pub kind: String,
    pub command: String,
    pub approved: bool,
}

pub fn list(root: &Path, approvals: &Value) -> Vec<LayoutCommand> {
    declared(root)
        .into_iter()
        .map(|(kind, command)| LayoutCommand {
            approved: approvals[&kind].as_str() == Some(command.as_str()),
            kind,
            command,
        })
        .collect()
}

fn approvals(rt: &CoreRuntime, project_id: &str) -> Value {
    rt.store
        .get_kv(&approvals_key(project_id))
        .ok()
        .flatten()
        .unwrap_or_else(|| json!({}))
}

async fn api_list(
    State(rt): State<Arc<CoreRuntime>>,
    AxumPath(project_id): AxumPath<String>,
) -> Result<Json<Value>, (StatusCode, String)> {
    let root = rt
        .resolve_project_root(&project_id)
        .ok_or((StatusCode::NOT_FOUND, "unknown project".into()))?;
    let commands = list(&root, &approvals(&rt, &project_id));
    let denial = crate::server::managed_policy::capability_denial(
        crate::server::managed_policy::Capability::WorktreeLayoutCommands,
    );
    Ok(Json(
        json!({ "commands": commands, "policy_denial": denial }),
    ))
}

#[derive(Deserialize)]
struct Approval {
    kind: String,
    /// The text on screen; `null` revokes.
    command: Option<String>,
}

#[derive(Deserialize)]
struct ApproveBody {
    approvals: Vec<Approval>,
}

async fn api_approve(
    State(rt): State<Arc<CoreRuntime>>,
    AxumPath(project_id): AxumPath<String>,
    Json(body): Json<ApproveBody>,
) -> Result<Json<Value>, (StatusCode, String)> {
    let root = rt
        .resolve_project_root(&project_id)
        .ok_or((StatusCode::NOT_FOUND, "unknown project".into()))?;
    let mut current = approvals(&rt, &project_id);
    let declared = declared(&root);
    for a in body.approvals {
        if a.kind != "create" && a.kind != "remove" {
            return Err((StatusCode::BAD_REQUEST, "unknown command kind".into()));
        }
        match a.command {
            None => {
                if let Some(o) = current.as_object_mut() {
                    o.remove(&a.kind);
                }
            }
            Some(text) => {
                if crate::server::managed_policy::capability_denial(
                    crate::server::managed_policy::Capability::WorktreeLayoutCommands,
                )
                .is_some()
                {
                    return Err((
                        StatusCode::FORBIDDEN,
                        "worktree layout commands are off".into(),
                    ));
                }
                // Approving sends the text on screen: a file that changed since is not approved unseen.
                if !declared.iter().any(|(k, c)| *k == a.kind && *c == text) {
                    return Err((
                        StatusCode::CONFLICT,
                        "The command changed in t3.json. Review it again.".into(),
                    ));
                }
                current[&a.kind] = Value::String(text);
            }
        }
    }
    rt.store
        .put_kv(&approvals_key(&project_id), &current, crate::now_ms())
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(json!({ "commands": list(&root, &current) })))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn project(t3: &str) -> std::path::PathBuf {
        let d = std::env::temp_dir().join(format!("wtlayout_{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir_all(&d).unwrap();
        std::fs::write(d.join("t3.json"), t3).unwrap();
        d
    }

    #[test]
    fn lists_declared_commands_and_needs_the_exact_text_approved() {
        let root = project(r#"{"worktreeLayout":{"create":"make layout","remove":"make clean"}}"#);
        let none = list(&root, &json!({}));
        assert_eq!(none.len(), 2);
        assert!(none.iter().all(|c| !c.approved));
        let ok = json!({"create": "make layout"});
        assert_eq!(
            runnable(&root, &ok, "create").as_deref(),
            Some("make layout")
        );
        assert_eq!(runnable(&root, &ok, "remove"), None);
        // The file changed: the old approval no longer covers it.
        std::fs::write(
            root.join("t3.json"),
            r#"{"worktreeLayout":{"create":"make layout --all"}}"#,
        )
        .unwrap();
        assert_eq!(runnable(&root, &ok, "create"), None);
        assert!(!list(&root, &ok)[0].approved);
    }

    #[test]
    fn no_t3_json_means_no_commands() {
        let d = std::env::temp_dir().join(format!("wtlayout_{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir_all(&d).unwrap();
        assert!(declared(&d).is_empty());
    }

    #[test]
    fn run_gives_t3_variables_and_reports_failures() {
        let root = project("{}");
        let wt = root.join("wt");
        let repos = vec!["a".to_string(), "b".to_string()];
        let env = LayoutEnv {
            project_root: &root,
            worktree_root: &wt,
            branch: "fondation/x",
            base: Some("main"),
            repositories: &repos,
        };
        let mut lines = vec![];
        run(
            "mkdir -p \"$T3_WORKTREE_ROOT\" && echo \"$T3_WORKTREE_BRANCH $T3_WORKTREE_BASE\" && printf '%s' \"$T3_WORKTREE_REPOSITORIES\" | wc -l",
            &env,
            Duration::from_secs(10),
            |l| lines.push(l),
        )
        .unwrap();
        assert!(wt.is_dir());
        assert!(lines.iter().any(|l| l == "fondation/x main"));
        let err = run("exit 3", &env, Duration::from_secs(10), |_| {}).unwrap_err();
        assert!(err.contains("exited with 3"));
        let slow = run("sleep 5", &env, Duration::from_millis(200), |_| {}).unwrap_err();
        assert!(slow.contains("ran longer"));
    }

    #[test]
    fn submodules_follow_project_then_environment_then_t3_json() {
        let root = project(r#"{"worktreeSubmodules":"top-level"}"#);
        let none = |_: &str| None;
        assert_eq!(resolve_submodules(none, Some("p1"), &root), "top-level");
        let env = |k: &str| (k == "settings.worktreeSubmodules").then(|| json!("none"));
        assert_eq!(resolve_submodules(env, Some("p1"), &root), "none");
        let proj =
            |k: &str| (k == "settings.project.p1.worktreeSubmodules").then(|| json!("recursive"));
        assert_eq!(resolve_submodules(proj, Some("p1"), &root), "recursive");
        let bare = project("{}");
        assert_eq!(resolve_submodules(none, None, &bare), "recursive");
    }
}
