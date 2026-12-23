//! Sources de projets (flux "Add project" et onboarding /welcome) :
//! nouveau dépôt, clone Git URL / GitHub, découverte des projets via l'historique des agents.

use std::collections::HashMap;
use std::fs;
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::UNIX_EPOCH;

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::GitError;

/// State folder of another desktop agent app (its scratch folders and worktrees): never a
/// project to suggest.
const LEGACY_STATE_DIR: &str = "/.t3/";

/// Projet trouvé dans l'historique d'un agent (Claude Code, Codex) ou sur disque.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DiscoveredProject {
    pub path: String,
    pub name: String,
    /// "claude" | "codex"
    pub sources: Vec<String>,
    pub session_count: u32,
    pub last_used_ms: i64,
    pub is_git: bool,
}

/// Dépôt GitHub listé par `gh repo list`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GithubRepo {
    pub name_with_owner: String,
    pub description: Option<String>,
    pub url: String,
    pub is_private: bool,
    pub updated_at: String,
}

/// Nom de dossier sûr : pas vide, pas de séparateur, pas de `.`/`..`, pas de caractère de contrôle,
/// et sous Windows un nom créé tel quel (`drive_path::is_plain_name` : ni `C:x`, ni `x:y`, ni `NUL`).
pub fn validate_folder_name(name: &str) -> Result<&str, GitError> {
    let n = name.trim();
    if n.is_empty()
        || n == "."
        || n == ".."
        || n.contains('/')
        || n.contains('\\')
        || (cfg!(windows) && !fondation_platform::drive_path::is_plain_name(n))
        || n.chars().any(|c| c.is_control())
        || n.len() > 200
    {
        return Err(GitError::Repo(format!("invalid project name: {name:?}")));
    }
    Ok(n)
}

fn ensure_parent_dir(parent: &Path) -> Result<(), GitError> {
    if !parent.is_absolute() {
        return Err(GitError::Repo(format!(
            "parent folder must be absolute: {}",
            parent.display()
        )));
    }
    if !parent.is_dir() {
        return Err(GitError::Repo(format!(
            "parent folder does not exist: {}",
            parent.display()
        )));
    }
    Ok(())
}

fn ensure_free_target(target: &Path) -> Result<(), GitError> {
    if target.exists() {
        let empty = target.is_dir()
            && fs::read_dir(target)
                .map(|mut d| d.next().is_none())
                .unwrap_or(false);
        if !empty {
            return Err(GitError::Repo(format!(
                "destination already exists: {}",
                target.display()
            )));
        }
    }
    Ok(())
}

/// "New project" : crée `parent/name` puis `git init -b main`.
pub fn init_new_project(parent: &Path, name: &str) -> Result<PathBuf, GitError> {
    let name = validate_folder_name(name)?;
    ensure_parent_dir(parent)?;
    let target = parent.join(name);
    ensure_free_target(&target)?;
    fs::create_dir_all(&target)?;
    let out = crate::git_command(&target)
        .args(["init", "-q", "-b", "main"])
        .output()?;
    if !out.status.success() {
        return Err(GitError::Command(
            String::from_utf8_lossy(&out.stderr).trim().to_string(),
        ));
    }
    Ok(target)
}

/// Normalise une entrée "Git URL" ou "GitHub repository" :
/// `owner/repo` devient `https://github.com/owner/repo.git`.
pub fn normalize_clone_url(input: &str) -> Result<String, GitError> {
    let s = input.trim();
    if s.is_empty() || s.starts_with('-') || s.chars().any(|c| c.is_whitespace() || c.is_control())
    {
        return Err(GitError::Repo(format!("invalid repository url: {input:?}")));
    }
    let allowed = ["https://", "http://", "ssh://", "git://", "git@", "file://"];
    let unix_folder = cfg!(not(windows)) && s.starts_with('/');
    if allowed.iter().any(|p| s.starts_with(p)) || unix_folder || is_windows_folder(s) {
        return Ok(s.to_string());
    }
    let parts: Vec<&str> = s.split('/').collect();
    if parts.len() == 2
        && parts.iter().all(|p| {
            !p.is_empty()
                && p.chars()
                    .all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'))
        })
    {
        let repo = parts[1].trim_end_matches(".git");
        return Ok(format!("https://github.com/{}/{}.git", parts[0], repo));
    }
    Err(GitError::Repo(format!(
        "unsupported repository url: {input:?}"
    )))
}

