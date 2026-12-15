//! The local clone of the backup repository and its synchronisation (`git` CLI).
//!
//! - The clone lives in `<data dir>/memory-backup/repo`. When the remote cannot be reached the
//!   clone starts as a fresh repository with `origin` set, and the first push that succeeds
//!   publishes it.
//! - A GitHub token, when there is one, goes to git through `GIT_CONFIG_*` environment variables
//!   (an `http.extraHeader`), never on the command line, in the remote URL, in `.git/config` or in
//!   a log. Prompts are off (`GIT_TERMINAL_PROMPT=0`, ssh `BatchMode`), so git never waits.
//! - Pushes rebase on the remote branch first with `-X theirs` (during a rebase "theirs" is the
//!   local commit being replayed): files are per thread, so the only overlaps are a thread
//!   written by two machines, where the newest local copy wins, and the index, which is rebuilt
//!   from the files right after.

use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use base64::Engine;

use super::redact::redact;

pub const AUTHOR_NAME: &str = "Fondation";
pub const AUTHOR_EMAIL: &str = "backup@fondation.local";

/// How git authenticates to the remote.
#[derive(Clone, Default)]
pub struct Auth {
    /// HTTPS token for github.com (or the configured GitHub API host), sent as basic auth.
    pub https_token: Option<String>,
}

impl std::fmt::Debug for Auth {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(if self.https_token.is_some() {
            "Auth(<token>)"
        } else {
            "Auth(none)"
        })
    }
}

pub struct Repo {
    pub dir: PathBuf,
    pub branch: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PushOutcome {
    /// Everything is on the remote.
    Pushed,
    /// Nothing to push.
    UpToDate,
}

/// `true` when the URL is a remote git can use: https, ssh (`git@host:path`, `ssh://`), `file://`
/// or an absolute local path (bare repositories in tests).
pub fn valid_remote(url: &str) -> bool {
    let u = url.trim();
    // Local paths may hold spaces ("Application Support"); URLs may not.
    if u.starts_with('/') {
        return true;
    }
    if u.is_empty() || u.contains(char::is_whitespace) {
        return false;
    }
    u.starts_with("https://")
        || u.starts_with("http://")
        || u.starts_with("ssh://")
        || u.starts_with("file://")
        || u.starts_with('/')
        || (u.contains('@') && u.contains(':') && !u.contains("://"))
}

/// Removes credentials from an https URL (`https://user:token@host/x` gives `https://host/x`).
pub fn strip_credentials(url: &str) -> String {
    let u = url.trim();
    if let Some((scheme, rest)) = u.split_once("://")
        && let Some((creds, host)) = rest.split_once('@')
        && !creds.contains('/')
    {
        return format!("{scheme}://{host}");
    }
    u.to_string()
}

fn base_command(dir: &Path, auth: &Auth) -> Command {
    let mut c = Command::new("git");
    c.arg("-C").arg(dir);
    c.args([
        "-c",
        "core.hooksPath=/dev/null",
        "-c",
        "commit.gpgsign=false",
        "-c",
        "core.quotePath=false",
        "-c",
        &format!("user.name={AUTHOR_NAME}"),
        "-c",
        &format!("user.email={AUTHOR_EMAIL}"),
    ]);
    c.env("GIT_TERMINAL_PROMPT", "0")
        .env("GIT_ASKPASS", "true")
        .env("SSH_ASKPASS", "true")
        .env(
            "GIT_SSH_COMMAND",
            "ssh -o BatchMode=yes -o ConnectTimeout=15",
        )
        .env("LC_ALL", "C")
        .stdin(Stdio::null());
    // The user's global config may hold a credential helper; ours goes first through env.
    if let Some(t) = &auth.https_token {
        let basic = base64::engine::general_purpose::STANDARD.encode(format!("x-access-token:{t}"));
        c.env("GIT_CONFIG_COUNT", "1")
            .env("GIT_CONFIG_KEY_0", "http.extraHeader")
            .env(
                "GIT_CONFIG_VALUE_0",
                format!("Authorization: Basic {basic}"),
            );
    }
    c
}

fn run(dir: &Path, auth: &Auth, args: &[&str]) -> Result<String, String> {
    let out = base_command(dir, auth)
        .args(args)
        .output()
        .map_err(|e| format!("git could not start ({e})"))?;
    if out.status.success() {
        Ok(String::from_utf8_lossy(&out.stdout).trim().to_string())
    } else {
        let err = String::from_utf8_lossy(&out.stderr);
        let first = err
            .lines()
            .map(str::trim)
            .filter(|l| !l.is_empty() && !l.starts_with("hint:"))
            .take(3)
            .collect::<Vec<_>>()
            .join(" ");
        let msg = if first.is_empty() {
            format!("git {} failed", args.first().unwrap_or(&""))
        } else {
            first
        };
        Err(redact(&msg, auth.https_token.as_slice()))
    }
}

/// Network failures (offline, DNS, timeouts) keep commits pending instead of reporting a config
/// error.
pub fn is_network_error(msg: &str) -> bool {
    let m = msg.to_ascii_lowercase();
    [
        "could not resolve host",
        "failed to connect",
        "connection timed out",
        "connection refused",
        "network is unreachable",
        "operation timed out",
        "could not read from remote repository",
        "unable to access",
        "no route to host",
        "temporary failure",
    ]
    .iter()
    .any(|k| m.contains(k))
}

impl Repo {
    /// Opens the clone, creating it from `remote` when missing. Offline (or remote missing), the
    /// clone starts empty with `origin` set and catches up on the next successful sync.
    pub fn ensure(dir: &Path, remote: &str, branch: &str, auth: &Auth) -> Result<Repo, String> {
        let repo = Repo {
            dir: dir.to_path_buf(),
            branch: branch.to_string(),
        };
        if dir.join(".git").is_dir() {
            let current = run(dir, auth, &["remote", "get-url", "origin"]).unwrap_or_default();
            if current != remote {
                if current.is_empty() {
                    run(dir, auth, &["remote", "add", "origin", remote])?;
                } else {
                    run(dir, auth, &["remote", "set-url", "origin", remote])?;
                }
            }
            return Ok(repo);
        }
        if let Some(parent) = dir.parent() {
            std::fs::create_dir_all(parent).map_err(|e| e.to_string())?;
        }
        let _ = std::fs::remove_dir_all(dir);
        let parent = dir.parent().unwrap_or(Path::new("."));
        let name = dir.file_name().and_then(|n| n.to_str()).unwrap_or("repo");
        let cloned = run(
            parent,
            auth,
            &["clone", "--quiet", "--branch", branch, remote, name],
        )
        .or_else(|_| {
            let _ = std::fs::remove_dir_all(dir);
            // The remote may be empty (no branch yet): a plain clone works.
            run(parent, auth, &["clone", "--quiet", remote, name])
        });
        if cloned.is_err() {
            let _ = std::fs::remove_dir_all(dir);
            std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
            run(dir, auth, &["init", "--quiet"])?;
            run(dir, auth, &["remote", "add", "origin", remote])?;
        }
        // Work on the backup branch whatever the remote's default branch is.
        let _ = run(dir, auth, &["checkout", "--quiet", "-B", branch]);
        Ok(repo)
    }

