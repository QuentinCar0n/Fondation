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

/// Puts back a missing `fondationd-launcher.exe` next to this program, with one line on
/// stderr.
pub fn restore_launcher() {
    let Some(dir) = exe_dir() else {
        return;
    };
    match exe_swap::restore_missing(&dir, LAUNCHER_EXE) {
        Ok(Some(from)) => eprintln!(
            "fondationd: {LAUNCHER_EXE} was missing after an interrupted update; restored it from {}",
            fondation_update::shown(&from)
        ),
        Ok(None) => {}
        Err(e) => eprintln!("fondationd: could not restore the missing {LAUNCHER_EXE}: {e}"),
    }
}

/// At the start of `fondationd up`: the launcher put back, then the old copies and temporary
/// files an update left removed (the ones still running, or of an update in progress, stay).
pub fn at_up_start() {
    restore_launcher();
    if let Some(dir) = exe_dir() {
        exe_swap::cleanup_previous(&dir);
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