/// A local folder given as a Windows path, as `/...` is one on macOS and Linux: a drive path
/// (`C:\x`, `C:/x`) or a UNC share (`\\server\share\...`). Never a verbatim (`\\?\`) or device
/// (`\\.\`) path, nor `/x` (the root of the current drive). Always false off Windows.
fn is_windows_folder(s: &str) -> bool {
    #[cfg(windows)]
    {
        use std::path::{Component, Prefix};
        // Two separators then `?` or `.` is a verbatim or device path whatever the slashes
        // (std reads `//?/C:/x` as a share named `?`).
        let b = s.as_bytes();
        let sep = |c: u8| c == b'\\' || c == b'/';
        if b.len() >= 3 && sep(b[0]) && sep(b[1]) && matches!(b[2], b'?' | b'.') {
            return false;
        }
        let mut parts = Path::new(s).components();
        let disk_or_share = matches!(
            parts.next(),
            Some(Component::Prefix(p)) if matches!(p.kind(), Prefix::Disk(_) | Prefix::UNC(..))
        );
        disk_or_share && matches!(parts.next(), Some(Component::RootDir))
    }
    #[cfg(not(windows))]
    {
        let _ = s;
        false
    }
}

/// Nom de dossier déduit de l'URL (`.../fondation.git` donne `fondation`, `C:\src\x` donne `x`
/// sous Windows).
pub fn repo_name_from_url(url: &str) -> Option<String> {
    let trimmed = url.trim().trim_end_matches('/');
    #[cfg(windows)]
    let trimmed = trimmed.trim_end_matches(['/', '\\']);
    let seps: &[char] = if cfg!(windows) {
        &['/', ':', '\\']
    } else {
        &['/', ':']
    };
    let last = trimmed.rsplit(seps).next()?;
    let name = last.trim_end_matches(".git");
    validate_folder_name(name).ok().map(String::from)
}

/// "Git URL" / "GitHub repository" : `git clone <url> parent/<name>`.
pub fn clone_repo(url: &str, parent: &Path, name: Option<&str>) -> Result<PathBuf, GitError> {
    let url = normalize_clone_url(url)?;
    ensure_parent_dir(parent)?;
    let folder = match name.map(str::trim).filter(|n| !n.is_empty()) {
        Some(n) => validate_folder_name(n)?.to_string(),
        None => repo_name_from_url(&url)
            .ok_or_else(|| GitError::Repo(format!("cannot derive folder name from {url}")))?,
    };
    let target = parent.join(&folder);
    ensure_free_target(&target)?;
    let out = crate::bound_network(&mut crate::git_command(Path::new(".")))
        .args(["clone", "--quiet", "--", &url])
        .arg(&target)
        .output()?;
    if !out.status.success() {
        return Err(GitError::Command(
            String::from_utf8_lossy(&out.stderr).trim().to_string(),
        ));
    }
    Ok(target)
}

