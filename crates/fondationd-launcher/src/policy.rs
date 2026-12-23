//! When the launcher starts the daemon again (pure, unit-tested).

use std::ffi::OsString;
use std::path::PathBuf;
use std::time::Duration;

use fondation_platform::daemon::{
    EXIT_DATA_DIR_LOCKED, EXIT_DATA_DIR_NOT_PRIVATE, EXIT_RESTART_REQUESTED,
};

/// Wait before the first restart after a failure.
pub const FIRST_DELAY: Duration = Duration::from_secs(1);
/// The wait doubles up to this.
pub const MAX_DELAY: Duration = Duration::from_secs(60);
/// A run this long resets the wait to `FIRST_DELAY`.
pub const HEALTHY_RUN: Duration = Duration::from_secs(600);
/// A locked data directory is tried this many times again, `FIRST_DELAY` apart: a daemon that is
/// just ending, or a command that looked at the lock, holds it for a moment only.
pub const LOCKED_RETRIES: u32 = 2;

/// What to do once the daemon has exited.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Next {
    /// End the launcher with this code.
    Exit(i32),
    /// Another daemon holds the data directory: say so, end with `EXIT_DATA_DIR_LOCKED`.
    Locked,
    /// Start the daemon again after this wait (zero: at once).
    Restart(Duration),
}

/// The restart wait, doubled after each failure.
#[derive(Debug, Clone)]
pub struct Backoff {
    delay: Duration,
    /// Starts in a row that found the data directory locked.
    locked: u32,
}

impl Default for Backoff {
    fn default() -> Self {
        Self {
            delay: FIRST_DELAY,
            locked: 0,
        }
    }
}

impl Backoff {
    /// `exit`: the daemon's exit code, `None` when it could not be started or waited for.
    /// `ran_for`: how long it ran.
    pub fn next(&mut self, exit: Option<i32>, ran_for: Duration) -> Next {
        if ran_for >= HEALTHY_RUN {
            self.delay = FIRST_DELAY;
        }
        if exit == Some(EXIT_DATA_DIR_LOCKED) {
            self.locked += 1;
            return if self.locked > LOCKED_RETRIES {
                Next::Locked
            } else {
                Next::Restart(FIRST_DELAY)
            };
        }
        self.locked = 0;
        match exit {
            Some(0) => Next::Exit(0),
            Some(EXIT_DATA_DIR_NOT_PRIVATE) => Next::Exit(EXIT_DATA_DIR_NOT_PRIVATE),
            Some(EXIT_RESTART_REQUESTED) => Next::Restart(Duration::ZERO),
            _ => {
                let wait = self.delay;
                self.delay = (self.delay * 2).min(MAX_DELAY);
                Next::Restart(wait)
            }
        }
    }
}

/// The `--data-dir` among the daemon's arguments (`--data-dir X` or `--data-dir=X`).
pub fn data_dir_arg(args: &[OsString]) -> Option<PathBuf> {
    let mut it = args.iter();
    while let Some(a) = it.next() {
        let s = a.to_string_lossy();
        if s == "--data-dir" {
            return it.next().map(PathBuf::from);
        }
        if let Some(v) = s.strip_prefix("--data-dir=") {
            return Some(PathBuf::from(v));
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    const S: Duration = Duration::from_secs(1);

    #[test]
    fn clean_exit_and_an_unsafe_folder_end() {
        assert_eq!(Backoff::default().next(Some(0), S), Next::Exit(0));
        assert_eq!(Backoff::default().next(Some(77), S), Next::Exit(77));
    }

    #[test]
    fn a_locked_folder_is_tried_twice_again() {
        let mut b = Backoff::default();
        assert_eq!(b.next(Some(75), S), Next::Restart(FIRST_DELAY));
        assert_eq!(b.next(Some(75), S), Next::Restart(FIRST_DELAY));
        assert_eq!(b.next(Some(75), S), Next::Locked);
        // It is no failure of the daemon, and a start that found it free counts from zero.
        let mut b = Backoff::default();
        b.next(Some(75), S);
        assert_eq!(b.next(Some(1), S), Next::Restart(FIRST_DELAY));
        assert_eq!(b.next(Some(75), S), Next::Restart(FIRST_DELAY));
        assert_eq!(b.next(Some(75), S), Next::Restart(FIRST_DELAY));
        assert_eq!(b.next(Some(75), S), Next::Locked);
    }

    #[test]
    fn restart_requested_starts_again_at_once() {
        let mut b = Backoff::default();
        assert_eq!(b.next(Some(76), S), Next::Restart(Duration::ZERO));
        // It does not count as a failure.
        assert_eq!(b.next(Some(1), S), Next::Restart(FIRST_DELAY));
    }

    #[test]
    fn failures_double_the_wait_up_to_a_minute() {
        let mut b = Backoff::default();
        let waits: Vec<u64> = (0..9)
            .map(|_| match b.next(Some(1), S) {
                Next::Restart(d) => d.as_secs(),
                other => panic!("{other:?}"),
            })
            .collect();
        assert_eq!(waits, [1, 2, 4, 8, 16, 32, 60, 60, 60]);
        // A crash (no code, e.g. it could not start) counts the same.
        assert_eq!(b.next(None, S), Next::Restart(MAX_DELAY));
        // NTSTATUS crash codes are just "anything else".
        assert_eq!(
            b.next(Some(0xC000_0409_u32 as i32), S),
            Next::Restart(MAX_DELAY)
        );
    }

    #[test]
    fn a_healthy_run_resets_the_wait() {
        let mut b = Backoff::default();
        for _ in 0..5 {
            b.next(Some(1), S);
        }
        assert_eq!(
            b.next(Some(1), HEALTHY_RUN - S),
            Next::Restart(Duration::from_secs(32))
        );
        assert_eq!(b.next(Some(1), HEALTHY_RUN), Next::Restart(FIRST_DELAY));
        assert_eq!(b.next(Some(1), S), Next::Restart(2 * FIRST_DELAY));
    }

    #[test]
    fn data_dir_is_read_from_the_arguments() {
        let args = |v: &[&str]| v.iter().map(OsString::from).collect::<Vec<_>>();
        assert_eq!(
            data_dir_arg(&args(&[
                "up",
                "--data-dir",
                r"C:\Jean Dupont\d",
                "--port",
                "1"
            ])),
            Some(PathBuf::from(r"C:\Jean Dupont\d"))
        );
        assert_eq!(
            data_dir_arg(&args(&["--data-dir=D:\\x", "up"])),
            Some(PathBuf::from(r"D:\x"))
        );
        assert_eq!(data_dir_arg(&args(&["up", "--port", "7433"])), None);
        assert_eq!(data_dir_arg(&args(&["up", "--data-dir"])), None);
    }
}