    pub fn has_head(&self) -> bool {
        run(
            &self.dir,
            &Auth::default(),
            &["rev-parse", "--verify", "--quiet", "HEAD"],
        )
        .is_ok()
    }

    fn remote_ref(&self) -> String {
        format!("origin/{}", self.branch)
    }

    fn has_remote_ref(&self) -> bool {
        run(
            &self.dir,
            &Auth::default(),
            &["rev-parse", "--verify", "--quiet", &self.remote_ref()],
        )
        .is_ok()
    }

    /// Stages everything and commits with `message` when something changed. Returns the new
    /// commit id, None when the tree is unchanged.
    pub fn commit_all(&self, message: &str) -> Result<Option<String>, String> {
        let a = Auth::default();
        run(&self.dir, &a, &["add", "-A"])?;
        let clean = base_command(&self.dir, &a)
            .args(["diff", "--cached", "--quiet"])
            .status()
            .map(|s| s.success())
            .unwrap_or(false);
        if clean && self.has_head() {
            return Ok(None);
        }
        if clean {
            // Nothing staged in a repository with no commit yet.
            return Ok(None);
        }
        run(
            &self.dir,
            &a,
            &["commit", "--quiet", "--no-verify", "-m", message],
        )?;
        Ok(Some(self.head()?))
    }

    pub fn head(&self) -> Result<String, String> {
        run(&self.dir, &Auth::default(), &["rev-parse", "HEAD"])
    }

    /// Local commits the remote does not have yet.
    pub fn pending_commits(&self) -> u32 {
        if !self.has_head() {
            return 0;
        }
        let range = if self.has_remote_ref() {
            format!("{}..HEAD", self.remote_ref())
        } else {
            "HEAD".into()
        };
        run(
            &self.dir,
            &Auth::default(),
            &["rev-list", "--count", &range],
        )
        .ok()
        .and_then(|s| s.parse().ok())
        .unwrap_or(0)
    }

