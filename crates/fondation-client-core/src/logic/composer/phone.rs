//! The composer of the phone where it differs from the one of a computer: its commands, the
//! machines of the `@` menu, the send button during a turn, the paste that becomes a file, the
//! notices above the box (`MobileComposerLogic.swift`, `MobileThreadComposerControls.swift`,
//! `MobileThreadB1Composer.swift`, `MobileThreadAComposerNotices.swift`).

use super::desk::is_large_paste;
use super::triggers::{
    ComposerItemIcon, ComposerSources, ComposerTrigger, ComposerTriggerItem, ComposerTriggerKind,
    composer_trigger_items,
};
use crate::logic::files::attachment_limits;
use crate::logic::swift;

/// Most characters of a message.
const MAX_CHARACTERS: usize = 120_000;
/// A change this long at once is a paste, not typing.
const PASTE: usize = 1024;

/// A command the phone runs itself.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum PhoneCommand {
    Model,
    Side,
    Btw,
    Clear,
    Compact,
    Fork,
    Settle,
    UsageLimits,
    Feedback,
}

/// The two commands a computer does not have.
const OWN: [(&str, &str, bool); 2] = [
    ("usage-limits", "Show this provider's usage limits", false),
    (
        "feedback",
        "Send feedback about this thread to the provider",
        true,
    ),
];

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PhoneTypedCommand {
    pub command: PhoneCommand,
    pub argument: String,
}

/// Reads a message that is sent, or the title of a line of the menu.
#[uniffi::export]
pub fn phone_typed_command(text: String) -> Option<PhoneTypedCommand> {
    use PhoneCommand::*;
    let t = swift::trim(&text);
    let head = t.split(char::is_whitespace).next()?;
    let command = match head.strip_prefix('/')?.to_lowercase().as_str() {
        "model" => Model,
        "side" => Side,
        "btw" => Btw,
        "clear" => Clear,
        "compact" => Compact,
        "fork" => Fork,
        "settle" => Settle,
        "usage-limits" => UsageLimits,
        "feedback" => Feedback,
        _ => return None,
    };
    Some(PhoneTypedCommand {
        command,
        argument: swift::trim(&t[head.len()..]).into(),
    })
}

/// A linked machine the user may mention.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ComposerMachine {
    pub environment_id: String,
    pub label: String,
}

/// Prefix of the id of a machine in the menu: choosing one adds a chip, not a text.
const MACHINE: &str = "environment:";

#[uniffi::export]
pub fn trigger_machine_id(item_id: String) -> Option<String> {
    item_id.strip_prefix(MACHINE).map(Into::into)
}

/// The lines of a menu of the phone: the machines before the files once something is typed, and
/// its two commands after the shared ones.
#[uniffi::export]
pub fn phone_trigger_items(
    trigger: ComposerTrigger,
    sources: ComposerSources,
    machines: Vec<ComposerMachine>,
) -> Vec<ComposerTriggerItem> {
    let kind = trigger.kind;
    let q = trigger.query.to_lowercase();
    let mut items = composer_trigger_items(trigger, sources);
    match kind {
        ComposerTriggerKind::Mention if !q.is_empty() => {
            let found = machines
                .into_iter()
                .filter(|m| m.label.to_lowercase().contains(&q))
                .map(|m| line(format!("{MACHINE}{}", m.environment_id), m.label, "Machine"));
            found.chain(items).collect()
        }
        ComposerTriggerKind::Slash => {
            let own = OWN.iter().filter(|(name, ..)| name.contains(q.as_str()));
            let own: Vec<_> = own
                .map(|(name, summary, asks)| ComposerTriggerItem {
                    insert: asks.then(|| format!("/{name} ")),
                    ..line(format!("slash:{name}"), format!("/{name}"), summary)
                })
                .collect();
            // After the commands of the app, before those of the provider.
            let at = items
                .iter()
                .rposition(|i| i.id.starts_with("slash:"))
                .map_or(0, |i| i + 1);
            items.splice(at..at, own);
            items
        }
        _ => items,
    }
}

