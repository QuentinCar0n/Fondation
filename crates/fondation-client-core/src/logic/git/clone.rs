//! Cloning a project to another machine, and the repositories a new worktree takes
//! (`FondationAPI+CloneToMachine.swift`).

use std::collections::HashSet;

use serde::Deserialize;
use serde_json::json;

use super::forge::AddedProject;
use crate::logic::error::LogicError;
use crate::logic::markdown::file_size;
use crate::logic::plan::{CallPlan, body_or_http, counted, read};

/// 1 MiB: a larger file cannot be ticked.
const FILE_LIMIT: u64 = 1024 * 1024;

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct CloneFile {
    pub path: String,
    pub size: u64,
    /// The size as a text, or "Over 1 MB". Computed by the core.
    #[serde(skip)]
    pub label: String,
    #[serde(skip)]
    pub over_limit: bool,
}

/// What a project can give to another machine: its remote, and the files git ignores.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct CloneSource {
    pub root_path: String,
    pub remote_url: Option<String>,
    pub ssh_url: Option<String>,
    pub https_url: Option<String>,
    pub files: Vec<CloneFile>,
    pub total: i64,
}

/// `GET .../clone-source`, asked to the machine that has the project.
#[uniffi::export]
pub fn clone_source_plan(project_id: String, query: String) -> CallPlan {
    CallPlan::get(format!("/api/projects/{project_id}/clone-source"))
        .maybe("query", Some(query).filter(|q| !q.is_empty()))
        .seconds(60)
}

#[uniffi::export]
pub fn clone_source(json: String) -> Result<CloneSource, LogicError> {
    let mut s: CloneSource = read(&json)?;
    for f in &mut s.files {
        f.over_limit = f.size > FILE_LIMIT;
        f.label = if f.over_limit {
            "Over 1 MB".into()
        } else {
            file_size(f.size)
        };
    }
    Ok(s)
}

/// The machine a step of the clone talks to.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum CloneMachine {
    /// The one that has the project.
    Source,
    /// The one that receives it.
    Target,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct CloneStep {
    pub machine: CloneMachine,
    pub plan: CallPlan,
}

/// First step: clone into `destination_path` on the target. Its answer goes to `clone_next`.
#[uniffi::export]
pub fn clone_start(remote_url: String, destination_path: String) -> CloneStep {
    let (parent, name) = split_destination(&destination_path);
    CloneStep {
        machine: CloneMachine::Target,
        plan: CallPlan::post(
            "/api/sources/clone",
            json!({ "url": remote_url, "parent": parent, "name": name }),
        )
        .seconds(900),
    }
}

/// Folder and name. The target may be a PC, with its own separator.
fn split_destination(path: &str) -> (&str, &str) {
    let is_windows = path.as_bytes().get(1) == Some(&b':')
        || path.starts_with("\\\\")
        || path.starts_with("~\\");
    let separators: &[char] = if is_windows { &['/', '\\'] } else { &['/'] };
    let trimmed = path.trim_end_matches(separators);
    match trimmed.rfind(separators) {
        // The root keeps its separator.
        Some(at) if at == 0 || trimmed[..at].ends_with(':') => {
            (&trimmed[..=at], &trimmed[at + 1..])
        }
        Some(at) => (
            trimmed[..at].trim_end_matches(separators),
            &trimmed[at + 1..],
        ),
        None => ("", trimmed),
    }
}

/// The files that go along: read them on the source once the clone is done, none when no file was
/// ticked.
#[uniffi::export]
pub fn clone_read_files(source_project_id: String, files: Vec<String>) -> Option<CloneStep> {
    (!files.is_empty()).then(|| CloneStep {
        machine: CloneMachine::Source,
        plan: CallPlan::post(
            format!("/api/projects/{source_project_id}/ignored-files/read"),
            json!({ "paths": files }),
        )
        .seconds(60),
    })
}

/// Last step: writes what `clone_read_files` answered into the new project.
#[uniffi::export]
pub fn clone_write_files(
    added: AddedProject,
    read_answer: String,
) -> Result<CloneStep, LogicError> {
    #[derive(Deserialize, serde::Serialize)]
    struct Content {
        path: String,
        content_b64: String,
    }
    let files: Vec<Content> = read(&read_answer)?;
    Ok(CloneStep {
        machine: CloneMachine::Target,
        plan: CallPlan::post(
            format!("/api/projects/{}/ignored-files/write", added.project_id),
            json!({ "files": files }),
        )
        .seconds(60),
    })
}

