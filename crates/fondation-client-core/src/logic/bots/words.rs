//! The words of the bot screens: status, name of an app, what is wrong, the screen, the face.

use super::model::{Bot, BotStatus};
use super::today::BotTodayFeed;
use super::wire::{capitalized, wire_label};
use crate::logic::clock::LocalClock;
use crate::logic::machine_words::words;
use crate::logic::swift::{self, is_letter, is_number};
use crate::logic::swift_text::prefix;

/// The four words of a bot, the same on every screen. Only "Needs you" is drawn in amber.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum BotStatusWord {
    NeedsYou,
    Working,
    Sleeping,
    Paused,
}

impl BotStatusWord {
    pub(super) fn of(status: &BotStatus, waiting: bool, all_stopped: bool) -> Self {
        match status {
            BotStatus::WaitingApproval | BotStatus::Blocked => Self::NeedsYou,
            _ if waiting => Self::NeedsYou,
            _ if all_stopped => Self::Paused,
            BotStatus::Paused | BotStatus::Stopped => Self::Paused,
            BotStatus::Working => Self::Working,
            _ => Self::Sleeping,
        }
    }

    fn label(self) -> &'static str {
        match self {
            Self::NeedsYou => "Needs you",
            Self::Working => "Working",
            Self::Sleeping => "Sleeping",
            Self::Paused => "Paused",
        }
    }
}

/// How a bot shows in a list or a header.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotStatusLook {
    pub word: BotStatusWord,
    pub label: String,
    /// SF Symbol of the Apple apps.
    pub symbol: String,
}

/// `waiting`: cards or items wait for the user. `all_stopped`: the global stop is on.
#[uniffi::export]
pub fn bot_status_look(status: BotStatus, waiting: bool, all_stopped: bool) -> BotStatusLook {
    let word = BotStatusWord::of(&status, waiting, all_stopped);
    BotStatusLook {
        word,
        label: word.label().into(),
        symbol: match word {
            BotStatusWord::NeedsYou => "hand.raised.fill",
            BotStatusWord::Working => "circle.dotted",
            BotStatusWord::Sleeping => "moon.zzz",
            BotStatusWord::Paused => "pause.circle",
        }
        .into(),
    }
}

/// The status alone in words; that of a newer machine as it is written.
#[uniffi::export]
pub fn bot_status_label(status: BotStatus) -> String {
    match status {
        BotStatus::Idle => "Sleeping".into(),
        BotStatus::Working => "Working".into(),
        BotStatus::WaitingApproval | BotStatus::Blocked => "Needs you".into(),
        BotStatus::Paused => "Paused".into(),
        BotStatus::Stopped => "Stopped".into(),
        BotStatus::Unknown { raw } => wire_label(&raw),
    }
}

/// The gray line under the name of a bot.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotStatusLine {
    pub text: String,
    /// Drawn with a small amber dot.
    pub needs_you: bool,
}

/// "Next check in 12 min", "Asleep until 08:00", "Working", "Needs you". `feed`: today's, for a
/// proactive bot.
#[uniffi::export]
pub fn bot_status_line(
    status: BotStatus,
    feed: Option<BotTodayFeed>,
    waiting: bool,
    all_stopped: bool,
    clock: LocalClock,
) -> BotStatusLine {
    let line = |text: String, needs_you| BotStatusLine { text, needs_you };
    if all_stopped || status == BotStatus::Stopped {
        return line("Stopped".into(), false);
    }
    match status {
        BotStatus::WaitingApproval | BotStatus::Blocked => return line("Needs you".into(), true),
        BotStatus::Paused => return line("Paused".into(), false),
        _ if waiting => return line("Needs you".into(), true),
        BotStatus::Working => return line("Working".into(), false),
        _ => {}
    }
    let proactive = feed.map(|f| f.proactive).filter(|p| p.enabled);
    let next = proactive.and_then(|p| Some((p.next_check_at?, p.quiet_now)));
    let text = match next {
        None => "Sleeping".into(),
        Some((at, true)) => format!("Asleep until {}", clock.time(at)),
        Some((at, false)) => match clock.minutes_until(at) {
            ..=0 => "Checking now".into(),
            m @ 1..60 => format!("Next check in {m} min"),
            _ => format!("Next check at {}", clock.time(at)),
        },
    };
    line(text, false)
}

