//! File identity and hard link count.
//!
//! Unix reads `st_dev`/`st_ino` and `st_nlink` from `stat` or `lstat`. Windows reads the
//! volume serial number and the 128-bit file id (`GetFileInformationByHandleEx` with
//! `FileIdInfo`): the 64-bit file index of `GetFileInformationByHandle` is not unique on ReFS,
//! which a Dev Drive uses. Where the system gives no 128-bit id, the 64-bit index is used, and
//! two equal ones are only maybe the same file (`FileId::same`). `nNumberOfLinks` comes from
//! `GetFileInformationByHandle`; a handle that must not follow a link is opened with
//! `FILE_FLAG_OPEN_REPARSE_POINT`. A path such as `C:` or `C:x` is refused: Windows opens it
//! from the current folder of that drive, not from its root.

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

/// How two identities compare on Windows ([`FileId::same`]).
#[cfg(windows)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Same {
    /// The same object: equal 128-bit ids on one volume.
    Yes,
    /// Equal 64-bit indexes, and at least one side has no 128-bit id: maybe two objects. A
    /// caller deciding access must neither let anything in nor free anything on it alone.
    Maybe,
    No,
}

#[cfg(windows)]
impl FileId {
    /// Compares two identities and says how sure the answer is. `==` holds when both sides
    /// have the same kind of id and it is equal.
    pub fn same(&self, other: &Self) -> Same {
        self.0.key.same(&other.0.key)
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

/// Whether `a` and `b` name the same file system object (links followed). On
/// Unix nothing is opened: closing any descriptor of a file drops this process's POSIX locks on
/// it (`daemon.lock`).
pub fn same_file(a: &Path, b: &Path) -> io::Result<bool> {
    Ok(file_id(a, true)? == file_id(b, true)?)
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
/// read with `FileCaseSensitiveInfo`). An error when the folder is missing or its file system
/// does not say (FAT, some network shares).
#[cfg(windows)]
pub fn is_case_sensitive_dir(dir: &Path) -> io::Result<bool> {
    win::case_sensitive(&win::open_meta(dir, true)?)
}

/// Whether `path` itself (a final link is not followed) is a file, a folder or a link on a
/// disk (`GetFileType`): false for a device such as `NUL`, an error when nothing opens.
#[cfg(windows)]
pub fn is_on_disk(path: &Path) -> io::Result<bool> {
    use std::os::windows::io::AsRawHandle;
    use windows_sys::Win32::Storage::FileSystem::{FILE_TYPE_DISK, GetFileType};
    let f = win::open_meta(path, false)?;
    // SAFETY: the handle is open for the call.
    Ok(unsafe { GetFileType(f.as_raw_handle()) } == FILE_TYPE_DISK)
}

/// The 8.3 form of an existing path (`GetShortPathNameW`), or `None` when the volume gives no
/// shorter one.
#[cfg(windows)]
pub fn short_path(path: &Path) -> Option<std::path::PathBuf> {
    let short = win::short_path(path)?;
    (short != path).then_some(short)
}

/// Whether an existing `path` is a symlink itself: not a junction, nor another reparse point.
#[cfg(windows)]
pub(crate) fn is_symlink(path: &Path) -> bool {
    use windows_sys::Win32::System::SystemServices::IO_REPARSE_TAG_SYMLINK;
    win::find(path).is_some_and(|d| d.dwReserved0 == IO_REPARSE_TAG_SYMLINK)
}

#[cfg(windows)]
mod win {
    use std::ffi::OsString;
    use std::fs::File;
    use std::io;
    use std::os::windows::ffi::OsStringExt;
    use std::os::windows::fs::OpenOptionsExt;
    use std::os::windows::io::AsRawHandle;
    use std::path::{Component, Path, PathBuf};
    use windows_sys::Win32::Storage::FileSystem::{
        BY_HANDLE_FILE_INFORMATION, FILE_FLAG_BACKUP_SEMANTICS, FILE_FLAG_OPEN_REPARSE_POINT,
        GetFileInformationByHandle, WIN32_FIND_DATAW,
    };

    use super::Same;

    /// What the system answered about one object, without the ids that mean "none".
    #[derive(Debug, Clone, Copy)]
    pub(super) struct Key {
        /// `FILE_ID_INFO`: the 64-bit volume serial number and the 128-bit file id.
        full: Option<(u64, [u8; 16])>,
        /// `GetFileInformationByHandle`: the 32-bit volume serial number and the file index.
        index: Option<(u32, u64)>,
    }

    impl Key {
        /// The identity made of the two answers (`None`: the call failed). An id of zeros or of
        /// ones only is what a file system without ids gives for every file: it counts as no
        /// answer. `None` when nothing is left.
        pub(super) fn from_answers(
            full: Option<(u64, [u8; 16])>,
            index: Option<(u32, u64)>,
        ) -> Option<Self> {
            let full = full.filter(|(_, id)| *id != [0; 16] && *id != [0xff; 16]);
            let index = index.filter(|(_, i)| *i != 0 && *i != u64::MAX);
            (full.is_some() || index.is_some()).then_some(Self { full, index })
        }

        pub(super) fn same(&self, other: &Self) -> Same {
            if let (Some(a), Some(b)) = (self.full, other.full) {
                return if a == b { Same::Yes } else { Same::No };
            }
            match (self.index, other.index) {
                (Some(a), Some(b)) if a == b => Same::Maybe,
                _ => Same::No,
            }
        }
    }

    impl PartialEq for Key {
        fn eq(&self, other: &Self) -> bool {
            match (self.full, other.full) {
                (Some(a), Some(b)) => a == b,
                (None, None) => self.index == other.index,
                _ => false,
            }
        }
    }

    impl Eq for Key {}

    /// An object's identity, plus the handle that keeps the object alive.
    #[derive(Debug, Clone)]
    pub(crate) struct Id {
        pub(super) key: Key,
        _held: std::sync::Arc<File>,
    }

    impl PartialEq for Id {
        fn eq(&self, other: &Self) -> bool {
            self.key == other.key
        }
    }

    impl Eq for Id {}

    /// Asks the system for both ids of `f` ([`Key::from_answers`] chooses).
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
        let full = ok.then_some((info.VolumeSerialNumber, info.FileId.Identifier));
        let index = by_handle(&f).map(|b| {
            let index = (u64::from(b.nFileIndexHigh) << 32) | u64::from(b.nFileIndexLow);
            (b.dwVolumeSerialNumber, index)
        });
        match Key::from_answers(full, index.as_ref().ok().copied()) {
            Some(key) => Ok(Id {
                key,
                _held: std::sync::Arc::new(f),
            }),
            None => Err(index
                .err()
                .unwrap_or_else(|| io::Error::other("the file system gives no file id"))),
        }
    }

    pub(super) fn case_sensitive(f: &File) -> io::Result<bool> {
        use windows_sys::Win32::Storage::FileSystem::{
            FILE_CASE_SENSITIVE_INFO, FileCaseSensitiveInfo, GetFileInformationByHandleEx,
        };
        use windows_sys::Win32::System::SystemServices::FILE_CS_FLAG_CASE_SENSITIVE_DIR;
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
        if !ok {
            return Err(io::Error::last_os_error());
        }
        Ok(info.Flags & FILE_CS_FLAG_CASE_SENSITIVE_DIR != 0)
    }

    fn by_handle(f: &File) -> io::Result<BY_HANDLE_FILE_INFORMATION> {
        // SAFETY: zeroed is a valid out-buffer; the handle is open for the call.
        let mut info: BY_HANDLE_FILE_INFORMATION = unsafe { std::mem::zeroed() };
        if unsafe { GetFileInformationByHandle(f.as_raw_handle(), &mut info) } == 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(info)
    }

    /// `C:` or `C:x`: a drive without its root, which Windows opens from the current folder of
    /// that drive.
    fn is_drive_relative(path: &Path) -> bool {
        matches!(path.components().next(), Some(Component::Prefix(_))) && !path.has_root()
    }

    /// A handle for reading metadata only: no access right, folders allowed. Every identity
    /// goes through here, so none is read from a path without its root.
    pub(super) fn open_meta(path: &Path, follow_links: bool) -> io::Result<File> {
        if is_drive_relative(path) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "the path names a drive without its root",
            ));
        }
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

