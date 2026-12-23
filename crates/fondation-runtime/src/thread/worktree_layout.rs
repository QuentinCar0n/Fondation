//! `worktreeLayout` of a project's `fondation.json`.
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
//! setting, then the repository's `fondation.json` (`worktreeSubmodules`), then `recursive`.
//!
//! A repository without `fondation.json` may still carry the legacy project file name
//! ([`LEGACY_PROJECT_FILE`]), read the same way.

use std::path::Path;
use std::sync::Arc;
use std::time::{Duration, Instant};

use axum::extract::{Path as AxumPath, State};
use axum::http::StatusCode;
use axum::routing::{get, post};
use axum::{Json, Router};
use fondation_platform::drive_path;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::CoreRuntime;

/// The create command has ten minutes.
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

/// Project file at the repository root.
pub const PROJECT_FILE: &str = "fondation.json";
/// Name the project file had in repositories set up for another desktop agent app.
pub const LEGACY_PROJECT_FILE: &str = "t3.json";
/// Prefix of the variables layout commands written for the legacy project file read.
const LEGACY_ENV_PREFIX: &str = "T3_";

/// The project file of `root`: `fondation.json`, else the legacy name.
fn read_project_file(root: &Path) -> Option<Value> {
    [PROJECT_FILE, LEGACY_PROJECT_FILE]
        .into_iter()
        .find_map(|name| {
            let path = root.join(name);
            // Windows: a link of the repository to a share is not followed (no token is asked).
            drive_path::check(&path, &[root.to_path_buf()]).ok()?;
            let text = std::fs::read_to_string(path).ok()?;
            serde_json::from_str(&text).ok()
        })
}

