//! A Windows folder hidden in a text whatever form it is written in: `C:\Users\Jean`, with `/`
//! (`C:/Users/Jean`), with doubled backslashes (JSON), verbatim (`\\?\C:\...`), as Git Bash
//! (`/c/Users/Jean`), Cygwin or the Linux subsystem write it, in any case; a share as
//! `\\server\share\x` or `//server/share/x`. Text only, so it is tested on every system.

use super::store::{ends_a_name, name_goes_on};

/// What a folder is on, in lower case.
#[derive(Debug, Clone, PartialEq, Eq)]
enum Place {
    Drive(u8),
    /// The server; the share is the first name.
    Share(String),
}

/// A folder to look for: its place and its names, in lower case.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Folder {
    place: Place,
    names: Vec<String>,
}

fn is_sep(b: u8) -> bool {
    matches!(b, b'\\' | b'/')
}

/// The end of the run of separators that starts at `i`; `None` when there is none.
fn seps(b: &[u8], i: usize) -> Option<usize> {
    let n = b.get(i..)?.iter().take_while(|c| is_sep(**c)).count();
    (n > 0).then_some(i + n)
}

/// The end of `word` (lower case) at `i` in `s`, case ignored.
fn word(s: &str, i: usize, word: &str) -> Option<usize> {
    let mut want = word.chars();
    let mut next = want.next();
    for (at, c) in s.get(i..)?.char_indices() {
        if next.is_none() {
            return Some(i + at);
        }
        for low in c.to_lowercase() {
            if next != Some(low) {
                return None;
            }
            next = want.next();
        }
    }
    next.is_none().then_some(s.len())
}

/// `\\?\` or `\\.\` (any separators) at `i`: its end.
fn verbatim(b: &[u8], i: usize) -> Option<usize> {
    let mark = seps(b, i).filter(|e| *e >= i + 2)?;
    if !matches!(b.get(mark), Some(b'?' | b'.')) {
        return None;
    }
    seps(b, mark + 1)
}

/// A drive at `i` with the separators after it: its letter in lower case and the end.
fn drive(s: &str, i: usize) -> Option<(u8, usize)> {
    let b = s.as_bytes();
    let letter = |at: usize| {
        b.get(at)
            .filter(|c| c.is_ascii_alphabetic())
            .map(u8::to_ascii_lowercase)
    };
    let at = verbatim(b, i).unwrap_or(i);
    if let Some(d) = letter(at)
        && b.get(at + 1) == Some(&b':')
        && let Some(end) = seps(b, at + 2)
    {
        return Some((d, end));
    }
    // `/c/`, `/cygdrive/c/`, `/mnt/c/`.
    if b.get(i) != Some(&b'/') {
        return None;
    }
    ["", "cygdrive/", "mnt/"].iter().find_map(|mount| {
        let at = word(s, i + 1, mount)?;
        let d = letter(at)?;
        (b.get(at + 1) == Some(&b'/')).then_some(())?;
        Some((d, seps(b, at + 1)?))
    })
}

impl Folder {
    /// `None` for what is not a full Windows path, or names no folder (`C:\`).
    pub fn new(path: &str) -> Option<Self> {
        let (place, rest) = if let Some((d, end)) = drive(path, 0) {
            (Place::Drive(d), &path[end..])
        } else {
            let b = path.as_bytes();
            let start = match verbatim(b, 0) {
                Some(at) => seps(b, word(path, at, "unc")?)?,
                None => seps(b, 0).filter(|e| *e >= 2)?,
            };
            let rest = path.get(start..)?;
            let end = rest.find(['\\', '/'])?;
            (Place::Share(rest[..end].to_lowercase()), &rest[end..])
        };
        let names: Vec<String> = rest
            .split(['\\', '/'])
            .filter(|n| !n.is_empty())
            .map(str::to_lowercase)
            .collect();
        (!names.is_empty()).then_some(Self { place, names })
    }

