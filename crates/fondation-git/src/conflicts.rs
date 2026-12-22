//! Résolution des conflits de merge, de rebase, de cherry-pick et de revert.
//!
//! Refuse un commit tant qu'un fichier non fusionné garde des marqueurs
//! (`GitVcsDriverCore.commit.conflictMarkers`) et confie « Resolve conflicts » à un agent.
//! Fondation garde ce refus et ajoute une résolution à la main, faite par `git` lui-même :
//!
//! - détection : opération en cours (`MERGE_HEAD`, `rebase-merge`, `rebase-apply`,
//!   `CHERRY_PICK_HEAD`, `REVERT_HEAD`) et fichiers non fusionnés (`git ls-files -u`) ;
//! - vue « ours / base / theirs » : les trois étages de l'index (`:1:`, `:2:`, `:3:`) et les
//!   blocs calculés par `git merge-file --diff3` ;
//! - résolution par bloc (ours, theirs, base, les deux), d'un côté pour tout le fichier
//!   (`checkout --ours/--theirs`, ou `rm` quand ce côté a supprimé le fichier), ou à la main ;
//! - « marquer comme résolu » (`git add`), refusé tant que le fichier garde des marqueurs ;
//! - continuer (`commit --no-edit`, `rebase --continue`...) ou annuler (`--abort`) ;
//! - `rerere` actif sur les commandes lancées ici : une résolution déjà faite se rejoue seule.
//!
//! Les fichiers vus en conflit pendant l'opération sont notés dans `<git-dir>/fondation-conflicts`
//! pour lister aussi ceux déjà résolus ; le fichier disparaît à la fin de l'opération.

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

use serde::{Deserialize, Serialize};

use crate::{GitError, resolve_safe_path};

/// Taille des marqueurs demandée à `merge-file` : plus longue que les 7 caractères usuels pour
/// qu'un marqueur déjà présent dans le texte ne soit pas pris pour une frontière de bloc.
const MARKER: usize = 9;
const RECORD_FILE: &str = "fondation-conflicts";
/// Au-delà, un fichier est montré sans blocs (résolution par côté seulement).
pub const MAX_TEXT_BYTES: usize = 2 * 1024 * 1024;

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "kebab-case")]
pub enum ConflictOperation {
    Merge,
    Rebase,
    CherryPick,
    Revert,
}