/// Commands the project file declares, as `(kind, command)`, create first.
pub fn declared(root: &Path) -> Vec<(String, String)> {
    let Some(v) = read_project_file(root) else {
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

/// `worktreeSubmodules` of the repository's project file, when valid.
pub fn project_file_submodules(root: &Path) -> Option<String> {
    let v = read_project_file(root)?;
    let s = v["worktreeSubmodules"].as_str()?;
    matches!(s, "recursive" | "top-level" | "none").then(|| s.to_string())
}

/// Submodules mode: project override, environment setting, project file, then `recursive`.
pub fn resolve_submodules(
    kv: impl Fn(&str) -> Option<Value>,
    project_id: Option<&str>,
    root: &Path,
) -> String {
    let as_str = |v: Option<Value>| v.and_then(|v| v.as_str().map(str::to_string));
    project_id
        .and_then(|p| as_str(kv(&format!("settings.project.{p}.worktreeSubmodules"))))
        .or_else(|| as_str(kv("settings.worktreeSubmodules")))
        .or_else(|| project_file_submodules(root))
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

/// Values given to the layout commands as `FONDATION_PROJECT_ROOT`, `FONDATION_WORKTREE_ROOT`,
/// `FONDATION_WORKTREE_PROJECT_PATH`, `FONDATION_WORKTREE_BRANCH`, `FONDATION_WORKTREE_BASE` and
/// `FONDATION_WORKTREE_REPOSITORIES` (one path per line), and under the legacy prefix too.
pub struct LayoutEnv<'a> {
    pub project_root: &'a Path,
    pub worktree_root: &'a Path,
    pub branch: &'a str,
    pub base: Option<&'a str>,
    pub repositories: &'a [String],
}

/// Runs a layout command in the project folder. Output lines go to `log`. `Err` carries why it failed.
///
/// The command sees `FONDATION_PROJECT_ROOT`, `FONDATION_WORKTREE_ROOT`,
/// `FONDATION_WORKTREE_PROJECT_PATH`, `FONDATION_WORKTREE_BRANCH`, `FONDATION_WORKTREE_BASE` and
/// `FONDATION_WORKTREE_REPOSITORIES` (one per line) as environment variables, also under the
/// legacy prefix. It runs in `/bin/sh` on macOS and Linux (`$FONDATION_WORKTREE_ROOT`) and in
/// PowerShell on Windows, where they read `$env:FONDATION_WORKTREE_ROOT`. There a non-zero
/// `$LASTEXITCODE` (the last native command, or a `.ps1` that called `exit`) is the exit code,
/// even when cmdlets ran after it; else a failed last statement gives 1; else 0
/// (`fondation_platform::shell::WINDOWS_EXIT_RULE`).
pub fn run(
    cmd: &str,
    env: &LayoutEnv<'_>,
    timeout: Duration,
    mut log: impl FnMut(String),
) -> Result<(), String> {
    log(format!("> {cmd}"));
    let repositories = env.repositories.join("\n");
    let vars: [(&str, &std::ffi::OsStr); 6] = [
        ("PROJECT_ROOT", env.project_root.as_os_str()),
        ("WORKTREE_ROOT", env.worktree_root.as_os_str()),
        ("WORKTREE_PROJECT_PATH", env.worktree_root.as_os_str()),
        ("WORKTREE_BRANCH", env.branch.as_ref()),
        ("WORKTREE_BASE", env.base.unwrap_or("").as_ref()),
        ("WORKTREE_REPOSITORIES", repositories.as_ref()),
    ];
    let (mut command, out) =
        fondation_platform::shell::merged_script_command("/bin/sh", &["-c"], cmd)
            .map_err(|e| e.to_string())?;
    command.current_dir(env.project_root);
    for (name, value) in vars {
        command.env(format!("FONDATION_{name}"), value);
        command.env(format!("{LEGACY_ENV_PREFIX}{name}"), value);
    }
    // Windows: in a process tree, so the time limit ends what the command started too.
    let spawned = fondation_platform::shell::spawn_script(&mut command);
    // The command holds the write ends of the output pipe: the reader ends once they close.
    drop(command);
    let (mut child, tree) = spawned.map_err(|e| e.to_string())?;
    let reader = std::thread::spawn(move || {
        fondation_platform::lines::lossy(std::io::BufReader::new(out)).collect::<Vec<_>>()
    });
    let start = Instant::now();
    let status = loop {
        if let Some(s) = child.try_wait().map_err(|e| e.to_string())? {
            break s;
        }
        if start.elapsed() > timeout {
            let _ = tree.kill();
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
                        format!("The command changed in {PROJECT_FILE}. Review it again."),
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

    fn project(file: &str) -> std::path::PathBuf {
        let d = std::env::temp_dir().join(format!("wtlayout_{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir_all(&d).unwrap();
        std::fs::write(d.join(PROJECT_FILE), file).unwrap();
        d
    }

    #[test]
    fn legacy_project_file_is_read_when_fondation_json_is_absent() {
        let d = std::env::temp_dir().join(format!("wtlayout_{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir_all(&d).unwrap();
        std::fs::write(
            d.join(LEGACY_PROJECT_FILE),
            r#"{"worktreeSubmodules":"none"}"#,
        )
        .unwrap();
        assert_eq!(project_file_submodules(&d).as_deref(), Some("none"));
        std::fs::write(
            d.join(PROJECT_FILE),
            r#"{"worktreeSubmodules":"top-level"}"#,
        )
        .unwrap();
        assert_eq!(project_file_submodules(&d).as_deref(), Some("top-level"));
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
            root.join(PROJECT_FILE),
            r#"{"worktreeLayout":{"create":"make layout --all"}}"#,
        )
        .unwrap();
        assert_eq!(runnable(&root, &ok, "create"), None);
        assert!(!list(&root, &ok)[0].approved);
    }

    #[test]
    fn no_project_file_means_no_commands() {
        let d = std::env::temp_dir().join(format!("wtlayout_{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir_all(&d).unwrap();
        assert!(declared(&d).is_empty());
    }

    /// A byte that is not UTF-8 (a Windows tool in the ANSI code page) does not cut the output.
    #[test]
    fn a_line_that_is_not_utf8_does_not_end_the_log() {
        let root = project("{}");
        let env = LayoutEnv {
            project_root: &root,
            worktree_root: &root,
            branch: "x",
            base: None,
            repositories: &[],
        };
        std::fs::write(root.join("ansi.txt"), b"un\r\nd\xE9j\xE0\r\ntrois\r\n").unwrap();
        let script = if cfg!(windows) {
            "cmd /c type ansi.txt\ncmd /c \"echo fin\""
        } else {
            "cat ansi.txt; echo fin"
        };
        let mut lines = vec![];
        run(script, &env, Duration::from_secs(60), |l| lines.push(l)).unwrap();
        for want in ["un", "trois", "fin"] {
            assert!(lines.iter().any(|l| l == want), "{want}: {lines:?}");
        }
    }

    /// PowerShell on Windows: the variables are `$env:`, stderr lands in the log, UTF-8 output,
    /// the exit code and the timeout come back as with `/bin/sh`.
    #[cfg(windows)]
    #[test]
    fn worktree_layout_runs_script_windows() {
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
            "New-Item -ItemType Directory -Force $env:FONDATION_WORKTREE_ROOT | Out-Null\n\
             Write-Output \"$env:FONDATION_WORKTREE_BRANCH $env:T3_WORKTREE_BASE\"\n\
             Write-Output (\"$env:FONDATION_WORKTREE_REPOSITORIES\" -split \"`n\").Count\n\
             [Console]::Error.WriteLine('Zoé on stderr')\n\
             cmd /c \"exit 0\"",
            &env,
            Duration::from_secs(30),
            |l| lines.push(l),
        )
        .unwrap();
        assert!(wt.is_dir());
        assert!(lines.iter().any(|l| l == "fondation/x main"), "{lines:?}");
        assert!(lines.iter().any(|l| l == "2"), "{lines:?}");
        assert!(lines.iter().any(|l| l == "Zoé on stderr"), "{lines:?}");
        let err = run("cmd /c \"exit 3\"", &env, Duration::from_secs(30), |_| {}).unwrap_err();
        assert!(err.contains("exited with 3"), "{err}");
        let slow = run("Start-Sleep 10", &env, Duration::from_millis(500), |_| {}).unwrap_err();
        assert!(slow.contains("ran longer"), "{slow}");
    }

    /// Past its time limit the layout command's whole tree is killed (Windows), not only
    /// PowerShell: a grandchild it started does not outlive it.
    #[cfg(windows)]
    #[test]
    fn worktree_layout_timeout_kills_the_tree_windows() {
        let root = project("{}");
        let wt = root.join("wt");
        let pid_file = root.join("grandchild.pid");
        let env = LayoutEnv {
            project_root: &root,
            worktree_root: &wt,
            branch: "fondation/x",
            base: None,
            repositories: &[],
        };
        let script = format!(
            "$p = Start-Process -PassThru -WindowStyle Hidden ping.exe -ArgumentList '-n','60','127.0.0.1'\n\
             Set-Content -LiteralPath '{}' $p.Id\nStart-Sleep 60",
            pid_file.display()
        );
        let err = run(&script, &env, Duration::from_secs(5), |_| {}).unwrap_err();
        assert!(err.contains("ran longer"), "{err}");
        let pid: u32 = std::fs::read_to_string(&pid_file)
            .unwrap()
            .trim()
            .parse()
            .unwrap();
        let t0 = std::time::Instant::now();
        while fondation_platform::process::live_image(pid).is_some() {
            assert!(
                t0.elapsed() < Duration::from_secs(10),
                "grandchild {pid} survived"
            );
            std::thread::sleep(Duration::from_millis(50));
        }
    }

    #[cfg(unix)]
    #[test]
    fn run_gives_layout_variables_and_reports_failures() {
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
            "mkdir -p \"$FONDATION_WORKTREE_ROOT\" && echo \"$FONDATION_WORKTREE_BRANCH $T3_WORKTREE_BASE\" && printf '%s' \"$FONDATION_WORKTREE_REPOSITORIES\" | wc -l",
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
    fn submodules_follow_project_then_environment_then_project_file() {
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
