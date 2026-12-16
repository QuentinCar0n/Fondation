//! Finds and relaunches `FondationComputerHelper.app` when the helper stops answering
//! (`SupervisorConfig::relaunch_helper`). The helper is a login item; this only brings it back
//! after a crash or a quit, at most once every 10 s.

use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use parking_lot::Mutex;

/// Bundle name of the helper app.
pub const HELPER_APP_NAME: &str = "FondationComputerHelper.app";

/// Minimum time between two relaunches.
pub const RELAUNCH_MIN_INTERVAL: Duration = Duration::from_secs(10);

/// Where the helper app may be, in order: next to `fondationd` (`Contents/Helpers` of
/// Fondation.app), in the `Helpers` folder beside the daemon's folder, then
/// `~/.fondation/computer-helper/` (daemon installed without the Mac app).
pub fn helper_app_candidates(exe: &Path, home: &Path) -> Vec<PathBuf> {
    let dir = exe.parent().unwrap_or(Path::new("."));
    let helpers = match dir.parent() {
        Some(up) => up.join("Helpers"),
        None => dir.join("..").join("Helpers"),
    };
    vec![
        dir.join(HELPER_APP_NAME),
        helpers.join(HELPER_APP_NAME),
        home.join(".fondation")
            .join("computer-helper")
            .join(HELPER_APP_NAME),
    ]
}

/// The first candidate that exists, for the running daemon.
pub fn helper_app_path() -> Option<PathBuf> {
    let exe = std::env::current_exe().ok()?;
    // A Homebrew symlink points into the Cellar: look beside the real binary.
    let exe = std::fs::canonicalize(&exe).unwrap_or(exe);
    let home = dirs::home_dir()?;
    helper_app_candidates(&exe, &home)
        .into_iter()
        .find(|p| p.is_dir())
}

/// Opens the helper app in the background (`/usr/bin/open -g -j`), without waiting for it.
pub fn relaunch(path: &Path) -> std::io::Result<()> {
    let mut child = Command::new("/usr/bin/open")
        .args(["-g", "-j"])
        .arg(path)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()?;
    // Reaped off the caller's thread: `open` returns once Launch Services has the request.
    std::thread::spawn(move || {
        let _ = child.wait();
    });
    Ok(())
}

/// Lets one launch through per `interval`; the clock is passed in.
pub struct RelaunchGate {
    interval: Duration,
    last: Mutex<Option<Instant>>,
}

impl RelaunchGate {
    pub const fn new(interval: Duration) -> Self {
        Self {
            interval,
            last: Mutex::new(None),
        }
    }

    /// True (and records `now`) when nothing went through in the last `interval`.
    pub fn claim(&self, now: Instant) -> bool {
        let mut last = self.last.lock();
        if let Some(prev) = *last
            && now.saturating_duration_since(prev) < self.interval
        {
            return false;
        }
        *last = Some(now);
        true
    }

    /// Runs `launch` when `claim(now)` lets it through. Returns whether it ran.
    pub fn run(&self, now: Instant, launch: impl FnOnce()) -> bool {
        let go = self.claim(now);
        if go {
            launch();
        }
        go
    }
}

/// `FONDATION_COMPUTER_HELPER` set to a value (a stdio helper path, or `none`): the daemon does
/// not use the helper app, so it never relaunches it. Empty means the socket helper.
pub fn relaunch_disabled(env: Option<&str>) -> bool {
    env.is_some_and(|v| !v.trim().is_empty())
}

static GATE: RelaunchGate = RelaunchGate::new(RELAUNCH_MIN_INTERVAL);

/// `SupervisorConfig::relaunch_helper` of the daemon: relaunches the helper app at most once
/// every 10 s. No effect off macOS or when `FONDATION_COMPUTER_HELPER` is set.
pub fn relaunch_default() {
    if !cfg!(target_os = "macos") {
        return;
    }
    let env = std::env::var("FONDATION_COMPUTER_HELPER").ok();
    if relaunch_disabled(env.as_deref()) {
        return;
    }
    GATE.run(Instant::now(), || match helper_app_path() {
        Some(path) => match relaunch(&path) {
            Ok(()) => tracing::info!("bot_helper_relaunched"),
            Err(e) => tracing::warn!(error = %e, "bot_helper_relaunch_failed"),
        },
        None => tracing::warn!("bot_helper_app_not_found"),
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::time::{Duration, Instant};

    #[test]
    fn helper_app_path_prefers_sibling_of_daemon() {
        let exe = Path::new("/A/Fondation.app/Contents/Helpers/fondationd");
        let home = Path::new("/Users/u");
        assert_eq!(
            helper_app_candidates(exe, home),
            vec![
                PathBuf::from("/A/Fondation.app/Contents/Helpers/FondationComputerHelper.app"),
                PathBuf::from("/A/Fondation.app/Contents/Helpers/FondationComputerHelper.app"),
                PathBuf::from("/Users/u/.fondation/computer-helper/FondationComputerHelper.app"),
            ]
        );
        let exe = Path::new("/A/Fondation.app/Contents/MacOS/fondationd");
        assert_eq!(
            helper_app_candidates(exe, home)[..2],
            [
                PathBuf::from("/A/Fondation.app/Contents/MacOS/FondationComputerHelper.app"),
                PathBuf::from("/A/Fondation.app/Contents/Helpers/FondationComputerHelper.app"),
            ]
        );
    }

    #[test]
    fn relaunch_is_rate_limited() {
        let gate = RelaunchGate::new(RELAUNCH_MIN_INTERVAL);
        let launches = AtomicUsize::new(0);
        let launch = || {
            launches.fetch_add(1, Ordering::SeqCst);
        };
        let t0 = Instant::now();
        gate.run(t0, launch);
        gate.run(t0 + Duration::from_secs(5), launch);
        assert_eq!(launches.load(Ordering::SeqCst), 1);
        gate.run(t0 + Duration::from_secs(11), launch);
        assert_eq!(launches.load(Ordering::SeqCst), 2);
    }

    #[test]
    fn relaunch_is_off_in_process_helper_mode() {
        assert!(!relaunch_disabled(None));
        assert!(!relaunch_disabled(Some("")));
        assert!(!relaunch_disabled(Some("  ")));
        assert!(relaunch_disabled(Some("none")));
        assert!(relaunch_disabled(Some("/path/to/helper")));
    }
}
