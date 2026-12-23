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

/// Makes a file that exists private: `Ok(false)` when it was already. Permissions that cannot be
/// read count as not private, and an error means it may still be readable by others.
pub fn tighten(path: &Path) -> io::Result<bool> {
    if is_private(path).unwrap_or(false) {
        return Ok(false);
    }
    restrict(path).map(|()| true)
}

/// Windows: [`write_private`] for a file that must not exist yet (`AlreadyExists` otherwise). It
/// appears complete and private.
#[cfg(windows)]
pub fn create_private(path: &Path, bytes: &[u8]) -> io::Result<()> {
    os::create_private(path, bytes)
}

/// Windows: the owner of `path` when it is another ordinary account, which can have put it there
/// or give itself any right on it. `None` for the user, and for SYSTEM, the Administrators group
/// (the owner of what an elevated program of the user creates) and the services of Windows.
#[cfg(windows)]
pub fn foreign_owner(path: &Path) -> io::Result<Option<String>> {
    Ok(os::others_on(path)?
        .owner
        .map(|sid| os::Others::names(&[sid])))
}

/// Windows: who else reaches an existing data folder, in sentences for the user.
#[cfg(windows)]
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FolderAccess {
    /// Nobody but the user (and those who reach every file: administrators, the system).
    Private,
    /// Others can read it: what was found, and what to do.
    Readable(String),
    /// Others can change it, or it belongs to another account: a daemon must not start on it.
    Writable(String),
}

/// Windows: [`FolderAccess`] of the existing folder `dir`.
#[cfg(windows)]
pub fn folder_access(dir: &Path) -> io::Result<FolderAccess> {
    let shown = crate::paths::shown(dir);
    // The owner such a volume gives is Everyone, and no command can change it.
    if os::keeps_permissions(dir).is_ok_and(|keeps| !keeps) {
        return Ok(FolderAccess::Writable(needs_ntfs(dir)));
    }
    let others = os::others_on(dir)?;
    if others.owner.is_none() && others.write.is_empty() && others.read.is_empty() {
        return Ok(FolderAccess::Private);
    }
    let me = os::current_account()?.name;
    let remove: String = others
        .sid_texts()
        .iter()
        .map(|s| format!(" /remove:g \"*{s}\""))
        .collect();
    let quoted = shown.trim_end_matches('\\');
    let icacls = format!("icacls \"{quoted}\" /inheritance:r /grant:r \"{me}:(OI)(CI)F\"{remove}");
    if let Some(owner) = &others.owner {
        let name = os::Others::names(std::slice::from_ref(owner));
        let gone = if name.starts_with("S-1-") {
            ", an account this PC no longer knows"
        } else {
            ""
        };
        return Ok(FolderAccess::Writable(format!(
            "the data folder {shown} belongs to another account ({name}{gone}), which can read and replace the API token and the keys in it. Use another folder (--data-dir), or, if what is in this one is yours, take it back from an administrator terminal with these two commands:\n  takeown /F \"{quoted}\" /R\n  {icacls}"
        )));
    }
    let way_out =
        format!("Use another folder (--data-dir), or make this one yours alone: {icacls}");
    Ok(if others.write.is_empty() {
        FolderAccess::Readable(format!(
            "other accounts of this PC can read the data folder {shown} ({}): the conversations in it are not private. {way_out}",
            os::Others::names(&others.read)
        ))
    } else {
        FolderAccess::Writable(format!(
            "other accounts of this PC can write to the data folder {shown} ({}) and so read or replace the API token and the keys in it. {way_out}",
            os::Others::names(&others.write)
        ))
    })
}

/// Windows: whether the volume of `path` (which may not exist yet) keeps the permissions of its
/// files: NTFS and ReFS do, FAT and exFAT do not.
#[cfg(windows)]
pub fn keeps_permissions(path: &Path) -> io::Result<bool> {
    os::keeps_permissions(path)
}

