//! Path resolution for the native engine's file and shell tools.
//!
//! A path given by the model is resolved the way the kernel would walk it: `~` is the home
//! folder, a relative path starts at a base folder, and every symbolic link and `..` is resolved
//! before the policy judges where the path lands. Containment is compared component by
//! component on those resolved paths, never by string prefix.

use std::collections::VecDeque;
use std::ffi::OsString;
use std::io::ErrorKind;
use std::path::{Component, Path, PathBuf};

/// Links followed in one resolution before giving up (the kernel's `MAXSYMLINKS` is 32).
const MAX_LINKS: usize = 40;

/// Resolves `raw` as given by the model. Refuses a NUL byte, an empty path and the `~user`
/// form; expands `~` and `~/...` (also `~\...` on Windows) to `home`; starts a relative path at `base`; then resolves `.`,
/// `..` and every symbolic link along the way (a dangling link resolves to its target). The
/// part that does not exist yet is kept as written. `base` and `home` must be absolute.
pub fn resolve(base: &Path, raw: &str, home: &Path) -> Result<PathBuf, String> {
    if raw.contains('\0') {
        return Err("path contains a NUL byte".into());
    }
    if raw.is_empty() {
        return Err("path is empty".into());
    }
    let joined = if raw == "~" {
        home.to_path_buf()
    } else if let Some(rest) = fondation_platform::paths::strip_home_prefix(raw) {
        home.join(rest)
    } else if raw.starts_with('~') {
        return Err("only ~ and ~/ are supported, not ~user".into());
    } else {
        base.join(raw)
    };
    if !joined.is_absolute() {
        return Err("path is not absolute after expansion (base and home must be absolute)".into());
    }
    real_path(&joined)
}

/// True when `path` lies inside `root` (or is `root`), both resolved like [`resolve`] first,
/// compared component by component: `/a/bc` is not inside `/a/b`. A relative path or root, or
/// one that cannot be resolved, is never inside. See [`Ancestry::contains`] for Windows.
pub fn is_within(path: &Path, root: &Path) -> bool {
    Ancestry::of(path).is_some_and(|a| a.contains(root))
}

/// A resolved path and, on Windows, the identities of its existing ancestors, read once so
/// that one decision tests several folders against the same path.
pub struct Ancestry {
    path: PathBuf,
    /// `(number of components, identity)` of each existing ancestor, the path itself first.
    #[cfg(windows)]
    ids: Vec<(usize, fondation_platform::fs_identity::FileId)>,
}

impl Ancestry {
    /// `path` resolved like [`resolve`]; `None` when it cannot be.
    pub fn of(path: &Path) -> Option<Self> {
        canonical(path).map(Self::of_resolved)
    }

    /// A path already resolved (the policy's `real`).
    pub fn of_resolved(path: PathBuf) -> Self {
        #[cfg(windows)]
        {
            let parts: Vec<_> = path.components().collect();
            let ids = (1..=parts.len())
                .rev()
                .filter_map(|n| {
                    let prefix: PathBuf = parts[..n].iter().collect();
                    fondation_platform::fs_identity::file_id(&prefix, true)
                        .ok()
                        .map(|id| (n, id))
                })
                .collect();
            Self { path, ids }
        }
        #[cfg(unix)]
        {
            Self { path }
        }
    }

    /// Whether the path lies inside `root` (resolved first). Unix: component by component.
    /// Windows, as Windows names work: the deepest existing folder of `root` (`root` itself
    /// when it exists) must be one of the path's existing ancestors by identity (128-bit
    /// file id; with only the 64-bit index, the names must also agree under Windows' case
    /// rule), and the parts of `root` below it that do not exist must follow in the path,
    /// compared with Windows' case rule, or exactly in a case-sensitive folder. So a
    /// case-sensitive folder, or a name NTFS does not fold like the Kelvin sign, stays apart.
    pub fn contains(&self, root: &Path) -> bool {
        let Some(root) = canonical(root) else {
            return false;
        };
        #[cfg(unix)]
        {
            self.path.starts_with(root)
        }
        #[cfg(windows)]
        {
            self.contains_windows(&root)
        }
    }

