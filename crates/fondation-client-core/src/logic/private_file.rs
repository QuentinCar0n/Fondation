//! Files of the app with data of the user: only that user may read them.

use std::io::Write;
use std::path::Path;

/// Makes a folder of the app, closed to the other users of the computer. On Windows the folder
/// of the profile is closed already.
pub(crate) fn folder(dir: &Path) -> std::io::Result<()> {
    std::fs::create_dir_all(dir)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        // The folder of another user is left as it is.
        let _ = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700));
    }
    Ok(())
}

/// A new file, replacing one of this name.
pub(crate) fn write_bytes(file: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let _ = std::fs::remove_file(file);
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    options.open(file)?.write_all(bytes)
}

/// Whole or not at all.
pub(crate) fn replace(file: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let part = file.with_extension("part");
    write_bytes(&part, bytes).and_then(|()| std::fs::rename(&part, file))
}

/// `replace`. A failure is logged without the path.
pub(crate) fn write(file: &Path, text: &str) -> bool {
    let done = replace(file, text.as_bytes());
    if let Err(e) = &done {
        tracing::warn!("a file of the app was not kept: {}", e.kind());
    }
    done.is_ok()
}
