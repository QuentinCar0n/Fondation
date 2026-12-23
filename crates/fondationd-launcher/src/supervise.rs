//! Windows: start `fondationd.exe`, wait for it, start it again by [`Backoff`].

use std::ffi::OsString;
use std::io::Write;
use std::os::windows::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use fondation_platform::daemon::{
    DAEMON_EXE, ERR_LOG, EXIT_DATA_DIR_LOCKED, EXIT_DATA_DIR_NOT_PRIVATE, SUPERVISED_ENV,
};
use fondation_platform::exe_swap::{self, Repair};

use crate::policy::{Backoff, Next};

/// `FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE`: the daemon's rotation may rename
/// the error log while the launcher holds it.
const SHARE_ALL: u32 = 0x1 | 0x2 | 0x4;

/// The size past which the launcher starts the default error log again.
const DEFAULT_LOG_MAX: u64 = 1024 * 1024;

/// How often a repair looks again while an update holds the programs folder.
const UPDATE_POLL: Duration = Duration::from_millis(250);

pub fn run() -> i32 {
    let args: Vec<OsString> = std::env::args_os().skip(1).collect();
    let Ok(exe) = std::env::current_exe().map(|p| p.with_file_name(DAEMON_EXE)) else {
        return 1;
    };
    let data_dir = data_dir_of(&args);
    let err_log = data_dir
        .as_deref()
        .map(|d| fondation_platform::paths::logs_dir(d).join(ERR_LOG));
    let mut backoff = Backoff::default();
    loop {
        ensure_data_dir(data_dir.as_deref(), err_log.as_deref());
        restore_missing_daemon(&exe, err_log.as_deref());
        let t0 = Instant::now();
        let exit = run_once(&exe, &args, data_dir.as_deref(), err_log.as_deref());
        match backoff.next(exit, t0.elapsed()) {
            Next::Exit(code) => {
                // The daemon said why just above in the same log.
                if code == EXIT_DATA_DIR_NOT_PRIVATE {
                    note(
                        err_log.as_deref(),
                        "fondationd exited 77: other accounts can write to the data directory; not starting it again",
                    );
                }
                return code;
            }
            Next::Locked => {
                note(
                    err_log.as_deref(),
                    "fondationd exited 75: another fondationd holds the data directory; not starting it again",
                );
                return EXIT_DATA_DIR_LOCKED;
            }
            Next::Restart(wait) => {
                if !wait.is_zero() {
                    let code = exit.map_or_else(|| "no exit code".into(), |c| format!("{c:#x}"));
                    note(
                        err_log.as_deref(),
                        &format!(
                            "fondationd exited ({code}); starting it again in {} s",
                            wait.as_secs()
                        ),
                    );
                }
                std::thread::sleep(wait);
            }
        }
    }
}

/// The data directory the daemon gets: its `--data-dir`, else the default one.
fn data_dir_of(args: &[OsString]) -> Option<PathBuf> {
    fondation_platform::daemon::option_value(args, "--data-dir")
        .map(PathBuf::from)
        .or_else(|| fondation_platform::paths::default_data_dir().ok())
}

/// A data directory that does not exist (yet, or any more) is created private here, before its
/// logs folder and the daemon that starts in it. An existing one is left as it is.
fn ensure_data_dir(data_dir: Option<&Path>, err_log: Option<&Path>) {
    if let Some(dir) = data_dir.filter(|d| !d.exists())
        && let Err(e) = fondation_platform::secret_file::ensure_private_dir(dir)
    {
        note(
            err_log,
            &format!("cannot create data directory {}: {e}", dir.display()),
        );
    }
}

/// Opens the error log for appending (its folder made private), shared with everyone.
fn open_err_log(path: &Path) -> std::io::Result<std::fs::File> {
    if let Some(dir) = path.parent() {
        fondation_platform::secret_file::ensure_private_dir(dir)?;
    }
    std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .share_mode(SHARE_ALL)
        .open(path)
}

