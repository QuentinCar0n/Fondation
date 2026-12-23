//! Policy of the native engine's own tools (`shell`, `read_file`, `write_file`), plan decision 3
//! as narrowed by the Task 3 reviews (fix rounds 1 and 2).
//!
//! Checks, in order (the mode is the turn's mode: a webhook turn runs as Supervised):
//!
//! 1. Global stop: every call is `Refuse(Stopped)`.
//! 2. A path the policy cannot resolve (relative, link loop, unreadable folder): `AskCard`.
//! 3. Fondation secrets, read or write, in every mode, Full access included:
//!    `Refuse(ProtectedPath)`. Anything under the daemon's data dir (`store.data_dir()`),
//!    `~/.fondation/`, `~/Library/Application Support/Fondation/`, on Windows
//!    `%LOCALAPPDATA%\Fondation\` (data and logs of the default daemon, whichever one runs), or the
//!    vault deliveries (`<temp dir>/fondation-secrets/`), except the bot's own folder (minus its `journal/`,
//!    where the card ids live). Anything under `/.vol` (files addressed by inode). Files named
//!    `api-token`, `computer.token` or `agent-browser.token` anywhere.
//! 4. `read_file` outside Full access of a regular file with more than one hard link:
//!    `Refuse(ProtectedPath)`, wherever it is (a hard link carries no trace of the secret it
//!    may point to, and an Auto shell can create one in `work/`).
//! 5. Full access: `Execute`.
//! 6. Credential and private-data locations ([`CREDENTIAL_PATHS`], on Windows also those of the
//!    Roaming and Local application folders, shell histories `~/.*_history`): `AskCard` for any call, even inside an allowed folder.
//! 7. The matrix:
//!
//! | Call | Supervised | Auto |
//! |---|---|---|
//! | `ReadFile`, local turn | Execute | Execute |
//! | `ReadFile`, webhook turn, in the bot folder or an allowed folder | Execute | (Supervised) |
//! | `ReadFile`, webhook turn, elsewhere | AskCard | (Supervised) |
//! | `WriteFile` in the bot folder, local turn | Execute | Execute |
//! | `WriteFile`, webhook turn, anywhere (`MEMORY.md` included) | AskCard | (Supervised) |
//! | `WriteFile` in an allowed folder | AskCard | Execute |
//! | `WriteFile` elsewhere | AskCard | AskCard |
//! | `Shell` with its cwd in `work/` or an allowed folder | AskCard | Execute |
//! | `Shell` elsewhere | AskCard | AskCard |
//!
//! Paths are judged after links and `..` are resolved ([`super::paths`]). The protected
//! locations (steps 3 and 6) are compared by file identity: each decision reads the
//! identity of each one that exists (`(dev, ino)` on Unix, volume serial number and file id on
//! Windows, `fondation_platform::fs_identity`), and a path is protected when it or one of its
//! existing ancestors has one of those identities. That holds through the
//! `/System/Volumes/Data` firmlink, APFS case folding and Unicode normalization. A location that
//! does not exist is matched by its resolved text, case folded; on Windows, by its deepest
//! existing folder's identity and the names below it, compared as Windows does
//! (`CompareStringOrdinal`), or by its text. The allow lists are textual and case-sensitive on
//! macOS and Linux (a miss only asks a card); on Windows they go by identity too
//! ([`super::paths::is_within`]). Where Windows gives no certain identity, a doubt protects and
//! never lets in (`win_place`).
//!
//! These lists guard the `read_file` and `write_file` tools only. A shell the policy lets run
//! (Auto in its folders, Full access, or a card the user approves) can still read any of them.

#[cfg(windows)]
use super::paths::missing;
use super::paths::{Ancestry, canonical};
#[cfg(unix)]
use super::paths::{is_within, rooted_ancestors};
#[cfg(windows)]
use super::win_place::{Need, Place};
use crate::inbox::InboxOrigin;
use crate::model::{Bot, BotMode};
use crate::policy::{Decision, RefuseReason, effective_mode};
use fondation_platform::fs_identity::link_count;
#[cfg(unix)]
use fondation_platform::fs_identity::{FileId, file_id};
use std::path::{Component, Path, PathBuf};

/// Secret files refused by name wherever they are (a safety net under the folder roots).
const SECRET_FILE_NAMES: [&str; 3] = ["api-token", "computer.token", "agent-browser.token"];

/// Fondation folders under the home whose whole content is refused.
const SECRET_HOME_DIRS: [&str; 2] = [".fondation", "Library/Application Support/Fondation"];

/// Folder under the temp dir where the vault delivers secrets as owner-only files
/// (`device_connectors::deliver_secret`).
const VAULT_DELIVERY_FOLDER: &str = "fondation-secrets";

/// Credential and private-data locations under the home (folders or files): a card outside
/// Full access. Shell histories (`~/.*_history`) are matched by name on top of these.
pub const CREDENTIAL_PATHS: [&str; 36] = [
    ".ssh",
    ".aws",
    ".gnupg",
    ".config/gcloud",
    ".azure",
    ".config/gh",
    ".config/op",
    ".netrc",
    ".git-credentials",
    ".npmrc",
    ".pypirc",
    ".docker/config.json",
    ".kube",
    ".vault-token",
    ".terraform.d",
    ".codex",
    ".claude",
    ".zsh_history",
    ".bash_history",
    "Library/Keychains",
    "Library/Cookies",
    "Library/Messages",
    "Library/Mail",
    "Library/Safari",
    "Library/Containers/com.apple.Safari",
    "Library/Application Support/AddressBook",
    "Library/Application Support/1Password",
    "Library/Application Support/Claude",
    "Library/Application Support/Google",
    "Library/Application Support/Chromium",
    "Library/Application Support/BraveSoftware",
    "Library/Application Support/Microsoft Edge",
    "Library/Application Support/Arc",
    "Library/Application Support/Vivaldi",
    "Library/Application Support/com.operasoftware.Opera",
    "Library/Application Support/Firefox",
];

/// Windows: more locations under the home.
#[cfg(windows)]
const WINDOWS_HOME_CREDENTIALS: [&str; 3] = ["_netrc", r".config\git\credentials", ".nuget"];

/// Windows: credential and private-data locations under `%APPDATA%` (Roaming), the places of the
/// tools [`CREDENTIAL_PATHS`] names for macOS and of the system.
#[cfg(windows)]
const ROAMING_CREDENTIALS: [&str; 20] = [
    // Every PowerShell keeps its history here, whatever the host (`ConsoleHost_history.txt`).
    r"Microsoft\Windows\PowerShell\PSReadLine",
    r"Microsoft\Credentials",
    r"Microsoft\Protect",
    r"Microsoft\Vault",
    r"Microsoft\Crypto",
    r"Microsoft\SystemCertificates",
    "gcloud",
    "GitHub CLI",
    "gnupg",
    "NuGet",
    r"npm\etc",
    "pip",
    "Docker",
    "terraform.d",
    "terraform.rc",
    "1Password",
    "Claude",
    "Mozilla",
    "Thunderbird",
    "Opera Software",
];

