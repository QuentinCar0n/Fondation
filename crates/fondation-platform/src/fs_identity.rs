//! File identity and hard link count.
//!
//! Unix reads `st_dev`/`st_ino` and `st_nlink` from `stat` or `lstat`. Windows wraps an open
//! handle in `same_file::Handle` (volume serial number and file index) and reads
//! `nNumberOfLinks` from `GetFileInformationByHandle`; a handle that must not follow a link is
//! opened with `FILE_FLAG_OPEN_REPARSE_POINT`.

use std::io;
use std::path::Path;

/// The identity of a file system object, comparable with `==`. On Windows it holds the object
/// open (no access right, sharing read, write and delete), so keep it no longer than needed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FileId(Inner);

#[cfg(unix)]
type Inner = (u64, u64);
#[cfg(windows)]
type Inner = std::sync::Arc<same_file::Handle>;

/// The identity of `path`; with `follow_links` false, a final link (or Windows reparse point)
/// is named itself rather than its target.
pub fn file_id(path: &Path, follow_links: bool) -> io::Result<FileId> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        let m = if follow_links {
            std::fs::metadata(path)?
        } else {
            std::fs::symlink_metadata(path)?
        };
        Ok(FileId((m.dev(), m.ino())))
    }
    #[cfg(windows)]
    {
        let f = win::open_meta(path, follow_links)?;
        Ok(FileId(std::sync::Arc::new(same_file::Handle::from_file(
            f,
        )?)))
    }
}

/// Whether `a` and `b` name the same file system object (links followed).
pub fn same_file(a: &Path, b: &Path) -> io::Result<bool> {
    same_file::is_same_file(a, b)
}

/// The number of hard links of `path` itself (a final link is not followed).
pub fn link_count(path: &Path) -> io::Result<u64> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        Ok(std::fs::symlink_metadata(path)?.nlink())
    }
    #[cfg(windows)]
    {
        win::link_count(&win::open_meta(path, false)?)
    }
}

/// The name the last component of `path` has on disk: its long name (never an 8.3 alias such
/// as `PROGRA~1`), in its own case, without the trailing dots or spaces Windows ignores.
/// `None` when it cannot be read or the name holds a wildcard of `FindFirstFileW`.
#[cfg(windows)]
pub fn disk_name(path: &Path) -> Option<std::ffi::OsString> {
    let last = path.file_name()?.to_string_lossy();
    if last.contains(['*', '?', '<', '>', '"']) {
        return None;
    }
    win::find_name(path)
}

/// Whether two names are the same name for Windows: `CompareStringOrdinal` ignoring case,
/// the upper-casing the file system applies (the Kelvin sign is not `k`).
#[cfg(windows)]
pub fn same_name(a: &std::ffi::OsStr, b: &std::ffi::OsStr) -> bool {
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::Globalization::{CSTR_EQUAL, CompareStringOrdinal};
    let (a, b): (Vec<u16>, Vec<u16>) = (a.encode_wide().collect(), b.encode_wide().collect());
    let (Ok(la), Ok(lb)) = (i32::try_from(a.len()), i32::try_from(b.len())) else {
        return false;
    };
    // SAFETY: both slices are valid for the lengths given.
    unsafe { CompareStringOrdinal(a.as_ptr(), la, b.as_ptr(), lb, 1) == CSTR_EQUAL }
}

/// The 8.3 form of an existing path (`GetShortPathNameW`), or `None` when the volume gives no
/// shorter one.
#[cfg(windows)]
pub fn short_path(path: &Path) -> Option<std::path::PathBuf> {
    let short = win::short_path(path)?;
    (short != path).then_some(short)
}

#[cfg(windows)]
mod win {
    use std::ffi::OsString;
    use std::fs::File;
    use std::io;
    use std::os::windows::ffi::OsStringExt;
    use std::os::windows::fs::OpenOptionsExt;
    use std::os::windows::io::AsRawHandle;
    use std::path::{Path, PathBuf};
    use windows_sys::Win32::Storage::FileSystem::{
        BY_HANDLE_FILE_INFORMATION, FILE_FLAG_BACKUP_SEMANTICS, FILE_FLAG_OPEN_REPARSE_POINT,
        GetFileInformationByHandle,
    };

    /// A handle for reading metadata only: no access right, folders allowed.
    pub(super) fn open_meta(path: &Path, follow_links: bool) -> io::Result<File> {
        let mut flags = FILE_FLAG_BACKUP_SEMANTICS;
        if !follow_links {
            flags |= FILE_FLAG_OPEN_REPARSE_POINT;
        }
        std::fs::OpenOptions::new()
            .access_mode(0)
            .custom_flags(flags)
            .open(path)
    }

    fn wide(path: &Path) -> Vec<u16> {
        use std::os::windows::ffi::OsStrExt;
        path.as_os_str().encode_wide().chain(Some(0)).collect()
    }