/// `gh repo list` pour la source "GitHub repository".
pub fn list_github_repos(limit: usize) -> Result<Vec<GithubRepo>, GitError> {
    let out = Command::new("gh")
        .args([
            "repo",
            "list",
            "--limit",
            &limit.to_string(),
            "--json",
            "nameWithOwner,description,url,isPrivate,updatedAt",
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
        .map(|v| GithubRepo {
            name_with_owner: v["nameWithOwner"].as_str().unwrap_or_default().to_string(),
            description: v["description"]
                .as_str()
                .filter(|s| !s.is_empty())
                .map(String::from),
            url: v["url"].as_str().unwrap_or_default().to_string(),
            is_private: v["isPrivate"].as_bool().unwrap_or(false),
            updated_at: v["updatedAt"].as_str().unwrap_or_default().to_string(),
        })
        .collect())
}

/// "Lookup repository" : vérifie `owner/repo` auprès de GitHub via `gh repo view` (lecture seule).
pub fn view_github_repo(repo: &str) -> Result<GithubRepo, GitError> {
    let repo = repo
        .trim()
        .trim_start_matches("https://github.com/")
        .trim_end_matches(".git")
        .trim_end_matches('/');
    let parts: Vec<&str> = repo.split('/').collect();
    let valid = |p: &str| {
        !p.is_empty()
            && p.chars()
                .all(|c| c.is_ascii_alphanumeric() || "-_.".contains(c))
            && !p.starts_with('-')
    };
    if parts.len() != 2 || !parts.iter().all(|p| valid(p)) {
        return Err(GitError::Forge(
            "Enter the repository as owner/repo.".into(),
        ));
    }
    let out = Command::new("gh")
        .args([
            "repo",
            "view",
            repo,
            "--json",
            "nameWithOwner,description,url,isPrivate,updatedAt",
        ])
        .output()
        .map_err(|e| GitError::Forge(e.to_string()))?;
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
        return Err(GitError::Forge(if err.is_empty() {
            format!("Could not find {repo} on GitHub.")
        } else {
            err
        }));
    }
    let v: Value =
        serde_json::from_slice(&out.stdout).map_err(|e| GitError::Forge(e.to_string()))?;
    Ok(GithubRepo {
        name_with_owner: v["nameWithOwner"].as_str().unwrap_or(repo).to_string(),
        description: v["description"]
            .as_str()
            .filter(|s| !s.is_empty())
            .map(String::from),
        url: v["url"].as_str().unwrap_or_default().to_string(),
        is_private: v["isPrivate"].as_bool().unwrap_or(false),
        updated_at: v["updatedAt"].as_str().unwrap_or_default().to_string(),
    })
}

