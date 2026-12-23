//! What `fondationd`, its Windows launcher (`fondationd-launcher`) and the logon task agree on:
//! exit codes, the supervision flag and file names.

use std::ffi::{OsStr, OsString};

/// `fondationd up` on a data directory another daemon holds: one line on stderr, then this code.
/// The launcher does not restart it.
pub const EXIT_DATA_DIR_LOCKED: i32 = 75;

/// `fondationd up` asks its launcher to start it again at once (a restart from a client).
pub const EXIT_RESTART_REQUESTED: i32 = 76;

/// Windows: `fondationd up` refuses a data directory other accounts can write to. The launcher
/// does not restart it: only the user can change that.
pub const EXIT_DATA_DIR_NOT_PRIVATE: i32 = 77;

/// Set to `1` by the launcher in the daemon's environment.
pub const SUPERVISED_ENV: &str = "FONDATION_SUPERVISED";

/// Windows: the pid of the supervised `fondationd up`, set in its own environment so every
/// terminal and agent it starts inherits it (`service install` and `uninstall` refuse to run
/// under it even when the parent chain is broken, as under Git Bash).
pub const DAEMON_PID_ENV: &str = "FONDATION_DAEMON_PID";

/// The daemon binary, next to the launcher.
pub const DAEMON_EXE: &str = "fondationd.exe";

/// The data directory lock, held by the running `fondationd up`.
pub const LOCK_FILE: &str = "daemon.lock";

/// The daemon's stderr log, in the logs folder (`paths::logs_dir`).
pub const ERR_LOG: &str = "fondationd.err.log";

/// The launcher binary, next to `fondationd.exe`.
pub const LAUNCHER_EXE: &str = "fondationd-launcher.exe";

/// The value of option `name` in a command line, as `--name value` or `--name=value`.
pub fn option_value<S: AsRef<OsStr>>(args: &[S], name: &str) -> Option<OsString> {
    let mut it = args.iter().map(|a| a.as_ref());
    while let Some(a) = it.next() {
        if a == name {
            return it.next().map(OsStr::to_os_string);
        }
        let a = a.to_string_lossy();
        if let Some(v) = a.strip_prefix(name).and_then(|r| r.strip_prefix('=')) {
            return Some(v.into());
        }
    }
    None
}

/// Windows: whether a daemon holds the lock of `data_dir` (no lock file: nobody). The lock itself
/// is not taken, even for a moment, so a daemon starting now is not turned away: a byte another
/// handle has locked cannot be read (`ERROR_LOCK_VIOLATION`), be it past the end of the file.
#[cfg(windows)]
pub fn data_dir_locked(data_dir: &std::path::Path) -> bool {
    use std::io::Read;
    const ERROR_LOCK_VIOLATION: i32 = 33;
    let Ok(mut f) = std::fs::File::open(data_dir.join(LOCK_FILE)) else {
        return false;
    };
    let read = f.read(&mut [0u8; 1]);
    read.is_err_and(|e| e.raw_os_error() == Some(ERROR_LOCK_VIOLATION))
}

static SUPERVISED: std::sync::OnceLock<bool> = std::sync::OnceLock::new();

/// True when this process runs under the launcher: `FONDATION_SUPERVISED=1` when the flag was
/// first read (by [`take_supervised_env_for_up`] at the start of `main`).
pub fn supervised() -> bool {
    *SUPERVISED.get_or_init(|| std::env::var(SUPERVISED_ENV).is_ok_and(|v| v == "1"))
}

/// Reads the supervision flag once and removes it from the environment, so the terminals and
/// agents the daemon starts do not inherit it. Call at the very start of `main`, before any
/// thread exists. Returns [`supervised`].
pub(crate) fn take_supervised_env() -> bool {
    let supervised = supervised();
    if std::env::var_os(SUPERVISED_ENV).is_some() {
        // SAFETY: called before any other thread exists (see above).
        unsafe { std::env::remove_var(SUPERVISED_ENV) };
    }
    supervised
}

