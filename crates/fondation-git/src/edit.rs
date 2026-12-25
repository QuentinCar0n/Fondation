//! Saves from the file editor of the apps.
//!
//! `GitService::read_file` gives an app at most the first [`READ_LIMIT`] bytes of a file, as text.
//! An app that saves this back would cut the file, or replace what is not UTF-8. The request does
//! not say what the app had loaded, so the file on disk decides: one that could not be loaded
//! whole is never written over, whatever the version of the app.

use std::{fs, io::ErrorKind, path::Path};

use crate::GitError;

/// Most bytes of a file an app gets to show or edit.
pub(crate) const READ_LIMIT: usize = 512 * 1024;

/// A file with a zero byte near its start is shown as binary, without its content.
pub(crate) fn is_binary(bytes: &[u8]) -> bool {
    bytes.iter().take(1024).any(|&b| b == 0)
}

/// Refuses a save over a file the app could not have loaded whole. A new file is fine.
pub(crate) fn check_loaded_whole(path: &Path) -> Result<(), GitError> {
    let size = match fs::metadata(path) {
        Ok(m) => m.len(),
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(()),
        Err(e) => return Err(e.into()),
    };
    if size > READ_LIMIT as u64 {
        return Err(GitError::Conflict(
            "This file is too large to edit here. It was not changed.".into(),
        ));
    }
    let bytes = fs::read(path)?;
    if is_binary(&bytes) || std::str::from_utf8(&bytes).is_err() {
        return Err(GitError::Conflict(
            "This file is not UTF-8 text. It was not changed.".into(),
        ));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::READ_LIMIT;
    use crate::GitService;
    use std::fs;

    /// What an app does: it loads the file, the person adds a word, it saves all the text it has.
    fn edit(bytes: &[u8]) -> (Result<(), String>, Vec<u8>) {
        let dir = tempfile::tempdir().unwrap();
        let svc = GitService::default();
        fs::write(dir.path().join("f"), bytes).unwrap();
        let shown = svc.read_file(dir.path(), "f").unwrap();
        let saved = svc
            .write_file(dir.path(), "f", &format!("{}!", shown.content))
            .map_err(|e| e.to_string());
        (saved, fs::read(dir.path().join("f")).unwrap())
    }

    #[test]
    fn a_file_that_was_loaded_in_part_is_never_cut_by_a_save() {
        let long = vec![b'a'; READ_LIMIT + 1];
        let (saved, on_disk) = edit(&long);
        assert_eq!(on_disk.len(), long.len(), "the end of the file is gone");
        assert!(on_disk == long, "the file changed");
        assert_eq!(
            saved.unwrap_err(),
            "This file is too large to edit here. It was not changed."
        );
    }

    #[test]
    fn a_file_that_is_not_utf8_is_never_rewritten_by_a_save() {
        for bytes in [&b"caf\xe9 cr\xe8me"[..], b"a\0b"] {
            let (saved, on_disk) = edit(bytes);
            assert_eq!(on_disk, bytes);
            assert_eq!(
                saved.unwrap_err(),
                "This file is not UTF-8 text. It was not changed."
            );
        }
    }

    #[test]
    fn a_file_loaded_whole_and_a_new_file_are_saved() {
        let whole = vec![b'a'; READ_LIMIT];
        let (saved, on_disk) = edit(&whole);
        assert_eq!(saved, Ok(()));
        assert_eq!(on_disk.len(), READ_LIMIT + 1);
        assert_eq!(edit("caf\u{e9}\r\n".as_bytes()).0, Ok(()));
        let dir = tempfile::tempdir().unwrap();
        let svc = GitService::default();
        svc.write_file(dir.path(), "plans/new.md", "text").unwrap();
        assert_eq!(fs::read(dir.path().join("plans/new.md")).unwrap(), b"text");
    }
}