/// The button of the header of a bot page.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum BotPauseAction {
    Pause,
    Resume,
    /// Resume a bot that could not go on.
    TryAgain,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotPauseControl {
    pub action: BotPauseAction,
    pub title: String,
    pub symbol: String,
    pub help: String,
    /// Title of the message when it did not work.
    pub failure: String,
    /// While every bot is stopped, only Pause works.
    pub enabled: bool,
}

/// None for a status this version does not know.
#[uniffi::export]
pub fn bot_pause_control(status: BotStatus, all_stopped: bool) -> Option<BotPauseControl> {
    let (action, title, symbol, help, failure) = match status {
        BotStatus::Idle | BotStatus::Working | BotStatus::WaitingApproval => (
            BotPauseAction::Pause,
            "Pause",
            "pause.fill",
            "Stop the bot after its current action, until you resume it",
            "Could not pause the bot",
        ),
        BotStatus::Paused | BotStatus::Stopped => (
            BotPauseAction::Resume,
            "Resume",
            "play.fill",
            "Let the bot work again",
            "Could not resume the bot",
        ),
        BotStatus::Blocked => (
            BotPauseAction::TryAgain,
            "Try again",
            "arrow.clockwise",
            "Start the bot again",
            "Could not start the bot again",
        ),
        BotStatus::Unknown { .. } => return None,
    };
    Some(BotPauseControl {
        action,
        title: title.into(),
        symbol: symbol.into(),
        help: help.into(),
        failure: failure.into(),
        enabled: action == BotPauseAction::Pause || !all_stopped,
    })
}

// ---- What is wrong ----

/// A permission of macOS the helper misses. It is about the machine, not this device.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum BotPermission {
    ScreenRecording,
    Accessibility,
    InputMonitoring,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotIssue {
    pub title: String,
    pub message: String,
    /// The text of the machine, for a cause the app does not know.
    pub detail: Option<String>,
    pub symbol: String,
    pub permission: Option<BotPermission>,
    /// Where to allow it on the Mac: "System Settings", "Privacy & Security", then the pane.
    pub settings_path: Vec<String>,
    /// Address of the pane, for an app that runs on that Mac.
    pub settings_url: Option<String>,
}

fn permission(reason: &str) -> Option<BotPermission> {
    let r = reason.to_lowercase();
    let has = |s: &str| r.contains(s);
    if !has("permission") && !has("not allowed") {
        None
    } else if has("screen recording") || has("screen capture") {
        Some(BotPermission::ScreenRecording)
    } else if has("input monitoring") {
        Some(BotPermission::InputMonitoring)
    } else if has("accessibility") {
        Some(BotPermission::Accessibility)
    } else {
        None
    }
}

/// Why a bot does not work; none when nothing is wrong.
#[uniffi::export]
pub fn bot_issue(status: BotStatus, reason: Option<String>, all_stopped: bool) -> Option<BotIssue> {
    let issue = |title: &str, message: &str, detail, symbol: &str| BotIssue {
        title: title.into(),
        message: message.into(),
        detail,
        symbol: symbol.into(),
        permission: None,
        settings_path: vec![],
        settings_url: None,
    };
    if all_stopped {
        return Some(issue(
            "All bots are stopped",
            "None of them acts until you resume them.",
            None,
            "pause.circle.fill",
        ));
    }
    if status != BotStatus::Blocked {
        return None;
    }
    let reason = reason.unwrap_or_default();
    let reason = swift::trim(&reason);
    let Some(p) = permission(reason) else {
        return Some(issue(
            "Needs your attention",
            "The bot stopped before finishing and is waiting for you.",
            (!reason.is_empty()).then(|| reason.into()),
            "hand.raised.fill",
        ));
    };
    let (name, why, symbol, pane) = match p {
        BotPermission::ScreenRecording => (
            "Screen Recording",
            "Your bot can't see the Mac's screen yet.",
            "rectangle.dashed.badge.record",
            "Privacy_ScreenCapture",
        ),
        BotPermission::Accessibility => (
            "Accessibility",
            "Your bot can't click or type on the Mac yet.",
            "cursorarrow.click.2",
            "Privacy_Accessibility",
        ),
        BotPermission::InputMonitoring => (
            "Input Monitoring",
            "Your bot can't tell when you take over the Mac yet.",
            "keyboard",
            "Privacy_ListenEvent",
        ),
    };
    Some(BotIssue {
        permission: Some(p),
        settings_path: vec![
            "System Settings".into(),
            "Privacy & Security".into(),
            name.into(),
        ],
        settings_url: Some(format!(
            "x-apple.systempreferences:com.apple.preference.security?{pane}"
        )),
        ..issue(&format!("{name} is off"), &words(why), None, symbol)
    })
}

