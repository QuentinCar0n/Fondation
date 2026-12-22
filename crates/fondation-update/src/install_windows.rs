//! Windows: replacing `fondationd.exe` and `fondationd-launcher.exe` while they run.
//!
//! Windows refuses to overwrite or delete a running `.exe` but lets it be renamed in its
//! folder. [`install_programs`] installs several programs as one unit:
//! 1. each new program is written as `<stem>.update-tmp.exe` next to the one it replaces;
//! 2. the health check runs on the first (the daemon);
//! 3. each current program is copied to `<exe>.previous` (for `fondationd update --rollback`);
//! 4. in order (the launcher last), each current program is renamed to a free
//!    `<stem>.old[.<n>].exe`, then the new one is renamed in its place;
//! 5. the health check runs again on the installed daemon.
//!
//! When any step after 2 fails, every program already replaced goes back, and the error says
//! which state the folder is in. The old copies left by a success are removed at the next
//! start ([`fondation_platform::exe_swap::cleanup_previous`]).

use std::path::{Path, PathBuf};

use fondation_platform::exe_swap::free_old_path;

use crate::install::{backup_path, write_executable};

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
    let name = file_name(exe);
    let stem = name.strip_suffix(".exe").unwrap_or(&name);
    exe.with_file_name(format!("{stem}.update-tmp.exe"))
}

/// One program moved: `from` now sits at `exe`; what was at `exe` is at `old`.
struct Moved {
    exe: PathBuf,
    from: PathBuf,
    old: Option<PathBuf>,
}

/// Moves the current `exe` (running or not) aside to a free old name, then `from` in its place.
/// On failure nothing of this program changed, or the error says what to put back by hand.
fn swap_in(exe: &Path, from: &Path) -> Result<Moved, String> {
    let name = file_name(exe);
    let old = if exe.exists() {
        let old = free_old_path(dir_of(exe), &name).map_err(|e| format!("{name}: {e}"))?;
        std::fs::rename(exe, &old).map_err(|e| format!("could not move {name} aside: {e}"))?;
        Some(old)
    } else {
        None
    };
    if let Err(e) = std::fs::rename(from, exe) {
        if let Some(old) = &old
            && let Err(back) = std::fs::rename(old, exe)
        {
            return Err(format!(
                "could not put the new {name} in place ({e}) nor the current one back ({back}): rename {} to {name} by hand",
                file_name(old)
            ));
        }
        return Err(format!("could not put the new {name} in place: {e}"));
    }
    Ok(Moved {
        exe: exe.to_path_buf(),
        from: from.to_path_buf(),
        old,
    })
}

/// Puts back what [`swap_in`] moved, last first. `Ok` when every program is back as it was.
fn undo(moved: &[Moved]) -> Result<(), String> {
    let mut by_hand = Vec::new();
    for m in moved.iter().rev() {
        let name = file_name(&m.exe);
        if let Err(e) = std::fs::rename(&m.exe, &m.from) {
            by_hand.push(format!("{name} could not be moved back ({e})"));
            continue;
        }
        if let Some(old) = &m.old
            && let Err(e) = std::fs::rename(old, &m.exe)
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
        Err(by_hand.join("; "))
    }
}

/// The state of the folder after a failed step, as the end of an error message.
fn restored_state(moved: &[Moved], dir: &Path) -> (bool, String) {
    match undo(moved) {
        Ok(()) => (true, "the previous version was restored.".into()),
        Err(e) => (
            false,
            format!("the rollback failed, fix {} by hand: {e}.", dir.display()),
        ),
    }
}

/// Installs `programs` (path, new bytes) as one unit; `health` checks the first one. See the
/// module documentation.
pub fn install_programs(
    programs: &[(&Path, &[u8])],
    health: &dyn Fn(&Path) -> Result<(), String>,
) -> Result<(), String> {
    let Some((first, _)) = programs.first() else {
        return Ok(());
    };
    let dir = dir_of(first);
    let tmps: Vec<PathBuf> = programs.iter().map(|(exe, _)| tmp_path(exe)).collect();
    let remove = |paths: &[PathBuf]| {
        for p in paths {
            let _ = std::fs::remove_file(p);
        }
    };
    for ((_, bytes), tmp) in programs.iter().zip(&tmps) {
        if let Err(e) = write_executable(tmp, bytes) {
            remove(&tmps);
            return Err(format!("Could not write the update: {e}"));
        }
    }
    if let Err(e) = health(&tmps[0]) {
        remove(&tmps);
        return Err(format!(
            "The update failed its check and was not installed. {e}"
        ));
    }
    // A copy, never a hard link: a link would share the running image, which Windows then
    // refuses to remove at the next update.
    let mut backups = Vec::new();
    for (exe, _) in programs.iter().filter(|(exe, _)| exe.exists()) {
        let backup = backup_path(exe);
        let _ = std::fs::remove_file(&backup);
        if let Err(e) = std::fs::copy(exe, &backup) {
            remove(&tmps);
            remove(&backups);
            return Err(format!(
                "Could not keep the current {} for rollback: {e}. Nothing was replaced.",
                file_name(exe)
            ));
        }
        backups.push(backup);
    }
    let mut moved = Vec::new();
    for ((exe, _), tmp) in programs.iter().zip(&tmps) {
        match swap_in(exe, tmp) {
            Ok(m) => moved.push(m),
            Err(e) => {
                let (clean, state) = restored_state(&moved, dir);
                remove(&tmps);
                if clean {
                    remove(&backups);
                }
                return Err(format!("Could not install the update ({e}); {state}"));
            }
        }
    }
    if let Err(e) = health(first) {
        let (clean, state) = restored_state(&moved, dir);
        remove(&tmps);
        if clean {
            remove(&backups);
        }
        return Err(format!(
            "The installed update failed its check; {state} {e}"
        ));
    }
    Ok(())
}

/// Puts each `<exe>.previous` back in place of its program, the running ones moved aside. The
/// first program must have one; the others are restored when they have one.
pub fn rollback_programs(exes: &[&Path]) -> Result<(), String> {
    let Some(first) = exes.first() else {
        return Ok(());
    };
    if !backup_path(first).exists() {
        return Err("No previous version is kept next to this binary.".into());
    }
    let mut moved = Vec::new();
    for exe in exes {
        let backup = backup_path(exe);
        if !backup.exists() {
            continue;
        }
        match swap_in(exe, &backup) {
            Ok(m) => moved.push(m),
            Err(e) => {
                let state = match undo(&moved) {
                    Ok(()) => "nothing was changed.".to_string(),
                    Err(u) => format!(
                        "putting back the current version failed too, fix {} by hand: {u}.",
                        dir_of(first).display()
                    ),
                };
                return Err(format!(
                    "Could not restore the previous version ({e}); {state}"
                ));
            }
        }
    }
    Ok(())
}

/// Replaces one program without check or backup: the running one moved aside, the new one in
/// its place.
pub fn install_one(exe: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let tmp = tmp_path(exe);
    write_executable(&tmp, bytes)?;
    swap_in(exe, &tmp).map(|_| ()).map_err(|e| {
        let _ = std::fs::remove_file(&tmp);
        std::io::Error::other(e)
    })
}
