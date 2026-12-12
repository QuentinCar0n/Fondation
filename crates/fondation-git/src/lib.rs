use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

use fondation_auth::digest_push_hooks;
use fondation_protocol::{DiffFile, DiffHunk, DiffLine, DiffLineKind};
use parking_lot::Mutex;
use thiserror::Error;

#[derive(Debug, Error)]
pub enum GitError {
    #[error("git repository error: {0}")]
    Repo(String),
    #[error("git command failed: {0}")]
    Command(String),
    #[error("io error: {0}")]
    Io(#[from] std::io::Error),
    #[error("push hooks require human approval (digest={digest}): {hooks:?}")]
    HooksNeedApproval { digest: String, hooks: Vec<String> },
}

#[derive(Debug, Clone)]
pub struct RepoStatus {
    pub branch: Option<String>,
    pub is_repo: bool,
    pub dirty_files: usize,
}

#[derive(Debug, Clone)]
pub struct CheckpointResult {
    pub checkpoint_id: String,
    pub git_ref: String,
    pub added: u32,
    pub removed: u32,
}

/// RAII temporary index guard — guarantees zero leaked tmp_objdir / temp index files (T3 #26227).
struct TempIndexGuard {
    dir: tempfile::TempDir,
}

impl TempIndexGuard {
    fn new() -> Result<Self, GitError> {
        Ok(Self {
            dir: tempfile::tempdir()?,
        })
    }
    fn index_path(&self) -> PathBuf {
        self.dir.path().join("fondation.index")
    }
}

pub struct GitService {
    worktree_locks: Mutex<HashMap<PathBuf, ()>>,
}

impl Default for GitService {
    fn default() -> Self {
        Self {
            worktree_locks: Mutex::new(HashMap::new()),
        }
    }
}

impl GitService {
    /// Fast read-only status & branch inspection using `gix` (no subprocess fork).
    pub fn repo_status(&self, root: &Path) -> RepoStatus {
        match gix::discover(root) {
            Ok(repo) => {
                let branch = repo
                    .head_name()
                    .ok()
                    .flatten()
                    .map(|r| r.shorten().to_string());
                let dirty_files = repo
                    .status(gix::progress::Discard)
                    .ok()
                    .and_then(|p| p.into_index_worktree_iter(None).ok())
                    .map(|iter| iter.filter_map(Result::ok).count())
                    .unwrap_or(0);
                RepoStatus {
                    branch,
                    is_repo: true,
                    dirty_files,
                }
            }
            Err(_) => RepoStatus {
                branch: None,
                is_repo: false,
                dirty_files: 0,
            },
        }
    }

    /// Parses unified git diff for the workspace into structured DiffFile hunks.
    pub fn workspace_diff(&self, root: &Path) -> Result<Vec<DiffFile>, GitError> {
        let out = Command::new("git")
            .arg("-C")
            .arg(root)
            .args(["diff", "--no-color", "--unified=3", "HEAD"])
            .output()?;
        if !out.status.success() {
            // Fallback for unborn HEAD (initial repo without commits)
            let out2 = Command::new("git")
                .arg("-C")
                .arg(root)
                .args(["diff", "--no-color", "--unified=3"])
                .output()?;
            return Ok(parse_unified_diff(&String::from_utf8_lossy(&out2.stdout)));
        }
        Ok(parse_unified_diff(&String::from_utf8_lossy(&out.stdout)))
    }

    /// Captures a hidden Git checkpoint ref (`refs/fondation/checkpoints/<thread>/<n>`)
    /// without mutating the user's index, branch, or working tree.
    pub fn capture_checkpoint(
        &self,
        root: &Path,
        thread_id: &str,
        seq: u64,
    ) -> Result<CheckpointResult, GitError> {
        let guard = TempIndexGuard::new()?;
        let idx = guard.index_path();

        let status = Command::new("git")
            .arg("-C")
            .arg(root)
            .env("GIT_INDEX_FILE", &idx)
            .args(["add", "-A"])
            .status()?;
        if !status.success() {
            return Err(GitError::Command("git add -A into temp index failed".into()));
        }

        let tree_out = Command::new("git")
            .arg("-C")
            .arg(root)
            .env("GIT_INDEX_FILE", &idx)
            .arg("write-tree")
            .output()?;
        if !tree_out.status.success() {
            return Err(GitError::Command("git write-tree failed".into()));
        }
        let tree_oid = String::from_utf8_lossy(&tree_out.stdout).trim().to_string();

        let head_parent = Command::new("git")
            .arg("-C")
            .arg(root)
            .args(["rev-parse", "--verify", "HEAD"])
            .output()
            .ok()
            .filter(|o| o.status.success())
            .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string());

