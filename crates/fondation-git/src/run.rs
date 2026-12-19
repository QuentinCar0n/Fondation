//! The one way production code runs `git`.
//!
//! Every git process the daemon starts goes through [`git_command`], so none of them can stop
//! on a credential prompt, open a pager or wait on the daemon's stdin. Remote operations add
//! [`crate::bound_network`] on top.

use std::path::Path;
use std::process::{Command, Stdio};

use crate::GitError;

/// `git -C <dir>` set up for a call nobody can answer interactively:
/// - `GIT_TERMINAL_PROMPT=0`: a missing credential fails instead of asking on a terminal;
/// - `GIT_PAGER=cat`: output never goes through a pager;
/// - stdin is `/dev/null` (a caller that pipes input overrides it).
///
/// The directory goes through `-C` rather than `current_dir`, so a missing directory is a git
/// error (like every call site did before) and not a spawn error. Use `Path::new(".")` for
/// commands that need no repository (`clone`, `merge-file`).
pub fn git_command(dir: &Path) -> Command {
    let mut cmd = Command::new("git");
    cmd.arg("-C")
        .arg(dir)
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("GIT_PAGER", "cat")
        .stdin(Stdio::null());
    cmd
}

/// Runs `git -C <dir> <args>` and returns its stdout as is (not trimmed). A non-zero exit gives
/// [`GitError::Command`] with the trimmed stderr; a spawn failure gives [`GitError::Io`].
pub fn git_stdout(dir: &Path, args: &[&str]) -> Result<String, GitError> {
    let out = git_command(dir).args(args).output()?;
    if out.status.success() {
        Ok(String::from_utf8_lossy(&out.stdout).into_owned())
    } else {
        Err(GitError::Command(
            String::from_utf8_lossy(&out.stderr).trim().to_string(),
        ))
    }
}

/// [`git_stdout`] with the output trimmed.
pub fn git_output(dir: &Path, args: &[&str]) -> Result<String, GitError> {
    git_stdout(dir, args).map(|s| s.trim().to_string())
}

/// True when `git -C <dir> <args>` starts and exits 0. Output is discarded.
pub fn git_ok(dir: &Path, args: &[&str]) -> bool {
    git_command(dir)
        .args(args)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|s| s.success())
}

impl GitError {
    /// The bare message: git's stderr for [`GitError::Command`], the OS error for
    /// [`GitError::Io`], the display text otherwise. For callers that report `String` errors.
    pub fn message(self) -> String {
        match self {
            GitError::Command(s) => s,
            GitError::Io(e) => e.to_string(),
            other => other.to_string(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn command_is_non_interactive() {
        let cmd = git_command(Path::new("/x"));
        let envs: Vec<_> = cmd
            .get_envs()
            .filter_map(|(k, v)| Some((k.to_str()?.to_string(), v?.to_str()?.to_string())))
            .collect();
        assert!(envs.contains(&("GIT_TERMINAL_PROMPT".into(), "0".into())));
        assert!(envs.contains(&("GIT_PAGER".into(), "cat".into())));
        let args: Vec<_> = cmd.get_args().collect();
        assert_eq!(args, ["-C", "/x"]);
    }

    #[test]
    fn output_success_failure_and_ok() {
        let dir = tempfile::tempdir().unwrap();
        assert_eq!(
            git_output(dir.path(), &["init", "-q", "-b", "main"]).unwrap(),
            ""
        );
        assert!(git_ok(dir.path(), &["rev-parse", "--git-dir"]));
        assert_eq!(
            git_output(dir.path(), &["rev-parse", "--is-inside-work-tree"]).unwrap(),
            "true"
        );
        assert!(
            git_stdout(dir.path(), &["rev-parse", "--is-inside-work-tree"])
                .unwrap()
                .ends_with('\n')
        );
        let err = git_output(dir.path(), &["log", "no-such-ref"]).unwrap_err();
        assert!(
            matches!(&err, GitError::Command(s) if s.contains("no-such-ref")),
            "{err}"
        );
        assert!(err.message().contains("no-such-ref"));
        assert!(!git_ok(
            dir.path(),
            &["rev-parse", "--verify", "no-such-ref"]
        ));
    }
}
