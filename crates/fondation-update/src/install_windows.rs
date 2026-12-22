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

use crate::install::{RollbackPoint, backup_path, previous_schema_path, shown};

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
) -> Result<RollbackPoint, String> {
    install_inner(programs, previous_schema, None, health, &rename_retry)
}

/// [`install_programs`], with the version of the first program being kept (recorded with its
/// `.previous`, told when a later update keeps the older rollback point).
pub fn install_programs_keeping(
    programs: &[(&Path, &[u8])],
    previous_schema: u32,
    previous_version: &str,
    health: &dyn Fn(&Path) -> Result<(), String>,
) -> Result<RollbackPoint, String> {
    install_inner(
        programs,
        Some(previous_schema),
        Some(previous_version),
        health,
        &rename_retry,
    )
}

#[cfg(test)]
pub(crate) fn install_programs_with(
    programs: &[(&Path, &[u8])],
    previous_schema: Option<u32>,
    health: &dyn Fn(&Path) -> Result<(), String>,
    rename: Rename,
) -> Result<RollbackPoint, String> {
    install_inner(programs, previous_schema, None, health, rename)
}

fn install_inner(
    programs: &[(&Path, &[u8])],
    previous_schema: Option<u32>,
    previous_version: Option<&str>,
    health: &dyn Fn(&Path) -> Result<(), String>,
    rename: Rename,
) -> Result<RollbackPoint, String> {
    let Some((first, _)) = programs.first() else {
        return Ok(RollbackPoint::Complete);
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
    let exes: Vec<&Path> = programs.iter().map(|(exe, _)| *exe).collect();
    Ok(commit_previous(
        &exes,
        &staged,
        previous_schema,
        previous_version,
        rename,
    ))
}

/// The schema record of a daemon `.previous`: its schema, the SHA-256 of the exact file it
/// describes, and its version when known. `fondationd update --rollback` on Windows accepts a
/// `.previous` only with a record that names it ([`record_matches`]), so a `.previous` and a
/// schema of two versions are never restored together. Every Windows update of this code
/// writes one; no Windows release older than this format exists.
pub(crate) fn record_text(
    schema: u32,
    previous: &Path,
    version: Option<&str>,
) -> std::io::Result<String> {
    let mut text = format!("{schema}\nsha256 {}\n", file_sha256(previous)?);
    if let Some(v) = version {
        text.push_str(&format!("version {v}\n"));
    }
    Ok(text)
}

fn file_sha256(path: &Path) -> std::io::Result<String> {
    use sha2::{Digest, Sha256};
    use std::io::Read;
    let mut f = std::fs::File::open(path)?;
    let mut h = Sha256::new();
    let mut buf = vec![0u8; 1 << 16];
    loop {
        let n = f.read(&mut buf)?;
        if n == 0 {
            break;
        }
        h.update(&buf[..n]);
    }
    Ok(format!("{:x}", h.finalize()))
}

/// Why [`record_check`] did not find a record that names the `.previous`.
enum RecordProblem {
    /// No record, a record of another form, or one that names another file.
    Mismatch(String),
    /// The `.previous` or its record cannot be read just now (held by another process): it
    /// may well match.
    Unreadable(String),
}

/// Whether `exe`'s `.previous` has a readable schema record that names this very file.
pub(crate) fn record_matches(exe: &Path) -> Result<(), String> {
    record_check(exe).map_err(|p| match p {
        RecordProblem::Mismatch(why) | RecordProblem::Unreadable(why) => why,
    })
}

/// Another process holds `path` just now: a sharing (32) or lock (33) violation, or access
/// denied (5) on a file that is there. Any other error (bytes that are not text, a folder in its
/// place) is no such case.
fn held_now(e: &std::io::Error, path: &Path) -> bool {
    match e.raw_os_error() {
        Some(32 | 33) => true,
        Some(5) => path.is_file(),
        _ => false,
    }
}

fn record_check(exe: &Path) -> Result<(), RecordProblem> {
    use RecordProblem::{Mismatch, Unreadable};
    let record = previous_schema_path(exe);
    let text = match std::fs::read_to_string(&record) {
        Ok(text) => text,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            return Err(Mismatch("it has no database schema record".into()));
        }
        Err(e) if !held_now(&e, &record) => {
            return Err(Mismatch(format!(
                "its database schema record cannot be read ({e})"
            )));
        }
        Err(e) => {
            return Err(Unreadable(format!(
                "its database schema record cannot be read now ({e})"
            )));
        }
    };
    let mut lines = text.lines();
    if lines
        .next()
        .and_then(|l| l.trim().parse::<u32>().ok())
        .is_none()
    {
        return Err(Mismatch("its database schema record cannot be read".into()));
    }
    let Some(want) = text.lines().find_map(|l| l.strip_prefix("sha256 ")) else {
        return Err(Mismatch(
            "its database schema record does not name it".into(),
        ));
    };
    let previous = backup_path(exe);
    match file_sha256(&previous) {
        Ok(got) if got == want.trim() => Ok(()),
        Ok(_) => Err(Mismatch(
            "its database schema record belongs to another binary".into(),
        )),
        Err(e) if held_now(&e, &previous) => Err(Unreadable(format!("it cannot be read ({e})"))),
        Err(e) => Err(Mismatch(format!("it cannot be read ({e})"))),
    }
}

