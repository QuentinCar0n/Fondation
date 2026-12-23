//! Import into the central memory (#15, spec section 5). Read only: Fondation never writes
//! `CLAUDE.md`, `AGENTS.md` or Claude Code's file memory (owner decision 5).
//!
//! Sources:
//! - Claude Code file memory, `<config dir>/projects/<folder>/memory/*.md` (every Claude
//!   config dir Fondation knows): the frontmatter `type` maps `user` to a user fact, `feedback`
//!   to a user procedure, `project` and `reference` to the project whose folder matches.
//! - `CLAUDE.md` and `AGENTS.md`: the global ones (user scope) and each project's (project
//!   scope), one memory per bullet.
//! - The backup's `projects/<project>/MEMORY.md` (pinned) and `notes/*.md`.
//! - Each bot's `MEMORY.md` (`agent:<bot>`; the bot keeps its file).
//!
//! Every candidate goes through the write guards (no secrets, no health data) and is keyed by
//! a hash of its source and text, so importing twice adds nothing. A preview lists what would
//! be added before anything is written.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use fondation_memory::{Kind, NewMemory, Scope};
use serde::Serialize;
use sha2::{Digest, Sha256};

use super::shared;
use crate::FondationRuntime;

/// Bullets taken from one Markdown file at most.
const MAX_BULLETS: usize = 80;

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Candidate {
    /// `claude-memory`, `claude-md`, `agents-md`, `fondation-memory-md`, `fondation-notes`,
    /// `bot-memory`.
    pub origin: String,
    pub path: String,
    pub scope: String,
    pub kind: fondation_memory::Kind,
    pub subject: String,
    pub text: String,
    pub pinned: bool,
}

impl Candidate {
    fn key(&self) -> String {
        format!(
            "{:x}",
            Sha256::digest(format!("{}\n{}", self.path, self.text).as_bytes())
        )
    }

    pub fn to_new(&self) -> NewMemory {
        let mut m = NewMemory::new(self.scope.clone(), self.kind, self.text.clone())
            .subject(self.subject.clone())
            .source(format!("import:{}", self.origin))
            .pinned(self.pinned)
            .confidence(0.8);
        m.import_key = Some(self.key());
        m
    }
}

/// Claude Code's folder name for a project path: every character other than a letter or a
/// digit becomes `-`.
pub fn claude_folder(path: &str) -> String {
    path.chars()
        .map(|c| if c.is_ascii_alphanumeric() { c } else { '-' })
        .collect()
}

/// Frontmatter fields and body of a Markdown memory file.
pub fn frontmatter(text: &str) -> (HashMap<String, String>, String) {
    let mut fields = HashMap::new();
    let Some(rest) = text.strip_prefix("---\n") else {
        return (fields, text.trim().to_string());
    };
    let Some(end) = rest.find("\n---") else {
        return (fields, text.trim().to_string());
    };
    for line in rest[..end].lines() {
        if let Some((k, v)) = line.split_once(':') {
            let v = v.trim().trim_matches('"').to_string();
            if !v.is_empty() {
                fields.insert(k.trim().to_string(), v);
            }
        }
    }
    let body = rest[end + 4..].trim_start_matches(['-', '\n']).trim();
    (fields, body.to_string())
}

/// Bullet lines of a Markdown file (`- ` or `* `), without the marker, skipping links-only
/// index lines and headings.
pub fn bullets(text: &str) -> Vec<String> {
    text.lines()
        .filter_map(|l| {
            let t = l.trim_start();
            t.strip_prefix("- ")
                .or_else(|| t.strip_prefix("* "))
                .map(str::trim)
        })
        .filter(|b| b.chars().count() >= 12)
        .map(|b| b.replace("**", ""))
        .take(MAX_BULLETS)
        .collect()
}

fn subject_of(name: &str) -> String {
    name.replace(['-', '_'], " ")
}

/// Claude Code memory files of one config dir, matched to projects by folder name.
pub fn claude_memories(config_dir: &Path, projects: &HashMap<String, String>) -> Vec<Candidate> {
    let mut out = Vec::new();
    let Ok(dirs) = std::fs::read_dir(config_dir.join("projects")) else {
        return out;
    };
    for d in dirs.flatten() {
        let folder = d.file_name().to_string_lossy().to_string();
        let project = projects.get(&folder).cloned();
        let Ok(files) = std::fs::read_dir(d.path().join("memory")) else {
            continue;
        };
        for f in files.flatten() {
            let p = f.path();
            let name = f.file_name().to_string_lossy().to_string();
            if !name.ends_with(".md") || name == "MEMORY.md" {
                continue;
            }
            let Ok(text) = std::fs::read_to_string(&p) else {
                continue;
            };
            let (fm, body) = frontmatter(&text);
            if body.is_empty() {
                continue;
            }
            let ty = fm
                .get("type")
                .or_else(|| fm.get("  type"))
                .map(String::as_str)
                .or_else(|| {
                    text.lines()
                        .find_map(|l| l.trim().strip_prefix("type:").map(str::trim))
                })
                .unwrap_or("project");
            let (scope, kind) = match (ty, &project) {
                ("user", _) => (Scope::User, Kind::Semantic),
                ("feedback", _) => (Scope::User, Kind::Procedural),
                (_, Some(pid)) => (Scope::Project(pid.clone()), Kind::Semantic),
                (_, None) => (Scope::User, Kind::Semantic),
            };
            let first = body
                .split("\n\n")
                .next()
                .unwrap_or(&body)
                .replace('\n', " ");
            out.push(Candidate {
                origin: "claude-memory".into(),
                path: p.display().to_string(),
                scope: scope.key(),
                kind,
                subject: subject_of(
                    fm.get("name")
                        .map(String::as_str)
                        .unwrap_or(name.trim_end_matches(".md")),
                ),
                text: first,
                pinned: false,
            });
        }
    }
    out
}

