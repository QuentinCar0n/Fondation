//! Atomic replacement of the running binary, with a health check and rollback.
//!
//! Sequence of [`install_with_rollback`]:
//! 1. write the new bytes to `<exe>.update-tmp` (mode 0755) in the same directory;
//! 2. run the health check on that file (the new binary must start and report its version);
//! 3. keep the current binary as `<exe>.previous` (hard link, or copy across file systems);
//! 4. rename the new file over `<exe>` (atomic on the same file system);
//! 5. run the health check again on `<exe>`; on failure, rename `<exe>.previous` back.
//!
//! `<exe>.previous` stays after a successful update, so `fondationd update --rollback` can
//! restore it later. The caller records next to it, in `<exe>.previous.schema`, the database
//! schema that binary writes ([`record_previous_schema`]): the rollback then knows which
//! pre-migration copy of the database to put back (REL2).

use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

fn sibling(exe: &Path, suffix: &str) -> PathBuf {
    let name = exe
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_else(|| "fondationd".into());
    exe.with_file_name(format!("{name}.{suffix}"))
}

/// Path of the binary kept for rollback.
pub fn backup_path(exe: &Path) -> PathBuf {
    sibling(exe, "previous")
}

fn write_executable(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    std::fs::write(path, bytes)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755))?;
    }
    Ok(())
}

/// Writes `bytes` next to `exe` and atomically renames it over `exe` (mode 0755). No health
/// check, no backup: used by callers that verify by other means.
pub fn install_binary(exe: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let tmp = exe.with_extension("update-tmp");
    write_executable(&tmp, bytes)?;
    std::fs::rename(&tmp, exe)
}

/// Runs `<binary> --version` (5 s limit) and checks that the output names `expected_version`.
pub fn version_health_check(binary: &Path, expected_version: &str) -> Result<(), String> {
    let mut child = Command::new(binary)
        .arg("--version")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|e| format!("The new binary does not start: {e}"))?;
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        match child.try_wait() {
            Ok(Some(_)) => break,
            Ok(None) if Instant::now() < deadline => std::thread::sleep(Duration::from_millis(25)),
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                return Err("The new binary did not answer --version in time.".into());
            }
        }
    }
    let out = child.wait_with_output().map_err(|e| e.to_string())?;
    let text = String::from_utf8_lossy(&out.stdout);
    if !out.status.success() || !text.contains(expected_version) {
        return Err(format!(
            "The new binary reported '{}' instead of {expected_version}.",
            text.trim()
        ));
    }
    Ok(())
}

/// Installs `bytes` over `exe` with a health check before and after, rolling back on failure.
pub fn install_with_rollback(
    exe: &Path,
    bytes: &[u8],
    health: &dyn Fn(&Path) -> Result<(), String>,
) -> Result<(), String> {
    let tmp = sibling(exe, "update-tmp");
    let backup = backup_path(exe);
    write_executable(&tmp, bytes).map_err(|e| format!("Could not write the update: {e}"))?;
    if let Err(e) = health(&tmp) {
        let _ = std::fs::remove_file(&tmp);
        return Err(format!(
            "The update failed its check and was not installed. {e}"
        ));
    }
    let _ = std::fs::remove_file(&backup);
    if std::fs::hard_link(exe, &backup).is_err() {
        std::fs::copy(exe, &backup).map_err(|e| {
            let _ = std::fs::remove_file(&tmp);
            format!("Could not keep the current binary for rollback: {e}")
        })?;
    }
    if let Err(e) = std::fs::rename(&tmp, exe) {
        let _ = std::fs::remove_file(&tmp);
        return Err(format!("Could not install the update: {e}"));
    }
    if let Err(e) = health(exe) {
        return match std::fs::rename(&backup, exe) {
            Ok(()) => Err(format!(
                "The installed update failed its check; the previous version was restored. {e}"
            )),
            Err(re) => Err(format!(
                "The installed update failed its check and the rollback failed ({re}). Restore {} by hand. {e}",
                backup.display()
            )),
        };
    }
    Ok(())
}

fn previous_schema_path(exe: &Path) -> PathBuf {
    sibling(exe, "previous.schema")
}

/// Records the database schema version `<exe>.previous` writes. Called by the binary that ran
/// the update (the one kept as `<exe>.previous`) with its own schema version.
pub fn record_previous_schema(exe: &Path, schema: u32) -> std::io::Result<()> {
    std::fs::write(previous_schema_path(exe), format!("{schema}\n"))
}