    #[cfg(windows)]
    fn contains_windows(&self, root: &Path) -> bool {
        use fondation_platform::fs_identity::{file_id, is_case_sensitive_dir, same_name};
        let rc: Vec<_> = root.components().collect();
        let pc: Vec<_> = self.path.components().collect();
        let prefix = |parts: &[Component<'_>]| parts.iter().collect::<PathBuf>();
        let Some((k, base)) = (1..=rc.len())
            .rev()
            .find_map(|k| file_id(&prefix(&rc[..k]), true).ok().map(|id| (k, id)))
        else {
            return false;
        };
        let rest = &rc[k..];
        let exact = !rest.is_empty() && is_case_sensitive_dir(&prefix(&rc[..k]));
        let agree = |a: &[Component<'_>], b: &[Component<'_>]| {
            a.len() == b.len()
                && a.iter()
                    .zip(b)
                    .all(|(x, y)| same_name(x.as_os_str(), y.as_os_str()))
        };
        self.ids
            .iter()
            .filter(|(n, id)| *id == base && (id.is_exact() || agree(&pc[..*n], &rc[..k])))
            .any(|(n, _)| {
                let tail = &pc[*n..];
                tail.len() >= rest.len()
                    && rest.iter().zip(tail).all(|(r, p)| {
                        if exact {
                            r.as_os_str() == p.as_os_str()
                        } else {
                            same_name(r.as_os_str(), p.as_os_str())
                        }
                    })
            })
    }
}

/// An absolute path resolved like [`resolve`] (links and `..`), or `None` when it is relative
/// or cannot be resolved (a link loop, a folder that cannot be read, a Windows path that does
/// not name a drive).
pub(crate) fn canonical(path: &Path) -> Option<PathBuf> {
    if !path.is_absolute() {
        return None;
    }
    real_path(path).ok()
}

/// Walks an absolute path one component at a time. `out` holds only real folders (no link,
/// no `.` or `..`), so `..` is a plain pop, and a link's target is spliced in front of the
/// components still to walk. Missing components are kept as written; each one is still
/// checked, so a link reached after `missing/..` is followed. On Windows only drive paths
/// (`C:\`, `\\?\C:\`) are resolved: a device (`\\.\`, `\\?\GLOBALROOT`), volume
/// (`\\?\Volume{...}`) or share (`\\server\share`, `\\?\UNC\`) path is refused, as given or as
/// a link's target.
fn real_path(path: &Path) -> Result<PathBuf, String> {
    let mut todo: VecDeque<Part> = VecDeque::new();
    push_front(&mut todo, path)?;
    let mut out = PathBuf::from("/");
    let mut links = 0;
    while let Some(part) = todo.pop_front() {
        match part {
            Part::Root(prefix) => out = root_dir(prefix, &out),
            Part::Parent => {
                out.pop();
            }
            Part::Name(name) => {
                let next = out.join(&name);
                match std::fs::symlink_metadata(&next) {
                    Ok(meta) if meta.file_type().is_symlink() => {
                        links += 1;
                        if links > MAX_LINKS {
                            return Err("too many levels of symbolic links".into());
                        }
                        let target = std::fs::read_link(&next)
                            .map_err(|e| format!("cannot read a symbolic link: {}", e.kind()))?;
                        push_front(&mut todo, &target)?;
                    }
                    // A device name is a real file or folder where one exists (Windows 11
                    // allows `aux`, `con.txt`); anything else found there is the device.
                    #[cfg(windows)]
                    Ok(meta) if is_device_name(&name) && !meta.is_file() && !meta.is_dir() => {
                        return Err(windows_name_refusal(&name));
                    }
                    Ok(_) => out = on_disk(&out, next),
                    #[cfg(windows)]
                    Err(e)
                        if missing(&e) && (changed_by_windows(&name) || is_device_name(&name)) =>
                    {
                        return Err(windows_name_refusal(&name));
                    }
                    Err(e) if missing(&e) => out = next,
                    #[cfg(windows)]
                    Err(_) if is_device_name(&name) => return Err(windows_name_refusal(&name)),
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
        && let Some(name) = fondation_platform::fs_identity::disk_name(&next)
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
/// made as `.aws`) and reads a colon as a stream (`.kube::$INDEX_ALLOCATION` makes `.kube`).
/// Refused when no such part exists, so a missing credential folder cannot be reached under
/// another spelling.
#[cfg(windows)]
fn changed_by_windows(name: &std::ffi::OsStr) -> bool {
    let name = name.to_string_lossy();
    name.ends_with(['.', ' ']) || name.contains(':')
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
        "{:?} cannot be used on Windows: a name ending with a dot or a space, holding a colon, \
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
/// a Windows prefix that is not a drive.
fn push_front(todo: &mut VecDeque<Part>, path: &Path) -> Result<(), String> {
    let mut prefix = None;
    let mut parts: Vec<Part> = Vec::new();
    for c in path.components() {
        match c {
            Component::RootDir => parts.push(Part::Root(prefix.take())),
            Component::ParentDir => parts.push(Part::Parent),
            Component::Normal(name) => parts.push(Part::Name(name.to_os_string())),
            Component::Prefix(p) => {
                prefix = Some(normalized_prefix(p).ok_or(
                    "only drive paths are supported (not a device, volume or network share path)",
                )?);
            }
            Component::CurDir => {}
        }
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
        Some(Component::Prefix(p)) => normalized_prefix(p),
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

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use std::fs;
    #[cfg(unix)]
    use std::os::unix::fs::symlink;

    /// A temp folder, reached on Windows through its 8.3 alias when the volume makes one (a
    /// CI runner's temp folder is `C:\Users\RUNNER~1\...`), so these tests meet short names
    /// as the tools do there.
    pub(crate) struct TestDir {
        _dir: tempfile::TempDir,
        path: PathBuf,
    }

    impl TestDir {
        pub(crate) fn path(&self) -> &Path {
            &self.path
        }
    }

    pub(crate) fn tempdir() -> TestDir {
        // `FONDATION_TEST_TEMP` puts these folders on another volume (a ReFS Dev Drive, say)
        // without changing the account's temp folder.
        let mut builder = tempfile::Builder::new();
        builder.prefix("fondation-long-");
        let dir = match std::env::var_os("FONDATION_TEST_TEMP") {
            Some(base) => builder.tempdir_in(base),
            None => builder.tempdir(),
        }
        .unwrap();
        #[cfg(windows)]
        let path = fondation_platform::fs_identity::short_path(dir.path())
            .unwrap_or_else(|| dir.path().to_path_buf());
        #[cfg(unix)]
        let path = dir.path().to_path_buf();
        TestDir { _dir: dir, path }
    }

    /// `fs::canonicalize`, without the `\\?\` that Windows adds (resolved paths name a drive as
    /// `C:`).
    pub(crate) fn canon(p: &Path) -> PathBuf {
        let real = fs::canonicalize(p).unwrap();
        match real.to_str().and_then(|s| s.strip_prefix(r"\\?\")) {
            Some(plain) if cfg!(windows) => PathBuf::from(plain),
            _ => real,
        }
    }

    #[test]
    fn relative_starts_at_base_and_tilde_is_home() {
        let tmp = tempdir();
        let base = tmp.path().join("work");
        let home = tmp.path().join("home");
        fs::create_dir_all(&base).unwrap();
        fs::create_dir_all(&home).unwrap();
        assert_eq!(
            resolve(&base, "notes.md", &home).unwrap(),
            canon(&base).join("notes.md")
        );
        assert_eq!(
            resolve(&base, "./a/./b.txt", &home).unwrap(),
            canon(&base).join("a/b.txt")
        );
        assert_eq!(resolve(&base, "~", &home).unwrap(), canon(&home));
        assert_eq!(
            resolve(&base, "~/a.txt", &home).unwrap(),
            canon(&home).join("a.txt")
        );
        let abs = tmp.path().join("home/x.txt");
        assert_eq!(
            resolve(&base, abs.to_str().unwrap(), &home).unwrap(),
            canon(&home).join("x.txt")
        );
    }

    #[test]
    fn refuses_nul_empty_relative_base_and_tilde_user() {
        let tmp = tempdir();
        let base = tmp.path();
        // Windows: `~\x` is under home, `~user` still refused below.
        #[cfg(windows)]
        {
            std::fs::create_dir_all(base.join("h")).unwrap();
            let got = resolve(base, r"~\notes.txt", &base.join("h")).unwrap();
            assert_eq!(got, canon(&base.join("h")).join("notes.txt"));
        }
        assert!(resolve(base, "a\0b", base).is_err());
        assert!(resolve(base, "", base).is_err());
        assert!(resolve(Path::new("rel"), "a.txt", base).is_err());
        assert!(resolve(base, "~root/x", base).is_err());
        // A relative home cannot anchor `~`.
        assert!(resolve(base, "~/x", Path::new("rel")).is_err());
    }

    #[test]
    fn dotdot_climbs_out_of_base() {
        let tmp = tempdir();
        let base = tmp.path().join("a/b");
        fs::create_dir_all(&base).unwrap();
        assert_eq!(
            resolve(&base, "../../c/x.txt", &base).unwrap(),
            canon(tmp.path()).join("c/x.txt")
        );
        // `..` never climbs above the root.
        #[cfg(unix)]
        assert_eq!(
            resolve(&base, "/../../etc", &base).unwrap(),
            canon(Path::new("/etc"))
        );
    }

    #[cfg(unix)]
    #[test]
    fn symlinks_are_followed_at_every_step() {
        let tmp = tempdir();
        let inside = tmp.path().join("inside");
        let outside = tmp.path().join("outside");
        fs::create_dir_all(inside.join("sub")).unwrap();
        fs::create_dir_all(&outside).unwrap();
        symlink(&outside, inside.join("link")).unwrap();
        // Through a linked directory.
        assert_eq!(
            resolve(&inside, "link/x.txt", &inside).unwrap(),
            canon(&outside).join("x.txt")
        );
        // `..` after a link climbs from the link's target, as the kernel does.
        assert_eq!(
            resolve(&inside, "link/../y.txt", &inside).unwrap(),
            canon(tmp.path()).join("y.txt")
        );
        // A relative link target starts at the link's own folder.
        symlink("../outside/f.txt", inside.join("rel")).unwrap();
        assert_eq!(
            resolve(&inside, "rel", &inside).unwrap(),
            canon(&outside).join("f.txt")
        );
        // A dangling link to a file that does not exist yet still resolves to its target.
        symlink(outside.join("new.txt"), inside.join("dangling")).unwrap();
        assert_eq!(
            resolve(&inside, "dangling", &inside).unwrap(),
            canon(&outside).join("new.txt")
        );
        // A missing folder, then `..`, then a link: the link is still followed.
        assert_eq!(
            resolve(&inside, "missing/../link/z.txt", &inside).unwrap(),
            canon(&outside).join("z.txt")
        );
    }

    #[cfg(unix)]
    #[test]
    fn link_loops_are_refused() {
        let tmp = tempdir();
        symlink(tmp.path().join("b"), tmp.path().join("a")).unwrap();
        symlink(tmp.path().join("a"), tmp.path().join("b")).unwrap();
        assert!(resolve(tmp.path(), "a/x", tmp.path()).is_err());
    }

    /// Windows: the drive is kept, `..` stops at it, and `\\?\C:` or `c:` name the same drive.
    #[cfg(windows)]
    #[test]
    fn windows_drive_is_kept_and_normalized() {
        let tmp = tempdir();
        let base = tmp.path().join("a");
        fs::create_dir_all(&base).unwrap();
        let real = canon(&base);
        let drive = real.to_str().unwrap()[..2].to_string();
        assert_eq!(resolve(&base, "x.txt", &base).unwrap(), real.join("x.txt"));
        let up = r"..\".repeat(40) + "Windows";
        assert_eq!(
            resolve(&base, &up, &base).unwrap(),
            PathBuf::from(format!(r"{drive}\Windows"))
        );
        let verbatim = format!(r"\\?\{}", real.display());
        assert_eq!(resolve(&base, &verbatim, &base).unwrap(), real);
        let lower = drive.to_lowercase() + &real.to_str().unwrap()[2..];
        assert!(is_within(Path::new(&lower), &real));
        assert!(is_within(&real.join("f.txt"), Path::new(&verbatim)));
        assert!(!is_within(&tmp.path().join("b"), &real));
    }

    /// Makes `link` a junction to the folder `target` (`mklink /J`, which takes `\` only).
    #[cfg(windows)]
    pub(crate) fn junction(link: &Path, target: &Path) {
        let back = |p: &Path| p.to_str().unwrap().replace('/', r"\");
        let status = std::process::Command::new("cmd")
            .arg("/C")
            .arg("mklink")
            .arg("/J")
            .arg(back(link))
            .arg(back(target))
            .stdout(std::process::Stdio::null())
            .status()
            .unwrap();
        assert!(status.success(), "mklink /J {link:?} {target:?}");
    }

    /// Windows: containment follows Windows' own case rule. An existing root matches by
    /// identity, so `KDIR` is inside `kdir` but `kdir` is not inside a folder named with the
    /// Kelvin sign (U+212A, which NTFS does not fold to `k`); a missing root is compared with
    /// the same rule as text. A case-sensitive folder keeps `Proj` out of `proj`.
    #[cfg(windows)]
    #[test]
    fn windows_case_follows_windows() {
        let tmp = tempdir();
        let root = canon(tmp.path());
        let plain = root.join("kdir");
        let kelvin = root.join("\u{212A}dir");
        fs::create_dir_all(&plain).unwrap();
        fs::create_dir_all(&kelvin).unwrap();
        assert!(is_within(&root.join("KDIR").join("x.txt"), &plain));
        assert!(!is_within(&plain.join("x.txt"), &kelvin));
        assert!(!is_within(&kelvin.join("x.txt"), &plain));
        let gone = root.join("gone");
        assert!(is_within(&root.join("GONE").join("x"), &gone));
        assert!(!is_within(
            &root.join("kgone").join("x"),
            &root.join("\u{212A}gone")
        ));
        // The flag is set on an empty folder; fsutil exits 0 even when it fails, so ask it back.
        let cs = root.join("cs");
        fs::create_dir_all(&cs).unwrap();
        let fsutil = |verb: &str, extra: &[&str]| {
            std::process::Command::new("fsutil")
                .args(["file", verb])
                .arg(&cs)
                .args(extra)
                .output()
                .map(|o| String::from_utf8_lossy(&o.stdout).to_lowercase())
                .unwrap_or_default()
        };
        fsutil("setCaseSensitiveInfo", &["enable"]);
        let made = fsutil("queryCaseSensitiveInfo", &[]).contains("enabled");
        fs::create_dir_all(cs.join("proj")).unwrap();
        if !made {
            eprintln!("skipped: no case-sensitive folder here (fsutil setCaseSensitiveInfo)");
            return;
        }
        assert!(is_within(&cs.join("proj").join("x"), &cs.join("proj")));
        assert!(!is_within(&cs.join("Proj").join("x"), &cs.join("proj")));
        // A missing allowed folder in a case-sensitive folder: its parent matches by
        // identity, the rest exactly, so an existing `Other` does not stand for `other`.
        fs::create_dir_all(cs.join("Other")).unwrap();
        assert!(!is_within(&cs.join("Other").join("x"), &cs.join("other")));
        assert!(is_within(&cs.join("other").join("x"), &cs.join("other")));
        // In a folder that ignores case, the same missing name matches either way.
        assert!(is_within(
            &root.join("Missing").join("x"),
            &root.join("missing")
        ));
    }

    /// Windows: a part that is not on disk and that Windows would create under another name
    /// (a trailing dot or space, a colon) or that names a device is refused with a text that
    /// says why. An existing folder written with a trailing dot still resolves to itself.
    #[cfg(windows)]
    #[test]
    fn windows_names_windows_would_change_are_refused() {
        let tmp = tempdir();
        let home = canon(tmp.path());
        fs::create_dir_all(home.join("real")).unwrap();
        for raw in [
            r"~\.aws.\credentials",
            r"~\.npmrc.",
            "~\\.netrc ",
            r"~\.kube::$INDEX_ALLOCATION\config",
            r"~\real\x:stream",
            r"~\CON",
            r"~\nul.txt",
            r"~\COM1\x",
            r"~\lpt9.log",
            r"~\real\Aux",
            "~\\COM\u{b9}",
            "~\\lpt\u{b2}.txt",
            "~\\real\\Com\u{b3}\\x",
            r"~\CONIN$",
            r"~\conout$",
            r"~\real\CONIN$.txt",
        ] {
            let e = resolve(&home, raw, &home).unwrap_err();
            assert!(e.contains("Windows"), "{raw}: {e}");
        }
        assert_eq!(
            resolve(&home, r"~\real.\x.txt", &home).unwrap(),
            home.join("real").join("x.txt")
        );
        assert!(resolve(&home, r"~\console\x", &home).is_ok());
        assert!(resolve(&home, r"~\com10", &home).is_ok());
    }

    /// Windows 11 lets a project hold a real folder `aux` or files `aux.rs`, `con.txt`: what
    /// exists on disk as a file, a folder or a link resolves (read, write, shell cwd), and the
    /// same names stay refused where nothing exists. Windows 10 refuses to make them.
    #[cfg(windows)]
    #[test]
    fn existing_files_and_folders_with_device_names_resolve_windows() {
        let tmp = tempdir();
        let home = canon(tmp.path());
        let made = fs::create_dir(home.join("aux"))
            .and_then(|()| fs::write(home.join("aux").join("notes.txt"), "x"))
            .and_then(|()| fs::write(home.join("aux.rs"), "x"))
            .and_then(|()| fs::write(home.join("con.txt"), "x"));
        if made.is_err() || !home.join("aux").join("notes.txt").is_file() {
            eprintln!("skipped: this Windows does not make files or folders named like devices");
            return;
        }
        let aux = home.join("aux");
        assert_eq!(resolve(&home, r"~\aux", &home).unwrap(), aux);
        assert_eq!(
            resolve(&home, r"~\aux\notes.txt", &home).unwrap(),
            aux.join("notes.txt")
        );
        assert_eq!(
            resolve(&home, r"~\aux\new.txt", &home).unwrap(),
            aux.join("new.txt")
        );
        assert_eq!(
            resolve(&home, r"~\aux.rs", &home).unwrap(),
            home.join("aux.rs")
        );
        assert_eq!(
            resolve(&home, r"~\con.txt", &home).unwrap(),
            home.join("con.txt")
        );
        for missing in [r"~\aux\nul", r"~\prn", r"~\aux\com1.txt", r"~\con.md"] {
            assert!(resolve(&home, missing, &home).is_err(), "{missing}");
        }
    }

    /// Windows: only drive paths resolve; device, volume, `GLOBALROOT` and share paths fail
    /// closed, as given, as a base, or inside `is_within`.
    #[cfg(windows)]
    #[test]
    fn windows_non_drive_prefixes_fail_closed() {
        let tmp = tempdir();
        let real = canon(tmp.path());
        assert!(canonical(&real).is_some());
        assert!(canonical(Path::new(&format!(r"\\?\{}", real.display()))).is_some());
        for raw in [
            r"\\.\C:\Windows",
            r"\\.\PhysicalDrive0",
            r"\\?\GLOBALROOT\Device\HarddiskVolume1\Windows",
            r"\\?\Volume{00000000-0000-0000-0000-000000000000}\Windows",
            r"\\?\UNC\server\share\x.txt",
            r"\\server\share\x.txt",
            r"\\localhost\C$\Windows",
        ] {
            let p = Path::new(raw);
            assert!(canonical(p).is_none(), "{raw}");
            assert!(resolve(&real, raw, &real).is_err(), "{raw}");
            assert!(!is_within(p, &real), "{raw}");
            assert!(!is_within(&real, p), "{raw}");
            assert!(!is_within(p, p), "{raw}");
        }
    }

    #[cfg(unix)]
    #[test]
    fn within_compares_components() {
        assert!(!is_within(Path::new("/a/bc"), Path::new("/a/b")));
        assert!(is_within(Path::new("/a/b/c"), Path::new("/a/b")));
        assert!(is_within(Path::new("/a/b"), Path::new("/a/b")));
        assert!(!is_within(Path::new("/a"), Path::new("/a/b")));
        assert!(!is_within(Path::new("/a/b/../c"), Path::new("/a/b")));
        assert!(!is_within(Path::new("a/b"), Path::new("a")));
        assert!(!is_within(Path::new("/a/b"), Path::new("a")));
    }

    #[cfg(unix)]
    #[test]
    fn within_resolves_links_on_both_sides() {
        let tmp = tempdir();
        let real = tmp.path().join("real");
        let other = tmp.path().join("other");
        fs::create_dir_all(&real).unwrap();
        fs::create_dir_all(&other).unwrap();
        symlink(&real, tmp.path().join("alias")).unwrap();
        symlink(&other, real.join("escape")).unwrap();
        assert!(is_within(&real.join("f"), &tmp.path().join("alias")));
        assert!(is_within(&tmp.path().join("alias/f"), &real));
        assert!(!is_within(&real.join("escape/f"), &real));
    }
}