    /// Where this folder ends in `s` when it starts at `i`.
    fn end_at(&self, s: &str, i: usize) -> Option<usize> {
        let b = s.as_bytes();
        let mut at = match &self.place {
            Place::Drive(d) => drive(s, i).filter(|(found, _)| found == d)?.1,
            Place::Share(server) => {
                let start = match verbatim(b, i) {
                    Some(at) => seps(b, word(s, at, "unc")?)?,
                    None => seps(b, i).filter(|e| *e >= i + 2)?,
                };
                seps(b, word(s, start, server)?)?
            }
        };
        for (n, name) in self.names.iter().enumerate() {
            if n > 0 {
                at = seps(b, at)?;
            }
            at = word(s, at, name)?;
        }
        (!name_goes_on(s.get(at..)?)).then_some(at)
    }

    /// This folder replaced by `with` wherever it stands whole in `s`.
    pub fn hide(&self, s: &str, with: &str) -> String {
        replace(s, with, |i| self.end_at(s, i))
    }
}

/// `X:\Users\<name>`, in every form, replaced by `~`, whoever the account is.
pub fn hide_profiles(s: &str) -> String {
    replace(s, "~", |i| {
        let (_, at) = drive(s, i)?;
        let at = seps(s.as_bytes(), word(s, at, "users")?)?;
        let rest = s.get(at..)?;
        let len = rest.find(ends_a_name).unwrap_or(rest.len());
        (len > 0).then_some(at + len)
    })
}

/// The folders `roots` of `s` (longest first) replaced by `.`, then the home folder and every
/// profile of this PC by `~`. Names with a space (`Jean Dupont`) are only known whole from the
/// profiles that exist, read once.
#[cfg(windows)]
pub fn hide_folders(s: &str, roots: &[String]) -> String {
    use std::path::PathBuf;
    static PROFILES: std::sync::OnceLock<Vec<Folder>> = std::sync::OnceLock::new();
    let profiles = PROFILES.get_or_init(|| {
        let homes: Vec<PathBuf> = ["HOME", "USERPROFILE"]
            .iter()
            .filter_map(|v| std::env::var_os(v).map(PathBuf::from))
            .collect();
        let beside = homes
            .iter()
            .filter_map(|h| std::fs::read_dir(h.parent()?).ok())
            .flat_map(|dir| dir.flatten().map(|e| e.path()));
        let mut all: Vec<PathBuf> = homes.iter().cloned().chain(beside).collect();
        all.sort_by_key(|p| std::cmp::Reverse(p.as_os_str().len()));
        all.dedup();
        all.iter()
            .filter_map(|p| Folder::new(&p.to_string_lossy()))
            .collect()
    });
    let mut out = s.to_string();
    for root in roots.iter().filter(|r| r.len() > 1) {
        out = match Folder::new(root) {
            Some(folder) => folder.hide(&out, "."),
            // Not a full Windows path: hidden as it is written.
            None => out.replace(root.as_str(), "."),
        };
    }
    for profile in profiles {
        out = profile.hide(&out, "~");
    }
    hide_profiles(&out)
}

