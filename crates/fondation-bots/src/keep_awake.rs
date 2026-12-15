//! Keeps the Mac awake during a bot turn: `caffeinate -i` holds a
//! `PreventUserIdleSystemSleep` assertion for as long as it runs.

use std::process::{Child, Command, Stdio};

/// The running `caffeinate` process. Dropping it kills the process, which releases the
/// assertion.
pub struct KeepAwake(pub(crate) Child);

impl Drop for KeepAwake {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

/// Starts `/usr/bin/caffeinate -i`, tied to the daemon with `-w <pid>` so the assertion
/// also ends if the daemon dies. `None` outside macOS or when the spawn fails.
pub fn acquire() -> Option<KeepAwake> {
    if !cfg!(target_os = "macos") {
        return None;
    }
    let spawned = Command::new("/usr/bin/caffeinate")
        .arg("-i")
        .arg("-w")
        .arg(std::process::id().to_string())
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn();
    match spawned {
        Ok(child) => Some(KeepAwake(child)),
        Err(e) => {
            tracing::warn!(error = %e, "bot_keep_awake_failed");
            None
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(target_os = "macos")]
    #[test]
    fn caffeinate_runs_until_dropped() {
        let mut k = acquire().expect("caffeinate starts");
        assert!(matches!(k.0.try_wait(), Ok(None)));
        let pid = k.0.id();
        drop(k);
        let alive = Command::new("/bin/kill")
            .args(["-0", &pid.to_string()])
            .stderr(Stdio::null())
            .status()
            .map(|s| s.success())
            .unwrap_or(false);
        assert!(!alive);
    }
}