fn line(id: String, title: String, subtitle: &str) -> ComposerTriggerItem {
    ComposerTriggerItem {
        id,
        title,
        title_prefix: String::new(),
        subtitle: subtitle.into(),
        icon: ComposerItemIcon::Nothing,
        source: None,
        source_label: String::new(),
        header: None,
        insert: None,
        command: None,
        instructions: String::new(),
    }
}

/// One way to send during a turn.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FollowUpChoice {
    /// `queue` or `steer`.
    pub mode: String,
    pub title: String,
    pub detail: String,
    pub checked: bool,
}

/// The send button while a turn runs.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FollowUpButton {
    /// What a tap sends: `queue`, `steer` or `auto`. `None`: a tap opens the choices.
    pub mode: Option<String>,
    pub label: String,
    /// SF Symbol of the Apple apps.
    pub symbol: String,
    /// "Choose how to send this message": the choices of a long press, or of a tap. None in the
    /// simple interface.
    pub choices: Vec<FollowUpChoice>,
}

pub const CHOOSE_HOW: &str = "Choose how to send this message";

/// `setting`: `follow_up_mode` of the machine. The simple interface has no choice: there "ask"
/// lets the machine decide.
#[uniffi::export]
pub fn follow_up_button(setting: String, simple: bool) -> FollowUpButton {
    let setting = setting.as_str();
    let asks = setting == "ask" && !simple;
    let mode = match setting {
        "queue" | "steer" => setting,
        _ => "auto",
    };
    let choice = |m: &str| {
        let queue = m == "queue";
        FollowUpChoice {
            mode: m.into(),
            title: if queue { "Queue" } else { "Steer now" }.into(),
            detail: if queue {
                "Run after the current turn"
            } else {
                "Interrupt what the agent is doing"
            }
            .into(),
            checked: m == setting,
        }
    };
    let order = if mode == "steer" {
        ["steer", "queue"]
    } else {
        ["queue", "steer"]
    };
    FollowUpButton {
        label: match mode {
            _ if asks => CHOOSE_HOW,
            "queue" => "Queue",
            "steer" => "Steer",
            _ => "Send",
        }
        .into(),
        symbol: match mode {
            "queue" => "list.number",
            "steer" => "arrow.turn.left.up",
            _ => "arrow.up",
        }
        .into(),
        mode: (!asks).then(|| mode.into()),
        choices: if simple {
            vec![]
        } else {
            order.map(choice).to_vec()
        },
    }
}

/// 950, 1.2k, 48k, 1.5M.
#[uniffi::export]
pub fn compact_tokens_text(tokens: u64) -> String {
    let n = tokens as f64;
    match tokens {
        1_000_000.. if tokens.is_multiple_of(1_000_000) => format!("{}M", tokens / 1_000_000),
        1_000_000.. => format!("{:.1}M", n / 1e6),
        10_000.. => format!("{}k", tokens / 1000),
        1000.. => format!("{:.1}k", n / 1000.0),
        _ => tokens.to_string(),
    }
}

/// What becomes of a text that grew.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum PasteOutcome {
    /// It stays in the field.
    Inline,
    /// The field takes its former text back and this goes as a file.
    Attach { text: String },
    /// The field takes its former text back: "Pasted text is too large for this message".
    TooLarge,
}

