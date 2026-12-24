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
//! a hash of its source and text, so importing twice adds nothing. A line that changed in its file
//! takes the place of the old one, unless the person edited that memory. A preview lists what
//! would be added before anything is written.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use fondation_memory::text::normalize_text;
use fondation_memory::{Kind, MAX_TEXT_CHARS, NewMemory, Scope};
use serde::Serialize;
use sha2::{Digest, Sha256};

use super::shared;
use crate::FondationRuntime;

/// Bullets taken from one Markdown file at most.
const MAX_BULLETS: usize = 200;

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
        m.import_path = Some(self.path.clone());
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

/// The bullets of a Markdown file (`- ` or `* `), without the marker, each with the lines that
/// go on under it. A bullet that ends with a colon goes in front of its sub-bullets. Code blocks
/// are left out.
pub fn bullets(text: &str) -> Vec<String> {
    let mut out: Vec<(usize, String)> = Vec::new();
    // The bullet with a colon the next, deeper ones belong to.
    let mut parent: Option<(usize, String)> = None;
    let mut open = false;
    let mut code = false;
    for l in text.lines() {
        let t = l.trim();
        if t.starts_with("```") {
            code = !code;
            open = false;
            continue;
        }
        if code {
            continue;
        }
        let depth = l.len() - l.trim_start().len();
        if let Some(b) = t.strip_prefix("- ").or_else(|| t.strip_prefix("* ")) {
            if let Some((d, last)) = out.last()
                && last.ends_with(':')
                && depth > *d
            {
                parent = out.pop();
            }
            if parent.as_ref().is_some_and(|(d, _)| depth <= *d) {
                parent = None;
            }
            let b = b.trim().replace("**", "");
            let b = match &parent {
                Some((_, p)) => format!("{p} {b}"),
                None => b,
            };
            out.push((depth, b));
            open = true;
        } else if t.is_empty() || depth == 0 {
            open = false;
        } else if open && let Some((_, last)) = out.last_mut() {
            last.push(' ');
            last.push_str(&t.replace("**", ""));
        }
    }
    out.into_iter()
        .map(|(_, b)| b)
        .filter(|b| b.chars().count() >= 12)
        .collect()
}

/// A text in pieces a memory can hold, cut between paragraphs, else between sentences, else
/// between words. Headings are left out.
fn pieces(text: &str) -> Vec<String> {
    let mut parts: Vec<String> = Vec::new();
    for block in text.split("\n\n") {
        let block: Vec<&str> = block
            .lines()
            .map(str::trim)
            .filter(|l| !l.is_empty() && !l.starts_with('#'))
            .collect();
        let block = block.join(" ");
        if block.chars().count() <= MAX_TEXT_CHARS {
            parts.push(block);
            continue;
        }
        for sentence in block.split_inclusive(". ") {
            if sentence.chars().count() <= MAX_TEXT_CHARS {
                parts.push(sentence.trim().into());
            } else {
                parts.extend(sentence.split_whitespace().map(str::to_string));
            }
        }
    }
    let mut out: Vec<String> = Vec::new();
    for p in parts.into_iter().filter(|p| !p.is_empty()) {
        match out.last_mut() {
            Some(last) if last.chars().count() + 1 + p.chars().count() <= MAX_TEXT_CHARS => {
                last.push(' ');
                last.push_str(&p);
            }
            _ => out.push(p.chars().take(MAX_TEXT_CHARS).collect()),
        }
    }
    out
}

/// Two pieces are two subjects: one must not replace the other.
fn numbered(subject: &str, n: usize) -> String {
    match n {
        0 => subject.to_string(),
        _ => format!("{subject} part {}", n + 1),
    }
}

/// What was found, the files that were read (a line can have left one of them), and how many
/// lines or files were left out.
#[derive(Debug, Default)]
pub struct Found {
    pub candidates: Vec<Candidate>,
    files: Vec<(String, PathBuf)>,
    skipped: u32,
}

impl Found {
    fn read(&mut self, origin: &str, path: &Path) -> Option<String> {
        let text = std::fs::read_to_string(path).ok()?;
        self.files.push((origin.into(), path.to_path_buf()));
        Some(text)
    }

    fn bullets(&mut self, origin: &str, path: &Path, scope: &Scope, pinned: bool) {
        let Some(text) = self.read(origin, path) else {
            return;
        };
        let mut lines: Vec<String> = bullets(&text).iter().flat_map(|b| pieces(b)).collect();
        self.skipped += lines.len().saturating_sub(MAX_BULLETS) as u32;
        lines.truncate(MAX_BULLETS);
        self.candidates
            .extend(lines.into_iter().map(|text| Candidate {
                origin: origin.into(),
                path: path.display().to_string(),
                scope: scope.key(),
                kind: Kind::Semantic,
                subject: String::new(),
                text,
                pinned,
            }));
    }
}

fn subject_of(name: &str) -> String {
    name.replace(['-', '_'], " ")
}