fn mtime_ms(p: &Path) -> i64 {
    fs::metadata(p)
        .and_then(|m| m.modified())
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

/// Lit les premières lignes d'un JSONL et renvoie le premier `cwd` trouvé
/// (`cwd` à la racine pour Claude Code, `payload.cwd` pour Codex).
fn first_cwd_in_jsonl(path: &Path, max_lines: usize) -> Option<String> {
    let f = fs::File::open(path).ok()?;
    let reader = BufReader::new(f);
    for line in reader.lines().take(max_lines) {
        let line = line.ok()?;
        if !line.contains("\"cwd\"") {
            continue;
        }
        if let Ok(v) = serde_json::from_str::<Value>(&line)
            && let Some(c) = v
                .get("cwd")
                .or_else(|| v.pointer("/payload/cwd"))
                .and_then(Value::as_str)
        {
            return Some(c.to_string());
        }
    }
    None
}

fn jsonl_files(dir: &Path) -> Vec<(PathBuf, i64)> {
    let mut out = Vec::new();
    if let Ok(rd) = fs::read_dir(dir) {
        for e in rd.flatten() {
            let p = e.path();
            if p.extension().and_then(|x| x.to_str()) == Some("jsonl") {
                let m = mtime_ms(&p);
                out.push((p, m));
            }
        }
    }
    out.sort_by_key(|e| std::cmp::Reverse(e.1));
    out
}

fn walk_jsonl_recursive(dir: &Path, depth: usize, out: &mut Vec<(PathBuf, i64)>) {
    if depth == 0 {
        return;
    }
    if let Ok(rd) = fs::read_dir(dir) {
        for e in rd.flatten() {
            let p = e.path();
            if p.is_dir() {
                walk_jsonl_recursive(&p, depth - 1, out);
            } else if p.extension().and_then(|x| x.to_str()) == Some("jsonl") {
                let m = mtime_ms(&p);
                out.push((p, m));
            }
        }
    }
}

struct Acc {
    /// The cwd as first recorded (the map key is [`path_key`] of it).
    path: String,
    sources: Vec<String>,
    sessions: u32,
    last: i64,
}

fn add_hit(map: &mut HashMap<String, Acc>, cwd: String, source: &str, sessions: u32, last: i64) {
    let e = map.entry(path_key(&cwd)).or_insert(Acc {
        path: cwd,
        sources: Vec::new(),
        sessions: 0,
        last: 0,
    });
    if !e.sources.iter().any(|s| s == source) {
        e.sources.push(source.to_string());
    }
    e.sessions += sessions;
    e.last = e.last.max(last);
}

/// Where scratch folders live, never suggested by discovery: `/private/tmp` and `/tmp` on
/// macOS and Linux (compared as text, as always), the temp folder on Windows.
pub fn scratch_places() -> Vec<PathBuf> {
    #[cfg(windows)]
    {
        scratch_places_for(&std::env::temp_dir())
    }
    #[cfg(not(windows))]
    {
        vec![PathBuf::from("/private/tmp"), PathBuf::from("/tmp")]
    }
}

/// Windows: the temp folder `temp` as given, and in its long and short (8.3) forms, since a
/// cwd may be recorded in any of them (`C:\Users\RUNNER~1\...` and `C:\Users\runneradmin\...`
/// are one folder).
#[cfg(windows)]
fn scratch_places_for(temp: &Path) -> Vec<PathBuf> {
    let long = fs::canonicalize(temp)
        .ok()
        .map(|p| PathBuf::from(p.to_string_lossy().trim_start_matches(r"\\?\")));
    let short = fondation_platform::fs_identity::short_path(long.as_deref().unwrap_or(temp));
    let mut places = vec![temp.to_path_buf()];
    for p in [long, short].into_iter().flatten() {
        let key = path_key(&p.to_string_lossy());
        if !places.iter().any(|q| path_key(&q.to_string_lossy()) == key) {
            places.push(p);
        }
    }
    places
}

/// The key of a recorded cwd: the text itself on macOS and Linux; on Windows `\` for `/`,
/// lower case and no trailing separator, so two spellings of one folder are one project.
fn path_key(path: &str) -> String {
    if cfg!(windows) {
        let k = path.replace('/', "\\").to_lowercase();
        match k.trim_end_matches('\\') {
            t if t.ends_with(':') => format!("{t}\\"),
            t => t.to_string(),
        }
    } else {
        path.to_string()
    }
}

fn is_root(path: &str) -> bool {
    if cfg!(windows) {
        Path::new(path).parent().is_none()
    } else {
        path == "/"
    }
}

/// Inside the other app's state folder (`/.t3/` in the path; either separator on Windows).
fn is_state_dir(key: &str) -> bool {
    if cfg!(windows) {
        key.contains("\\.t3\\")
    } else {
        key.contains(LEGACY_STATE_DIR)
    }
}

/// Under the scratch place `place`: a text prefix on macOS and Linux, as always; on Windows the
/// place itself or a folder below it, compared by [`path_key`].
fn is_under(key: &str, path: &str, place: &Path) -> bool {
    let place = place.to_string_lossy();
    if cfg!(windows) {
        let place = path_key(&place);
        key == place || key.starts_with(&format!("{}\\", place.trim_end_matches('\\')))
    } else {
        path.starts_with(&*place)
    }
}

/// "Find my projects" : lit l'historique Claude Code (`~/.claude/projects`) et Codex
/// (`~/.codex/sessions`), garde les dossiers qui existent encore, les plus récents d'abord.
/// Lecture seule ; seules les premières lignes de chaque session sont lues. Never suggested:
/// the home itself, a root, the other app's state folder and anything under one of `scratch`
/// (the daemon passes [`scratch_places`]).
pub fn discover_projects(home: &Path, limit: usize, scratch: &[PathBuf]) -> Vec<DiscoveredProject> {
    let mut map: HashMap<String, Acc> = HashMap::new();

    // Claude Code : un dossier par cwd, des sessions .jsonl dedans.
    if let Ok(rd) = fs::read_dir(home.join(".claude/projects")) {
        for e in rd.flatten() {
            let dir = e.path();
            if !dir.is_dir() {
                continue;
            }
            let files = jsonl_files(&dir);
            if files.is_empty() {
                continue;
            }
            let last = files[0].1;
            // Le cwd est le même pour toutes les sessions du dossier : on prend la première qui le donne.
            if let Some(cwd) = files
                .iter()
                .take(4)
                .find_map(|(p, _)| first_cwd_in_jsonl(p, 40))
            {
                add_hit(&mut map, cwd, "claude", files.len() as u32, last);
            }
        }
    }

    // Codex : sessions/AAAA/MM/JJ/*.jsonl, on borne aux 400 plus récentes.
    let mut codex = Vec::new();
    walk_jsonl_recursive(&home.join(".codex/sessions"), 4, &mut codex);
    codex.sort_by_key(|e| std::cmp::Reverse(e.1));
    for (p, m) in codex.into_iter().take(400) {
        if let Some(cwd) = first_cwd_in_jsonl(&p, 5) {
            add_hit(&mut map, cwd, "codex", 1, m);
        }
    }

    let home_key = path_key(&home.to_string_lossy());
    let mut out: Vec<DiscoveredProject> = map
        .into_iter()
        .filter(|(key, a)| key != &home_key && !is_root(&a.path) && Path::new(&a.path).is_dir())
        .filter(|(key, a)| !is_state_dir(key) && !scratch.iter().any(|s| is_under(key, &a.path, s)))
        .map(|(_, a)| {
            let path = a.path;
            let p = Path::new(&path);
            DiscoveredProject {
                name: p
                    .file_name()
                    .map(|n| n.to_string_lossy().to_string())
                    .unwrap_or_else(|| path.clone()),
                is_git: p.join(".git").exists(),
                path,
                sources: a.sources,
                session_count: a.sessions,
                last_used_ms: a.last,
            }
        })
        .collect();
    out.sort_by_key(|e| std::cmp::Reverse(e.last_used_ms));
    out.truncate(limit);
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(windows)]
    use fondation_platform::test_support::{OnCi, skip};

    #[test]
    fn normalizes_github_shorthand_and_rejects_junk() {
        assert_eq!(
            normalize_clone_url("octo/hello").unwrap(),
            "https://github.com/octo/hello.git"
        );
        assert_eq!(
            normalize_clone_url("git@github.com:o/r.git").unwrap(),
            "git@github.com:o/r.git"
        );
        assert!(normalize_clone_url("--upload-pack=evil").is_err());
        assert!(normalize_clone_url("a b").is_err());
        assert!(normalize_clone_url("just-a-word").is_err());
        assert_eq!(
            repo_name_from_url("https://x.y/a/fondation.git").as_deref(),
            Some("fondation")
        );
        assert_eq!(
            repo_name_from_url("git@github.com:o/r.git").as_deref(),
            Some("r")
        );
    }

    /// A local folder is a clone source on Windows as on macOS: a drive path (either slash) or
    /// a UNC share, never a drive-relative or root-relative one.
    #[cfg(windows)]
    #[test]
    fn a_windows_folder_is_a_clone_source_windows() {
        for ok in [
            r"C:\src\demo",
            "C:/src/demo",
            r"\\server\share\demo",
            r"D:\x\demo.git",
        ] {
            assert_eq!(normalize_clone_url(ok).unwrap(), ok);
            assert_eq!(repo_name_from_url(ok).as_deref(), Some("demo"), "{ok}");
        }
        for bad in [
            r"C:src\demo",
            r"\src\demo",
            "/src/demo",
            r"C:\my repo",
            "-C:\\x",
            r"\\?\C:\x",
            r"\\.\C:\x",
            r"\\?\UNC\server\share\x",
            "//?/C:/x",
            r"\\?/C:\x",
            "//./C:/x",
            r"/\?\C:\x",
        ] {
            assert!(normalize_clone_url(bad).is_err(), "{bad}");
        }
    }

    #[cfg(windows)]
    #[test]
    fn a_folder_name_holds_no_drive_and_no_stream_windows() {
        for bad in [
            "C:x",
            "x:y",
            "NUL",
            "x.",
            r"..\..\Users\me\x",
            r"a\b",
            "a/b",
            "..",
        ] {
            assert!(validate_folder_name(bad).is_err(), "{bad}");
        }
        assert_eq!(validate_folder_name(" x ").unwrap(), "x");
    }

    #[test]
    fn init_and_clone_local_repo() {
        let tmp = tempfile::tempdir().unwrap();
        let created = init_new_project(tmp.path(), "demo").unwrap();
        assert!(created.join(".git").exists());
        assert!(init_new_project(tmp.path(), "../evil").is_err());
        assert!(init_new_project(Path::new("relative"), "x").is_err());

        // Un commit pour que le clone ait du contenu.
        fs::write(created.join("README.md"), "hi").unwrap();
        for args in [
            vec!["add", "."],
            vec![
                "-c",
                "user.name=t",
                "-c",
                "user.email=t@t",
                "commit",
                "-qm",
                "init",
            ],
        ] {
            assert!(
                Command::new("git")
                    .arg("-C")
                    .arg(&created)
                    .args(&args)
                    .status()
                    .unwrap()
                    .success()
            );
        }
        let dest = tmp.path().join("clones");
        fs::create_dir_all(&dest).unwrap();
        let cloned = clone_repo(created.to_str().unwrap(), &dest, Some("copy")).unwrap();
        assert!(cloned.join("README.md").exists());
        // Destination non vide : refus.
        assert!(clone_repo(created.to_str().unwrap(), &dest, Some("copy")).is_err());
    }

    #[test]
    fn discovers_projects_from_agent_history() {
        // No scratch place: the temp folder holding this home is not skipped.
        let home = tempfile::tempdir().unwrap();
        let proj = home.path().join("work/app");
        fs::create_dir_all(proj.join(".git")).unwrap();
        let cdir = home.path().join(".claude/projects/-work-app");
        fs::create_dir_all(&cdir).unwrap();
        fs::write(
            cdir.join("s1.jsonl"),
            format!(
                "{{\"type\":\"x\"}}\n{}\n",
                serde_json::json!({ "cwd": proj })
            ),
        )
        .unwrap();
        let xdir = home.path().join(".codex/sessions/2026/12/01");
        fs::create_dir_all(&xdir).unwrap();
        fs::write(
            xdir.join("r.jsonl"),
            format!(
                "{}\n",
                serde_json::json!({ "type": "session_meta", "payload": { "cwd": proj } })
            ),
        )
        .unwrap();
        // Un cwd disparu est ignoré.
        let gone = home.path().join(".claude/projects/-gone");
        fs::create_dir_all(&gone).unwrap();
        fs::write(gone.join("s.jsonl"), "{\"cwd\":\"/definitely/not/here\"}\n").unwrap();

        let found = discover_projects(home.path(), 10, &[]);
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].name, "app");
        assert!(found[0].is_git);
        assert_eq!(found[0].session_count, 2);
        assert!(found[0].sources.contains(&"claude".to_string()));
        assert!(found[0].sources.contains(&"codex".to_string()));
    }

    /// One Claude session per cwd, in `home`.
    fn claude_sessions(home: &Path, cwds: &[String]) {
        for (i, cwd) in cwds.iter().enumerate() {
            let dir = home.join(".claude").join("projects").join(format!("p{i}"));
            fs::create_dir_all(&dir).unwrap();
            let line = serde_json::json!({ "cwd": cwd });
            fs::write(dir.join("s.jsonl"), format!("{line}\n")).unwrap();
        }
    }

    /// The other app's state folder, a scratch place and the home itself are never suggested.
    /// On Windows the filters take either separator and any case, and one folder recorded
    /// with two spellings is one project.
    #[test]
    fn discovery_skips_state_scratch_and_home() {
        let home = tempfile::tempdir().unwrap();
        let h = home.path();
        let app = h.join("work").join("app");
        let state = h.join(".t3").join("w").join("p");
        let scratch = h.join("scratch");
        for d in [&app, &state, &scratch.join("p")] {
            fs::create_dir_all(d).unwrap();
        }
        let text = |p: &Path| p.to_string_lossy().into_owned();
        #[cfg_attr(not(windows), allow(unused_mut))]
        let mut cwds = vec![text(&app), text(&state), text(&scratch.join("p")), text(h)];
        #[cfg(windows)]
        {
            let other = |p: &Path| text(p).to_uppercase().replace('\\', "/");
            cwds.extend([
                other(&app),
                other(&state),
                other(&scratch.join("p")),
                other(h),
            ]);
        }
        claude_sessions(h, &cwds);
        #[cfg(windows)]
        let scratch = PathBuf::from(text(&scratch).to_uppercase());
        let found = discover_projects(h, 10, &[scratch]);
        let paths: Vec<&str> = found.iter().map(|p| p.path.as_str()).collect();
        assert_eq!(paths.len(), 1, "{paths:?}");
        assert_eq!(found[0].name.to_lowercase(), "app");
        assert_eq!(found[0].session_count, if cfg!(windows) { 2 } else { 1 });
    }

    /// Windows: the daemon's scratch places hide a folder under the real temp folder whatever
    /// its spelling there: the short (8.3) or long form, `/` or `\`, any case.
    #[cfg(windows)]
    #[test]
    fn the_temp_folder_is_scratch_in_any_spelling_windows() {
        let temp = std::env::temp_dir();
        // The other form of the real temp folder: long when it is given short (a CI runner's
        // `RUNNER~1`), short otherwise.
        let long = fs::canonicalize(&temp)
            .map(|p| PathBuf::from(p.to_string_lossy().trim_start_matches(r"\\?\")))
            .unwrap();
        let other = if temp.to_string_lossy().contains('~') {
            Some(long)
        } else {
            fondation_platform::fs_identity::short_path(&long)
        };
        let Some(other) =
            other.filter(|o| path_key(&o.to_string_lossy()) != path_key(&temp.to_string_lossy()))
        else {
            skip(
                OnCi::Has,
                &format!("the temp folder {temp:?} has one spelling only"),
            );
            return;
        };
        let home = tempfile::tempdir().unwrap();
        let scratch = tempfile::tempdir().unwrap();
        fs::create_dir_all(scratch.path().join("proj")).unwrap();
        let rel = scratch.path().strip_prefix(&temp).unwrap();
        let cwd = other.join(rel).join("proj");
        let cwd = cwd.to_string_lossy().to_uppercase().replace('\\', "/");
        claude_sessions(home.path(), std::slice::from_ref(&cwd));
        assert_eq!(discover_projects(home.path(), 10, &[]).len(), 1, "{cwd}");
        let found = discover_projects(home.path(), 10, &scratch_places());
        assert!(found.is_empty(), "{cwd}: {found:?}");
    }

    /// Windows: a temp folder given by its short form also hides what is recorded under its
    /// long form, and the other way round.
    #[cfg(windows)]
    #[test]
    fn a_temp_folder_is_scratch_in_its_short_and_long_forms_windows() {
        let home = tempfile::tempdir().unwrap();
        let base = tempfile::tempdir().unwrap();
        let temp = base.path().join("Fondation Scratch Long");
        fs::create_dir_all(temp.join("proj")).unwrap();
        let long = fs::canonicalize(&temp).unwrap();
        let long = PathBuf::from(long.to_string_lossy().trim_start_matches(r"\\?\"));
        let Some(short) = fondation_platform::fs_identity::short_path(&long) else {
            skip(OnCi::Has, "no 8.3 names on this volume");
            return;
        };
        for (given, recorded) in [(&short, &long), (&long, &short)] {
            claude_sessions(
                home.path(),
                &[recorded.join("proj").to_string_lossy().into_owned()],
            );
            assert_eq!(discover_projects(home.path(), 10, &[]).len(), 1);
            let found = discover_projects(home.path(), 10, &scratch_places_for(given));
            assert!(found.is_empty(), "{given:?} {recorded:?}: {found:?}");
        }
    }

    /// The scratch places of the system: `/tmp` and `/private/tmp` on macOS and Linux; on
    /// Windows the temp folder, as given and in its long and short forms.
    #[test]
    fn scratch_places_of_this_system() {
        let places = scratch_places();
        if cfg!(windows) {
            assert!(places.contains(&std::env::temp_dir()), "{places:?}");
        } else {
            assert_eq!(
                places,
                [PathBuf::from("/private/tmp"), PathBuf::from("/tmp")]
            );
        }
    }
}