fn bullet_candidates(origin: &str, path: &Path, scope: &Scope, pinned: bool) -> Vec<Candidate> {
    let Ok(text) = std::fs::read_to_string(path) else {
        return Vec::new();
    };
    bullets(&text)
        .into_iter()
        .map(|b| Candidate {
            origin: origin.into(),
            path: path.display().to_string(),
            scope: scope.key(),
            kind: Kind::Semantic,
            subject: String::new(),
            text: b,
            pinned,
        })
        .collect()
}

/// Every candidate Fondation can read now, with `home` as the user's home folder.
pub fn collect(rt: &Arc<FondationRuntime>, home: &Path) -> Vec<Candidate> {
    let state = rt.store.load_orchestrator_state().ok();
    let projects: Vec<(String, String, String)> = state
        .as_ref()
        .map(|s| {
            s.projects
                .values()
                .map(|p| (p.id.clone(), p.name.clone(), p.root_path.clone()))
                .collect()
        })
        .unwrap_or_default();
    let by_folder: HashMap<String, String> = projects
        .iter()
        .map(|(id, _, root)| (claude_folder(root), id.clone()))
        .collect();
    let mut out = Vec::new();
    // Claude config dirs: the default one and those of Claude instances.
    let mut config_dirs = vec![home.join(".claude")];
    for c in rt.store.list_provider_configs().unwrap_or_default() {
        if let Some(d) = fondation_providers::claude_config_dir_from_args(&c.args)
            && !config_dirs.contains(&d)
        {
            config_dirs.push(d);
        }
    }
    for d in &config_dirs {
        out.extend(claude_memories(d, &by_folder));
        out.extend(bullet_candidates(
            "claude-md",
            &d.join("CLAUDE.md"),
            &Scope::User,
            false,
        ));
    }
    out.extend(bullet_candidates(
        "agents-md",
        &home.join(".codex/AGENTS.md"),
        &Scope::User,
        false,
    ));
    for (id, name, root) in &projects {
        let scope = Scope::Project(id.clone());
        let root = PathBuf::from(root);
        out.extend(bullet_candidates(
            "claude-md",
            &root.join("CLAUDE.md"),
            &scope,
            false,
        ));
        out.extend(bullet_candidates(
            "agents-md",
            &root.join("AGENTS.md"),
            &scope,
            false,
        ));
        let backup = super::super::global(rt);
        out.extend(bullet_candidates(
            "fondation-memory-md",
            &backup.project_memory_path(name),
            &scope,
            true,
        ));
    }
    let notes = super::super::global(rt).repo_dir().join("notes");
    if let Ok(files) = std::fs::read_dir(&notes) {
        for f in files.flatten() {
            let Ok(text) = std::fs::read_to_string(f.path()) else {
                continue;
            };
            let mut lines = text.lines().filter(|l| !l.trim().is_empty());
            let title = lines.next().unwrap_or("").trim_start_matches('#').trim();
            let body: Vec<&str> = lines.collect();
            if body.is_empty() {
                continue;
            }
            out.push(Candidate {
                origin: "fondation-notes".into(),
                path: f.path().display().to_string(),
                scope: Scope::User.key(),
                kind: Kind::Episodic,
                subject: String::new(),
                text: format!("{title}: {}", body.join(" ")),
                pinned: false,
            });
        }
    }
    if let Some(bots) = rt.bots() {
        for b in bots.store.list_bots().unwrap_or_default() {
            out.extend(bullet_candidates(
                "bot-memory",
                &bots.paths.memory(&b.id),
                &Scope::Agent(b.id.clone()),
                false,
            ));
        }
    }
    out
}

#[derive(Debug, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ImportReport {
    pub candidates: Vec<Candidate>,
    /// Counts by origin of what is (or would be) new.
    pub by_origin: HashMap<String, u32>,
    pub added: u32,
    pub already: u32,
    pub refused: u32,
}

/// Preview (`apply` false: what is new, nothing written) or import (`apply` true). Only the
/// given origins when `origins` is not empty.
pub fn run(
    rt: &Arc<FondationRuntime>,
    apply: bool,
    origins: &[String],
) -> Result<ImportReport, String> {
    let home = fondation_platform::paths::home_dir().unwrap_or_default();
    run_in(rt, apply, origins, &home)
}

pub fn run_in(
    rt: &Arc<FondationRuntime>,
    apply: bool,
    origins: &[String],
    home: &Path,
) -> Result<ImportReport, String> {
    let c = shared(rt).ok_or("The memory store could not open.")?;
    let mut report = ImportReport::default();
    for cand in collect(rt, home) {
        if !origins.is_empty() && !origins.contains(&cand.origin) {
            continue;
        }
        if fondation_memory::guard::refusal(&cand.text).is_some() {
            report.refused += 1;
            continue;
        }
        let known = c
            .store
            .has_import_key(&cand.key())
            .map_err(|e| e.to_string())?;
        if known {
            report.already += 1;
            continue;
        }
        if apply {
            match c.write(cand.to_new()) {
                Ok(o) if !o.duplicate => report.added += 1,
                Ok(_) => {
                    report.already += 1;
                    continue;
                }
                Err(_) => {
                    report.refused += 1;
                    continue;
                }
            }
        }
        *report.by_origin.entry(cand.origin.clone()).or_default() += 1;
        if report.candidates.len() < 300 {
            report.candidates.push(cand);
        }
    }
    tracing::info!(
        apply,
        added = report.added,
        already = report.already,
        refused = report.refused,
        "memory_import"
    );
    Ok(report)
}
