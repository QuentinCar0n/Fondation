//! Environment settings that shape new worktrees and their branches, read from the KV rows the
//! Mac (`MacDaemonPrefs`) and iOS settings write: `settings.<name>`, or
//! `settings.project.<id>.<name>` for a project override, with the managed policy applied on top
//! (`managed_policy::setting_override`).
//!
//! - `worktreeLocation`: folder that holds new worktrees (`~` expands to the home folder). Empty
//!   or relative: the daemon's own `worktrees` folder. Existing worktrees stay where they are.
//! - `worktreeFromRemote` (default on): a new worktree starts from the base branch's tracked
//!   remote branch, else `origin/<base>`, else the local branch.
//! - `branchNamePrefix` (default `fondation/`): prefix of the branch a new worktree starts on.

use std::path::{Path, PathBuf};

use fondation_store::FondationStore;
use serde_json::Value;

pub const LOCATION: &str = "worktreeLocation";
pub const FROM_REMOTE: &str = "worktreeFromRemote";
pub const PREFIX: &str = "branchNamePrefix";
pub const DEFAULT_PREFIX: &str = "fondation/";

/// A setting's value: the project's override, else the environment's, each after the managed
/// policy. `kv` reads one stored row.
pub fn read(
    kv: &dyn Fn(&str) -> Option<Value>,
    project_id: Option<&str>,
    name: &str,
) -> Option<Value> {
    let mut keys = Vec::new();
    if let Some(p) = project_id.filter(|p| !p.is_empty()) {
        keys.push(format!("settings.project.{p}.{name}"));
    }
    keys.push(format!("settings.{name}"));
    keys.into_iter().find_map(|key| {
        let stored = kv(&key).filter(|v| !v.is_null());
        crate::server::managed_policy::setting_override(&key, stored.as_ref()).or(stored)
    })
}

/// `read` on the store.
pub fn read_store(store: &FondationStore, project_id: Option<&str>, name: &str) -> Option<Value> {
    read(&|k| store.get_kv(k).ok().flatten(), project_id, name)
}

pub fn as_bool(v: &Value) -> Option<bool> {
    match v {
        Value::Bool(b) => Some(*b),
        Value::Number(n) => n.as_i64().map(|n| n != 0),
        Value::String(s) => match s.trim() {
            "true" | "1" | "on" => Some(true),
            "false" | "0" | "off" => Some(false),
            _ => None,
        },
        _ => None,
    }
}

pub fn bool_setting(
    store: &FondationStore,
    project_id: Option<&str>,
    name: &str,
    default: bool,
) -> bool {
    read_store(store, project_id, name)
        .as_ref()
        .and_then(as_bool)
        .unwrap_or(default)
}

pub fn string_setting(
    store: &FondationStore,
    project_id: Option<&str>,
    name: &str,
) -> Option<String> {
    read_store(store, project_id, name).and_then(|v| v.as_str().map(str::to_string))
}

/// Expands a leading `~` and keeps only absolute folders.
pub fn expand_folder(raw: &str, home: Option<&Path>) -> Option<PathBuf> {
    let raw = raw.trim();
    if raw.is_empty() {
        return None;
    }
    let path = if raw == "~" {
        home?.to_path_buf()
    } else if let Some(rest) = fondation_platform::paths::strip_home_prefix(raw) {
        home?.join(rest)
    } else {
        PathBuf::from(raw)
    };
    path.is_absolute().then_some(path)
}

/// Folder chosen in "Worktree location", when it is usable.
pub fn configured_location(store: &FondationStore) -> Option<PathBuf> {
    let raw = string_setting(store, None, LOCATION)?;
    let home = std::env::var_os("HOME").map(PathBuf::from);
    expand_folder(&raw, home.as_deref())
}

/// The branch prefix as typed, with a `/` added when it has none (`fd` gives `fd/add-search`).
pub fn normalize_prefix(raw: &str) -> String {
    let p = raw.trim().trim_start_matches('/');
    if p.is_empty() || p.ends_with('/') || p.ends_with('-') || p.ends_with('_') {
        p.to_string()
    } else {
        format!("{p}/")
    }
}

/// Prefix of new worktree branches: the setting (an empty string means none), else `fondation/`.
pub fn branch_prefix(store: &FondationStore, project_id: Option<&str>) -> String {
    match read_store(store, project_id, PREFIX) {
        Some(Value::String(s)) => normalize_prefix(&s),
        _ => DEFAULT_PREFIX.to_string(),
    }
}

/// Branch a new worktree is created on: the prefix, then the start of the thread id.
pub fn initial_branch(store: &FondationStore, project_id: Option<&str>, thread_id: &str) -> String {
    format!(
        "{}{}",
        branch_prefix(store, project_id),
        crate::thread::worktree_gates::branch_suffix(thread_id)
    )
}

