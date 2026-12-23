//! Windows only: the policy on names, identities and drives as Windows sees them.

use super::*;

/// Windows: a credential location that does not exist is compared by name as Windows does:
/// `.KUBE` would be `.kube`, but a name with the Kelvin sign is another folder.
#[test]
fn a_missing_credential_folder_is_compared_as_windows_does() {
    let f = fixture();
    let b = bot(BotMode::Auto, &[&f.home]);
    for (name, want) in [
        (".kube", Decision::AskCard),
        (".KUBE", Decision::AskCard),
        (".\u{212A}ube", Decision::Execute),
    ] {
        let dir = f.home.join(name);
        assert!(!dir.exists());
        let config = dir.join("config");
        for call in [
            NativeToolCall::ReadFile { path: &config },
            NativeToolCall::WriteFile { path: &config },
            NativeToolCall::Shell { cwd: &dir },
        ] {
            assert_eq!(local(&b, &f, &call, false), want, "{call:?}");
        }
    }
}

/// Windows: where the home tells names apart by case, `.KUBE` may still be meant for a
/// missing `.kube`: a doubt protects.
#[test]
fn a_missing_protected_folder_ignores_case_everywhere_windows() {
    let f = fixture();
    let home = f.home.join("cs");
    fs::create_dir_all(&home).unwrap();
    if !make_case_sensitive(&home) {
        return;
    }
    let f = Fixture { home, ..f };
    let b = bot(BotMode::Auto, &[&f.home]);
    let path = f.home.join(".KUBE").join("config");
    let call = NativeToolCall::WriteFile { path: &path };
    assert_eq!(local(&b, &f, &call, false), Decision::AskCard);
    assert_refused_everywhere(&f, &f.bot_dir, &f.home.join(".FONDATION").join("x"));
}

/// Sets the case flag of an empty folder; false (with a message) where it cannot be set.
fn make_case_sensitive(dir: &Path) -> bool {
    let _ = std::process::Command::new("fsutil")
        .args(["file", "setCaseSensitiveInfo"])
        .arg(dir)
        .arg("enable")
        .output();
    let made = fondation_platform::fs_identity::is_case_sensitive_dir(dir).unwrap_or(false);
    if !made {
        // Allowed in CI too: Windows sets the flag only where the Linux subsystem is on, and a
        // runner image may not have it.
        eprintln!("skipped: no case-sensitive folder here (fsutil setCaseSensitiveInfo)");
    }
    made
}

/// Windows: the rules on file names (`api-token` anywhere, the shell histories) see the long
/// name of a file given by its 8.3 alias.
#[test]
fn a_short_file_name_meets_the_name_rules_windows() {
    let f = fixture();
    let token = f.outside.join("api-token");
    let history = f.home.join(".python_history");
    for p in [&token, &history] {
        fs::write(p, "s").unwrap();
    }
    let short = fondation_platform::fs_identity::short_path;
    let (Some(token), Some(history)) = (short(&token), short(&history)) else {
        crate::engine_native::paths::tests::skip("no 8.3 names on this volume");
        return;
    };
    assert!(token.file_name().unwrap().to_string_lossy().contains('~'));
    assert!(history.file_name().unwrap().to_string_lossy().contains('~'));
    assert_refused_everywhere(&f, &f.bot_dir, &token);
    assert_eq!(
        read(&f, BotMode::Auto, InboxOrigin::Local, &history),
        Decision::AskCard
    );
}

/// Windows: a stream of a file is not a way around the rules on names: no path with a colon
/// after the drive is judged, so it asks a card, and `resolve` refuses it before.
#[test]
fn a_stream_never_reaches_the_policy_windows() {
    let f = fixture();
    let token = f.outside.join("api-token");
    fs::write(&token, "s").unwrap();
    let stream = PathBuf::from(format!("{}::$DATA", token.display()));
    // Windows reads the file through it.
    assert_eq!(fs::read_to_string(&stream).unwrap(), "s");
    assert!(resolve(&f.work, stream.to_str().unwrap(), &f.home).is_err());
    for mode in MODES {
        assert_eq!(
            read(&f, mode, InboxOrigin::Local, &stream),
            Decision::AskCard
        );
    }
}