// ---- Names of apps ----

/// Known apps, by bundle id in lower case. In this order when an action names several.
const APPS: [(&str, &str); 29] = [
    ("com.apple.textedit", "TextEdit"),
    ("com.apple.notes", "Notes"),
    ("com.apple.safari", "Safari"),
    ("com.apple.mail", "Mail"),
    ("com.apple.ical", "Calendar"),
    ("com.apple.reminders", "Reminders"),
    ("com.apple.mobilesms", "Messages"),
    ("com.apple.finder", "Finder"),
    ("com.apple.terminal", "Terminal"),
    ("com.apple.dt.xcode", "Xcode"),
    ("com.apple.preview", "Preview"),
    ("com.apple.music", "Music"),
    ("com.apple.photos", "Photos"),
    ("com.apple.addressbook", "Contacts"),
    ("com.apple.iwork.numbers", "Numbers"),
    ("com.apple.iwork.pages", "Pages"),
    ("com.apple.iwork.keynote", "Keynote"),
    ("com.apple.systempreferences", "System Settings"),
    ("com.apple.facetime", "FaceTime"),
    ("com.apple.maps", "Maps"),
    ("com.apple.shortcuts", "Shortcuts"),
    ("com.apple.iphonesimulator", "Simulator"),
    ("com.apple.activitymonitor", "Activity Monitor"),
    ("com.apple.console", "Console"),
    ("com.apple.keychainaccess", "Keychain Access"),
    ("com.apple.passwords", "Passwords"),
    ("com.1password.1password", "1Password"),
    ("com.agilebits.onepassword7", "1Password 7"),
    ("com.bitwarden.desktop", "Bitwarden"),
];

/// The name of an app of the machine: `com.example.my-app` is "My app".
#[uniffi::export]
pub fn bot_app_name(bundle_id: String) -> String {
    let lower = bundle_id.to_lowercase();
    if let Some((_, name)) = APPS.iter().find(|(id, _)| *id == lower) {
        return (*name).into();
    }
    match bundle_id.split('.').rfind(|p| !p.is_empty()) {
        Some(last) => capitalized(&last.replace(['-', '_'], " ")),
        None => bundle_id,
    }
}

/// The bundle id an action names: written out, else by the name of a known app.
pub(super) fn bundle_id_in(action: &str) -> Option<String> {
    let words: Vec<&str> = action
        .split([' ', '"', '\'', '(', ')', ','])
        .map(|w| w.trim_matches(['.', ':', ';']))
        .collect();
    let plain =
        |p: &str| !p.is_empty() && p.chars().all(|c| is_letter(c) || is_number(c) || c == '-');
    let id = words
        .iter()
        .find(|w| w.split('.').count() >= 3 && w.split('.').all(plain));
    id.map(|w| w.to_string()).or_else(|| {
        let known = APPS.iter().find(|(_, name)| words.contains(name));
        known.map(|(id, _)| (*id).into())
    })
}

// ---- The screen ----

/// The chip over the last capture of the screen of a bot.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotScreenFreshness {
    /// "Live", "12 s ago", or "Paused".
    pub label: String,
    /// A green dot, for a capture of less than 5 s.
    pub live: bool,
}

#[uniffi::export]
pub fn bot_screen_freshness(captured_at_ms: i64, paused: bool, now_ms: i64) -> BotScreenFreshness {
    let age_ms = (now_ms - captured_at_ms).max(0);
    let s = age_ms / 1000;
    let live = !paused && age_ms < 5_000;
    BotScreenFreshness {
        label: match s {
            _ if paused => "Paused".into(),
            _ if live => "Live".into(),
            ..60 => format!("{s} s ago"),
            60..3600 => format!("{} min ago", s / 60),
            _ => format!("{} h ago", s / 3600),
        },
        live,
    }
}

