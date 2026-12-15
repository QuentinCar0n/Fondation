pub mod conflicts;
pub mod forge;
pub mod sources;

use std::collections::HashMap;
use std::fs;
use std::path::{Component, Path, PathBuf};
use std::process::Command;
use std::sync::Arc;
use std::time::{Duration, Instant};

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
    /// Refus de précondition (ex. tête de PR changée avant une fusion) : HTTP 409.
    #[error("{0}")]
    Conflict(String),
}

/// Résultat d'un pull (T3 `pullResult` : « Updated {ref} from {upstream} » / « {ref} is already synchronized. »).
#[derive(Debug, Clone, serde::Serialize, PartialEq, Eq)]
pub struct PullSummary {
    pub status: String,
    pub ref_name: String,
    pub upstream_ref: Option<String>,
    pub output: String,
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

/// RAII temporary index guard: guarantees zero leaked tmp_objdir / temp index files (T3 #26227).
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

    /// Temp index seeded with the repository's own index (when it has one). The real index is
    /// never written: every command that receives this path runs with `GIT_INDEX_FILE`.
    fn seeded(root: &Path) -> Result<Self, GitError> {
        let guard = Self::new()?;
        if let Ok(repo) = gix::discover(root) {
            let _ = fs::copy(repo.index_path(), guard.index_path());
        }
        Ok(guard)
    }
}

/// Folder name, relative to a repository root, that older Fondation builds used for thread
/// worktrees. Kept out of `git add -A` and listed in `.git/info/exclude`.
pub const LEGACY_WORKTREES_DIR: &str = ".fondation-worktrees";

