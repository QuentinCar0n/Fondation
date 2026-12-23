//! Windows update of a running program: the copies it leaves next to `fondationd.exe` and
//! `fondationd-launcher.exe`, their cleanup at the next start, and the repair of a program
//! missing after a stop between the two renames of an update.
//!
//! Windows does not let a running `.exe` be replaced or deleted, but it lets it be renamed in
//! its folder. An update renames the running program to `<stem>.old.exe` (or the first free
//! `<stem>.old.<n>.exe` when that one still runs), then moves the new one in its place. The
//! program kept for `fondationd update --rollback` is `<exe>.previous`, which nothing here
//! removes.
//!
//! An update writes the new programs as `<stem>.update-tmp.exe` and the next `.previous` as
//! `<exe>.previous.tmp` (with `<exe>.previous.schema.tmp`), and holds [`UpdateLock`] from the
//! first of these files to the last rename, so two updates (the CLI and the daemon) never run
//! in one folder at once.
//!
//! Pure file operations, compiled on every system (only Windows creates these copies).

use std::path::{Path, PathBuf};

use crate::daemon::{DAEMON_EXE, LAUNCHER_EXE};

/// The programs an update replaces together, in the order it replaces them (launcher last).
pub const PROGRAMS: [&str; 2] = [DAEMON_EXE, LAUNCHER_EXE];

fn stem(exe_file: &str) -> &str {
    exe_file.strip_suffix(".exe").unwrap_or(exe_file)
}

/// The `n`-th name an update gives a running program it moves aside: `<stem>.old.exe`, then
/// `<stem>.old.1.exe`, `<stem>.old.2.exe`...
pub fn old_name(exe_file: &str, n: u32) -> String {
    let stem = stem(exe_file);
    if n == 0 {
        format!("{stem}.old.exe")
    } else {
        format!("{stem}.old.{n}.exe")
    }
}

/// True when `name` is one of the [`old_name`]s of `exe_file`.
pub fn is_old_copy(name: &str, exe_file: &str) -> bool {
    let Some(rest) = name
        .strip_prefix(stem(exe_file))
        .and_then(|r| r.strip_prefix(".old"))
        .and_then(|r| r.strip_suffix(".exe"))
    else {
        return false;
    };
    rest.is_empty()
        || rest
            .strip_prefix('.')
            .is_some_and(|n| !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit()))
}

/// The program kept for `fondationd update --rollback`: `<exe>.previous`.
pub fn previous_name(exe_file: &str) -> String {
    format!("{exe_file}.previous")
}

/// The new program an update writes before it is checked and moved in: `<stem>.update-tmp.exe`
/// (an `.exe` name, so the health check can start it).
pub fn update_tmp_name(exe_file: &str) -> String {
    format!("{}.update-tmp.exe", stem(exe_file))
}

/// The next `<exe>.previous`, written beside the current one: `<exe>.previous.tmp`. It takes
/// the place of `.previous` only once the whole update has passed its last check.
pub fn previous_tmp_name(exe_file: &str) -> String {
    format!("{exe_file}.previous.tmp")
}

/// The schema written with [`previous_tmp_name`]: `<exe>.previous.schema.tmp`.
pub fn previous_schema_tmp_name(exe_file: &str) -> String {
    format!("{exe_file}.previous.schema.tmp")
}

/// The lock file an update holds in the program folder.
pub const UPDATE_LOCK_FILE: &str = "fondationd.update.lock";

/// One update at a time in a program folder (Windows): `fondationd.update.lock` opened with no
/// sharing at all, deleted on close. Windows closes the handle when the process ends, so a
/// crash never leaves the folder locked nor the file behind. Elsewhere it holds nothing (the
/// Unix update is one rename).
#[derive(Debug)]
pub struct UpdateLock {
    #[cfg(windows)]
    _file: std::fs::File,
}

