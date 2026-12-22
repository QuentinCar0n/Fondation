//! Windows: replacing `fondationd.exe` and `fondationd-launcher.exe` while they run.
//!
//! Windows refuses to overwrite or delete a running `.exe` but lets it be renamed in its
//! folder. [`install_programs`] installs several programs as one unit:
//! 1. each new program is written (and flushed) as `<stem>.update-tmp.exe` next to the one it
//!    replaces;
//! 2. the health check runs on the first (the daemon);
//! 3. each current program is copied (and flushed) to `<exe>.previous.tmp`, beside the
//!    `.previous` of the last update, which stays untouched;
//! 4. in order (the launcher last), each current program is renamed to a free
//!    `<stem>.old[.<n>].exe`, then the new one is renamed in its place;
//! 5. the health check runs again on the installed daemon;
//! 6. only then the `.previous.tmp` copies and their schema take the place of `.previous` and
//!    `.previous.schema`, as one unit.
//!
//! When a step after 2 fails, every program already replaced goes back and the older
//! `.previous` with its schema stays as it was; the error says which state the folder is in,
//! and when a program could not be put back, which file is missing and which copy to rename.
//! The old copies left by a success are removed at the next start
//! ([`fondation_platform::exe_swap::cleanup_previous`]). Every rename is tried again for about
//! 2 s on a sharing violation ([`rename_retry`]); the callers hold the folder's update lock
//! ([`crate::lock_updates`]).

use std::io::Write;
use std::path::{Path, PathBuf};

use fondation_platform::exe_swap::{
    free_old_path, previous_schema_tmp_name, previous_tmp_name, rename_retry, update_tmp_name,
};

use crate::install::{backup_path, previous_schema_path, shown};

/// The rename every step goes through (a test passes one that fails on purpose).
type Rename<'a> = &'a dyn Fn(&Path, &Path) -> std::io::Result<()>;

fn file_name(p: &Path) -> String {
    p.file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_default()
}

fn dir_of(p: &Path) -> &Path {
    p.parent().unwrap_or(Path::new("."))
}

/// `<stem>.update-tmp.exe`: an `.exe` name, so the health check can start it.
pub(crate) fn tmp_path(exe: &Path) -> PathBuf {
    exe.with_file_name(update_tmp_name(&file_name(exe)))
}

fn previous_tmp_path(exe: &Path) -> PathBuf {
    exe.with_file_name(previous_tmp_name(&file_name(exe)))
}

fn schema_tmp_path(exe: &Path) -> PathBuf {
    exe.with_file_name(previous_schema_tmp_name(&file_name(exe)))
}

/// `bytes` written to `path` and flushed to the disk before anything renames it.
fn write_synced(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let mut f = std::fs::File::create(path)?;
    f.write_all(bytes)?;
    f.sync_all()
}

/// A copy of `from` at `to`, flushed to the disk.
fn copy_synced(from: &Path, to: &Path) -> std::io::Result<()> {
    std::fs::copy(from, to)?;
    std::fs::OpenOptions::new().write(true).open(to)?.sync_all()
}

/// One program moved: `from` now sits at `exe`; what was at `exe` is at `old`.
struct Moved {
    exe: PathBuf,
    from: PathBuf,
    old: Option<PathBuf>,
}

/// Why [`swap_in`] failed.
enum SwapError {
    /// This program is as it was.
    Unchanged(String),
    /// The program is missing: neither the new one nor the current one is at its path.
    Broken(String),
}

/// Moves the current `exe` (running or not) aside to a free old name, then `from` in its place.
fn swap_in(exe: &Path, from: &Path, rename: Rename) -> Result<Moved, SwapError> {
    let name = file_name(exe);
    let not_in_place =
        |e: std::io::Error| format!("could not put {} in place of {name}: {e}", file_name(from));
    let old = if exe.exists() {
        let old = free_old_path(dir_of(exe), &name)
            .map_err(|e| SwapError::Unchanged(format!("{name}: {e}")))?;
        rename(exe, &old)
            .map_err(|e| SwapError::Unchanged(format!("could not move {name} aside: {e}")))?;
        Some(old)
    } else {
        None
    };
    if let Err(e) = rename(from, exe) {
        let Some(old) = &old else {
            return Err(SwapError::Unchanged(not_in_place(e)));
        };
        return Err(match rename(old, exe) {
            Ok(()) => SwapError::Unchanged(not_in_place(e)),
            Err(back) => SwapError::Broken(format!(
                "{name} is missing: {} could not take its place ({e}) and the current one could not be moved back ({back}); rename {} to {name} by hand",
                file_name(from),
                file_name(old)
            )),
        });
    }
    Ok(Moved {
        exe: exe.to_path_buf(),
        from: from.to_path_buf(),
        old,
    })
}

