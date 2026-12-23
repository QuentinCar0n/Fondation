//! PATH-style lists: `:` on Unix, `;` on Windows.

use std::ffi::{OsStr, OsString};
use std::path::PathBuf;

#[cfg(windows)]
const SEP: &str = ";";
#[cfg(not(windows))]
const SEP: &str = ":";

/// Splits a PATH-style value into its entries (Windows keeps an empty entry as an
/// empty path: the callers leave it out).
pub fn split(s: &OsStr) -> Vec<PathBuf> {
    std::env::split_paths(s).collect()
}

/// Joins entries with the platform separator. No quoting: an entry holding the separator
/// would split on the way back, as with any PATH.
pub fn join<I, P>(parts: I) -> OsString
where
    I: IntoIterator<Item = P>,
    P: AsRef<OsStr>,
{
    let mut out = OsString::new();
    for (i, p) in parts.into_iter().enumerate() {
        if i > 0 {
            out.push(SEP);
        }
        out.push(p.as_ref());
    }
    out
}

/// This process's `PATH` with `dir` in front, for a program that looks for its neighbours there
/// (npm for `node`, `gh` for `git`).
pub fn path_with(dir: &std::path::Path) -> OsString {
    let path = std::env::var_os("PATH").unwrap_or_default();
    join(std::iter::once(dir.to_path_buf()).chain(split(&path)))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_folder_comes_in_front_of_the_path() {
        let dir = std::env::temp_dir();
        let got = split(&path_with(&dir));
        assert_eq!(got[0], dir);
        assert_eq!(got[1..], split(&std::env::var_os("PATH").unwrap())[..]);
    }

    #[test]
    fn path_list_roundtrip() {
        let parts = vec![
            PathBuf::from(if cfg!(windows) {
                r"C:\a b\bin"
            } else {
                "/a b/bin"
            }),
            PathBuf::from(if cfg!(windows) { r"C:\Zoé" } else { "/Zoé" }),
            PathBuf::from("rel"),
        ];
        let joined = join(&parts);
        assert_eq!(split(&joined), parts);
    }
}