/// Windows: the same under `%LOCALAPPDATA%` (Local).
#[cfg(windows)]
const LOCAL_CREDENTIALS: [&str; 19] = [
    r"Microsoft\Credentials",
    r"Microsoft\Protect",
    r"Microsoft\Vault",
    r"Microsoft\TokenBroker",
    r"Microsoft\IdentityCache",
    ".IdentityService",
    r"Microsoft\Edge",
    r"Microsoft\Windows\INetCookies",
    r"Microsoft\Windows\WebCache",
    r"Microsoft\Outlook",
    r"Microsoft\Olk",
    "Comms",
    "Google",
    "Chromium",
    "BraveSoftware",
    "Vivaldi",
    "Mozilla",
    "Docker",
    "1Password",
];

/// A native tool call, with the path it acts on. Pass the path returned by
/// [`super::paths::resolve`] and act on that same path, so the target judged is the one used.
///
/// `local_tools::read_file` and `write_file` open that path from `/` with `openat` and
/// `O_NOFOLLOW` on every component, so a link swapped in after this decision is refused.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NativeToolCall<'a> {
    Shell { cwd: &'a Path },
    ReadFile { path: &'a Path },
    WriteFile { path: &'a Path },
}

/// A protected location, matched in a path by identity or by its resolved text without case.
/// macOS and Linux: its identity when it existed at load, and its folded text. Windows: see
/// [`super::win_place`].
#[derive(Debug, Clone)]
struct Root {
    #[cfg(unix)]
    id: Option<FileId>,
    #[cfg(unix)]
    folded: Vec<String>,
    /// `None` only for a path that cannot be given a root (an empty one).
    #[cfg(windows)]
    place: Option<Place>,
}

/// How a [`Root`] is looked for in a path. It only differs on Windows, where an identity can be
/// uncertain: a protected location matches on a doubt, the folder that lifts a protection (the
/// bot's own) only without one.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Rule {
    Protects,
    Frees,
}

impl Root {
    fn new(path: &Path) -> Self {
        // A data folder given without its root is the one the daemon opens from its working
        // folder, which never changes; no path is opened here before it has a root.
        #[cfg(windows)]
        let path = &std::path::absolute(path).unwrap_or_else(|_| path.to_path_buf());
        let norm = canonical(path).unwrap_or_else(|| path.to_path_buf());
        Self {
            #[cfg(unix)]
            id: file_id(&norm, true).ok(),
            #[cfg(unix)]
            folded: fold(&norm),
            #[cfg(windows)]
            place: Place::of(&norm),
        }
    }

    /// `rel` below this location (the home).
    fn below(&self, home: &Path, rel: &str) -> Self {
        let path = home.join(rel);
        #[cfg(unix)]
        {
            Self::new(&path)
        }
        #[cfg(windows)]
        {
            // `home` is resolved: unless a link stands on the way below it, the location is where
            // its text says, and the walk of the whole path is spared.
            let mut dir = home.to_path_buf();
            let mut linked = false;
            for name in Path::new(rel).components() {
                dir.push(name);
                match std::fs::symlink_metadata(&dir) {
                    Ok(m) if m.is_symlink() => linked = true,
                    Ok(_) => continue,
                    Err(e) => linked = !missing(&e),
                }
                break;
            }
            let norm = if linked {
                canonical(&path).unwrap_or(path)
            } else {
                path
            };
            Self {
                place: self.place.as_ref().and_then(|p| p.below(&norm)),
            }
        }
    }

    #[cfg(unix)]
    fn matches(&self, node: &Node) -> bool {
        matches!((&self.id, &node.id), (Some(a), Some(b)) if a == b) || self.folded == node.folded
    }

    /// The depth of this location in the path (greater is nearer to the path itself), `None`
    /// when the path is not in it.
    fn depth_in(&self, path: &Judged, rule: Rule) -> Option<usize> {
        #[cfg(unix)]
        {
            let _ = rule;
            let nearest = path.nodes.iter().position(|n| self.matches(n))?;
            Some(path.nodes.len() - nearest)
        }
        #[cfg(windows)]
        {
            let need = match rule {
                Rule::Protects => Need::Possible,
                Rule::Frees => Need::Certain,
            };
            path.ancestry.walk().find(self.place.as_ref()?, need)
        }
    }

    /// Whether this location is the folder that holds the path.
    fn is_parent_of(&self, path: &Judged) -> bool {
        #[cfg(unix)]
        {
            path.nodes.get(1).is_some_and(|n| self.matches(n))
        }
        #[cfg(windows)]
        {
            self.depth_in(path, Rule::Protects)
                .is_some_and(|n| n + 1 >= path.ancestry.walk().depth())
        }
    }
}

/// The path of one call, resolved, with its ancestors read once.
struct Judged {
    real: PathBuf,
    ancestry: Ancestry,
    /// The path itself first, then each parent up to `/`.
    #[cfg(unix)]
    nodes: Vec<Node>,
}

impl Judged {
    /// `real` is resolved, so no component is a link (a firmlink is a folder, and its identity
    /// is the one of the folder it shows).
    fn new(real: PathBuf) -> Self {
        Self {
            ancestry: Ancestry::of_resolved(&real),
            #[cfg(unix)]
            nodes: rooted_ancestors(&real).map(node).collect(),
            real,
        }
    }
}

/// One step of an ancestor walk: a path (resolved) and its identity when it exists.
#[cfg(unix)]
struct Node {
    id: Option<FileId>,
    folded: Vec<String>,
}

/// Whether `home` can be the native engine's home folder: absolute, not the file system root
/// (`HOME=/` would put `~/.ssh` at `/.ssh`), and not inside a protected root that does not
/// derive from the home (the daemon's `data_dir`, the vault deliveries). Otherwise every turn
/// fails with `home_unavailable`.
pub fn usable_home(home: &Path, data_dir: &Path) -> bool {
    if !home.is_absolute() {
        return false;
    }
    let real = canonical(home).unwrap_or_else(|| home.to_path_buf());
    if real.parent().is_none() {
        return false;
    }
    let vault = std::env::temp_dir().join(VAULT_DELIVERY_FOLDER);
    #[cfg(windows)]
    let judged = Judged::new(real.clone());
    let inside = |root: &Path| {
        let by_text =
            real.starts_with(root) || canonical(root).is_some_and(|r| real.starts_with(r));
        #[cfg(unix)]
        {
            by_text || is_within(home, root)
        }
        #[cfg(windows)]
        {
            by_text || Root::new(root).depth_in(&judged, Rule::Protects).is_some()
        }
    };
    !inside(data_dir) && !inside(&vault)
}

/// What names the protected locations of one daemon and user: only folders, nothing opened.
/// [`decide_native`] stats the locations at each call, so one created during the turn is matched
/// by identity too, and lets go of them before it returns: on Windows an identity holds the
/// object open, and a credential file held for a whole turn could not be replaced by the program
/// it belongs to. Cost of one decision: about 40 locations, well under a millisecond on macOS and
/// Linux; on Windows about 80 and as many for each other application folder, one or two opens each,
/// about 10 ms.
#[derive(Debug, Clone)]
pub struct ProtectedRoots {
    home: PathBuf,
    data_dir: PathBuf,
}

impl ProtectedRoots {
    /// `home` is the user's home folder; `data_dir` is the daemon's `store.data_dir()` (a daemon
    /// started with `--data-dir` elsewhere is covered too).
    pub fn load(home: &Path, data_dir: &Path) -> Self {
        Self {
            home: home.to_path_buf(),
            data_dir: data_dir.to_path_buf(),
        }
    }
}

/// The protected locations, statted for one decision.
struct LoadedRoots {
    home: Root,
    secret: Vec<Root>,
    credential: Vec<Root>,
}

impl LoadedRoots {
    fn stat(roots: &ProtectedRoots) -> Self {
        let ProtectedRoots { home, data_dir } = roots;
        // Resolved once: every location below starts from the home's long form, so a short
        // name in it (`C:\Users\RUNNER~1`) is looked up once, not once per location.
        let home = &canonical(home).unwrap_or_else(|| home.to_path_buf());
        let home_root = Root::new(home);
        let mut secret: Vec<Root> = SECRET_HOME_DIRS
            .iter()
            .map(|d| home_root.below(home, d))
            .collect();
        secret.push(Root::new(data_dir));
        secret.push(Root::new(&std::env::temp_dir().join(VAULT_DELIVERY_FOLDER)));
        #[cfg_attr(not(windows), allow(unused_mut))]
        let mut credential: Vec<Root> = CREDENTIAL_PATHS
            .iter()
            .map(|p| home_root.below(home, p))
            .collect();
        #[cfg(windows)]
        {
            use fondation_platform::paths::{local_app_folders, roaming_app_folders};
            let below = |dir: &Path, rels: &[&str]| -> Vec<Root> {
                let dir = canonical(dir).unwrap_or_else(|| dir.to_path_buf());
                let root = Root::new(&dir);
                rels.iter().map(|r| root.below(&dir, r)).collect()
            };
            credential.extend(below(home, &WINDOWS_HOME_CREDENTIALS));
            for dir in roaming_app_folders(home) {
                credential.extend(below(&dir, &ROAMING_CREDENTIALS));
            }
            for dir in local_app_folders(home) {
                credential.extend(below(&dir, &LOCAL_CREDENTIALS));
                secret.extend(below(&dir, &["Fondation"]));
            }
        }
        Self {
            home: home_root,
            secret,
            credential,
        }
    }

    /// Fondation secret, judged by the nearest location: inside the bot's folder (and not in
    /// its `journal/`) a path is not secret even though `~/.fondation/` holds that folder.
    fn is_secret(&self, path: &Judged, bot_dir: &Path) -> bool {
        let real = &path.real;
        if matches!(real.components().nth(1), Some(Component::Normal(n)) if n == ".vol") {
            return true;
        }
        let name = file_name_folded(real);
        if SECRET_FILE_NAMES.contains(&name.as_str()) {
            return true;
        }
        let journal = Root::new(&bot_dir.join("journal")).depth_in(path, Rule::Protects);
        let secret = self
            .secret
            .iter()
            .filter_map(|r| r.depth_in(path, Rule::Protects))
            .max();
        match Root::new(bot_dir).depth_in(path, Rule::Frees) {
            Some(bot) => journal.is_some_and(|j| j >= bot) || secret.is_some_and(|s| s > bot),
            None => journal.is_some() || secret.is_some(),
        }
    }

    fn is_credential(&self, path: &Judged) -> bool {
        let name = file_name_folded(&path.real);
        if name.starts_with('.') && name.ends_with("_history") && self.home.is_parent_of(path) {
            return true;
        }
        self.credential
            .iter()
            .any(|r| r.depth_in(path, Rule::Protects).is_some())
    }
}

/// Decides one native tool call. Pass the bot as stored and the origin of the turn's inbox
/// entry: the mode applied is `effective_mode(bot.mode, origin)` (a webhook turn runs as
/// Supervised; an already clamped bot gives the same result). `bot_dir` is
/// `~/.fondation/bots/<id>/`; `stopped` is the global stop; `roots` names the protected
/// locations (statted again for this call). Auto's allowed folders are `bot.policy.allowed_folders`, the
/// list `app_open` of a file uses; a relative entry never matches.
pub fn decide_native(
    bot: &Bot,
    bot_dir: &Path,
    call: &NativeToolCall<'_>,
    stopped: bool,
    origin: InboxOrigin,
    roots: &ProtectedRoots,
) -> Decision {
    if stopped {
        return Decision::Refuse(RefuseReason::Stopped);
    }
    let target = match *call {
        NativeToolCall::Shell { cwd } => cwd,
        NativeToolCall::ReadFile { path } | NativeToolCall::WriteFile { path } => path,
    };
    let Some(real) = canonical(target) else {
        return Decision::AskCard;
    };
    // The path's ancestors are read once for every folder tested below.
    let judged = Judged::new(real);
    let roots = &LoadedRoots::stat(roots);
    // The shell's cwd is not a file it reads: secrets are judged on the file tools only.
    let is_file_call = !matches!(call, NativeToolCall::Shell { .. });
    if is_file_call && roots.is_secret(&judged, bot_dir) {
        return Decision::Refuse(RefuseReason::ProtectedPath);
    }
    let mode = effective_mode(bot.mode, origin);
    if matches!(call, NativeToolCall::ReadFile { .. })
        && mode != BotMode::FullAccess
        && has_hard_links(&judged.real)
    {
        return Decision::Refuse(RefuseReason::ProtectedPath);
    }
    if mode == BotMode::FullAccess {
        return Decision::Execute;
    }
    if roots.is_credential(&judged) {
        return Decision::AskCard;
    }
    let path = &judged.ancestry;
    match *call {
        NativeToolCall::ReadFile { .. } if origin == InboxOrigin::Local => Decision::Execute,
        NativeToolCall::ReadFile { .. } => {
            if path.contains(bot_dir) || in_allowed_folder(bot, path) {
                Decision::Execute
            } else {
                Decision::AskCard
            }
        }
        // A webhook turn cards every write: `MEMORY.md` reaches every later system prompt and
        // a script left in `work/` runs under a later Auto shell (SPEC section 6).
        NativeToolCall::WriteFile { .. } if origin != InboxOrigin::Local => Decision::AskCard,
        NativeToolCall::WriteFile { .. } if path.contains(bot_dir) => Decision::Execute,
        NativeToolCall::WriteFile { .. } => by_mode(mode, in_allowed_folder(bot, path)),
        // Only the working folder is judged: the command itself may read or write any path.
        // Accepted by design, as for a provider thread in Auto (SPEC section 4.1).
        NativeToolCall::Shell { .. } => {
            let confined = path.contains(&bot_dir.join("work")) || in_allowed_folder(bot, path);
            by_mode(mode, confined)
        }
    }
}

/// Auto runs what stays in its folders; the rest is carded (Full access is handled before).
fn by_mode(mode: BotMode, in_folders: bool) -> Decision {
    match mode {
        BotMode::FullAccess => Decision::Execute,
        BotMode::Auto if in_folders => Decision::Execute,
        _ => Decision::AskCard,
    }
}

fn in_allowed_folder(bot: &Bot, path: &Ancestry) -> bool {
    bot.policy
        .allowed_folders
        .iter()
        .map(Path::new)
        .filter(|f| f.is_absolute())
        .any(|f| path.contains(f))
}

/// A regular file with more than one hard link (links not followed: `real` is resolved).
fn has_hard_links(real: &Path) -> bool {
    std::fs::symlink_metadata(real).is_ok_and(|m| m.is_file())
        && link_count(real).is_ok_and(|n| n > 1)
}

/// A path's components in lower case, for a text comparison.
#[cfg(unix)]
fn fold(path: &Path) -> Vec<String> {
    path.components()
        .map(|c| c.as_os_str().to_string_lossy().to_lowercase())
        .collect()
}

fn file_name_folded(path: &Path) -> String {
    path.file_name()
        .map(|n| n.to_string_lossy().to_lowercase())
        .unwrap_or_default()
}

/// A path's identity (links not followed) and folded text.
#[cfg(unix)]
fn node(path: &Path) -> Node {
    Node {
        id: file_id(path, false).ok(),
        folded: fold(path),
    }
}

#[cfg(test)]
mod tests {
    #[cfg(windows)]
    mod windows_tests;

    use super::*;
    use crate::engine_native::paths::resolve;
    use crate::model::{BotEngine, BotLimits, BotMode, BotPolicy, BotStatus, BotWorkspace};
    use crate::policy::{RefuseReason, effective_mode};
    #[cfg(any(windows, target_os = "macos"))]
    use fondation_platform::test_support::{OnCi, skip};
    use std::fs;
    #[cfg(unix)]
    use std::os::unix::fs::symlink;
    use std::path::PathBuf;

    /// Makes `link` a link to the folder `target`: a symbolic link on Unix, a junction on
    /// Windows (no privilege needed).
    fn link_dir(target: &Path, link: &Path) {
        #[cfg(unix)]
        symlink(target, link).unwrap();
        #[cfg(windows)]
        crate::engine_native::paths::tests::junction(link, target);
    }

    const MODES: [BotMode; 3] = [BotMode::Supervised, BotMode::Auto, BotMode::FullAccess];

    /// A bot folder (`bot/` with `work/`), an allowed folder, an outside folder and a home.
    struct Fixture {
        _tmp: crate::engine_native::paths::tests::TestDir,
        bot_dir: PathBuf,
        work: PathBuf,
        allowed: PathBuf,
        outside: PathBuf,
        home: PathBuf,
        data: PathBuf,
    }

    impl Fixture {
        /// Loaded fresh at each call, like once per turn.
        fn roots(&self) -> ProtectedRoots {
            ProtectedRoots::load(&self.home, &self.data)
        }
    }

    fn fixture() -> Fixture {
        let tmp = crate::engine_native::paths::tests::tempdir();
        let root = tmp.path().to_path_buf();
        let bot_dir = root.join("bot");
        let work = bot_dir.join("work");
        let allowed = root.join("allowed");
        let outside = root.join("outside");
        let home = root.join("home");
        // A daemon data dir outside the home (`--data-dir`).
        let data = root.join("data");
        for d in [&work, &allowed, &outside, &home, &data] {
            fs::create_dir_all(d).unwrap();
        }
        Fixture {
            _tmp: tmp,
            bot_dir,
            work,
            allowed,
            outside,
            home,
            data,
        }
    }

    fn bot(mode: BotMode, folders: &[&Path]) -> Bot {
        Bot {
            id: "bot_1".into(),
            name: "Bot".into(),
            avatar: "a".into(),
            persona: String::new(),
            engine: BotEngine::Native {
                vendor: crate::model::NativeVendor::Anthropic,
                model: "claude-opus-5-5".into(),
                secret_id: "BOT_ANTHROPIC_API_KEY".into(),
            },
            mode,
            workspace: BotWorkspace::Session,
            policy: BotPolicy {
                allowed_folders: folders
                    .iter()
                    .map(|f| f.to_string_lossy().into_owned())
                    .collect(),
                ..Default::default()
            },
            limits: BotLimits::default(),
            home_thread_id: "t1".into(),
            status: BotStatus::Working,
            status_reason: None,
            created_at: 0,
            updated_at: 0,
        }
    }

    /// A local turn (no webhook) with the fixture's home.
    fn local(b: &Bot, f: &Fixture, call: &NativeToolCall<'_>, stopped: bool) -> Decision {
        decide_native(b, &f.bot_dir, call, stopped, InboxOrigin::Local, &f.roots())
    }

    fn read(f: &Fixture, mode: BotMode, origin: InboxOrigin, path: &Path) -> Decision {
        let b = bot(mode, &[&f.allowed]);
        let call = NativeToolCall::ReadFile { path };
        decide_native(&b, &f.bot_dir, &call, false, origin, &f.roots())
    }

    fn write(f: &Fixture, mode: BotMode, path: &Path) -> Decision {
        let b = bot(mode, &[&f.allowed]);
        local(&b, f, &NativeToolCall::WriteFile { path }, false)
    }

    fn shell(f: &Fixture, mode: BotMode, cwd: &Path) -> Decision {
        let b = bot(mode, &[&f.allowed]);
        local(&b, f, &NativeToolCall::Shell { cwd }, false)
    }

    /// The logon task starts the daemon in its data folder. The home beside that folder, on the
    /// same drive, is usable; the data folder and what it holds are not.
    #[test]
    fn a_home_beside_the_data_folder_is_usable_when_the_daemon_runs_in_it() {
        let data = std::env::current_dir().unwrap();
        let beside = data.parent().unwrap();
        assert!(usable_home(beside, &data));
        assert!(usable_home(&beside.join("fondation-no-such-home"), &data));
        assert!(!usable_home(&data, &data));
        assert!(!usable_home(&data.join("home"), &data));
    }

    #[test]
    fn read_is_free_in_every_mode() {
        let f = fixture();
        for mode in MODES {
            let b = bot(mode, &[&f.allowed]);
            for path in [f.outside.join("x.txt"), f.home.join(".zshrc")] {
                let call = NativeToolCall::ReadFile { path: &path };
                assert_eq!(local(&b, &f, &call, false), Decision::Execute);
            }
        }
    }

    #[test]
    fn memory_write_is_free_in_supervised() {
        let f = fixture();
        for mode in MODES {
            assert_eq!(
                write(&f, mode, &f.bot_dir.join("MEMORY.md")),
                Decision::Execute
            );
            assert_eq!(
                write(&f, mode, &f.work.join("notes/a.md")),
                Decision::Execute
            );
        }
    }

    #[test]
    fn write_matrix_outside_the_bot_folder() {
        let f = fixture();
        let in_allowed = f.allowed.join("x.txt");
        let elsewhere = f.outside.join("x.txt");
        assert_eq!(
            write(&f, BotMode::Supervised, &in_allowed),
            Decision::AskCard
        );
        assert_eq!(write(&f, BotMode::Auto, &in_allowed), Decision::Execute);
        assert_eq!(
            write(&f, BotMode::FullAccess, &in_allowed),
            Decision::Execute
        );
        assert_eq!(
            write(&f, BotMode::Supervised, &elsewhere),
            Decision::AskCard
        );
        assert_eq!(write(&f, BotMode::Auto, &elsewhere), Decision::AskCard);
        assert_eq!(
            write(&f, BotMode::FullAccess, &elsewhere),
            Decision::Execute
        );
    }

    #[test]
    fn shell_in_work_dir_auto_executes_supervised_asks() {
        let f = fixture();
        for cwd in [f.work.clone(), f.work.join("sub"), f.allowed.clone()] {
            assert_eq!(shell(&f, BotMode::Auto, &cwd), Decision::Execute);
            assert_eq!(shell(&f, BotMode::Supervised, &cwd), Decision::AskCard);
        }
    }

    #[test]
    fn shell_outside_allowed_auto_asks_card() {
        let f = fixture();
        // The bot folder itself is not its work folder.
        for cwd in [f.outside.clone(), f.bot_dir.clone(), f.home.clone()] {
            assert_eq!(shell(&f, BotMode::Auto, &cwd), Decision::AskCard);
        }
    }

    #[test]
    fn full_access_executes_everything() {
        let f = fixture();
        let b = bot(BotMode::FullAccess, &[]);
        let out = f.outside.join("x");
        for call in [
            NativeToolCall::Shell { cwd: &f.outside },
            NativeToolCall::ReadFile { path: &out },
            NativeToolCall::WriteFile { path: &out },
        ] {
            assert_eq!(local(&b, &f, &call, false), Decision::Execute);
        }
    }

    #[test]
    fn stopped_refuses_everything() {
        let f = fixture();
        let memory = f.bot_dir.join("MEMORY.md");
        for mode in MODES {
            let b = bot(mode, &[&f.allowed]);
            for call in [
                NativeToolCall::Shell { cwd: &f.work },
                NativeToolCall::ReadFile { path: &memory },
                NativeToolCall::WriteFile { path: &memory },
            ] {
                assert_eq!(
                    local(&b, &f, &call, true),
                    Decision::Refuse(RefuseReason::Stopped)
                );
            }
        }
    }

    #[test]
    fn webhook_turn_is_clamped_to_supervised() {
        let f = fixture();
        let clamped = bot(
            effective_mode(BotMode::Auto, InboxOrigin::Webhook),
            &[&f.allowed],
        );
        let in_allowed = f.allowed.join("x.txt");
        assert_eq!(
            local(&clamped, &f, &NativeToolCall::Shell { cwd: &f.work }, false),
            Decision::AskCard
        );
        assert_eq!(
            local(
                &clamped,
                &f,
                &NativeToolCall::WriteFile { path: &in_allowed },
                false
            ),
            Decision::AskCard
        );
    }

    #[test]
    fn webhook_turn_cards_every_write_in_the_bot_folder() {
        let f = fixture();
        let memory = f.bot_dir.join("MEMORY.md");
        fs::write(&memory, "notes").unwrap();
        let script = f.work.join("run.sh");
        let new_file = f.bot_dir.join("new.md");
        for mode in MODES {
            let b = bot(mode, &[&f.allowed]);
            for path in [&memory, &script, &new_file] {
                let call = NativeToolCall::WriteFile { path };
                assert_eq!(
                    decide_native(
                        &b,
                        &f.bot_dir,
                        &call,
                        false,
                        InboxOrigin::Webhook,
                        &f.roots()
                    ),
                    Decision::AskCard,
                    "{mode:?} {path:?}"
                );
                // A local turn still writes its own folder freely.
                assert_eq!(local(&b, &f, &call, false), Decision::Execute, "{mode:?}");
            }
        }
    }

    #[test]
    fn dotdot_escape_asks_card() {
        let f = fixture();
        let p = resolve(&f.allowed, "../outside/x.txt", &f.home).unwrap();
        assert_eq!(write(&f, BotMode::Auto, &p), Decision::AskCard);
        let p = resolve(&f.work, "../../outside", &f.home).unwrap();
        assert_eq!(shell(&f, BotMode::Auto, &p), Decision::AskCard);
        // An unresolved `..` is judged as the kernel would see it.
        let raw = f.bot_dir.join("../outside/x.txt");
        assert_eq!(write(&f, BotMode::Supervised, &raw), Decision::AskCard);
    }

    #[test]
    fn symlink_out_of_allowed_folder_asks_card() {
        let f = fixture();
        link_dir(&f.outside, &f.allowed.join("link"));
        let p = resolve(&f.allowed, "link/x.txt", &f.home).unwrap();
        assert_eq!(write(&f, BotMode::Auto, &p), Decision::AskCard);
        // Even without `resolve`, the policy follows the link itself.
        assert_eq!(
            write(&f, BotMode::Auto, &f.allowed.join("link/x.txt")),
            Decision::AskCard
        );
        assert_eq!(
            shell(&f, BotMode::Auto, &f.allowed.join("link")),
            Decision::AskCard
        );
    }

    #[test]
    fn symlink_in_bot_folder_pointing_out_is_not_free() {
        let f = fixture();
        link_dir(&f.outside, &f.work.join("out"));
        // A link to a folder not yet created.
        link_dir(&f.outside.join("later"), &f.work.join("dangling-dir"));
        let raws = vec!["work/out/x.txt", "work/dangling-dir/x.txt"];
        // A link to an existing file and a dangling link to a file not yet created (a junction
        // only names a folder).
        #[cfg(unix)]
        let raws = {
            let mut raws = raws;
            fs::write(f.outside.join("target.txt"), "x").unwrap();
            symlink(f.outside.join("target.txt"), f.bot_dir.join("MEMORY.md")).unwrap();
            symlink(f.outside.join("new.txt"), f.work.join("dangling")).unwrap();
            raws.extend(["MEMORY.md", "work/dangling"]);
            raws
        };
        for raw in raws {
            let p = resolve(&f.bot_dir, raw, &f.home).unwrap();
            assert_eq!(write(&f, BotMode::Supervised, &p), Decision::AskCard);
            assert_eq!(write(&f, BotMode::Auto, &p), Decision::AskCard);
            let unresolved = f.bot_dir.join(raw);
            assert_eq!(write(&f, BotMode::Auto, &unresolved), Decision::AskCard);
        }
        let p = resolve(&f.work, "out", &f.home).unwrap();
        assert_eq!(shell(&f, BotMode::Auto, &p), Decision::AskCard);
    }

    #[test]
    fn allowed_folder_reached_through_a_link_counts() {
        let f = fixture();
        // The configured folder is a link; the path is given by its real location.
        let alias = f.home.join("alias");
        link_dir(&f.allowed, &alias);
        let b = bot(BotMode::Auto, &[&alias]);
        let real = crate::engine_native::paths::tests::canon(&f.allowed).join("x.txt");
        assert_eq!(
            local(&b, &f, &NativeToolCall::WriteFile { path: &real }, false),
            Decision::Execute
        );
    }

    #[test]
    fn sibling_with_a_shared_prefix_is_not_inside() {
        let f = fixture();
        let sibling = f.allowed.with_file_name("allowed-other");
        fs::create_dir_all(&sibling).unwrap();
        assert_eq!(
            write(&f, BotMode::Auto, &sibling.join("x.txt")),
            Decision::AskCard
        );
        let bot_sibling = f.bot_dir.with_file_name("bot2");
        fs::create_dir_all(&bot_sibling).unwrap();
        assert_eq!(
            write(&f, BotMode::Supervised, &bot_sibling.join("MEMORY.md")),
            Decision::AskCard
        );
    }

    #[test]
    fn relative_or_unusable_allowed_folders_never_match() {
        let f = fixture();
        let b = bot(BotMode::Auto, &[Path::new("allowed"), Path::new("")]);
        let p = f.allowed.join("x.txt");
        assert_eq!(
            local(&b, &f, &NativeToolCall::WriteFile { path: &p }, false),
            Decision::AskCard
        );
        // A relative call path never matches either.
        assert_eq!(
            write(&f, BotMode::Auto, Path::new("bot/MEMORY.md")),
            Decision::AskCard
        );
    }

    #[test]
    fn tilde_and_relative_resolve() {
        let f = fixture();
        let canon = crate::engine_native::paths::tests::canon;
        assert_eq!(
            resolve(&f.work, "notes.md", &f.home).unwrap(),
            canon(&f.work).join("notes.md")
        );
        assert_eq!(
            resolve(&f.work, "~/a.txt", &f.home).unwrap(),
            canon(&f.home).join("a.txt")
        );
        assert!(resolve(&f.work, "a\0b", &f.home).is_err());
    }

    #[test]
    fn prefix_is_not_containment() {
        assert!(!crate::engine_native::paths::is_within(
            Path::new("/a/bc"),
            Path::new("/a/b")
        ));
    }

    /// Folders written with their 8.3 alias (`C:\Users\X\ONEDRI~1`, `C:\PROGRA~1`) meet the
    /// rules of their long name, for a file that exists and a new file in an existing folder,
    /// in each tool: a protected folder stays refused, a credential folder stays carded, and an
    /// allowed folder works either way round.
    #[cfg(windows)]
    #[test]
    fn short_names_meet_the_folder_rules_windows() {
        let f = fixture();
        let userdata = f.home.join(".fondation").join("userdata");
        let ssh = f.home.join(".ssh");
        let wide = f.outside.join("Allowed Long Folder");
        for d in [&userdata, &ssh, &wide] {
            fs::create_dir_all(d).unwrap();
        }
        fs::write(userdata.join("notes.txt"), "s").unwrap();
        fs::write(ssh.join("id"), "k").unwrap();
        let short = fondation_platform::fs_identity::short_path;
        let (Some(fondation), Some(ssh_short), Some(wide_short)) =
            (short(&f.home.join(".fondation")), short(&ssh), short(&wide))
        else {
            skip(OnCi::Has, "no 8.3 names on this volume");
            return;
        };
        for p in [
            fondation.join("userdata").join("notes.txt"),
            fondation.join("userdata").join("new.txt"),
        ] {
            assert_refused_everywhere(&f, &f.bot_dir, &p);
        }
        // The home is allowed: only the credential rule cards these.
        let home_allowed = bot(BotMode::Auto, &[&f.home]);
        let card = |call: NativeToolCall<'_>| local(&home_allowed, &f, &call, false);
        for p in [ssh_short.join("id"), ssh_short.join("new")] {
            assert_eq!(
                card(NativeToolCall::WriteFile { path: &p }),
                Decision::AskCard,
                "{p:?}"
            );
            assert_eq!(
                card(NativeToolCall::ReadFile { path: &p }),
                Decision::AskCard,
                "{p:?}"
            );
        }
        assert_eq!(
            card(NativeToolCall::Shell { cwd: &ssh_short }),
            Decision::AskCard
        );
        // A credential location that does not exist yet, reached through the home's short
        // name (the fixture's root is reached by its 8.3 alias) while the roots were loaded
        // from the long home, as the daemon's `HOME` is: carded too.
        assert!(f.home.to_string_lossy().contains('~'), "{:?}", f.home);
        let long_home = crate::engine_native::paths::tests::canon(&f.home);
        let long_roots = ProtectedRoots::load(&long_home, &f.data);
        let by_long = |call: NativeToolCall<'_>| {
            let origin = InboxOrigin::Local;
            decide_native(&home_allowed, &f.bot_dir, &call, false, origin, &long_roots)
        };
        let aws = f.home.join(".aws");
        let creds = aws.join("credentials");
        assert_eq!(
            by_long(NativeToolCall::WriteFile { path: &creds }),
            Decision::AskCard
        );
        assert_eq!(
            by_long(NativeToolCall::Shell { cwd: &aws }),
            Decision::AskCard
        );
        // The same folder outside the credential list runs: the card above is that rule.
        let plain = f.home.join("notes").join("x.txt");
        assert_eq!(
            card(NativeToolCall::WriteFile { path: &plain }),
            Decision::Execute
        );
        for (allowed, used) in [(&wide_short, &wide), (&wide, &wide_short)] {
            let b = bot(BotMode::Auto, &[allowed]);
            for p in [used.join("x.txt"), used.join("new").join("x.txt")] {
                let call = NativeToolCall::WriteFile { path: &p };
                assert_eq!(local(&b, &f, &call, false), Decision::Execute, "{p:?}");
            }
            let call = NativeToolCall::Shell { cwd: used };
            assert_eq!(local(&b, &f, &call, false), Decision::Execute, "{used:?}");
        }
    }

    fn assert_refused_everywhere(f: &Fixture, bot_dir: &Path, path: &Path) {
        let roots = f.roots();
        for mode in MODES {
            let b = bot(mode, &[&f.allowed, &f.home, &f.data]);
            for call in [
                NativeToolCall::ReadFile { path },
                NativeToolCall::WriteFile { path },
            ] {
                for origin in [InboxOrigin::Local, InboxOrigin::Webhook] {
                    assert_eq!(
                        decide_native(&b, bot_dir, &call, false, origin, &roots),
                        Decision::Refuse(RefuseReason::ProtectedPath),
                        "{mode:?} {call:?} {origin:?}"
                    );
                }
            }
        }
    }

    #[test]
    fn fondation_folders_are_refused_in_every_mode() {
        let f = fixture();
        let support = f.home.join("Library/Application Support/Fondation");
        let userdata = f.home.join(".fondation/userdata");
        fs::create_dir_all(&support).unwrap();
        fs::create_dir_all(&userdata).unwrap();
        fs::create_dir_all(f.data.join("webhook-secrets")).unwrap();
        let vault = std::env::temp_dir().join("fondation-secrets/vault_abc/OPENAI_API_KEY");
        let secrets = [
            support.join("computer.token"),
            support.join("anything.json"),
            userdata.join("api-token"),
            userdata.join("cloud_noise.key"),
            userdata.join("state.sqlite"),
            userdata.join("mcp-oauth.json"),
            f.home.join(".fondation/bots/bot_other/MEMORY.md"),
            // The daemon's own data dir, outside the home.
            f.data.join("api-token"),
            f.data.join("cloud.json"),
            f.data.join("webhook-secrets/task_1"),
            f.data.join("state.sqlite"),
            // Case does not get around the roots (APFS is case-insensitive by default).
            support.join("COMPUTER.TOKEN"),
            f.home.join(".Fondation/userdata/x"),
            f.home.join("LIBRARY/application support/fondation/x"),
            // Secret names anywhere.
            f.outside.join("computer.token"),
            f.outside.join("api-token"),
            vault,
        ];
        for path in &secrets {
            assert_refused_everywhere(&f, &f.bot_dir, path);
        }
        // `/.vol/<dev>/<ino>` addresses files by inode, past every name.
        #[cfg(unix)]
        assert_refused_everywhere(&f, &f.bot_dir, Path::new("/.vol/1/2"));
    }

    #[test]
    fn missing_roots_are_matched_by_folded_text() {
        let f = fixture();
        // Neither `.fondation` nor the data dir's child exists yet.
        assert_refused_everywhere(&f, &f.bot_dir, &f.home.join(".FONDATION/new/x"));
        assert_refused_everywhere(&f, &f.bot_dir, &f.data.join("later/x"));
    }

    #[test]
    fn link_to_a_secret_file_is_refused() {
        let f = fixture();
        let userdata = f.home.join(".fondation/userdata");
        fs::create_dir_all(&userdata).unwrap();
        fs::write(userdata.join("state.sqlite"), "t").unwrap();
        // Folder links from `work/` to `~/.fondation` and to its `userdata`.
        link_dir(&f.home.join(".fondation"), &f.work.join("fon"));
        link_dir(&userdata, &f.work.join("ud"));
        let raws = vec![
            "fon/userdata/state.sqlite",
            "ud/state.sqlite",
            "fon/new.txt",
        ];
        #[cfg(unix)]
        let raws = {
            let mut raws = raws;
            symlink(userdata.join("state.sqlite"), f.work.join("notes.txt")).unwrap();
            raws.push("notes.txt");
            raws
        };
        let mut paths = Vec::new();
        for raw in raws {
            paths.push(resolve(&f.work, raw, &f.home).unwrap());
            paths.push(f.work.join(raw));
        }
        for path in paths {
            assert_eq!(
                read(&f, BotMode::FullAccess, InboxOrigin::Local, &path),
                Decision::Refuse(RefuseReason::ProtectedPath),
                "{path:?}"
            );
        }
    }

    #[test]
    fn own_bot_folder_is_free_but_not_its_journal() {
        let f = fixture();
        let bot_dir = f.home.join(".fondation/bots/bot_1");
        fs::create_dir_all(bot_dir.join("work")).unwrap();
        fs::create_dir_all(bot_dir.join("journal")).unwrap();
        let roots = f.roots();
        let b = bot(BotMode::Supervised, &[]);
        let decide = |call: NativeToolCall<'_>| {
            decide_native(&b, &bot_dir, &call, false, InboxOrigin::Local, &roots)
        };
        for rel in ["MEMORY.md", "work/notes.md", "work/a.token"] {
            let p = bot_dir.join(rel);
            assert_eq!(
                decide(NativeToolCall::WriteFile { path: &p }),
                Decision::Execute
            );
            assert_eq!(
                decide(NativeToolCall::ReadFile { path: &p }),
                Decision::Execute
            );
        }
        for rel in ["journal/2026-12-15.jsonl", "journal", "work/api-token"] {
            assert_refused_everywhere(&f, &bot_dir, &bot_dir.join(rel));
        }
        // Another bot's folder next to it is refused.
        assert_refused_everywhere(
            &f,
            &bot_dir,
            &f.home.join(".fondation/bots/bot_2/MEMORY.md"),
        );
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn firmlink_path_is_judged_by_identity() {
        let f = fixture();
        let ssh = f.home.join(".ssh");
        let userdata = f.home.join(".fondation/userdata");
        fs::create_dir_all(&ssh).unwrap();
        fs::create_dir_all(&userdata).unwrap();
        fs::write(ssh.join("id_ed25519"), "k").unwrap();
        fs::write(userdata.join("api-token"), "t").unwrap();
        fs::write(userdata.join("other"), "t").unwrap();
        let data_volume = Path::new("/System/Volumes/Data");
        let via = |p: &Path| {
            let real = fs::canonicalize(p).unwrap();
            data_volume.join(real.strip_prefix("/").unwrap())
        };
        let key = via(&ssh.join("id_ed25519"));
        if !key.exists() {
            skip(OnCi::Has, "the temp dir is not on the data volume");
            return;
        }
        assert_eq!(
            read(&f, BotMode::Auto, InboxOrigin::Local, &key),
            Decision::AskCard
        );
        assert_refused_everywhere(&f, &f.bot_dir, &via(&userdata.join("other")));
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn location_created_after_load_is_matched_by_identity() {
        let f = fixture();
        let roots = f.roots();
        // `~/.ssh` did not exist when the roots were loaded.
        let ssh = f.home.join(".ssh");
        fs::create_dir_all(&ssh).unwrap();
        fs::write(ssh.join("id"), "k").unwrap();
        let real = fs::canonicalize(ssh.join("id")).unwrap();
        let via = Path::new("/System/Volumes/Data").join(real.strip_prefix("/").unwrap());
        if !via.exists() {
            skip(OnCi::Has, "the temp dir is not on the data volume");
            return;
        }
        let b = bot(BotMode::Auto, &[]);
        let call = NativeToolCall::ReadFile { path: &via };
        assert_eq!(
            decide_native(&b, &f.bot_dir, &call, false, InboxOrigin::Local, &roots),
            Decision::AskCard
        );
    }

    #[test]
    fn roots_load_is_cheap() {
        let f = fixture();
        let roots = f.roots();
        let started = std::time::Instant::now();
        for _ in 0..200 {
            std::hint::black_box(LoadedRoots::stat(&roots));
        }
        let per_call = started.elapsed() / 200;
        eprintln!("LoadedRoots::stat: {per_call:?} per call");
        // Windows opens each location to read its identity: about 10 ms in a debug build.
        let limit = if cfg!(windows) { 100 } else { 20 };
        assert!(
            per_call < std::time::Duration::from_millis(limit),
            "{per_call:?}"
        );
    }

    #[test]
    fn hard_linked_files_are_refused_outside_full_access() {
        let f = fixture();
        let userdata = f.home.join(".fondation/userdata");
        fs::create_dir_all(&userdata).unwrap();
        fs::write(userdata.join("api-token"), "t").unwrap();
        fs::hard_link(userdata.join("api-token"), f.work.join("copy.txt")).unwrap();
        fs::write(f.outside.join("plain.txt"), "p").unwrap();
        fs::hard_link(f.outside.join("plain.txt"), f.outside.join("twin.txt")).unwrap();
        for path in [f.work.join("copy.txt"), f.outside.join("twin.txt")] {
            for mode in [BotMode::Supervised, BotMode::Auto] {
                assert_eq!(
                    read(&f, mode, InboxOrigin::Local, &path),
                    Decision::Refuse(RefuseReason::ProtectedPath),
                    "{mode:?}"
                );
            }
            assert_eq!(
                read(&f, BotMode::FullAccess, InboxOrigin::Local, &path),
                Decision::Execute
            );
        }
        // One link only: free as before.
        fs::write(f.work.join("single.txt"), "s").unwrap();
        assert_eq!(
            read(
                &f,
                BotMode::Auto,
                InboxOrigin::Local,
                &f.work.join("single.txt")
            ),
            Decision::Execute
        );
    }

    #[test]
    fn credential_paths_need_a_card_outside_full_access() {
        let f = fixture();
        let mut paths: Vec<PathBuf> = CREDENTIAL_PATHS.iter().map(|p| f.home.join(p)).collect();
        paths.extend(
            [
                ".ssh/id_ed25519",
                ".config/gh/hosts.yml",
                ".codex/auth.json",
                ".claude/.credentials.json",
                ".kube/config",
                ".terraform.d/credentials.tfrc.json",
                "Library/Messages/chat.db",
                "Library/Mail/V10/x.emlx",
                "Library/Application Support/Google/Chrome/Default/Login Data",
                "Library/Application Support/BraveSoftware/Brave-Browser/Default/Cookies",
                "Library/Application Support/Microsoft Edge/Default/Login Data",
                "Library/Application Support/Arc/User Data/Default/Cookies",
                "Library/Application Support/Vivaldi/Default/Login Data",
                "Library/Application Support/com.operasoftware.Opera/Login Data",
                "Library/Application Support/Firefox/Profiles/p/logins.json",
                "Library/Containers/com.apple.Safari/Data/x",
                ".python_history",
                ".node_repl_history",
                ".SSH/id_rsa",
            ]
            .iter()
            .map(|p| f.home.join(p)),
        );
        let roots = f.roots();
        for path in &paths {
            for call in [
                NativeToolCall::ReadFile { path },
                NativeToolCall::WriteFile { path },
            ] {
                for mode in [BotMode::Supervised, BotMode::Auto] {
                    // Even with the whole home as an allowed folder.
                    let b = bot(mode, &[&f.home]);
                    assert_eq!(
                        decide_native(&b, &f.bot_dir, &call, false, InboxOrigin::Local, &roots),
                        Decision::AskCard,
                        "{path:?} {mode:?}"
                    );
                }
                let full = bot(BotMode::FullAccess, &[]);
                assert_eq!(
                    decide_native(&full, &f.bot_dir, &call, false, InboxOrigin::Local, &roots),
                    Decision::Execute,
                    "{path:?}"
                );
            }
        }
        // Existing locations: case is folded by identity, a link is judged by its target.
        let ssh = f.home.join(".ssh");
        fs::create_dir_all(&ssh).unwrap();
        fs::write(f.home.join(".netrc"), "machine x").unwrap();
        let b = bot(BotMode::Auto, &[&f.home]);
        assert_eq!(
            local(&b, &f, &NativeToolCall::Shell { cwd: &ssh }, false),
            Decision::AskCard
        );
        // A folder link from `work/` to `~/.ssh`.
        link_dir(&ssh, &f.work.join("keys"));
        let p = resolve(&f.work, "keys/id_rsa", &f.home).unwrap();
        for path in [p, f.work.join("keys/id_rsa")] {
            assert_eq!(
                read(&f, BotMode::Auto, InboxOrigin::Local, &path),
                Decision::AskCard,
                "{path:?}"
            );
        }
        assert_eq!(
            read(
                &f,
                BotMode::Auto,
                InboxOrigin::Local,
                &f.home.join(".NETRC")
            ),
            Decision::AskCard
        );
        // Neighbours with a shared prefix, and a history file below the home, are not covered.
        for free in [
            ".sshx/a",
            ".netrc.bak",
            "notes/.zsh_history_notes",
            "src/.x_history",
        ] {
            assert_eq!(
                read(&f, BotMode::Auto, InboxOrigin::Local, &f.home.join(free)),
                Decision::Execute,
                "{free}"
            );
        }
    }

    #[test]
    fn webhook_reads_outside_bot_and_allowed_folders_need_a_card() {
        let f = fixture();
        for mode in MODES {
            let w = InboxOrigin::Webhook;
            assert_eq!(
                read(&f, mode, w, &f.outside.join("x.txt")),
                Decision::AskCard,
                "{mode:?}"
            );
            assert_eq!(read(&f, mode, w, &f.home.join("a.txt")), Decision::AskCard);
            assert_eq!(
                read(&f, mode, w, &f.bot_dir.join("MEMORY.md")),
                Decision::Execute
            );
            assert_eq!(
                read(&f, mode, w, &f.allowed.join("x.txt")),
                Decision::Execute
            );
            // Local turns keep free reads.
            assert_eq!(
                read(&f, mode, InboxOrigin::Local, &f.outside.join("x.txt")),
                Decision::Execute
            );
        }
        // A link out of the bot folder does not make a webhook read free.
        link_dir(&f.outside, &f.work.join("out"));
        let p = resolve(&f.work, "out/x.txt", &f.home).unwrap();
        assert_eq!(
            read(&f, BotMode::Auto, InboxOrigin::Webhook, &p),
            Decision::AskCard
        );
    }

    #[test]
    fn webhook_origin_clamps_an_unclamped_bot() {
        let f = fixture();
        for mode in MODES {
            let b = bot(mode, &[&f.allowed]);
            let out = f.outside.join("x.txt");
            for call in [
                NativeToolCall::Shell { cwd: &f.work },
                NativeToolCall::WriteFile { path: &out },
            ] {
                assert_eq!(
                    decide_native(
                        &b,
                        &f.bot_dir,
                        &call,
                        false,
                        InboxOrigin::Webhook,
                        &f.roots()
                    ),
                    Decision::AskCard,
                    "{mode:?} {call:?}"
                );
            }
        }
    }

    #[test]
    fn unresolvable_path_asks_card_in_every_mode() {
        let f = fixture();
        link_dir(&f.outside.join("b"), &f.outside.join("a"));
        link_dir(&f.outside.join("a"), &f.outside.join("b"));
        let looped = f.outside.join("a/x");
        for mode in MODES {
            let b = bot(mode, &[]);
            for call in [
                NativeToolCall::ReadFile { path: &looped },
                NativeToolCall::WriteFile {
                    path: Path::new("rel.txt"),
                },
            ] {
                assert_eq!(local(&b, &f, &call, false), Decision::AskCard, "{mode:?}");
            }
        }
    }
}