/// `s` with every match replaced; `end_at` gives the end of a match that starts at an index.
fn replace(s: &str, with: &str, end_at: impl Fn(usize) -> Option<usize>) -> String {
    let mut out = String::with_capacity(s.len());
    let (mut copied, mut i) = (0, 0);
    while i < s.len() {
        // Every form starts with a letter or a separator.
        let hit = s.is_char_boundary(i).then(|| end_at(i)).flatten();
        if let Some(end) = hit.filter(|e| *e > i) {
            out.push_str(&s[copied..i]);
            out.push_str(with);
            copied = end;
            i = end;
        } else {
            i += 1;
        }
    }
    out.push_str(&s[copied..]);
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn hide(folder: &str, s: &str) -> String {
        Folder::new(folder).unwrap().hide(s, ".")
    }

    #[test]
    fn a_folder_is_hidden_in_every_form() {
        let proj = r"C:\Users\Jean Dupont\Projét";
        for (text, want) in [
            (r"type C:\Users\Jean Dupont\Projét\a.rs", r"type .\a.rs"),
            (r"C:/Users/Jean Dupont/Projét/a.rs", "./a.rs"),
            ("cat '/c/Users/Jean Dupont/Projét/a.rs'", "cat './a.rs'"),
            ("ls /C/users/JEAN DUPONT/PROJÉT", "ls ."),
            ("/cygdrive/c/Users/Jean Dupont/Projét/x", "./x"),
            ("/mnt/c/Users/Jean Dupont/Projét/x", "./x"),
            (r"\\?\C:\Users\Jean Dupont\Projét\x", r".\x"),
            (
                r#"{"p":"C:\\Users\\Jean Dupont\\Projét\\x"}"#,
                r#"{"p":".\\x"}"#,
            ),
            (
                r"c:\USERS\jean dupont\PROJÉT and C:\Users\Jean Dupont\Projét.",
                ". and ..",
            ),
            // Another folder that starts the same, another drive.
            (
                r"C:\Users\Jean Dupont\Projét2\x",
                r"C:\Users\Jean Dupont\Projét2\x",
            ),
            (
                r"D:\Users\Jean Dupont\Projét\x",
                r"D:\Users\Jean Dupont\Projét\x",
            ),
            ("é", "é"),
            ("", ""),
        ] {
            assert_eq!(hide(proj, text), want, "{text}");
        }
        // The folder given in another form.
        assert_eq!(hide(r"\\?\C:\a\b", "/c/a/b/x"), "./x");
        assert_eq!(hide("C:/a/b/", r"C:\a\b\x"), r".\x");
    }

    #[test]
    fn a_folder_on_a_share_is_hidden_too() {
        for folder in [
            r"\\srv\Équipe\proj",
            r"\\?\UNC\srv\équipe\proj",
            "//srv/équipe/proj",
        ] {
            assert_eq!(hide(folder, r"cat \\SRV\équipe\proj\x"), r"cat .\x");
            assert_eq!(hide(folder, "cat //srv/Équipe/proj/x"), "cat ./x");
            assert_eq!(hide(folder, r"\\?\UNC\srv\équipe\proj\x"), r".\x");
            assert_eq!(hide(folder, r"\\srv\équipe\other"), r"\\srv\équipe\other");
        }
    }

    #[test]
    fn what_names_no_folder_is_not_looked_for() {
        for raw in ["", "C:", r"C:\", "/", "rel", r"\x", "/home/q", r"\\srv"] {
            assert_eq!(Folder::new(raw), None, "{raw}");
        }
    }

    #[test]
    fn every_profile_is_hidden() {
        for (text, want) in [
            (
                r"C:\Users\Zoé\x D:/users/Ann/y /c/Users/Bob/z",
                r"~\x ~/y ~/z",
            ),
            (r"C:\\Users\\Zoé\\x", r"~\\x"),
            (r"C:\Users\JEANDU~1\x", r"~\x"),
            (r"C:\Users and C:\Users\", r"C:\Users and C:\Users\"),
            (r"C:\Windows\x /usr/x", r"C:\Windows\x /usr/x"),
        ] {
            assert_eq!(hide_profiles(text), want, "{text}");
        }
    }

    /// The account name reaches no guest, whatever tool wrote the path.
    #[cfg(windows)]
    #[test]
    fn folders_and_profiles_of_this_pc_are_hidden_windows() {
        let home = std::env::var("USERPROFILE").unwrap();
        let root = format!(r"{home}\proj");
        let roots = vec![root.clone()];
        let slashes = |p: &str| p.replace('\\', "/");
        let bash = |p: &str| format!("/{}{}", p[..1].to_lowercase(), slashes(&p[2..]));
        for (text, want) in [
            (format!(r"type {root}\src\a.rs"), r"type .\src\a.rs"),
            (format!("cat {}/a.rs", slashes(&root)), "cat ./a.rs"),
            (format!("cat {}/a.rs", bash(&root)), "cat ./a.rs"),
            (format!(r"dir {}\x", root.to_uppercase()), r"dir .\x"),
            (format!("ls {}/notes", bash(&home)), "ls ~/notes"),
            (r"C:\Users\Zoé\x /c/Users/Zoé/y".into(), r"~\x ~/y"),
        ] {
            assert_eq!(hide_folders(&text, &roots), want, "{text}");
        }
    }
}