impl UpdateLock {
    /// The lock of `dir`, or `Ok(None)` while another process (or this one) holds it.
    pub fn try_acquire(dir: &Path) -> std::io::Result<Option<UpdateLock>> {
        #[cfg(windows)]
        {
            use std::os::windows::fs::OpenOptionsExt;
            const GENERIC_READ_WRITE_DELETE: u32 = 0x8000_0000 | 0x4000_0000 | 0x0001_0000;
            const FILE_FLAG_DELETE_ON_CLOSE: u32 = 0x0400_0000;
            let path = dir.join(UPDATE_LOCK_FILE);
            // Deleted when the handle closes (the lock dropped, or the process ended).
            let open = |path: &Path| {
                std::fs::OpenOptions::new()
                    .read(true)
                    .write(true)
                    .create(true)
                    .truncate(false)
                    .access_mode(GENERIC_READ_WRITE_DELETE)
                    .custom_flags(FILE_FLAG_DELETE_ON_CLOSE)
                    .share_mode(0)
                    .open(path)
            };
            Ok(acquire_with(&path, open)?.map(|f| UpdateLock { _file: f }))
        }
        #[cfg(not(windows))]
        {
            let _ = dir;
            Ok(Some(UpdateLock {}))
        }
    }
}

/// Waits between tries of a lock file that answers access denied.
#[cfg(windows)]
const LOCK_WAITS_MS: [u64; 4] = [100, 200, 300, 400];

/// The lock loop of [`UpdateLock::try_acquire`] around `open`: a sharing violation is another
/// holder (`None`); access denied on an existing file (its holder just closed it, a scanner
/// keeps it a moment) is tried again for about 1 s, then reported as it is, never as another
/// update.
#[cfg(windows)]
fn acquire_with<T>(
    path: &Path,
    mut open: impl FnMut(&Path) -> std::io::Result<T>,
) -> std::io::Result<Option<T>> {
    const ERROR_ACCESS_DENIED: i32 = 5;
    const ERROR_SHARING_VIOLATION: i32 = 32;
    let mut tries = 0;
    loop {
        match open(path) {
            Ok(f) => return Ok(Some(f)),
            Err(e) if e.raw_os_error() == Some(ERROR_SHARING_VIOLATION) => return Ok(None),
            Err(e)
                if e.raw_os_error() == Some(ERROR_ACCESS_DENIED)
                    && path.exists()
                    && tries < LOCK_WAITS_MS.len() =>
            {
                std::thread::sleep(std::time::Duration::from_millis(LOCK_WAITS_MS[tries]));
                tries += 1;
            }
            Err(e) => return Err(e),
        }
    }
}

/// `rename`, tried again up to 5 times over about 2 s while Windows answers
/// `ERROR_SHARING_VIOLATION` or `ERROR_ACCESS_DENIED` (an antivirus scanning a program just
/// written or started holds it for a moment). Other errors, and every error elsewhere, at once.
pub fn rename_retry(from: &Path, to: &Path) -> std::io::Result<()> {
    const WAITS_MS: [u64; 4] = [125, 250, 500, 1000];
    let mut tries = 0;
    loop {
        match std::fs::rename(from, to) {
            Err(e) if cfg!(windows) && matches!(e.raw_os_error(), Some(5 | 32)) => {
                let Some(ms) = WAITS_MS.get(tries) else {
                    return Err(e);
                };
                std::thread::sleep(std::time::Duration::from_millis(*ms));
                tries += 1;
            }
            other => return other,
        }
    }
}

/// A free name to move `exe_file` aside in `dir`: the first [`old_name`] that does not exist,
/// or that exists but could be removed (a copy no longer running).
pub fn free_old_path(dir: &Path, exe_file: &str) -> std::io::Result<PathBuf> {
    for n in 0..1000 {
        let p = dir.join(old_name(exe_file, n));
        if !p.exists() || std::fs::remove_file(&p).is_ok() {
            return Ok(p);
        }
    }
    Err(std::io::Error::other(format!(
        "no free name to move {exe_file} aside in {}",
        crate::paths::shown(dir)
    )))
}

