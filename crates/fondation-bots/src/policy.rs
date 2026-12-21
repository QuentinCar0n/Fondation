//! Computer-call policy (SPEC section 4): decides whether a bot's computer tool call runs,
//! needs an approval card, or is refused.

use crate::inbox::InboxOrigin;
use crate::model::{Bot, BotMode};
use std::collections::HashSet;
use std::path::Path;

pub const READ_TOOLS: [&str; 3] = ["screenshot", "ax_tree", "app_list"];

pub const ALWAYS_CARD_APPS: [&str; 4] = [
    "com.apple.systempreferences",
    "com.apple.keychainaccess",
    "com.ultra.fondation.mac",
    "com.ultra.fondation.computer-helper",
];

#[derive(Debug, Clone, Default, PartialEq)]
pub struct ComputerCall {
    pub tool: String,
    pub args: serde_json::Value,
    pub target_app: Option<String>,
    pub target_is_secure_field: bool,
    /// Other apps the call reaches, judged with `target_app`: the owner of the topmost window
    /// under each point of `click`, `scroll` and `drag` (a background window). `None` is an
    /// owner the helper could not tell (fails closed).
    pub touched_apps: Vec<Option<String>>,
    /// The point or element is in the menu bar (the Apple menu, app menus, status items):
    /// see [`in_menu_bar`].
    pub in_menu_bar: bool,
}

/// AX roles of the menu bar and of the menus it opens.
pub const MENU_ROLES: [&str; 4] = ["AXMenuBar", "AXMenuBarItem", "AXMenu", "AXMenuItem"];

/// Tools a menu-bar point or element always cards outside Full access: a menu bar item acts
/// on the system (the Apple menu restarts, logs out, opens System Settings), not on the app
/// judged as frontmost.
pub const MENU_BAR_TOOLS: [&str; 3] = ["click", "drag", "ax_press"];

/// True when the helper put a point of the call in the menu bar (`menuBar`: owner Window
/// Server, or a menu bar, status item or open menu window layer), or the element has a menu
/// role.
pub fn in_menu_bar(menu_bar: Option<bool>, element_role: Option<&str>) -> bool {
    menu_bar == Some(true) || element_role.is_some_and(|r| MENU_ROLES.contains(&r))
}

/// Longest `key` sequence the daemon passes to the helper (steps separated by spaces).
pub const MAX_KEY_STEPS: usize = 8;

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ComputerState {
    pub stopped: bool,
    pub screen_locked: bool,
    pub user_active: bool,
    pub session_grants: HashSet<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Decision {
    Execute,
    AskCard,
    Refuse(RefuseReason),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RefuseReason {
    Stopped,
    ScreenLocked,
    UserTookControl,
    LimitReached(String),
    /// A Fondation secret file (token files, vault deliveries): no mode may read or write it.
    /// Native engine only (`engine_native::native_policy`).
    ProtectedPath,
    /// A `key` step that logs out, locks, restarts or shuts down the Mac: refused in every mode.
    SessionKey,
    /// A screenshot shortcut: the capture lands outside the daemon, never-capture apps
    /// included. Refused outside Full access.
    CaptureKey,
}

/// Extensions that make `app_open` of a file always need a card (compared case-insensitively).
const SCRIPT_EXTENSIONS: [&str; 19] = [
    "command",
    "tool",
    "sh",
    "zsh",
    "bash",
    "py",
    "rb",
    "pl",
    "js",
    "scpt",
    "applescript",
    "workflow",
    "terminal",
    "pkg",
    "mpkg",
    "mobileconfig",
    "jar",
    "fileloc",
    "webloc",
];

/// Bundle extensions (directories on disk) whose `app_open` runs code: always carded.
const BUNDLE_EXTENSIONS: [&str; 10] = [
    "app",
    "scptd",
    "prefPane",
    "action",
    "osax",
    "mdimporter",
    "qlgenerator",
    "kext",
    "plugin",
    "bundle",
];

/// Actions still allowed on a secure text field under the normal rules.
const SECURE_FIELD_SAFE_ACTIONS: [&str; 2] = ["click", "scroll"];

/// Everything that is not a known read is an action: an unknown tool fails closed.
pub fn is_action(tool: &str) -> bool {
    !READ_TOOLS.contains(&tool)
}

/// Computer tools that do not use the screen lease. `app_list` reads the running apps and their
/// window list from NSWorkspace and the window server: no pixels, no accessibility tree, no
/// input. It cannot disturb the bot driving the screen nor be disturbed by it, and a waiting bot
/// can still see what is open.
pub const SCREEN_FREE_TOOLS: [&str; 1] = ["app_list"];

/// True for a computer tool that needs the screen lease (one bot at a time drives the screen):
/// every action, `screenshot` and `ax_tree`.
pub fn needs_screen(tool: &str) -> bool {
    !SCREEN_FREE_TOOLS.contains(&tool)
}

/// Mode the policy applies to a turn. A turn on a webhook entry runs in Supervised mode at
/// most: text from an outside request never gets an action without a card.
pub fn effective_mode(mode: BotMode, origin: InboxOrigin) -> BotMode {
    match origin {
        InboxOrigin::Local => mode,
        InboxOrigin::Webhook => BotMode::Supervised,
    }
}

/// Key of an "allow for the session" grant. `app_open` carries its target:
/// `"app_open|bundle:<id>"`, `"app_open|path:<canonical path>"`, or
/// `"app_open|bundle:<id>|path:<canonical path>"` when both are given (a path that cannot be
/// resolved is kept as given). Other tools: `"{tool}|{target_app or -}"`.
pub fn grant_key(call: &ComputerCall) -> String {
    if call.tool != "app_open" {
        return format!(
            "{}|{}",
            call.tool,
            call.target_app.as_deref().unwrap_or("-")
        );
    }
    let (Ok(bundle), Ok(path)) = (app_open_arg(call, "bundleId"), app_open_arg(call, "path"))
    else {
        return "app_open|invalid".to_string();
    };
    let mut key = String::from("app_open");
    if let Some(b) = bundle {
        key.push_str("|bundle:");
        key.push_str(b);
    }
    if let Some(p) = path {
        key.push_str("|path:");
        match std::fs::canonicalize(p) {
            Ok(real) => key.push_str(&real.to_string_lossy()),
            Err(_) => key.push_str(p),
        }
    }
    if bundle.is_none() && path.is_none() {
        key.push_str("|-");
    }
    key
}

/// Whether a session grant may ever satisfy this call. No grant applies to an action without a
/// target (`app_open` without a valid bundle or path, any other action without `target_app`),
/// nor when a key part contains the `|` separator (the key would be ambiguous).
fn grantable(call: &ComputerCall) -> bool {
    if call.tool.contains('|') {
        return false;
    }
    if call.tool == "app_open" {
        return match (app_open_arg(call, "bundleId"), app_open_arg(call, "path")) {
            (Ok(None), Ok(None)) | (Err(()), _) | (_, Err(())) => false,
            (Ok(bundle), Ok(_)) => !bundle.is_some_and(|b| b.contains('|')),
        };
    }
    // A grant names one app: a call that also touches another app's window never uses it.
    call.target_app
        .as_deref()
        .is_some_and(|app| !app.contains('|'))
        && call
            .touched_apps
            .iter()
            .all(|a| a.as_deref() == call.target_app.as_deref())
}

fn extension_in(path: &Path, list: &[&str]) -> bool {
    path.extension()
        .and_then(|e| e.to_str())
        .is_some_and(|e| list.iter().any(|s| s.eq_ignore_ascii_case(e)))
}

/// Bundle extension on something that is not a regular file (a directory, or a path that does
/// not exist yet, which fails closed).
fn is_code_bundle(path: &Path) -> bool {
    extension_in(path, &BUNDLE_EXTENSIONS) && !std::fs::metadata(path).is_ok_and(|m| m.is_file())
}

/// Script or code bundle by extension (on the path as given and on its resolved target), or a
/// regular file with any execute bit (Windows: a regular file whose extension, on the path as
/// given or on its resolved target, is in `PATHEXT`). Links are followed.
pub fn is_script_or_executable(path: &Path) -> bool {
    let by_name = |p: &Path| extension_in(p, &SCRIPT_EXTENSIONS) || is_code_bundle(p);
    if by_name(path) {
        return true;
    }
    let real = std::fs::canonicalize(path);
    if let Ok(real) = &real
        && by_name(real)
    {
        return true;
    }
    #[cfg(unix)]
    {
        let _ = real;
        use std::os::unix::fs::PermissionsExt;
        std::fs::metadata(path).is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
    }
    #[cfg(windows)]
    {
        let pathext = std::env::var_os("PATHEXT");
        let runs = |p: &Path| exe_by_pathext(p, pathext.as_deref());
        std::fs::metadata(path).is_ok_and(|m| m.is_file())
            && (runs(path) || real.as_deref().is_ok_and(runs))
    }
}

/// `PATHEXT` used when the variable is missing or empty (the Windows default's first entries).
#[cfg(windows)]
const DEFAULT_PATHEXT: &str = ".COM;.EXE;.BAT;.CMD";

/// Whether `path`'s extension is one of `pathext` (`.EXE;.CMD;...`, case-insensitive), or of
/// [`DEFAULT_PATHEXT`] when it is `None` or empty.
#[cfg(windows)]
fn exe_by_pathext(path: &Path, pathext: Option<&std::ffi::OsStr>) -> bool {
    let list = pathext
        .and_then(|v| v.to_str())
        .filter(|v| !v.trim().is_empty())
        .unwrap_or(DEFAULT_PATHEXT);
    let Some(ext) = path.extension().and_then(|e| e.to_str()) else {
        return false;
    };
    list.split(';')
        .map(|e| e.trim().trim_start_matches('.'))
        .any(|e| !e.is_empty() && e.eq_ignore_ascii_case(ext))
}

/// True when `path`, links resolved, lies inside one of `folders` (links resolved too).
/// A relative path, a relative folder, or one that cannot be resolved never matches.
pub fn path_within(path: &Path, folders: &[String]) -> bool {
    if !path.is_absolute() {
        return false;
    }
    let Ok(real) = std::fs::canonicalize(path) else {
        return false;
    };
    folders
        .iter()
        .map(Path::new)
        .filter(|f| f.is_absolute())
        .filter_map(|f| std::fs::canonicalize(f).ok())
        .any(|folder| real.starts_with(folder))
}

/// `app_open` target argument: `Ok(None)` when absent or null, `Err(())` when present but
/// not a string (malformed targets fail closed).
fn app_open_arg<'a>(call: &'a ComputerCall, key: &str) -> Result<Option<&'a str>, ()> {
    match call.args.get(key) {
        None | Some(serde_json::Value::Null) => Ok(None),
        Some(v) => v.as_str().map(Some).ok_or(()),
    }
}

