//! Links between paths. Unix gets a symlink. Windows gets a junction for a folder (no
//! privilege needed, unlike a symlink) and, for a file, a symlink where the account may make
//! one (Developer Mode or an elevated process) or else a copy.

use std::io;
use std::path::Path;

/// What `link_or_copy` made.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LinkKind {
    Symlink,
    Junction,
    Copy,
}

/// Makes `dst` point to `src` (a symlink on Unix; on Windows a junction for a folder, and a
/// file symlink or else a copy for a file). `dst` must not exist.
pub fn link_or_copy(src: &Path, dst: &Path) -> io::Result<LinkKind> {
    #[cfg(unix)]
    {
        std::os::unix::fs::symlink(src, dst)?;
        Ok(LinkKind::Symlink)
    }
    #[cfg(windows)]
    {
        if std::fs::metadata(src)?.is_dir() {
            crate::windows::make_junction(src, dst)?;
            Ok(LinkKind::Junction)
        } else if std::os::windows::fs::symlink_file(src, dst).is_ok() {
            Ok(LinkKind::Symlink)
        } else {
            std::fs::copy(src, dst)?;
            Ok(LinkKind::Copy)
        }
    }
}

/// Removes a link made by `link_or_copy` (or any file or folder link) without following it.
/// On Windows a real folder, even empty, is refused: only a junction or symlink is removed.
pub fn remove_link(path: &Path) -> io::Result<()> {
    #[cfg(windows)]
    {
        // The link's own attributes say which call removes it: a junction or directory
        // symlink goes through the directory call (the target stays), anything else through
        // the file call, whose error is returned as is.
        use std::os::windows::fs::MetadataExt;
        const FILE_ATTRIBUTE_DIRECTORY: u32 = 0x10;
        let meta = std::fs::symlink_metadata(path)?;
        if is_link_meta(&meta) && meta.file_attributes() & FILE_ATTRIBUTE_DIRECTORY != 0 {
            return std::fs::remove_dir(path);
        }
    }
    std::fs::remove_file(path)
}

/// A symlink or any reparse point (junction included).
#[cfg(windows)]
fn is_link_meta(m: &std::fs::Metadata) -> bool {
    use std::os::windows::fs::MetadataExt;
    const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x400;
    m.file_type().is_symlink() || m.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT != 0
}

