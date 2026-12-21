//! PATH-style lists: `:` on Unix, `;` on Windows.

use std::ffi::{OsStr, OsString};
use std::path::PathBuf;

#[cfg(windows)]
const SEP: &str = ";";
#[cfg(not(windows))]
const SEP: &str = ":";

/// Splits a PATH-style value into its entries (empty entries are dropped on Windows).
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

#[cfg(test)]
mod tests {
    use super::*;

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