impl ConflictOperation {
    fn verb(self) -> &'static str {
        match self {
            Self::Merge => "merge",
            Self::Rebase => "rebase",
            Self::CherryPick => "cherry-pick",
            Self::Revert => "revert",
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ConflictFile {
    pub path: String,
    /// `both-modified`, `both-added`, `deleted-by-us`, `deleted-by-them`, `added-by-us`,
    /// `added-by-them`, `both-deleted` ; `resolved` une fois ajouté à l'index.
    pub kind: String,
    pub resolved: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ConflictState {
    pub operation: Option<ConflictOperation>,
    /// Ce que « ours » désigne (branche courante pour un merge, base visée pour un rebase).
    pub ours_label: Option<String>,
    /// Ce que « theirs » désigne (branche fusionnée, commit rejoué).
    pub theirs_label: Option<String>,
    /// Rebase : étape courante et total (`msgnum`, `end`).
    pub step: Option<u32>,
    pub total_steps: Option<u32>,
    pub files: Vec<ConflictFile>,
    /// Nombre de fichiers encore non fusionnés.
    pub unresolved: usize,
    /// Plus aucun conflit : l'opération peut continuer.
    pub can_continue: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum ConflictSegment {
    Common {
        text: String,
    },
    Conflict {
        index: usize,
        ours: String,
        base: String,
        theirs: String,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ConflictFileDetail {
    pub path: String,
    pub kind: String,
    pub resolved: bool,
    /// Fichier binaire ou trop gros : seul un côté entier peut être choisi.
    pub binary: bool,
    pub base: Option<String>,
    pub ours: Option<String>,
    pub theirs: Option<String>,
    /// Contenu actuel du fichier sur disque (avec marqueurs tant qu'il n'est pas résolu).
    pub working: Option<String>,
    pub segments: Vec<ConflictSegment>,
    pub conflict_count: usize,
}

/// Choix pour un bloc : `ours`, `theirs`, `base`, `both` (ours puis theirs),
/// `both-theirs-first`, ou `custom` (texte de `custom[index]`).
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct ResolveRequest {
    pub path: String,
    /// Tout le fichier d'un côté : `ours` ou `theirs`.
    #[serde(default)]
    pub side: Option<String>,
    /// Un choix par bloc, dans l'ordre des `Conflict` de `segments`.
    #[serde(default)]
    pub choices: Option<Vec<String>>,
    #[serde(default)]
    pub custom: Option<BTreeMap<String, String>>,
    /// Texte complet écrit tel quel (édition à la main).
    #[serde(default)]
    pub content: Option<String>,
    /// Marquer résolu sans changer le fichier. Refusé s'il garde des marqueurs, sauf `force`.
    #[serde(default)]
    pub mark_only: bool,
    #[serde(default)]
    pub force: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ConflictActionResult {
    /// `ok`, `conflicts` (l'étape suivante du rebase est en conflit), `done`.
    pub outcome: String,
    pub message: String,
    pub state: ConflictState,
}

fn git(cwd: &Path, args: &[&str]) -> Command {
    let mut c = crate::git_command(cwd);
    c.args([
        "-c",
        "rerere.enabled=true",
        "-c",
        "rerere.autoUpdate=true",
        "-c",
        "core.quotepath=false",
    ])
    .args(args)
    .env("GIT_EDITOR", "true")
    .env("GIT_SEQUENCE_EDITOR", "true")
    .env("LC_ALL", "C");
    c
}

fn run(cwd: &Path, args: &[&str]) -> Result<std::process::Output, GitError> {
    Ok(git(cwd, args).output()?)
}

fn run_ok(cwd: &Path, args: &[&str]) -> Result<String, GitError> {
    let out = run(cwd, args)?;
    if !out.status.success() {
        return Err(GitError::Command(format!(
            "git {}: {}",
            args.join(" "),
            String::from_utf8_lossy(&out.stderr).trim()
        )));
    }
    Ok(String::from_utf8_lossy(&out.stdout).into_owned())
}

fn git_path(cwd: &Path, name: &str) -> Result<PathBuf, GitError> {
    let p = run_ok(cwd, &["rev-parse", "--git-path", name])?;
    let p = PathBuf::from(p.trim());
    Ok(if p.is_absolute() { p } else { cwd.join(p) })
}

/// Opération en cours dans ce worktree, s'il y en a une.
pub fn current_operation(cwd: &Path) -> Result<Option<ConflictOperation>, GitError> {
    if git_path(cwd, "rebase-merge")?.is_dir() || git_path(cwd, "rebase-apply")?.is_dir() {
        return Ok(Some(ConflictOperation::Rebase));
    }
    if git_path(cwd, "MERGE_HEAD")?.is_file() {
        return Ok(Some(ConflictOperation::Merge));
    }
    if git_path(cwd, "CHERRY_PICK_HEAD")?.is_file() {
        return Ok(Some(ConflictOperation::CherryPick));
    }
    if git_path(cwd, "REVERT_HEAD")?.is_file() {
        return Ok(Some(ConflictOperation::Revert));
    }
    Ok(None)
}

/// Fichiers non fusionnés et leurs étages présents (1 base, 2 ours, 3 theirs).
pub fn unmerged(cwd: &Path) -> Result<BTreeMap<String, Vec<u8>>, GitError> {
    let out = run_ok(cwd, &["ls-files", "-u", "-z"])?;
    let mut map: BTreeMap<String, Vec<u8>> = BTreeMap::new();
    for entry in out.split('\0').filter(|e| !e.is_empty()) {
        // "<mode> <sha> <stage>\t<path>"
        let Some((meta, path)) = entry.split_once('\t') else {
            continue;
        };
        let stage = meta
            .rsplit(' ')
            .next()
            .and_then(|s| s.parse::<u8>().ok())
            .unwrap_or(0);
        map.entry(path.to_string()).or_default().push(stage);
    }
    Ok(map)
}

fn kind_of(stages: &[u8]) -> &'static str {
    let has = |s| stages.contains(&s);
    match (has(1), has(2), has(3)) {
        (true, true, true) => "both-modified",
        (false, true, true) => "both-added",
        (true, false, true) => "deleted-by-us",
        (true, true, false) => "deleted-by-them",
        (false, true, false) => "added-by-us",
        (false, false, true) => "added-by-them",
        _ => "both-deleted",
    }
}

fn read_record(cwd: &Path) -> Result<BTreeMap<String, String>, GitError> {
    let p = git_path(cwd, RECORD_FILE)?;
    let text = fs::read_to_string(p).unwrap_or_default();
    Ok(text
        .lines()
        .filter_map(|l| l.split_once('\t'))
        .map(|(k, p)| (p.to_string(), k.to_string()))
        .collect())
}

fn write_record(cwd: &Path, rec: &BTreeMap<String, String>) -> Result<(), GitError> {
    let p = git_path(cwd, RECORD_FILE)?;
    if rec.is_empty() {
        let _ = fs::remove_file(p);
        return Ok(());
    }
    let body: String = rec.iter().map(|(p, k)| format!("{k}\t{p}\n")).collect();
    fs::write(p, body)?;
    Ok(())
}

fn clear_record(cwd: &Path) {
    if let Ok(p) = git_path(cwd, RECORD_FILE) {
        let _ = fs::remove_file(p);
    }
}

fn short_name(cwd: &Path, rev: &str) -> Option<String> {
    let out = run(cwd, &["name-rev", "--name-only", "--no-undefined", rev]).ok()?;
    let name = String::from_utf8_lossy(&out.stdout).trim().to_string();
    if out.status.success() && !name.is_empty() {
        return Some(name);
    }
    let out = run(cwd, &["rev-parse", "--short", rev]).ok()?;
    out.status
        .success()
        .then(|| String::from_utf8_lossy(&out.stdout).trim().to_string())
}

fn read_trim(p: PathBuf) -> Option<String> {
    fs::read_to_string(p)
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
}

/// État des conflits du worktree `cwd`.
pub fn conflict_state(cwd: &Path) -> Result<ConflictState, GitError> {
    let operation = current_operation(cwd)?;
    let unmerged = unmerged(cwd)?;
    let mut record = if operation.is_some() {
        read_record(cwd)?
    } else {
        BTreeMap::new()
    };
    for (path, stages) in &unmerged {
        record.insert(path.clone(), kind_of(stages).to_string());
    }
    if operation.is_some() {
        write_record(cwd, &record)?;
    } else {
        clear_record(cwd);
    }
    let files: Vec<ConflictFile> = record
        .iter()
        .map(|(path, kind)| ConflictFile {
            path: path.clone(),
            kind: kind.clone(),
            resolved: !unmerged.contains_key(path),
        })
        .collect();
    let (mut ours_label, mut theirs_label, mut step, mut total) = (None, None, None, None);
    let branch = run_ok(cwd, &["symbolic-ref", "--quiet", "--short", "HEAD"])
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    match operation {
        Some(ConflictOperation::Merge) => {
            ours_label = branch.or_else(|| short_name(cwd, "HEAD"));
            theirs_label = short_name(cwd, "MERGE_HEAD");
        }
        Some(ConflictOperation::Rebase) => {
            let dir = if git_path(cwd, "rebase-merge")?.is_dir() {
                git_path(cwd, "rebase-merge")?
            } else {
                git_path(cwd, "rebase-apply")?
            };
            ours_label = read_trim(dir.join("onto")).and_then(|sha| short_name(cwd, &sha));
            theirs_label = run_ok(cwd, &["log", "-1", "--format=%h %s", "REBASE_HEAD"])
                .ok()
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty());
            step = read_trim(dir.join("msgnum"))
                .or_else(|| read_trim(dir.join("next")))
                .and_then(|s| s.parse().ok());
            total = read_trim(dir.join("end"))
                .or_else(|| read_trim(dir.join("last")))
                .and_then(|s| s.parse().ok());
        }
        Some(ConflictOperation::CherryPick) | Some(ConflictOperation::Revert) => {
            ours_label = branch.or_else(|| short_name(cwd, "HEAD"));
            let head = if operation == Some(ConflictOperation::CherryPick) {
                "CHERRY_PICK_HEAD"
            } else {
                "REVERT_HEAD"
            };
            theirs_label = run_ok(cwd, &["log", "-1", "--format=%h %s", head])
                .ok()
                .map(|s| s.trim().to_string());
        }
        None => {}
    }
    let unresolved = unmerged.len();
    Ok(ConflictState {
        operation,
        ours_label,
        theirs_label,
        step,
        total_steps: total,
        can_continue: operation.is_some() && unresolved == 0,
        unresolved,
        files,
    })
}

fn stage_blob(cwd: &Path, stage: u8, path: &str) -> Result<Option<Vec<u8>>, GitError> {
    let spec = format!(":{stage}:{path}");
    let out = run(cwd, &["cat-file", "blob", &spec])?;
    Ok(out.status.success().then_some(out.stdout))
}

fn is_binary(b: &[u8]) -> bool {
    b.len() > MAX_TEXT_BYTES
        || b.iter().take(8000).any(|&c| c == 0)
        || std::str::from_utf8(b).is_err()
}

/// Découpe la sortie `merge-file --diff3` en blocs communs et blocs en conflit.
pub fn parse_diff3(text: &str, marker: usize) -> Vec<ConflictSegment> {
    let open = format!("{} ours", "<".repeat(marker));
    let mid_base = format!("{} base", "|".repeat(marker));
    let sep = "=".repeat(marker);
    let close = format!("{} theirs", ">".repeat(marker));
    let mut segs = Vec::new();
    let mut common = String::new();
    let (mut ours, mut base, mut theirs) = (String::new(), String::new(), String::new());
    // 0 hors bloc, 1 ours, 2 base, 3 theirs
    let mut state = 0;
    let mut index = 0;
    for line in text.split_inclusive('\n') {
        let bare = line.trim_end_matches('\n').trim_end_matches('\r');
        match state {
            0 if bare == open => {
                if !common.is_empty() {
                    segs.push(ConflictSegment::Common {
                        text: std::mem::take(&mut common),
                    });
                }
                state = 1;
            }
            0 => common.push_str(line),
            1 if bare == mid_base => state = 2,
            1 if bare == sep => state = 3,
            1 => ours.push_str(line),
            2 if bare == sep => state = 3,
            2 => base.push_str(line),
            3 if bare == close => {
                segs.push(ConflictSegment::Conflict {
                    index,
                    ours: std::mem::take(&mut ours),
                    base: std::mem::take(&mut base),
                    theirs: std::mem::take(&mut theirs),
                });
                index += 1;
                state = 0;
            }
            _ => theirs.push_str(line),
        }
    }
    if !common.is_empty() {
        segs.push(ConflictSegment::Common { text: common });
    }
    segs
}

fn three_way(base: &[u8], ours: &[u8], theirs: &[u8]) -> Result<String, GitError> {
    let dir = tempfile::tempdir()?;
    let (b, o, t) = (
        dir.path().join("base"),
        dir.path().join("ours"),
        dir.path().join("theirs"),
    );
    fs::write(&b, base)?;
    fs::write(&o, ours)?;
    fs::write(&t, theirs)?;
    let marker = format!("--marker-size={MARKER}");
    let out = crate::git_command(Path::new("."))
        .args([
            "merge-file",
            "-p",
            "--diff3",
            &marker,
            "-L",
            "ours",
            "-L",
            "base",
            "-L",
            "theirs",
        ])
        .arg(&o)
        .arg(&b)
        .arg(&t)
        .output()?;
    // Code de sortie = nombre de conflits (>= 0) ; négatif (255 et plus) = erreur.
    if out.status.code().is_none_or(|c| c > 127) {
        return Err(GitError::Command(format!(
            "git merge-file: {}",
            String::from_utf8_lossy(&out.stderr).trim()
        )));
    }
    Ok(String::from_utf8_lossy(&out.stdout).into_owned())
}

/// Vue « ours / base / theirs » d'un fichier en conflit (ou déjà résolu pendant l'opération).
pub fn conflict_file(cwd: &Path, path: &str) -> Result<ConflictFileDetail, GitError> {
    let abs = resolve_safe_path(cwd, path)?;
    let um = unmerged(cwd)?;
    let record = read_record(cwd)?;
    let resolved = !um.contains_key(path);
    let kind = um
        .get(path)
        .map(|s| kind_of(s).to_string())
        .or_else(|| record.get(path).cloned())
        .ok_or_else(|| GitError::Repo(format!("{path} is not in conflict")))?;
    let (base, ours, theirs) = if resolved {
        (None, None, None)
    } else {
        (
            stage_blob(cwd, 1, path)?,
            stage_blob(cwd, 2, path)?,
            stage_blob(cwd, 3, path)?,
        )
    };
    let working = fs::read(&abs).ok();
    let binary = [&base, &ours, &theirs, &working]
        .iter()
        .any(|b| b.as_deref().is_some_and(is_binary));
    let text = |b: &Option<Vec<u8>>| {
        if binary {
            None
        } else {
            b.as_ref().map(|v| String::from_utf8_lossy(v).into_owned())
        }
    };
    let segments = match (&ours, &theirs) {
        (Some(o), Some(t)) if !binary => {
            let empty = Vec::new();
            parse_diff3(&three_way(base.as_ref().unwrap_or(&empty), o, t)?, MARKER)
        }
        _ => Vec::new(),
    };
    let conflict_count = segments
        .iter()
        .filter(|s| matches!(s, ConflictSegment::Conflict { .. }))
        .count();
    Ok(ConflictFileDetail {
        path: path.to_string(),
        kind,
        resolved,
        binary,
        base: text(&base),
        ours: text(&ours),
        theirs: text(&theirs),
        working: text(&working),
        segments,
        conflict_count,
    })
}

/// Recompose le fichier à partir des blocs et d'un choix par bloc.
pub fn compose(
    segments: &[ConflictSegment],
    choices: &[String],
    custom: &BTreeMap<String, String>,
) -> Result<String, GitError> {
    let mut out = String::new();
    for seg in segments {
        match seg {
            ConflictSegment::Common { text } => out.push_str(text),
            ConflictSegment::Conflict {
                index,
                ours,
                base,
                theirs,
            } => {
                let choice = choices.get(*index).map(String::as_str).ok_or_else(|| {
                    GitError::Repo(format!("missing choice for conflict {}", index + 1))
                })?;
                match choice {
                    "ours" => out.push_str(ours),
                    "theirs" => out.push_str(theirs),
                    "base" => out.push_str(base),
                    "both" => {
                        out.push_str(ours);
                        out.push_str(theirs);
                    }
                    "both-theirs-first" => {
                        out.push_str(theirs);
                        out.push_str(ours);
                    }
                    "custom" => out.push_str(
                        custom
                            .get(&index.to_string())
                            .map(String::as_str)
                            .unwrap_or_default(),
                    ),
                    other => {
                        return Err(GitError::Repo(format!("unknown choice {other}")));
                    }
                }
            }
        }
    }
    Ok(out)
}

/// `text` with the line ends of the file on disk (`working`) when that file has one kind:
/// all CRLF (a `core.autocrlf=true` checkout) or all LF. A resolution, composed from the LF
/// blobs or sent by an editor, then keeps the line ends of the user's file. A file with both
/// kinds, or with no line end, gives `text` unchanged.
fn with_line_endings_of(working: &str, text: String) -> String {
    let lines = working.matches('\n').count();
    let crlf = working.matches("\r\n").count();
    if lines == 0 || (crlf != 0 && crlf != lines) {
        return text;
    }
    let lf = text.replace("\r\n", "\n");
    if crlf == 0 {
        return lf;
    }
    lf.replace('\n', "\r\n")
}

/// Première ligne (1-based) qui ressemble à un marqueur de conflit.
pub fn marker_line(text: &str) -> Option<usize> {
    let mut opened = None;
    for (i, line) in text.lines().enumerate() {
        if line.starts_with("<<<<<<<") {
            opened.get_or_insert(i + 1);
        } else if line.starts_with(">>>>>>>") && opened.is_some() {
            return opened;
        }
    }
    None
}

/// Applique une résolution et ajoute le fichier à l'index.
pub fn resolve(cwd: &Path, req: &ResolveRequest) -> Result<ConflictState, GitError> {
    let path = req.path.as_str();
    let abs = resolve_safe_path(cwd, path)?;
    let um = unmerged(cwd)?;
    let stages = um
        .get(path)
        .cloned()
        .ok_or_else(|| GitError::Conflict(format!("{path} has no unresolved conflict")))?;
    if let Some(side) = req.side.as_deref() {
        let stage = match side {
            "ours" => 2,
            "theirs" => 3,
            other => return Err(GitError::Repo(format!("unknown side {other}"))),
        };
        if stages.contains(&stage) {
            run_ok(cwd, &["checkout", &format!("--{side}"), "--", path])?;
            run_ok(cwd, &["add", "--", path])?;
        } else {
            // Ce côté a supprimé le fichier : la résolution est la suppression.
            run_ok(cwd, &["rm", "--quiet", "--force", "--", path])?;
        }
        return conflict_state(cwd);
    }
    let text = if let Some(content) = &req.content {
        Some(match fs::read_to_string(&abs) {
            Ok(working) => with_line_endings_of(&working, content.clone()),
            Err(_) => content.clone(),
        })
    } else if let Some(choices) = &req.choices {
        let detail = conflict_file(cwd, path)?;
        if detail.binary {
            return Err(GitError::Repo("binary file: pick ours or theirs".into()));
        }
        let text = compose(
            &detail.segments,
            choices,
            &req.custom.clone().unwrap_or_default(),
        )?;
        Some(match detail.working.as_deref() {
            Some(working) => with_line_endings_of(working, text),
            None => text,
        })
    } else if req.mark_only {
        None
    } else {
        return Err(GitError::Repo("nothing to resolve with".into()));
    };
    if let Some(text) = &text {
        if let Some(parent) = abs.parent() {
            fs::create_dir_all(parent)?;
        }
        fs::write(&abs, text)?;
    }
    if !req.force
        && let Ok(current) = fs::read_to_string(&abs)
        && let Some(line) = marker_line(&current)
    {
        return Err(GitError::Conflict(format!(
            "{path} still has conflict markers at line {line}"
        )));
    }
    if abs.exists() {
        run_ok(cwd, &["add", "--", path])?;
    } else {
        run_ok(cwd, &["rm", "--quiet", "--cached", "--", path])?;
    }
    conflict_state(cwd)
}

fn result(cwd: &Path, outcome: &str, message: String) -> Result<ConflictActionResult, GitError> {
    Ok(ConflictActionResult {
        outcome: outcome.into(),
        message,
        state: conflict_state(cwd)?,
    })
}

/// Continue l'opération en cours une fois chaque fichier résolu.
pub fn continue_operation(cwd: &Path) -> Result<ConflictActionResult, GitError> {
    let op = current_operation(cwd)?
        .ok_or_else(|| GitError::Conflict("No merge or rebase in progress".into()))?;
    let left = unmerged(cwd)?;
    if !left.is_empty() {
        return Err(GitError::Conflict(format!(
            "Resolve {} remaining file(s) first: {}",
            left.len(),
            left.keys().cloned().collect::<Vec<_>>().join(", ")
        )));
    }
    let out = match op {
        ConflictOperation::Merge => run(cwd, &["commit", "--no-edit", "--no-verify"])?,
        other => run(cwd, &[other.verb(), "--continue"])?,
    };
    if out.status.success() && current_operation(cwd)?.is_none() {
        clear_record(cwd);
        return result(cwd, "done", format!("{} completed", op.verb()));
    }
    if !unmerged(cwd)?.is_empty() {
        // Rebase : l'étape suivante bute sur de nouveaux conflits.
        clear_record(cwd);
        return result(cwd, "conflicts", "The next step has conflicts".into());
    }
    if out.status.success() {
        return result(cwd, "ok", format!("{} continued", op.verb()));
    }
    let err = String::from_utf8_lossy(&out.stderr);
    let msg = if err.trim().is_empty() {
        String::from_utf8_lossy(&out.stdout).into_owned()
    } else {
        err.into_owned()
    };
    Err(GitError::Command(msg.trim().to_string()))
}

/// Annule l'opération en cours et rend l'état d'avant.
pub fn abort_operation(cwd: &Path) -> Result<ConflictActionResult, GitError> {
    let op = current_operation(cwd)?
        .ok_or_else(|| GitError::Conflict("No merge or rebase in progress".into()))?;
    run_ok(cwd, &[op.verb(), "--abort"])?;
    clear_record(cwd);
    result(cwd, "done", format!("{} aborted", op.verb()))
}

/// Lance `git merge` ou `git rebase` sur `reference` ; s'arrête sur les conflits.
pub fn start_operation(
    cwd: &Path,
    operation: &str,
    reference: &str,
) -> Result<ConflictActionResult, GitError> {
    if reference.trim().is_empty() || reference.starts_with('-') {
        return Err(GitError::Repo("invalid reference".into()));
    }
    if let Some(op) = current_operation(cwd)? {
        return Err(GitError::Conflict(format!(
            "A {} is already in progress",
            op.verb()
        )));
    }
    let out = match operation {
        "merge" => run(cwd, &["merge", "--no-edit", "--no-ff", reference])?,
        "rebase" => run(cwd, &["rebase", reference])?,
        other => return Err(GitError::Repo(format!("unknown operation {other}"))),
    };
    if out.status.success() {
        return result(cwd, "done", format!("{operation} of {reference} completed"));
    }
    if current_operation(cwd)?.is_some() {
        let state = conflict_state(cwd)?;
        if state.unresolved == 0 && state.files.is_empty() {
            // Arrêt sans conflit (rerere a tout rejoué) : continuer tout de suite.
            return continue_operation(cwd);
        }
        return Ok(ConflictActionResult {
            outcome: "conflicts".into(),
            message: format!("Merge conflicts with {reference}"),
            state,
        });
    }
    Err(GitError::Command(
        String::from_utf8_lossy(&out.stderr).trim().to_string(),
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_diff3_blocks() {
        let m = "<".repeat(MARKER);
        let b = "|".repeat(MARKER);
        let s = "=".repeat(MARKER);
        let e = ">".repeat(MARKER);
        let text = format!("a\n{m} ours\nB1\n{b} base\nb\n{s}\nB2\n{e} theirs\nc\n");
        let segs = parse_diff3(&text, MARKER);
        assert_eq!(segs.len(), 3);
        assert_eq!(
            segs[1],
            ConflictSegment::Conflict {
                index: 0,
                ours: "B1\n".into(),
                base: "b\n".into(),
                theirs: "B2\n".into()
            }
        );
        let out = compose(&segs, &["both".into()], &BTreeMap::new()).unwrap();
        assert_eq!(out, "a\nB1\nB2\nc\n");
    }

    #[test]
    fn marker_detection() {
        assert_eq!(
            marker_line("a\n<<<<<<< HEAD\nx\n=======\ny\n>>>>>>> b\n"),
            Some(2)
        );
        assert_eq!(marker_line("a\n<<<<<<< only open\n"), None);
    }
}