/// Temp index in which every untracked, non-ignored file is recorded as intent-to-add, so a
/// `git diff <rev>` against the working tree also lists new files (T3 shows them in the diff
/// panel). `None` when git refuses: the caller then diffs with the real index.
fn untracked_aware_index(root: &Path) -> Option<TempIndexGuard> {
    let guard = TempIndexGuard::seeded(root).ok()?;
    let ok = Command::new("git")
        .arg("-C")
        .arg(root)
        .env("GIT_INDEX_FILE", guard.index_path())
        .args(["add", "--intent-to-add", "--", "."])
        .stderr(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .status()
        .ok()?
        .success();
    ok.then_some(guard)
}

pub struct GitService {
    worktree_locks: Mutex<HashMap<PathBuf, ()>>,
    /// `(HEAD, upstream)` -> `(ahead, behind)`. Pure function of the two commit ids, so the
    /// entry can never go stale: a new commit or fetch changes the key.
    ahead_behind_cache: Mutex<HashMap<(gix::ObjectId, gix::ObjectId), (u32, u32)>>,
    /// File list used by `search_files`, reused for `FILE_LIST_TTL` (search-as-you-type
    /// fires one request per keystroke; each `git ls-files` costs a process spawn).
    #[allow(clippy::type_complexity)]
    file_list_cache: Mutex<HashMap<PathBuf, (Instant, Arc<Vec<String>>)>>,
}

/// How long a `search_files` file list is reused before `git ls-files` runs again.
const FILE_LIST_TTL: Duration = Duration::from_secs(2);

impl Default for GitService {
    fn default() -> Self {
        Self {
            worktree_locks: Mutex::new(HashMap::new()),
            ahead_behind_cache: Mutex::new(HashMap::new()),
            file_list_cache: Mutex::new(HashMap::new()),
        }
    }
}

/// Safely resolves a relative path inside `root` preventing `..` escapes.
pub fn resolve_safe_path(root: &Path, rel: &str) -> Result<PathBuf, GitError> {
    let clean_rel = rel.trim_start_matches('/');
    let rel_path = Path::new(clean_rel);
    for c in rel_path.components() {
        if matches!(
            c,
            Component::ParentDir | Component::RootDir | Component::Prefix(_)
        ) {
            return Err(GitError::PathEscape(rel.to_string()));
        }
    }
    Ok(if clean_rel.is_empty() {
        root.to_path_buf()
    } else {
        root.join(rel_path)
    })
}

/// Parcours disque de secours (hors dépôt git) pour `search_files`.
fn walk_files(root: &Path, dir: &Path, out: &mut Vec<String>, cap: usize) {
    let Ok(rd) = fs::read_dir(dir) else { return };
    for entry in rd.flatten() {
        if out.len() >= cap {
            return;
        }
        let name = entry.file_name().to_string_lossy().to_string();
        if matches!(
            name.as_str(),
            ".git" | "target" | "node_modules" | ".build" | "DerivedData"
        ) {
            continue;
        }
        let path = entry.path();
        if path.is_dir() {
            walk_files(root, &path, out, cap);
        } else if let Ok(rel) = path.strip_prefix(root) {
            out.push(rel.to_string_lossy().replace('\\', "/"));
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

    /// Cheap repository check (opens the repo, does not walk the worktree).
    pub fn is_repo(&self, root: &Path) -> bool {
        gix::discover(root).is_ok()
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
                has_upstream: false,
                has_remote: false,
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
            has_upstream: matches!(Self::head_and_upstream(root), Some(Some(_))),
            has_remote: gix::discover(root)
                .map(|r| !r.remote_names().is_empty())
                .unwrap_or(false),
        }
    }

    fn ahead_behind(&self, root: &Path) -> Result<(u32, u32), GitError> {
        // Resolve HEAD and its upstream in-process (no fork). `None` = no upstream at all,
        // which is exactly when `git rev-list @{u}...HEAD` fails and we report (0, 0).
        match Self::head_and_upstream(root) {
            Some(Some(key)) => {
                if let Some(hit) = self.ahead_behind_cache.lock().get(&key) {
                    return Ok(*hit);
                }
                let counts = self.ahead_behind_spawn(root)?;
                let mut cache = self.ahead_behind_cache.lock();
                if cache.len() > 256 {
                    cache.clear();
                }
                cache.insert(key, counts);
                Ok(counts)
            }
            Some(None) => Ok((0, 0)),
            None => self.ahead_behind_spawn(root),
        }
    }

    /// `Some(Some((head, upstream)))` when both resolve, `Some(None)` when the current branch
    /// has no upstream configured (or HEAD is detached / unborn), `None` when unsure.
    fn head_and_upstream(root: &Path) -> Option<Option<(gix::ObjectId, gix::ObjectId)>> {
        let repo = gix::discover(root).ok()?;
        let Ok(head) = repo.head_id() else {
            return Some(None);
        };
        let Some(name) = repo.head_name().ok()? else {
            return Some(None);
        };
        repo.branch_remote_ref_name(name.as_ref(), gix::remote::Direction::Fetch)
            .is_some()
            .then_some(())
            .map_or(Some(None), |_| {
                let tracking = repo
                    .branch_remote_tracking_ref_name(name.as_ref(), gix::remote::Direction::Fetch)?
                    .ok()?;
                let upstream = repo
                    .find_reference(tracking.as_ref())
                    .ok()?
                    .peel_to_id_in_place()
                    .ok()?
                    .detach();
                Some(Some((head.detach(), upstream)))
            })
    }

    fn ahead_behind_spawn(&self, root: &Path) -> Result<(u32, u32), GitError> {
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
                "--format=%(HEAD)|%(refname:short)|%(refname)|%(worktreepath)",
                "refs/heads",
                "refs/remotes",
            ])
            .output()?;
        if !out.status.success() {
            return Ok(vec![]);
        }
        let mut refs = Vec::new();
        for line in String::from_utf8_lossy(&out.stdout).lines() {
            let mut parts = line.splitn(4, '|');
            let head = parts.next().unwrap_or("");
            let short = parts.next().unwrap_or("").to_string();
            let full = parts.next().unwrap_or("");
            let worktree = parts.next().unwrap_or("").trim();
            if short.is_empty() || short.ends_with("/HEAD") {
                continue;
            }
            refs.push(GitBranchRef {
                name: short,
                is_current: head.trim() == "*",
                is_remote: full.starts_with("refs/remotes/"),
                worktree_path: (!worktree.is_empty()).then(|| worktree.to_string()),
            });
        }
        Ok(refs)
    }

    pub fn create_branch(
        &self,
        root: &Path,
        name: &str,
        base: Option<&str>,
    ) -> Result<(), GitError> {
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

    /// `git pull --ff-only` et son résultat façon T3 : `pulled` ou `up_to_date`, la branche et son amont.
    pub fn pull_summary(&self, root: &Path) -> Result<PullSummary, GitError> {
        let rev = |args: &[&str]| -> Option<String> {
            let o = Command::new("git")
                .arg("-C")
                .arg(root)
                .args(args)
                .output()
                .ok()?;
            o.status
                .success()
                .then(|| String::from_utf8_lossy(&o.stdout).trim().to_string())
                .filter(|s| !s.is_empty())
        };
        let before = rev(&["rev-parse", "HEAD"]);
        let output = self.pull(root)?;
        let after = rev(&["rev-parse", "HEAD"]);
        Ok(PullSummary {
            status: if before == after {
                "up_to_date"
            } else {
                "pulled"
            }
            .into(),
            ref_name: rev(&["symbolic-ref", "--quiet", "--short", "HEAD"])
                .unwrap_or_else(|| "HEAD".into()),
            upstream_ref: rev(&["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"]),
            output,
        })
    }

    pub fn commit_all(&self, root: &Path, message: &str) -> Result<String, GitError> {
        // Never stage thread worktrees left inside the checkout by older builds: `git add -A`
        // would record them as gitlinks (mode 160000) in the main branch.
        let exclude = format!(":(exclude){LEGACY_WORKTREES_DIR}");
        let add = Command::new("git")
            .arg("-C")
            .arg(root)
            .args(["add", "-A", "--", ".", exclude.as_str()])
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
        if let Some((digest, hooks)) = self.inspect_push_hooks(root)?
            && approved_digest != Some(digest.as_str())
        {
            return Err(GitError::HooksNeedApproval { digest, hooks });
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

    pub fn branch_commits(
        &self,
        root: &Path,
        limit: usize,
    ) -> Result<Vec<GitCommitInfo>, GitError> {
        let out = Command::new("git")
            .arg("-C")
            .arg(root)
            .args(["log", &format!("-n{limit}"), "--format=%H|%h|%s|%an|%cr"])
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
        let ita = untracked_aware_index(root);
        let mut cmd = Command::new("git");
        cmd.arg("-C").arg(root);
        if let Some(g) = &ita {
            cmd.env("GIT_INDEX_FILE", g.index_path());
        }
        let out = cmd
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

    /// Diff with explicit options. `from`/`to` are revisions (`to = None` means the working tree).
    /// With `merge_base`, `from` is replaced by `git merge-base from HEAD` (T3 "Changes" scope).
    pub fn diff_with_options(
        &self,
        root: &Path,
        from: &str,
        to: Option<&str>,
        merge_base: bool,
        ignore_whitespace: bool,
    ) -> Result<Vec<DiffFile>, GitError> {
        for r in std::iter::once(from).chain(to) {
            if r.is_empty() || r.starts_with('-') {
                return Err(GitError::Command(format!("invalid revision: {r}")));
            }
        }
        let base = if merge_base {
            if let Some(mb) = Self::merge_base_gix(root, from) {
                mb
            } else {
                let out = Command::new("git")
                    .arg("-C")
                    .arg(root)
                    .args(["merge-base", from, "HEAD"])
                    .output()?;
                if out.status.success() {
                    String::from_utf8_lossy(&out.stdout).trim().to_string()
                } else {
                    from.to_string()
                }
            }
        } else {
            from.to_string()
        };
        // Against the working tree, new untracked files are part of the change (T3 parity).
        let ita = if to.is_none() {
            untracked_aware_index(root)
        } else {
            None
        };
        let mut cmd = Command::new("git");
        cmd.arg("-C")
            .arg(root)
            .args(["diff", "--no-color", "--unified=3"]);
        if let Some(g) = &ita {
            cmd.env("GIT_INDEX_FILE", g.index_path());
        }
        if ignore_whitespace {
            cmd.arg("-w");
        }
        cmd.arg(&base);
        if let Some(t) = to {
            cmd.arg(t);
        }
        cmd.arg("--");
        let out = cmd.output()?;
        if !out.status.success() {
            return Err(GitError::Command(
                String::from_utf8_lossy(&out.stderr).trim().to_string(),
            ));
        }
        Ok(parse_unified_diff(&String::from_utf8_lossy(&out.stdout)))
    }

    /// `git merge-base <from> HEAD` computed in-process. `None` makes the caller fall back to git.
    fn merge_base_gix(root: &Path, from: &str) -> Option<String> {
        let repo = gix::discover(root).ok()?;
        let a = repo
            .rev_parse_single(from)
            .ok()?
            .object()
            .ok()?
            .peel_to_commit()
            .ok()?
            .id;
        let b = repo.head_id().ok()?.detach();
        repo.merge_base(a, b).ok().map(|id| id.to_string())
    }

    /// Resolves the "Automatic" comparison target: the remote default branch
    /// (`origin/HEAD`), else the first existing of origin/main, origin/master, main, master.
    pub fn default_base_ref(&self, root: &Path) -> Option<String> {
        if let Ok(repo) = gix::discover(root) {
            // Same resolution as below, without forking up to five git processes.
            if let Ok(r) = repo.find_reference("refs/remotes/origin/HEAD")
                && let gix::refs::TargetRef::Symbolic(name) = r.target()
            {
                return Some(name.shorten().to_string());
            }
            return ["origin/main", "origin/master", "main", "master"]
                .iter()
                .find(|r| {
                    repo.rev_parse_single(format!("{r}^{{commit}}").as_str())
                        .is_ok()
                })
                .map(|s| s.to_string());
        }
        let sym = Command::new("git")
            .arg("-C")
            .arg(root)
            .args([
                "symbolic-ref",
                "--quiet",
                "--short",
                "refs/remotes/origin/HEAD",
            ])
            .output()
            .ok()
            .filter(|o| o.status.success())
            .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
            .filter(|s| !s.is_empty());
        if sym.is_some() {
            return sym;
        }
        ["origin/main", "origin/master", "main", "master"]
            .iter()
            .find(|r| {
                Command::new("git")
                    .arg("-C")
                    .arg(root)
                    .args([
                        "rev-parse",
                        "--verify",
                        "--quiet",
                        &format!("{r}^{{commit}}"),
                    ])
                    .output()
                    .map(|o| o.status.success())
                    .unwrap_or(false)
            })
            .map(|s| s.to_string())
    }

    /// Labels and requested/latest reviewers of a pull request (not part of `PullRequestDetail`).
    pub fn pull_request_extras(
        &self,
        root: &Path,
        number: u64,
    ) -> Result<(Vec<String>, Vec<String>), GitError> {
        let out = Command::new("gh")
            .current_dir(root)
            .args([
                "pr",
                "view",
                &number.to_string(),
                "--json",
                "labels,reviewRequests,latestReviews",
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
        let labels = val
            .get("labels")
            .and_then(Value::as_array)
            .map(|a| {
                a.iter()
                    .filter_map(|l| l.get("name").and_then(Value::as_str).map(String::from))
                    .collect()
            })
            .unwrap_or_default();
        let mut reviewers: Vec<String> = Vec::new();
        for key in ["latestReviews", "reviewRequests"] {
            if let Some(a) = val.get(key).and_then(Value::as_array) {
                for r in a {
                    let name = r
                        .pointer("/author/login")
                        .or_else(|| r.get("login"))
                        .or_else(|| r.get("name"))
                        .and_then(Value::as_str);
                    if let Some(n) = name
                        && !reviewers.iter().any(|x| x == n)
                    {
                        reviewers.push(n.to_string());
                    }
                }
            }
        }
        Ok((labels, reviewers))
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
        // Seed the temp index with the repository's own index: `git add -A` then only
        // re-hashes files whose stat data changed, instead of hashing the whole tree on
        // every turn. The real index is never written. The resulting tree is identical
        // (it records the full working tree either way); tracked files that are now
        // ignored stay in the snapshot, as they would in a regular `git add -A`.
        let repo = gix::discover(root).ok();
        let seeded = repo
            .as_ref()
            .is_some_and(|r| fs::copy(r.index_path(), &idx).is_ok());
        let add_all = || {
            Command::new("git")
                .arg("-C")
                .arg(root)
                .env("GIT_INDEX_FILE", &idx)
                .args(["add", "-A"])
                .stderr(std::process::Stdio::null())
                .status()
        };
        let mut status = add_all()?;
        if !status.success() && seeded {
            // Unusable copy (split index, lock race...): start again from an empty index.
            let _ = fs::remove_file(&idx);
            status = add_all()?;
        }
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

        let head_parent = repo
            .as_ref()
            .and_then(|r| r.head_id().ok())
            .map(|id| id.to_string());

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

        let (added, removed) = self.workspace_numstat(root);

        Ok(CheckpointResult {
            checkpoint_id: format!("cp_{}_{}", thread_id, seq),
            git_ref,
            added,
            removed,
        })
    }

    /// Added / removed line totals of `git diff HEAD` (same numbers as summing the parsed
    /// unified diff, binary files count 0), via `--numstat` so no patch text is produced.
    /// New untracked files count as added lines, like in the diff panel.
    pub fn workspace_numstat(&self, root: &Path) -> (u32, u32) {
        let ita = untracked_aware_index(root);
        let run = |with_head: bool| {
            let mut cmd = Command::new("git");
            cmd.arg("-C")
                .arg(root)
                .args(["diff", "--no-color", "--numstat"]);
            if let Some(g) = &ita {
                cmd.env("GIT_INDEX_FILE", g.index_path());
            }
            if with_head {
                cmd.arg("HEAD");
            }
            cmd.output().ok().filter(|o| o.status.success())
        };
        let Some(out) = run(true).or_else(|| run(false)) else {
            return (0, 0);
        };
        String::from_utf8_lossy(&out.stdout)
            .lines()
            .fold((0, 0), |(a, r), line| {
                let mut it = line.split('\t');
                let add = it.next().and_then(|x| x.parse::<u32>().ok()).unwrap_or(0);
                let rem = it.next().and_then(|x| x.parse::<u32>().ok()).unwrap_or(0);
                (a + add, r + rem)
            })
    }

    /// Restores the working tree to a saved hidden checkpoint ref, like T3's checkpoint revert:
    /// files changed since are put back, files created since (tracked or untracked, never
    /// ignored ones) are removed, and HEAD, the branch and the real git index stay untouched.
    ///
    /// A temp index first records the current working tree (`add -A`), then a two-tree
    /// `read-tree --reset -u` moves the files from that state to the checkpoint tree.
    pub fn restore_checkpoint(&self, root: &Path, git_ref: &str) -> Result<(), GitError> {
        if git_ref.is_empty() || git_ref.starts_with('-') {
            return Err(GitError::Command(format!(
                "invalid checkpoint ref: {git_ref}"
            )));
        }
        let guard = TempIndexGuard::seeded(root)?;
        let idx = guard.index_path();
        let run = |args: &[&str]| -> Result<(), GitError> {
            let out = Command::new("git")
                .arg("-C")
                .arg(root)
                .env("GIT_INDEX_FILE", &idx)
                .args(args)
                .output()?;
            if out.status.success() {
                Ok(())
            } else {
                Err(GitError::Command(
                    String::from_utf8_lossy(&out.stderr).trim().to_string(),
                ))
            }
        };
        let target = format!("{git_ref}^{{tree}}");
        run(&["rev-parse", "--verify", "--quiet", target.as_str()])?;
        run(&["add", "-A"])?;
        run(&["read-tree", "--reset", "-u", target.as_str()])
    }

    /// Adds `pattern` to the repository's `info/exclude` (shared by all its worktrees) unless a
    /// line already holds it. Keeps the main checkout clean without touching `.gitignore`.
    pub fn exclude_path(&self, repo_root: &Path, pattern: &str) -> Result<(), GitError> {
        let repo = gix::discover(repo_root).map_err(|e| GitError::Repo(e.to_string()))?;
        let info = repo.common_dir().join("info");
        fs::create_dir_all(&info)?;
        let file = info.join("exclude");
        let current = fs::read_to_string(&file).unwrap_or_default();
        if current.lines().any(|l| l.trim() == pattern) {
            return Ok(());
        }
        let mut next = current;
        if !next.is_empty() && !next.ends_with('\n') {
            next.push('\n');
        }
        next.push_str(pattern);
        next.push('\n');
        fs::write(&file, next)?;
        Ok(())
    }

    /// `git worktree move`: the worktree keeps its branch, commits, uncommitted and untracked
    /// files. Git refuses (and nothing moves) for a locked worktree or one with submodules.
    pub fn move_worktree(&self, repo_root: &Path, from: &Path, to: &Path) -> Result<(), GitError> {
        let _lock = self.worktree_locks.lock();
        if let Some(parent) = to.parent() {
            fs::create_dir_all(parent)?;
        }
        let out = Command::new("git")
            .arg("-C")
            .arg(repo_root)
            .args(["worktree", "move"])
            .arg(from)
            .arg(to)
            .output()?;
        if !out.status.success() {
            return Err(GitError::Command(
                String::from_utf8_lossy(&out.stderr).trim().to_string(),
            ));
        }
        Ok(())
    }

    /// Scans repository push hooks (`pre-push`, `reference-transaction`) and computes BLAKE3 digest.
    pub fn inspect_push_hooks(
        &self,
        root: &Path,
    ) -> Result<Option<(String, Vec<String>)>, GitError> {
        // A linked worktree has a `.git` file: its hooks live in the shared (common) git dir.
        let hooks_dir = gix::discover(root)
            .map(|r| r.common_dir().join("hooks"))
            .unwrap_or_else(|_| root.join(".git/hooks"));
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

    /// Populates git submodules of a new worktree, following the `worktreeSubmodules` setting:
    /// "recursive" (default, nested submodules too), "top-level"/"top" (direct ones only) or
    /// "none"/"skip" (left empty, for a setup script). No-op without a `.gitmodules` file.
    pub fn init_submodules(&self, worktree_path: &Path, mode: &str) -> Result<(), GitError> {
        let recursive = match mode {
            "none" | "skip" => return Ok(()),
            "top-level" | "top" => false,
            _ => true,
        };
        if !worktree_path.join(".gitmodules").exists() {
            return Ok(());
        }
        let mut cmd = Command::new("git");
        cmd.arg("-C").arg(worktree_path).args([
            "-c",
            "core.hooksPath=/dev/null",
            "submodule",
            "update",
            "--init",
        ]);
        if recursive {
            cmd.arg("--recursive");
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

    /// Lit les octets bruts d'un fichier (aperçu d'images), plafonnés à `max_bytes`.
    pub fn read_file_bytes(
        &self,
        root: &Path,
        rel_path: &str,
        max_bytes: u64,
    ) -> Result<Vec<u8>, GitError> {
        let path = resolve_safe_path(root, rel_path)?;
        let len = fs::metadata(&path)?.len();
        if len > max_bytes {
            return Err(GitError::Command(format!(
                "file too large for preview ({len} bytes)"
            )));
        }
        Ok(fs::read(&path)?)
    }

    /// Recherche de fichiers par nom (panneau Files, "Search files").
    /// Source : `git ls-files` (suivis + non suivis non ignorés), sinon parcours disque.
    /// Tri : correspondance du nom de fichier d'abord, puis chemin le plus court.
    pub fn search_files(
        &self,
        root: &Path,
        query: &str,
        limit: usize,
    ) -> Result<Vec<FileEntry>, GitError> {
        let q = query.trim().to_lowercase();
        if q.is_empty() {
            return Ok(vec![]);
        }
        let paths = self.file_list(root);
        let mut scored: Vec<(u8, usize, String)> = paths
            .iter()
            .filter_map(|p| {
                let lower = p.to_lowercase();
                let name = lower.rsplit('/').next().unwrap_or(&lower);
                let rank = if name == q {
                    0
                } else if name.starts_with(&q) {
                    1
                } else if name.contains(&q) {
                    2
                } else if lower.contains(&q) {
                    3
                } else {
                    return None;
                };
                Some((rank, p.len(), p.clone()))
            })
            .collect();
        scored.sort();
        scored.dedup_by(|a, b| a.2 == b.2);
        Ok(scored
            .into_iter()
            .take(limit)
            .map(|(_, _, p)| {
                let full = root.join(&p);
                let size_bytes = fs::metadata(&full).map(|m| m.len()).unwrap_or(0);
                FileEntry {
                    name: p.rsplit('/').next().unwrap_or(&p).to_string(),
                    path: p,
                    is_dir: false,
                    size_bytes,
                }
            })
            .collect())
    }

    /// T3 Go to file with an empty query: the first `limit` files in path order, and the total,
    /// so the picker can say "Showing the first {count} files. Search to find the rest."
    pub fn first_files(&self, root: &Path, limit: usize) -> (Vec<FileEntry>, usize) {
        let paths = self.file_list(root);
        let mut sorted: Vec<&String> = paths.iter().collect();
        sorted.sort();
        sorted.dedup();
        let total = sorted.len();
        let out = sorted
            .into_iter()
            .take(limit)
            .map(|p| {
                let size_bytes = fs::metadata(root.join(p)).map(|m| m.len()).unwrap_or(0);
                FileEntry {
                    name: p.rsplit('/').next().unwrap_or(p).to_string(),
                    path: p.clone(),
                    is_dir: false,
                    size_bytes,
                }
            })
            .collect();
        (out, total)
    }

    /// Tracked + untracked-not-ignored files (`git ls-files`), else a disk walk.
    /// Reused for `FILE_LIST_TTL` so typing a query does not fork git on every keystroke.
    fn file_list(&self, root: &Path) -> Arc<Vec<String>> {
        if let Some((at, list)) = self.file_list_cache.lock().get(root)
            && at.elapsed() < FILE_LIST_TTL
        {
            return Arc::clone(list);
        }
        let mut paths: Vec<String> = Vec::new();
        let out = Command::new("git")
            .arg("-C")
            .arg(root)
            .args(["ls-files", "--cached", "--others", "--exclude-standard"])
            .output();
        match out {
            Ok(o) if o.status.success() => {
                paths.extend(
                    String::from_utf8_lossy(&o.stdout)
                        .lines()
                        .map(str::to_string),
                );
            }
            _ => walk_files(root, root, &mut paths, 20_000),
        }
        let list = Arc::new(paths);
        let mut cache = self.file_list_cache.lock();
        cache.retain(|_, (at, _)| at.elapsed() < FILE_LIST_TTL);
        cache.insert(root.to_path_buf(), (Instant::now(), Arc::clone(&list)));
        list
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
        if let Ok(o) = out
            && o.status.success()
        {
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
                "number,title,state,body,author,headRefName,baseRefName,url,isDraft,reviewDecision,additions,deletions,updatedAt,statusCheckRollup,comments,headRefOid",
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
        let head_sha = val
            .get("headRefOid")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .map(String::from);
        Ok(PullRequestDetail {
            summary,
            body,
            checks,
            comments,
            head_sha,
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

    /// Fusion gardée : refuse si `expected_head` manque ou ne correspond plus à la tête
    /// actuelle, et passe `--match-head-commit` à `gh` (voir `forge::guarded_merge`).
    pub fn merge_pull_request(
        &self,
        root: &Path,
        number: u64,
        method: &str,
        expected_head: Option<&str>,
    ) -> Result<String, GitError> {
        forge::guarded_merge(Path::new("gh"), root, number, method, false, expected_head)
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
                previous_path: None,
            });
        } else if let Some(from) = line.strip_prefix("rename from ") {
            if let Some(f) = current.as_mut() {
                f.status = "renamed".into();
                f.previous_path = Some(from.to_string());
            }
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
        } else if let Some(rest) = tok.strip_prefix('+')
            && let Some(num) = rest.split(',').next().and_then(|s| s.parse().ok())
        {
            new_s = num;
        }
    }
    (old_s, new_s)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn git(dir: &Path, args: &[&str]) {
        let ok = Command::new("git")
            .arg("-C")
            .arg(dir)
            .args([
                "-c",
                "user.email=test@fondation.dev",
                "-c",
                "user.name=Fondation",
                "-c",
                "commit.gpgsign=false",
            ])
            .args(args)
            .output()
            .unwrap();
        assert!(
            ok.status.success(),
            "{}",
            String::from_utf8_lossy(&ok.stderr)
        );
    }

    #[test]
    fn list_refs_reports_the_worktree_of_each_branch() {
        let dir = tempfile::tempdir().unwrap();
        let repo = dir.path().join("repo");
        fs::create_dir_all(&repo).unwrap();
        git(&repo, &["init", "-b", "main"]);
        fs::write(repo.join("a.txt"), "x\n").unwrap();
        git(&repo, &["add", "."]);
        git(&repo, &["commit", "-m", "init"]);
        git(&repo, &["branch", "side"]);
        git(&repo, &["branch", "idle"]);
        let wt = dir.path().join("wt");
        git(&repo, &["worktree", "add", wt.to_str().unwrap(), "side"]);
        let refs = GitService::default().list_refs(&repo).unwrap();
        let find = |n: &str| refs.iter().find(|r| r.name == n).unwrap().clone();
        assert!(find("main").is_current);
        assert!(
            find("side")
                .worktree_path
                .as_deref()
                .is_some_and(|p| p.ends_with("/wt"))
        );
        assert_eq!(find("idle").worktree_path, None);
    }

    #[test]
    fn worktree_submodules_follow_the_setting() {
        let dir = tempfile::tempdir().unwrap();
        let leaf = dir.path().join("leaf");
        let sub = dir.path().join("sub");
        let main = dir.path().join("main");
        for (repo, file) in [(&leaf, "leaf.txt"), (&sub, "sub.txt"), (&main, "main.txt")] {
            fs::create_dir_all(repo).unwrap();
            git(repo, &["init", "-b", "main"]);
            git(repo, &["config", "protocol.file.allow", "always"]);
            fs::write(repo.join(file), "x\n").unwrap();
            git(repo, &["add", "."]);
            git(repo, &["commit", "-m", "init"]);
        }
        git(
            &sub,
            &[
                "-c",
                "protocol.file.allow=always",
                "submodule",
                "add",
                leaf.to_str().unwrap(),
                "leaf",
            ],
        );
        git(&sub, &["commit", "-m", "leaf"]);
        git(
            &main,
            &[
                "-c",
                "protocol.file.allow=always",
                "submodule",
                "add",
                sub.to_str().unwrap(),
                "sub",
            ],
        );
        git(&main, &["commit", "-m", "sub"]);

        // Les clones de sous-modules locaux exigent protocol.file.allow pour le processus git enfant.
        // SAFETY: valeurs ajoutées une fois, avant tout appel git de ce test ; elles n'élargissent que
        // le transport file:// pour les commandes git lancées par les tests.
        unsafe {
            std::env::set_var("GIT_CONFIG_COUNT", "1");
            std::env::set_var("GIT_CONFIG_KEY_0", "protocol.file.allow");
            std::env::set_var("GIT_CONFIG_VALUE_0", "always");
        }
        let svc = GitService::default();
        // Un clone sans sous-modules tient lieu de nouveau checkout (aucun worktree git créé ici).
        let wt = |name: &str| {
            let p = dir.path().join(name);
            git(
                dir.path(),
                &["clone", "-q", main.to_str().unwrap(), p.to_str().unwrap()],
            );
            p
        };

        let skip = wt("skip");
        svc.init_submodules(&skip, "none").unwrap();
        assert!(!skip.join("sub/sub.txt").exists());

        let top = wt("top");
        svc.init_submodules(&top, "top-level").unwrap();
        assert!(top.join("sub/sub.txt").exists());
        assert!(!top.join("sub/leaf/leaf.txt").exists());

        let rec = wt("rec");
        svc.init_submodules(&rec, "recursive").unwrap();
        assert!(rec.join("sub/leaf/leaf.txt").exists());

        // Pas de .gitmodules : rien à faire.
        svc.init_submodules(&leaf, "recursive").unwrap();
    }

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

        fs::write(
            p.join("hello.rs"),
            "fn main() {\n    println!(\"v1\");\n}\n",
        )
        .unwrap();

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
        assert!(
            fs::read_to_string(p.join("hello.rs"))
                .unwrap()
                .contains("v1")
        );

        // Safe FS read/write & path escape rejection
        assert!(resolve_safe_path(p, "../etc/passwd").is_err());
        let entries = svc.list_entries(p, "").unwrap();
        assert!(entries.iter().any(|e| e.name == "hello.rs"));
        let content = svc.read_file(p, "hello.rs").unwrap();
        assert!(content.content.contains("v1"));

        // Recherche de fichiers par nom et lecture brute
        fs::create_dir_all(p.join("src/deep")).unwrap();
        fs::write(p.join("src/deep/hello_world.txt"), "x").unwrap();
        let hits = svc.search_files(p, "hello", 10).unwrap();
        assert_eq!(hits.first().map(|h| h.path.as_str()), Some("hello.rs"));
        assert!(hits.iter().any(|h| h.path == "src/deep/hello_world.txt"));
        assert!(svc.search_files(p, "  ", 10).unwrap().is_empty());
        let (first, total) = svc.first_files(p, 1);
        assert_eq!(first.len(), 1);
        assert!(total >= 1);
        let (all, total_all) = svc.first_files(p, 1000);
        assert_eq!(all.len(), total_all);
        assert!(all.windows(2).all(|w| w[0].path <= w[1].path));
        assert_eq!(
            svc.read_file_bytes(p, "src/deep/hello_world.txt", 10)
                .unwrap(),
            b"x"
        );
        assert!(svc.read_file_bytes(p, "hello.rs", 2).is_err());
        assert!(svc.read_file_bytes(p, "../x", 10).is_err());
    }

    #[test]
    fn diff_options_latest_turn_and_whitespace() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path();
        let git = |args: &[&str]| {
            Command::new("git")
                .arg("-C")
                .arg(p)
                .args(args)
                .status()
                .unwrap();
        };
        git(&["init", "-b", "main"]);
        git(&["config", "user.email", "test@fondation.dev"]);
        git(&["config", "user.name", "Fondation"]);
        fs::write(p.join("a.txt"), "one\n").unwrap();
        git(&["add", "."]);
        git(&["commit", "-m", "init"]);

        let svc = GitService::default();
        assert_eq!(svc.default_base_ref(p).as_deref(), Some("main"));

        fs::write(p.join("a.txt"), "one\ntwo\n").unwrap();
        let cp1 = svc.capture_checkpoint(p, "t", 1).unwrap();
        fs::write(p.join("b.txt"), "new\n").unwrap();
        let cp2 = svc.capture_checkpoint(p, "t", 2).unwrap();

        // Worktree diff also lists the new untracked file (T3 parity, pilot bug 6).
        let all = svc
            .diff_with_options(p, "HEAD", None, false, false)
            .unwrap();
        assert_eq!(all.len(), 2);
        let turn = svc
            .diff_with_options(p, &cp1.git_ref, Some(&cp2.git_ref), false, false)
            .unwrap();
        assert_eq!(turn.len(), 1);
        assert_eq!(turn[0].path, "b.txt");

        fs::write(p.join("a.txt"), "one  \ntwo\n").unwrap();
        let ws = svc
            .diff_with_options(p, &cp2.git_ref, None, false, true)
            .unwrap();
        assert!(ws.iter().all(|f| f.path != "a.txt"));
        assert!(
            svc.diff_with_options(p, "--output=x", None, false, false)
                .is_err()
        );
    }

    #[test]
    fn push_hooks_block_without_matching_digest() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path();
        Command::new("git")
            .arg("-C")
            .arg(p)
            .args(["init", "-b", "main"])
            .status()
            .unwrap();
        fs::write(p.join(".git/hooks/pre-push"), "#!/bin/sh\necho check\n").unwrap();
        let svc = GitService::default();
        let err = svc.push(p, None).unwrap_err();
        assert!(matches!(err, GitError::HooksNeedApproval { .. }));
    }

    /// In-process fast paths (upstream lookup, merge-base, default base, seeded checkpoint
    /// index) must give the same answers as the git CLI.
    #[test]
    fn in_process_git_paths_match_cli() {
        let dir = tempfile::tempdir().unwrap();
        let origin = dir.path().join("origin.git");
        let p = dir.path().join("work");
        let run = |cwd: &Path, args: &[&str]| -> String {
            let o = Command::new("git")
                .arg("-C")
                .arg(cwd)
                .args(args)
                .output()
                .unwrap();
            assert!(
                o.status.success(),
                "git {args:?}: {}",
                String::from_utf8_lossy(&o.stderr)
            );
            String::from_utf8_lossy(&o.stdout).trim().to_string()
        };
        fs::create_dir_all(&p).unwrap();
        run(&p, &["init", "-b", "main"]);
        run(&p, &["config", "user.email", "test@fondation.dev"]);
        run(&p, &["config", "user.name", "Fondation"]);
        fs::write(p.join("a.txt"), "one\n").unwrap();
        run(&p, &["add", "."]);
        run(&p, &["commit", "-m", "init"]);

        let svc = GitService::default();
        // No upstream yet: (0, 0) without spawning.
        assert_eq!(svc.ahead_behind(&p).unwrap(), (0, 0));

        run(dir.path(), &["clone", "--bare", "work", "origin.git"]);
        run(&p, &["remote", "add", "origin", origin.to_str().unwrap()]);
        run(&p, &["fetch", "origin"]);
        run(&p, &["branch", "-u", "origin/main"]);
        run(&p, &["remote", "set-head", "origin", "main"]);
        fs::write(p.join("a.txt"), "one\ntwo\n").unwrap();
        run(&p, &["commit", "-am", "ahead"]);
        assert_eq!(svc.ahead_behind(&p).unwrap(), (1, 0));
        // Cached by (HEAD, upstream): a second call agrees.
        assert_eq!(svc.ahead_behind(&p).unwrap(), (1, 0));
        assert_eq!(svc.full_status(&p, None).ahead, 1);

        assert_eq!(svc.default_base_ref(&p).as_deref(), Some("origin/main"));
        let cli_mb = run(&p, &["merge-base", "origin/main", "HEAD"]);
        assert_eq!(GitService::merge_base_gix(&p, "origin/main"), Some(cli_mb));

        // Seeded temp index: same tree as a from-scratch `git add -A`, real index untouched.
        fs::write(p.join("a.txt"), "changed\n").unwrap();
        fs::write(p.join("new.txt"), "new\n").unwrap();
        let before_index = fs::read(p.join(".git/index")).unwrap();
        let cp = svc.capture_checkpoint(&p, "t", 1).unwrap();
        assert_eq!(fs::read(p.join(".git/index")).unwrap(), before_index);
        let tmp = dir.path().join("scratch.index");
        let o = Command::new("git")
            .arg("-C")
            .arg(&p)
            .env("GIT_INDEX_FILE", &tmp)
            .args(["add", "-A"])
            .status()
            .unwrap();
        assert!(o.success());
        let o = Command::new("git")
            .arg("-C")
            .arg(&p)
            .env("GIT_INDEX_FILE", &tmp)
            .arg("write-tree")
            .output()
            .unwrap();
        let fresh_tree = String::from_utf8_lossy(&o.stdout).trim().to_string();
        assert_eq!(
            run(&p, &["rev-parse", &format!("{}^{{tree}}", cp.git_ref)]),
            fresh_tree
        );
        // `new.txt` (untracked) counts as one added line.
        assert_eq!((cp.added, cp.removed), (2, 2));

        // File search list is reused within the TTL.
        let a = svc.file_list(&p);
        let b = svc.file_list(&p);
        assert!(Arc::ptr_eq(&a, &b));
    }

    /// Repository on `main` with one commit, local identity and no signing (so the
    /// service's own `commit-tree` calls work whatever the global git config says).
    fn repo_with_commit(p: &Path) {
        fs::create_dir_all(p).unwrap();
        git(p, &["init", "-q", "-b", "main"]);
        git(p, &["config", "user.email", "test@fondation.dev"]);
        git(p, &["config", "user.name", "Fondation"]);
        git(p, &["config", "commit.gpgsign", "false"]);
        fs::write(p.join("a.txt"), "a\n").unwrap();
        fs::write(p.join("keep.txt"), "keep\n").unwrap();
        fs::write(p.join(".gitignore"), "ignored.txt\n").unwrap();
        git(p, &["add", "."]);
        git(p, &["commit", "-qm", "init"]);
    }

    fn out(p: &Path, args: &[&str]) -> String {
        let o = Command::new("git")
            .arg("-C")
            .arg(p)
            .args(args)
            .output()
            .unwrap();
        String::from_utf8_lossy(&o.stdout).to_string()
    }

    #[test]
    fn diffs_and_numstat_include_untracked_files_without_touching_the_index() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path();
        repo_with_commit(p);
        fs::write(p.join("a.txt"), "a\nb\n").unwrap();
        fs::write(p.join("NOTES.md"), "one\ntwo\n").unwrap();
        fs::write(p.join("ignored.txt"), "secret\n").unwrap();
        let svc = GitService::default();

        let names = |d: Vec<DiffFile>| {
            let mut v: Vec<String> = d.into_iter().map(|f| f.path).collect();
            v.sort();
            v
        };
        let expected = vec!["NOTES.md".to_string(), "a.txt".to_string()];
        assert_eq!(names(svc.diff_against(p, "HEAD").unwrap()), expected);
        assert_eq!(
            names(
                svc.diff_with_options(p, "HEAD", None, false, false)
                    .unwrap()
            ),
            expected
        );
        assert_eq!(
            names(svc.diff_with_options(p, "main", None, true, true).unwrap()),
            expected
        );
        assert_eq!(svc.workspace_numstat(p), (3, 0));
        // The real index still sees the new file as untracked.
        assert_eq!(
            out(p, &["status", "--porcelain"]),
            " M a.txt\n?? NOTES.md\n"
        );
        // A checkpoint records the new file and counts its lines.
        let cp = svc.capture_checkpoint(p, "t1", 1).unwrap();
        assert_eq!((cp.added, cp.removed), (3, 0));
        assert!(out(p, &["ls-tree", "-r", "--name-only", &cp.git_ref]).contains("NOTES.md"));
        assert!(!out(p, &["ls-tree", "-r", "--name-only", &cp.git_ref]).contains("ignored.txt"));
    }

    #[test]
    fn restore_checkpoint_rewinds_files_and_leaves_the_index_alone() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path();
        repo_with_commit(p);
        let svc = GitService::default();
        // Turn 1: edit a tracked file, create an untracked one.
        fs::write(p.join("a.txt"), "a\nturn1\n").unwrap();
        fs::write(p.join("new.txt"), "turn1\n").unwrap();
        let cp1 = svc.capture_checkpoint(p, "t1", 1).unwrap();
        // Turn 2: edit again, create, delete, and the user stages something.
        fs::write(p.join("a.txt"), "a\nturn1\nturn2\n").unwrap();
        fs::write(p.join("new.txt"), "turn2\n").unwrap();
        fs::write(p.join("later.txt"), "turn2\n").unwrap();
        fs::remove_file(p.join("keep.txt")).unwrap();
        fs::write(p.join("ignored.txt"), "local\n").unwrap();
        git(p, &["add", "a.txt"]);
        let staged_before = out(p, &["diff", "--cached"]);

        svc.restore_checkpoint(p, &cp1.git_ref).unwrap();

        assert_eq!(fs::read_to_string(p.join("a.txt")).unwrap(), "a\nturn1\n");
        assert_eq!(fs::read_to_string(p.join("new.txt")).unwrap(), "turn1\n");
        assert_eq!(fs::read_to_string(p.join("keep.txt")).unwrap(), "keep\n");
        assert!(!p.join("later.txt").exists());
        // Ignored files are never touched, HEAD and the index neither.
        assert_eq!(
            fs::read_to_string(p.join("ignored.txt")).unwrap(),
            "local\n"
        );
        assert_eq!(out(p, &["diff", "--cached"]), staged_before);
        assert_eq!(out(p, &["branch", "--show-current"]).trim(), "main");
        assert!(svc.restore_checkpoint(p, "--help").is_err());
        assert!(svc.restore_checkpoint(p, "refs/fondation/none").is_err());
    }

    #[test]
    fn commit_all_never_stages_the_legacy_worktrees_folder() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path();
        repo_with_commit(p);
        let svc = GitService::default();
        let wt = p.join(LEGACY_WORKTREES_DIR).join("thr_1");
        svc.create_worktree(p, &wt, "fondation/thr_1", Some("main"))
            .unwrap();
        fs::write(wt.join("NOTES.md"), "worktree\n").unwrap();
        fs::write(p.join("a.txt"), "a\nmain\n").unwrap();
        svc.commit_all(p, "main change").unwrap();
        let tree = out(p, &["ls-tree", "-r", "HEAD"]);
        assert!(!tree.contains("160000"), "{tree}");
        assert!(!tree.contains(LEGACY_WORKTREES_DIR), "{tree}");
        assert!(tree.contains("a.txt"));
        // The worktree file is still there, uncommitted, on its own branch.
        assert_eq!(out(&wt, &["status", "--porcelain"]), "?? NOTES.md\n");
    }

    #[test]
    fn exclude_path_and_move_worktree_keep_work_and_clean_the_checkout() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("repo");
        repo_with_commit(&p);
        let svc = GitService::default();
        let old = p.join(LEGACY_WORKTREES_DIR).join("thr_1");
        svc.create_worktree(&p, &old, "fondation/thr_1", Some("main"))
            .unwrap();
        fs::write(old.join("NOTES.md"), "draft\n").unwrap();
        fs::write(old.join("a.txt"), "a\nwip\n").unwrap();
        assert!(out(&p, &["status", "--porcelain"]).contains(LEGACY_WORKTREES_DIR));

        let pattern = format!("/{LEGACY_WORKTREES_DIR}/");
        svc.exclude_path(&p, &pattern).unwrap();
        svc.exclude_path(&p, &pattern).unwrap();
        let exclude = fs::read_to_string(p.join(".git/info/exclude")).unwrap();
        assert_eq!(exclude.matches(pattern.as_str()).count(), 1);
        assert_eq!(out(&p, &["status", "--porcelain"]), "");

        let new = dir.path().join("data/worktrees/repo/thr_1");
        svc.move_worktree(&p, &old, &new).unwrap();
        assert!(!old.exists());
        assert_eq!(fs::read_to_string(new.join("NOTES.md")).unwrap(), "draft\n");
        assert_eq!(
            out(&new, &["status", "--porcelain"]),
            " M a.txt\n?? NOTES.md\n"
        );
        assert_eq!(
            out(&new, &["branch", "--show-current"]).trim(),
            "fondation/thr_1"
        );
        // Hooks of a linked worktree come from the shared git dir.
        fs::write(p.join(".git/hooks/pre-push"), "#!/bin/sh\nexit 0\n").unwrap();
        assert!(svc.inspect_push_hooks(&new).unwrap().is_some());
    }
}