/// At the start, under the update lock: a schema record an update left waiting
/// (`<exe>.previous.schema.tmp`) takes the place of the record when it names the daemon's
/// `.previous` as it is now (the machine stopped between the move of `.previous` and the move
/// of its record). Any other waiting record is left to the cleanup, which removes it.
pub(crate) fn settle_waiting_record(dir: &Path) {
    let exe = dir.join(fondation_platform::daemon::DAEMON_EXE);
    let waiting = schema_tmp_path(&exe);
    let Ok(text) = std::fs::read_to_string(&waiting) else {
        return;
    };
    if text
        .lines()
        .next()
        .and_then(|l| l.trim().parse::<u32>().ok())
        .is_none()
    {
        return;
    }
    let Some(want) = text.lines().find_map(|l| l.strip_prefix("sha256 ")) else {
        return;
    };
    if file_sha256(&backup_path(&exe)).is_ok_and(|got| got == want.trim()) {
        // Replaces the record of the older `.previous`, which no longer exists.
        let _ = rename_retry(&waiting, &previous_schema_path(&exe));
    }
}

/// The version a daemon's schema record names, if any.
fn record_version(exe: &Path) -> Option<String> {
    std::fs::read_to_string(previous_schema_path(exe))
        .ok()?
        .lines()
        .find_map(|l| l.strip_prefix("version ").map(|v| v.trim().to_string()))
}

