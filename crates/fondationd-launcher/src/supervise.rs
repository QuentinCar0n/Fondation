//! Windows: start `fondationd.exe`, wait for it, start it again by [`Backoff`].

use std::ffi::OsString;
use std::io::Write;
use std::os::windows::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::Instant;

use fondation_platform::daemon::{ERR_LOG, EXIT_DATA_DIR_LOCKED, SUPERVISED_ENV};

use crate::policy::{Backoff, Next, data_dir_arg};

/// `FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE`: the daemon's rotation may rename
/// the error log while the launcher holds it.
const SHARE_ALL: u32 = 0x1 | 0x2 | 0x4;

pub fn run() -> i32 {
    let args: Vec<OsString> = std::env::args_os().skip(1).collect();
    let Ok(exe) = std::env::current_exe().map(|p| p.with_file_name("fondationd.exe")) else {
        return 1;
    };
    // A --data-dir that does not exist yet is created private here, before its logs folder (the
    // daemon would create it so too, but the launcher comes first). An existing one is left as
    // it is.
    if let Some(dir) = data_dir_arg(&args).filter(|d| !d.exists())
        && let Err(e) = fondation_platform::secret_file::ensure_private_dir(&dir)
    {
        note(
            err_log_path(&args).as_deref(),
            &format!("cannot create data directory {}: {e}", dir.display()),
        );
    }
    let err_log = err_log_path(&args);
    let mut backoff = Backoff::default();
    loop {
        let t0 = Instant::now();
        let exit = run_once(&exe, &args, err_log.as_deref());
        match backoff.next(exit, t0.elapsed()) {
            Next::Exit(code) => return code,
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

/// `fondationd.err.log` in the logs folder of the data directory the daemon gets (its
/// `--data-dir`, else the default one).
fn err_log_path(args: &[OsString]) -> Option<PathBuf> {
    let data_dir =
        data_dir_arg(args).or_else(|| fondation_platform::paths::default_data_dir().ok())?;
    Some(fondation_platform::paths::logs_dir(&data_dir).join(ERR_LOG))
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

/// One line of the launcher in the error log (best effort).
fn note(err_log: Option<&Path>, msg: &str) {
    if let Some(mut f) = err_log.and_then(|p| open_err_log(p).ok()) {
        let _ = writeln!(f, "fondationd-launcher: {msg}");
    }
}

/// A `fondationd.exe` missing after a stop between the two renames of an update comes back
/// from the newest of its old copies and `fondationd.exe.previous`, with one line in the error
/// log.
fn restore_missing_daemon(exe: &Path, err_log: Option<&Path>) {
    let (Some(dir), Some(name)) = (exe.parent(), exe.file_name().and_then(|n| n.to_str())) else {
        return;
    };
    match fondation_platform::exe_swap::restore_missing(dir, name) {
        Ok(Some(from)) => note(
            err_log,
            &format!(
                "{name} was missing after an interrupted update; restored it from {}",
                from.display()
            ),
        ),
        Ok(None) => {}
        Err(e) => note(err_log, &format!("cannot restore the missing {name}: {e}")),
    }
}

/// Runs the daemon once. Its exit code, `None` when it could not be started or waited for.
fn run_once(exe: &Path, args: &[OsString], err_log: Option<&Path>) -> Option<i32> {
    restore_missing_daemon(exe, err_log);
    let mut cmd = Command::new(exe);
    cmd.args(args)
        .env(SUPERVISED_ENV, "1")
        .stdin(Stdio::null())
        .stdout(Stdio::null());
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
    let status = child.wait();
    // Whatever the daemon left in its job goes with it.
    drop(tree);
    status.ok().and_then(|s| s.code())
}