/// Puts back what [`swap_in`] moved, last first. `Ok` when every program is back as it was,
/// else what to fix by hand.
fn undo(moved: &[Moved], rename: Rename) -> Result<(), Vec<String>> {
    let mut by_hand = Vec::new();
    for m in moved.iter().rev() {
        let name = file_name(&m.exe);
        if let Err(e) = rename(&m.exe, &m.from) {
            by_hand.push(format!(
                "{name} could not be moved back to {} ({e}); the previous one is {}",
                file_name(&m.from),
                m.old.as_deref().map_or_else(|| "absent".into(), file_name)
            ));
            continue;
        }
        if let Some(old) = &m.old
            && let Err(e) = rename(old, &m.exe)
        {
            by_hand.push(format!(
                "{name} is missing: rename {} to {name} ({e})",
                file_name(old)
            ));
        }
    }
    if by_hand.is_empty() {
        Ok(())
    } else {
        Err(by_hand)
    }
}

/// Undoes `moved` after `failure`. `None`: everything is back as it was. `Some(text)`: what is
/// left to fix by hand in `dir`.
fn undo_after(
    failure: SwapError,
    moved: &[Moved],
    dir: &Path,
    rename: Rename,
) -> (String, Option<String>) {
    let (what, mut by_hand) = match failure {
        SwapError::Unchanged(m) => (m, Vec::new()),
        SwapError::Broken(m) => (String::new(), vec![m]),
    };
    if let Err(more) = undo(moved, rename) {
        by_hand.extend(more);
    }
    let left = (!by_hand.is_empty())
        .then(|| format!("fix {} by hand: {}.", shown(dir), by_hand.join("; ")));
    (what, left)
}

fn with_cause(head: &str, what: &str) -> String {
    if what.is_empty() {
        head.to_string()
    } else {
        format!("{head} ({what})")
    }
}

/// The state after a failed install: restored, or what to fix.
fn install_state(left: Option<String>) -> String {
    match left {
        None => "the previous version was restored.".into(),
        Some(fix) => format!(
            "the rollback is incomplete, {fix} The copies kept by the last update (`.previous`) are untouched."
        ),
    }
}

fn remove_all(paths: &[PathBuf]) {
    for p in paths {
        let _ = std::fs::remove_file(p);
    }
}

/// Installs `programs` (path, new bytes) as one unit; `health` checks the first one, and
/// `previous_schema` is the database schema the replaced first program writes (recorded with
/// its `.previous`; `None` leaves no schema). See the module documentation. `Ok(Some(_))`: the
/// update is installed, but the rollback point could not be moved (said in the text).
pub fn install_programs(
    programs: &[(&Path, &[u8])],
    previous_schema: Option<u32>,
    health: &dyn Fn(&Path) -> Result<(), String>,
) -> Result<Option<String>, String> {
    install_programs_with(programs, previous_schema, health, &rename_retry)
}

pub(crate) fn install_programs_with(
    programs: &[(&Path, &[u8])],
    previous_schema: Option<u32>,
    health: &dyn Fn(&Path) -> Result<(), String>,
    rename: Rename,
) -> Result<Option<String>, String> {
    let Some((first, _)) = programs.first() else {
        return Ok(None);
    };
    let dir = dir_of(first);
    let tmps: Vec<PathBuf> = programs.iter().map(|(exe, _)| tmp_path(exe)).collect();
    for ((_, bytes), tmp) in programs.iter().zip(&tmps) {
        if let Err(e) = write_synced(tmp, bytes) {
            remove_all(&tmps);
            return Err(format!("Could not write the update: {e}"));
        }
    }
    if let Err(e) = health(&tmps[0]) {
        remove_all(&tmps);
        return Err(format!(
            "The update failed its check and was not installed. {e}"
        ));
    }
    // A copy, never a hard link: a link would share the running image, which Windows then
    // refuses to remove at the next update. Beside `.previous`, which stays until the end.
    let mut staged: Vec<(PathBuf, PathBuf)> = Vec::new();
    for (exe, _) in programs.iter().filter(|(exe, _)| exe.exists()) {
        let tmp = previous_tmp_path(exe);
        staged.push((tmp.clone(), backup_path(exe)));
        if let Err(e) = copy_synced(exe, &tmp) {
            remove_all(&tmps);
            remove_all(&staged.iter().map(|(t, _)| t.clone()).collect::<Vec<_>>());
            return Err(format!(
                "Could not keep the current {} for rollback: {e}. Nothing was replaced.",
                file_name(exe)
            ));
        }
    }
    let staged_tmps: Vec<PathBuf> = staged.iter().map(|(t, _)| t.clone()).collect();
    let mut moved = Vec::new();
    for ((exe, _), tmp) in programs.iter().zip(&tmps) {
        match swap_in(exe, tmp, rename) {
            Ok(m) => moved.push(m),
            Err(failure) => {
                let (what, left) = undo_after(failure, &moved, dir, rename);
                remove_all(&tmps);
                remove_all(&staged_tmps);
                return Err(format!(
                    "{}; {}",
                    with_cause("Could not install the update", &what),
                    install_state(left)
                ));
            }
        }
    }
    if let Err(e) = health(first) {
        let (_, left) = undo_after(SwapError::Unchanged(String::new()), &moved, dir, rename);
        remove_all(&tmps);
        remove_all(&staged_tmps);
        return Err(format!(
            "The installed update failed its check; {} {e}",
            install_state(left)
        ));
    }
    Ok(commit_previous(first, &staged, previous_schema, rename))
}