/// Any action on a secure field except `click` and `scroll` (unknown actions included).
fn is_secure_input(call: &ComputerCall) -> bool {
    call.target_is_secure_field && !SECURE_FIELD_SAFE_ACTIONS.contains(&call.tool.as_str())
}

/// An action other than `app_open` with no target app, or reaching a window whose owner is
/// unknown: nothing to judge it by.
fn is_untargeted(call: &ComputerCall) -> bool {
    (call.tool != "app_open" && call.target_app.is_none())
        || call.touched_apps.iter().any(Option::is_none)
}

/// Every app the call is judged by: its target app and the apps it touches.
fn judged_apps(call: &ComputerCall) -> impl Iterator<Item = &str> {
    call.target_app
        .as_deref()
        .into_iter()
        .chain(call.touched_apps.iter().filter_map(|a| a.as_deref()))
}

/// Action in System Settings, Keychain Access or Fondation itself (SPEC 4.1 "toujours"),
/// including a click on one of their windows behind the frontmost app.
fn in_always_card_app(call: &ComputerCall) -> bool {
    judged_apps(call).any(|app| ALWAYS_CARD_APPS.contains(&app))
}

/// `click`, `drag` or `ax_press` in the menu bar.
fn reaches_menu_bar(call: &ComputerCall) -> bool {
    call.in_menu_bar && MENU_BAR_TOOLS.contains(&call.tool.as_str())
}

/// Steps of a `key` sequence, as the helper splits them (`cmd+a delete` is two steps).
pub fn key_steps(keys: &str) -> Vec<&str> {
    keys.split_whitespace().collect()
}

/// One `key` step parsed like the helper's `KeyCombo.parse`: modifiers (case ignored, the
/// helper's aliases) and the key name. `None` for an unknown modifier or an empty key.
struct KeyStep {
    cmd: bool,
    ctrl: bool,
    opt: bool,
    shift: bool,
    globe: bool,
    key: String,
}

impl KeyStep {
    fn parse(step: &str) -> Option<Self> {
        let text = step.trim().to_lowercase();
        let parts: Vec<&str> = text.split('+').collect();
        let (key, modifiers) = parts.split_last()?;
        if key.is_empty() {
            return None;
        }
        let mut s = Self {
            cmd: false,
            ctrl: false,
            opt: false,
            shift: false,
            globe: false,
            key: (*key).to_string(),
        };
        for m in modifiers {
            match *m {
                "cmd" | "command" => s.cmd = true,
                "ctrl" | "control" => s.ctrl = true,
                "opt" | "option" | "alt" => s.opt = true,
                "shift" => s.shift = true,
                "fn" => s.globe = true,
                _ => return None,
            }
        }
        Some(s)
    }

    /// One printable character, which the helper types through the keyboard layout.
    fn is_character(&self) -> bool {
        let mut chars = self.key.chars();
        matches!((chars.next(), chars.next()), (Some(c), None) if !c.is_control())
    }
}

/// Named keys that run without a card on their own: typing, moving and leaving a field.
const FREE_NAMED_KEYS: [&str; 17] = [
    "return",
    "enter",
    "tab",
    "escape",
    "esc",
    "delete",
    "backspace",
    "forwarddelete",
    "left",
    "right",
    "up",
    "down",
    "home",
    "end",
    "pageup",
    "pagedown",
    "space",
];

/// `cmd+` editing shortcuts that act inside the frontmost app: select all, copy, paste, cut,
/// undo, find, save (and `cmd+shift+z`, redo).
const FREE_CMD_KEYS: [&str; 7] = ["a", "c", "v", "x", "z", "f", "s"];