/// Windows: why the data folder `dir` cannot be on a volume without permissions.
#[cfg(windows)]
pub fn needs_ntfs(dir: &Path) -> String {
    format!(
        "the data folder {} is on a volume that keeps no permissions (FAT or exFAT): every account of this PC can read and replace the API token and the keys in it. Use a folder on an NTFS drive (--data-dir)",
        crate::paths::shown(dir)
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(windows)]
    use crate::test_support::{OnCi, skip};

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
            skip(OnCi::Has, "this account may not make a symlink");
            return;
        }
        assert!(write_private(&link, b"x").is_err());
        assert_eq!(std::fs::read(&target).unwrap(), b"keep");
    }

    #[test]
    fn tighten_makes_an_existing_file_private_once() {
        let tmp = tempfile::tempdir().unwrap();
        let f = tmp.path().join("old");
        std::fs::write(&f, b"x").unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&f, std::fs::Permissions::from_mode(0o644)).unwrap();
        }
        assert!(tighten(&f).unwrap());
        assert!(is_private(&f).unwrap());
        assert!(!tighten(&f).unwrap());
        // Permissions that cannot be read are not "private".
        assert!(tighten(&tmp.path().join("missing")).is_err());
    }

    #[cfg(windows)]
    #[test]
    fn create_private_is_private_and_never_replaces_windows() {
        let tmp = tempfile::tempdir().unwrap();
        let f = tmp.path().join("api-token");
        create_private(&f, b"abc").unwrap();
        assert!(is_private(&f).unwrap());
        let e = create_private(&f, b"other").unwrap_err();
        assert_eq!(e.kind(), io::ErrorKind::AlreadyExists, "{e}");
        assert_eq!(std::fs::read(&f).unwrap(), b"abc");
        assert_eq!(std::fs::read_dir(tmp.path()).unwrap().count(), 1);
    }

    /// What other accounts may do with a folder, from its DACL: nothing, read, or write (also when
    /// only the files made in it get the right, as below `C:\`).
    #[cfg(windows)]
    #[test]
    fn folder_access_tells_readers_from_writers_windows() {
        let tmp = tempfile::tempdir().unwrap();
        let d = tmp.path().join("Zoé data");
        ensure_private_dir(&d).unwrap();
        assert_eq!(folder_access(&d).unwrap(), FolderAccess::Private);
        let set = |sddl: &str| crate::windows::set_sddl(&d, sddl);
        // System and Administrators: every file is theirs anyway.
        set("D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICIIO;FA;;;CO)");
        assert_eq!(folder_access(&d).unwrap(), FolderAccess::Private);
        set("D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1200a9;;;BU)");
        let FolderAccess::Readable(text) = folder_access(&d).unwrap() else {
            panic!("readable by Users");
        };
        assert!(
            text.contains("--data-dir") && text.contains("*S-1-5-32-545"),
            "{text}"
        );
        // As a folder made below `C:\`: Users read, Authenticated Users modify, one of the two
        // forms being inherit-only.
        for write in [
            "(A;OICI;0x1301bf;;;AU)",
            "(A;OICIIO;0x1301bf;;;AU)",
            "(A;CI;0x4;;;BU)",
        ] {
            set(&format!(
                "D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1200a9;;;WD){write}"
            ));
            let got = folder_access(&d).unwrap();
            assert!(matches!(got, FolderAccess::Writable(_)), "{write}: {got:?}");
        }
        // The command of the message makes the folder and the files already in it private.
        std::fs::write(d.join("api-token"), "planted").unwrap();
        let FolderAccess::Writable(text) = folder_access(&d).unwrap() else {
            unreachable!()
        };
        let icacls = &text[text.find("icacls").unwrap()..];
        let status = {
            use std::os::windows::process::CommandExt;
            std::process::Command::new("cmd.exe")
                .raw_arg(format!("/s /c \"{icacls}\""))
                .stdout(std::process::Stdio::null())
                .status()
                .unwrap()
        };
        assert!(status.success(), "{icacls}");
        assert_eq!(folder_access(&d).unwrap(), FolderAccess::Private);
        assert_eq!(
            folder_access(&d.join("api-token")).unwrap(),
            FolderAccess::Private
        );
    }

    /// A file another account owns, or one of the user (an elevated program's belong to the
    /// Administrators group).
    #[cfg(windows)]
    #[test]
    fn a_foreign_owner_is_named_windows() {
        let tmp = tempfile::tempdir().unwrap();
        let f = tmp.path().join("api-token");
        std::fs::write(&f, b"x").unwrap();
        assert_eq!(foreign_owner(&f).unwrap(), None);
        // Only an administrator may give a file away: Guests (S-1-5-32-546).
        let set = std::process::Command::new("icacls")
            .arg(&f)
            .args(["/setowner", "*S-1-5-32-546"])
            .output()
            .unwrap();
        if !set.status.success() {
            skip(OnCi::Has, "this account may not give a file away");
            return;
        }
        assert!(foreign_owner(&f).unwrap().is_some());
        let got = folder_access(&f).unwrap();
        let FolderAccess::Writable(text) = got else {
            panic!("{got:?}");
        };
        assert!(text.contains("belongs to"), "{text}");
        // The way to keep what is in it: the owner first, then the permissions.
        let takeown = text.find(&format!("takeown /F \"{}\" /R\n", f.display()));
        let icacls = text.find(&format!("icacls \"{}\" /inheritance:r", f.display()));
        assert!(takeown.is_some() && takeown < icacls, "{text}");
        assert!(!text.contains("no longer knows"), "{text}");
        // An owner whose account was deleted has no name left.
        let set = std::process::Command::new("icacls")
            .arg(&f)
            .args(["/setowner", "*S-1-5-21-1-2-3-1001"])
            .output()
            .unwrap();
        if set.status.success() {
            let got = format!("{:?}", folder_access(&f).unwrap());
            assert!(
                got.contains("(S-1-5-21-1-2-3-1001, an account this PC no longer knows)"),
                "{got}"
            );
        }
    }

    /// NTFS here. `FONDATION_TEST_FAT_DIR` names a folder of a FAT or exFAT volume, which no
    /// machine of the CI has: its files belong to Everyone, whatever `icacls` is told.
    #[cfg(windows)]
    #[test]
    fn a_volume_without_permissions_needs_ntfs_windows() {
        let tmp = tempfile::tempdir().unwrap();
        assert!(keeps_permissions(&tmp.path().join("not made yet")).unwrap());
        let Some(fat) = std::env::var_os("FONDATION_TEST_FAT_DIR") else {
            return skip(OnCi::MayLack, "no FAT or exFAT volume");
        };
        let fat = std::path::PathBuf::from(fat);
        assert!(!keeps_permissions(&fat).unwrap());
        assert!(foreign_owner(&fat).unwrap().is_some());
        let FolderAccess::Writable(text) = folder_access(&fat).unwrap() else {
            panic!("a FAT folder is not private");
        };
        assert!(text.contains("NTFS") && !text.contains("icacls"), "{text}");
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
