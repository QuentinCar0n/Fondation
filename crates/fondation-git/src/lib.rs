use std::collections::HashMap;
use std::fs;
use std::path::{Component, Path, PathBuf};
use std::process::Command;

use fondation_auth::digest_push_hooks;
use fondation_protocol::{
    ContentSearchMatch, DiffFile, DiffHunk, DiffLine, DiffLineKind, FileContent, FileEntry,
    GitBranchRef, GitCommitInfo, GitStatusInfo, IssueSummary, PrCheckRun, PrComment,
    PullRequestDetail, PullRequestSummary, PushHookInfo, WorktreeInfo,
};
use parking_lot::Mutex;
use serde_json::Value;
use thiserror::Error;

#[derive(Debug, Error)]
pub enum GitError {
    #[error("git repository error: {0}")]
    Repo(String),
    #[error("git command failed: {0}")]
    Command(String),
    #[error("io error: {0}")]
    Io(#[from] std::io::Error),
    #[error("path escapes project root: {0}")]
    PathEscape(String),
    #[error("push hooks require human approval (digest={digest}): {hooks:?}")]
    HooksNeedApproval { digest: String, hooks: Vec<String> },
    #[error("forge CLI error: {0}")]
    Forge(String),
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

/// Safely resolves a relative path inside `root` preventing `..` escapes.
pub fn resolve_safe_path(root: &Path, rel: &str) -> Result<PathBuf, GitError> {
    let clean_rel = rel.trim_start_matches('/');
    let rel_path = Path::new(clean_rel);
    for c in rel_path.components() {
        if matches!(c, Component::ParentDir | Component::RootDir | Component::Prefix(_)) {
            return Err(GitError::PathEscape(rel.to_string()));
        }
    }
    Ok(if clean_rel.is_empty() {
        root.to_path_buf()
    } else {
        root.join(rel_path)
    })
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

    pub fn full_status(&self, root: &Path, hooks_approved_digest: Option<&str>) -> GitStatusInfo {
        let base = self.repo_status(root);
        if !base.is_repo {
            return GitStatusInfo {
                is_repo: false,
                branch: None,
                dirty_files: 0,
                ahead: 0,
                behind: 0,
                push_hooks: None,
            };
        }
        let (ahead, behind) = self.ahead_behind(root).unwrap_or((0, 0));
        let push_hooks = self
            .inspect_push_hooks(root)
            .ok()
            .flatten()
            .map(|(digest, hooks)| PushHookInfo {
                approved: hooks_approved_digest == Some(digest.as_str()),
                digest,
                hooks,
            });
        GitStatusInfo {
            is_repo: true,
            branch: base.branch,
            dirty_files: base.dirty_files,
            ahead,
            behind,
            push_hooks,
        }
    }

    fn ahead_behind(&self, root: &Path) -> Result<(u32, u32), GitError> {
        let out = Command::new("git")
            .arg("-C")
            .arg(root)
            .args(["rev-list", "--left-right", "--count", "@{u}...HEAD"])
            .output()?;
        if !out.status.success() {
            return Ok((0, 0));
        }
        let txt = String::from_utf8_lossy(&out.stdout);
        let mut parts = txt.split_whitespace();
        let behind = parts.next().and_then(|s| s.parse().ok()).unwrap_or(0);
        let ahead = parts.next().and_then(|s| s.parse().ok()).unwrap_or(0);
        Ok((ahead, behind))
    }

    pub fn list_refs(&self, root: &Path) -> Result<Vec<GitBranchRef>, GitError> {
        let out = Command::new("git")
            .arg("-C")
            .arg(root)
            .args([
                "for-each-ref",
                "--format=%(HEAD)|%(refname:short)|%(refname)",
                "refs/heads",
                "refs/remotes",
            ])
            .output()?;
        if !out.status.success() {
            return Ok(vec![]);
        }
        let mut refs = Vec::new();
        for line in String::from_utf8_lossy(&out.stdout).lines() {
            let mut parts = line.splitn(3, '|');
            let head = parts.next().unwrap_or("");
            let short = parts.next().unwrap_or("").to_string();
            let full = parts.next().unwrap_or("");
            if short.is_empty() || short.ends_with("/HEAD") {
                continue;
            }
            refs.push(GitBranchRef {
                name: short,
                is_current: head.trim() == "*",
                is_remote: full.starts_with("refs/remotes/"),
            });
        }
        Ok(refs)
    }

    pub fn create_branch(&self, root: &Path, name: &str, base: Option<&str>) -> Result<(), GitError> {
        let mut cmd = Command::new("git");
        cmd.arg("-C").arg(root).args(["checkout", "-b", name]);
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

    pub fn switch_branch(&self, root: &Path, name: &str) -> Result<(), GitError> {
        let out = Command::new("git")
            .arg("-C")
            .arg(root)
            .args(["checkout", name])
            .output()?;
        if !out.status.success() {
            return Err(GitError::Command(
                String::from_utf8_lossy(&out.stderr).trim().to_string(),
            ));
        }
        Ok(())
    }

    pub fn pull(&self, root: &Path) -> Result<String, GitError> {
        let out = Command::new("git")
            .arg("-C")
            .arg(root)
            .args(["pull", "--ff-only"])
            .output()?;
        if !out.status.success() {
            return Err(GitError::Command(
                String::from_utf8_lossy(&out.stderr).trim().to_string(),
            ));
        }
        Ok(String::from_utf8_lossy(&out.stdout).trim().to_string())
    }

    pub fn commit_all(&self, root: &Path, message: &str) -> Result<String, GitError> {
        let add = Command::new("git")
            .arg("-C")
            .arg(root)
            .args(["add", "-A"])
            .output()?;
        if !add.status.success() {
            return Err(GitError::Command(
                String::from_utf8_lossy(&add.stderr).trim().to_string(),
            ));
        }
        let out = Command::new("git")
            .arg("-C")
            .arg(root)
            .args(["commit", "-m", message])
            .output()?;
        if !out.status.success() {
            return Err(GitError::Command(
                String::from_utf8_lossy(&out.stderr).trim().to_string(),
            ));
        }
        Ok(String::from_utf8_lossy(&out.stdout).trim().to_string())
    }

    /// Pushes current branch ONLY if push hooks are absent or approved for the exact BLAKE3 digest.
    pub fn push(&self, root: &Path, approved_digest: Option<&str>) -> Result<String, GitError> {
        if let Some((digest, hooks)) = self.inspect_push_hooks(root)? {
            if approved_digest != Some(digest.as_str()) {
                return Err(GitError::HooksNeedApproval { digest, hooks });
            }
        }
        let out = Command::new("git")
            .arg("-C")
            .arg(root)
            .args(["push", "-u", "origin", "HEAD"])
            .output()?;
        if !out.status.success() {
            return Err(GitError::Command(
                String::from_utf8_lossy(&out.stderr).trim().to_string(),
            ));
        }
        Ok(String::from_utf8_lossy(&out.stderr).trim().to_string())
    }

    pub fn branch_commits(&self, root: &Path, limit: usize) -> Result<Vec<GitCommitInfo>, GitError> {
        let out = Command::new("git")
            .arg("-C")
            .arg(root)
            .args([
                "log",
                &format!("-n{limit}"),
                "--format=%H|%h|%s|%an|%cr",
            ])
            .output()?;
        if !out.status.success() {
            return Ok(vec![]);
        }
        let mut commits = Vec::new();
        for line in String::from_utf8_lossy(&out.stdout).lines() {
            let p: Vec<&str> = line.splitn(5, '|').collect();
            if p.len() == 5 {
                commits.push(GitCommitInfo {
                    sha: p[0].into(),
                    short_sha: p[1].into(),
                    message: p[2].into(),
                    author: p[3].into(),
                    relative_time: p[4].into(),
                });
            }
        }
        Ok(commits)
    }

    pub fn list_worktrees(&self, root: &Path) -> Result<Vec<WorktreeInfo>, GitError> {
        let out = Command::new("git")
            .arg("-C")
            .arg(root)
            .args(["worktree", "list", "--porcelain"])
            .output()?;
        if !out.status.success() {
            return Ok(vec![]);
        }
        let mut wts = Vec::new();
        let mut cur_path: Option<String> = None;
        let mut cur_sha = String::new();
        let mut cur_branch: Option<String> = None;
        for line in String::from_utf8_lossy(&out.stdout).lines() {
            if let Some(p) = line.strip_prefix("worktree ") {
                if let Some(path) = cur_path.take() {
                    wts.push(WorktreeInfo {
                        is_main: wts.is_empty(),
                        path,
                        branch: cur_branch.take(),
                        head_sha: std::mem::take(&mut cur_sha),
                    });
                }
                cur_path = Some(p.to_string());
            } else if let Some(s) = line.strip_prefix("HEAD ") {
                cur_sha = s.to_string();
            } else if let Some(b) = line.strip_prefix("branch ") {
                cur_branch = Some(b.trim_start_matches("refs/heads/").to_string());
            }
        }
        if let Some(path) = cur_path {
            wts.push(WorktreeInfo {
                is_main: wts.is_empty(),
                path,
                branch: cur_branch,
                head_sha: cur_sha,
            });
        }
        Ok(wts)
    }

    pub fn remove_worktree(&self, repo_root: &Path, worktree_path: &Path) -> Result<(), GitError> {
        let _lock = self.worktree_locks.lock();
        let out = Command::new("git")
            .arg("-C")
            .arg(repo_root)
            .args(["worktree", "remove", "--force"])
            .arg(worktree_path)
            .output()?;
        if !out.status.success() {
            return Err(GitError::Command(
                String::from_utf8_lossy(&out.stderr).trim().to_string(),
            ));
        }
        Ok(())
    }

    /// Parses unified git diff for the workspace (or against a specific ref) into DiffFile hunks.
    pub fn workspace_diff(&self, root: &Path) -> Result<Vec<DiffFile>, GitError> {
        self.diff_against(root, "HEAD")
    }

    pub fn diff_against(&self, root: &Path, target_ref: &str) -> Result<Vec<DiffFile>, GitError> {
        let out = Command::new("git")
            .arg("-C")
            .arg(root)
            .args(["diff", "--no-color", "--unified=3", target_ref])
            .output()?;
        if !out.status.success() {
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
            return Err(GitError::Command(
                "git add -A into temp index failed".into(),
            ));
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
        commit_cmd.arg("-C").arg(root).args([
            "commit-tree",
            &tree_oid,
            "-m",
            &format!("fondation checkpoint {thread_id}#{seq}"),
        ]);
        if let Some(p) = &head_parent {
            commit_cmd.args(["-p", p]);
        }
        let commit_out = commit_cmd.output()?;
        if !commit_out.status.success() {
            return Err(GitError::Command("git commit-tree failed".into()));
        }
        let commit_oid = String::from_utf8_lossy(&commit_out.stdout)
            .trim()
            .to_string();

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

    /// Restores the working tree files to a saved hidden checkpoint ref without changing HEAD/branch.
    pub fn restore_checkpoint(&self, root: &Path, git_ref: &str) -> Result<(), GitError> {
        let out = Command::new("git")
            .arg("-C")
            .arg(root)
            .args(["checkout", git_ref, "--", "."])
            .output()?;
        if !out.status.success() {
            return Err(GitError::Command(
                String::from_utf8_lossy(&out.stderr).trim().to_string(),
            ));
        }
        Ok(())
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
        let refs: Vec<(&str, &[u8])> = owned
            .iter()
            .map(|(n, b)| (n.as_str(), b.as_slice()))
            .collect();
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
        if let Some(parent) = worktree_path.parent() {
            fs::create_dir_all(parent)?;
        }
        let mut cmd = Command::new("git");
        cmd.arg("-C").arg(repo_root).args([
            "-c",
            "core.hooksPath=/dev/null",
            "worktree",
            "add",
            "-b",
            branch,
        ]);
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

    // ── Project Filesystem Explorer & Search ──

    pub fn list_entries(&self, root: &Path, rel_dir: &str) -> Result<Vec<FileEntry>, GitError> {
        let dir = resolve_safe_path(root, rel_dir)?;
        let mut entries = Vec::new();
        if !dir.is_dir() {
            return Ok(entries);
        }
        for entry in fs::read_dir(&dir)?.flatten() {
            let name = entry.file_name().to_string_lossy().to_string();
            if name == ".git" || name == "target" || name == "node_modules" || name == ".build" {
                continue;
            }
            let meta = entry.metadata().ok();
            let is_dir = meta.as_ref().map(|m| m.is_dir()).unwrap_or(false);
            let size_bytes = meta.as_ref().map(|m| m.len()).unwrap_or(0);
            let full = entry.path();
            let rel = full
                .strip_prefix(root)
                .unwrap_or(&full)
                .to_string_lossy()
                .to_string();
            entries.push(FileEntry {
                name,
                path: rel,
                is_dir,
                size_bytes,
            });
        }
        entries.sort_by(|a, b| b.is_dir.cmp(&a.is_dir).then_with(|| a.name.cmp(&b.name)));
        Ok(entries)
    }

    pub fn read_file(&self, root: &Path, rel_path: &str) -> Result<FileContent, GitError> {
        let path = resolve_safe_path(root, rel_path)?;
        let bytes = fs::read(&path)?;
        let size_bytes = bytes.len() as u64;
        if bytes.iter().take(1024).any(|&b| b == 0) {
            return Ok(FileContent {
                path: rel_path.to_string(),
                content: String::new(),
                size_bytes,
                is_binary: true,
            });
        }
        // Cap read at 512 KiB for crisp UI performance
        let cap = bytes.len().min(512 * 1024);
        let content = String::from_utf8_lossy(&bytes[..cap]).to_string();
        Ok(FileContent {
            path: rel_path.to_string(),
            content,
            size_bytes,
            is_binary: false,
        })
    }

    pub fn write_file(&self, root: &Path, rel_path: &str, content: &str) -> Result<(), GitError> {
        let path = resolve_safe_path(root, rel_path)?;
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent)?;
        }
        fs::write(&path, content.as_bytes())?;
        Ok(())
    }

    pub fn search_contents(
        &self,
        root: &Path,
        query: &str,
        limit: usize,
    ) -> Result<Vec<ContentSearchMatch>, GitError> {
        if query.trim().is_empty() {
            return Ok(vec![]);
        }
        let out = Command::new("git")
            .arg("-C")
            .arg(root)
            .args(["grep", "-n", "-i", "--max-count=5", "-F", query])
            .output();
        let mut hits = Vec::new();
        if let Ok(o) = out {
            if o.status.success() {
                for line in String::from_utf8_lossy(&o.stdout).lines().take(limit) {
                    let mut p = line.splitn(3, ':');
                    if let (Some(path), Some(ln), Some(txt)) = (p.next(), p.next(), p.next()) {
                        hits.push(ContentSearchMatch {
                            path: path.to_string(),
                            line_number: ln.parse().unwrap_or(1),
                            line_text: txt.trim().chars().take(160).collect(),
                        });
                    }
                }
                return Ok(hits);
            }
        }
        Ok(hits)
    }

    // ── GitHub Pull Requests & Issues via `gh` CLI JSON API ──

    pub fn list_pull_requests(
        &self,
        root: &Path,
        state: &str,
        limit: usize,
    ) -> Result<Vec<PullRequestSummary>, GitError> {
        let out = Command::new("gh")
            .current_dir(root)
            .args([
                "pr",
                "list",
                "--state",
                state,
                "--limit",
                &limit.to_string(),
                "--json",
                "number,title,state,author,headRefName,baseRefName,url,isDraft,reviewDecision,additions,deletions,updatedAt",
            ])
            .output()
            .map_err(|e| GitError::Forge(e.to_string()))?;
        if !out.status.success() {
            return Err(GitError::Forge(
                String::from_utf8_lossy(&out.stderr).trim().to_string(),
            ));
        }
        let arr: Vec<Value> =
            serde_json::from_slice(&out.stdout).map_err(|e| GitError::Forge(e.to_string()))?;
        Ok(arr.into_iter().map(parse_pr_summary).collect())
    }

    pub fn get_pull_request(
        &self,
        root: &Path,
        number: u64,
    ) -> Result<PullRequestDetail, GitError> {
        let out = Command::new("gh")
            .current_dir(root)
            .args([
                "pr",
                "view",
                &number.to_string(),
                "--json",
                "number,title,state,body,author,headRefName,baseRefName,url,isDraft,reviewDecision,additions,deletions,updatedAt,statusCheckRollup,comments",
            ])
            .output()
            .map_err(|e| GitError::Forge(e.to_string()))?;
        if !out.status.success() {
            return Err(GitError::Forge(
                String::from_utf8_lossy(&out.stderr).trim().to_string(),
            ));
        }
        let val: Value =
            serde_json::from_slice(&out.stdout).map_err(|e| GitError::Forge(e.to_string()))?;
        let summary = parse_pr_summary(val.clone());
        let body = val
            .get("body")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_string();
        let checks = val
            .get("statusCheckRollup")
            .and_then(Value::as_array)
            .map(|a| {
                a.iter()
                    .map(|c| PrCheckRun {
                        name: c
                            .get("name")
                            .or_else(|| c.get("context"))
                            .and_then(Value::as_str)
                            .unwrap_or("check")
                            .to_string(),
                        status: c
                            .get("status")
                            .or_else(|| c.get("state"))
                            .and_then(Value::as_str)
                            .unwrap_or("COMPLETED")
                            .to_string(),
                        conclusion: c
                            .get("conclusion")
                            .and_then(Value::as_str)
                            .map(String::from),
                        details_url: c
                            .get("detailsUrl")
                            .or_else(|| c.get("targetUrl"))
                            .and_then(Value::as_str)
                            .map(String::from),
                    })
                    .collect()
            })
            .unwrap_or_default();
        let comments = val
            .get("comments")
            .and_then(Value::as_array)
            .map(|a| {
                a.iter()
                    .map(|c| PrComment {
                        author: c
                            .pointer("/author/login")
                            .and_then(Value::as_str)
                            .unwrap_or("unknown")
                            .to_string(),
                        body: c
                            .get("body")
                            .and_then(Value::as_str)
                            .unwrap_or_default()
                            .to_string(),
                        created_at: c
                            .get("createdAt")
                            .and_then(Value::as_str)
                            .unwrap_or_default()
                            .to_string(),
                    })
                    .collect()
            })
            .unwrap_or_default();
        Ok(PullRequestDetail {
            summary,
            body,
            checks,
            comments,
        })
    }

    pub fn create_pull_request(
        &self,
        root: &Path,
        title: &str,
        body: &str,
        base: Option<&str>,
        draft: bool,
    ) -> Result<String, GitError> {
        let mut cmd = Command::new("gh");
        cmd.current_dir(root)
            .args(["pr", "create", "--title", title, "--body", body]);
        if let Some(b) = base {
            cmd.args(["--base", b]);
        }
        if draft {
            cmd.arg("--draft");
        }
        let out = cmd.output().map_err(|e| GitError::Forge(e.to_string()))?;
        if !out.status.success() {
            return Err(GitError::Forge(
                String::from_utf8_lossy(&out.stderr).trim().to_string(),
            ));
        }
        Ok(String::from_utf8_lossy(&out.stdout).trim().to_string())
    }

    pub fn merge_pull_request(
        &self,
        root: &Path,
        number: u64,
        method: &str,
    ) -> Result<String, GitError> {
        let flag = match method {
            "rebase" => "--rebase",
            "merge" => "--merge",
            _ => "--squash",
        };
        let out = Command::new("gh")
            .current_dir(root)
            .args(["pr", "merge", &number.to_string(), flag])
            .output()
            .map_err(|e| GitError::Forge(e.to_string()))?;
        if !out.status.success() {
            return Err(GitError::Forge(
                String::from_utf8_lossy(&out.stderr).trim().to_string(),
            ));
        }
        Ok(String::from_utf8_lossy(&out.stdout).trim().to_string())
    }

    pub fn review_pull_request(
        &self,
        root: &Path,
        number: u64,
        event: &str,
        body: &str,
    ) -> Result<String, GitError> {
        let flag = match event {
            "approve" => "--approve",
            "request_changes" => "--request-changes",
            _ => "--comment",
        };
        let out = Command::new("gh")
            .current_dir(root)
            .args(["pr", "review", &number.to_string(), flag, "--body", body])
            .output()
            .map_err(|e| GitError::Forge(e.to_string()))?;
        if !out.status.success() {
            return Err(GitError::Forge(
                String::from_utf8_lossy(&out.stderr).trim().to_string(),
            ));
        }
        Ok("review submitted".into())
    }

    pub fn list_issues(
        &self,
        root: &Path,
        state: &str,
        limit: usize,
    ) -> Result<Vec<IssueSummary>, GitError> {
        let out = Command::new("gh")
            .current_dir(root)
            .args([
                "issue",
                "list",
                "--state",
                state,
                "--limit",
                &limit.to_string(),
                "--json",
                "number,title,state,author,labels,url,updatedAt",
            ])
            .output()
            .map_err(|e| GitError::Forge(e.to_string()))?;
        if !out.status.success() {
            return Err(GitError::Forge(
                String::from_utf8_lossy(&out.stderr).trim().to_string(),
            ));
        }
        let arr: Vec<Value> =
            serde_json::from_slice(&out.stdout).map_err(|e| GitError::Forge(e.to_string()))?;
        Ok(arr
            .into_iter()
            .map(|v| IssueSummary {
                number: v.get("number").and_then(Value::as_u64).unwrap_or(0),
                title: v
                    .get("title")
                    .and_then(Value::as_str)
                    .unwrap_or_default()
                    .into(),
                state: v
                    .get("state")
                    .and_then(Value::as_str)
                    .unwrap_or("OPEN")
                    .into(),
                author: v
                    .pointer("/author/login")
                    .and_then(Value::as_str)
                    .unwrap_or("unknown")
                    .into(),
                labels: v
                    .get("labels")
                    .and_then(Value::as_array)
                    .map(|a| {
                        a.iter()
                            .filter_map(|l| l.get("name").and_then(Value::as_str).map(String::from))
                            .collect()
                    })
                    .unwrap_or_default(),
                url: v
                    .get("url")
                    .and_then(Value::as_str)
                    .unwrap_or_default()
                    .into(),
                updated_at: v
                    .get("updatedAt")
                    .and_then(Value::as_str)
                    .unwrap_or_default()
                    .into(),
            })
            .collect())
    }

    pub fn create_issue(&self, root: &Path, title: &str, body: &str) -> Result<String, GitError> {
        let out = Command::new("gh")
            .current_dir(root)
            .args(["issue", "create", "--title", title, "--body", body])
            .output()
            .map_err(|e| GitError::Forge(e.to_string()))?;
        if !out.status.success() {
            return Err(GitError::Forge(
                String::from_utf8_lossy(&out.stderr).trim().to_string(),
            ));
        }
        Ok(String::from_utf8_lossy(&out.stdout).trim().to_string())
    }

    pub fn ci_logs(&self, root: &Path, run_id: Option<&str>) -> Result<String, GitError> {
        let mut cmd = Command::new("gh");
        cmd.current_dir(root).args(["run", "view"]);
        if let Some(id) = run_id {
            cmd.arg(id);
        }
        cmd.arg("--log-failed");
        let out = cmd.output().map_err(|e| GitError::Forge(e.to_string()))?;
        Ok(String::from_utf8_lossy(&out.stdout)
            .chars()
            .take(32_000)
            .collect())
    }
}

fn parse_pr_summary(v: Value) -> PullRequestSummary {
    PullRequestSummary {
        number: v.get("number").and_then(Value::as_u64).unwrap_or(0),
        title: v
            .get("title")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .into(),
        state: v
            .get("state")
            .and_then(Value::as_str)
            .unwrap_or("OPEN")
            .into(),
        author: v
            .pointer("/author/login")
            .and_then(Value::as_str)
            .unwrap_or("unknown")
            .into(),
        head_ref: v
            .get("headRefName")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .into(),
        base_ref: v
            .get("baseRefName")
            .and_then(Value::as_str)
            .unwrap_or("main")
            .into(),
        url: v
            .get("url")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .into(),
        is_draft: v.get("isDraft").and_then(Value::as_bool).unwrap_or(false),
        review_decision: v
            .get("reviewDecision")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .map(String::from),
        additions: v.get("additions").and_then(Value::as_u64).unwrap_or(0) as u32,
        deletions: v.get("deletions").and_then(Value::as_u64).unwrap_or(0) as u32,
        updated_at: v
            .get("updatedAt")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .into(),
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
    fn gix_status_checkpoint_restore_and_fs_guard_work() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path();
        Command::new("git")
            .arg("-C")
            .arg(p)
            .args(["init", "-b", "main"])
            .status()
            .unwrap();
        Command::new("git")
            .arg("-C")
            .arg(p)
            .args(["config", "user.email", "test@fondation.dev"])
            .status()
            .unwrap();
        Command::new("git")
            .arg("-C")
            .arg(p)
            .args(["config", "user.name", "Fondation"])
            .status()
            .unwrap();
        fs::write(p.join("hello.rs"), "fn main() {}\n").unwrap();
        Command::new("git")
            .arg("-C")
            .arg(p)
            .args(["add", "."])
            .status()
            .unwrap();
        Command::new("git")
            .arg("-C")
            .arg(p)
            .args(["commit", "-m", "init"])
            .status()
            .unwrap();

        fs::write(p.join("hello.rs"), "fn main() {\n    println!(\"v1\");\n}\n").unwrap();

        let svc = GitService::default();
        let st = svc.repo_status(p);
        assert!(st.is_repo);
        assert_eq!(st.branch.as_deref(), Some("main"));

        let cp = svc.capture_checkpoint(p, "t1", 1).unwrap();
        assert_eq!(cp.git_ref, "refs/fondation/checkpoints/t1/1");
        assert!(cp.added >= 2);

        // Mutate further and restore back to checkpoint 1
        fs::write(p.join("hello.rs"), "BROKEN\n").unwrap();
        svc.restore_checkpoint(p, &cp.git_ref).unwrap();
        assert!(fs::read_to_string(p.join("hello.rs")).unwrap().contains("v1"));

        // Safe FS read/write & path escape rejection
        assert!(resolve_safe_path(p, "../etc/passwd").is_err());
        let entries = svc.list_entries(p, "").unwrap();
        assert!(entries.iter().any(|e| e.name == "hello.rs"));
        let content = svc.read_file(p, "hello.rs").unwrap();
        assert!(content.content.contains("v1"));
    }

    #[test]
    fn push_hooks_block_without_matching_digest() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path();
        Command::new("git").arg("-C").arg(p).args(["init", "-b", "main"]).status().unwrap();
        fs::write(p.join(".git/hooks/pre-push"), "#!/bin/sh\necho check\n").unwrap();
        let svc = GitService::default();
        let err = svc.push(p, None).unwrap_err();
        assert!(matches!(err, GitError::HooksNeedApproval { .. }));
    }
}