/// Who drives the screen: one bot at a time. `holder_name`: when it is another bot.
#[uniffi::export]
pub fn bot_screen_holder_line(
    bot_name: String,
    bot_id: String,
    holder_id: Option<String>,
    holder_name: Option<String>,
) -> String {
    match holder_id {
        None => "No bot is using the screen".into(),
        Some(id) if id == bot_id => format!("{bot_name} is using the screen"),
        Some(_) => format!(
            "Waiting for the screen ({} has it)",
            holder_name.as_deref().unwrap_or("another bot")
        ),
    }
}

// ---- The face ----

/// Eight colors behind the face of a bot.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, uniffi::Enum)]
pub enum BotTint {
    Clay,
    Sand,
    Moss,
    Pine,
    Teal,
    Slate,
    Plum,
    Rose,
}

const TINTS: [(BotTint, u32); 8] = [
    (BotTint::Clay, 0x773733),
    (BotTint::Sand, 0x6C4302),
    (BotTint::Moss, 0x4C520A),
    (BotTint::Pine, 0x0C5C3C),
    (BotTint::Teal, 0x005A64),
    (BotTint::Slate, 0x214F7C),
    (BotTint::Plum, 0x514279),
    (BotTint::Rose, 0x6D385C),
];

pub(super) fn tint_of(bot_id: &str) -> BotTint {
    let hash = bot_id.bytes().fold(2_166_136_261u32, |h, b| {
        (h ^ u32::from(b)).wrapping_mul(16_777_619)
    });
    TINTS[(hash % 8) as usize].0
}

#[uniffi::export]
pub fn bot_tint_color(tint: BotTint) -> u32 {
    TINTS[tint as usize].1
}

/// What draws a bot, the same on every device.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotFace {
    pub tint: BotTint,
    pub color: u32,
    /// Drawn in a badge at the bottom right, from an avatar of 22 points; its diameter is 0.4 of
    /// the avatar.
    pub emoji: Option<String>,
    /// "🦊 Ops", for the title of a notification.
    pub titled_name: String,
}

#[uniffi::export]
pub fn bot_face(bot_id: String, name: String, avatar: String) -> BotFace {
    let tint = tint_of(&bot_id);
    let emoji = emoji(&avatar);
    BotFace {
        tint,
        color: bot_tint_color(tint),
        titled_name: match &emoji {
            Some(e) => format!("{e} {name}"),
            None => name,
        },
        emoji,
    }
}

/// The avatar when it is one emoji and nothing else.
fn emoji(avatar: &str) -> Option<String> {
    use unicode_properties::UnicodeEmoji;
    let t = swift::trim(avatar);
    if t.is_empty() || prefix(t, 1).len() != t.len() {
        return None;
    }
    let is_emoji = |c: char| c > '\u{7F}' && c.is_emoji_char();
    let several = t.chars().nth(1).is_some();
    let drawn_as_emoji = |c: char| {
        use unicode_properties::EmojiStatus::*;
        matches!(
            c.emoji_status(),
            EmojiPresentation
                | EmojiPresentationAndModifierBase
                | EmojiPresentationAndEmojiComponent
                | EmojiPresentationAndModifierAndEmojiComponent
        )
    };
    let found = t.chars().any(drawn_as_emoji)
        || (t.contains('\u{FE0F}') && t.chars().any(is_emoji))
        || (several && t.chars().next().is_some_and(is_emoji));
    found.then(|| t.into())
}

/// A row of the section of the bots in the sidebar.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotSidebarRow {
    pub id: String,
    pub name: String,
    pub avatar: String,
    pub look: BotStatusLook,
    /// Cards that wait in its home thread.
    pub unread: u32,
}

/// `pending_approvals`: of the home thread, none when it is not in the list of threads.
#[uniffi::export]
pub fn bot_sidebar_row(
    bot: Bot,
    pending_approvals: Option<u32>,
    waiting: bool,
    all_stopped: bool,
) -> BotSidebarRow {
    BotSidebarRow {
        look: bot_status_look(bot.status, waiting, all_stopped),
        id: bot.id,
        name: bot.name,
        avatar: bot.avatar,
        unread: pending_approvals.unwrap_or(0),
    }
}