/// Claude Code memory files of one config dir, matched to projects by folder name. What is
/// about a project Fondation does not know is left out: it would go to every chat.
fn claude_memories(out: &mut Found, config_dir: &Path, projects: &HashMap<String, String>) {
    let Ok(dirs) = std::fs::read_dir(config_dir.join("projects")) else {
        return;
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
            let Some(text) = out.read("claude-memory", &p) else {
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
                (_, None) => {
                    out.skipped += 1;
                    continue;
                }
            };
            let subject = subject_of(
                fm.get("name")
                    .map(String::as_str)
                    .unwrap_or(name.trim_end_matches(".md")),
            );
            for (n, text) in pieces(&body).into_iter().enumerate() {
                out.candidates.push(Candidate {
                    origin: "claude-memory".into(),
                    path: p.display().to_string(),
                    scope: scope.key(),
                    kind,
                    subject: numbered(&subject, n),
                    text,
                    pinned: false,
                });
            }
        }
    }
}

/// Every candidate Fondation can read now, with `home` as the user's home folder.
fn collect(rt: &Arc<FondationRuntime>, home: &Path) -> Found {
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
    let mut out = Found::default();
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
        claude_memories(&mut out, d, &by_folder);
        out.bullets("claude-md", &d.join("CLAUDE.md"), &Scope::User, false);
    }
    out.bullets(
        "agents-md",
        &home.join(".codex/AGENTS.md"),
        &Scope::User,
        false,
    );
    for (id, name, root) in &projects {
        let scope = Scope::Project(id.clone());
        let root = PathBuf::from(root);
        out.bullets("claude-md", &root.join("CLAUDE.md"), &scope, false);
        out.bullets("agents-md", &root.join("AGENTS.md"), &scope, false);
        let backup = super::super::global(rt);
        out.bullets(
            "fondation-memory-md",
            &backup.project_memory_path(name),
            &scope,
            true,
        );
    }
    let notes = super::super::global(rt).repo_dir().join("notes");
    if let Ok(files) = std::fs::read_dir(&notes) {
        for f in files.flatten() {
            let Some(text) = out.read("fondation-notes", &f.path()) else {
                continue;
            };
            let (title, body) = text.trim().split_once('\n').unwrap_or(("", ""));
            let title = title.trim_start_matches('#').trim();
            for text in pieces(body) {
                let text = pieces(&format!("{title}: {text}"));
                out.candidates
                    .extend(text.into_iter().map(|text| Candidate {
                        origin: "fondation-notes".into(),
                        path: f.path().display().to_string(),
                        scope: Scope::User.key(),
                        kind: Kind::Episodic,
                        subject: String::new(),
                        text,
                        pinned: false,
                    }));
            }
        }
    }
    if let Some(bots) = rt.bots() {
        for b in bots.store.list_bots().unwrap_or_default() {
            out.bullets(
                "bot-memory",
                &bots.paths.memory(&b.id),
                &Scope::Agent(b.id.clone()),
                false,
            );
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
    /// Lines that look like a secret or are about health.
    pub refused: u32,
    /// Files of projects Fondation does not know, and lines past the limit of one file.
    pub skipped: u32,
    /// Imported before, and no longer in their file.
    pub closed: u32,
}

/// Preview (`apply` false: what is new, nothing written) or import (`apply` true). Only the
/// given origins when `origins` is not empty.
pub fn run(
    rt: &Arc<FondationRuntime>,
    apply: bool,
    origins: &[String],
) -> Result<ImportReport, String> {
    run_in(rt, apply, origins, &dirs::home_dir().unwrap_or_default())
}

pub fn run_in(
    rt: &Arc<FondationRuntime>,
    apply: bool,
    origins: &[String],
    home: &Path,
) -> Result<ImportReport, String> {
    let c = shared(rt).ok_or("The memory store could not open.")?;
    let wanted = |origin: &String| origins.is_empty() || origins.contains(origin);
    let mut found = collect(rt, home);
    found.candidates.retain(|cand| wanted(&cand.origin));
    let mut report = ImportReport {
        skipped: found.skipped,
        ..Default::default()
    };
    // First what left its file, so that a changed line takes the place of the old one.
    for (_, path) in found.files.iter().filter(|(origin, _)| wanted(origin)) {
        let path = path.display().to_string();
        let keys: Vec<String> = (found.candidates.iter())
            .filter(|cand| cand.path == path)
            .map(Candidate::key)
            .collect();
        let gone = c
            .store
            .import_gone(&path, &keys)
            .map_err(|e| e.to_string())?;
        report.closed += gone.len() as u32;
        for id in gone.iter().filter(|_| apply) {
            c.store
                .close_import(id, crate::now_ms())
                .map_err(|e| e.to_string())?;
        }
    }
    let mut seen = HashSet::new();
    for cand in found.candidates {
        if fondation_memory::guard::refusal(&cand.subject, &cand.text).is_some() {
            report.refused += 1;
            continue;
        }
        let known = c
            .store
            .is_imported(&cand.key(), &cand.scope, &cand.text)
            .map_err(|e| e.to_string())?;
        // The same line in two files is one memory.
        if known || !seen.insert((cand.scope.clone(), normalize_text(&cand.text))) {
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
        skipped = report.skipped,
        closed = report.closed,
        "memory_import"
    );
    Ok(report)
}