/// The update passed its last check: the staged copies take the place of `.previous`, then
/// the schema record of the first program, in this order: the other programs' copies (the
/// launcher), the first program's (the daemon), the record. `.previous` and its record never
/// describe two versions: the commit stops at its first failure. Before anything moved, the
/// older set stays whole; after, what no longer matches goes ([`drop_rollback_point`]).
fn commit_previous(
    exes: &[&Path],
    staged: &[(PathBuf, PathBuf)],
    schema: Option<u32>,
    version: Option<&str>,
    rename: Rename,
) -> RollbackPoint {
    let first = exes[0];
    let schema_path = previous_schema_path(first);
    let schema_tmp = schema_tmp_path(first);
    let tmps: Vec<PathBuf> = staged
        .iter()
        .map(|(t, _)| t.clone())
        .chain([schema_tmp.clone()])
        .collect();
    // An older `.previous` that cannot be read just now is not a mismatch: it stays.
    let older_whole = backup_path(first).exists()
        && !matches!(record_check(first), Err(RecordProblem::Mismatch(_)));
    let older_version = record_version(first);
    // Nothing moved yet: the older set stays as it was.
    let kept = |why: String| {
        remove_all(&tmps);
        if older_whole {
            RollbackPoint::Older {
                why,
                version: older_version.clone(),
                left: Vec::new(),
            }
        } else {
            drop_rollback_point(exes, &tmps, why, rename)
        }
    };
    let first_staged = staged.iter().find(|(_, p)| *p == backup_path(first));
    if let (Some(s), Some((staged_copy, _))) = (schema, first_staged) {
        let written = record_text(s, staged_copy, version)
            .and_then(|text| write_synced(&schema_tmp, text.as_bytes()));
        if let Err(e) = written {
            return kept(format!("its database schema could not be written: {e}"));
        }
    }
    let mut moved_any = false;
    for exe in exes.iter().skip(1).chain([&first]) {
        let prev = backup_path(exe);
        let step = match staged.iter().find(|(_, p)| *p == prev) {
            Some((tmp, _)) => rename(tmp, &prev).map(|()| true),
            // Not there before the update: an older copy would not match the new set.
            None if prev.exists() => std::fs::remove_file(&prev).map(|()| true),
            None => Ok(false),
        };
        match step {
            Ok(changed) => moved_any |= changed,
            Err(e) => {
                let why = format!("{} could not be kept: {e}", file_name(&prev));
                return if moved_any {
                    drop_rollback_point(exes, &tmps, why, rename)
                } else {
                    kept(why)
                };
            }
        }
    }
    let schema_step = match std::fs::remove_file(&schema_path) {
        Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err(e),
        _ if schema_tmp.exists() => rename(&schema_tmp, &schema_path),
        _ => Ok(()),
    };
    if let Err(e) = schema_step {
        let why = format!("its database schema could not be kept: {e}");
        return drop_rollback_point(exes, &tmps, why, rename);
    }
    if schema.is_none() || first_staged.is_none() {
        // No record names the new `.previous`: the rollback refuses it.
        return RollbackPoint::None {
            why: if schema.is_none() {
                "no database schema was given for it".into()
            } else {
                "there was no program to keep".into()
            },
            left: Vec::new(),
        };
    }
    RollbackPoint::Complete
}

/// The rollback point no longer matches. The daemon's `.previous` goes first (removed, or
/// renamed aside to `.previous.tmp`, which the next start removes); only once it is gone does
/// its schema record go. When it cannot be moved at all, the record stays: if it names that
/// file, that daemon is still a whole rollback point, else `update --rollback` refuses it
/// ([`record_matches`]). The other programs' `.previous` go too.
fn drop_rollback_point(
    exes: &[&Path],
    tmps: &[PathBuf],
    why: String,
    rename: Rename,
) -> RollbackPoint {
    remove_all(tmps);
    let first = exes[0];
    let daemon_prev = backup_path(first);
    let mut left = Vec::new();
    let gone = |p: &Path| match std::fs::remove_file(p) {
        Ok(()) => Ok(()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(e) => Err(e),
    };
    let daemon_gone = match gone(&daemon_prev) {
        Ok(()) => true,
        Err(e) => {
            let aside = previous_tmp_path(first);
            match rename(&daemon_prev, &aside) {
                Ok(()) => {
                    let _ = std::fs::remove_file(&aside);
                    true
                }
                Err(_) => {
                    left.push(format!("{} ({e})", shown(&daemon_prev)));
                    false
                }
            }
        }
    };
    for p in exes.iter().skip(1).map(|e| backup_path(e)) {
        if let Err(e) = gone(&p) {
            left.push(format!("{} ({e})", shown(&p)));
        }
    }
    if daemon_gone {
        let schema = previous_schema_path(first);
        if let Err(e) = gone(&schema) {
            left.push(format!("{} ({e})", shown(&schema)));
        }
        return RollbackPoint::None { why, left };
    }
    if record_matches(first).is_ok() {
        // The daemon's older copy and its own record are still whole.
        left.retain(|l| !l.starts_with(&shown(&daemon_prev)));
        return RollbackPoint::Older {
            why,
            version: record_version(first),
            left,
        };
    }
    RollbackPoint::None { why, left }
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
    if let Err(why) = record_matches(first) {
        return Err(format!(
            "The previous version kept as {} cannot be restored safely: {why}, so the database it reads is not known. Nothing was changed.",
            file_name(&backup_path(first))
        ));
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
