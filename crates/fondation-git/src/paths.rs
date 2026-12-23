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
    // Before `stays_inside` follows any link: a link to a share would make Windows sign in there.
    #[cfg(windows)]
    if fondation_platform::drive_path::check(&joined, &[root.to_path_buf()]).is_err() {
        return Err(GitError::PathEscape(rel.to_string()));
    }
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

#[cfg(all(test, windows))]
mod windows_tests {
    use super::*;
    use fondation_platform::fs_link::link_or_copy;

    /// The junction form of `links_out_of_the_project_are_refused`, and a link to a share, which
    /// is refused without opening it.
    #[test]
    fn junctions_and_share_links_out_of_the_project_are_refused_windows() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("proj");
        let outside = dir.path().join("outside");
        fs::create_dir_all(root.join("src")).unwrap();
        fs::create_dir_all(&outside).unwrap();
        fs::write(outside.join("secret"), "x").unwrap();
        link_or_copy(&outside, &root.join("docs")).unwrap();
        link_or_copy(&root.join("src"), &root.join("alias")).unwrap();
        assert!(resolve_safe_path(&root, "docs/secret").is_err());
        assert!(resolve_safe_path(&root, "docs/new.txt").is_err());
        assert!(resolve_safe_path(&root, "../outside/secret").is_err());
        assert!(resolve_safe_path(&root, "src/a.rs:stream").is_err());
        assert!(resolve_safe_path(&root, "alias/a.rs").is_ok());
        assert!(resolve_safe_path(&root, "src/new/deep.rs").is_ok());
        let share = r"\\fondation-no-such-host\s";
        if std::os::windows::fs::symlink_dir(share, root.join("net")).is_err() {
            // Developer Mode or an administrator is needed; the CI account is one.
            assert!(std::env::var_os("CI").is_none(), "no symlink in CI");
            eprintln!("skipped: this account may not make a symlink");
            return;
        }
        // Looking the host up takes seconds; the refusal comes from the link's text.
        let t0 = std::time::Instant::now();
        assert!(resolve_safe_path(&root, "net/x.png").is_err());
        assert!(resolve_safe_path(&root, "net").is_err());
        assert!(t0.elapsed() < std::time::Duration::from_millis(500));
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;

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