    /// The folder's entry for `path`. For a reparse point, `dwReserved0` is its tag.
    pub(super) fn find(path: &Path) -> Option<WIN32_FIND_DATAW> {
        use windows_sys::Win32::Foundation::INVALID_HANDLE_VALUE;
        use windows_sys::Win32::Storage::FileSystem::{FindClose, FindFirstFileW};
        let name = wide(path);
        // SAFETY: zeroed is a valid out-buffer; `name` is NUL-terminated and outlives the call.
        let mut data: WIN32_FIND_DATAW = unsafe { std::mem::zeroed() };
        let h = unsafe { FindFirstFileW(name.as_ptr(), &mut data) };
        if h == INVALID_HANDLE_VALUE {
            return None;
        }
        // SAFETY: `h` is the search handle just opened.
        unsafe { FindClose(h) };
        Some(data)
    }

    pub(super) fn find_name(path: &Path) -> Option<OsString> {
        let data = find(path)?;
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
    #[cfg(windows)]
    use crate::test_support::{OnCi, skip};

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
        // NTFS and ReFS give the 128-bit id.
        #[cfg(windows)]
        {
            let id = |p: &Path| file_id(p, true).unwrap();
            assert_eq!(id(&a).same(&id(&b)), Same::Yes);
            assert_eq!(id(&a).same(&id(&c)), Same::No);
        }
        assert!(link_count(&tmp.path().join("missing")).is_err());
        assert!(file_id(&tmp.path().join("missing"), true).is_err());
    }

