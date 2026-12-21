//! Whether `app_open` of a file runs code: a script or a code bundle by extension, or an
//! executable (an execute bit on Unix, a `PATHEXT` extension on Windows).

use super::{SCRIPT_EXTENSIONS, extension_in, is_code_bundle};
use std::path::Path;

/// Script or code bundle by extension (on the path as given and on its resolved target), or a
/// regular file with any execute bit (Windows: a regular file whose extension, on the path as
/// given or on its resolved target, is in `PATHEXT`). Links are followed.
pub fn is_script_or_executable(path: &Path) -> bool {
    let by_name = |p: &Path| extension_in(p, &SCRIPT_EXTENSIONS) || is_code_bundle(p);
    if by_name(path) {
        return true;
    }
    let real = std::fs::canonicalize(path);
    if let Ok(real) = &real
        && by_name(real)
    {
        return true;
    }
    #[cfg(unix)]
    {
        let _ = real;
        use std::os::unix::fs::PermissionsExt;
        std::fs::metadata(path).is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
    }
    #[cfg(windows)]
    {
        let pathext = std::env::var_os("PATHEXT");
        let runs = |p: &Path| exe_by_pathext(p, pathext.as_deref());
        std::fs::metadata(path).is_ok_and(|m| m.is_file())
            && (runs(path) || real.as_deref().is_ok_and(runs))
    }
}

/// `PATHEXT` used when the variable is missing or empty (the Windows default's first entries).
#[cfg(windows)]
const DEFAULT_PATHEXT: &str = ".COM;.EXE;.BAT;.CMD";

/// Whether `path`'s extension is one of `pathext` (`.EXE;.CMD;...`, case-insensitive), or of
/// [`DEFAULT_PATHEXT`] when it is `None` or empty.
#[cfg(windows)]
fn exe_by_pathext(path: &Path, pathext: Option<&std::ffi::OsStr>) -> bool {
    let list = pathext
        .and_then(|v| v.to_str())
        .filter(|v| !v.trim().is_empty())
        .unwrap_or(DEFAULT_PATHEXT);
    let Some(ext) = path.extension().and_then(|e| e.to_str()) else {
        return false;
    };
    list.split(';')
        .map(|e| e.trim().trim_start_matches('.'))
        .any(|e| !e.is_empty() && e.eq_ignore_ascii_case(ext))
}

#[cfg(all(test, windows))]
mod tests {
    use super::*;
    use std::fs;

    #[cfg(windows)]
    #[test]
    fn policy_exe_detected_by_pathext() {
        let tmp = tempfile::tempdir().unwrap();
        for name in ["tool.exe", "Run.CMD", "old.bat", "setup.com"] {
            let f = tmp.path().join(name);
            fs::write(&f, "x").unwrap();
            assert!(is_script_or_executable(&f), "{name}");
        }
        let doc = tmp.path().join("notes.txt");
        fs::write(&doc, "x").unwrap();
        assert!(!is_script_or_executable(&doc));
        // Only a regular file runs: a folder named like a program does not.
        let dir = tmp.path().join("folder.exe");
        fs::create_dir(&dir).unwrap();
        assert!(!is_script_or_executable(&dir));
        // The match follows PATHEXT, not a fixed list.
        let custom = tmp.path().join("x.zzq");
        fs::write(&custom, "x").unwrap();
        assert!(!exe_by_pathext(&custom, None));
        assert!(exe_by_pathext(
            &custom,
            Some(std::ffi::OsStr::new(".EXE;.ZZQ"))
        ));
        assert!(exe_by_pathext(
            &tmp.path().join("tool.exe"),
            Some(std::ffi::OsStr::new(""))
        ));
    }
}