/// The error a step shows.
#[uniffi::export]
pub fn clone_failure(status: u16, body: String) -> String {
    body_or_http(status, &body)
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct WorktreeRepository {
    pub name: String,
    pub relative_path: String,
    pub repository_path: String,
}

/// `GET .../repositories`: the repositories inside a project.
#[uniffi::export]
pub fn worktree_repositories_plan(project_id: String) -> CallPlan {
    CallPlan::get(format!("/api/projects/{project_id}/repositories")).seconds(20)
}

/// Nothing when the machine refuses.
#[uniffi::export]
pub fn worktree_repositories(status: u16, body: String) -> Vec<WorktreeRepository> {
    (status == 200)
        .then(|| read(&body).ok())
        .flatten()
        .unwrap_or_default()
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct RepositorySelection {
    /// Paths of the repositories the worktree takes.
    pub selected: Vec<String>,
    pub label: String,
    /// Drawn in orange: the user has to choose.
    pub needs_choice: bool,
}

/// `chosen`: the stored choice. Without one, every repository up to 8, else the user chooses.
#[uniffi::export]
pub fn repository_selection(
    repositories: Vec<WorktreeRepository>,
    chosen: Option<Vec<String>>,
) -> RepositorySelection {
    let total = repositories.len();
    let few = total <= 8;
    let set = chosen.map(|c| c.into_iter().collect::<HashSet<_>>());
    let needs_choice = set.is_none() && !few;
    let selected: Vec<String> = repositories
        .into_iter()
        .map(|r| r.repository_path)
        .filter(|p| set.as_ref().map_or(few, |s| s.contains(p)))
        .collect();
    let label = if needs_choice {
        "Choose repositories".into()
    } else if selected.is_empty() {
        "No repositories".into()
    } else if selected.len() != 1 && selected.len() == total {
        "All repositories".into()
    } else {
        counted(selected.len(), "repository", "repositories")
    };
    RepositorySelection {
        selected,
        label,
        needs_choice,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn large_files_cannot_go_along() {
        let json = r#"{"root_path":"/p","remote_url":"u","files":[{"path":".env","size":1048576},
            {"path":"db","size":1048577}],"total":2}"#;
        let s = clone_source(json.into()).unwrap();
        assert!(!s.files[0].over_limit && s.files[1].over_limit);
        assert_eq!(
            (s.files[0].label.as_str(), s.files[1].label.as_str()),
            ("1 MB", "Over 1 MB")
        );
        assert!(
            clone_source_plan("p".into(), String::new())
                .query
                .is_empty()
        );
        assert_eq!(
            clone_source_plan("p".into(), "env".into()).query[0].value,
            "env"
        );
    }

    #[test]
    fn a_clone_goes_target_source_target() {
        let first = clone_start("git@x:o/r".into(), "/home/me/code/r".into());
        assert_eq!(
            (first.machine, first.plan.timeout_ms),
            (CloneMachine::Target, 900_000)
        );
        assert_eq!(
            first.plan.body.as_deref(),
            Some(r#"{"name":"r","parent":"/home/me/code","url":"git@x:o/r"}"#)
        );
        assert_eq!(clone_read_files("p".into(), vec![]), None);
        let second = clone_read_files("p".into(), vec![".env".into()]).unwrap();
        assert_eq!(second.machine, CloneMachine::Source);
        assert_eq!(second.plan.path, "/api/projects/p/ignored-files/read");
        let added = AddedProject {
            project_id: "new".into(),
            root_path: "/x".into(),
            name: "r".into(),
            already_existed: false,
        };
        let answer = r#"[{"path":".env","content_b64":"QQ=="}]"#;
        let third = clone_write_files(added, answer.into()).unwrap();
        assert_eq!(third.machine, CloneMachine::Target);
        assert_eq!(third.plan.path, "/api/projects/new/ignored-files/write");
        assert!(third.plan.body.unwrap().contains(r#""content_b64":"QQ==""#));
        assert_eq!(clone_failure(500, String::new()), "HTTP 500");
    }

    #[test]
    fn destinations_split_on_both_systems() {
        assert_eq!(split_destination("/a/b/"), ("/a", "b"));
        assert_eq!(split_destination("/a"), ("/", "a"));
        assert_eq!(split_destination("~/x"), ("~", "x"));
        assert_eq!(split_destination(r"C:\code\r"), (r"C:\code", "r"));
        assert_eq!(split_destination(r"C:\r"), (r"C:\", "r"));
        assert_eq!(split_destination(r"/a/we\ird"), ("/a", r"we\ird"));
    }

    #[test]
    fn up_to_eight_repositories_are_ticked() {
        let repos = |n: usize| -> Vec<WorktreeRepository> {
            (0..n)
                .map(|i| WorktreeRepository {
                    name: format!("r{i}"),
                    relative_path: format!("r{i}"),
                    repository_path: format!("/r{i}"),
                })
                .collect()
        };
        let label = |n, chosen: Option<&[&str]>| {
            let chosen = chosen.map(|c| c.iter().map(|s| s.to_string()).collect());
            let s = repository_selection(repos(n), chosen);
            (s.label, s.selected.len(), s.needs_choice)
        };
        assert_eq!(label(8, None), ("All repositories".into(), 8, false));
        assert_eq!(label(9, None), ("Choose repositories".into(), 0, true));
        assert_eq!(label(1, None), ("1 repository".into(), 1, false));
        assert_eq!(label(0, None), ("No repositories".into(), 0, false));
        assert_eq!(
            label(9, Some(&["/r1", "/r2", "/gone"])),
            ("2 repositories".into(), 2, false)
        );
        assert_eq!(label(9, Some(&[])), ("No repositories".into(), 0, false));
        assert!(worktree_repositories(500, "[]".into()).is_empty());
    }
}