/// The `key` allowlist outside Full access: a printable character (with or without `shift`),
/// a free named key alone, or an in-app editing shortcut. Anything else (another app's or the
/// system's global shortcut, app switching, a step that does not parse) needs a card.
fn is_free_key_step(step: &str) -> bool {
    let Some(k) = KeyStep::parse(step) else {
        return false;
    };
    if k.ctrl || k.opt || k.globe {
        return false;
    }
    match (k.cmd, k.shift) {
        (false, _) if k.is_character() => true,
        (false, false) => FREE_NAMED_KEYS.contains(&k.key.as_str()),
        (true, false) => FREE_CMD_KEYS.contains(&k.key.as_str()),
        (true, true) => k.key == "z",
        (false, true) => false,
    }
}

/// Logs out (`cmd+shift+q`, `cmd+opt+shift+q`), locks (`ctrl+cmd+q`), restarts or shuts down
/// (`ctrl+cmd+power`, `ctrl+opt+cmd+eject`): extra modifiers count too.
fn ends_session(step: &str) -> bool {
    KeyStep::parse(step).is_some_and(|k| match k.key.as_str() {
        "q" => k.cmd && (k.shift || k.ctrl),
        "power" | "eject" => k.cmd && k.ctrl,
        _ => false,
    })
}

/// Screenshot shortcuts: `cmd+shift+3/4/5/6` (with `ctrl` too), and the characters the helper
/// types with `shift` on a US layout (`cmd+#`). On other layouts, other spellings get a card.
fn writes_capture(step: &str) -> bool {
    KeyStep::parse(step).is_some_and(|k| {
        k.cmd
            && match k.key.as_str() {
                "3" | "4" | "5" | "6" => k.shift,
                "#" | "$" | "%" | "^" => true,
                _ => false,
            }
    })
}

/// The `keys` argument, `None` when missing or not a string.
fn key_text(call: &ComputerCall) -> Option<&str> {
    call.args.get("keys").and_then(serde_json::Value::as_str)
}

/// A `key` call refused whatever the card would say: a step that ends the session (every
/// mode), a screenshot shortcut (outside Full access).
fn refused_key(call: &ComputerCall, full_access: bool) -> Option<RefuseReason> {
    if call.tool != "key" {
        return None;
    }
    let steps = key_steps(key_text(call)?);
    if steps.iter().any(|s| ends_session(s)) {
        return Some(RefuseReason::SessionKey);
    }
    if !full_access && steps.iter().any(|s| writes_capture(s)) {
        return Some(RefuseReason::CaptureKey);
    }
    None
}

/// `key` with more than one step, or with a step outside the allowlist: judged once on the
/// frontmost app, it could act in another one or in the system. Always carded outside Full
/// access, and a session grant never skips it. Missing or malformed `keys` fail closed.
fn is_risky_key(call: &ComputerCall) -> bool {
    if call.tool != "key" {
        return false;
    }
    let Some(keys) = key_text(call) else {
        return true;
    };
    let steps = key_steps(keys);
    steps.len() != 1 || !steps.iter().all(|s| is_free_key_step(s))
}

/// `app_open` of a script or an executable (a session grant for that exact target applies).
pub fn opens_code(call: &ComputerCall) -> bool {
    if call.tool != "app_open" {
        return false;
    }
    match app_open_arg(call, "path") {
        Ok(Some(p)) => is_script_or_executable(Path::new(p)),
        Ok(None) => false,
        Err(()) => true,
    }
}

/// Auto-mode lists. For `app_open`, every target given (bundle and path) must be allowed and
/// at least one must be given; other actions are judged by their target app.
fn in_allowed_lists(bot: &Bot, call: &ComputerCall) -> bool {
    let policy = &bot.policy;
    if call.tool == "app_open" {
        let (Ok(bundle), Ok(path)) = (app_open_arg(call, "bundleId"), app_open_arg(call, "path"))
        else {
            return false;
        };
        if bundle.is_none() && path.is_none() {
            return false;
        }
        let bundle_ok = bundle.is_none_or(|b| policy.allowed_apps.iter().any(|a| a == b));
        let path_ok = path.is_none_or(|p| path_within(Path::new(p), &policy.allowed_folders));
        return bundle_ok && path_ok;
    }
    let allowed = |app: &str| policy.allowed_apps.iter().any(|a| a == app);
    call.target_app.as_deref().is_some_and(allowed)
        && call
            .touched_apps
            .iter()
            .all(|a| a.as_deref().is_some_and(allowed))
}