/// Compares the text of the field before and after one change. A block of 32 KB, or a message
/// over its limit, becomes a file when one more can be attached.
#[uniffi::export]
pub fn paste_outcome(before: String, after: String, attachments: u32) -> PasteOutcome {
    let (old, new) = (before.chars().count(), after.chars().count());
    if new < old + PASTE {
        return PasteOutcome::Inline;
    }
    let same_start = before
        .char_indices()
        .zip(after.chars())
        .take_while(|((_, a), b)| a == b)
        .last()
        .map_or(0, |((i, a), _)| i + a.len_utf8());
    let same_end: usize = before[same_start..]
        .chars()
        .rev()
        .zip(after[same_start..].chars().rev())
        .take_while(|(a, b)| a == b)
        .map(|(a, _)| a.len_utf8())
        .sum();
    let inserted = &after[same_start..after.len() - same_end];
    let exceeds = new > MAX_CHARACTERS;
    if !exceeds && !is_large_paste(inserted.into()) {
        return PasteOutcome::Inline;
    }
    let limits = attachment_limits();
    if attachments < limits.max_count && inserted.len() as u64 <= limits.max_file_bytes {
        return PasteOutcome::Attach {
            text: inserted.into(),
        };
    }
    if exceeds {
        PasteOutcome::TooLarge
    } else {
        PasteOutcome::Inline
    }
}

/// "Acme limits threads to Auto. Switch this thread's mode to continue."
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ModeNotice {
    pub text: String,
    /// "Switch to Auto".
    pub button: String,
    /// The mode of the next message.
    pub mode: String,
}

fn rank(mode: &str) -> Option<usize> {
    let mode = mode.replace('-', "_");
    let mode = if mode == "approval_required" {
        "supervised"
    } else {
        &mode
    };
    ["supervised", "auto_accept_edits", "auto", "full_access"]
        .iter()
        .position(|m| *m == mode)
}

/// Whether the organization forbids a mode. `ceiling`: `limits.maxRuntimeMode`.
#[uniffi::export]
pub fn is_mode_above(mode: String, ceiling: Option<String>) -> bool {
    let top = ceiling.as_deref().and_then(rank);
    top.is_some_and(|top| rank(&mode).is_some_and(|m| m > top))
}

/// The notice above the composer while the mode is over the ceiling of the organization.
#[uniffi::export]
pub fn mode_notice(
    mode: String,
    organization: Option<String>,
    ceiling: Option<String>,
) -> Option<ModeNotice> {
    let organization = organization.filter(|o| !o.is_empty())?;
    if !is_mode_above(mode, ceiling.clone()) {
        return None;
    }
    let modes = crate::logic::approvals::card::permission_modes();
    let allowed = &modes[rank(&ceiling?)?];
    let title = &allowed.title;
    Some(ModeNotice {
        text: format!(
            "{organization} limits threads to {title}. Switch this thread's mode to continue."
        ),
        button: format!("Switch to {title}"),
        mode: allowed.mode.clone(),
    })
}

/// "Pi · status · status", and the texts of the alert behind it.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ExtensionStatus {
    pub line: String,
    pub detail: String,
}

/// `None` without a status to show.
#[uniffi::export]
pub fn extension_status(statuses: Vec<String>) -> Option<ExtensionStatus> {
    let said: Vec<&str> = statuses
        .iter()
        .map(|s| swift::trim(s))
        .filter(|s| !s.is_empty())
        .collect();
    (!said.is_empty()).then(|| ExtensionStatus {
        line: format!("Pi · {}", said.join(" · ")),
        detail: said.join("\n\n"),
    })
}

#[cfg(test)]
mod tests {
    use super::super::triggers::composer_trigger;
    use super::*;

    fn items(text: &str, machines: Vec<ComposerMachine>) -> Vec<String> {
        let t = composer_trigger(text.into(), text.encode_utf16().count() as u32).unwrap();
        phone_trigger_items(t, ComposerSources::default(), machines)
            .into_iter()
            .map(|i| i.title)
            .collect()
    }

    #[test]
    fn the_phone_has_two_more_commands() {
        let all = [
            "/model",
            "/side",
            "/btw",
            "/clear",
            "/compact",
            "/fork",
            "/settle",
            "/usage-limits",
            "/feedback",
        ];
        assert_eq!(items("/", vec![]), all);
        assert_eq!(items("/usage", vec![]), ["/usage-limits"]);
        for title in all {
            assert!(phone_typed_command(title.into()).is_some(), "{title}");
        }
        let typed = phone_typed_command("  /Feedback it is slow ".into()).unwrap();
        assert_eq!(typed.command, PhoneCommand::Feedback);
        assert_eq!(typed.argument, "it is slow");
        assert_eq!(phone_typed_command("/etc/hosts".into()), None);
        assert_eq!(phone_typed_command("feedback".into()), None);
    }

