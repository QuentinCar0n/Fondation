//! Windows: what an interrupted update can leave next to `fondationd.exe`, repaired by
//! `fondationd up` and `fondationd service install`, and told by `fondationd service status`.
//!
//! A stop between the two renames of an update leaves `fondationd-launcher.exe` missing, with
//! its copy as `fondationd-launcher.old.exe` (or `.previous`). The logon task runs the
//! launcher, so it cannot start the daemon until the launcher is back.

use std::path::{Path, PathBuf};

use fondation_platform::{daemon::LAUNCHER_EXE, exe_swap};

fn exe_dir() -> Option<PathBuf> {
    std::env::current_exe()
        .ok()
        .and_then(|e| e.parent().map(Path::to_path_buf))
}

/// What [`restore_launcher_in`] did.
#[derive(Debug)]
enum Repair {
    /// Put back from this copy.
    Restored(PathBuf),
    /// Present, or nothing to put back.
    Nothing,
    /// An update holds the folder: it may be between its two renames, so nothing is touched.
    UpdateRunning,
    Failed(std::io::Error),
}

/// The repair, holding the folder's update lock (the one an update holds).
fn restore_launcher_in(dir: &Path) -> Repair {
    // The usual case: there, so no lock and nothing written.
    if dir.join(LAUNCHER_EXE).is_file() {
        return Repair::Nothing;
    }
    let _lock = match exe_swap::UpdateLock::try_acquire(dir) {
        Ok(Some(lock)) => lock,
        Ok(None) => return Repair::UpdateRunning,
        Err(e) => return Repair::Failed(e),
    };
    match exe_swap::restore_missing(dir, LAUNCHER_EXE) {
        Ok(Some(from)) => Repair::Restored(from),
        Ok(None) => Repair::Nothing,
        Err(e) => Repair::Failed(e),
    }
}

/// Puts back a missing `fondationd-launcher.exe` next to this program, with one line on
/// stderr.
pub fn restore_launcher() {
    let Some(dir) = exe_dir() else {
        return;
    };
    match restore_launcher_in(&dir) {
        Repair::Restored(from) => eprintln!(
            "fondationd: {LAUNCHER_EXE} was missing after an interrupted update; restored it from {}",
            fondation_update::shown(&from)
        ),
        Repair::Nothing => {}
        Repair::UpdateRunning => eprintln!(
            "fondationd: an update is running in {}; {LAUNCHER_EXE} is left to it",
            fondation_update::shown(&dir)
        ),
        Repair::Failed(e) => {
            eprintln!("fondationd: could not restore the missing {LAUNCHER_EXE}: {e}")
        }
    }
}

/// At the start of `fondationd up`: the launcher put back, then the old copies and temporary
/// files an update left removed (the ones still running, or of an update in progress, stay).
pub fn at_up_start() {
    restore_launcher();
    if let Some(dir) = exe_dir() {
        fondation_update::cleanup_previous(&dir);
    }
}

/// For `fondationd service status`: what to do when the launcher is missing.
pub fn launcher_missing_note() -> Option<String> {
    let dir = exe_dir()?;
    let launcher = dir.join(LAUNCHER_EXE);
    (!launcher.is_file()).then(|| {
        format!(
            "{LAUNCHER_EXE} is missing next to fondationd.exe in {}: the logon task cannot start the daemon. Run `fondationd service install` (or `fondationd up` once): it puts the launcher back from the copy an update left.",
            fondation_update::shown(&dir)
        )
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Round 2, item 6: while an update holds the folder, the repair touches nothing (the
    /// update may be between its two renames); once it is gone, the launcher comes back.
    #[test]
    fn the_repair_waits_for_an_update_in_progress() {
        let dir = tempfile::tempdir().unwrap();
        let d = dir.path();
        std::fs::write(d.join("fondationd-launcher.old.exe"), b"launcher").unwrap();
        let update = exe_swap::UpdateLock::try_acquire(d).unwrap().unwrap();
        assert!(matches!(restore_launcher_in(d), Repair::UpdateRunning));
        assert!(!d.join(LAUNCHER_EXE).exists());
        assert!(d.join("fondationd-launcher.old.exe").exists());
        drop(update);
        assert!(matches!(restore_launcher_in(d), Repair::Restored(_)));
        assert_eq!(std::fs::read(d.join(LAUNCHER_EXE)).unwrap(), b"launcher");
        assert!(matches!(restore_launcher_in(d), Repair::Nothing));
    }

    /// Round 3, item 3: with the launcher there, no lock is taken and nothing is written, even
    /// while an update holds the folder.
    #[test]
    fn a_launcher_in_place_needs_no_lock() {
        let dir = tempfile::tempdir().unwrap();
        let d = dir.path();
        std::fs::write(d.join(LAUNCHER_EXE), b"launcher").unwrap();
        let update = exe_swap::UpdateLock::try_acquire(d).unwrap().unwrap();
        assert!(matches!(restore_launcher_in(d), Repair::Nothing));
        drop(update);
        assert!(matches!(restore_launcher_in(d), Repair::Nothing));
        let files: Vec<_> = std::fs::read_dir(d)
            .unwrap()
            .map(|e| e.unwrap().file_name())
            .collect();
        assert_eq!(files, [std::ffi::OsString::from(LAUNCHER_EXE)]);
    }
}
