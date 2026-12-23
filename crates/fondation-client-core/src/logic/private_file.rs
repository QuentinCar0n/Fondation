//! A small file of the app with data of the user: health, widgets.

use std::io::Write;
use std::path::Path;

/// Whole or not at all; only the user of the device may read it. A failure is logged without the
/// path.
pub(crate) fn write(file: &Path, text: &str) -> bool {
    let part = file.with_extension("part");
    let _ = std::fs::remove_file(&part);
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    let done = options
        .open(&part)
        .and_then(|mut f| f.write_all(text.as_bytes()))
        .and_then(|()| std::fs::rename(&part, file));
    if let Err(e) = &done {
        tracing::warn!("a file of the app was not kept: {}", e.kind());
    }
    done.is_ok()
}