    /// The choice of the identity from the system's two answers, and how sure a comparison is.
    #[cfg(windows)]
    #[test]
    fn the_identity_says_how_sure_it_is_windows() {
        use win::Key;
        let id = |low: u8, high: u8| {
            let mut id = [0u8; 16];
            (id[0], id[15]) = (low, high);
            id
        };
        let key = |full, index| Key::from_answers(full, index).unwrap();
        // Exact ids decide alone: on ReFS two folders can share a 64-bit index.
        let a = key(Some((7, id(1, 1))), Some((7, 5)));
        let b = key(Some((7, id(1, 2))), Some((7, 5)));
        assert_eq!(a.same(&a), Same::Yes);
        assert_eq!(a.same(&b), Same::No);
        assert!(a == a && a != b);
        // The same id on another volume, also when only the high half of the serial differs.
        assert_eq!(a.same(&key(Some((7 | 1 << 32, id(1, 1))), None)), Same::No);
        // Without the index, an exact id is still exact.
        assert_eq!(a.same(&key(Some((7, id(1, 1))), None)), Same::Yes);
        // The 64-bit index only, on both sides or on one: maybe, never yes.
        let low = key(None, Some((7, 5)));
        assert_eq!(low.same(&low), Same::Maybe);
        assert!(low == low);
        for (x, y) in [(&a, &low), (&low, &a)] {
            assert_eq!(x.same(y), Same::Maybe);
            assert!(x != y);
        }
        assert_eq!(low.same(&key(None, Some((7, 6)))), Same::No);
        assert_eq!(low.same(&key(None, Some((8, 5)))), Same::No);
        assert_eq!(low.same(&key(Some((7, id(1, 1))), None)), Same::No);
        // Zeros or ones only are no id: the other answer is used, or there is no identity.
        for none in [[0u8; 16], [0xff; 16]] {
            let k = key(Some((7, none)), Some((7, 5)));
            assert_eq!(k.same(&k), Same::Maybe);
            assert!(Key::from_answers(Some((7, none)), None).is_none());
            assert!(Key::from_answers(Some((7, none)), Some((7, 0))).is_none());
        }
        assert!(Key::from_answers(None, Some((7, 0))).is_none());
        assert!(Key::from_answers(None, Some((7, u64::MAX))).is_none());
        assert!(Key::from_answers(None, None).is_none());
    }

    /// `C:` is the current folder of the drive for Windows: it has no identity here, nor has
    /// `C:x`. The drive's root and a plain relative path have one.
    #[cfg(windows)]
    #[test]
    fn a_drive_without_its_root_has_no_identity_windows() {
        let cwd = std::env::current_dir().unwrap();
        let drive = &cwd.to_str().unwrap()[..2];
        assert!(std::fs::metadata(drive).is_ok(), "Windows opens {drive}");
        for raw in [drive.to_string(), format!("{drive}src")] {
            let path = Path::new(&raw);
            assert!(file_id(path, true).is_err(), "{raw}");
            assert!(file_id(path, false).is_err(), "{raw}");
            assert!(link_count(path).is_err(), "{raw}");
            assert!(is_on_disk(path).is_err(), "{raw}");
            assert!(is_case_sensitive_dir(path).is_err(), "{raw}");
            assert!(same_file(path, &cwd).is_err(), "{raw}");
        }
        assert!(file_id(Path::new(&format!(r"{drive}\")), true).is_ok());
        assert!(same_file(Path::new("src"), &cwd.join("src")).unwrap());
    }

    /// A device is not on disk, whatever folder its name is written in.
    #[cfg(windows)]
    #[test]
    fn a_device_is_not_on_disk_windows() {
        let tmp = tempfile::tempdir().unwrap();
        let file = tmp.path().join("a.txt");
        std::fs::write(&file, "x").unwrap();
        assert!(is_on_disk(&file).unwrap());
        assert!(is_on_disk(tmp.path()).unwrap());
        assert!(is_on_disk(&tmp.path().join("missing")).is_err());
        assert!(!is_on_disk(&tmp.path().join("nul")).unwrap());
        assert!(!is_on_disk(Path::new("NUL")).unwrap());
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
            None => skip(OnCi::Has, "no 8.3 names on this volume"),
        }
    }

    #[cfg(windows)]
    #[test]
    fn case_sensitive_folder_is_seen_windows() {
        let tmp = tempfile::tempdir().unwrap();
        let cs = tmp.path().join("cs");
        std::fs::create_dir(&cs).unwrap();
        assert!(!is_case_sensitive_dir(&cs).unwrap());
        assert!(is_case_sensitive_dir(&tmp.path().join("missing")).is_err());
        let _ = std::process::Command::new("fsutil")
            .args(["file", "setCaseSensitiveInfo"])
            .arg(&cs)
            .arg("enable")
            .output();
        if !std::fs::create_dir(cs.join("a"))
            .is_ok_and(|()| std::fs::create_dir(cs.join("A")).is_ok())
        {
            // Windows sets the flag only where the Linux subsystem is on.
            skip(
                OnCi::MayLack,
                "no case-sensitive folder here (fsutil setCaseSensitiveInfo)",
            );
            return;
        }
        assert!(is_case_sensitive_dir(&cs).unwrap());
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