fn old_copies(dir: &Path, exe_file: &str) -> Vec<PathBuf> {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return Vec::new();
    };
    entries
        .filter_map(|e| e.ok())
        .filter(|e| {
            e.file_name()
                .to_str()
                .is_some_and(|n| is_old_copy(n, exe_file))
        })
        .map(|e| e.path())
        .collect()
}

/// Removes every old copy of both programs in `exe_dir` it can; the ones still running stay
/// (Windows refuses their removal) for a later start. Also removes the temporary files an
/// interrupted update left (`<stem>.update-tmp.exe`, `<exe>.previous.tmp`,
/// `<exe>.previous.schema.tmp`). Does nothing while an update holds [`UpdateLock`] (it may
/// still need its old copies to undo itself). Never touches `<exe>.previous`. Returns the
/// removed files.
pub fn cleanup_previous(exe_dir: &Path) -> Vec<PathBuf> {
    cleanup_previous_settling(exe_dir, &|_| {})
}

/// [`cleanup_previous`], with `settle` run on `exe_dir` under the lock before any temporary
/// file is removed (the update puts in place a schema record an interrupted update left
/// waiting).
pub fn cleanup_previous_settling(exe_dir: &Path, settle: &dyn Fn(&Path)) -> Vec<PathBuf> {
    let Ok(Some(_lock)) = UpdateLock::try_acquire(exe_dir) else {
        return Vec::new();
    };
    settle(exe_dir);
    let tmps = PROGRAMS.iter().flat_map(|p| {
        [
            update_tmp_name(p),
            previous_tmp_name(p),
            previous_schema_tmp_name(p),
        ]
        .map(|n| exe_dir.join(n))
    });
    PROGRAMS
        .iter()
        .flat_map(|p| old_copies(exe_dir, p))
        .chain(tmps.filter(|p| p.is_file()))
        .filter(|p| std::fs::remove_file(p).is_ok())
        .collect()
}

/// When `exe_file` is missing from `dir` (a stop between the two renames of an update), puts
/// back the newest of its old copies (moved back) and `<exe>.previous` (copied, whole or not at
/// all: it keeps its role for the rollback). `Ok(None)` when the program is there or nothing can replace it;
/// `Ok(Some(source))` once it is back.
pub fn restore_missing(dir: &Path, exe_file: &str) -> std::io::Result<Option<PathBuf>> {
    let exe = dir.join(exe_file);
    if exe.exists() {
        return Ok(None);
    }
    let modified = |p: &Path| std::fs::metadata(p).and_then(|m| m.modified()).ok();
    let previous = dir.join(previous_name(exe_file));
    // The newest wins; on a tie an old copy, moved back without a copy.
    let mut candidates: Vec<(PathBuf, bool)> = old_copies(dir, exe_file)
        .into_iter()
        .map(|p| (p, true))
        .collect();
    if previous.is_file() {
        candidates.push((previous, false));
    }
    let Some((source, is_old)) = candidates
        .into_iter()
        .filter_map(|(p, old)| modified(&p).map(|t| (t, old, p)))
        .max_by(|a, b| a.0.cmp(&b.0).then(a.1.cmp(&b.1)))
        .map(|(_, old, p)| (p, old))
    else {
        return Ok(None);
    };
    if is_old {
        rename_retry(&source, &exe)?;
    } else {
        // Under another name until it is complete: half a program at `exe` would count as there
        // and never be repaired. An interrupted copy is one of the files the next cleanup removes.
        let tmp = dir.join(update_tmp_name(exe_file));
        let copied = (|| {
            std::fs::copy(&source, &tmp)?;
            std::fs::OpenOptions::new()
                .write(true)
                .open(&tmp)?
                .sync_all()?;
            rename_retry(&tmp, &exe)
        })();
        if copied.is_err() {
            let _ = std::fs::remove_file(&tmp);
        }
        copied?;
    }
    Ok(Some(source))
}

