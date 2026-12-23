//! `fondationd-launcher`: what the Windows logon task (`Fondation\fondationd`) runs.
//!
//! It starts `fondationd.exe` from its own folder with all of its own arguments, without any
//! window (`CREATE_NO_WINDOW`: the daemon still gets a hidden console, so Ctrl+Break reaches its
//! providers), inside a kill-on-close Job Object (`fondation_platform::process`): when the
//! launcher ends (`schtasks /End`, logoff) the daemon and everything it started go with it. The
//! daemon's environment gains `FONDATION_SUPERVISED=1`; its stdin and stdout are NUL and its
//! stderr is appended to `fondationd.err.log` in the logs folder (`paths::logs_dir`, opened
//! again at each start and with full sharing, so the daemon's log rotation can rename it). The
//! data directory is made here when it is missing, private, and the daemon starts in it.
//!
//! When the daemon exits, [`policy::Backoff`] decides: 0 ends the launcher, 75 (data directory
//! locked) is tried twice more 1 s apart, then ends it with 75 after one line in the error log,
//! 77 (other accounts can write to the data directory) ends it with 77, 76 (restart requested) starts the
//! daemon again at once, anything else (a crash included) starts it again after 1 s, doubling
//! up to 60 s, back to 1 s after 10 minutes of healthy run.
//!
//! Other systems: a stub that says "Windows only" and exits 1.
#![cfg_attr(windows, windows_subsystem = "windows")]

#[cfg(any(windows, test))]
mod policy;
#[cfg(windows)]
mod supervise;

#[cfg(windows)]
fn main() {
    std::process::exit(supervise::run());
}

#[cfg(not(windows))]
fn main() {
    eprintln!("Windows only");
    std::process::exit(1);
}