    #[test]
    fn machines_come_first_once_something_is_typed() {
        let m = || {
            vec![ComposerMachine {
                environment_id: "env_2".into(),
                label: "Studio mini".into(),
            }]
        };
        assert!(items("@", m()).is_empty());
        assert_eq!(items("see @mini", m()), ["Studio mini"]);
        assert_eq!(
            trigger_machine_id("environment:env_2".into()).as_deref(),
            Some("env_2")
        );
        assert_eq!(trigger_machine_id("path:file:a".into()), None);
    }

    #[test]
    fn the_send_button_during_a_turn() {
        let b = follow_up_button("steer".into(), false);
        assert_eq!(
            (b.label.as_str(), b.mode.as_deref()),
            ("Steer", Some("steer"))
        );
        assert_eq!(b.choices[0].title, "Steer now");
        assert!(b.choices[0].checked && !b.choices[1].checked);
        let b = follow_up_button("ask".into(), false);
        assert_eq!((b.label.as_str(), b.mode), (CHOOSE_HOW, None));
        let b = follow_up_button("ask".into(), true);
        assert_eq!(
            (b.label.as_str(), b.mode.as_deref()),
            ("Send", Some("auto"))
        );
        assert!(b.choices.is_empty());
        assert!(!follow_up_button("auto".into(), false).choices[0].checked);
    }

    #[test]
    fn tokens() {
        let t = compact_tokens_text;
        assert_eq!(
            (t(950), t(1234), t(48_900)),
            ("950".into(), "1.2k".into(), "48k".into())
        );
        assert_eq!((t(1_500_000), t(2_000_000)), ("1.5M".into(), "2M".into()));
    }

    #[test]
    fn a_paste_becomes_a_file() {
        let p = |a: &str, b: &str, n| paste_outcome(a.into(), b.into(), n);
        let block = "é".repeat(20_000);
        assert_eq!(p("hello", "hello world", 0), PasteOutcome::Inline);
        assert_eq!(p("", &"a".repeat(2_000), 0), PasteOutcome::Inline);
        let pasted = PasteOutcome::Attach {
            text: block.clone(),
        };
        assert_eq!(
            p("before after", &format!("before {block}after"), 0),
            pasted
        );
        assert_eq!(p("", &block, 100), PasteOutcome::Inline);
        let long = "a".repeat(130_000);
        assert_eq!(p("", &long, 100), PasteOutcome::TooLarge);
        // Long already: typing goes on, only a paste is stopped.
        assert_eq!(p(&long, &format!("{long}b"), 100), PasteOutcome::Inline);
    }

    #[test]
    fn the_ceiling_of_the_organization() {
        let n = |mode: &str, org: Option<&str>, top: Option<&str>| {
            mode_notice(mode.into(), org.map(Into::into), top.map(Into::into))
        };
        let notice = n("full_access", Some("Acme"), Some("approval-required")).unwrap();
        assert_eq!(notice.mode, "supervised");
        assert_eq!(notice.button, "Switch to Supervised");
        assert_eq!(
            notice.text,
            "Acme limits threads to Supervised. Switch this thread's mode to continue."
        );
        assert_eq!(n("auto", Some("Acme"), Some("auto")), None);
        assert_eq!(n("full_access", None, Some("auto")), None);
        assert_eq!(n("full_access", Some("Acme"), Some("other")), None);
        assert!(!is_mode_above("full_access".into(), None));
    }

    #[test]
    fn extension_statuses() {
        assert_eq!(extension_status(vec![" ".into()]), None);
        let s = extension_status(vec!["indexing".into(), "2 tools".into()]).unwrap();
        assert_eq!(s.line, "Pi · indexing · 2 tools");
        assert_eq!(s.detail, "indexing\n\n2 tools");
    }
}
