//! Shared items of the main provider folder, linked into an account folder.
//!
//! A shared item is one or more entries (folders or files) of the main folder, linked from the
//! account folder. Unsharing replaces the link with a copy that the account then owns.
//! Credentials (`.credentials.json`, `auth.json`, `.claude.json`) are never in any entry list.
//! Every check on an account entry uses `symlink_metadata`: a link is never followed into the
//! main folder, and the main folder is only written to create a missing shared item.

use fondation_platform::fs_link::{link_or_copy, remove_link};
use std::fs;
use std::io;
use std::path::Path;

use fondation_protocol::SharedItem;

/// One linked entry of a shared item.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Entry {
    Dir(&'static str),
    /// A file, created in the main folder with `empty` when it is missing.
    File {
        name: &'static str,
        empty: &'static str,
    },
}

impl Entry {
    pub fn name(&self) -> &'static str {
        match self {
            Entry::Dir(n) => n,
            Entry::File { name, .. } => name,
        }
    }
}

const CLAUDE_INSTRUCTIONS: &[Entry] = &[Entry::File {
    name: "CLAUDE.md",
    empty: "",
}];
const CLAUDE_MEMORY: &[Entry] = &[Entry::Dir("projects")];
const CLAUDE_SKILLS: &[Entry] = &[
    Entry::Dir("skills"),
    Entry::Dir("agents"),
    Entry::Dir("commands"),
    Entry::Dir("plugins"),
];
const CLAUDE_SETTINGS: &[Entry] = &[
    Entry::File {
        name: "settings.json",
        empty: "{}\n",
    },
    Entry::Dir("hooks"),
];
const CODEX_INSTRUCTIONS: &[Entry] = &[Entry::File {
    name: "AGENTS.md",
    empty: "",
}];
const CODEX_MEMORY: &[Entry] = &[Entry::Dir("sessions"), Entry::Dir("archived_sessions")];
const CODEX_SKILLS: &[Entry] = &[Entry::Dir("prompts")];
const CODEX_SETTINGS: &[Entry] = &[Entry::File {
    name: "config.toml",
    empty: "",
}];

/// Linked entries of an item. MCP servers are never linked: they are copied one way
/// (`mcp_copy`), because the file that holds them also holds the account's identity (Claude)
/// or its other settings (Codex).
pub fn entries(provider: &str, item: SharedItem) -> &'static [Entry] {
    let codex = provider == "codex";
    match (item, codex) {
        (SharedItem::Instructions, false) => CLAUDE_INSTRUCTIONS,
        (SharedItem::Memory, false) => CLAUDE_MEMORY,
        (SharedItem::Skills, false) => CLAUDE_SKILLS,
        (SharedItem::Settings, false) => CLAUDE_SETTINGS,
        (SharedItem::Instructions, true) => CODEX_INSTRUCTIONS,
        (SharedItem::Memory, true) => CODEX_MEMORY,
        (SharedItem::Skills, true) => CODEX_SKILLS,
        (SharedItem::Settings, true) => CODEX_SETTINGS,
        (SharedItem::Mcp, _) => &[],
    }
}

/// Something the link code found and did not silently fix.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize)]
pub struct Problem {
    pub item: SharedItem,
    /// Entry name, relative to the account folder.
    pub path: String,
    /// `real_file_kept`: a real file or folder where a link should be, kept as is.
    /// `relinked`: a broken or wrong link, replaced.
    /// `copy_refreshed` (Windows): a file copy that differed from main was replaced by main's
    /// bytes; `path` is where the old copy was moved, `<entry>.unshared-<ms>`.
    /// `copy_refresh_failed` (Windows): such a copy could not be moved aside, kept as is.
    pub issue: &'static str,
}

#[derive(Debug)]
pub enum ReshareError {
    /// The account owns a copy of the item: replacing it needs the user's confirmation.
    NeedsConfirmation,
    Io(io::Error),
}

impl From<io::Error> for ReshareError {
    fn from(e: io::Error) -> Self {
        ReshareError::Io(e)
    }
}

/// Creates a missing main entry (empty folder, or the entry's empty content).
fn ensure_main(main: &Path, entry: &Entry) -> io::Result<()> {
    let target = main.join(entry.name());
    if fs::symlink_metadata(&target).is_ok() {
        return Ok(());
    }
    fs::create_dir_all(main)?;
    match entry {
        Entry::Dir(_) => fs::create_dir_all(&target),
        Entry::File { empty, .. } => fs::write(&target, empty),
    }
}

