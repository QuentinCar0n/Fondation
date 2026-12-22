//! Windows: where a path stands against a folder of the policy, by file identity first.
//!
//! The deepest existing part of the folder is looked for among the path's existing ancestors,
//! then the names below it that do not exist must follow in the path. Every folder opened here
//! comes from [`rooted_ancestors`], so none is `C:`, the current folder of the drive.

use super::paths::{missing, rooted_ancestors};
use fondation_platform::fs_identity::{FileId, Same, file_id, is_case_sensitive_dir, same_name};
use std::ffi::OsStr;
use std::path::{Path, PathBuf};

/// What a match is used for.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Need {
    /// To let a bot in (an allowed folder, its own folder): what is not certain does not match.
    Certain,
    /// To keep it out (a protected location): what is only possible matches.
    Possible,
}

/// A rooted path cut into its folders: `C:\`, `C:\a`, `C:\a\b`.
#[derive(Debug, Clone)]
struct Steps(Vec<PathBuf>);

impl Steps {
    fn of(path: &Path) -> Self {
        let mut dirs: Vec<PathBuf> = rooted_ancestors(path).map(Path::to_path_buf).collect();
        dirs.reverse();
        Self(dirs)
    }

    /// Number of names below the root.
    fn depth(&self) -> usize {
        self.0.len() - 1
    }

    /// The name at depth `n`; at 0, the root as written.
    fn name(&self, n: usize) -> &OsStr {
        self.0[n].file_name().unwrap_or(self.0[n].as_os_str())
    }
}

/// A folder of the policy, resolved, with the identity of its deepest part that has one.
#[derive(Debug, Clone)]
pub(super) struct Place {
    steps: Steps,
    known: Option<(usize, FileId)>,
}

impl Place {
    /// `None` when `path` is not rooted.
    pub(super) fn of(path: &Path) -> Option<Self> {
        if !path.is_absolute() {
            return None;
        }
        let steps = Steps::of(path);
        let known = (0..steps.0.len())
            .rev()
            .find_map(|n| Some((n, file_id(&steps.0[n], true).ok()?)));
        Some(Self { steps, known })
    }

    /// Same as [`Place::of`] for a location written below this one (`path`, resolved). A folder of the way down that is
    /// missing ends the search, so many missing locations of one home cost one call each.
    pub(super) fn below(&self, path: &Path) -> Option<Self> {
        let depth = self.steps.depth();
        let own = |(n, _): &&(usize, FileId)| *n == depth;
        let Some((_, id)) = self.known.as_ref().filter(own) else {
            return Self::of(path);
        };
        if !path.is_absolute() {
            return None;
        }
        let steps = Steps::of(path);
        // Led elsewhere by a link: nothing is known on its way.
        if steps.0.get(depth) != self.steps.0.last() {
            return Self::of(path);
        }
        let mut known = (depth, id.clone());
        for n in depth + 1..steps.0.len() {
            match file_id(&steps.0[n], true) {
                Ok(id) => known = (n, id),
                Err(e) if missing(&e) => break,
                Err(_) => {}
            }
        }
        Some(Self {
            steps,
            known: Some(known),
        })
    }
}

/// A resolved path with the identities of its existing ancestors, the path itself first.
#[derive(Debug, Clone)]
pub(super) struct Walk {
    steps: Steps,
    ids: Vec<(usize, FileId)>,
}

impl Walk {
    /// `path` must be rooted ([`rooted_ancestors`]).
    pub(super) fn of(path: &Path) -> Self {
        let steps = Steps::of(path);
        let ids = (0..steps.0.len())
            .rev()
            .filter_map(|n| Some((n, file_id(&steps.0[n], true).ok()?)))
            .collect();
        Self { steps, ids }
    }

    /// Number of names below the root.
    pub(super) fn depth(&self) -> usize {
        self.steps.depth()
    }

    /// The depth at which `place` stands in this path (the deepest one), `None` when the path
    /// is not in it.
    pub(super) fn find(&self, place: &Place, need: Need) -> Option<usize> {
        find(
            &self.steps,
            &self.ids,
            &place.steps,
            place.known.as_ref(),
            FileId::same,
            is_case_sensitive_dir,
            need,
        )
    }
}

