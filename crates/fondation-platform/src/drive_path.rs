//! Paths that come from outside (a request, a model, a link in a repository), resolved without
//! ever opening a network share, a device or a volume.
//!
//! Windows signs in to a server as soon as a path names it (`\\host\share`, also through a link
//! on a drive), so the question is asked on the text, before the disk is touched, and again at
//! each link of the way. [`real_path`] accepts drives only; [`check`] also lets through what is
//! in a folder the user added, a project on a share for instance.

use std::collections::VecDeque;
use std::ffi::OsString;
use std::io::ErrorKind;
use std::path::{Component, Path, PathBuf};

/// Links followed in one resolution before giving up (the kernel's `MAXSYMLINKS` is 32).
const MAX_LINKS: usize = 40;

/// The refusal of a prefix that is not a drive.
const NOT_A_DRIVE: &str =
    "only drive paths are supported (not a device, volume or network share path)";

/// Walks an absolute path one component at a time. `out` holds only real folders (no link,
/// no `.` or `..`), so `..` is a plain pop, and a link's target is spliced in front of the
/// components still to walk. Missing components are kept as written; each one is still
/// checked, so a link reached after `missing/..` is followed. On Windows only drive paths
/// (`C:\`, `\\?\C:\`) are resolved: a device (`\\.\`, `\\?\GLOBALROOT`), volume
/// (`\\?\Volume{...}`) or share (`\\server\share`, `\\?\UNC\`) path is refused, as given or as
/// a link's target.
pub fn real_path(path: &Path) -> Result<PathBuf, String> {
    walk(path, None)
}

/// Whether `path` may be opened as it is: `Ok` when every folder and link on its way is on a
/// drive, or inside one of `roots` (the folders the user added: projects, worktrees). An error
/// says why, and nothing outside a drive or a root was opened to find it. A part that does not
/// exist is not an error. macOS and Linux: always `Ok`, without looking.
///
/// `path` must be absolute: test it after `~` and the base folder are applied, since
/// `base.join(r"\\host\s")` is the share.
pub fn check(path: &Path, roots: &[PathBuf]) -> Result<(), String> {
    #[cfg(windows)]
    {
        use std::path::Prefix;
        if !path.is_absolute() {
            return Err("path is not absolute".into());
        }
        let verbatim = matches!(
            path.components().next(),
            Some(Component::Prefix(p)) if matches!(
                p.kind(),
                Prefix::VerbatimDisk(_) | Prefix::VerbatimUNC(..) | Prefix::Verbatim(_)
            )
        );
        // Windows applies `..` to the text before it opens anything, so the path judged must be
        // that text; after `\\?\` it does not, and `..` is a name nothing has.
        let text = if verbatim {
            if path.components().any(|c| c == Component::ParentDir) {
                return Err("`..` has no meaning in a verbatim path".into());
            }
            path.to_path_buf()
        } else {
            std::path::absolute(path).map_err(|e| format!("cannot read the path: {e}"))?
        };
        walk(&text, Some(roots)).map(drop)
    }
    #[cfg(not(windows))]
    {
        let _ = (path, roots);
        Ok(())
    }
}

/// Whether the text of `path` names a folder of a drive or of a share (not a device, a volume, or
/// a drive without its root), for a folder the user adds. macOS and Linux: always.
pub fn is_folder_place(path: &Path) -> bool {
    #[cfg(windows)]
    {
        let no_parent: PathBuf = path
            .components()
            .filter(|c| *c != Component::ParentDir)
            .collect();
        place_and_names(&no_parent).is_some()
    }
    #[cfg(not(windows))]
    {
        let _ = path;
        true
    }
}