/// Whether the link `at` leads to `target`. Unix compares the stored path; Windows compares
/// file identity, because a junction stores its canonical target (8.3 names, case, `subst`
/// and junctions in the path all differ from the path it was made from).
#[cfg(unix)]
fn link_leads_to(at: &Path, target: &Path) -> bool {
    fs::read_link(at).is_ok_and(|l| l == target) && fs::metadata(at).is_ok()
}

#[cfg(windows)]
fn link_leads_to(at: &Path, target: &Path) -> bool {
    fondation_platform::fs_identity::same_file(at, target).unwrap_or(false)
}

/// What `copy_in_sync` found at a regular file.
#[derive(Debug, PartialEq, Eq)]
#[cfg_attr(unix, allow(dead_code))]
enum CopyState {
    /// A copy holding main's bytes: counts as linked.
    InSync,
    /// Not a copy that stands for a link.
    Kept,
    /// A differing copy, moved aside to this name and replaced by main's bytes.
    Refreshed(String),
    /// A differing copy that could not be moved aside, kept as is.
    RefreshFailed,
}

/// Windows: a regular file at a file entry stands for a link when it is a copy made because a
/// file symlink was not allowed. In sync when it holds the bytes of `target`. With `refresh`,
/// a copy that differs is moved aside to `<entry>.unshared-<ms>` (the provider CLI may have
/// written to it) and replaced by a fresh one. Unix never has such copies.
#[cfg(windows)]
fn copy_in_sync(target: &Path, at: &Path, entry: &Entry, refresh: bool) -> io::Result<CopyState> {
    if !matches!(entry, Entry::File { .. }) || !fs::symlink_metadata(at)?.is_file() {
        return Ok(CopyState::Kept);
    }
    if same_bytes(at, target) {
        return Ok(CopyState::InSync);
    }
    if !refresh {
        return Ok(CopyState::Kept);
    }
    let tmp = at.with_file_name(format!(".{}.refreshing", entry.name()));
    let _ = remove_entry(&tmp);
    if link_or_copy(target, &tmp).is_err() {
        let _ = remove_entry(&tmp);
        return Ok(CopyState::RefreshFailed);
    }
    let aside_name = format!("{}.unshared-{}", entry.name(), crate::now_ms());
    let aside = at.with_file_name(&aside_name);
    if fs::rename(at, &aside).is_err() {
        let _ = remove_entry(&tmp);
        return Ok(CopyState::RefreshFailed);
    }
    if fs::rename(&tmp, at).is_err() {
        let _ = remove_entry(&tmp);
        let _ = fs::rename(&aside, at);
        return Ok(CopyState::RefreshFailed);
    }
    Ok(CopyState::Refreshed(aside_name))
}

#[cfg(unix)]
fn copy_in_sync(
    _target: &Path,
    _at: &Path,
    _entry: &Entry,
    _refresh: bool,
) -> io::Result<CopyState> {
    Ok(CopyState::Kept)
}

#[cfg(windows)]
fn same_bytes(a: &Path, b: &Path) -> bool {
    matches!((fs::read(a), fs::read(b)), (Ok(x), Ok(y)) if x == y)
}

/// True when the account entry is its own copy rather than the shared item.
fn is_owned(main: &Path, account: &Path, entry: &Entry) -> bool {
    let at = account.join(entry.name());
    let Ok(meta) = fs::symlink_metadata(&at) else {
        return false;
    };
    if meta.file_type().is_symlink() {
        return false;
    }
    #[cfg(windows)]
    if matches!(entry, Entry::File { .. })
        && meta.is_file()
        && same_bytes(&at, &main.join(entry.name()))
    {
        return false;
    }
    #[cfg(unix)]
    let _ = main;
    true
}

/// Links every entry of `item` from `account` to `main`.
pub fn link_item(
    main: &Path,
    account: &Path,
    provider: &str,
    item: SharedItem,
) -> io::Result<Vec<Problem>> {
    link_entries(main, account, provider, item, false)
}