#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(windows)]
    use crate::test_support::{OnCi, skip};

    #[cfg(unix)]
    #[test]
    fn link_or_copy_unix_symlink() {
        let d = tempfile::tempdir().unwrap();
        let src = d.path().join("src");
        std::fs::create_dir(&src).unwrap();
        std::fs::write(src.join("f"), b"x").unwrap();
        let dst = d.path().join("dst");
        assert_eq!(link_or_copy(&src, &dst).unwrap(), LinkKind::Symlink);
        assert!(
            std::fs::symlink_metadata(&dst)
                .unwrap()
                .file_type()
                .is_symlink()
        );
        assert_eq!(std::fs::read_link(&dst).unwrap(), src);
        assert_eq!(std::fs::read(dst.join("f")).unwrap(), b"x");
        remove_link(&dst).unwrap();
        assert!(src.join("f").exists());
    }

    #[cfg(windows)]
    #[test]
    fn link_or_copy_dir_makes_junction_windows() {
        let d = tempfile::tempdir().unwrap();
        let src = d.path().join("sr c é");
        std::fs::create_dir(&src).unwrap();
        std::fs::write(src.join("f"), b"x").unwrap();
        let dst = d.path().join("dst");
        assert_eq!(link_or_copy(&src, &dst).unwrap(), LinkKind::Junction);
        assert!(
            std::fs::symlink_metadata(&dst)
                .unwrap()
                .file_type()
                .is_symlink()
        );
        assert_eq!(std::fs::read(dst.join("f")).unwrap(), b"x");
        remove_link(&dst).unwrap();
        assert!(!dst.exists());
        assert!(
            src.join("f").exists(),
            "removing the junction keeps the target"
        );
    }

    /// Whether this process may make a file symlink (Developer Mode or elevated).
    #[cfg(windows)]
    fn can_symlink(dir: &Path) -> bool {
        let probe_src = dir.join("probe-src");
        std::fs::write(&probe_src, b"").unwrap();
        let probe = dir.join("probe");
        let ok = std::os::windows::fs::symlink_file(&probe_src, &probe).is_ok();
        let _ = std::fs::remove_file(&probe);
        ok
    }

    #[cfg(windows)]
    #[test]
    fn link_or_copy_file_symlinks_or_copies_windows() {
        let d = tempfile::tempdir().unwrap();
        let src = d.path().join("a.txt");
        std::fs::write(&src, b"hi").unwrap();
        let dst = d.path().join("b.txt");
        let kind = link_or_copy(&src, &dst).unwrap();
        assert_eq!(std::fs::read(&dst).unwrap(), b"hi");
        let is_symlink = std::fs::symlink_metadata(&dst)
            .unwrap()
            .file_type()
            .is_symlink();
        if can_symlink(d.path()) {
            assert_eq!(kind, LinkKind::Symlink);
            assert!(is_symlink);
            assert_eq!(std::fs::read_link(&dst).unwrap(), src);
            remove_link(&dst).unwrap();
            assert!(src.exists(), "removing the symlink keeps the target");
        } else {
            assert_eq!(kind, LinkKind::Copy);
            assert!(!is_symlink);
        }
    }

    #[cfg(windows)]
    #[test]
    fn remove_link_refuses_a_real_empty_folder_windows() {
        let d = tempfile::tempdir().unwrap();
        let real = d.path().join("real");
        std::fs::create_dir(&real).unwrap();
        assert!(remove_link(&real).is_err());
        assert!(real.is_dir());
    }

    /// A file symlink that cannot be deleted now: the file call's own error comes back (here
    /// a sharing violation, the link being held open without delete sharing), not the
    /// folder call's "not a directory"; the target stays. A read-only attribute (`attrib +R
    /// /L`) makes no error any more (std's `remove_file` deletes read-only files), and as
    /// SYSTEM a denying ACL does not either (backup semantics with the restore privilege), so
    /// an open handle is the refusal every account gets.
    #[cfg(windows)]
    #[test]
    fn remove_link_reports_why_a_file_symlink_stays_windows() {
        use std::os::windows::fs::OpenOptionsExt;
        const FILE_FLAG_OPEN_REPARSE_POINT: u32 = 0x0020_0000;
        const FILE_SHARE_READ: u32 = 1;
        const ERROR_SHARING_VIOLATION: i32 = 32;
        let d = tempfile::tempdir().unwrap();
        let target = d.path().join("target.txt");
        std::fs::write(&target, b"keep").unwrap();
        let link = d.path().join("link.txt");
        if std::os::windows::fs::symlink_file(&target, &link).is_err() {
            skip(OnCi::Has, "this account may not make a file symlink");
            return;
        }
        let held = std::fs::OpenOptions::new()
            .read(true)
            .share_mode(FILE_SHARE_READ)
            .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT)
            .open(&link)
            .unwrap();
        let e = remove_link(&link).unwrap_err();
        assert_eq!(e.raw_os_error(), Some(ERROR_SHARING_VIOLATION), "{e}");
        assert_ne!(e.kind(), io::ErrorKind::NotADirectory, "{e}");
        assert_eq!(std::fs::read(&target).unwrap(), b"keep");
        drop(held);
        remove_link(&link).unwrap();
        assert!(std::fs::symlink_metadata(&link).is_err());
        assert!(target.exists());
    }

    /// A junction whose target is gone is still removed, and a missing path gives the real
    /// error (not found), not the one of another call.
    #[cfg(windows)]
    #[test]
    fn remove_link_takes_a_dangling_junction_and_reports_the_real_error_windows() {
        let d = tempfile::tempdir().unwrap();
        let target = d.path().join("target");
        std::fs::create_dir(&target).unwrap();
        let link = d.path().join("link");
        link_or_copy(&target, &link).unwrap();
        std::fs::remove_dir(&target).unwrap();
        remove_link(&link).unwrap();
        assert!(std::fs::symlink_metadata(&link).is_err());
        let e = remove_link(&d.path().join("missing")).unwrap_err();
        assert_eq!(e.kind(), io::ErrorKind::NotFound);
    }
}