/// Whether `name`, which comes from outside, may be joined to a folder: one component, which stays
/// in that folder. Windows: also a name it creates as written (`C:x` replaces the folder, `x:y` is
/// a stream of `x`, `NUL` a device, `x.` becomes `x`).
pub fn is_plain_name(name: &str) -> bool {
    let mut parts = Path::new(name).components();
    let one = matches!(parts.next(), Some(Component::Normal(_))) && parts.next().is_none();
    #[cfg(windows)]
    let one = one
        && !name.contains(|c: char| c.is_control() || r#"\:*?"<>|"#.contains(c))
        && !changed_by_windows(name.as_ref())
        && !is_device_name(name.as_ref());
    one && !name.contains('/')
}

/// [`real_path`] (`roots` is `None`) or the walk of [`check`], where `roots` are taken as they
/// are: they are the only places off a drive where something is opened.
fn walk(path: &Path, roots: Option<&[PathBuf]>) -> Result<PathBuf, String> {
    let as_given = roots.is_some();
    let roots = roots.unwrap_or_default();
    let mut todo: VecDeque<Part> = VecDeque::new();
    let mut out = PathBuf::from("/");
    enter(&mut todo, &mut out, path, roots)?;
    let mut links = 0;
    // The last absolute link followed is a junction: Windows applies a later relative target to
    // the text that led there, this walk to the folder the junction leads to.
    #[cfg(windows)]
    let mut junction = false;
    let _ = as_given;
    while let Some(part) = todo.pop_front() {
        match part {
            Part::Root(prefix) => out = root_dir(prefix, &out),
            Part::Parent => {
                out.pop();
            }
            Part::Name(name) => {
                let next = out.join(&name);
                // A colon is never part of a Windows name: `x:s` and `x::$DATA` are streams of
                // `x`, which the rules on names would not see. A device name is a file or a
                // folder only where one is on disk (Windows 11 allows `aux`, `con.txt`).
                // A `/` in a name (`\\?\C:\link/../x`) is a separator for the next program that
                // reads the path, so it would act on another folder than the one judged.
                #[cfg(windows)]
                if name.to_string_lossy().contains([':', '/'])
                    || (is_device_name(&name)
                        && !crate::fs_identity::is_on_disk(&next).unwrap_or(false))
                {
                    return Err(windows_name_refusal(&name));
                }
                #[cfg(windows)]
                if !on_drive(&next) && below_root(&next, roots).is_none() {
                    return Err(NOT_A_DRIVE.into());
                }
                match std::fs::symlink_metadata(&next) {
                    Ok(meta) if meta.file_type().is_symlink() => {
                        links += 1;
                        if links > MAX_LINKS {
                            return Err("too many levels of symbolic links".into());
                        }
                        let target = std::fs::read_link(&next)
                            .map_err(|e| format!("cannot read a symbolic link: {}", e.kind()))?;
                        // The kernel applies a `..` that follows a name to the text of the target,
                        // this walk to the folder it leads to: a caller that opens the path as
                        // given ([`check`]) would not get the place judged.
                        #[cfg(windows)]
                        if as_given && parent_after_name(&target) {
                            return Err("a link's target climbs out of a folder it names".into());
                        }
                        #[cfg(windows)]
                        if target.is_absolute() {
                            junction = !crate::fs_identity::is_symlink(&next);
                        } else if as_given
                            && junction
                            && target
                                .components()
                                .any(|c| matches!(c, Component::ParentDir | Component::RootDir))
                        {
                            return Err("a link behind a junction leaves its folder".into());
                        }
                        enter(&mut todo, &mut out, &target, roots)?;
                    }
                    Ok(_) => out = on_disk(&out, next),
                    #[cfg(windows)]
                    Err(e) if missing(&e) && changed_by_windows(&name) => {
                        return Err(windows_name_refusal(&name));
                    }
                    Err(e) if missing(&e) => out = next,
                    Err(e) => return Err(format!("cannot resolve the path: {}", e.kind())),
                }
            }
        }
    }
    Ok(out)
}

/// `next` (an existing component under `out`) as it is named on disk. Windows: a name that
/// may be an 8.3 alias (`PROGRA~1`, `ONEDRI~1`: Windows makes every alias with a `~`) or that
/// ends with the dot or space Windows drops (`OneDrive.`) becomes the long name of what it
/// opens, so the folder rules see the folder it names; a name that cannot be read is kept as
/// written. Other names are kept, and case is ignored where paths are compared. An alias set
/// by hand without `~` (`fsutil file setshortname`, administrators only) is not looked up:
/// protected folders still match it by identity, and an allowed folder written so does not
/// match (a card). Unix: `next`.
fn on_disk(out: &Path, next: PathBuf) -> PathBuf {
    #[cfg(windows)]
    if next
        .file_name()
        .and_then(|n| n.to_str())
        .is_none_or(may_be_an_alias)
        && let Some(name) = crate::fs_identity::disk_name(&next)
    {
        return out.join(name);
    }
    let _ = out;
    next
}

/// A name Windows may resolve to another one: with a `~` (an 8.3 alias), or ending with a dot
/// or a space.
#[cfg(windows)]
fn may_be_an_alias(name: &str) -> bool {
    name.contains('~') || name.ends_with(['.', ' '])
}

/// A name Windows would not create as written: it drops a trailing dot or space (`.aws.` is
/// made as `.aws`). Refused when no such part exists, so a missing credential folder cannot be
/// reached under another spelling.
#[cfg(windows)]
fn changed_by_windows(name: &std::ffi::OsStr) -> bool {
    name.to_string_lossy().ends_with(['.', ' '])
}

/// A device name (`CON`, `PRN`, `AUX`, `NUL`, `CONIN$`, `CONOUT$`, `COM1`..`COM9`,
/// `LPT1`..`LPT9`, also with the superscript digits), alone or with an extension and trailing
/// dots or spaces. Refused where no file or folder of that name exists: Windows would open the
/// device, not a file of that name (Windows 11 lets a real `aux` folder or `con.txt` exist).
#[cfg(windows)]
fn is_device_name(name: &std::ffi::OsStr) -> bool {
    let name = name.to_string_lossy();
    let stem = name.split('.').next().unwrap_or("").trim_end_matches(' ');
    let upper = stem.to_ascii_uppercase();
    if matches!(
        upper.as_str(),
        "CON" | "PRN" | "AUX" | "NUL" | "CONIN$" | "CONOUT$"
    ) {
        return true;
    }
    let mut chars = stem.chars();
    let head: String = chars
        .by_ref()
        .take(3)
        .collect::<String>()
        .to_ascii_uppercase();
    let digit: Vec<char> = chars.collect();
    (head == "COM" || head == "LPT")
        && matches!(digit.as_slice(), [d] if ('1'..='9').contains(d) || matches!(d, '¹' | '²' | '³'))
}

#[cfg(windows)]
fn windows_name_refusal(name: &std::ffi::OsStr) -> String {
    format!(
        "{:?} cannot be used on Windows: a name ending with a dot or a space, holding a colon or a slash, \
         or naming a device (CON, NUL, COM1...) is not created as written; use the name without it",
        name
    )
}

/// One step of the walk (`.` is dropped when the path is split).
enum Part {
    /// The root folder, with the drive or share it names (Windows); `None` keeps the current one.
    Root(Option<OsString>),
    Parent,
    Name(OsString),
}

/// Puts the components of `path` in front of `todo`, a root first when it is absolute. Refuses
/// a Windows prefix that is not a drive, and a drive without its root (`C:x`).
fn push_front(todo: &mut VecDeque<Part>, path: &Path) -> Result<(), String> {
    let mut prefix = None;
    let mut parts: Vec<Part> = Vec::new();
    for c in path.components() {
        match c {
            Component::RootDir => parts.push(Part::Root(prefix.take())),
            Component::ParentDir => parts.push(Part::Parent),
            Component::Normal(name) => parts.push(Part::Name(name.to_os_string())),
            Component::Prefix(p) => {
                prefix = Some(normalized_prefix(p).ok_or(NOT_A_DRIVE)?);
            }
            Component::CurDir => {}
        }
    }
    if prefix.is_some() {
        return Err("a path must name the root of its drive (C:\\x, not C:x)".into());
    }
    for part in parts.into_iter().rev() {
        todo.push_front(part);
    }
    Ok(())
}

/// The component does not exist, or a parent is a regular file: nothing to follow.
fn missing(e: &std::io::Error) -> bool {
    matches!(e.kind(), ErrorKind::NotFound | ErrorKind::NotADirectory)
}

/// `/` on Unix. Windows: `prefix` (or the drive of `current` when `None`) then `\`.
fn root_dir(prefix: Option<OsString>, current: &Path) -> PathBuf {
    if cfg!(not(windows)) {
        let _ = (prefix, current);
        return PathBuf::from("/");
    }
    let prefix = prefix.or_else(|| match current.components().next() {
        // On a share (a root of [`check`]), a rooted link target stays on that share.
        Some(Component::Prefix(p)) => {
            normalized_prefix(p).or_else(|| Some(p.as_os_str().to_os_string()))
        }
        _ => None,
    });
    let mut root = PathBuf::from(prefix.unwrap_or_default());
    root.push(std::path::MAIN_SEPARATOR_STR);
    root
}

/// A drive as `C:` whatever its spelling (`\\?\c:` from `canonicalize`, `c:`), so that two
/// resolved paths on one drive compare equal. `None` for any other prefix (device, volume,
/// `GLOBALROOT`, share): those are not resolved, so the policy fails closed on them.
fn normalized_prefix(p: std::path::PrefixComponent<'_>) -> Option<OsString> {
    use std::path::Prefix;
    match p.kind() {
        Prefix::Disk(d) | Prefix::VerbatimDisk(d) => Some(OsString::from(format!(
            "{}:",
            char::from(d.to_ascii_uppercase())
        ))),
        _ => None,
    }
}

/// Puts `path` in front of `todo`. A path in one of `roots` starts from that root, taken as it
/// is (Windows only).
fn enter(
    todo: &mut VecDeque<Part>,
    out: &mut PathBuf,
    path: &Path,
    roots: &[PathBuf],
) -> Result<(), String> {
    #[cfg(windows)]
    if let Some((root, rest)) = below_root(path, roots) {
        *out = root;
        for name in rest.into_iter().rev() {
            todo.push_front(Part::Name(name));
        }
        return Ok(());
    }
    let _ = (out, roots);
    push_front(todo, path)
}

/// Whether `path` starts with a drive.
#[cfg(windows)]
fn on_drive(path: &Path) -> bool {
    matches!(path.components().next(), Some(Component::Prefix(p)) if normalized_prefix(p).is_some())
}

/// Whether a `..` of `path` comes after a name.
#[cfg(windows)]
fn parent_after_name(path: &Path) -> bool {
    path.components()
        .skip_while(|c| !matches!(c, Component::Normal(_)))
        .any(|c| c == Component::ParentDir)
}

/// The root of `roots` that holds `path` (or is it) and the names below it, decided on the text
/// alone: same drive or same share, then the same names by Windows' case rule. `None` for a
/// path with `..`, whose text does not say where it leads.
#[cfg(windows)]
fn below_root(path: &Path, roots: &[PathBuf]) -> Option<(PathBuf, Vec<OsString>)> {
    use crate::fs_identity::same_name;
    let (place, names) = place_and_names(path)?;
    roots.iter().find_map(|root| {
        let (root_place, root_names) = place_and_names(root)?;
        (same_name(&place, &root_place)
            && names.len() >= root_names.len()
            && names.iter().zip(&root_names).all(|(a, b)| same_name(a, b)))
        .then(|| (root.clone(), names[root_names.len()..].to_vec()))
    })
}

/// `path` cut into what it is on (`C:`, `\\server\share`, whatever the spelling) and its names.
/// `None` for a device, a volume, a path without its root, or one with `..`.
#[cfg(windows)]
fn place_and_names(path: &Path) -> Option<(OsString, Vec<OsString>)> {
    use std::path::Prefix;
    let mut parts = path.components();
    let Some(Component::Prefix(p)) = parts.next() else {
        return None;
    };
    let place = match p.kind() {
        // `//?/x` reads as a share of a server named `?`: a device path in disguise.
        Prefix::UNC(server, _) if server == "?" || server == "." => return None,
        Prefix::UNC(server, share) | Prefix::VerbatimUNC(server, share) => {
            let mut s = OsString::from(r"\\");
            s.push(server);
            s.push(r"\");
            s.push(share);
            s
        }
        _ => normalized_prefix(p)?,
    };
    if parts.next() != Some(Component::RootDir) {
        return None;
    }
    let names = parts
        .map(|c| match c {
            Component::Normal(n) => Some(n.to_os_string()),
            _ => None,
        })
        .collect::<Option<Vec<_>>>()?;
    Some((place, names))
}

#[cfg(test)]
mod tests {
    #[test]
    fn a_plain_name_is_one_component() {
        use super::is_plain_name;
        for ok in ["x", "photo 1.png", ".env", "a..b", "nulle", "thr_01"] {
            assert!(is_plain_name(ok), "{ok}");
        }
        for bad in ["", ".", "..", "a/b", "../x", "/x", "x/"] {
            assert!(!is_plain_name(bad), "{bad}");
        }
        #[cfg(windows)]
        for bad in [
            "C:x", "x:stream", "NUL", "nul.txt", "com1", "x.", "x ", r"a\b", "a?", "a\nb",
        ] {
            assert!(!is_plain_name(bad), "{bad}");
        }
    }

    /// macOS and Linux: the check never refuses and never looks.
    #[cfg(unix)]
    #[test]
    fn unix_paths_are_never_refused() {
        use super::*;
        for raw in ["//host/share/x", "/nope/x", "rel", ""] {
            assert!(check(Path::new(raw), &[]).is_ok(), "{raw}");
        }
    }

    #[cfg(windows)]
    mod windows {
        use super::super::*;
        use crate::test_support::{OnCi, skip};

        fn share() -> PathBuf {
            PathBuf::from(r"\\fondation-no-such-host\s\proj")
        }

        #[test]
        fn shares_devices_and_verbatim_forms_are_refused() {
            let tmp = tempfile::tempdir().unwrap();
            for raw in [
                r"\\fondation-no-such-host\s\x.png",
                "//fondation-no-such-host/s/x.png",
                r"\/fondation-no-such-host/s\x.png",
                r"\\?\UNC\fondation-no-such-host\s\x.png",
                r"\\.\PhysicalDrive0",
                r"\\.\UNC\fondation-no-such-host\s\x.png",
                r"\\?\GLOBALROOT\Device\Mup\fondation-no-such-host\s\x.png",
                r"\\?\Volume{00000000-0000-0000-0000-000000000000}\x",
                "//?/UNC/fondation-no-such-host/s/x.png",
                "//./pipe/x",
                r"C:x.png",
                r"\x.png",
                "x.png",
                r"C:\Windows\NUL",
                r"C:\Windows\win.ini::$DATA",
                r"\\?\C:\Windows\..\x",
                r"\\?\C:\Windows/../x",
            ] {
                let after_join = tmp.path().join(raw);
                assert!(check(Path::new(raw), &[]).is_err(), "{raw}");
                // The join replaces the base, or keeps its drive and the path is an ordinary one.
                if !after_join.starts_with(tmp.path()) && after_join.is_absolute() {
                    let share = !matches!(raw, r"\x.png");
                    assert_eq!(check(&after_join, &[]).is_err(), share, "{raw}");
                }
            }
            for ok in [
                tmp.path().join("missing").join("x.png"),
                tmp.path().join("a").join("..").join("x.png"),
                std::fs::canonicalize(tmp.path()).unwrap(),
            ] {
                assert!(check(&ok, &[]).is_ok(), "{ok:?}: {:?}", check(&ok, &[]));
            }
        }

        /// A folder of the user on a share is known by its text, whatever the spelling, and
        /// nothing beside it is.
        #[test]
        fn a_root_on_a_share_is_known_by_its_text() {
            let roots = [share()];
            let below = |raw: &str| below_root(Path::new(raw), &roots).map(|(_, rest)| rest.len());
            assert_eq!(below(r"\\fondation-no-such-host\s\proj"), Some(0));
            assert_eq!(below(r"\\Fondation-No-Such-Host\S\PROJ\a\b"), Some(2));
            assert_eq!(below("//fondation-no-such-host/s/proj/a"), Some(1));
            assert_eq!(below(r"\\?\UNC\fondation-no-such-host\s\proj\a"), Some(1));
            assert_eq!(below(r"\\fondation-no-such-host\s\project"), None);
            assert_eq!(below(r"\\fondation-no-such-host\s\proj\..\x"), None);
            assert_eq!(below(r"\\fondation-no-such-host\t\proj"), None);
            assert_eq!(below(r"\\other\s\proj"), None);
            assert_eq!(below(r"C:\s\proj"), None);
            // `..` is applied to the text before the question is asked.
            let out = share().join("a").join("..").join("..").join("x");
            assert_eq!(check(&out, &roots).unwrap_err(), NOT_A_DRIVE);
        }

        /// The link itself is read, its target is not opened: the refusal is the one of the text.
        #[test]
        fn a_link_to_a_share_is_refused_before_it_is_opened() {
            let tmp = tempfile::tempdir().unwrap();
            let link = tmp.path().join("docs");
            let target = r"\\fondation-no-such-host\s";
            if let Err(e) = std::os::windows::fs::symlink_dir(target, &link) {
                // A standard account without Developer Mode cannot make one; the CI account can.
                skip(
                    OnCi::Has,
                    &format!("this account may not make a symlink: {e}"),
                );
                return;
            }
            let root = [tmp.path().to_path_buf()];
            for roots in [&[][..], &root[..]] {
                let e = check(&link.join("x.png"), roots).unwrap_err();
                assert_eq!(e, NOT_A_DRIVE);
            }
            // A link to a drive is followed, and one that climbs through a name is refused.
            let real = tmp.path().join("real");
            std::fs::create_dir(&real).unwrap();
            std::os::windows::fs::symlink_dir(&real, tmp.path().join("in")).unwrap();
            assert!(check(&tmp.path().join("in").join("x"), &root).is_ok());
            std::os::windows::fs::symlink_dir(r"docs\..\real", tmp.path().join("odd")).unwrap();
            assert!(check(&tmp.path().join("odd").join("x"), &root).is_err());
        }

        /// Windows applies the `..` of a link behind a junction to the text that led to it: here
        /// `b\j2\lnk` is `b\y`, which leads to `good`, and not the missing `a\y`.
        #[test]
        fn a_link_that_climbs_behind_a_junction_is_refused() {
            use std::os::windows::fs::symlink_dir;
            let tmp = tempfile::tempdir().unwrap();
            let t = |rel: &str| tmp.path().join(rel);
            for d in [r"a\real2", r"a\sub", "b", "good"] {
                std::fs::create_dir_all(t(d)).unwrap();
            }
            std::fs::write(t(r"good\f.txt"), "x").unwrap();
            crate::windows::make_junction(&t(r"a\real2"), &t(r"b\j2")).unwrap();
            if let Err(e) = symlink_dir(r"..\y", t(r"a\real2\lnk")) {
                skip(
                    OnCi::Has,
                    &format!("this account may not make a symlink: {e}"),
                );
                return;
            }
            symlink_dir(t("good"), t(r"b\y")).unwrap();
            let climbs = t(r"b\j2\lnk\f.txt");
            assert_eq!(std::fs::read_to_string(&climbs).unwrap(), "x");
            let e = check(&climbs, &[]).unwrap_err();
            assert!(e.contains("junction"), "{e}");
            // The same link reached without the junction, or behind a symlink, is where the walk
            // says; so is one that goes down.
            assert!(check(&t(r"a\real2\lnk\f.txt"), &[]).is_ok());
            symlink_dir(t(r"a\real2"), t(r"b\s2")).unwrap();
            assert!(check(&t(r"b\s2\lnk\f.txt"), &[]).is_ok());
            std::fs::create_dir(t(r"a\real2\in")).unwrap();
            symlink_dir("in", t(r"a\real2\down")).unwrap();
            assert!(check(&t(r"b\j2\down\f.txt"), &[]).is_ok());
            symlink_dir(r"\x", t(r"a\real2\top")).unwrap();
            assert!(check(&t(r"b\j2\top\f.txt"), &[]).is_err());
        }

        /// A project really on a share (the administrative one of this machine) is opened, and a
        /// link of it to another share is not followed.
        #[test]
        fn a_project_on_a_share_is_walked_windows() {
            let tmp = tempfile::tempdir().unwrap();
            let real = std::fs::canonicalize(tmp.path()).unwrap();
            let text = real
                .to_str()
                .unwrap()
                .trim_start_matches(r"\\?\")
                .to_string();
            let proj = PathBuf::from(format!(r"\\localhost\{}$\{}", &text[..1], &text[3..]));
            if !proj.is_dir() {
                // Only an administrator reaches it, and a machine may have turned it off.
                skip(OnCi::MayLack, &format!("{} cannot be read", proj.display()));
                return;
            }
            std::fs::create_dir(real.join("src")).unwrap();
            let roots = [proj.clone()];
            assert!(check(&proj.join("src").join("a.rs"), &roots).is_ok());
            assert!(check(&proj.join("src"), &[]).is_err());
            assert!(check(proj.parent().unwrap(), &roots).is_err());
            if std::os::windows::fs::symlink_dir(r"\\fondation-no-such-host\s", real.join("out"))
                .is_ok()
            {
                let e = check(&proj.join("out").join("x"), &roots).unwrap_err();
                assert_eq!(e, NOT_A_DRIVE);
            }
        }

        #[test]
        fn a_folder_place_is_a_drive_or_a_share() {
            for ok in [
                r"C:\x",
                r"C:\x\..\y",
                r"\\?\C:\x",
                r"\\server\share\x",
                "//server/share/x",
                r"\\?\UNC\server\share\x",
            ] {
                assert!(is_folder_place(Path::new(ok)), "{ok}");
            }
            for bad in [
                r"\\.\C:\x",
                "//?/C:/x",
                r"\\?\GLOBALROOT\x",
                r"\\?\Volume{0}\x",
                "C:x",
                r"\x",
                "x",
            ] {
                assert!(!is_folder_place(Path::new(bad)), "{bad}");
            }
        }

        #[test]
        fn a_drive_without_its_root_is_no_link_target() {
            for raw in ["C:", "C:src"] {
                assert!(
                    push_front(&mut VecDeque::new(), Path::new(raw)).is_err(),
                    "{raw}"
                );
            }
        }
    }
}
