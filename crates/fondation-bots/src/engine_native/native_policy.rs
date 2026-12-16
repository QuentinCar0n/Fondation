//! Policy of the native engine's own tools (`shell`, `read_file`, `write_file`), plan decision 3.
//!
//! | Call | Supervised | Auto | Full access |
//! |---|---|---|---|
//! | `ReadFile` | Execute | Execute | Execute |
//! | `WriteFile` in the bot folder | Execute | Execute | Execute |
//! | `WriteFile` in an allowed folder | AskCard | Execute | Execute |
//! | `WriteFile` elsewhere | AskCard | AskCard | Execute |
//! | `Shell` with its cwd in `work/` or an allowed folder | AskCard | Execute | Execute |
//! | `Shell` elsewhere | AskCard | AskCard | Execute |
//! | any call during the global stop | Refuse(Stopped) | Refuse(Stopped) | Refuse(Stopped) |
//!
//! Writing to the bot folder is free in every mode so the bot can keep `MEMORY.md` without a
//! card. Paths are judged after links and `..` are resolved ([`super::paths`]), so a link in the
//! bot folder that points out of it is judged by its target.

use super::paths::is_within;
use crate::model::{Bot, BotMode};
use crate::policy::{Decision, RefuseReason};
use std::path::Path;

/// A native tool call, with the path it acts on. Pass the path returned by
/// [`super::paths::resolve`] and act on that same path, so the target judged is the one used.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NativeToolCall<'a> {
    Shell { cwd: &'a Path },
    ReadFile { path: &'a Path },
    WriteFile { path: &'a Path },
}

/// Decides one native tool call. `bot.mode` must already be the turn's mode
/// (`policy::effective_mode`: a webhook turn runs as Supervised), as `computer/mcp.rs` does for
/// the computer tools. `bot_dir` is `~/.fondation/bots/<id>/`; `stopped` is the global stop.
/// Auto's allowed folders are `bot.policy.allowed_folders`, the list `app_open` of a file uses;
/// a relative entry never matches.
pub fn decide_native(
    bot: &Bot,
    bot_dir: &Path,
    call: &NativeToolCall<'_>,
    stopped: bool,
) -> Decision {
    if stopped {
        return Decision::Refuse(RefuseReason::Stopped);
    }
    match *call {
        NativeToolCall::ReadFile { .. } => Decision::Execute,
        NativeToolCall::WriteFile { path } if is_within(path, bot_dir) => Decision::Execute,
        NativeToolCall::WriteFile { path } => by_mode(bot, in_allowed_folder(bot, path)),
        NativeToolCall::Shell { cwd } => {
            let confined = is_within(cwd, &bot_dir.join("work")) || in_allowed_folder(bot, cwd);
            by_mode(bot, confined)
        }
    }
}

/// Full access runs everything; Auto runs what stays in its folders; the rest is carded.
fn by_mode(bot: &Bot, in_folders: bool) -> Decision {
    match bot.mode {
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

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine_native::paths::resolve;
    use crate::inbox::InboxOrigin;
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

    fn write(f: &Fixture, mode: BotMode, path: &Path) -> Decision {
        let b = bot(mode, &[&f.allowed]);
        decide_native(&b, &f.bot_dir, &NativeToolCall::WriteFile { path }, false)
    }

    fn shell(f: &Fixture, mode: BotMode, cwd: &Path) -> Decision {
        let b = bot(mode, &[&f.allowed]);
        decide_native(&b, &f.bot_dir, &NativeToolCall::Shell { cwd }, false)
    }

    #[test]
    fn read_is_free_in_every_mode() {
        let f = fixture();
        for mode in MODES {
            let b = bot(mode, &[&f.allowed]);
            for path in [f.outside.join("x.txt"), f.home.join(".zshrc")] {
                let call = NativeToolCall::ReadFile { path: &path };
                assert_eq!(
                    decide_native(&b, &f.bot_dir, &call, false),
                    Decision::Execute
                );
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
            assert_eq!(
                decide_native(&b, &f.bot_dir, &call, false),
                Decision::Execute
            );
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
                    decide_native(&b, &f.bot_dir, &call, true),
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
            decide_native(
                &clamped,
                &f.bot_dir,
                &NativeToolCall::Shell { cwd: &f.work },
                false
            ),
            Decision::AskCard
        );
        assert_eq!(
            decide_native(
                &clamped,
                &f.bot_dir,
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
            decide_native(
                &b,
                &f.bot_dir,
                &NativeToolCall::WriteFile { path: &real },
                false
            ),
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
            decide_native(
                &b,
                &f.bot_dir,
                &NativeToolCall::WriteFile { path: &p },
                false
            ),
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
}
