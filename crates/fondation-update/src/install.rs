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
//!
//! Windows refuses to overwrite a running `.exe`: there the same functions move it aside and
//! install `fondationd.exe` with `fondationd-launcher.exe` as one unit (`install_windows.rs`).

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

#[cfg(not(windows))]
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
#[cfg(not(windows))]
pub fn install_binary(exe: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let tmp = exe.with_extension("update-tmp");
    write_executable(&tmp, bytes)?;
    std::fs::rename(&tmp, exe)
}

/// Windows: the running program is moved aside to `<stem>.old.exe`, then the new one takes its
/// place. No health check, no backup.
#[cfg(windows)]
pub fn install_binary(exe: &Path, bytes: &[u8]) -> std::io::Result<()> {
    crate::install_windows::install_one(exe, bytes)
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

/// Windows: [`install_programs`] with this one program (moved aside, not overwritten).
#[cfg(windows)]
pub fn install_with_rollback(
    exe: &Path,
    bytes: &[u8],
    health: &dyn Fn(&Path) -> Result<(), String>,
) -> Result<(), String> {
    install_programs(&[(exe, bytes)], None, health).map(drop)
}

/// Installs `bytes` over `exe` with a health check before and after, rolling back on failure.
#[cfg(not(windows))]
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

#[cfg(windows)]
pub use crate::install_windows::install_programs;
pub use fondation_platform::exe_swap::UPDATE_LOCK_FILE;
/// [`fondation_platform::exe_swap::cleanup_previous`] at the start of the daemon; on Windows a
/// schema record an interrupted update left waiting is first put in place when it names that
/// very `.previous` ([`crate::install_windows::settle_waiting_record`]).
pub fn cleanup_previous(exe_dir: &Path) -> Vec<PathBuf> {
    #[cfg(windows)]
    {
        fondation_platform::exe_swap::cleanup_previous_settling(
            exe_dir,
            &crate::install_windows::settle_waiting_record,
        )
    }
    #[cfg(not(windows))]
    {
        fondation_platform::exe_swap::cleanup_previous(exe_dir)
    }
}

/// Installs a verified release artifact over `exe`, with a health check of the new daemon
/// before and after and a rollback on failure. Call it only after [`crate::verify_artifact`]
/// accepted `artifact`, holding [`lock_updates`].
///
/// macOS and Linux: `artifact` is the `fondationd` binary ([`install_with_rollback`]); the
/// caller then records `schema` with [`record_previous_schema`], as before. Windows: it is the
/// release zip; `fondationd.exe` and `fondationd-launcher.exe` (next to `exe`) are read from
/// it ([`crate::package::read_package`]) and installed as one unit, the launcher last, and
/// `schema` (the one this binary writes) is recorded with the new `.previous` once the update
/// has passed its last check, with `version` (the one this binary is). `Ok(state)`: installed,
/// with the rollback point it leaves ([`RollbackPoint::Complete`] on macOS and Linux).
pub fn install_release(
    exe: &Path,
    artifact: &[u8],
    schema: u32,
    version: &str,
    health: &dyn Fn(&Path) -> Result<(), String>,
) -> Result<RollbackPoint, String> {
    #[cfg(windows)]
    {
        let package = crate::package::read_package(artifact)?;
        let launcher = launcher_path(exe);
        crate::install_windows::install_programs_keeping(
            &[(exe, &package.daemon), (&launcher, &package.launcher)],
            schema,
            version,
            health,
        )
    }
    #[cfg(not(windows))]
    {
        let _ = (schema, version);
        install_with_rollback(exe, artifact, health).map(|()| RollbackPoint::Complete)
    }
}

/// Holds the update lock of a program folder ([`lock_updates`]); released when dropped, or when
/// the process ends.
#[derive(Debug)]
pub struct UpdateGuard {
    _lock: fondation_platform::exe_swap::UpdateLock,
}

/// One update at a time next to `exe`: `fondationd update`, `update --rollback` and the
/// daemon's self-update take this lock before their first temporary file and keep it to the
/// last rename. Windows only; elsewhere it always succeeds and holds nothing.
pub fn lock_updates(exe: &Path) -> Result<UpdateGuard, String> {
    let dir = exe.parent().unwrap_or(Path::new("."));
    match fondation_platform::exe_swap::UpdateLock::try_acquire(dir) {
        Ok(Some(lock)) => Ok(UpdateGuard { _lock: lock }),
        Ok(None) => Err(format!(
            "Another update of fondationd is running in {}; try again once it has finished.",
            shown(dir)
        )),
        Err(e) => Err(format!("Could not lock {} for the update: {e}", shown(dir))),
    }
}

pub use fondation_platform::paths::shown;

/// The rollback point an installed update leaves.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RollbackPoint {
    /// The replaced programs are kept as `.previous`, with the daemon's schema record.
    Complete,
    /// This update's copies could not be kept; the older rollback point is whole, of
    /// `version` when it was recorded.
    Older {
        why: String,
        version: Option<String>,
        left: Vec<String>,
    },
    /// No rollback is possible for this update; `left`: what to remove by hand.
    None { why: String, left: Vec<String> },
}

impl RollbackPoint {
    /// What to tell the user when the rollback point is not complete.
    pub fn warning(&self) -> Option<String> {
        let by_hand = |left: &[String]| {
            if left.is_empty() {
                String::new()
            } else {
                format!(
                    " Remove by hand what no longer matches: {}.",
                    left.join(", ")
                )
            }
        };
        match self {
            RollbackPoint::Complete => None,
            RollbackPoint::Older { why, version, left } => Some(format!(
                "The update is installed, but its rollback point could not be kept ({why}); `fondationd update --rollback` goes back to the version kept by the update before{}.{}",
                version
                    .as_deref()
                    .map_or_else(String::new, |v| format!(" ({v})")),
                by_hand(left)
            )),
            RollbackPoint::None { why, left } => Some(format!(
                "The update is installed, but its rollback point could not be kept ({why}); no rollback is possible for this update.{}",
                by_hand(left)
            )),
        }
    }
}