fn link_entries(
    main: &Path,
    account: &Path,
    provider: &str,
    item: SharedItem,
    refresh_copies: bool,
) -> io::Result<Vec<Problem>> {
    let mut problems = Vec::new();
    for entry in entries(provider, item) {
        ensure_main(main, entry)?;
        let target = main.join(entry.name());
        let at = account.join(entry.name());
        match fs::symlink_metadata(&at) {
            Err(e) if e.kind() == io::ErrorKind::NotFound => {
                link_or_copy(&target, &at).map(|_| ())?
            }
            Err(e) => return Err(e),
            Ok(meta) if meta.file_type().is_symlink() => {
                if !link_leads_to(&at, &target) {
                    remove_link(&at)?;
                    link_or_copy(&target, &at).map(|_| ())?;
                    problems.push(Problem {
                        item,
                        path: entry.name().into(),
                        issue: "relinked",
                    });
                }
            }
            Ok(_) => {
                let (path, issue) = match copy_in_sync(&target, &at, entry, refresh_copies)? {
                    CopyState::InSync => continue,
                    CopyState::Kept => (entry.name().into(), "real_file_kept"),
                    CopyState::Refreshed(aside) => (aside, "copy_refreshed"),
                    CopyState::RefreshFailed => (entry.name().into(), "copy_refresh_failed"),
                };
                problems.push(Problem { item, path, issue })
            }
        }
    }
    Ok(problems)
}

/// Copies `from` to `to`: folders recursively, links as links (never followed).
fn copy_tree(from: &Path, to: &Path) -> io::Result<()> {
    let meta = fs::symlink_metadata(from)?;
    if meta.file_type().is_symlink() {
        let link = fs::read_link(from)?;
        // Windows makes a junction or a copy, both of which need the target itself: a
        // relative target is read from the link's folder, not the current one.
        #[cfg(windows)]
        let link = match from.parent() {
            Some(dir) if link.is_relative() => dir.join(link),
            _ => link,
        };
        link_or_copy(&link, to).map(|_| ())
    } else if meta.is_dir() {
        fs::create_dir(to)?;
        for e in fs::read_dir(from)? {
            let e = e?;
            copy_tree(&e.path(), &to.join(e.file_name()))?;
        }
        Ok(())
    } else {
        fs::copy(from, to).map(|_| ())
    }
}

/// Replaces each link of `item` by a copy of what it points to. The copy belongs to the account.
pub fn unshare_item(account: &Path, provider: &str, item: SharedItem) -> io::Result<()> {
    for entry in entries(provider, item) {
        let at = account.join(entry.name());
        let Ok(meta) = fs::symlink_metadata(&at) else {
            continue;
        };
        if !meta.file_type().is_symlink() {
            continue;
        }
        let target = fs::read_link(&at)?;
        let tmp = account.join(format!(".{}.unsharing", entry.name()));
        let _ = remove_entry(&tmp);
        if fs::symlink_metadata(&target).is_ok() {
            copy_tree(&target, &tmp)?;
        } else {
            match entry {
                Entry::Dir(_) => fs::create_dir(&tmp)?,
                Entry::File { empty, .. } => fs::write(&tmp, empty)?,
            }
        }
        remove_link(&at)?;
        fs::rename(&tmp, &at)?;
    }
    Ok(())
}

/// Removes a link or file, or a real folder recursively. A link is removed, never followed.
fn remove_entry(p: &Path) -> io::Result<()> {
    let meta = fs::symlink_metadata(p)?;
    if meta.is_dir() && !meta.file_type().is_symlink() {
        fs::remove_dir_all(p)
    } else {
        remove_link(p)
    }
}

/// Shares `item` again. Where the account holds its own copy, `confirmed` must be true: the
/// copy is then moved aside to `<entry>.unshared-<ms>` and the link made. On Windows a file
/// copy that matches the main file counts as linked and is left in place.
pub fn reshare_item(
    main: &Path,
    account: &Path,
    provider: &str,
    item: SharedItem,
    confirmed: bool,
) -> Result<(), ReshareError> {
    let owned: Vec<&Entry> = entries(provider, item)
        .iter()
        .filter(|e| is_owned(main, account, e))
        .collect();
    if !owned.is_empty() && !confirmed {
        return Err(ReshareError::NeedsConfirmation);
    }
    let ms = crate::now_ms();
    for e in owned {
        let at = account.join(e.name());
        fs::rename(&at, account.join(format!("{}.unshared-{ms}", e.name())))?;
    }
    link_item(main, account, provider, item)?;
    Ok(())
}

/// True when the account holds its own copy of an entry of `item` (a reshare needs confirmation).
pub fn owns_copy(main: &Path, account: &Path, provider: &str, item: SharedItem) -> bool {
    entries(provider, item)
        .iter()
        .any(|e| is_owned(main, account, e))
}