/// SPEC section 4. Order matters: global protections first (stop, lock, user takeover),
/// then reads, refused keys, Full access, always-carded actions, then the mode's own rule.
pub fn decide(bot: &Bot, call: &ComputerCall, state: &ComputerState) -> Decision {
    if state.stopped {
        return Decision::Refuse(RefuseReason::Stopped);
    }
    if state.screen_locked {
        return Decision::Refuse(RefuseReason::ScreenLocked);
    }
    if state.user_active {
        return Decision::Refuse(RefuseReason::UserTookControl);
    }
    if !is_action(&call.tool) {
        return Decision::Execute;
    }
    if let Some(reason) = refused_key(call, bot.mode == BotMode::FullAccess) {
        return Decision::Refuse(reason);
    }
    if bot.mode == BotMode::FullAccess {
        return Decision::Execute;
    }
    // No session grant ever skips these cards.
    if is_secure_input(call)
        || is_untargeted(call)
        || in_always_card_app(call)
        || reaches_menu_bar(call)
        || is_risky_key(call)
    {
        return Decision::AskCard;
    }
    let granted = grantable(call) && state.session_grants.contains(&grant_key(call));
    if opens_code(call) {
        return if granted {
            Decision::Execute
        } else {
            Decision::AskCard
        };
    }
    match bot.mode {
        BotMode::Auto if in_allowed_lists(bot, call) => Decision::Execute,
        _ if granted => Decision::Execute,
        _ => Decision::AskCard,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{BotEngine, BotLimits, BotMode, BotPolicy, BotStatus, BotWorkspace};
    use serde_json::json;
    use std::fs;
    #[cfg(unix)]
    use std::os::unix::fs::{PermissionsExt, symlink};

    #[test]
    fn webhook_turns_never_run_above_supervised() {
        for mode in [BotMode::Supervised, BotMode::Auto, BotMode::FullAccess] {
            assert_eq!(effective_mode(mode, InboxOrigin::Local), mode);
            assert_eq!(
                effective_mode(mode, InboxOrigin::Webhook),
                BotMode::Supervised
            );
        }
    }

    #[test]
    fn every_tool_but_app_list_needs_the_screen() {
        assert!(!needs_screen("app_list"));
        for tool in ACTIONS.iter().chain(["screenshot", "ax_tree"].iter()) {
            assert!(needs_screen(tool), "{tool}");
        }
    }

    const ACTIONS: [&str; 9] = [
        "ax_press",
        "ax_set_value",
        "click",
        "type",
        "key",
        "scroll",
        "drag",
        "app_open",
        "window_focus",
    ];

    fn bot(mode: BotMode, apps: &[&str], folders: &[String]) -> Bot {
        Bot {
            id: "b1".into(),
            name: "Bot".into(),
            avatar: "a".into(),
            persona: String::new(),
            engine: BotEngine::Provider {
                provider_instance_id: "claude".into(),
                model: "m".into(),
            },
            mode,
            workspace: BotWorkspace::Session,
            policy: BotPolicy {
                allowed_apps: apps.iter().map(|s| s.to_string()).collect(),
                allowed_folders: folders.to_vec(),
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

    /// `key` gets one plain combination (`cmd+s`); other tools get no arguments.
    fn call(tool: &str, app: Option<&str>, secure: bool) -> ComputerCall {
        let args = if tool == "key" {
            json!({ "keys": "cmd+s" })
        } else {
            json!({})
        };
        ComputerCall {
            tool: tool.into(),
            args,
            target_app: app.map(str::to_string),
            target_is_secure_field: secure,
            ..Default::default()
        }
    }

    fn keys(k: &str, app: &str) -> ComputerCall {
        ComputerCall {
            args: json!({ "keys": k }),
            ..call("key", Some(app), false)
        }
    }

    fn touching(tool: &str, app: &str, touched: &[Option<&str>]) -> ComputerCall {
        ComputerCall {
            touched_apps: touched.iter().map(|a| a.map(str::to_string)).collect(),
            ..call(tool, Some(app), false)
        }
    }

    /// Single steps outside the allowlist: app switching, system and other apps' global
    /// shortcuts, app shortcuts beyond editing, modified named keys, unparseable steps.
    const CARDED_STEPS: [&str; 44] = [
        "cmd+tab",
        "CMD+Shift+Tab",
        "command+space",
        "opt+cmd+space",
        "ctrl+cmd+space",
        "opt+space",
        "cmd+`",
        "cmd+shift+~",
        "ctrl+left",
        "control+right",
        "ctrl+up",
        "ctrl+down",
        "cmd+opt+esc",
        "cmd+option+escape",
        "cmd+esc",
        "cmd+opt+d",
        "cmd+\\",
        "cmd+q",
        "cmd+w",
        "cmd+h",
        "cmd+m",
        "cmd+g",
        "cmd+n",
        "cmd+shift+a",
        "cmd+shift+s",
        "cmd+opt+z",
        "cmd+left",
        "ctrl+a",
        "opt+a",
        "fn+c",
        "fn+f",
        "shift+tab",
        "shift+left",
        "help",
        "f3",
        "f4",
        "f5",
        "f11",
        "ctrl+f2",
        "hyper+a",
        "cmd+",
        "+",
        "ab",
        "",
    ];

    /// Single steps that run without a card outside Full access (given the app is allowed).
    const FREE_STEPS: [&str; 36] = [
        "a",
        "A",
        "shift+a",
        "7",
        ";",
        "shift+/",
        "\u{e9}",
        "return",
        "enter",
        "tab",
        "escape",
        "esc",
        "delete",
        "backspace",
        "forwarddelete",
        "left",
        "right",
        "up",
        "down",
        "home",
        "end",
        "pageup",
        "pagedown",
        "space",
        "cmd+a",
        "cmd+c",
        "cmd+v",
        "cmd+x",
        "cmd+z",
        "cmd+f",
        "cmd+s",
        "cmd+shift+z",
        "shift+cmd+z",
        "CMD+S",
        "command+v",
        "Return",
    ];

    #[test]
    fn key_rule_is_an_allowlist_outside_full_access() {
        let safari = "com.apple.Safari";
        let s = ComputerState::default();
        let auto = bot(BotMode::Auto, &[safari], &[]);
        let sup = bot(BotMode::Supervised, &[], &[]);
        let full = bot(BotMode::FullAccess, &[], &[]);
        for k in FREE_STEPS {
            let c = keys(k, safari);
            assert_eq!(decide(&auto, &c, &s), Decision::Execute, "{k:?}");
            assert_eq!(decide(&sup, &c, &s), Decision::AskCard, "{k:?}");
            assert_eq!(decide(&sup, &c, &granted(&c)), Decision::Execute, "{k:?}");
            // An app outside the list still gets its card.
            let other = keys(k, "com.apple.Terminal");
            assert_eq!(decide(&auto, &other, &s), Decision::AskCard, "{k:?}");
        }
        for k in CARDED_STEPS {
            let c = keys(k, safari);
            // A card in Auto, and in Supervised even with a session grant for the app.
            assert_eq!(decide(&auto, &c, &granted(&c)), Decision::AskCard, "{k:?}");
            assert_eq!(decide(&sup, &c, &granted(&c)), Decision::AskCard, "{k:?}");
            assert_eq!(decide(&full, &c, &s), Decision::Execute, "{k:?}");
        }
        assert_eq!(
            key_steps(" cmd+a  delete\treturn "),
            ["cmd+a", "delete", "return"]
        );
    }

    #[test]
    fn keys_that_end_the_session_are_refused_in_every_mode() {
        let safari = "com.apple.Safari";
        for mode in [BotMode::Supervised, BotMode::Auto, BotMode::FullAccess] {
            let b = bot(mode, &[safari], &[]);
            for k in [
                "cmd+opt+shift+q",
                "shift+option+command+Q",
                "cmd+shift+q",
                "ctrl+cmd+q",
                "control+command+q",
                "ctrl+opt+cmd+eject",
                "ctrl+opt+cmd+power",
                "ctrl+cmd+power",
                "ctrl+cmd+eject",
                "cmd+a cmd+shift+q",
            ] {
                let c = keys(k, safari);
                assert_eq!(
                    decide(&b, &c, &granted(&c)),
                    Decision::Refuse(RefuseReason::SessionKey),
                    "{mode:?} {k:?}"
                );
            }
        }
    }

    #[test]
    fn screenshot_keys_are_refused_outside_full_access() {
        let safari = "com.apple.Safari";
        let full = bot(BotMode::FullAccess, &[], &[]);
        for k in [
            "cmd+shift+3",
            "cmd+shift+4",
            "cmd+shift+5",
            "cmd+shift+6",
            "shift+cmd+4",
            "cmd+ctrl+shift+3",
            "ctrl+shift+cmd+4",
            "cmd+#",
            "cmd+$",
            "cmd+%",
            "cmd+^",
            "return cmd+shift+4",
        ] {
            let c = keys(k, safari);
            for mode in [BotMode::Supervised, BotMode::Auto] {
                let b = bot(mode, &[safari], &[]);
                assert_eq!(
                    decide(&b, &c, &granted(&c)),
                    Decision::Refuse(RefuseReason::CaptureKey),
                    "{mode:?} {k:?}"
                );
            }
            assert_eq!(
                decide(&full, &c, &ComputerState::default()),
                Decision::Execute
            );
        }
        // Digits without cmd+shift only type.
        let auto = bot(BotMode::Auto, &[safari], &[]);
        for k in ["3", "shift+4"] {
            let c = keys(k, safari);
            assert_eq!(
                decide(&auto, &c, &ComputerState::default()),
                Decision::Execute
            );
        }
    }

    #[test]
    fn key_sequences_and_app_switches_always_card() {
        let safari = "com.apple.Safari";
        for mode in [BotMode::Supervised, BotMode::Auto] {
            let b = bot(mode, &[safari], &[]);
            for k in [
                "cmd+space t e r m i n a l return",
                "cmd+a delete",
                "cmd+tab",
                "cmd+space",
                "ctrl+right",
                "cmd+opt+esc",
                "f3",
                "",
            ] {
                let c = keys(k, safari);
                // No session grant skips it, even for the same app.
                assert_eq!(decide(&b, &c, &granted(&c)), Decision::AskCard, "{k:?}");
            }
            // Missing or malformed keys fail closed.
            for args in [json!({}), json!({ "keys": 1 })] {
                let c = ComputerCall {
                    args,
                    ..call("key", Some(safari), false)
                };
                assert_eq!(decide(&b, &c, &granted(&c)), Decision::AskCard);
            }
        }
        // A single plain combination keeps the normal rules.
        let auto = bot(BotMode::Auto, &[safari], &[]);
        assert_eq!(
            decide(&auto, &keys("cmd+s", safari), &ComputerState::default()),
            Decision::Execute
        );
        // Full access stays free.
        let full = bot(BotMode::FullAccess, &[], &[]);
        assert_eq!(
            decide(
                &full,
                &keys("cmd+space t e r m return", safari),
                &ComputerState::default()
            ),
            Decision::Execute
        );
    }

    #[test]
    fn touched_windows_join_the_judgment() {
        let safari = "com.apple.Safari";
        let xcode = "com.apple.dt.Xcode";
        let settings = "com.apple.systempreferences";
        let s = ComputerState::default();
        let auto = bot(BotMode::Auto, &[safari, settings], &[]);
        // A click on a background window of an app that is not allowed: card.
        let c = touching("click", safari, &[Some(xcode)]);
        assert_eq!(decide(&auto, &c, &s), Decision::AskCard);
        // Both allowed (the frontmost app's own window): free.
        let c = touching("click", safari, &[Some(safari)]);
        assert_eq!(decide(&auto, &c, &s), Decision::Execute);
        // An owner the helper could not tell, or an always-card app's window: card, even
        // with a grant and the app in the list.
        for touched in [vec![None], vec![Some(settings)], vec![Some(safari), None]] {
            let c = touching("drag", safari, &touched);
            assert_eq!(
                decide(&auto, &c, &granted(&c)),
                Decision::AskCard,
                "{touched:?}"
            );
        }
        // A grant for the frontmost app does not cover another app's window.
        let sup = bot(BotMode::Supervised, &[], &[]);
        let plain = call("click", Some(safari), false);
        let behind = touching("click", safari, &[Some(xcode)]);
        assert_eq!(decide(&sup, &behind, &granted(&plain)), Decision::AskCard);
        assert_eq!(decide(&sup, &behind, &granted(&behind)), Decision::AskCard);
        let own = touching("click", safari, &[Some(safari)]);
        assert_eq!(decide(&sup, &own, &granted(&plain)), Decision::Execute);
        // Full access stays free.
        let full = bot(BotMode::FullAccess, &[], &[]);
        let c = touching("click", safari, &[None, Some(settings)]);
        assert_eq!(decide(&full, &c, &s), Decision::Execute);
    }

    #[test]
    fn menu_bar_points_and_elements_always_card() {
        let textedit = "com.apple.TextEdit";
        let s = ComputerState::default();
        assert!(in_menu_bar(Some(true), None));
        assert!(!in_menu_bar(Some(false), Some("AXButton")));
        assert!(!in_menu_bar(None, None));
        for role in MENU_ROLES {
            assert!(in_menu_bar(Some(false), Some(role)), "{role}");
        }
        let menu = |tool: &str| ComputerCall {
            in_menu_bar: true,
            ..touching(tool, textedit, &[Some(textedit)])
        };
        for mode in [BotMode::Supervised, BotMode::Auto] {
            let b = bot(mode, &[textedit], &[]);
            for tool in MENU_BAR_TOOLS {
                let c = menu(tool);
                // The app is allowed and granted: still a card.
                assert_eq!(decide(&b, &c, &granted(&c)), Decision::AskCard, "{tool}");
            }
            // Scrolling over the menu bar keeps the normal rules.
            let c = menu("scroll");
            assert_eq!(decide(&b, &c, &granted(&c)), Decision::Execute);
        }
        let auto = bot(BotMode::Auto, &[textedit], &[]);
        let c = touching("click", textedit, &[Some(textedit)]);
        assert_eq!(decide(&auto, &c, &s), Decision::Execute);
        let full = bot(BotMode::FullAccess, &[], &[]);
        for tool in MENU_BAR_TOOLS {
            assert_eq!(decide(&full, &menu(tool), &s), Decision::Execute, "{tool}");
        }
    }

    fn open_path(path: &Path) -> ComputerCall {
        ComputerCall {
            tool: "app_open".into(),
            args: json!({ "path": path.to_str().unwrap() }),
            target_app: Some("com.apple.finder".into()),
            ..Default::default()
        }
    }

    fn open_bundle(bundle: &str) -> ComputerCall {
        ComputerCall {
            tool: "app_open".into(),
            args: json!({ "bundleId": bundle }),
            target_app: Some("com.apple.finder".into()),
            ..Default::default()
        }
    }

    fn granted(c: &ComputerCall) -> ComputerState {
        ComputerState {
            session_grants: [grant_key(c)].into_iter().collect(),
            ..Default::default()
        }
    }

    struct Row {
        mode: BotMode,
        tool: &'static str,
        app: &'static str,
        secure: bool,
        in_lists: bool,
        granted: bool,
        stopped: bool,
        locked: bool,
        user_active: bool,
        want: Decision,
    }

    #[allow(clippy::too_many_arguments)]
    fn row(
        mode: BotMode,
        tool: &'static str,
        app: &'static str,
        secure: bool,
        in_lists: bool,
        granted: bool,
        stopped: bool,
        locked: bool,
        user_active: bool,
        want: Decision,
    ) -> Row {
        Row {
            mode,
            tool,
            app,
            secure,
            in_lists,
            granted,
            stopped,
            locked,
            user_active,
            want,
        }
    }

    #[test]
    fn policy_matrix() {
        use BotMode::*;
        use Decision::*;
        let (f, t) = (false, true);
        let safari = "com.apple.Safari";
        let xcode = "com.apple.dt.Xcode";
        let settings = "com.apple.systempreferences";
        let rows = [
            // (mode, tool, app, secure, in_lists, granted, stopped, locked, user_active)
            row(Supervised, "ax_press", safari, f, f, f, f, f, f, AskCard),
            row(Supervised, "ax_press", safari, f, t, f, f, f, f, AskCard),
            row(Supervised, "ax_press", safari, f, f, t, f, f, f, Execute),
            row(Auto, "ax_press", safari, f, t, f, f, f, f, Execute),
            row(Auto, "click", xcode, f, f, f, f, f, f, AskCard),
            row(Auto, "click", xcode, f, f, t, f, f, f, Execute),
            row(Auto, "type", safari, t, t, f, f, f, f, AskCard),
            row(Auto, "type", safari, t, t, t, f, f, f, AskCard),
            row(Auto, "ax_set_value", safari, t, t, t, f, f, f, AskCard),
            row(Supervised, "type", safari, t, f, t, f, f, f, AskCard),
            row(Auto, "type", safari, f, t, f, f, f, f, Execute),
            row(FullAccess, "type", safari, t, f, f, f, f, f, Execute),
            row(FullAccess, "click", xcode, f, f, f, f, f, f, Execute),
            row(FullAccess, "ax_press", settings, f, f, f, f, f, f, Execute),
            row(Auto, "ax_press", settings, f, t, f, f, f, f, AskCard),
            row(Auto, "ax_press", settings, f, t, t, f, f, f, AskCard),
            row(Supervised, "ax_press", settings, f, f, t, f, f, f, AskCard),
            row(
                FullAccess,
                "click",
                xcode,
                f,
                f,
                f,
                t,
                f,
                f,
                Refuse(RefuseReason::Stopped),
            ),
            row(
                FullAccess,
                "screenshot",
                xcode,
                f,
                f,
                f,
                t,
                f,
                f,
                Refuse(RefuseReason::Stopped),
            ),
            row(
                Auto,
                "screenshot",
                safari,
                f,
                f,
                f,
                f,
                t,
                f,
                Refuse(RefuseReason::ScreenLocked),
            ),
            row(
                FullAccess,
                "click",
                safari,
                f,
                f,
                f,
                f,
                t,
                f,
                Refuse(RefuseReason::ScreenLocked),
            ),
            row(Supervised, "screenshot", safari, f, f, f, f, f, f, Execute),
            row(
                Auto,
                "click",
                safari,
                f,
                t,
                f,
                f,
                f,
                t,
                Refuse(RefuseReason::UserTookControl),
            ),
            row(
                FullAccess,
                "ax_tree",
                safari,
                f,
                f,
                f,
                f,
                f,
                t,
                Refuse(RefuseReason::UserTookControl),
            ),
            // Order: stopped wins over locked, locked over user_active.
            row(
                Auto,
                "click",
                safari,
                f,
                t,
                f,
                t,
                t,
                t,
                Refuse(RefuseReason::Stopped),
            ),
            row(
                Auto,
                "click",
                safari,
                f,
                t,
                f,
                f,
                t,
                t,
                Refuse(RefuseReason::ScreenLocked),
            ),
            // Unknown tools are treated as actions (fail closed).
            row(Supervised, "shell", safari, f, f, f, f, f, f, AskCard),
            row(Auto, "shell", xcode, f, f, f, f, f, f, AskCard),
        ];
        for (i, r) in rows.iter().enumerate() {
            let apps: Vec<&str> = if r.in_lists { vec![r.app] } else { vec![] };
            let b = bot(r.mode, &apps, &[]);
            let c = call(r.tool, Some(r.app), r.secure);
            let mut s = if r.granted {
                granted(&c)
            } else {
                ComputerState::default()
            };
            s.stopped = r.stopped;
            s.screen_locked = r.locked;
            s.user_active = r.user_active;
            assert_eq!(decide(&b, &c, &s), r.want, "row {i}: {} {}", r.tool, r.app);
        }
    }

    #[test]
    fn reads_are_free_in_every_mode() {
        for mode in [BotMode::Supervised, BotMode::Auto, BotMode::FullAccess] {
            let b = bot(mode, &[], &[]);
            for tool in READ_TOOLS {
                for app in [None, Some("com.apple.systempreferences")] {
                    for secure in [false, true] {
                        let c = call(tool, app, secure);
                        assert_eq!(
                            decide(&b, &c, &ComputerState::default()),
                            Decision::Execute,
                            "{mode:?} {tool}"
                        );
                    }
                }
            }
        }
        for tool in READ_TOOLS {
            assert!(!is_action(tool));
        }
        for tool in ACTIONS {
            assert!(is_action(tool), "{tool}");
        }
        assert!(is_action("something_new"));
    }

    #[test]
    fn session_grant_skips_card_except_secure_field() {
        for mode in [BotMode::Supervised, BotMode::Auto] {
            let b = bot(mode, &[], &[]);
            // `app_open` grants are keyed by target (see app_open_grant_covers_only_its_target).
            for tool in ACTIONS.into_iter().filter(|t| *t != "app_open") {
                let c = call(tool, Some("com.apple.dt.Xcode"), false);
                assert_eq!(decide(&b, &c, &ComputerState::default()), Decision::AskCard);
                assert_eq!(decide(&b, &c, &granted(&c)), Decision::Execute, "{tool}");
                // A grant for another app or another tool does not apply.
                let other_app = call(tool, Some("com.apple.Safari"), false);
                assert_eq!(decide(&b, &other_app, &granted(&c)), Decision::AskCard);
                let other_tool = call("drag_other", Some("com.apple.dt.Xcode"), false);
                assert_eq!(decide(&b, &other_tool, &granted(&c)), Decision::AskCard);
            }
            for tool in ["type", "key", "ax_set_value", "ax_press", "drag", "shell"] {
                let c = call(tool, Some("com.apple.dt.Xcode"), true);
                assert_eq!(decide(&b, &c, &granted(&c)), Decision::AskCard, "{tool}");
            }
            // Always-card apps never accept a session grant (SPEC 4.1 "toujours").
            for app in ALWAYS_CARD_APPS {
                let c = call("ax_press", Some(app), false);
                assert_eq!(decide(&b, &c, &ComputerState::default()), Decision::AskCard);
                assert_eq!(decide(&b, &c, &granted(&c)), Decision::AskCard, "{app}");
            }
        }
    }

    #[test]
    fn session_grant_never_skips_always_card_apps() {
        let settings = "com.apple.systempreferences";
        for mode in [BotMode::Supervised, BotMode::Auto] {
            let b = bot(mode, &[settings], &[]);
            let click = call("click", Some(settings), false);
            assert_eq!(decide(&b, &click, &granted(&click)), Decision::AskCard);
            let open = open_bundle(settings);
            let open = ComputerCall {
                target_app: Some(settings.into()),
                ..open
            };
            assert_eq!(decide(&b, &open, &granted(&open)), Decision::AskCard);
        }
        // Full access stays free.
        let full = bot(BotMode::FullAccess, &[], &[]);
        let click = call("click", Some(settings), false);
        assert_eq!(decide(&full, &click, &granted(&click)), Decision::Execute);
    }

    #[cfg(unix)]
    #[test]
    fn grant_key_format() {
        assert_eq!(
            grant_key(&call("click", Some("com.apple.Safari"), false)),
            "click|com.apple.Safari"
        );
        assert_eq!(grant_key(&call("key", None, false)), "key|-");
        assert_eq!(
            grant_key(&open_bundle("com.apple.Safari")),
            "app_open|bundle:com.apple.Safari"
        );
        assert_eq!(
            grant_key(&open_path(Path::new("/nope/run.sh"))),
            "app_open|path:/nope/run.sh"
        );
        let both = ComputerCall {
            args: json!({ "bundleId": "com.apple.TextEdit", "path": "/nope/a.txt" }),
            ..open_bundle("x")
        };
        assert_eq!(
            grant_key(&both),
            "app_open|bundle:com.apple.TextEdit|path:/nope/a.txt"
        );
        // The path part is canonical: a link and its target share one key.
        let tmp = tempfile::tempdir().unwrap();
        let real = tmp.path().join("run.sh");
        fs::write(&real, "x").unwrap();
        let link = tmp.path().join("alias.sh");
        symlink(&real, &link).unwrap();
        let canon = fs::canonicalize(&real).unwrap();
        assert_eq!(
            grant_key(&open_path(&link)),
            format!("app_open|path:{}", canon.display())
        );
    }

    #[test]
    fn app_open_grant_covers_only_its_target() {
        let tmp = tempfile::tempdir().unwrap();
        let doc = tmp.path().join("doc.txt");
        let script = tmp.path().join("run.sh");
        let other = tmp.path().join("other.sh");
        for f in [&doc, &script, &other] {
            fs::write(f, "x").unwrap();
        }
        for mode in [BotMode::Supervised, BotMode::Auto] {
            let b = bot(mode, &[], &[]);
            // A grant for doc.txt does not cover run.sh, though the frontmost app is the same.
            let grant_doc = granted(&open_path(&doc));
            assert_eq!(decide(&b, &open_path(&doc), &grant_doc), Decision::Execute);
            assert_eq!(
                decide(&b, &open_path(&script), &grant_doc),
                Decision::AskCard
            );
            // A grant for run.sh covers run.sh only.
            let grant_script = granted(&open_path(&script));
            assert_eq!(
                decide(&b, &open_path(&script), &grant_script),
                Decision::Execute
            );
            assert_eq!(
                decide(&b, &open_path(&other), &grant_script),
                Decision::AskCard
            );
            // Bundles: one grant per bundle; a bundle grant does not cover bundle + path.
            let grant_safari = granted(&open_bundle("com.apple.Safari"));
            assert_eq!(
                decide(&b, &open_bundle("com.apple.Safari"), &grant_safari),
                Decision::Execute
            );
            assert_eq!(
                decide(&b, &open_bundle("com.apple.Terminal"), &grant_safari),
                Decision::AskCard
            );
            let with_path = ComputerCall {
                args: json!({ "bundleId": "com.apple.Safari", "path": script.to_str().unwrap() }),
                ..open_bundle("com.apple.Safari")
            };
            assert_eq!(decide(&b, &with_path, &grant_safari), Decision::AskCard);
            // No target, a malformed target or a `|` in the bundle: no grant ever applies.
            for args in [
                json!({}),
                json!({ "path": 1 }),
                json!({ "bundleId": "x|path:/a" }),
            ] {
                let c = ComputerCall {
                    args,
                    ..open_bundle("x")
                };
                assert_eq!(
                    decide(&b, &c, &granted(&c)),
                    Decision::AskCard,
                    "{:?}",
                    c.args
                );
            }
        }
    }

    #[test]
    fn secure_field_cards_every_action_but_click_and_scroll() {
        let safari = "com.apple.Safari";
        let b = bot(BotMode::Auto, &[safari], &[]);
        let s = ComputerState::default();
        for tool in ["type", "key", "ax_set_value", "ax_press", "drag", "shell"] {
            assert_eq!(
                decide(&b, &call(tool, Some(safari), true), &s),
                Decision::AskCard,
                "{tool}"
            );
        }
        // Click and scroll follow the normal rules: free in an allowed app, card elsewhere.
        for tool in ["click", "scroll"] {
            assert_eq!(
                decide(&b, &call(tool, Some(safari), true), &s),
                Decision::Execute
            );
            let c = call(tool, Some("com.apple.dt.Xcode"), true);
            assert_eq!(decide(&b, &c, &s), Decision::AskCard);
            assert_eq!(decide(&b, &c, &granted(&c)), Decision::Execute);
        }
        // Reads stay free, Full access stays free.
        assert_eq!(
            decide(&b, &call("screenshot", Some(safari), true), &s),
            Decision::Execute
        );
        let full = bot(BotMode::FullAccess, &[], &[]);
        assert_eq!(
            decide(&full, &call("key", Some(safari), true), &s),
            Decision::Execute
        );
    }

    #[test]
    fn action_without_target_app_always_cards() {
        for mode in [BotMode::Supervised, BotMode::Auto] {
            let b = bot(mode, &["-"], &[]);
            for tool in ACTIONS.into_iter().filter(|t| *t != "app_open") {
                let c = call(tool, None, false);
                assert_eq!(decide(&b, &c, &granted(&c)), Decision::AskCard, "{tool}");
            }
        }
        let full = bot(BotMode::FullAccess, &[], &[]);
        assert_eq!(
            decide(
                &full,
                &call("click", None, false),
                &ComputerState::default()
            ),
            Decision::Execute
        );
    }

    #[test]
    fn app_open_by_bundle_follows_allowed_apps() {
        let b = bot(BotMode::Auto, &["com.apple.Safari"], &[]);
        let s = ComputerState::default();
        assert_eq!(
            decide(&b, &open_bundle("com.apple.Safari"), &s),
            Decision::Execute
        );
        assert_eq!(
            decide(&b, &open_bundle("com.apple.Terminal"), &s),
            Decision::AskCard
        );
        // The frontmost app being allowed does not allow opening another app.
        let mut c = open_bundle("com.apple.Terminal");
        c.target_app = Some("com.apple.Safari".into());
        assert_eq!(decide(&b, &c, &s), Decision::AskCard);
        let sup = bot(BotMode::Supervised, &["com.apple.Safari"], &[]);
        assert_eq!(
            decide(&sup, &open_bundle("com.apple.Safari"), &s),
            Decision::AskCard
        );
        // Neither a bundle nor a path: not in the lists.
        let empty = ComputerCall {
            tool: "app_open".into(),
            args: json!({}),
            target_app: Some("com.apple.Safari".into()),
            ..Default::default()
        };
        assert_eq!(decide(&b, &empty, &s), Decision::AskCard);
        // Malformed targets fail closed, even with a session grant.
        for args in [
            json!({ "bundleId": "com.apple.Safari", "path": 1 }),
            json!({ "bundleId": ["com.apple.Safari"] }),
        ] {
            let c = ComputerCall {
                args,
                ..open_bundle("com.apple.Safari")
            };
            assert_eq!(decide(&b, &c, &s), Decision::AskCard);
        }
        let bad_path = ComputerCall {
            args: json!({ "path": { "x": 1 } }),
            ..open_bundle("com.apple.Safari")
        };
        assert!(opens_code(&bad_path));
    }

    #[cfg(windows)]
    #[test]
    fn policy_exe_detected_by_pathext() {
        let tmp = tempfile::tempdir().unwrap();
        for name in ["tool.exe", "Run.CMD", "old.bat", "setup.com"] {
            let f = tmp.path().join(name);
            fs::write(&f, "x").unwrap();
            assert!(is_script_or_executable(&f), "{name}");
        }
        let doc = tmp.path().join("notes.txt");
        fs::write(&doc, "x").unwrap();
        assert!(!is_script_or_executable(&doc));
        // Only a regular file runs: a folder named like a program does not.
        let dir = tmp.path().join("folder.exe");
        fs::create_dir(&dir).unwrap();
        assert!(!is_script_or_executable(&dir));
        // The match follows PATHEXT, not a fixed list.
        let custom = tmp.path().join("x.zzq");
        fs::write(&custom, "x").unwrap();
        assert!(!exe_by_pathext(&custom, None));
        assert!(exe_by_pathext(
            &custom,
            Some(std::ffi::OsStr::new(".EXE;.ZZQ"))
        ));
        assert!(exe_by_pathext(
            &tmp.path().join("tool.exe"),
            Some(std::ffi::OsStr::new(""))
        ));
    }

    #[cfg(unix)]
    #[test]
    fn app_open_script_always_cards() {
        let tmp = tempfile::tempdir().unwrap();
        let ok = tmp.path().join("ok");
        fs::create_dir(&ok).unwrap();
        let folders = vec![ok.to_str().unwrap().to_string()];
        let auto = bot(BotMode::Auto, &[], &folders);
        let full = bot(BotMode::FullAccess, &[], &folders);
        let s = ComputerState::default();

        let script = ok.join("run.sh");
        fs::write(&script, "echo hi").unwrap();
        assert!(is_script_or_executable(&script));
        assert_eq!(decide(&auto, &open_path(&script), &s), Decision::AskCard);
        assert_eq!(decide(&full, &open_path(&script), &s), Decision::Execute);
        let c = open_path(&script);
        assert_eq!(decide(&auto, &c, &granted(&c)), Decision::Execute);

        let upper = ok.join("Install.COMMAND");
        fs::write(&upper, "x").unwrap();
        assert_eq!(decide(&auto, &open_path(&upper), &s), Decision::AskCard);

        let bin = ok.join("tool");
        fs::write(&bin, "x").unwrap();
        fs::set_permissions(&bin, fs::Permissions::from_mode(0o744)).unwrap();
        assert!(is_script_or_executable(&bin));
        assert_eq!(decide(&auto, &open_path(&bin), &s), Decision::AskCard);

        // A link with a harmless name that points to a script still cards.
        let disguised = ok.join("notes.txt");
        symlink(&script, &disguised).unwrap();
        assert!(is_script_or_executable(&disguised));
        assert_eq!(decide(&auto, &open_path(&disguised), &s), Decision::AskCard);

        let doc = ok.join("doc.txt");
        fs::write(&doc, "x").unwrap();
        assert!(!is_script_or_executable(&doc));
        assert_eq!(decide(&auto, &open_path(&doc), &s), Decision::Execute);

        // Every extension of the list, existing or not.
        for ext in [
            "command",
            "tool",
            "sh",
            "zsh",
            "bash",
            "py",
            "rb",
            "pl",
            "js",
            "scpt",
            "applescript",
            "workflow",
            "terminal",
            "pkg",
            "mpkg",
        ] {
            assert!(
                is_script_or_executable(Path::new(&format!("/nope/x.{ext}"))),
                "{ext}"
            );
        }
        assert!(!is_script_or_executable(Path::new("/nope/x.txt")));
        for ext in [
            "mobileconfig",
            "jar",
            "fileloc",
            "webloc",
            "terminal",
            "JAR",
        ] {
            let f = ok.join(format!("f.{ext}"));
            fs::write(&f, "x").unwrap();
            assert!(is_script_or_executable(&f), "{ext}");
        }
        // A plain directory (exec bits set) is not executable; a code bundle directory is.
        assert!(!is_script_or_executable(&ok));
        for name in [
            "Foo.app",
            "Bar.APP",
            "a.scptd",
            "b.prefpane",
            "a.prefPane",
            "a.action",
            "a.osax",
            "a.mdimporter",
            "a.qlgenerator",
            "a.kext",
            "a.plugin",
            "a.bundle",
        ] {
            let d = ok.join(name);
            fs::create_dir(&d).unwrap();
            assert!(is_script_or_executable(&d), "{name}");
        }
        let app = ok.join("Foo.app");
        assert_eq!(decide(&auto, &open_path(&app), &s), Decision::AskCard);
        // A link with a harmless name to an app bundle cards too.
        let app_link = ok.join("readme.txt");
        symlink(&app, &app_link).unwrap();
        assert!(is_script_or_executable(&app_link));
        assert_eq!(decide(&auto, &open_path(&app_link), &s), Decision::AskCard);
    }

    #[cfg(unix)]
    #[test]
    fn app_open_file_escaping_allowed_folder_cards() {
        let tmp = tempfile::tempdir().unwrap();
        let ok = tmp.path().join("ok");
        let out = tmp.path().join("out");
        fs::create_dir(&ok).unwrap();
        fs::create_dir(&out).unwrap();
        fs::write(tmp.path().join("secret.txt"), "s").unwrap();
        fs::write(out.join("f.txt"), "f").unwrap();
        fs::write(ok.join("doc.txt"), "d").unwrap();
        symlink(out.join("f.txt"), ok.join("link")).unwrap();
        let folders = vec![ok.to_str().unwrap().to_string()];
        let b = bot(BotMode::Auto, &[], &folders);
        let s = ComputerState::default();

        let escape = ok.join("..").join("secret.txt");
        assert!(!path_within(&escape, &folders));
        assert_eq!(decide(&b, &open_path(&escape), &s), Decision::AskCard);

        let link = ok.join("link");
        assert!(!path_within(&link, &folders));
        assert_eq!(decide(&b, &open_path(&link), &s), Decision::AskCard);

        let doc = ok.join("doc.txt");
        assert!(path_within(&doc, &folders));
        assert_eq!(decide(&b, &open_path(&doc), &s), Decision::Execute);

        // Missing file, sibling with a shared prefix, unusable folder entries.
        assert!(!path_within(&ok.join("missing.txt"), &folders));
        let okay = tmp.path().join("okay");
        fs::create_dir(&okay).unwrap();
        fs::write(okay.join("x.txt"), "x").unwrap();
        assert!(!path_within(&okay.join("x.txt"), &folders));
        assert!(!path_within(&doc, &[]));
        assert!(!path_within(&doc, &["/does/not/exist".to_string()]));
        // Relative paths and relative folders never match.
        let cwd = std::env::current_dir().unwrap();
        let rel = doc.strip_prefix("/").unwrap();
        assert!(!path_within(rel, &["/".to_string()]));
        assert!(!path_within(Path::new("doc.txt"), &folders));
        assert!(!path_within(&cwd.join("Cargo.toml"), &[".".to_string()]));
        let c = ComputerCall {
            args: json!({ "path": "doc.txt" }),
            ..open_path(&doc)
        };
        assert_eq!(decide(&b, &c, &s), Decision::AskCard);
        // A folder given through a link is resolved too.
        let ok_link = tmp.path().join("ok_link");
        symlink(&ok, &ok_link).unwrap();
        assert!(path_within(&doc, &[ok_link.to_str().unwrap().to_string()]));

        // A path and a bundle together need both to be allowed.
        let both = ComputerCall {
            args: json!({ "path": doc.to_str().unwrap(), "bundleId": "com.apple.Terminal" }),
            ..open_path(&doc)
        };
        assert_eq!(decide(&b, &both, &s), Decision::AskCard);
        let b2 = bot(BotMode::Auto, &["com.apple.TextEdit"], &folders);
        let both_ok = ComputerCall {
            args: json!({ "path": doc.to_str().unwrap(), "bundleId": "com.apple.TextEdit" }),
            ..open_path(&doc)
        };
        assert_eq!(decide(&b2, &both_ok, &s), Decision::Execute);
    }
}