/// Windows: a data folder given without its root (`--data-dir data`, `C:data`) is the one the
/// daemon opens, from its working folder: protected, and no home may be in it.
#[test]
fn a_relative_data_folder_is_protected_windows() {
    let f = fixture();
    let cwd = std::env::current_dir().unwrap();
    let drive = cwd.to_str().unwrap()[..2].to_string();
    for raw in ["src".to_string(), format!("{drive}src")] {
        let f = Fixture {
            data: PathBuf::from(&raw),
            home: f.home.clone(),
            allowed: f.allowed.clone(),
            outside: f.outside.clone(),
            bot_dir: f.bot_dir.clone(),
            work: f.work.clone(),
            _tmp: crate::engine_native::paths::tests::tempdir(),
        };
        assert_refused_everywhere(&f, &f.bot_dir, &cwd.join("src").join("state.sqlite"));
        assert!(!usable_home(&cwd.join("src").join("home"), &f.data));
        assert!(usable_home(&cwd, &f.data));
    }
}

/// Windows: the home reached by another drive letter (`subst`) is the same folder: allowed
/// when the home is, with its credential and Fondation locations still held back, those
/// that do not exist included.
#[test]
fn another_drive_letter_meets_the_same_rules_windows() {
    let f = fixture();
    fs::create_dir_all(f.home.join(".ssh")).unwrap();
    let Some(drive) = Subst::new(&crate::engine_native::paths::tests::canon(&f.home)) else {
        crate::engine_native::paths::tests::skip("no free drive letter for subst");
        return;
    };
    let b = bot(BotMode::Auto, &[&f.home]);
    let write = |rel: &str| {
        let path = Path::new(&drive.0).join(rel);
        local(&b, &f, &NativeToolCall::WriteFile { path: &path }, false)
    };
    assert_eq!(write("notes.txt"), Decision::Execute);
    assert_eq!(write(r".ssh\id"), Decision::AskCard);
    assert_eq!(write(r".kube\config"), Decision::AskCard);
    assert_eq!(write(".python_history"), Decision::AskCard);
    assert_eq!(
        write(r".fondation\userdata\x"),
        Decision::Refuse(RefuseReason::ProtectedPath)
    );
    assert!(!usable_home(Path::new(&drive.0), &f.data));
    let data = f.home.join("data");
    assert!(!usable_home(&Path::new(&drive.0).join("data"), &data));
}

/// A folder shown as a drive (`subst`), removed on drop.
struct Subst(String);

