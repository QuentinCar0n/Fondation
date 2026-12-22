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

pub(crate) fn write_executable(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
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
    install_programs(&[(exe, bytes)], health)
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
pub use fondation_platform::exe_swap::cleanup_previous;

/// Installs a verified release artifact over `exe`, with a health check of the new daemon
/// before and after and a rollback on failure. Call it only after [`crate::verify_artifact`]
/// accepted `artifact`.
///
/// macOS and Linux: `artifact` is the `fondationd` binary ([`install_with_rollback`]). Windows:
/// it is the release zip; `fondationd.exe` and `fondationd-launcher.exe` (next to `exe`) are
/// read from it ([`crate::package::read_package`]) and installed as one unit, the launcher
/// last.
pub fn install_release(
    exe: &Path,
    artifact: &[u8],
    health: &dyn Fn(&Path) -> Result<(), String>,
) -> Result<(), String> {
    #[cfg(windows)]
    {
        let package = crate::package::read_package(artifact)?;
        let launcher = launcher_path(exe);
        install_programs(
            &[(exe, &package.daemon), (&launcher, &package.launcher)],
            health,
        )
    }
    #[cfg(not(windows))]
    install_with_rollback(exe, artifact, health)
}

/// Windows: the launcher next to `exe`.
#[cfg(windows)]
fn launcher_path(exe: &Path) -> PathBuf {
    exe.with_file_name(fondation_platform::daemon::LAUNCHER_EXE)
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

/// Windows: restores `<exe>.previous` and the launcher's `.previous` next to it, the running
/// programs moved aside (`<stem>.old.exe`).
#[cfg(windows)]
pub fn rollback(exe: &Path) -> Result<(), String> {
    crate::install_windows::rollback_programs(&[exe, &launcher_path(exe)])?;
    let _ = std::fs::remove_file(previous_schema_path(exe));
    Ok(())
}

/// Restores `<exe>.previous` over `<exe>`.
#[cfg(not(windows))]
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

    /// Run by the Windows tests below as a copy of this test binary: stays running (its image
    /// mapped, so Windows refuses to replace or delete it) until its stdin closes.
    #[test]
    #[ignore = "child process of the Windows replacement tests"]
    fn running_exe_child() {
        use std::io::Read;
        let mut sink = Vec::new();
        let _ = std::io::stdin().read_to_end(&mut sink);
    }
}

/// Windows: replacing programs that run. Each running program is a copy of this test binary
/// started on [`tests::running_exe_child`], ended by closing its stdin (no timing).
#[cfg(all(test, windows))]
mod windows_tests {
    use super::*;
    use std::os::windows::fs::OpenOptionsExt;
    use std::process::Child;

    struct Running(Child);

    impl Running {
        fn start(exe: &Path) -> Self {
            std::fs::copy(std::env::current_exe().unwrap(), exe).unwrap();
            let child = Command::new(exe)
                .args([
                    "--exact",
                    "install::tests::running_exe_child",
                    "--ignored",
                    "--test-threads=1",
                ])
                .stdin(Stdio::piped())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
                .unwrap();
            Running(child)
        }

        fn stop(mut self) {
            drop(self.0.stdin.take());
            self.0.wait().unwrap();
        }
    }

    fn ok(_: &Path) -> Result<(), String> {
        Ok(())
    }

    fn names(dir: &Path) -> Vec<String> {
        let mut v: Vec<String> = std::fs::read_dir(dir)
            .unwrap()
            .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
            .collect();
        v.sort();
        v
    }

    #[test]
    fn replace_running_exe_windows() {
        let dir = tempfile::tempdir().unwrap();
        let exe = dir.path().join("fondationd.exe");
        let running = Running::start(&exe);
        install_binary(&exe, b"new").unwrap();
        assert_eq!(std::fs::read(&exe).unwrap(), b"new");
        let old = dir.path().join("fondationd.old.exe");
        assert!(old.is_file());
        // Still running: the cleanup leaves it.
        assert!(cleanup_previous(dir.path()).is_empty());
        assert!(old.is_file());
        running.stop();
        assert_eq!(cleanup_previous(dir.path()), vec![old.clone()]);
        assert!(!old.exists());
        assert_eq!(names(dir.path()), ["fondationd.exe"]);
    }

    #[test]
    fn a_second_update_while_the_old_one_still_runs() {
        let dir = tempfile::tempdir().unwrap();
        let exe = dir.path().join("fondationd.exe");
        let running = Running::start(&exe);
        install_with_rollback(&exe, b"v2", &ok).unwrap();
        // v1 still runs as fondationd.old.exe: v2 moves aside to the next free name.
        install_with_rollback(&exe, b"v3", &ok).unwrap();
        assert_eq!(std::fs::read(&exe).unwrap(), b"v3");
        // The running v1 keeps fondationd.old.exe, v2 is fondationd.old.1.exe.
        assert_eq!(
            names(dir.path()),
            [
                "fondationd.exe",
                "fondationd.exe.previous",
                "fondationd.old.1.exe",
                "fondationd.old.exe",
            ]
        );
        assert_eq!(
            std::fs::read(dir.path().join("fondationd.old.1.exe")).unwrap(),
            b"v2"
        );
        assert_eq!(
            std::fs::read(backup_path(&exe)).unwrap(),
            b"v2",
            "the rollback keeps the version just replaced"
        );
        running.stop();
        cleanup_previous(dir.path());
        assert!(!dir.path().join("fondationd.old.exe").exists());
        assert!(!dir.path().join("fondationd.old.1.exe").exists());
    }

    /// A daemon and its launcher, both running, in `dir`.
    fn installed_pair(dir: &Path) -> (PathBuf, PathBuf, Running, Running) {
        let exe = dir.join("fondationd.exe");
        let launcher = dir.join("fondationd-launcher.exe");
        let d = Running::start(&exe);
        let l = Running::start(&launcher);
        (exe, launcher, d, l)
    }

    #[test]
    fn both_programs_are_replaced_as_one() {
        let dir = tempfile::tempdir().unwrap();
        let (exe, launcher, d, l) = installed_pair(dir.path());
        let daemon_v1 = std::fs::read(&exe).unwrap();
        install_programs(&[(&exe, b"daemon v2"), (&launcher, b"launcher v2")], &ok).unwrap();
        assert_eq!(std::fs::read(&exe).unwrap(), b"daemon v2");
        assert_eq!(std::fs::read(&launcher).unwrap(), b"launcher v2");
        assert_eq!(std::fs::read(backup_path(&exe)).unwrap(), daemon_v1);
        assert!(backup_path(&launcher).is_file());
        assert!(dir.path().join("fondationd.old.exe").is_file());
        assert!(dir.path().join("fondationd-launcher.old.exe").is_file());
        // The rollback puts both back, while both old ones still run.
        rollback(&exe).unwrap();
        assert_eq!(std::fs::read(&exe).unwrap(), daemon_v1);
        assert_ne!(std::fs::read(&launcher).unwrap(), b"launcher v2");
        assert!(!backup_path(&exe).exists());
        assert!(!backup_path(&launcher).exists());
        d.stop();
        l.stop();
        cleanup_previous(dir.path());
        assert_eq!(
            names(dir.path()),
            ["fondationd-launcher.exe", "fondationd.exe"]
        );
    }

    #[test]
    fn both_are_restored_when_the_second_one_fails() {
        let dir = tempfile::tempdir().unwrap();
        let (exe, launcher, d, l) = installed_pair(dir.path());
        let daemon_v1 = std::fs::read(&exe).unwrap();
        let launcher_v1 = std::fs::read(&launcher).unwrap();
        // Opened without delete sharing: the launcher cannot be moved aside.
        let hold = std::fs::OpenOptions::new()
            .read(true)
            .share_mode(0x1)
            .open(&launcher)
            .unwrap();
        let err = install_programs(&[(&exe, b"daemon v2"), (&launcher, b"launcher v2")], &ok)
            .unwrap_err();
        assert!(err.contains("fondationd-launcher.exe"), "{err}");
        assert!(err.contains("previous version was restored"), "{err}");
        drop(hold);
        assert_eq!(std::fs::read(&exe).unwrap(), daemon_v1);
        assert_eq!(std::fs::read(&launcher).unwrap(), launcher_v1);
        d.stop();
        l.stop();
        cleanup_previous(dir.path());
        assert_eq!(
            names(dir.path()),
            ["fondationd-launcher.exe", "fondationd.exe"]
        );
    }

    #[test]
    fn both_are_restored_when_the_installed_daemon_fails_its_check() {
        let dir = tempfile::tempdir().unwrap();
        let (exe, launcher, d, l) = installed_pair(dir.path());
        let daemon_v1 = std::fs::read(&exe).unwrap();
        let launcher_v1 = std::fs::read(&launcher).unwrap();
        let exe_c = exe.clone();
        let health = move |p: &Path| {
            if p == exe_c {
                Err("crash on start".to_string())
            } else {
                Ok(())
            }
        };
        let err = install_programs(
            &[(&exe, b"daemon v2"), (&launcher, b"launcher v2")],
            &health,
        )
        .unwrap_err();
        assert!(err.contains("previous version was restored"), "{err}");
        assert!(err.contains("crash on start"), "{err}");
        assert_eq!(std::fs::read(&exe).unwrap(), daemon_v1);
        assert_eq!(std::fs::read(&launcher).unwrap(), launcher_v1);
        d.stop();
        l.stop();
        cleanup_previous(dir.path());
        assert_eq!(
            names(dir.path()),
            ["fondationd-launcher.exe", "fondationd.exe"]
        );
    }

    #[test]
    fn a_release_archive_installs_both_programs() {
        let dir = tempfile::tempdir().unwrap();
        let exe = dir.path().join("fondationd.exe");
        std::fs::write(&exe, b"d1").unwrap();
        let mut w = zip::ZipWriter::new(std::io::Cursor::new(Vec::new()));
        for (name, bytes) in [
            ("fondationd.exe", &b"d2"[..]),
            ("fondationd-launcher.exe", b"l2"),
            ("README.md", b"r"),
        ] {
            use std::io::Write;
            w.start_file(name, zip::write::SimpleFileOptions::default())
                .unwrap();
            w.write_all(bytes).unwrap();
        }
        let zip = w.finish().unwrap().into_inner();
        install_release(&exe, &zip, &ok).unwrap();
        assert_eq!(std::fs::read(&exe).unwrap(), b"d2");
        assert_eq!(
            std::fs::read(dir.path().join("fondationd-launcher.exe")).unwrap(),
            b"l2"
        );
        // A broken archive changes nothing.
        assert!(install_release(&exe, b"not a zip", &ok).is_err());
        assert_eq!(std::fs::read(&exe).unwrap(), b"d2");
    }
}