/// What [`repair_missing`] did.
#[derive(Debug)]
pub enum Repair {
    /// Put back from this copy.
    Restored(PathBuf),
    /// Present, or nothing to put back.
    Nothing,
    /// An update holds the folder: it may be between its two renames, so nothing is touched.
    UpdateRunning,
    Failed(std::io::Error),
}

/// [`restore_missing`], holding the folder's update lock (the one an update holds).
pub fn repair_missing(dir: &Path, exe_file: &str) -> Repair {
    // The usual case: there, so no lock and nothing written.
    if dir.join(exe_file).is_file() {
        return Repair::Nothing;
    }
    let _lock = match UpdateLock::try_acquire(dir) {
        Ok(Some(lock)) => lock,
        Ok(None) => return Repair::UpdateRunning,
        Err(e) => return Repair::Failed(e),
    };
    match restore_missing(dir, exe_file) {
        Ok(Some(from)) => Repair::Restored(from),
        Ok(None) => Repair::Nothing,
        Err(e) => Repair::Failed(e),
    }
}

/// The log line of a [`Repair::Restored`]: what was missing, and which version is back.
pub fn restored_text(exe_file: &str, from: &Path) -> String {
    let shown = crate::paths::shown(from);
    if from.file_name() == Some(previous_name(exe_file).as_ref()) {
        format!(
            "{exe_file} was missing (removed, or an antivirus took it); put back the version before the last update, from {shown}"
        )
    } else {
        format!("{exe_file} was missing after an interrupted update; restored it from {shown}")
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{Duration, SystemTime};

    fn touch(path: &Path, bytes: &[u8], age_s: u64) {
        std::fs::write(path, bytes).unwrap();
        let f = std::fs::File::options().write(true).open(path).unwrap();
        f.set_modified(SystemTime::now() - Duration::from_secs(age_s))
            .unwrap();
    }

    #[test]
    fn old_names_are_recognised() {
        assert_eq!(old_name(DAEMON_EXE, 0), "fondationd.old.exe");
        assert_eq!(old_name(DAEMON_EXE, 2), "fondationd.old.2.exe");
        assert_eq!(old_name(LAUNCHER_EXE, 1), "fondationd-launcher.old.1.exe");
        for n in [
            "fondationd.old.exe",
            "fondationd.old.1.exe",
            "fondationd.old.42.exe",
        ] {
            assert!(is_old_copy(n, DAEMON_EXE), "{n}");
        }
        for n in [
            "fondationd.exe",
            "fondationd.exe.previous",
            "fondationd.old.exe.previous",
            "fondationd.old..exe",
            "fondationd.old.x.exe",
            "fondationd-launcher.old.exe",
            "fondationd.older.exe",
        ] {
            assert!(!is_old_copy(n, DAEMON_EXE), "{n}");
        }
        assert!(is_old_copy("fondationd-launcher.old.exe", LAUNCHER_EXE));
    }

    #[test]
    fn cleanup_removes_old_copies_and_keeps_previous() {
        let dir = tempfile::tempdir().unwrap();
        let d = dir.path();
        for n in [
            "fondationd.old.exe",
            "fondationd.old.3.exe",
            "fondationd-launcher.old.exe",
            "fondationd.exe",
            "fondationd.exe.previous",
            "fondationd-launcher.exe.previous",
            "other.old.exe",
            "fondationd.update-tmp.exe",
            "fondationd-launcher.update-tmp.exe",
            "fondationd.exe.previous.tmp",
            "fondationd.exe.previous.schema.tmp",
            "fondationd-launcher.exe.previous.tmp",
            "other.update-tmp.exe",
        ] {
            std::fs::write(d.join(n), b"x").unwrap();
        }
        // While an update holds the folder, nothing is touched (Windows; elsewhere the lock
        // holds nothing).
        #[cfg(windows)]
        {
            let lock = UpdateLock::try_acquire(d).unwrap().unwrap();
            assert!(cleanup_previous(d).is_empty());
            assert!(d.join("fondationd.update-tmp.exe").exists());
            drop(lock);
        }
        let mut removed: Vec<String> = cleanup_previous(d)
            .iter()
            .map(|p| p.file_name().unwrap().to_string_lossy().into_owned())
            .collect();
        removed.sort();
        assert_eq!(
            removed,
            [
                "fondationd-launcher.exe.previous.tmp",
                "fondationd-launcher.old.exe",
                "fondationd-launcher.update-tmp.exe",
                "fondationd.exe.previous.schema.tmp",
                "fondationd.exe.previous.tmp",
                "fondationd.old.3.exe",
                "fondationd.old.exe",
                "fondationd.update-tmp.exe",
            ]
        );
        for kept in [
            "fondationd.exe",
            "fondationd.exe.previous",
            "fondationd-launcher.exe.previous",
            "other.old.exe",
            "other.update-tmp.exe",
        ] {
            assert!(d.join(kept).exists(), "{kept}");
        }
    }

    /// One update at a time: a second holder is refused until the first lets go (Windows).
    #[cfg(windows)]
    #[test]
    fn the_update_lock_is_exclusive() {
        let dir = tempfile::tempdir().unwrap();
        let first = UpdateLock::try_acquire(dir.path()).unwrap();
        assert!(first.is_some());
        assert!(UpdateLock::try_acquire(dir.path()).unwrap().is_none());
        assert!(dir.path().join(UPDATE_LOCK_FILE).exists());
        drop(first);
        // The file goes with the lock.
        assert!(!dir.path().join(UPDATE_LOCK_FILE).exists());
        assert!(UpdateLock::try_acquire(dir.path()).unwrap().is_some());
    }

    /// Round 3, item 4: access denied on an existing lock file (here a read-only one) is
    /// tried again, then reported as it is, never as another update holding the lock.
    #[cfg(windows)]
    #[test]
    fn access_denied_on_the_lock_file_is_reported_as_it_is() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join(UPDATE_LOCK_FILE);
        std::fs::write(&path, b"").unwrap();
        let mut perms = std::fs::metadata(&path).unwrap().permissions();
        perms.set_readonly(true);
        std::fs::set_permissions(&path, perms.clone()).unwrap();
        let err = UpdateLock::try_acquire(dir.path()).unwrap_err();
        assert_eq!(err.raw_os_error(), Some(5), "{err}");
        #[allow(clippy::permissions_set_readonly_false)]
        perms.set_readonly(false);
        std::fs::set_permissions(&path, perms).unwrap();
        assert!(UpdateLock::try_acquire(dir.path()).unwrap().is_some());
    }

    /// Access denied twice, then the file opens: the lock is taken on the third try.
    #[cfg(windows)]
    #[test]
    fn access_denied_then_success_gives_the_lock() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join(UPDATE_LOCK_FILE);
        std::fs::write(&path, b"").unwrap();
        let mut calls = 0;
        let got = acquire_with(&path, |_| {
            calls += 1;
            if calls <= 2 {
                Err(std::io::Error::from_raw_os_error(5))
            } else {
                Ok(calls)
            }
        })
        .unwrap();
        assert_eq!(got, Some(3));
        assert_eq!(calls, 3);
    }

    /// Access denied every time: error 5 after exactly one try plus one per wait.
    #[cfg(windows)]
    #[test]
    fn access_denied_every_time_gives_error_5_after_all_tries() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join(UPDATE_LOCK_FILE);
        std::fs::write(&path, b"").unwrap();
        let mut calls = 0;
        let err = acquire_with(&path, |_| -> std::io::Result<()> {
            calls += 1;
            Err(std::io::Error::from_raw_os_error(5))
        })
        .unwrap_err();
        assert_eq!(err.raw_os_error(), Some(5));
        assert_eq!(calls, LOCK_WAITS_MS.len() + 1);
        assert_eq!(calls, 5);
    }

    #[test]
    fn a_rename_that_cannot_be_retried_fails_at_once() {
        let dir = tempfile::tempdir().unwrap();
        let err = rename_retry(&dir.path().join("missing"), &dir.path().join("x")).unwrap_err();
        assert_eq!(err.kind(), std::io::ErrorKind::NotFound);
    }

    #[test]
    fn a_free_old_name_reuses_a_removable_copy() {
        let dir = tempfile::tempdir().unwrap();
        let d = dir.path();
        assert_eq!(
            free_old_path(d, DAEMON_EXE).unwrap(),
            d.join("fondationd.old.exe")
        );
        std::fs::write(d.join("fondationd.old.exe"), b"x").unwrap();
        // Not running: removed, its name taken again.
        assert_eq!(
            free_old_path(d, DAEMON_EXE).unwrap(),
            d.join("fondationd.old.exe")
        );
        assert!(!d.join("fondationd.old.exe").exists());
    }

    #[test]
    fn a_missing_program_comes_back_from_the_newest_copy() {
        let dir = tempfile::tempdir().unwrap();
        let d = dir.path();
        // Nothing to restore from.
        assert_eq!(restore_missing(d, DAEMON_EXE).unwrap(), None);

        touch(&d.join("fondationd.exe.previous"), b"previous", 300);
        touch(&d.join("fondationd.old.exe"), b"old", 10);
        touch(&d.join("fondationd.old.1.exe"), b"older", 200);
        let src = restore_missing(d, DAEMON_EXE).unwrap();
        assert_eq!(src, Some(d.join("fondationd.old.exe")));
        assert_eq!(std::fs::read(d.join("fondationd.exe")).unwrap(), b"old");
        assert!(!d.join("fondationd.old.exe").exists());
        // Present now: left alone.
        assert_eq!(restore_missing(d, DAEMON_EXE).unwrap(), None);

        // `.previous` newer: copied, and kept for the rollback.
        std::fs::remove_file(d.join("fondationd.exe")).unwrap();
        touch(&d.join("fondationd.exe.previous"), b"previous", 1);
        let src = restore_missing(d, DAEMON_EXE).unwrap();
        assert_eq!(src, Some(d.join("fondationd.exe.previous")));
        assert_eq!(
            std::fs::read(d.join("fondationd.exe")).unwrap(),
            b"previous"
        );
        assert!(d.join("fondationd.exe.previous").exists());
        // Copied under another name first, which is gone.
        assert!(!d.join("fondationd.update-tmp.exe").exists());
        let text = restored_text(DAEMON_EXE, &src.unwrap());
        assert!(
            text.contains("the version before the last update"),
            "{text}"
        );
        let text = restored_text(DAEMON_EXE, &d.join("fondationd.old.1.exe"));
        assert!(text.contains("interrupted update"), "{text}");
    }

    /// A copy that fails half way leaves no program that looks complete (here: its name is taken
    /// by a folder, so the copy cannot even start).
    #[test]
    fn a_failed_copy_leaves_no_program() {
        let dir = tempfile::tempdir().unwrap();
        let d = dir.path();
        std::fs::write(d.join("fondationd.exe.previous"), b"previous").unwrap();
        std::fs::create_dir(d.join("fondationd.update-tmp.exe")).unwrap();
        assert!(restore_missing(d, DAEMON_EXE).is_err());
        assert!(!d.join(DAEMON_EXE).exists());
        std::fs::remove_dir(d.join("fondationd.update-tmp.exe")).unwrap();
        assert!(matches!(repair_missing(d, DAEMON_EXE), Repair::Restored(_)));
        assert_eq!(std::fs::read(d.join(DAEMON_EXE)).unwrap(), b"previous");
    }
}
