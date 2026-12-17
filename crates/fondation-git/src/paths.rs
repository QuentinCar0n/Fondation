//! Paths of the project file routes (list, read, write), kept inside the project root.

use std::fs;
use std::path::{Component, Path, PathBuf};

use crate::GitError;

/// Safely resolves a relative path inside `root`: no `..` escape, and no symbolic link that
/// leads out of the project. The lexical check alone let a link inside the project
/// (`docs -> /Users/me`) read or write any file through these routes.
pub fn resolve_safe_path(root: &Path, rel: &str) -> Result<PathBuf, GitError> {
    let clean_rel = rel.trim_start_matches('/');
    let rel_path = Path::new(clean_rel);
    for c in rel_path.components() {
        if matches!(
            c,
            Component::ParentDir | Component::RootDir | Component::Prefix(_)
        ) {
            return Err(GitError::PathEscape(rel.to_string()));
        }
    }
    if clean_rel.is_empty() {
        return Ok(root.to_path_buf());
    }
    let joined = root.join(rel_path);
    if !stays_inside(root, &joined) {
        return Err(GitError::PathEscape(rel.to_string()));
    }
    Ok(joined)
}

/// True when the deepest existing part of `path` resolves (links followed) inside `root`. A file
/// about to be written does not exist yet: its nearest existing parent decides. A dangling link
/// is refused, since writing through it would create its target wherever it points.
fn stays_inside(root: &Path, path: &Path) -> bool {
    let Ok(canon_root) = fs::canonicalize(root) else {
        return true; // No project folder on disk: nothing to follow.
    };
    let mut probe = path;
    loop {
        match fs::canonicalize(probe) {
            Ok(real) => return real.starts_with(&canon_root),
            Err(_) if fs::symlink_metadata(probe).is_ok() => return false,
            Err(_) => match probe.parent() {
                Some(parent) if parent.starts_with(root) => probe = parent,
                _ => return true,
            },
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(unix)]
    #[test]
    fn links_out_of_the_project_are_refused() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("proj");
        let outside = dir.path().join("outside");
        fs::create_dir_all(root.join("src")).unwrap();
        fs::create_dir_all(&outside).unwrap();
        fs::write(outside.join("secret"), "x").unwrap();
        std::os::unix::fs::symlink(&outside, root.join("docs")).unwrap();
        std::os::unix::fs::symlink(outside.join("gone"), root.join("dangling")).unwrap();
        std::os::unix::fs::symlink(root.join("src"), root.join("alias")).unwrap();

        assert!(resolve_safe_path(&root, "docs/secret").is_err());
        assert!(resolve_safe_path(&root, "docs/new.txt").is_err());
        assert!(resolve_safe_path(&root, "dangling").is_err());
        assert!(resolve_safe_path(&root, "../outside/secret").is_err());
        assert!(resolve_safe_path(&root, "alias/a.rs").is_ok());
        assert!(resolve_safe_path(&root, "src/new/deep.rs").is_ok());
        assert!(resolve_safe_path(&root, "").is_ok());
    }
}
