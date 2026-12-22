//! What `fondationd`, its Windows launcher (`fondationd-launcher`) and the logon task agree on:
//! exit codes, the supervision flag and file names.

/// `fondationd up` on a data directory another daemon holds: one line on stderr, then this code.
/// The launcher does not restart it.
pub const EXIT_DATA_DIR_LOCKED: i32 = 75;

/// `fondationd up` asks its launcher to start it again at once (a restart from a client).
pub const EXIT_RESTART_REQUESTED: i32 = 76;

/// Set to `1` by the launcher in the daemon's environment.
pub const SUPERVISED_ENV: &str = "FONDATION_SUPERVISED";

/// The data directory lock, held by the running `fondationd up`.
pub const LOCK_FILE: &str = "daemon.lock";

/// The daemon's stderr log, in the logs folder (`paths::logs_dir`).
pub const ERR_LOG: &str = "fondationd.err.log";

/// The launcher binary, next to `fondationd.exe`.
pub const LAUNCHER_EXE: &str = "fondationd-launcher.exe";

static SUPERVISED: std::sync::OnceLock<bool> = std::sync::OnceLock::new();

/// True when this process runs under the launcher: `FONDATION_SUPERVISED=1` when the flag was
/// first read (by [`take_supervised_env`] at the start of `main`).
pub fn supervised() -> bool {
    *SUPERVISED.get_or_init(|| std::env::var(SUPERVISED_ENV).is_ok_and(|v| v == "1"))
}

/// Reads the supervision flag once and removes it from the environment, so the terminals and
/// agents the daemon starts do not inherit it. Call at the very start of `main`, before any
/// thread exists. Returns [`supervised`].
pub fn take_supervised_env() -> bool {
    let supervised = supervised();
    if std::env::var_os(SUPERVISED_ENV).is_some() {
        // SAFETY: called before any other thread exists (see above).
        unsafe { std::env::remove_var(SUPERVISED_ENV) };
    }
    supervised
}

#[cfg(test)]
mod tests {
    use super::*;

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
}
