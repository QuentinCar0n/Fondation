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
        dir.display()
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
/// (Windows refuses their removal) for a later start. Never touches `<exe>.previous`. Returns
/// the removed files.
pub fn cleanup_previous(exe_dir: &Path) -> Vec<PathBuf> {
    PROGRAMS
        .iter()
        .flat_map(|p| old_copies(exe_dir, p))
        .filter(|p| std::fs::remove_file(p).is_ok())
        .collect()
}

/// When `exe_file` is missing from `dir` (a stop between the two renames of an update), puts
/// back the newest of its old copies (moved back) and `<exe>.previous` (copied: it keeps its
/// role for the rollback). `Ok(None)` when the program is there or nothing can replace it;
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
        std::fs::rename(&source, &exe)?;
    } else {
        std::fs::copy(&source, &exe)?;
    }
    Ok(Some(source))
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
        ] {
            std::fs::write(d.join(n), b"x").unwrap();
        }
        let mut removed: Vec<String> = cleanup_previous(d)
            .iter()
            .map(|p| p.file_name().unwrap().to_string_lossy().into_owned())
            .collect();
        removed.sort();
        assert_eq!(
            removed,
            [
                "fondationd-launcher.old.exe",
                "fondationd.old.3.exe",
                "fondationd.old.exe"
            ]
        );
        for kept in [
            "fondationd.exe",
            "fondationd.exe.previous",
            "fondationd-launcher.exe.previous",
            "other.old.exe",
        ] {
            assert!(d.join(kept).exists(), "{kept}");
        }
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
    }
}
