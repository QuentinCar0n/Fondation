//! File identity and hard link count.
//!
//! Unix reads `st_dev`/`st_ino` and `st_nlink` from `stat` or `lstat`. Windows reads the
//! volume serial number and the 128-bit file id (`GetFileInformationByHandleEx` with
//! `FileIdInfo`): the 64-bit file index of `GetFileInformationByHandle` is not unique on ReFS,
//! which a Dev Drive uses. Where the system gives no 128-bit id, the 64-bit index is used and
//! the identity says so ([`FileId::is_exact`]). `nNumberOfLinks` comes from
//! `GetFileInformationByHandle`; a handle that must not follow a link is opened with
//! `FILE_FLAG_OPEN_REPARSE_POINT`.

use std::io;
use std::path::Path;

/// The identity of a file system object, comparable with `==`. On Windows it holds the object
/// open (no access right, sharing read, write and delete), so that its id cannot go to
/// another object while it is compared; keep it no longer than needed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FileId(Inner);

#[cfg(unix)]
type Inner = (u64, u64);
#[cfg(windows)]
type Inner = win::Id;

impl FileId {
    /// True when the identity is the system's full one: always on Unix; on Windows the 128-bit
    /// file id. False for the 64-bit index fallback, which a caller deciding access should
    /// back with a name check.
    pub fn is_exact(&self) -> bool {
        #[cfg(unix)]
        {
            true
        }
        #[cfg(windows)]
        {
            self.0.exact
        }
    }
}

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
        win::identity(win::open_meta(path, follow_links)?).map(FileId)
    }
}

/// Whether `a` and `b` name the same file system object (links followed).
pub fn same_file(a: &Path, b: &Path) -> io::Result<bool> {
    #[cfg(unix)]
    {
        same_file::is_same_file(a, b)
    }
    #[cfg(windows)]
    {
        Ok(file_id(a, true)? == file_id(b, true)?)
    }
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

/// Whether the folder `dir` tells names apart by case (`fsutil file setCaseSensitiveInfo`,
/// read with `FileCaseSensitiveInfo`). False when it cannot be read.
#[cfg(windows)]
pub fn is_case_sensitive_dir(dir: &Path) -> bool {
    win::open_meta(dir, true).is_ok_and(|f| win::case_sensitive(&f))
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

    /// Volume serial number and file id, plus the handle that keeps the object alive.
    #[derive(Debug, Clone)]
    pub(crate) struct Id {
        volume: u64,
        id: [u8; 16],
        pub(super) exact: bool,
        _held: std::sync::Arc<File>,
    }

    impl PartialEq for Id {
        fn eq(&self, other: &Self) -> bool {
            (self.volume, self.id, self.exact) == (other.volume, other.id, other.exact)
        }
    }

    impl Eq for Id {}

    /// The 128-bit id from `FileIdInfo` when the system gives a non-zero one, else the 64-bit
    /// index of `GetFileInformationByHandle` (marked not exact).
    pub(super) fn identity(f: File) -> io::Result<Id> {
        use windows_sys::Win32::Storage::FileSystem::{
            FILE_ID_INFO, FileIdInfo, GetFileInformationByHandleEx,
        };
        // SAFETY: zeroed is a valid out-buffer of the size given; the handle is open.
        let mut info: FILE_ID_INFO = unsafe { std::mem::zeroed() };
        let ok = unsafe {
            GetFileInformationByHandleEx(
                f.as_raw_handle(),
                FileIdInfo,
                (&raw mut info).cast(),
                std::mem::size_of::<FILE_ID_INFO>() as u32,
            )
        } != 0;
        let (volume, id, exact) = if ok && info.FileId.Identifier != [0u8; 16] {
            (info.VolumeSerialNumber, info.FileId.Identifier, true)
        } else {
            let b = by_handle(&f)?;
            let index = (u64::from(b.nFileIndexHigh) << 32) | u64::from(b.nFileIndexLow);
            let mut id = [0u8; 16];
            id[..8].copy_from_slice(&index.to_le_bytes());
            (u64::from(b.dwVolumeSerialNumber), id, false)
        };
        Ok(Id {
            volume,
            id,
            exact,
            _held: std::sync::Arc::new(f),
        })
    }

    pub(super) fn case_sensitive(f: &File) -> bool {
        use windows_sys::Win32::Storage::FileSystem::{
            FILE_CASE_SENSITIVE_INFO, FileCaseSensitiveInfo, GetFileInformationByHandleEx,
        };
        // SAFETY: zeroed is a valid out-buffer of the size given; the handle is open.
        let mut info: FILE_CASE_SENSITIVE_INFO = unsafe { std::mem::zeroed() };
        let ok = unsafe {
            GetFileInformationByHandleEx(
                f.as_raw_handle(),
                FileCaseSensitiveInfo,
                (&raw mut info).cast(),
                std::mem::size_of::<FILE_CASE_SENSITIVE_INFO>() as u32,
            )
        } != 0;
        use windows_sys::Win32::System::SystemServices::FILE_CS_FLAG_CASE_SENSITIVE_DIR;
        ok && info.Flags & FILE_CS_FLAG_CASE_SENSITIVE_DIR != 0
    }

    fn by_handle(f: &File) -> io::Result<BY_HANDLE_FILE_INFORMATION> {
        // SAFETY: zeroed is a valid out-buffer; the handle is open for the call.
        let mut info: BY_HANDLE_FILE_INFORMATION = unsafe { std::mem::zeroed() };
        if unsafe { GetFileInformationByHandle(f.as_raw_handle(), &mut info) } == 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(info)
    }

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
        Ok(u64::from(by_handle(f)?.nNumberOfLinks))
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
        // NTFS (and ReFS) give the 128-bit id; Unix identities are always exact.
        assert!(file_id(&a, true).unwrap().is_exact());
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
    fn case_sensitive_folder_is_seen_windows() {
        let tmp = tempfile::tempdir().unwrap();
        let cs = tmp.path().join("cs");
        std::fs::create_dir(&cs).unwrap();
        assert!(!is_case_sensitive_dir(&cs));
        let _ = std::process::Command::new("fsutil")
            .args(["file", "setCaseSensitiveInfo"])
            .arg(&cs)
            .arg("enable")
            .output();
        if !std::fs::create_dir(cs.join("a"))
            .is_ok_and(|()| std::fs::create_dir(cs.join("A")).is_ok())
        {
            eprintln!("skipped: no case-sensitive folder here (fsutil setCaseSensitiveInfo)");
            return;
        }
        assert!(is_case_sensitive_dir(&cs));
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
