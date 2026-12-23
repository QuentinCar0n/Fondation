//! Default data and log locations.

use std::ffi::OsStr;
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

/// Every folder that is, or may be, the user's Roaming application folder: `%APPDATA%`, the
/// system's own answer (a folder moved by a policy, a daemon with another environment) and the
/// usual place under `home`. For what must be protected wherever it is; nothing is created.
#[cfg(windows)]
pub fn roaming_app_folders(home: &Path) -> Vec<PathBuf> {
    use windows_sys::Win32::UI::Shell::FOLDERID_RoamingAppData;
    app_folders("APPDATA", &FOLDERID_RoamingAppData, home, "Roaming")
}

/// The same for the Local application folder (`%LOCALAPPDATA%`).
#[cfg(windows)]
pub fn local_app_folders(home: &Path) -> Vec<PathBuf> {
    use windows_sys::Win32::UI::Shell::FOLDERID_LocalAppData;
    app_folders("LOCALAPPDATA", &FOLDERID_LocalAppData, home, "Local")
}

#[cfg(windows)]
fn app_folders(var: &str, id: &windows_sys::core::GUID, home: &Path, name: &str) -> Vec<PathBuf> {
    let mut out: Vec<PathBuf> = Vec::new();
    for dir in [
        std::env::var_os(var).map(PathBuf::from),
        crate::windows::known_folder(id).ok(),
        Some(home.join("AppData").join(name)),
    ]
    .into_iter()
    .flatten()
    .filter(|d| d.is_absolute())
    {
        let same = |o: &PathBuf| crate::fs_identity::same_name(o.as_os_str(), dir.as_os_str());
        if !out.iter().any(same) {
            out.push(dir);
        }
    }
    out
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
/// site always had. Windows without a usable `HOME` (see [`windows_home_from`]; the daemon sets
/// it at start, other processes may not): `%USERPROFILE%`, then the temp folder.
pub fn home_dir_or(unix_fallback: &str) -> PathBuf {
    #[cfg(windows)]
    {
        let _ = unix_fallback;
        home_dir().unwrap_or_else(std::env::temp_dir)
    }
    #[cfg(not(windows))]
    {
        home_dir().unwrap_or_else(|| PathBuf::from(unix_fallback))
    }
}

/// The user's home folder for `~`, or `None`: [`home_from`] on the values of `HOME` and
/// `%USERPROFILE%`.
pub fn home_dir() -> Option<PathBuf> {
    home_from(
        std::env::var_os("HOME").as_deref(),
        std::env::var_os("USERPROFILE").as_deref(),
    )
}

/// The home folder from the values of `HOME` and `%USERPROFILE%`. Unix: `HOME` alone, as set,
/// exactly as the callers always read it. Windows: [`windows_home_from`].
pub(crate) fn home_from(home: Option<&OsStr>, profile: Option<&OsStr>) -> Option<PathBuf> {
    if cfg!(windows) {
        windows_home_from(home, profile)
    } else {
        let _ = profile;
        home.map(PathBuf::from)
    }
}

/// The Windows rule: `HOME` when it is a full Windows path (`C:\x`, `C:/x`, `\\server\share`),
/// else the profile when it is one. A missing, empty or Git Bash style `HOME` (`/c/Users/x`)
/// counts as missing: the daemon sets `HOME` at start, but a process started outside it and
/// outside Git Bash may have none or one that only MSYS reads. Text only, so it is the same
/// rule (and test) on every system.
pub fn windows_home_from(home: Option<&OsStr>, profile: Option<&OsStr>) -> Option<PathBuf> {
    [home, profile]
        .into_iter()
        .flatten()
        .find(|v| is_full_windows_path(v))
        .map(PathBuf::from)
}

fn is_full_windows_path(v: &OsStr) -> bool {
    let b = v.as_encoded_bytes();
    let drive =
        b.len() >= 3 && b[0].is_ascii_alphabetic() && b[1] == b':' && matches!(b[2], b'\\' | b'/');
    let unc = b.len() > 2 && b[0] == b'\\' && b[1] == b'\\' && !matches!(b[2], b'?' | b'.');
    drive || unc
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

/// The same folder by the Windows rule: equal paths (case, the kind of separator and a trailing
/// one ignored), or the same folder once both resolve.
pub fn same_dir(a: &Path, b: &Path) -> bool {
    let norm = |p: &Path| {
        p.to_string_lossy()
            .replace('/', "\\")
            .trim_end_matches('\\')
            .to_lowercase()
    };
    norm(a) == norm(b) || matches!((a.canonicalize(), b.canonicalize()), (Ok(x), Ok(y)) if x == y)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::secret_file;

    /// Text only, so the same on every system: case also outside ASCII, either separator.
    #[test]
    fn the_same_folder_in_another_spelling() {
        let same = |a: &str, b: &str| same_dir(Path::new(a), Path::new(b));
        assert!(same(r"C:\Users\Zoé\bin", r"c:/users/ZOÉ/bin/"));
        assert!(!same(r"C:\Users\Zoé\bin", r"C:\Users\Zoé\bin2"));
    }

    /// The Windows rule, checked on every system: a missing, empty or Git Bash style `HOME`
    /// counts as missing, and the profile is used when it is a full Windows path.
    #[test]
    fn windows_home_takes_a_full_home_else_the_profile() {
        let profile = Some(OsStr::new(r"C:\Users\Jean Dupont"));
        let want = Some(PathBuf::from(r"C:\Users\Jean Dupont"));
        assert_eq!(windows_home_from(None, profile), want);
        assert_eq!(windows_home_from(Some(OsStr::new("")), profile), want);
        assert_eq!(
            windows_home_from(Some(OsStr::new("/c/Users/x")), profile),
            want
        );
        assert_eq!(
            windows_home_from(Some(OsStr::new(r"x\home")), profile),
            want
        );
        assert_eq!(
            windows_home_from(Some(OsStr::new(r"D:\home")), profile),
            Some(PathBuf::from(r"D:\home"))
        );
        assert_eq!(
            windows_home_from(Some(OsStr::new(r"\\server\share\q")), None),
            Some(PathBuf::from(r"\\server\share\q"))
        );
        assert_eq!(
            windows_home_from(Some(OsStr::new("/c/Users/x")), None),
            None
        );
        assert_eq!(windows_home_from(None, Some(OsStr::new(""))), None);
        assert_eq!(windows_home_from(None, None), None);
    }

    /// Unix: `HOME` alone, as set, as the callers always read it.
    #[cfg(unix)]
    #[test]
    fn unix_home_is_home_alone() {
        let profile = Some(OsStr::new("/profile"));
        assert_eq!(
            home_from(Some(OsStr::new("/home/q")), profile),
            Some(PathBuf::from("/home/q"))
        );
        assert_eq!(
            home_from(Some(OsStr::new("")), profile),
            Some(PathBuf::new())
        );
        assert_eq!(home_from(None, profile), None);
    }

    #[cfg(windows)]
    #[test]
    fn home_from_follows_the_windows_rule_windows() {
        let profile = Some(OsStr::new(r"C:\Users\q"));
        assert_eq!(
            home_from(Some(OsStr::new("/c/Users/x")), profile),
            Some(PathBuf::from(r"C:\Users\q"))
        );
    }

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
