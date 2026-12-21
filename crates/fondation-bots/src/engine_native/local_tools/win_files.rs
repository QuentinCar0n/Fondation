use std::ffi::OsString;
use std::os::windows::fs::{MetadataExt, OpenOptionsExt};
use std::path::{Component, Path, PathBuf};

const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x0400;
const FILE_FLAG_OPEN_REPARSE_POINT: u32 = 0x0020_0000;
const FILE_FLAG_BACKUP_SEMANTICS: u32 = 0x0200_0000;

pub(super) fn is_reparse(meta: &std::fs::Metadata) -> bool {
    meta.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT != 0
}

pub(super) fn link_refused(what: &str) -> String {
    format!(
        "refused: {what} is a symbolic link (pass the resolved path, and no link may be swapped in)"
    )
}

/// Names a refused link or junction plainly; other errors by kind only.
pub(super) fn open_error(path: &Path, e: &std::io::Error, what: &str) -> String {
    if std::fs::symlink_metadata(path).is_ok_and(|m| is_reparse(&m)) {
        return link_refused(what);
    }
    format!("cannot open {what}: {}", e.kind())
}

/// Opens `path` for reading without following a final link or junction (a folder opens
/// too, so the caller can tell it apart from a file).
pub(super) fn open_no_follow(path: &Path) -> std::io::Result<std::fs::File> {
    std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS)
        .open(path)
}

/// The parent folder of `path` and its file name. Every folder from the drive root down is
/// checked: a link or junction is refused, a missing folder is created when `create`.
pub(super) fn checked_parent(path: &Path, create: bool) -> Result<(PathBuf, OsString), String> {
    if !path.is_absolute() {
        return Err("the path must be absolute".into());
    }
    let mut dir = PathBuf::new();
    let mut names: Vec<&std::ffi::OsStr> = Vec::new();
    for c in path.components() {
        match c {
            Component::Prefix(p) => dir.push(p.as_os_str()),
            Component::RootDir => dir.push(c.as_os_str()),
            Component::CurDir => {}
            Component::Normal(n) => names.push(n),
            Component::ParentDir => {
                return Err("the path must be resolved (no ..)".into());
            }
        }
    }
    let file = names.pop().ok_or("the path names no file")?;
    for name in names {
        dir.push(name);
        let what = "a folder of the path";
        let meta = match std::fs::symlink_metadata(&dir) {
            Err(e) if create && e.kind() == std::io::ErrorKind::NotFound => {
                if let Err(e) = std::fs::create_dir(&dir)
                    && e.kind() != std::io::ErrorKind::AlreadyExists
                {
                    return Err(format!("cannot create a folder: {}", e.kind()));
                }
                std::fs::symlink_metadata(&dir)
            }
            other => other,
        }
        .map_err(|e| format!("cannot open {what}: {}", e.kind()))?;
        if is_reparse(&meta) {
            return Err(link_refused(what));
        }
        if !meta.is_dir() {
            return Err(format!(
                "cannot open {what}: {}",
                std::io::ErrorKind::NotADirectory
            ));
        }
    }
    Ok((dir, file.to_os_string()))
}

pub(super) fn set_read_only(path: &Path, read_only: bool) -> std::io::Result<()> {
    let mut perms = std::fs::metadata(path)?.permissions();
    perms.set_readonly(read_only);
    std::fs::set_permissions(path, perms)
}

/// Renames `tmp` over `target`. A read-only target cannot be replaced: its attribute is
/// cleared first, and put back if the rename fails.
pub(super) fn replace(tmp: &Path, target: &Path, read_only: bool) -> std::io::Result<()> {
    if read_only {
        set_read_only(target, false)?;
    }
    let renamed = std::fs::rename(tmp, target);
    if renamed.is_err() && read_only {
        let _ = set_read_only(target, true);
    }
    renamed
}