/// Windows: the launcher next to `exe`.
#[cfg(windows)]
fn launcher_path(exe: &Path) -> PathBuf {
    exe.with_file_name(fondation_platform::daemon::LAUNCHER_EXE)
}

pub(crate) fn previous_schema_path(exe: &Path) -> PathBuf {
    sibling(exe, "previous.schema")
}

/// Records the database schema version `<exe>.previous` writes. Called by the binary that ran
/// the update (the one kept as `<exe>.previous`) with its own schema version.
pub fn record_previous_schema(exe: &Path, schema: u32) -> std::io::Result<()> {
    // Windows: the record also names the `.previous` it describes (its SHA-256).
    #[cfg(windows)]
    if backup_path(exe).is_file() {
        let text = crate::install_windows::record_text(schema, &backup_path(exe), None)?;
        return std::fs::write(previous_schema_path(exe), text);
    }
    std::fs::write(previous_schema_path(exe), format!("{schema}\n"))
}

/// The database schema version `<exe>.previous` writes, when the update that kept it recorded
/// it. `None` for a binary kept by an older update.
pub fn previous_schema(exe: &Path) -> Option<u32> {
    let text = std::fs::read_to_string(previous_schema_path(exe)).ok()?;
    // Windows: the first line (the record has more lines after it).
    #[cfg(windows)]
    let text = text.lines().next()?;
    // macOS and Linux: the whole text, as before.
    text.trim().parse().ok()
}

/// What `fondationd update --rollback` checks before it touches the database: a previous
/// version is kept next to `exe` (same text everywhere as [`rollback`]'s), and on Windows both
/// programs and their `.previous` can be moved.
pub fn rollback_check(exe: &Path) -> Result<(), String> {
    #[cfg(windows)]
    {
        crate::install_windows::rollback_check(&[exe, &launcher_path(exe)])
    }
    #[cfg(not(windows))]
    {
        if backup_path(exe).exists() {
            Ok(())
        } else {
            Err("No previous version is kept next to this binary.".into())
        }
    }
}

/// Windows: restores `<exe>.previous` and the launcher's `.previous` next to it, the running
/// programs moved aside (`<stem>.old.exe`). `Ok(Some(note))` when the launcher had no copy and
/// was left as it is.
#[cfg(windows)]
pub fn rollback(exe: &Path) -> Result<Option<String>, String> {
    let notes = crate::install_windows::rollback_programs(&[exe, &launcher_path(exe)])?;
    let _ = std::fs::remove_file(previous_schema_path(exe));
    Ok((!notes.is_empty()).then(|| notes.join(" ")))
}

/// Restores `<exe>.previous` over `<exe>`.
#[cfg(not(windows))]
pub fn rollback(exe: &Path) -> Result<Option<String>, String> {
    let backup = backup_path(exe);
    if !backup.exists() {
        return Err("No previous version is kept next to this binary.".into());
    }
    std::fs::rename(&backup, exe)
        .map_err(|e| format!("Could not restore the previous version: {e}"))?;
    let _ = std::fs::remove_file(previous_schema_path(exe));
    Ok(None)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ok(_: &Path) -> Result<(), String> {
        Ok(())
    }

    /// The temporary file the update really writes: `<exe>.update-tmp`, on Windows
    /// `<stem>.update-tmp.exe`.
    fn tmp_written(exe: &Path) -> PathBuf {
        #[cfg(windows)]
        {
            crate::install_windows::tmp_path(exe)
        }
        #[cfg(not(windows))]
        {
            sibling(exe, "update-tmp")
        }
    }

    #[test]
    fn install_replaces_binary_atomically() {
        let dir = tempfile::tempdir().unwrap();
        let exe = dir.path().join("fondationd");
        std::fs::write(&exe, b"old").unwrap();
        install_with_rollback(&exe, b"new", &ok).unwrap();
        assert_eq!(std::fs::read(&exe).unwrap(), b"new");
        assert_eq!(std::fs::read(backup_path(&exe)).unwrap(), b"old");
        assert!(!tmp_written(&exe).exists());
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
        assert!(!tmp_written(&exe).exists());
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

    /// macOS and Linux read the whole record trimmed, as they always did: a blank first line
    /// is no record of another form.
    #[cfg(not(windows))]
    #[test]
    fn the_previous_schema_is_the_whole_text_trimmed() {
        let dir = tempfile::tempdir().unwrap();
        let exe = dir.path().join("fondationd");
        std::fs::write(previous_schema_path(&exe), "\n5\n").unwrap();
        assert_eq!(previous_schema(&exe), Some(5));
        std::fs::write(previous_schema_path(&exe), "5\nmore\n").unwrap();
        assert_eq!(previous_schema(&exe), None);
    }

    #[cfg(unix)]
    #[test]
    fn version_check_runs_the_binary() {
        let dir = tempfile::tempdir().unwrap();
        let good = dir.path().join("good");
        write_executable(&good, b"#!/bin/sh\necho 'fondationd 0.2.0 (abc1234)'\n").unwrap();
        fondation_platform::test_support::make_script_startable(&good);
        assert!(version_health_check(&good, "0.2.0").is_ok());
        assert!(version_health_check(&good, "0.3.0").is_err());
        let bad = dir.path().join("bad");
        write_executable(&bad, b"#!/bin/sh\nexit 3\n").unwrap();
        fondation_platform::test_support::make_script_startable(&bad);
        assert!(version_health_check(&bad, "0.2.0").is_err());
    }
}