impl Subst {
    fn new(folder: &Path) -> Option<Self> {
        let subst = |args: &[&std::ffi::OsStr]| {
            let out = std::process::Command::new("subst").args(args).output();
            out.is_ok_and(|o| o.status.success())
        };
        ('G'..='Y').rev().find_map(|c| {
            let drive = format!("{c}:");
            let root = format!(r"{drive}\");
            (!Path::new(&root).exists()
                && subst(&[drive.as_ref(), folder.as_os_str()])
                && Path::new(&root).exists())
            .then_some(Self(root))
        })
    }
}

impl Drop for Subst {
    fn drop(&mut self) {
        let drive = self.0.trim_end_matches('\\');
        let _ = std::process::Command::new("subst")
            .args([drive, "/D"])
            .output();
    }
}

/// Windows: the bot's own folder lifts the protection of `~/.fondation` only when it is
/// surely that folder. In a case-sensitive `bots` folder, `BOT_1` is another bot.
#[test]
fn a_case_twin_of_the_bot_folder_is_not_the_bot_folder_windows() {
    let f = fixture();
    let bots = f.home.join(".fondation").join("bots");
    fs::create_dir_all(&bots).unwrap();
    if !make_case_sensitive(&bots) {
        return;
    }
    let own = bots.join("bot_1");
    let twin = bots.join("BOT_1").join("MEMORY.md");
    let b = bot(BotMode::Auto, &[]);
    let memory = own.join("MEMORY.md");
    let call = NativeToolCall::WriteFile { path: &memory };
    // Before and after both folders exist.
    for _ in 0..2 {
        assert_refused_everywhere(&f, &own, &twin);
        let got = decide_native(&b, &own, &call, false, InboxOrigin::Local, &f.roots());
        assert_eq!(got, Decision::Execute);
        fs::create_dir_all(&own).unwrap();
        fs::create_dir_all(bots.join("BOT_1")).unwrap();
    }
}

/// The sign-in places of Windows programs, below the real application folders of the account and
/// below the bot's home: a card in Supervised and in Auto, even inside an allowed folder.
#[test]
fn the_application_folders_hold_credentials_windows() {
    let f = fixture();
    let real = |var: &str| PathBuf::from(std::env::var_os(var).unwrap());
    let app = f.home.join("AppData");
    let roaming = [app.join("Roaming"), real("APPDATA")];
    let local = [app.join("Local"), real("LOCALAPPDATA")];
    // One that exists, the others missing: both forms are held back.
    fs::create_dir_all(roaming[0].join("gcloud")).unwrap();
    let b = |mode| bot(mode, &[&f.home, &f.allowed]);
    let ask = |path: &Path| {
        for mode in [BotMode::Supervised, BotMode::Auto] {
            for call in [
                NativeToolCall::ReadFile { path },
                NativeToolCall::WriteFile { path },
            ] {
                let got = local_turn(&b(mode), &f, &call);
                assert_eq!(got, Decision::AskCard, "{call:?}");
            }
        }
    };
    for dir in &roaming {
        for rel in [
            r"Microsoft\Windows\PowerShell\PSReadLine\ConsoleHost_history.txt",
            r"gcloud\application_default_credentials.json",
            r"GCLOUD\credentials.db",
            r"GitHub CLI\hosts.yml",
            r"Microsoft\Credentials\ABC",
            r"Microsoft\Protect\S-1-5-21\key",
            r"Microsoft\Vault\x",
            r"NuGet\NuGet.Config",
            r"npm\etc\npmrc",
            r"gnupg\private-keys-v1.d\k",
            r"terraform.d\credentials.tfrc.json",
            r"Mozilla\Firefox\Profiles\p\logins.json",
            r"1Password\data",
            r"Claude\config.json",
        ] {
            ask(&dir.join(rel));
        }
    }
    for dir in &local {
        for rel in [
            r"Microsoft\Credentials\ABC",
            r"Microsoft\Vault\x",
            r"Google\Chrome\User Data\Default\Login Data",
            r"Microsoft\Edge\User Data\Default\Network\Cookies",
            r"BraveSoftware\Brave-Browser\User Data\Default\Login Data",
            r"1Password\data\1password.sqlite",
            r"Docker\x",
        ] {
            ask(&dir.join(rel));
        }
    }
    ask(&f.home.join("_netrc"));
    // An ordinary file beside them is read as before.
    let plain = roaming[0].join("SomeApp").join("notes.txt");
    let call = NativeToolCall::ReadFile { path: &plain };
    assert_eq!(
        local_turn(&b(BotMode::Supervised), &f, &call),
        Decision::Execute
    );
}

fn local_turn(b: &Bot, f: &Fixture, call: &NativeToolCall<'_>) -> Decision {
    local(b, f, call, false)
}

/// `%LOCALAPPDATA%\Fondation` is refused whatever the data folder of the running daemon: the
/// identity of the default daemon, its logs.
#[test]
fn the_default_fondation_folder_is_refused_beside_another_data_folder_windows() {
    let f = fixture();
    let real = PathBuf::from(std::env::var_os("LOCALAPPDATA").unwrap());
    for dir in [f.home.join("AppData").join("Local"), real] {
        for rel in [r"data\identity.json", r"logs\fondationd.log", "x"] {
            assert_refused_everywhere(&f, &f.bot_dir, &dir.join("Fondation").join(rel));
        }
    }
}

/// A turn keeps no credential file open: while its configuration lives, and after a decision,
/// another program replaces `.docker\config.json` by a rename over it.
#[test]
fn a_credential_file_can_be_replaced_during_a_turn_windows() {
    let f = fixture();
    let docker = f.home.join(".docker");
    fs::create_dir_all(&docker).unwrap();
    let config = docker.join("config.json");
    fs::write(&config, "old").unwrap();
    let roots = f.roots();
    let b = bot(BotMode::Auto, &[&f.home]);
    let call = NativeToolCall::ReadFile { path: &config };
    let decide = || decide_native(&b, &f.bot_dir, &call, false, InboxOrigin::Local, &roots);
    assert_eq!(decide(), Decision::AskCard);
    let new = docker.join("config.json.new");
    fs::write(&new, "new").unwrap();
    // `MoveFileExW` with MOVEFILE_REPLACE_EXISTING, as most programs save.
    move_over(&new, &config).unwrap();
    assert_eq!(fs::read_to_string(&config).unwrap(), "new");
    assert_eq!(decide(), Decision::AskCard);
}

fn move_over(from: &Path, to: &Path) -> std::io::Result<()> {
    use std::os::windows::ffi::OsStrExt;
    #[link(name = "kernel32")]
    unsafe extern "system" {
        fn MoveFileExW(from: *const u16, to: *const u16, flags: u32) -> i32;
    }
    let wide = |p: &Path| -> Vec<u16> { p.as_os_str().encode_wide().chain(Some(0)).collect() };
    let (from, to) = (wide(from), wide(to));
    // SAFETY: two NUL-terminated strings that outlive the call; 1 is MOVEFILE_REPLACE_EXISTING.
    if unsafe { MoveFileExW(from.as_ptr(), to.as_ptr(), 1) } == 0 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(())
}