/// Windows, supervised `up` only: [`take_supervised_env`], then [`DAEMON_PID_ENV`] set to this
/// process's pid. Same rule: at the very start of `main`, before any thread exists. Elsewhere:
/// [`take_supervised_env`] alone.
pub fn take_supervised_env_for_up(is_up: bool) -> bool {
    let supervised = take_supervised_env();
    #[cfg(windows)]
    if supervised && is_up {
        // SAFETY: called before any other thread exists (see above).
        unsafe { std::env::set_var(DAEMON_PID_ENV, std::process::id().to_string()) };
    }
    #[cfg(not(windows))]
    let _ = is_up;
    supervised
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn options_are_read_in_both_forms() {
        let args = ["up", "--data-dir", r"C:\Zoé d", "--port=7500", "--share"];
        let value = |name: &str| option_value(&args, name);
        assert_eq!(value("--data-dir"), Some(r"C:\Zoé d".into()));
        assert_eq!(value("--port"), Some("7500".into()));
        assert_eq!(value("--po"), None);
        assert_eq!(value("--share"), None);
        assert_eq!(option_value(&["up"], "--port"), None);
        assert_eq!(option_value(&["up", "--port"], "--port"), None);
    }

    /// The probe sees an exclusive lock on an empty file, and takes none.
    #[cfg(windows)]
    #[test]
    fn a_held_data_directory_is_seen_without_taking_its_lock_windows() {
        let dir = tempfile::tempdir().unwrap();
        assert!(!data_dir_locked(dir.path()));
        let open = || {
            std::fs::OpenOptions::new()
                .read(true)
                .write(true)
                .create(true)
                .truncate(false)
                .open(dir.path().join(LOCK_FILE))
                .unwrap()
        };
        let daemon = open();
        assert!(!data_dir_locked(dir.path()));
        daemon.try_lock().unwrap();
        assert!(data_dir_locked(dir.path()));
        daemon.unlock().unwrap();
        assert!(!data_dir_locked(dir.path()));
        // The probe leaves nothing behind that would refuse the next daemon.
        open().try_lock().unwrap();
    }

    /// Run by `the_flag_is_read_once_and_leaves_the_environment` in a child process.
    #[test]
    #[ignore = "child process of the_flag_is_read_once_and_leaves_the_environment"]
    fn supervised_flag_child() {
        let taken = take_supervised_env();
        println!(
            "taken={taken} later={} env={:?}",
            supervised(),
            std::env::var_os(SUPERVISED_ENV)
        );
    }

    #[test]
    fn the_flag_is_read_once_and_leaves_the_environment() {
        let out = std::process::Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "daemon::tests::supervised_flag_child",
                "--ignored",
                "--nocapture",
                "--test-threads=1",
            ])
            .env(SUPERVISED_ENV, "1")
            .output()
            .unwrap();
        let text = String::from_utf8_lossy(&out.stdout);
        assert!(text.contains("taken=true later=true env=None"), "{text}");
    }

    /// Run by `a_supervised_up_marks_its_pid` in a child process.
    #[test]
    #[ignore = "child process of a_supervised_up_marks_its_pid"]
    fn daemon_pid_child() {
        let is_up = std::env::var_os("FONDATION_TEST_IS_UP").is_some();
        take_supervised_env_for_up(is_up);
        println!(
            "pid={} marker={:?} flag={:?}",
            std::process::id(),
            std::env::var_os(DAEMON_PID_ENV),
            std::env::var_os(SUPERVISED_ENV)
        );
    }

    #[test]
    fn a_supervised_up_marks_its_pid() {
        let run = |supervised: bool, up: bool| {
            let mut cmd = std::process::Command::new(std::env::current_exe().unwrap());
            cmd.args([
                "--exact",
                "daemon::tests::daemon_pid_child",
                "--ignored",
                "--nocapture",
                "--test-threads=1",
            ])
            .env_remove(DAEMON_PID_ENV)
            .env_remove("FONDATION_TEST_IS_UP")
            .env_remove(SUPERVISED_ENV);
            if supervised {
                cmd.env(SUPERVISED_ENV, "1");
            }
            if up {
                cmd.env("FONDATION_TEST_IS_UP", "1");
            }
            String::from_utf8_lossy(&cmd.output().unwrap().stdout).into_owned()
        };
        let text = run(true, true);
        let pid = text
            .split("pid=")
            .nth(1)
            .and_then(|r| r.split(' ').next())
            .unwrap()
            .to_string();
        if cfg!(windows) {
            assert!(
                text.contains(&format!("marker=Some(\"{pid}\") flag=None")),
                "{text}"
            );
        } else {
            assert!(text.contains("marker=None flag=None"), "{text}");
        }
        assert!(run(false, true).contains("marker=None"));
        assert!(run(true, false).contains("marker=None"));
    }
}
