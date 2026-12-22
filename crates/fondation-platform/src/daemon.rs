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

/// True when this process runs under the launcher (`FONDATION_SUPERVISED=1`).
pub fn supervised() -> bool {
    std::env::var(SUPERVISED_ENV).is_ok_and(|v| v == "1")
}
