//! Policy of the native engine's own tools (`shell`, `read_file`, `write_file`), plan decision 3
//! as narrowed by the Task 3 review (fix round 1).
//!
//! Checks, in order (the mode is the turn's mode: a webhook turn runs as Supervised):
//!
//! 1. Global stop: every call is `Refuse(Stopped)`.
//! 2. A path the policy cannot resolve (relative, link loop, unreadable folder): `AskCard`.
//! 3. Fondation secret files, read or write, in every mode, Full access included:
//!    `Refuse(ProtectedPath)`. Token files (`*.token` under `~/Library/Application
//!    Support/Fondation/` or anywhere under `~/.fondation/`, and `computer.token` or
//!    `agent-browser.token` wherever they are) and vault deliveries
//!    (`<temp dir>/fondation-secrets/`).
//! 4. Full access: `Execute`.
//! 5. Credential folders (`~/.ssh`, `~/.aws`, `~/.gnupg`, `~/.config/gcloud`, `~/.azure`,
//!    `~/Library/Keychains`, `~/Library/Cookies`, Safari, Chrome and Firefox profiles): `AskCard`
//!    for any call, even inside an allowed folder.
//! 6. The matrix:
//!
//! | Call | Supervised | Auto |
//! |---|---|---|
//! | `ReadFile`, local turn | Execute | Execute |
//! | `ReadFile`, webhook turn, in the bot folder or an allowed folder | Execute | (Supervised) |
//! | `ReadFile`, webhook turn, elsewhere | AskCard | (Supervised) |
//! | `WriteFile` in the bot folder | Execute | Execute |
//! | `WriteFile` in an allowed folder | AskCard | Execute |
//! | `WriteFile` elsewhere | AskCard | AskCard |
//! | `Shell` with its cwd in `work/` or an allowed folder | AskCard | Execute |
//! | `Shell` elsewhere | AskCard | AskCard |
//!
//! Writing to the bot folder is free in every mode so the bot can keep `MEMORY.md` without a
//! card. Paths are judged after links and `..` are resolved ([`super::paths`]), so a link in the
//! bot folder that points out of it is judged by its target. The deny lists (steps 3 and 5)
//! compare components without regard to ASCII or Unicode case, since APFS volumes are
//! case-insensitive by default; the allow lists stay case-sensitive (a miss only asks a card).

use super::paths::{canonical, is_within};
use crate::inbox::InboxOrigin;
use crate::model::{Bot, BotMode};
use crate::policy::{Decision, RefuseReason, effective_mode};
use std::path::{Path, PathBuf};

/// Token files refused by name wherever they are (a daemon may run with another data dir).
const SECRET_FILE_NAMES: [&str; 2] = ["computer.token", "agent-browser.token"];

/// Folders under the home where any `*.token` file is refused.
const TOKEN_FOLDERS: [&str; 2] = ["Library/Application Support/Fondation", ".fondation"];

/// Folder under the temp dir where the vault delivers secrets as owner-only files
/// (`device_connectors::deliver_secret`).
const VAULT_DELIVERY_FOLDER: &str = "fondation-secrets";

/// Credential and browser folders under the home: a card outside Full access.
const CREDENTIAL_FOLDERS: [&str; 11] = [
    ".ssh",
    ".aws",
    ".gnupg",
    ".config/gcloud",
    ".azure",
    "Library/Keychains",
    "Library/Cookies",
    "Library/Safari",
    "Library/Containers/com.apple.Safari",
    "Library/Application Support/Google/Chrome",
    "Library/Application Support/Firefox",
];