        let mut commit_cmd = Command::new("git");
        commit_cmd
            .arg("-C")
            .arg(root)
            .args(["commit-tree", &tree_oid, "-m", &format!("fondation checkpoint {thread_id}#{seq}")]);
        if let Some(p) = &head_parent {
            commit_cmd.args(["-p", p]);
        }
        let commit_out = commit_cmd.output()?;
        if !commit_out.status.success() {
            return Err(GitError::Command("git commit-tree failed".into()));
        }
        let commit_oid = String::from_utf8_lossy(&commit_out.stdout).trim().to_string();

        let git_ref = format!("refs/fondation/checkpoints/{thread_id}/{seq}");
        let upd = Command::new("git")
            .arg("-C")
            .arg(root)
            .args(["update-ref", &git_ref, &commit_oid])
            .status()?;
        if !upd.success() {
            return Err(GitError::Command("git update-ref failed".into()));
        }

        let diffs = self.workspace_diff(root).unwrap_or_default();
        let added: u32 = diffs.iter().map(|d| d.added).sum();
        let removed: u32 = diffs.iter().map(|d| d.removed).sum();

        Ok(CheckpointResult {
            checkpoint_id: format!("cp_{}_{}", thread_id, seq),
            git_ref,
            added,
            removed,
        })
    }

    /// Scans repository push hooks (`pre-push`, `reference-transaction`) and computes BLAKE3 digest.
    pub fn inspect_push_hooks(&self, root: &Path) -> Result<Option<(String, Vec<String>)>, GitError> {
        let hooks_dir = root.join(".git/hooks");
        let mut owned: Vec<(String, Vec<u8>)> = Vec::new();
        for name in ["pre-push", "reference-transaction"] {
            let p = hooks_dir.join(name);
            if p.is_file() {
                owned.push((name.to_string(), fs::read(&p)?));
            }
        }
        if owned.is_empty() {
            return Ok(None);
        }
        let refs: Vec<(&str, &[u8])> = owned.iter().map(|(n, b)| (n.as_str(), b.as_slice())).collect();
        let digest = digest_push_hooks(&refs);
        let names = owned.into_iter().map(|(n, _)| n).collect();
        Ok(Some((digest, names)))
    }

    pub fn create_worktree(
        &self,
        repo_root: &Path,
        worktree_path: &Path,
        branch: &str,
        base: Option<&str>,
    ) -> Result<(), GitError> {
        let _lock = self.worktree_locks.lock();
        let mut cmd = Command::new("git");
        cmd.arg("-C")
            .arg(repo_root)
            .args(["-c", "core.hooksPath=/dev/null", "worktree", "add", "-b", branch]);
        cmd.arg(worktree_path);
        if let Some(b) = base {
            cmd.arg(b);
        }
        let out = cmd.output()?;
        if !out.status.success() {
            return Err(GitError::Command(
                String::from_utf8_lossy(&out.stderr).trim().to_string(),
            ));
        }
        Ok(())
    }
}

