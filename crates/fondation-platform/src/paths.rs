//! Default data and log locations.

use std::io;
use std::path::{Path, PathBuf};

/// A path as the user reads it: on Windows without the `\\?\` prefix of canonical paths.
pub fn shown(path: &Path) -> String {
    let s = path.display().to_string();
    #[cfg(windows)]
    {
        if let Some(unc) = s.strip_prefix(r"\\?\UNC\") {
            return format!(r"\\{unc}");
        }
        if let Some(rest) = s.strip_prefix(r"\\?\") {
            return rest.to_string();
        }
    }
    s
}

/// Unix: `~/.fondation/userdata`. Windows: `%LOCALAPPDATA%\Fondation\data`.
///
/// Windows: an error if `%LOCALAPPDATA%` and the known folder are both unavailable.
pub fn default_data_dir() -> io::Result<PathBuf> {
    #[cfg(windows)]
    {
        Ok(crate::windows::local_app_data()?
            .join("Fondation")
            .join("data"))
    }
    #[cfg(not(windows))]
    {
        Ok(dirs::home_dir()
            .unwrap_or_else(|| PathBuf::from("."))
            .join(".fondation/userdata"))
    }
}

/// Where logs go for a given data dir. Windows: `%LOCALAPPDATA%\Fondation\logs` (the sibling of
/// the default data dir) for the default data dir only, `<data_dir>\logs` for any other dir.
/// Unix: `<data_dir>/logs`.
pub fn logs_dir(data_dir: &Path) -> PathBuf {
    #[cfg(windows)]
    {
        if let Ok(default) = default_data_dir()
            && same_dir(data_dir, &default)
            && let Some(parent) = data_dir.parent()
        {
            return parent.join("logs");
        }
    }
    data_dir.join("logs")
}

/// The user's home folder: `HOME` as set. Unix without `HOME`: `unix_fallback`, as each call
/// site always had. Windows without a usable `HOME` (the daemon sets it at start, other
/// processes may not): `%USERPROFILE%`, then the temp folder.
pub fn home_dir_or(unix_fallback: &str) -> PathBuf {
    #[cfg(windows)]
    {
        let _ = unix_fallback;
        let var = |k: &str| std::env::var_os(k).filter(|v| !v.is_empty());
        var("HOME")
            .or_else(|| var("USERPROFILE"))
            .map_or_else(std::env::temp_dir, PathBuf::from)
    }
    #[cfg(not(windows))]
    {
        std::env::var_os("HOME").map_or_else(|| PathBuf::from(unix_fallback), PathBuf::from)
    }
}

/// The user's home folder for `~`, or `None`. Unix: `HOME` as set, exactly as the callers
/// always read it. Windows: `HOME` when not empty, else `%USERPROFILE%`: the daemon sets
/// `HOME` at start, but a process started outside it and outside Git Bash has none.
pub fn home_dir() -> Option<PathBuf> {
    #[cfg(windows)]
    {
        let var = |k: &str| std::env::var_os(k).filter(|v| !v.is_empty());
        var("HOME")
            .or_else(|| var("USERPROFILE"))
            .map(PathBuf::from)
    }
    #[cfg(not(windows))]
    {
        std::env::var_os("HOME").map(PathBuf::from)
    }
}

/// What follows the home prefix of a typed path: `~/` everywhere, also `~\` on Windows.
/// `None` when `raw` does not start with one (a bare `~` included).
pub fn strip_home_prefix(raw: &str) -> Option<&str> {
    raw.strip_prefix("~/").or_else(|| {
        if cfg!(windows) {
            raw.strip_prefix("~\\")
        } else {
            None
        }
    })
}

/// The same folder: equal paths (case and a trailing separator ignored), or the same folder
/// once both resolve.
#[cfg(windows)]
fn same_dir(a: &Path, b: &Path) -> bool {
    let norm = |p: &Path| {
        p.to_string_lossy()
            .trim_end_matches(['\\', '/'])
            .to_lowercase()
    };
    norm(a) == norm(b) || matches!((a.canonicalize(), b.canonicalize()), (Ok(x), Ok(y)) if x == y)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::secret_file;

    #[cfg(windows)]
    #[test]
    fn shown_paths_have_no_verbatim_prefix() {
        assert_eq!(
            shown(Path::new(r"\\?\C:\Users\Zoé\bin")),
            r"C:\Users\Zoé\bin"
        );
        assert_eq!(shown(Path::new(r"\\?\UNC\srv\share\x")), r"\\srv\share\x");
        assert_eq!(shown(Path::new(r"C:\plain")), r"C:\plain");
    }

    #[test]
    fn home_prefix_is_slash_everywhere_and_backslash_on_windows() {
        assert_eq!(strip_home_prefix("~/wt/a"), Some("wt/a"));
        assert_eq!(strip_home_prefix("~"), None);
        assert_eq!(strip_home_prefix("/abs"), None);
        assert_eq!(strip_home_prefix("~other/x"), None);
        let backslash = strip_home_prefix(r"~\wt");
        if cfg!(windows) {
            assert_eq!(backslash, Some("wt"));
        } else {
            assert_eq!(backslash, None);
        }
    }

    #[test]
    fn data_dir_with_space_and_accent() {
        let tmp = tempfile::tempdir().unwrap();
        let data = tmp.path().join("Jean Dupont").join("Zoé").join("data");
        secret_file::ensure_private_dir(&data).unwrap();
        let file = data.join("clé secrète.json");
        secret_file::write_private(&file, b"{}").unwrap();
        assert_eq!(std::fs::read(&file).unwrap(), b"{}");
        assert!(secret_file::is_private(&file).unwrap());
        let logs = logs_dir(&data);
        assert!(logs.to_string_lossy().contains("Zoé"));
        // Not the default data dir: its own `logs` folder, even when named `data`.
        assert_eq!(logs, data.join("logs"));
        secret_file::ensure_private_dir(&logs).unwrap();
        assert!(logs.is_dir());
    }

    #[test]
    fn default_dir_shape() {
        let d = default_data_dir().unwrap();
        if cfg!(windows) {
            assert!(d.ends_with(r"Fondation\data"));
            assert!(logs_dir(&d).ends_with(r"Fondation\logs"));
            // The same folder spelled with another case or a trailing backslash.
            let upper = PathBuf::from(format!("{}\\", d.to_string_lossy().to_uppercase()));
            assert!(logs_dir(&upper).ends_with(r"FONDATION\logs"), "{upper:?}");
        } else {
            assert!(d.ends_with(".fondation/userdata"));
        }
    }
}