/// [`Walk::find`], with what the system says about the files as arguments.
///
/// Equal 128-bit ids are certain. With a 64-bit index only, the match is certain when the whole
/// path also agrees by name, and possible in any case. Names are compared with Windows' case
/// rule when a possible match is enough, else with the rule of the folder that holds them
/// ([`certain_names`]). A possible match also takes the plain text of both paths.
fn find<I>(
    path: &Steps,
    ids: &[(usize, I)],
    root: &Steps,
    known: Option<&(usize, I)>,
    same: impl Fn(&I, &I) -> Same,
    case_sensitive: impl Fn(&Path) -> std::io::Result<bool>,
    need: Need,
) -> Option<usize> {
    let names = |n: usize, k: usize, len: usize| {
        n + len <= path.depth()
            && match need {
                Need::Certain => certain_names(path, n, root, k, len, &case_sensitive),
                Need::Possible => (1..=len).all(|i| same_name(path.name(n + i), root.name(k + i))),
            }
    };
    // The first `len` names of both paths, on the same drive.
    let text = |len: usize| same_name(path.name(0), root.name(0)) && names(0, 0, len);
    let by_id = known.and_then(|(k, base)| {
        let rest = root.depth() - k;
        ids.iter()
            .filter(|(n, id)| match same(id, base) {
                Same::Yes => true,
                Same::Maybe => need == Need::Possible || (n == k && text(*k)),
                Same::No => false,
            })
            .find(|(n, _)| names(*n, *k, rest))
            .map(|(n, _)| n + rest)
    });
    // Two identities that differ are not overruled by the text when a match must be certain.
    let by_text = (need == Need::Possible || known.is_none())
        .then(|| text(root.depth()).then_some(root.depth()))
        .flatten();
    by_id.max(by_text)
}