    pub(super) fn find_name(path: &Path) -> Option<OsString> {
        use windows_sys::Win32::Foundation::INVALID_HANDLE_VALUE;
        use windows_sys::Win32::Storage::FileSystem::{
            FindClose, FindFirstFileW, WIN32_FIND_DATAW,
        };
        let name = wide(path);
        // SAFETY: zeroed is a valid out-buffer; `name` is NUL-terminated and outlives the call.
        let mut data: WIN32_FIND_DATAW = unsafe { std::mem::zeroed() };
        let h = unsafe { FindFirstFileW(name.as_ptr(), &mut data) };
        if h == INVALID_HANDLE_VALUE {
            return None;
        }
        // SAFETY: `h` is the search handle just opened.
        unsafe { FindClose(h) };
        let len = data.cFileName.iter().position(|&c| c == 0)?;
        (len > 0).then(|| OsString::from_wide(&data.cFileName[..len]))
    }

    pub(super) fn short_path(path: &Path) -> Option<PathBuf> {
        use windows_sys::Win32::Storage::FileSystem::GetShortPathNameW;
        let long = wide(path);
        let mut buf = vec![0u16; 32_768];
        // SAFETY: both buffers are valid for the lengths given; `long` is NUL-terminated.
        let n = unsafe { GetShortPathNameW(long.as_ptr(), buf.as_mut_ptr(), buf.len() as u32) };
        if n == 0 || n as usize >= buf.len() {
            return None;
        }
        Some(PathBuf::from(OsString::from_wide(&buf[..n as usize])))
    }

    pub(super) fn link_count(f: &File) -> io::Result<u64> {
        // SAFETY: zeroed is a valid out-buffer; the handle is open for the call.
        let mut info: BY_HANDLE_FILE_INFORMATION = unsafe { std::mem::zeroed() };
        if unsafe { GetFileInformationByHandle(f.as_raw_handle(), &mut info) } == 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(u64::from(info.nNumberOfLinks))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn identity_and_links() {
        let tmp = tempfile::tempdir().unwrap();
        let a = tmp.path().join("a.txt");
        let b = tmp.path().join("b.txt");
        let c = tmp.path().join("c.txt");
        std::fs::write(&a, "x").unwrap();
        std::fs::write(&c, "x").unwrap();
        assert_eq!(link_count(&a).unwrap(), 1);
        std::fs::hard_link(&a, &b).unwrap();
        assert_eq!(link_count(&a).unwrap(), 2);
        assert!(same_file(&a, &b).unwrap());
        assert!(!same_file(&a, &c).unwrap());
        for follow in [true, false] {
            assert_eq!(file_id(&a, follow).unwrap(), file_id(&b, follow).unwrap());
            assert_ne!(file_id(&a, follow).unwrap(), file_id(&c, follow).unwrap());
            assert_eq!(
                file_id(tmp.path(), follow).unwrap(),
                file_id(tmp.path(), follow).unwrap()
            );
        }
        assert!(link_count(&tmp.path().join("missing")).is_err());
        assert!(file_id(&tmp.path().join("missing"), true).is_err());
    }

    /// The on-disk name of a folder reached by its 8.3 alias or another case is its long name.
    #[cfg(windows)]
    #[test]
    fn disk_name_is_the_long_name_windows() {
        let tmp = tempfile::tempdir().unwrap();
        let long = tmp.path().join("Fondation Long Folder");
        std::fs::create_dir(&long).unwrap();
        let other_case = tmp.path().join("fondation LONG folder");
        assert_eq!(disk_name(&other_case).unwrap(), "Fondation Long Folder");
        assert_eq!(disk_name(&tmp.path().join("missing")), None);
        assert_eq!(disk_name(&tmp.path().join("Fond*")), None);
        match short_path(&long) {
            Some(short) => {
                assert_ne!(short.file_name(), long.file_name());
                assert_eq!(disk_name(&short).unwrap(), "Fondation Long Folder");
            }
            None => eprintln!("skipped: no 8.3 names on this volume"),
        }
    }

    #[cfg(windows)]
    #[test]
    fn same_name_follows_windows_case_windows() {
        use std::ffi::OsStr;
        assert!(same_name(OsStr::new("Proj"), OsStr::new("PROJ")));
        assert!(same_name(OsStr::new("été"), OsStr::new("ÉTÉ")));
        assert!(!same_name(OsStr::new("kdir"), OsStr::new("\u{212A}dir")));
        assert!(!same_name(OsStr::new("a"), OsStr::new("ab")));
    }

    #[cfg(windows)]
    #[test]
    fn junction_is_named_itself_without_follow() {
        let tmp = tempfile::tempdir().unwrap();
        let target = tmp.path().join("target");
        let link = tmp.path().join("link");
        std::fs::create_dir(&target).unwrap();
        let ok = std::process::Command::new("cmd")
            .arg("/C")
            .arg("mklink")
            .arg("/J")
            .arg(&link)
            .arg(&target)
            .output()
            .unwrap()
            .status
            .success();
        assert!(ok);
        assert_eq!(
            file_id(&link, true).unwrap(),
            file_id(&target, true).unwrap()
        );
        assert_ne!(
            file_id(&link, false).unwrap(),
            file_id(&target, false).unwrap()
        );
        assert_eq!(link_count(&link).unwrap(), 1);
    }
}