/// Repairs the links of every shared item; real files found where a link should be are kept
/// and reported. On Windows a file entry that is a copy (no file symlink right) is refreshed
/// from the main file when the two differ; the old copy is moved aside and reported.
pub fn health_check(
    main: &Path,
    account: &Path,
    provider: &str,
    shared: &[SharedItem],
) -> io::Result<Vec<Problem>> {
    let mut out = Vec::new();
    for item in shared {
        out.extend(link_entries(main, account, provider, *item, true)?);
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::BTreeMap;
    use std::path::PathBuf;

    struct Tmp(PathBuf);
    impl Drop for Tmp {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }
    fn tmp() -> (Tmp, PathBuf, PathBuf) {
        let root =
            std::env::temp_dir().join(format!("fu-sharing-{}", uuid::Uuid::now_v7().simple()));
        let main = root.join("main");
        let acct = root.join("acct");
        fs::create_dir_all(&main).unwrap();
        fs::create_dir_all(&acct).unwrap();
        (Tmp(root), main, acct)
    }

    fn is_link(p: &Path) -> bool {
        fs::symlink_metadata(p).is_ok_and(|m| m.file_type().is_symlink())
    }

    /// Every file of a tree with its content, links as their target.
    fn snapshot(root: &Path) -> BTreeMap<String, String> {
        fn walk(base: &Path, p: &Path, out: &mut BTreeMap<String, String>) {
            let rel = p.strip_prefix(base).unwrap().display().to_string();
            let m = fs::symlink_metadata(p).unwrap();
            if m.file_type().is_symlink() {
                out.insert(rel, format!("-> {}", fs::read_link(p).unwrap().display()));
            } else if m.is_dir() {
                out.insert(rel, "dir".into());
                for e in fs::read_dir(p).unwrap() {
                    walk(base, &e.unwrap().path(), out);
                }
            } else {
                out.insert(rel, fs::read_to_string(p).unwrap_or_default());
            }
        }
        let mut out = BTreeMap::new();
        walk(root, root, &mut out);
        out
    }

    #[test]
    fn link_creates_missing_main_items_with_valid_content() {
        let (_t, main, acct) = tmp();
        link_item(&main, &acct, "claude", SharedItem::Settings).unwrap();
        assert_eq!(
            fs::read_to_string(main.join("settings.json")).unwrap(),
            "{}\n"
        );
        assert!(main.join("hooks").is_dir());
        assert!(is_link(&acct.join("settings.json")));
        assert_eq!(
            fs::read_link(acct.join("settings.json")).unwrap(),
            main.join("settings.json")
        );
        // A second link is a no-op.
        assert!(
            link_item(&main, &acct, "claude", SharedItem::Settings)
                .unwrap()
                .is_empty()
        );
    }

    #[test]
    fn unshare_makes_an_owned_copy() {
        let (_t, main, acct) = tmp();
        fs::write(main.join("CLAUDE.md"), "a").unwrap();
        fs::create_dir_all(main.join("projects/p")).unwrap();
        fs::write(main.join("projects/p/m.md"), "mem").unwrap();
        link_item(&main, &acct, "claude", SharedItem::Instructions).unwrap();
        link_item(&main, &acct, "claude", SharedItem::Memory).unwrap();
        unshare_item(&acct, "claude", SharedItem::Instructions).unwrap();
        unshare_item(&acct, "claude", SharedItem::Memory).unwrap();
        fs::write(main.join("CLAUDE.md"), "b").unwrap();
        assert!(!is_link(&acct.join("CLAUDE.md")));
        assert_eq!(fs::read_to_string(acct.join("CLAUDE.md")).unwrap(), "a");
        assert!(!is_link(&acct.join("projects")));
        assert_eq!(
            fs::read_to_string(acct.join("projects/p/m.md")).unwrap(),
            "mem"
        );
        assert!(owns_copy(&main, &acct, "claude", SharedItem::Memory));
    }

    #[test]
    fn reshare_needs_confirmation_then_links() {
        let (_t, main, acct) = tmp();
        fs::write(main.join("CLAUDE.md"), "a").unwrap();
        link_item(&main, &acct, "claude", SharedItem::Instructions).unwrap();
        unshare_item(&acct, "claude", SharedItem::Instructions).unwrap();
        // The account edits its copy (on Windows a copy that still matches counts as linked).
        fs::write(acct.join("CLAUDE.md"), "mine").unwrap();
        assert!(matches!(
            reshare_item(&main, &acct, "claude", SharedItem::Instructions, false),
            Err(ReshareError::NeedsConfirmation)
        ));
        assert!(!is_link(&acct.join("CLAUDE.md")));
        reshare_item(&main, &acct, "claude", SharedItem::Instructions, true).unwrap();
        assert_eq!(fs::read_to_string(acct.join("CLAUDE.md")).unwrap(), "a");
        #[cfg(unix)]
        assert!(is_link(&acct.join("CLAUDE.md")));
        let backups: Vec<_> = fs::read_dir(&acct)
            .unwrap()
            .filter_map(|e| e.ok())
            .filter(|e| {
                e.file_name()
                    .to_string_lossy()
                    .starts_with("CLAUDE.md.unshared-")
            })
            .collect();
        assert_eq!(backups.len(), 1);
    }

    #[cfg(unix)]
    #[test]
    fn health_check_repairs_broken_links_and_keeps_real_files() {
        let (_t, main, acct) = tmp();
        std::os::unix::fs::symlink(main.join("gone"), acct.join("projects")).unwrap();
        fs::create_dir_all(acct.join("skills")).unwrap();
        fs::write(acct.join("skills/mine.md"), "x").unwrap();
        let problems = health_check(
            &main,
            &acct,
            "claude",
            &[SharedItem::Memory, SharedItem::Skills],
        )
        .unwrap();
        assert!(problems.contains(&Problem {
            item: SharedItem::Memory,
            path: "projects".into(),
            issue: "relinked"
        }));
        assert!(problems.contains(&Problem {
            item: SharedItem::Skills,
            path: "skills".into(),
            issue: "real_file_kept"
        }));
        assert_eq!(
            fs::read_link(acct.join("projects")).unwrap(),
            main.join("projects")
        );
        assert_eq!(
            fs::read_to_string(acct.join("skills/mine.md")).unwrap(),
            "x"
        );
        assert!(is_link(&acct.join("agents")));
    }

    #[test]
    fn credentials_are_never_shared() {
        for p in ["claude", "codex", "replay"] {
            for i in SharedItem::ALL {
                for e in entries(p, i) {
                    assert!(
                        ![".credentials.json", "auth.json", ".claude.json"].contains(&e.name())
                    );
                }
            }
        }
    }

    #[test]
    fn main_files_are_untouched_by_unshare_and_health_check() {
        let (_t, main, acct) = tmp();
        fs::write(main.join("AGENTS.md"), "rules").unwrap();
        fs::create_dir_all(main.join("sessions/2026")).unwrap();
        fs::write(main.join("sessions/2026/s.jsonl"), "{}").unwrap();
        fs::write(main.join("auth.json"), "secret").unwrap();
        for i in SharedItem::ALL {
            link_item(&main, &acct, "codex", i).unwrap();
        }
        let before = snapshot(&main);
        health_check(&main, &acct, "codex", &SharedItem::ALL).unwrap();
        unshare_item(&acct, "codex", SharedItem::Memory).unwrap();
        unshare_item(&acct, "codex", SharedItem::Instructions).unwrap();
        assert_eq!(snapshot(&main), before);
        assert!(fs::symlink_metadata(acct.join("auth.json")).is_err());
    }

    #[cfg(windows)]
    #[test]
    fn junction_under_a_differently_cased_path_is_kept() {
        let (_t, main, acct) = tmp();
        link_item(&main, &acct, "claude", SharedItem::Memory).unwrap();
        // The same folders, named with another case: the junction stores the canonical path.
        let upper = |p: &Path| PathBuf::from(p.to_string_lossy().to_uppercase());
        assert!(
            link_item(&upper(&main), &upper(&acct), "claude", SharedItem::Memory)
                .unwrap()
                .is_empty()
        );
        assert!(
            health_check(&upper(&main), &acct, "claude", &[SharedItem::Memory])
                .unwrap()
                .is_empty()
        );
    }

    #[cfg(windows)]
    fn can_symlink(dir: &Path) -> bool {
        let src = dir.join(".probe-src");
        fs::write(&src, "").unwrap();
        let probe = dir.join(".probe");
        let ok = std::os::windows::fs::symlink_file(&src, &probe).is_ok();
        let _ = fs::remove_file(&probe);
        let _ = fs::remove_file(&src);
        ok
    }

    #[cfg(windows)]
    #[test]
    fn file_entry_is_a_symlink_when_allowed_windows() {
        let (_t, main, acct) = tmp();
        fs::write(main.join("CLAUDE.md"), "a").unwrap();
        let allowed = can_symlink(&acct);
        link_item(&main, &acct, "claude", SharedItem::Instructions).unwrap();
        assert_eq!(is_link(&acct.join("CLAUDE.md")), allowed);
        assert_eq!(fs::read_to_string(acct.join("CLAUDE.md")).unwrap(), "a");
        assert!(
            link_item(&main, &acct, "claude", SharedItem::Instructions)
                .unwrap()
                .is_empty()
        );
        assert!(!owns_copy(&main, &acct, "claude", SharedItem::Instructions));
    }

    #[cfg(windows)]
    #[test]
    fn file_copy_matching_main_counts_as_linked_windows() {
        let (_t, main, acct) = tmp();
        fs::write(main.join("CLAUDE.md"), "a").unwrap();
        // What `link_or_copy` leaves when a file symlink is not allowed.
        fs::copy(main.join("CLAUDE.md"), acct.join("CLAUDE.md")).unwrap();
        assert!(
            link_item(&main, &acct, "claude", SharedItem::Instructions)
                .unwrap()
                .is_empty()
        );
        assert!(!owns_copy(&main, &acct, "claude", SharedItem::Instructions));
        reshare_item(&main, &acct, "claude", SharedItem::Instructions, false).unwrap();
        let moved_aside = fs::read_dir(&acct)
            .unwrap()
            .filter_map(|e| e.ok())
            .any(|e| e.file_name().to_string_lossy().contains(".unshared-"));
        assert!(!moved_aside);
        assert_eq!(fs::read_to_string(acct.join("CLAUDE.md")).unwrap(), "a");
    }

    #[cfg(windows)]
    #[test]
    fn health_check_refreshes_a_stale_file_copy_windows() {
        let (_t, main, acct) = tmp();
        fs::write(main.join("CLAUDE.md"), "a").unwrap();
        fs::copy(main.join("CLAUDE.md"), acct.join("CLAUDE.md")).unwrap();
        // The provider CLI writes to the account copy, not to main.
        fs::write(acct.join("CLAUDE.md"), "edited by the CLI").unwrap();
        let problems = health_check(&main, &acct, "claude", &[SharedItem::Instructions]).unwrap();
        assert_eq!(problems.len(), 1);
        assert_eq!(problems[0].issue, "copy_refreshed");
        assert_eq!(problems[0].item, SharedItem::Instructions);
        assert!(problems[0].path.starts_with("CLAUDE.md.unshared-"));
        assert_eq!(
            fs::read_to_string(acct.join(&problems[0].path)).unwrap(),
            "edited by the CLI"
        );
        assert_eq!(fs::read_to_string(acct.join("CLAUDE.md")).unwrap(), "a");
        assert!(!acct.join(".CLAUDE.md.refreshing").exists());
        assert_eq!(fs::read_to_string(main.join("CLAUDE.md")).unwrap(), "a");
        // In sync now: a second check reports nothing.
        assert!(
            health_check(&main, &acct, "claude", &[SharedItem::Instructions])
                .unwrap()
                .is_empty()
        );
    }

    #[cfg(windows)]
    #[test]
    fn health_check_keeps_a_copy_it_cannot_move_and_checks_the_rest_windows() {
        use std::os::windows::fs::OpenOptionsExt;
        let (_t, main, acct) = tmp();
        fs::write(main.join("CLAUDE.md"), "a").unwrap();
        fs::write(acct.join("CLAUDE.md"), "edited by the CLI").unwrap();
        // Opened with no sharing: the copy cannot be renamed while this handle lives.
        let lock = fs::OpenOptions::new()
            .read(true)
            .share_mode(0)
            .open(acct.join("CLAUDE.md"))
            .unwrap();
        let problems = health_check(
            &main,
            &acct,
            "claude",
            &[SharedItem::Instructions, SharedItem::Memory],
        )
        .unwrap();
        assert_eq!(
            problems,
            vec![Problem {
                item: SharedItem::Instructions,
                path: "CLAUDE.md".into(),
                issue: "copy_refresh_failed",
            }]
        );
        // The other item was still linked.
        assert!(is_link(&acct.join("projects")));
        assert!(!acct.join(".CLAUDE.md.refreshing").exists());
        drop(lock);
        assert_eq!(
            fs::read_to_string(acct.join("CLAUDE.md")).unwrap(),
            "edited by the CLI"
        );
        let moved_aside = fs::read_dir(&acct)
            .unwrap()
            .filter_map(|e| e.ok())
            .any(|e| e.file_name().to_string_lossy().contains(".unshared-"));
        assert!(!moved_aside);
    }
}