/// Whether the `len` names of `path` below depth `n` are those of `root` below depth `k`: as
/// Windows compares them where the folder that holds them ignores case, exactly where it is
/// case-sensitive or does not say. A missing folder follows the one it would be made in.
fn certain_names(
    path: &Steps,
    n: usize,
    root: &Steps,
    k: usize,
    len: usize,
    case_sensitive: impl Fn(&Path) -> std::io::Result<bool>,
) -> bool {
    let mut exact = true;
    (1..=len).all(|i| {
        exact = match case_sensitive(&root.0[k + i - 1]) {
            Ok(sensitive) => sensitive,
            Err(e) if missing(&e) => exact,
            Err(_) => true,
        };
        let (a, b) = (path.name(n + i), root.name(k + i));
        a == b || (!exact && same_name(a, b))
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{Error, ErrorKind};

    /// A 64-bit index only (`Low`) or a 128-bit id with its index, compared as `FileId` is.
    #[derive(Clone, Copy)]
    enum Fake {
        Low(u32),
        Full(u32, u32),
    }

    fn same(a: &Fake, b: &Fake) -> Same {
        let low = |f: &Fake| match f {
            Fake::Low(i) | Fake::Full(_, i) => *i,
        };
        match (a, b) {
            (Fake::Full(x, _), Fake::Full(y, _)) if x == y => Same::Yes,
            (Fake::Full(..), Fake::Full(..)) => Same::No,
            _ if low(a) == low(b) => Same::Maybe,
            _ => Same::No,
        }
    }

    type Case = fn() -> std::io::Result<bool>;
    const PLAIN: Case = || Ok(false);
    const SENSITIVE: Case = || Ok(true);
    const SILENT: Case = || Err(Error::other("not supported"));

    /// Whether `path` (its ids given from the root down) is in `root`, whose deepest identity
    /// is `known`, for sure and possibly; `case` answers for every folder.
    fn ask(
        path: &str,
        ids: &[Fake],
        root: &str,
        known: Option<(usize, Fake)>,
        case: Case,
    ) -> (bool, bool) {
        let ids: Vec<_> = ids.iter().copied().enumerate().rev().collect();
        let (path, root) = (Steps::of(Path::new(path)), Steps::of(Path::new(root)));
        let get = |need| find(&path, &ids, &root, known.as_ref(), same, |_| case(), need).is_some();
        (get(Need::Certain), get(Need::Possible))
    }

    #[test]
    fn steps_start_at_the_root_never_at_the_bare_drive() {
        let of = |p: &str| Steps::of(Path::new(p)).0;
        assert_eq!(
            of(r"C:\a\b"),
            [r"C:\", r"C:\a", r"C:\a\b"].map(PathBuf::from)
        );
        assert_eq!(of(r"C:\"), [PathBuf::from(r"C:\")]);
        assert_eq!(
            of(r"\\server\share\a"),
            [r"\\server\share\", r"\\server\share\a"].map(PathBuf::from)
        );
        for raw in ["C:", "C:a", "a", r"\a", ""] {
            assert!(Place::of(Path::new(raw)).is_none(), "{raw}");
            let made = std::panic::catch_unwind(|| Steps::of(Path::new(raw)));
            assert!(made.is_err(), "{raw}");
        }
    }

    /// Exact ids decide, whatever the names say: another drive letter for the same folder is
    /// in, and a folder of the same name with another id is not let in.
    #[test]
    fn exact_ids_decide() {
        use Fake::Full;
        let path = [Full(1, 1), Full(2, 2), Full(3, 3)];
        let get = |p, id| ask(p, &path, r"C:\proj", Some((1, id)), PLAIN);
        assert_eq!(get(r"C:\proj\x", Full(2, 2)), (true, true));
        assert_eq!(get(r"S:\other\x", Full(2, 2)), (true, true));
        // Two ReFS folders can share the 64-bit index: that says nothing.
        assert_eq!(get(r"C:\other\x", Full(9, 2)), (false, false));
        // The same text with another identity: not let in, still protected.
        assert_eq!(get(r"C:\proj\x", Full(9, 9)), (false, true));
    }

    /// Without the 128-bit id on one side or on both, an equal index lets nobody in unless
    /// the names agree, and keeps a protected folder protected.
    #[test]
    fn an_uncertain_id_lets_nobody_in_and_frees_nothing() {
        use Fake::{Full, Low};
        for (on_path, on_root) in [(Low(2), Low(2)), (Low(2), Full(2, 2)), (Full(2, 2), Low(2))] {
            let ids = [Low(1), on_path, Low(3)];
            let get = |p, case| ask(p, &ids, r"C:\proj", Some((1, on_root)), case);
            assert_eq!(get(r"C:\proj\x", SENSITIVE), (true, true));
            assert_eq!(get(r"C:\PROJ\x", PLAIN), (true, true));
            // Case-only twins, where the folder tells them apart or does not say.
            assert_eq!(get(r"C:\PROJ\x", SENSITIVE), (false, true));
            assert_eq!(get(r"C:\PROJ\x", SILENT), (false, true));
            // Another name, or another drive.
            assert_eq!(get(r"C:\other\x", PLAIN), (false, true));
            assert_eq!(get(r"S:\proj\x", PLAIN), (false, true));
        }
        // An index that differs: only the text can still protect.
        let ids = [Low(1), Low(5)];
        let get = |p| ask(p, &ids, r"C:\proj", Some((1, Low(2))), PLAIN);
        assert_eq!(get(r"C:\proj"), (false, true));
        assert_eq!(get(r"C:\other"), (false, false));
    }

    /// One index for every file (a file system without ids that does not say zero): the name
    /// must agree at the same depth too.
    #[test]
    fn one_index_for_every_file_lets_nobody_in() {
        let ids = [Fake::Low(7); 4];
        let get = |p| ask(p, &ids, r"C:\proj", Some((1, Fake::Low(7))), PLAIN);
        assert_eq!(get(r"C:\proj\a\b"), (true, true));
        assert_eq!(get(r"C:\a\proj\b"), (false, true));
        assert_eq!(get(r"C:\a\b\c"), (false, true));
    }

    /// No identity at all (every id is zero): the names decide, by the folder's case rule.
    #[test]
    fn without_any_identity_the_names_decide() {
        let get = |p, case| ask(p, &[], r"C:\proj", None, case);
        assert_eq!(get(r"C:\proj\x", SILENT), (true, true));
        assert_eq!(get(r"C:\PROJ\x", PLAIN), (true, true));
        assert_eq!(get(r"C:\PROJ\x", SILENT), (false, true));
        assert_eq!(get(r"C:\project\x", PLAIN), (false, false));
        assert_eq!(get(r"D:\proj\x", PLAIN), (false, false));
    }

    /// The part of a folder that does not exist follows its deepest existing part by name.
    #[test]
    fn a_missing_part_is_compared_by_name() {
        use Fake::Full;
        let ids = [Full(1, 1), Full(2, 2)];
        let known = Some((1, Full(2, 2)));
        let get = |p, case| ask(p, &ids, r"C:\home\.kube", known, case);
        assert_eq!(get(r"S:\me\.kube\config", SILENT), (true, true));
        assert_eq!(get(r"S:\me\.KUBE\config", PLAIN), (true, true));
        assert_eq!(get(r"S:\me\.KUBE\config", SENSITIVE), (false, true));
        assert_eq!(get("S:\\me\\.\u{212A}ube\\config", PLAIN), (false, false));
        assert_eq!(get(r"S:\me", PLAIN), (false, false));
        // A missing folder has the case rule of the one it would be made in.
        let gone = || Err(Error::from(ErrorKind::NotFound));
        let path = Steps::of(Path::new(r"C:\home\A\B"));
        let root = Steps::of(Path::new(r"C:\home\a\b"));
        let below_home = |dir: &Path| {
            if dir.ends_with("home") {
                Ok(false)
            } else {
                gone()
            }
        };
        assert!(certain_names(&path, 1, &root, 1, 2, below_home));
        assert!(!certain_names(&path, 1, &root, 1, 2, |_: &Path| gone()));
    }
}