/// A native tool call, with the path it acts on. Pass the path returned by
/// [`super::paths::resolve`] and act on that same path, so the target judged is the one used.
///
/// TODO(P2 Task 4): `write_file` must not reopen the judged path by name. Open it with
/// `openat` one component at a time from the bot folder (or the judged parent), each with
/// `O_NOFOLLOW` (and `O_NOFOLLOW | O_CREAT | O_EXCL` or `O_TRUNC` on the last one), so a link
/// swapped in between this decision and the write cannot redirect it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NativeToolCall<'a> {
    Shell { cwd: &'a Path },
    ReadFile { path: &'a Path },
    WriteFile { path: &'a Path },
}

/// Decides one native tool call. Pass the bot as stored and the origin of the turn's inbox
/// entry: the mode applied is `effective_mode(bot.mode, origin)` (a webhook turn runs as
/// Supervised; an already clamped bot gives the same result). `bot_dir` is
/// `~/.fondation/bots/<id>/`; `stopped` is the global stop; `home` anchors the protected
/// folders. Auto's allowed folders are `bot.policy.allowed_folders`, the list `app_open` of a
/// file uses; a relative entry never matches.
pub fn decide_native(
    bot: &Bot,
    bot_dir: &Path,
    call: &NativeToolCall<'_>,
    stopped: bool,
    origin: InboxOrigin,
    home: &Path,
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
    let is_file_call = !matches!(call, NativeToolCall::Shell { .. });
    if is_file_call && is_secret_file(&real, home) {
        return Decision::Refuse(RefuseReason::ProtectedPath);
    }
    let mode = effective_mode(bot.mode, origin);
    if mode == BotMode::FullAccess {
        return Decision::Execute;
    }
    if in_credential_folder(&real, home) {
        return Decision::AskCard;
    }
    match *call {
        NativeToolCall::ReadFile { .. } if origin == InboxOrigin::Local => Decision::Execute,
        NativeToolCall::ReadFile { .. } => {
            if is_within(&real, bot_dir) || in_allowed_folder(bot, &real) {
                Decision::Execute
            } else {
                Decision::AskCard
            }
        }
        NativeToolCall::WriteFile { .. } if is_within(&real, bot_dir) => Decision::Execute,
        NativeToolCall::WriteFile { .. } => by_mode(mode, in_allowed_folder(bot, &real)),
        // Only the working folder is judged: the command itself may read or write any path.
        // Accepted by design, as for a provider thread in Auto (SPEC section 4.1).
        NativeToolCall::Shell { .. } => {
            let confined = is_within(&real, &bot_dir.join("work")) || in_allowed_folder(bot, &real);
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

fn in_allowed_folder(bot: &Bot, path: &Path) -> bool {
    bot.policy
        .allowed_folders
        .iter()
        .map(Path::new)
        .filter(|f| f.is_absolute())
        .any(|f| is_within(path, f))
}

/// `real` is a resolved path. Fondation token files and vault deliveries.
fn is_secret_file(real: &Path, home: &Path) -> bool {
    let name = real
        .file_name()
        .map(|n| n.to_string_lossy().to_lowercase())
        .unwrap_or_default();
    if SECRET_FILE_NAMES.contains(&name.as_str()) {
        return true;
    }
    if name.ends_with(".token")
        && TOKEN_FOLDERS
            .iter()
            .any(|f| within_ignoring_case(real, &home.join(f)))
    {
        return true;
    }
    within_ignoring_case(real, &std::env::temp_dir().join(VAULT_DELIVERY_FOLDER))
}

fn in_credential_folder(real: &Path, home: &Path) -> bool {
    CREDENTIAL_FOLDERS
        .iter()
        .any(|f| within_ignoring_case(real, &home.join(f)))
}

/// Component-wise containment of a resolved path in `root` (resolved here), case ignored.
/// A root that cannot be resolved falls back to its lexical form, so a deny list still applies.
fn within_ignoring_case(real: &Path, root: &Path) -> bool {
    let root: PathBuf = canonical(root).unwrap_or_else(|| root.to_path_buf());
    let lower = |p: &Path| -> Vec<String> {
        p.components()
            .map(|c| c.as_os_str().to_string_lossy().to_lowercase())
            .collect()
    };
    let (path, root) = (lower(real), lower(&root));
    path.len() >= root.len() && path[..root.len()] == root[..]
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine_native::paths::resolve;
    use crate::model::{BotEngine, BotLimits, BotMode, BotPolicy, BotStatus, BotWorkspace};
    use crate::policy::{RefuseReason, effective_mode};
    use std::fs;
    use std::os::unix::fs::symlink;
    use std::path::PathBuf;

    const MODES: [BotMode; 3] = [BotMode::Supervised, BotMode::Auto, BotMode::FullAccess];

    /// A bot folder (`bot/` with `work/`), an allowed folder, an outside folder and a home.
    struct Fixture {
        _tmp: tempfile::TempDir,
        bot_dir: PathBuf,
        work: PathBuf,
        allowed: PathBuf,
        outside: PathBuf,
        home: PathBuf,
    }

    fn fixture() -> Fixture {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().to_path_buf();
        let bot_dir = root.join("bot");
        let work = bot_dir.join("work");
        let allowed = root.join("allowed");
        let outside = root.join("outside");
        let home = root.join("home");
        for d in [&work, &allowed, &outside, &home] {
            fs::create_dir_all(d).unwrap();
        }
        Fixture {
            _tmp: tmp,
            bot_dir,
            work,
            allowed,
            outside,
            home,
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
        decide_native(b, &f.bot_dir, call, stopped, InboxOrigin::Local, &f.home)
    }

    fn read(f: &Fixture, mode: BotMode, origin: InboxOrigin, path: &Path) -> Decision {
        let b = bot(mode, &[&f.allowed]);
        let call = NativeToolCall::ReadFile { path };
        decide_native(&b, &f.bot_dir, &call, false, origin, &f.home)
    }

    fn write(f: &Fixture, mode: BotMode, path: &Path) -> Decision {
        let b = bot(mode, &[&f.allowed]);
        local(&b, f, &NativeToolCall::WriteFile { path }, false)
    }

    fn shell(f: &Fixture, mode: BotMode, cwd: &Path) -> Decision {
        let b = bot(mode, &[&f.allowed]);
        local(&b, f, &NativeToolCall::Shell { cwd }, false)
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
        symlink(&f.outside, f.allowed.join("link")).unwrap();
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
        // A link to an existing file and a dangling link to a file not yet created.
        fs::write(f.outside.join("target.txt"), "x").unwrap();
        symlink(f.outside.join("target.txt"), f.bot_dir.join("MEMORY.md")).unwrap();
        symlink(f.outside.join("new.txt"), f.work.join("dangling")).unwrap();
        symlink(&f.outside, f.work.join("out")).unwrap();
        for raw in ["MEMORY.md", "work/dangling", "work/out/x.txt"] {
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
        symlink(&f.allowed, &alias).unwrap();
        let b = bot(BotMode::Auto, &[&alias]);
        let real = fs::canonicalize(&f.allowed).unwrap().join("x.txt");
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
        let canon = |p: &Path| fs::canonicalize(p).unwrap();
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
    #[test]
    fn fondation_secret_files_are_refused_in_every_mode() {
        let f = fixture();
        let support = f.home.join("Library/Application Support/Fondation");
        let userdata = f.home.join(".fondation/userdata");
        fs::create_dir_all(&support).unwrap();
        fs::create_dir_all(&userdata).unwrap();
        let vault = std::env::temp_dir().join("fondation-secrets/vault_abc/OPENAI_API_KEY");
        let secrets = [
            support.join("computer.token"),
            support.join("other.token"),
            userdata.join("computer.token"),
            userdata.join("agent-browser.token"),
            f.home.join(".fondation/bots/bot_1/mcp.token"),
            // Case does not get around the list (APFS is case-insensitive by default).
            support.join("COMPUTER.TOKEN"),
            f.home.join(".Fondation/userdata/x.Token"),
            // A token file named like the daemon's, under a custom data dir.
            f.outside.join("computer.token"),
            vault,
        ];
        for mode in MODES {
            let b = bot(mode, &[&f.allowed, &f.home]);
            for path in &secrets {
                for call in [
                    NativeToolCall::ReadFile { path },
                    NativeToolCall::WriteFile { path },
                ] {
                    for origin in [InboxOrigin::Local, InboxOrigin::Webhook] {
                        assert_eq!(
                            decide_native(&b, &f.bot_dir, &call, false, origin, &f.home),
                            Decision::Refuse(RefuseReason::ProtectedPath),
                            "{mode:?} {call:?}"
                        );
                    }
                }
            }
        }
        // Other files of those folders stay readable.
        assert_eq!(
            read(
                &f,
                BotMode::Supervised,
                InboxOrigin::Local,
                &userdata.join("state.sqlite")
            ),
            Decision::Execute
        );
    }

    #[test]
    fn link_to_a_secret_file_is_refused() {
        let f = fixture();
        let userdata = f.home.join(".fondation/userdata");
        fs::create_dir_all(&userdata).unwrap();
        fs::write(userdata.join("agent-browser.token"), "t").unwrap();
        symlink(
            userdata.join("agent-browser.token"),
            f.work.join("notes.txt"),
        )
        .unwrap();
        let p = resolve(&f.work, "notes.txt", &f.home).unwrap();
        for path in [p, f.work.join("notes.txt")] {
            assert_eq!(
                read(&f, BotMode::FullAccess, InboxOrigin::Local, &path),
                Decision::Refuse(RefuseReason::ProtectedPath)
            );
        }
    }

    #[test]
    fn token_file_in_a_bot_folder_under_home_is_refused() {
        let f = fixture();
        let bot_dir = f.home.join(".fondation/bots/bot_1");
        fs::create_dir_all(bot_dir.join("work")).unwrap();
        let b = bot(BotMode::Supervised, &[]);
        let memory = bot_dir.join("MEMORY.md");
        let token = bot_dir.join("work/a.token");
        let decide = |call: NativeToolCall<'_>| {
            decide_native(&b, &bot_dir, &call, false, InboxOrigin::Local, &f.home)
        };
        assert_eq!(
            decide(NativeToolCall::WriteFile { path: &memory }),
            Decision::Execute
        );
        assert_eq!(
            decide(NativeToolCall::WriteFile { path: &token }),
            Decision::Refuse(RefuseReason::ProtectedPath)
        );
    }

    #[test]
    fn credential_folders_need_a_card_outside_full_access() {
        let f = fixture();
        let sensitive = [
            ".ssh/id_ed25519",
            ".aws/credentials",
            ".gnupg/private-keys-v1.d/k.key",
            ".config/gcloud/credentials.db",
            ".azure/msal_token_cache.json",
            "Library/Keychains/login.keychain-db",
            "Library/Cookies/Cookies.binarycookies",
            "Library/Safari/History.db",
            "Library/Containers/com.apple.Safari/Data/x",
            "Library/Application Support/Google/Chrome/Default/Login Data",
            "Library/Application Support/Firefox/Profiles/p/logins.json",
            ".SSH/id_rsa",
        ];
        for rel in sensitive {
            let path = f.home.join(rel);
            // Even with the whole home as an allowed folder.
            let call = NativeToolCall::ReadFile { path: &path };
            for mode in [BotMode::Supervised, BotMode::Auto] {
                let b = bot(mode, &[&f.home]);
                assert_eq!(
                    local(&b, &f, &call, false),
                    Decision::AskCard,
                    "{rel} {mode:?}"
                );
                let w = NativeToolCall::WriteFile { path: &path };
                assert_eq!(
                    local(&b, &f, &w, false),
                    Decision::AskCard,
                    "{rel} {mode:?}"
                );
            }
            let full = bot(BotMode::FullAccess, &[]);
            assert_eq!(local(&full, &f, &call, false), Decision::Execute, "{rel}");
        }
        // Auto shell with the home allowed still asks inside ~/.ssh.
        let ssh = f.home.join(".ssh");
        fs::create_dir_all(&ssh).unwrap();
        let b = bot(BotMode::Auto, &[&f.home]);
        assert_eq!(
            local(&b, &f, &NativeToolCall::Shell { cwd: &ssh }, false),
            Decision::AskCard
        );
        // A link from the work folder into ~/.ssh is judged by its target.
        symlink(&ssh, f.work.join("keys")).unwrap();
        let p = resolve(&f.work, "keys/id_rsa", &f.home).unwrap();
        assert_eq!(
            read(&f, BotMode::Auto, InboxOrigin::Local, &p),
            Decision::AskCard
        );
        // A neighbour with a shared prefix is not covered.
        assert_eq!(
            read(
                &f,
                BotMode::Auto,
                InboxOrigin::Local,
                &f.home.join(".sshx/a")
            ),
            Decision::Execute
        );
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
        symlink(&f.outside, f.work.join("out")).unwrap();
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
                    decide_native(&b, &f.bot_dir, &call, false, InboxOrigin::Webhook, &f.home),
                    Decision::AskCard,
                    "{mode:?} {call:?}"
                );
            }
        }
    }

    #[test]
    fn unresolvable_path_asks_card_in_every_mode() {
        let f = fixture();
        symlink(f.outside.join("b"), f.outside.join("a")).unwrap();
        symlink(f.outside.join("a"), f.outside.join("b")).unwrap();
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