/// The update passed its last check: the staged copies take the place of `.previous`, with
/// the schema of the first one. The old schema goes first, so a stop in the middle leaves a
/// `.previous` without schema (the rollback then leaves the database alone), never one with
/// the schema of another binary.
fn commit_previous(
    first: &Path,
    staged: &[(PathBuf, PathBuf)],
    schema: Option<u32>,
    rename: Rename,
) -> Option<String> {
    let schema_path = previous_schema_path(first);
    let schema_tmp = schema_tmp_path(first);
    let first_staged = staged.iter().any(|(_, prev)| *prev == backup_path(first));
    let mut failed = Vec::new();
    let schema_ready = match schema.filter(|_| first_staged) {
        Some(s) => match write_synced(&schema_tmp, format!("{s}\n").as_bytes()) {
            Ok(()) => true,
            Err(e) => {
                failed.push(format!("its database schema could not be written ({e})"));
                false
            }
        },
        None => false,
    };
    if first_staged
        && let Err(e) = std::fs::remove_file(&schema_path)
        && e.kind() != std::io::ErrorKind::NotFound
    {
        failed.push(format!("the old schema could not be removed ({e})"));
    }
    for (tmp, prev) in staged {
        if let Err(e) = rename(tmp, prev) {
            let _ = std::fs::remove_file(tmp);
            failed.push(format!("{} could not be kept ({e})", file_name(prev)));
        }
    }
    if schema_ready && let Err(e) = rename(&schema_tmp, &schema_path) {
        failed.push(format!("its database schema could not be kept ({e})"));
    }
    let _ = std::fs::remove_file(&schema_tmp);
    (!failed.is_empty()).then(|| {
        format!(
            "The update is installed, but the copy kept for `fondationd update --rollback` is incomplete: {}.",
            failed.join("; ")
        )
    })
}

/// Before a rollback touches anything: the first program has a `.previous`, and every program
/// and `.previous` involved can be moved (no other process holds it without delete sharing).
pub fn rollback_check(exes: &[&Path]) -> Result<(), String> {
    let Some(first) = exes.first() else {
        return Ok(());
    };
    if !backup_path(first).exists() {
        return Err("No previous version is kept next to this binary.".into());
    }
    for exe in exes.iter().filter(|e| backup_path(e).exists()) {
        for p in [exe.to_path_buf(), backup_path(exe)] {
            if p.exists()
                && let Err(e) = movable(&p)
            {
                return Err(format!(
                    "Cannot restore the previous version: {} cannot be moved ({e}). Nothing was changed.",
                    file_name(&p)
                ));
            }
        }
    }
    Ok(())
}

/// Whether `path` can be renamed now: opened for `DELETE` with full sharing, as a rename does.
fn movable(path: &Path) -> std::io::Result<()> {
    use std::os::windows::fs::OpenOptionsExt;
    const DELETE: u32 = 0x0001_0000;
    std::fs::OpenOptions::new()
        .access_mode(DELETE)
        .share_mode(0x1 | 0x2 | 0x4)
        .open(path)
        .map(drop)
}

/// Puts each `<exe>.previous` back in place of its program, the running ones moved aside. The
/// first program must have one; the others are restored when they have one, else a note says
/// they were left as they are.
pub fn rollback_programs(exes: &[&Path]) -> Result<Vec<String>, String> {
    rollback_programs_with(exes, &rename_retry)
}

pub(crate) fn rollback_programs_with(
    exes: &[&Path],
    rename: Rename,
) -> Result<Vec<String>, String> {
    let Some(first) = exes.first() else {
        return Ok(Vec::new());
    };
    if !backup_path(first).exists() {
        return Err("No previous version is kept next to this binary.".into());
    }
    let mut moved = Vec::new();
    let mut notes = Vec::new();
    for exe in exes {
        let backup = backup_path(exe);
        if !backup.exists() {
            notes.push(format!(
                "{} has no previous version kept; it was left as it is.",
                file_name(exe)
            ));
            continue;
        }
        match swap_in(exe, &backup, rename) {
            Ok(m) => moved.push(m),
            Err(failure) => {
                let (what, left) = undo_after(failure, &moved, dir_of(first), rename);
                return Err(format!(
                    "{}; {}",
                    with_cause("Could not restore the previous version", &what),
                    left.unwrap_or_else(|| "the programs were left as they were.".into())
                ));
            }
        }
    }
    Ok(notes)
}

/// Replaces one program without check or backup: the running one moved aside, the new one in
/// its place.
pub fn install_one(exe: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let tmp = tmp_path(exe);
    write_synced(&tmp, bytes)?;
    swap_in(exe, &tmp, &rename_retry).map(|_| ()).map_err(|e| {
        let _ = std::fs::remove_file(&tmp);
        std::io::Error::other(match e {
            SwapError::Unchanged(m) | SwapError::Broken(m) => m,
        })
    })
}

#[cfg(test)]
#[path = "install_windows_tests.rs"]
mod tests;