/// One line of the launcher in the error log (best effort), or in the one of the default folder
/// when the folder of the data is not there (a drive that is not connected).
fn note(err_log: Option<&Path>, msg: &str) {
    if let Some(mut f) = err_log
        .and_then(|p| open_err_log(p).ok())
        .or_else(open_default_log)
    {
        let _ = writeln!(f, "fondationd-launcher: {msg}");
    }
}

/// `%LOCALAPPDATA%\Fondation\logs\fondationd.err.log`, moved to `.1` past [`DEFAULT_LOG_MAX`]:
/// no daemon rotates it while none can start.
fn open_default_log() -> Option<std::fs::File> {
    let default = fondation_platform::paths::default_data_dir().ok()?;
    let log = fondation_platform::paths::logs_dir(&default).join(ERR_LOG);
    if std::fs::metadata(&log).is_ok_and(|m| m.len() > DEFAULT_LOG_MAX) {
        let _ = std::fs::rename(&log, log.with_extension("log.1"));
    }
    open_err_log(&log).ok()
}

/// A `fondationd.exe` missing after a stop between the two renames of an update comes back
/// from the newest of its old copies and `fondationd.exe.previous`, with one line in the error
/// log. While an update holds the folder it is between those renames: this waits for it, since
/// the program is about to be there, or its own undo needs the old copy.
fn restore_missing_daemon(exe: &Path, err_log: Option<&Path>) {
    let Some(dir) = exe.parent() else {
        return;
    };
    let mut waiting = false;
    loop {
        match exe_swap::repair_missing(dir, DAEMON_EXE) {
            Repair::Nothing => return,
            Repair::Restored(from) => {
                return note(err_log, &exe_swap::restored_text(DAEMON_EXE, &from));
            }
            Repair::Failed(e) => {
                return note(
                    err_log,
                    &format!("cannot restore the missing {DAEMON_EXE}: {e}"),
                );
            }
            Repair::UpdateRunning => {
                if !waiting {
                    note(
                        err_log,
                        &format!("{DAEMON_EXE} is missing while an update runs; waiting for it"),
                    );
                }
                waiting = true;
                std::thread::sleep(UPDATE_POLL);
            }
        }
    }
}

/// Runs the daemon once. Its exit code, `None` when it could not be started or waited for.
fn run_once(
    exe: &Path,
    args: &[OsString],
    data_dir: Option<&Path>,
    err_log: Option<&Path>,
) -> Option<i32> {
    let mut cmd = Command::new(exe);
    cmd.args(args)
        .env(SUPERVISED_ENV, "1")
        .stdin(Stdio::null())
        .stdout(Stdio::null());
    // Not from the programs folder, which an update or the user must be able to rename. A
    // relative --data-dir (never one `service install` wrote) is the daemon's to resolve.
    if let Some(dir) = data_dir.filter(|d| d.is_absolute() && d.is_dir()) {
        cmd.current_dir(dir);
    }
    // Opened again at each start: after a rotation the new start writes the fresh file.
    match err_log.and_then(|p| open_err_log(p).ok()) {
        Some(f) => cmd.stderr(f),
        None => cmd.stderr(Stdio::null()),
    };
    // No console here (Windows subsystem): the child gets CREATE_NO_WINDOW, a hidden console.
    let (mut child, tree) = match fondation_platform::process::spawn_tree_std(&mut cmd) {
        Ok(started) => started,
        Err(e) => {
            note(err_log, &format!("cannot start {}: {e}", exe.display()));
            return None;
        }
    };
    // An editor opened from the app stays when the daemon ends (`process::spawn_apart`).
    if let Err(e) = tree.allow_apart() {
        note(
            err_log,
            &format!("an editor opened from the app will close with the daemon: {e}"),
        );
    }
    let status = child.wait();
    // Whatever the daemon left in its job goes with it.
    drop(tree);
    status.ok().and_then(|s| s.code())
}
