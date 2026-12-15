//! Branch recorded on a new thread (T3 records the checkout's current branch).
//!
//! A `CreateThread` without a base branch and without a worktree used to fall back to the
//! project's `default_branch`, which is "main" for every new project. On a repository checked out
//! on "master" (or any other branch), or for a chat without a git folder, the thread then claimed a
//! branch it never ran on and the clients showed "Branch changed from main" forever.
//!
//! Before the decision, the runtime reads the branch currently checked out in the project root:
//! the thread records it, or no branch at all (empty base branch, which the orchestrator maps to
//! `None`) when the folder is not a repository or HEAD is detached.

use std::path::Path;
use std::process::Command;

use fondation_orchestrator::OrchestratorState;
use fondation_protocol::OrchestrationCommand;

/// Current branch of the checkout at `dir`: `None` outside a repository or on a detached HEAD.
pub fn current_branch(dir: &Path) -> Option<String> {
    if !dir.is_dir() {
        return None;
    }
    let out = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(["symbolic-ref", "--short", "-q", "HEAD"])
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let name = String::from_utf8_lossy(&out.stdout).trim().to_string();
    (!name.is_empty()).then_some(name)
}

/// Fills the base branch of a `CreateThread` that runs in the project checkout and names none.
pub fn fill_initial_branch(state: &OrchestratorState, command: &mut OrchestrationCommand) {
    let OrchestrationCommand::CreateThread {
        project_id,
        use_worktree,
        base_branch,
        ..
    } = command
    else {
        return;
    };
    if *use_worktree || base_branch.is_some() {
        return;
    }
    let Some(project) = state.projects.get(project_id.as_str()) else {
        return;
    };
    *base_branch = Some(current_branch(Path::new(&project.root_path)).unwrap_or_default());
}

#[cfg(test)]
mod tests {
    use super::*;

    fn git(dir: &Path, args: &[&str]) {
        let ok = Command::new("git")
            .arg("-C")
            .arg(dir)
            .args(args)
            .output()
            .expect("git")
            .status
            .success();
        assert!(ok, "git {args:?}");
    }

    #[test]
    fn reads_checked_out_branch_none_outside_repo_and_detached() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path();
        assert_eq!(current_branch(dir), None);
        git(dir, &["init", "-q", "-b", "master"]);
        git(
            dir,
            &[
                "-c",
                "user.email=t@t",
                "-c",
                "user.name=t",
                "-c",
                "commit.gpgsign=false",
                "commit",
                "-q",
                "--allow-empty",
                "-m",
                "a",
            ],
        );
        assert_eq!(current_branch(dir).as_deref(), Some("master"));
        git(dir, &["checkout", "-q", "--detach"]);
        assert_eq!(current_branch(dir), None);
    }
}
