//! Files and directories only the current user can reach: 0600 / 0700 on Unix, a protected
//! DACL with a single ACE for the current user on Windows. Writes are atomic (temp file in
//! the same directory, then rename) and refuse a symlink target.

use std::io;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

#[cfg(unix)]
use crate::unix as os;
#[cfg(windows)]
use crate::windows as os;

static COUNTER: AtomicU64 = AtomicU64::new(0);

/// A unique sibling of `path` for the atomic write.
pub(crate) fn tmp_path(path: &Path) -> PathBuf {
    let name = path
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_default();
    let n = COUNTER.fetch_add(1, Ordering::Relaxed);
    path.with_file_name(format!(".{name}.{}.{n}.tmp", std::process::id()))
}

/// Writes `bytes` to `path` (replacing it) so only the current user can read it.
pub fn write_private(path: &Path, bytes: &[u8]) -> io::Result<()> {
    os::write_private(path, bytes)
}

/// Creates the directory (and any missing parents) and restricts only the target directory
/// to the current user; parents keep their default permissions.
pub fn ensure_private_dir(path: &Path) -> io::Result<()> {
    os::ensure_private_dir(path)
}

/// Restricts an existing file or directory to the current user.
pub fn restrict(path: &Path) -> io::Result<()> {
    os::restrict(path)
}

/// Whether only the current user can access `path`.
pub fn is_private(path: &Path) -> io::Result<bool> {
    os::is_private(path)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn write_private_creates_owner_only() {
        let tmp = tempfile::tempdir().unwrap();
        let f = tmp.path().join("secret");
        write_private(&f, b"abc").unwrap();
        assert_eq!(std::fs::read(&f).unwrap(), b"abc");
        assert!(is_private(&f).unwrap());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                std::fs::metadata(&f).unwrap().permissions().mode() & 0o777,
                0o600
            );
        }
        #[cfg(windows)]
        assert_eq!(crate::windows::ace_count(&f).unwrap(), 1);
    }

    #[test]
    fn write_private_is_atomic() {
        let tmp = tempfile::tempdir().unwrap();
        let f = tmp.path().join("secret");
        std::fs::write(&f, b"old").unwrap();
        write_private(&f, b"new").unwrap();
        assert_eq!(std::fs::read(&f).unwrap(), b"new");
        assert!(is_private(&f).unwrap());
        let names: Vec<_> = std::fs::read_dir(tmp.path())
            .unwrap()
            .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
            .collect();
        assert_eq!(names, vec!["secret"], "no temp file left");
    }

    #[test]
    fn write_private_refuses_symlink() {
        let tmp = tempfile::tempdir().unwrap();
        let target = tmp.path().join("target");
        std::fs::write(&target, b"keep").unwrap();
        let link = tmp.path().join("link");
        #[cfg(unix)]
        std::os::unix::fs::symlink(&target, &link).unwrap();
        #[cfg(windows)]
        if std::os::windows::fs::symlink_file(&target, &link).is_err() {
            eprintln!("symlink creation not permitted here, skipped");
            return;
        }
        assert!(write_private(&link, b"x").is_err());
        assert_eq!(std::fs::read(&target).unwrap(), b"keep");
    }

    #[test]
    fn ensure_private_dir_tightens_existing() {
        let tmp = tempfile::tempdir().unwrap();
        let d = tmp.path().join("d");
        std::fs::create_dir(&d).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&d, std::fs::Permissions::from_mode(0o755)).unwrap();
        }
        assert!(!is_private(&d).unwrap() || cfg!(windows));
        ensure_private_dir(&d).unwrap();
        assert!(is_private(&d).unwrap());
        let nested = d.join("a").join("b");
        ensure_private_dir(&nested).unwrap();
        assert!(is_private(&nested).unwrap());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                std::fs::metadata(&d).unwrap().permissions().mode() & 0o777,
                0o700
            );
        }
    }
}