pub fn parse_unified_diff(raw: &str) -> Vec<DiffFile> {
    let mut files: Vec<DiffFile> = Vec::new();
    let mut current: Option<DiffFile> = None;
    let mut cur_hunk: Option<DiffHunk> = None;
    let mut old_ln: u32 = 0;
    let mut new_ln: u32 = 0;

    let flush_hunk = |f: &mut Option<DiffFile>, h: &mut Option<DiffHunk>| {
        if let (Some(file), Some(hunk)) = (f.as_mut(), h.take()) {
            file.hunks.push(hunk);
        }
    };

    for line in raw.lines() {
        if let Some(rest) = line.strip_prefix("diff --git ") {
            flush_hunk(&mut current, &mut cur_hunk);
            if let Some(f) = current.take() {
                files.push(f);
            }
            let path = rest
                .split_whitespace()
                .nth(1)
                .map(|s| s.trim_start_matches("b/").to_string())
                .unwrap_or_default();
            current = Some(DiffFile {
                path,
                status: "modified".into(),
                added: 0,
                removed: 0,
                hunks: Vec::new(),
            });
        } else if line.starts_with("new file mode") {
            if let Some(f) = current.as_mut() {
                f.status = "added".into();
            }
        } else if line.starts_with("deleted file mode") {
            if let Some(f) = current.as_mut() {
                f.status = "deleted".into();
            }
        } else if line.starts_with("@@ ") {
            flush_hunk(&mut current, &mut cur_hunk);
            let (o, n) = parse_hunk_starts(line);
            old_ln = o;
            new_ln = n;
            cur_hunk = Some(DiffHunk {
                header: line.to_string(),
                lines: Vec::new(),
            });
        } else if let (Some(f), Some(h)) = (current.as_mut(), cur_hunk.as_mut()) {
            if let Some(c) = line.strip_prefix('+') {
                f.added += 1;
                h.lines.push(DiffLine {
                    kind: DiffLineKind::Add,
                    old_line: None,
                    new_line: Some(new_ln),
                    content: c.to_string(),
                });
                new_ln += 1;
            } else if let Some(c) = line.strip_prefix('-') {
                f.removed += 1;
                h.lines.push(DiffLine {
                    kind: DiffLineKind::Del,
                    old_line: Some(old_ln),
                    new_line: None,
                    content: c.to_string(),
                });
                old_ln += 1;
            } else if let Some(c) = line.strip_prefix(' ') {
                h.lines.push(DiffLine {
                    kind: DiffLineKind::Context,
                    old_line: Some(old_ln),
                    new_line: Some(new_ln),
                    content: c.to_string(),
                });
                old_ln += 1;
                new_ln += 1;
            }
        }
    }
    flush_hunk(&mut current, &mut cur_hunk);
    if let Some(f) = current {
        files.push(f);
    }
    files
}

fn parse_hunk_starts(header: &str) -> (u32, u32) {
    let mut old_s = 1;
    let mut new_s = 1;
    for tok in header.split_whitespace() {
        if let Some(rest) = tok.strip_prefix('-') {
            if let Some(num) = rest.split(',').next().and_then(|s| s.parse().ok()) {
                old_s = num;
            }
        } else if let Some(rest) = tok.strip_prefix('+') {
            if let Some(num) = rest.split(',').next().and_then(|s| s.parse().ok()) {
                new_s = num;
            }
        }
    }
    (old_s, new_s)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn gix_status_and_raii_checkpoint_work() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path();
        Command::new("git").arg("-C").arg(p).args(["init", "-b", "main"]).status().unwrap();
        Command::new("git").arg("-C").arg(p).args(["config", "user.email", "test@fondation.dev"]).status().unwrap();
        Command::new("git").arg("-C").arg(p).args(["config", "user.name", "Fondation"]).status().unwrap();
        fs::write(p.join("hello.rs"), "fn main() {}\n").unwrap();
        Command::new("git").arg("-C").arg(p).args(["add", "."]).status().unwrap();
        Command::new("git").arg("-C").arg(p).args(["commit", "-m", "init"]).status().unwrap();

        fs::write(p.join("hello.rs"), "fn main() {\n    println!(\"hi\");\n}\n").unwrap();

        let svc = GitService::default();
        let st = svc.repo_status(p);
        assert!(st.is_repo);
        assert_eq!(st.branch.as_deref(), Some("main"));

        let cp = svc.capture_checkpoint(p, "t1", 1).unwrap();
        assert_eq!(cp.git_ref, "refs/fondation/checkpoints/t1/1");
        assert!(cp.added >= 2);
    }
}
