//! Links between paths. Unix gets a symlink. Windows gets a junction for a folder (no
//! privilege needed, unlike a symlink) and a copy for a file.

use std::io;
use std::path::Path;

/// What `link_or_copy` made.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LinkKind {
    Symlink,
    Junction,
    Copy,
}

/// Makes `dst` point to `src` (a symlink on Unix; a junction for a folder and a copy for a
/// file on Windows). `dst` must not exist.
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
        } else {
            std::fs::copy(src, dst)?;
            Ok(LinkKind::Copy)
        }
    }
}

/// Removes a link made by `link_or_copy` (or any file or folder link) without following it.
pub fn remove_link(path: &Path) -> io::Result<()> {
    match std::fs::remove_file(path) {
        Ok(()) => Ok(()),
        #[cfg(windows)]
        // A junction or directory symlink goes through the directory call; the target stays.
        Err(_)
            if std::fs::symlink_metadata(path)
                .is_ok_and(|m| m.is_dir() || m.file_type().is_symlink()) =>
        {
            std::fs::remove_dir(path)
        }
        Err(e) => Err(e),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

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

    #[cfg(windows)]
    #[test]
    fn link_or_copy_file_copies_windows() {
        let d = tempfile::tempdir().unwrap();
        let src = d.path().join("a.txt");
        std::fs::write(&src, b"hi").unwrap();
        let dst = d.path().join("b.txt");
        assert_eq!(link_or_copy(&src, &dst).unwrap(), LinkKind::Copy);
        assert_eq!(std::fs::read(&dst).unwrap(), b"hi");
    }
}