    /// Fetches the remote branch. `Ok(false)` when the remote has no such branch yet.
    pub fn fetch(&self, auth: &Auth) -> Result<bool, String> {
        let spec = format!("+refs/heads/{0}:refs/remotes/origin/{0}", self.branch);
        match run(&self.dir, auth, &["fetch", "--quiet", "origin", &spec]) {
            Ok(_) => Ok(true),
            Err(e)
                if e.contains("couldn't find remote ref")
                    || e.contains("could not find remote ref") =>
            {
                Ok(false)
            }
            Err(e) => Err(e),
        }
    }

    /// Rebases local commits on the remote branch (local copy wins on overlaps). Returns `true`
    /// when the remote brought commits in (the caller rebuilds the index and the search index).
    pub fn rebase_on_remote(&self) -> Result<bool, String> {
        let a = Auth::default();
        if !self.has_remote_ref() {
            return Ok(false);
        }
        let remote = self.remote_ref();
        if !self.has_head() {
            run(&self.dir, &a, &["reset", "--quiet", "--hard", &remote])?;
            return Ok(true);
        }
        let behind: u32 = run(
            &self.dir,
            &a,
            &["rev-list", "--count", &format!("HEAD..{remote}")],
        )
        .ok()
        .and_then(|s| s.parse().ok())
        .unwrap_or(0);
        if behind == 0 {
            return Ok(false);
        }
        match run(
            &self.dir,
            &a,
            &["rebase", "--quiet", "-X", "theirs", &remote],
        ) {
            Ok(_) => Ok(true),
            Err(e) => {
                // A conflict -X cannot settle (a file deleted on one side, edited on the other):
                // keep every file, ours first.
                let _ = run(&self.dir, &a, &["rebase", "--abort"]);
                run(
                    &self.dir,
                    &a,
                    &["merge", "--quiet", "--no-edit", "-X", "ours", &remote],
                )
                .map(|_| true)
                .map_err(|m| format!("Could not merge the remote changes ({e}; {m})"))
            }
        }
    }

    pub fn push(&self, auth: &Auth) -> Result<PushOutcome, String> {
        if self.pending_commits() == 0 {
            return Ok(PushOutcome::UpToDate);
        }
        let spec = format!("HEAD:refs/heads/{}", self.branch);
        run(&self.dir, auth, &["push", "--quiet", "origin", &spec])?;
        // Keep the remote-tracking ref in step so `pending_commits` reads 0.
        let _ = run(
            &self.dir,
            &Auth::default(),
            &[
                "update-ref",
                &format!("refs/remotes/{}", self.remote_ref()),
                "HEAD",
            ],
        );
        Ok(PushOutcome::Pushed)
    }

    /// Paths changed between two commits (`from` None: every tracked file).
    pub fn changed_paths(&self, from: Option<&str>) -> Vec<String> {
        let a = Auth::default();
        let out = match from {
            Some(f) => run(&self.dir, &a, &["diff", "--name-only", f, "HEAD"]),
            None => run(&self.dir, &a, &["ls-files"]),
        };
        out.map(|s| s.lines().map(String::from).collect())
            .unwrap_or_default()
    }

    pub fn last_commit_time_ms(&self) -> Option<i64> {
        run(&self.dir, &Auth::default(), &["log", "-1", "--format=%ct"])
            .ok()
            .and_then(|s| s.parse::<i64>().ok())
            .map(|s| s * 1000)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn remotes_and_credentials() {
        assert!(valid_remote("git@github.com:me/fondation-memory.git"));
        assert!(valid_remote("https://github.com/me/fondation-memory.git"));
        assert!(valid_remote("ssh://git@host:22/x.git"));
        assert!(valid_remote("/tmp/bare.git"));
        assert!(valid_remote("/Users/me/Library/Application Support/x.git"));
        assert!(!valid_remote("me/fondation-memory"));
        assert!(!valid_remote("https://a b"));
        assert_eq!(
            strip_credentials("https://x:ghp_abc@github.com/a/b.git"),
            "https://github.com/a/b.git"
        );
        assert_eq!(
            strip_credentials("git@github.com:a/b.git"),
            "git@github.com:a/b.git"
        );
    }

    #[test]
    fn auth_debug_never_shows_the_token() {
        let a = Auth {
            https_token: Some("ghp_secret".into()),
        };
        assert_eq!(format!("{a:?}"), "Auth(<token>)");
    }

    #[test]
    fn network_errors_are_recognised() {
        assert!(is_network_error(
            "fatal: unable to access 'https://github.com/a/b.git/': Could not resolve host: github.com"
        ));
        assert!(!is_network_error("fatal: repository 'x' does not exist"));
    }
}