/// Start point of a new worktree in `repo` for `base`. With `from_remote`: the base branch's
/// upstream, else `origin/<base>`, else the local branch. Without: the local branch, else
/// `origin/<base>`. `None`: no base, or the repository has neither (the worktree starts at HEAD).
pub fn start_point(repo: &Path, base: Option<&str>, from_remote: bool) -> Option<String> {
    let b = base?.trim();
    if b.is_empty() {
        return None;
    }
    let remote = format!("origin/{b}");
    if from_remote {
        if let Some(up) = upstream_of(repo, b) {
            return Some(up);
        }
        if has_rev(repo, &remote) {
            return Some(remote);
        }
        return has_rev(repo, b).then(|| b.to_string());
    }
    if has_rev(repo, b) {
        return Some(b.to_string());
    }
    has_rev(repo, &remote).then_some(remote)
}

fn has_rev(repo: &Path, rev: &str) -> bool {
    fondation_git::git_command(repo)
        .args(["rev-parse", "--verify", "--quiet"])
        .arg(format!("{rev}^{{commit}}"))
        .output()
        .map(|o| o.status.success())
        .unwrap_or(false)
}

/// Remote-tracking branch of the local branch `b` (`origin/main`, or another name it tracks).
fn upstream_of(repo: &Path, b: &str) -> Option<String> {
    let out = fondation_git::git_command(repo)
        .args(["rev-parse", "--abbrev-ref", "--symbolic-full-name"])
        .arg(format!("{b}@{{upstream}}"))
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let name = String::from_utf8_lossy(&out.stdout).trim().to_string();
    (!name.is_empty() && has_rev(repo, &name)).then_some(name)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::collections::HashMap;
    use std::process::Command;

    fn kv(rows: &[(&str, Value)]) -> impl Fn(&str) -> Option<Value> + use<> {
        let m: HashMap<String, Value> = rows
            .iter()
            .map(|(k, v)| (k.to_string(), v.clone()))
            .collect();
        move |k: &str| m.get(k).cloned()
    }

    #[test]
    fn project_override_wins_over_the_environment() {
        let rows = kv(&[
            ("settings.branchNamePrefix", json!("env/")),
            ("settings.project.p1.branchNamePrefix", json!("proj/")),
        ]);
        assert_eq!(read(&rows, Some("p1"), PREFIX), Some(json!("proj/")));
        assert_eq!(read(&rows, Some("p2"), PREFIX), Some(json!("env/")));
        assert_eq!(read(&rows, None, PREFIX), Some(json!("env/")));
        assert_eq!(read(&rows, None, LOCATION), None);
    }

    #[test]
    fn prefixes_get_a_separator_and_empty_means_none() {
        assert_eq!(normalize_prefix("fd"), "fd/");
        assert_eq!(normalize_prefix("fd/"), "fd/");
        assert_eq!(normalize_prefix("  "), "");
        assert_eq!(normalize_prefix("julius-"), "julius-");
    }

    #[test]
    fn location_expands_home_and_refuses_relative_folders() {
        // Absolute on the platform running the test.
        let tmp = tempfile::tempdir().unwrap();
        let home = tmp.path();
        assert_eq!(
            expand_folder("~/worktrees", Some(home)),
            Some(home.join("worktrees"))
        );
        #[cfg(windows)]
        assert_eq!(
            expand_folder(r"~\worktrees", Some(home)),
            Some(home.join("worktrees"))
        );
        let elsewhere = tmp.path().join("fast").join("wt");
        let elsewhere_raw = elsewhere.to_string_lossy();
        assert_eq!(expand_folder(&elsewhere_raw, Some(home)), Some(elsewhere));
        assert_eq!(expand_folder("worktrees", Some(home)), None);
        assert_eq!(expand_folder("", Some(home)), None);
    }

    fn git(dir: &Path, args: &[&str]) {
        let ok = Command::new("git")
            .arg("-C")
            .arg(dir)
            .args(args)
            .output()
            .unwrap()
            .status
            .success();
        assert!(ok, "git {args:?}");
    }

    #[test]
    fn start_point_prefers_the_remote_branch_only_when_asked() {
        let d = tempfile::tempdir().unwrap();
        let origin = d.path().join("origin");
        std::fs::create_dir_all(&origin).unwrap();
        git(&origin, &["init", "-q", "-b", "main"]);
        git(&origin, &["config", "user.email", "t@t"]);
        git(&origin, &["config", "user.name", "t"]);
        git(&origin, &["commit", "-q", "--allow-empty", "-m", "one"]);
        let clone = d.path().join("clone");
        git(
            d.path(),
            &[
                "clone",
                "-q",
                origin.to_str().unwrap(),
                clone.to_str().unwrap(),
            ],
        );
        assert_eq!(
            start_point(&clone, Some("main"), true).as_deref(),
            Some("origin/main")
        );
        assert_eq!(
            start_point(&clone, Some("main"), false).as_deref(),
            Some("main")
        );
        assert_eq!(start_point(&clone, Some("nope"), true), None);
        assert_eq!(
            start_point(&origin, Some("main"), true).as_deref(),
            Some("main")
        );
        assert_eq!(start_point(&clone, None, true), None);
    }
}