/// The database schema version `<exe>.previous` writes, when the update that kept it recorded
/// it. `None` for a binary kept by an older update.
pub fn previous_schema(exe: &Path) -> Option<u32> {
    std::fs::read_to_string(previous_schema_path(exe))
        .ok()?
        .trim()
        .parse()
        .ok()
}

/// Restores `<exe>.previous` over `<exe>`.
pub fn rollback(exe: &Path) -> Result<(), String> {
    let backup = backup_path(exe);
    if !backup.exists() {
        return Err("No previous version is kept next to this binary.".into());
    }
    std::fs::rename(&backup, exe)
        .map_err(|e| format!("Could not restore the previous version: {e}"))?;
    let _ = std::fs::remove_file(previous_schema_path(exe));
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ok(_: &Path) -> Result<(), String> {
        Ok(())
    }

    #[test]
    fn install_replaces_binary_atomically() {
        let dir = tempfile::tempdir().unwrap();
        let exe = dir.path().join("fondationd");
        std::fs::write(&exe, b"old").unwrap();
        install_with_rollback(&exe, b"new", &ok).unwrap();
        assert_eq!(std::fs::read(&exe).unwrap(), b"new");
        assert_eq!(std::fs::read(backup_path(&exe)).unwrap(), b"old");
        assert!(!sibling(&exe, "update-tmp").exists());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                std::fs::metadata(&exe).unwrap().permissions().mode() & 0o777,
                0o755
            );
        }
    }

    #[test]
    fn failed_precheck_leaves_current_binary() {
        let dir = tempfile::tempdir().unwrap();
        let exe = dir.path().join("fondationd");
        std::fs::write(&exe, b"old").unwrap();
        let err = install_with_rollback(&exe, b"broken", &|_| Err("boom".into())).unwrap_err();
        assert!(err.contains("not installed"));
        assert_eq!(std::fs::read(&exe).unwrap(), b"old");
        assert!(!sibling(&exe, "update-tmp").exists());
    }

    #[test]
    fn failed_postcheck_rolls_back() {
        let dir = tempfile::tempdir().unwrap();
        let exe = dir.path().join("fondationd");
        std::fs::write(&exe, b"old").unwrap();
        let exe_c = exe.clone();
        // Passes on the temporary file, fails once installed at the final path.
        let health = move |p: &Path| {
            if p == exe_c {
                Err("crash on start".to_string())
            } else {
                Ok(())
            }
        };
        let err = install_with_rollback(&exe, b"new", &health).unwrap_err();
        assert!(err.contains("previous version was restored"), "{err}");
        assert_eq!(std::fs::read(&exe).unwrap(), b"old");
    }

    #[test]
    fn manual_rollback_restores_previous() {
        let dir = tempfile::tempdir().unwrap();
        let exe = dir.path().join("fondationd");
        std::fs::write(&exe, b"v1").unwrap();
        assert!(rollback(&exe).is_err());
        install_with_rollback(&exe, b"v2", &ok).unwrap();
        rollback(&exe).unwrap();
        assert_eq!(std::fs::read(&exe).unwrap(), b"v1");
        assert!(!backup_path(&exe).exists());
    }

    #[test]
    fn the_previous_schema_is_recorded_and_cleared_by_the_rollback() {
        let dir = tempfile::tempdir().unwrap();
        let exe = dir.path().join("fondationd");
        std::fs::write(&exe, b"v1").unwrap();
        assert_eq!(previous_schema(&exe), None);
        install_with_rollback(&exe, b"v2", &ok).unwrap();
        record_previous_schema(&exe, 2).unwrap();
        assert_eq!(previous_schema(&exe), Some(2));
        rollback(&exe).unwrap();
        assert_eq!(previous_schema(&exe), None);
    }

    #[cfg(unix)]
    #[test]
    fn version_check_runs_the_binary() {
        let dir = tempfile::tempdir().unwrap();
        let good = dir.path().join("good");
        write_executable(&good, b"#!/bin/sh\necho 'fondationd 0.2.0 (abc1234)'\n").unwrap();
        assert!(version_health_check(&good, "0.2.0").is_ok());
        assert!(version_health_check(&good, "0.3.0").is_err());
        let bad = dir.path().join("bad");
        write_executable(&bad, b"#!/bin/sh\nexit 3\n").unwrap();
        assert!(version_health_check(&bad, "0.2.0").is_err());
    }
}
