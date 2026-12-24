//! The card of an approval request, open or answered (`ApprovalCard.swift`,
//! `TimelineInteractiveRows.swift`, `MobileThreadCards.swift`), the texts it cuts, and the
//! permission modes of the composer.

use super::ItemKind;
use super::summary::{ApprovalSummary, approval_summary};
use super::verbs::{
    ApprovalOutcome, ApprovalScope, ApprovalSubject, ApprovalVerb, CANNOT_RESPOND, HEADER,
    approval_outcome,
};
use crate::logic::machine_words::words;
use crate::logic::models::routing::validated_runtime_mode;
use crate::logic::swift;

/// Characters shown of a long text, and how many of them are its end.
const CUT: usize = 100_000;
const TAIL: usize = 4_000;

/// The command or path of a card, folded when it is long.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ApprovalTarget {
    /// Past 100 000 characters: the first 96 000.
    pub head: String,
    /// Then the last 4 000, in a box of its own that opens at its end.
    pub tail: String,
    /// Characters left out between them.
    pub hidden: u64,
    /// Over 4 lines or 240 characters: 4 lines show, with "Show all".
    pub folds: bool,
}

#[uniffi::export]
pub fn approval_target(text: String) -> ApprovalTarget {
    let n = swift::count(&text);
    let folds = swift::lines(&text).count() > 4 || n > 240;
    if n <= CUT {
        return ApprovalTarget {
            head: text,
            tail: String::new(),
            hidden: 0,
            folds,
        };
    }
    ApprovalTarget {
        head: swift::prefix(&text, CUT - TAIL).into(),
        tail: text[swift::prefix(&text, n - TAIL).len()..].into(),
        hidden: (n - CUT) as u64,
        folds,
    }
}

/// The line between head and tail. `count`: the hidden characters, written with the digits
/// grouping of the locale.
#[uniffi::export]
pub fn approval_cut_notice(hidden: u64, count: String) -> String {
    let are = if hidden == 1 {
        "character in the middle is"
    } else {
        "characters in the middle are"
    };
    format!("… {count} {are} not shown. The text ends with:")
}

/// `Open com.apple.TextEdit` reads `Open TextEdit`. Any other bundle id stays whole: it must
/// never pass for the app of its last word.
#[uniffi::export]
pub fn humanize_bot_action(text: String) -> String {
    text.split(' ')
        .map(|word| {
            let parts: Vec<&str> = word.split('.').collect();
            let plain = |p: &&str| {
                !p.is_empty()
                    && p.chars()
                        .all(|c| swift::is_letter(c) || swift::is_number(c) || c == '-')
            };
            match parts[..] {
                ["com", "apple", .., last] if parts.len() >= 3 && parts.iter().all(plain) => last,
                _ => word,
            }
        })
        .collect::<Vec<_>>()
        .join(" ")
}

/// An approval card a bot raised: its capture is under `/api/bots/`.
#[uniffi::export]
pub fn is_bot_card(preview_path: Option<String>) -> bool {
    preview_path.is_some_and(|p| p.starts_with("/api/bots/"))
}

/// An approval request of the timeline.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ApprovalCard {
    pub request_id: Option<String>,
    pub subject: ApprovalSubject,
    /// Waits for an answer: draw the card. Otherwise draw the gray line from `outcome`, `action`
    /// and `detail`.
    pub pending: bool,
    pub summary: ApprovalSummary,
    /// Right of the header: the sub-agent that asks.
    pub source: Option<String>,
    /// Command or path, in monospace.
    pub command: Option<String>,
    /// Small gray lines under it.
    pub details: Vec<String>,
    pub preview_path: Option<String>,
    /// Ring on the capture: x, y, width, height in fractions of the image.
    pub preview_target: Option<Vec<f64>>,
    pub accessibility_label: String,
    pub outcome: ApprovalOutcome,
    /// After the outcome word: ` · <action>`.
    pub action: String,
    /// Behind a tap on the answered line.
    pub detail: Option<String>,
}

/// Name of a request by its kind, for its label.
fn kind_label(k: &ItemKind) -> &'static str {
    if k.str("command").is_some() {
        return "Command approval";
    }
    let t = k.str("title").unwrap_or_default().to_lowercase();
    if t.contains("read") || t.contains("lire") {
        "File read approval"
    } else if t.contains("file") || t.contains("fichier") || k.str("path").is_some() {
        "File change approval"
    } else {
        "App permission approval"
    }
}

fn first_line(text: &str) -> String {
    swift::lines(text).next().unwrap_or(text).into()
}

fn joined(parts: [Option<&str>; 2]) -> Option<String> {
    let text = parts
        .into_iter()
        .flatten()
        .filter(|p| !p.is_empty())
        .collect::<Vec<_>>()
        .join("\n");
    let text = swift::trim(&text);
    (!text.is_empty()).then(|| text.into())
}

/// `kind_json`: the raw `kind` of an `approval_request` item. `in_bot_thread`: the thread is a
/// bot's home, where the bot area may give a better sentence. `mobile`: the phone's card, which
/// falls back on the item's name and body.
#[uniffi::export]
pub fn approval_card(kind_json: String, in_bot_thread: bool, mobile: bool) -> Option<ApprovalCard> {
    let k = ItemKind::parse(&kind_json)?;
    let label = kind_label(&k);
    let bot = in_bot_thread || is_bot_card(k.string("preview_path"));
    // The phone shows a bot's card out of its thread as it is; elsewhere it is one sentence.
    let sentence = bot && (in_bot_thread || !mobile);
    let title = k.str("title");
    let decision = k.decision();
    let request_id = k.string("request_id");
    let (name, target) = if mobile {
        let name = title.or(k.str("name")).unwrap_or("Approval");
        (name, k.str("command").or(k.str("body")))
    } else {
        let name = title.filter(|t| !t.is_empty()).unwrap_or(label);
        let target = k.str("command").or(k.str("path"));
        (name, target.filter(|c| *c != name))
    };
    let answered = if mobile {
        target.unwrap_or(name)
    } else {
        k.str("command").or(title).unwrap_or(label)
    };
    let action = if sentence {
        humanize_bot_action(answered.into())
    } else {
        first_line(answered)
    };
    let message = if sentence { &action } else { name };
    let mut details: Vec<String> = k.string("reason").into_iter().collect();
    if !mobile && let Some(hook) = k.str("hook_digest") {
        details.push(format!("hook {}", swift::prefix(hook, 8)));
    }
    details.retain(|d| !swift::trim(d).is_empty());
    let command = target
        .filter(|c| !sentence && !swift::trim(c).is_empty())
        .map(String::from);
    let mut summary = approval_summary(Some(message.into()), command.clone(), None);
    if bot {
        // A bot says it in its own sentence.
        summary.headline = message.into();
        summary.subtitle = None;
    }
    let detail = match (sentence, mobile) {
        (true, _) => None,
        (_, true) => joined([Some(name), target]),
        _ => joined([title, k.str("command")]),
    };
    Some(ApprovalCard {
        subject: if bot {
            ApprovalSubject::Bot
        } else {
            ApprovalSubject::Command
        },
        pending: decision.is_none() && (mobile || request_id.is_some()),
        accessibility_label: match (mobile, bot) {
            (true, _) => format!("{HEADER}: {}", summary.headline),
            (_, true) => HEADER.into(),
            _ => label.into(),
        },
        summary,
        source: k.string("subagent_name").filter(|s| !s.is_empty()),
        command,
        details,
        preview_path: k.string("preview_path"),
        preview_target: k.preview_target(),
        outcome: approval_outcome(decision),
        action,
        detail,
        request_id,
    })
}

/// Whether the machine still holds a request: its run waits for an answer. `None` for a thread
/// whose page is not loaded.
#[uniffi::export]
pub fn is_request_live(
    item_run_id: String,
    page_run_kind: Option<String>,
    page_run_id: Option<String>,
) -> bool {
    match page_run_kind {
        None => true,
        Some(kind) => kind == "awaiting_input" && page_run_id == Some(item_run_id),
    }
}

/// On a card whose request is gone; its buttons are off.
pub const REQUEST_GONE: &str = "The provider process for this request is no longer available. Interrupt or restart the run to continue.";

/// Lines and state around a card.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ApprovalCardState {
    pub enabled: bool,
    /// Above the buttons.
    pub notice: Option<String>,
    /// Under the buttons.
    pub footnote: Option<String>,
}

/// `can_operate`: the link has the scope `orchestration:operate`.
#[uniffi::export]
pub fn approval_card_state(
    has_request_id: bool,
    live: bool,
    can_operate: bool,
    responding: bool,
) -> ApprovalCardState {
    ApprovalCardState {
        enabled: has_request_id && live && can_operate && !responding,
        notice: (!live).then(|| REQUEST_GONE.into()),
        footnote: (!can_operate).then(|| CANNOT_RESPOND.into()),
    }
}

/// After an answer the buttons are off until something comes back. Without news they return.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct AnswerTimeout {
    pub after_ms: u32,
    /// Shown under the card then (the phone); a new answer clears it.
    pub text: String,
}

#[uniffi::export]
pub fn answer_timeout() -> AnswerTimeout {
    AnswerTimeout {
        after_ms: 15_000,
        text: words("No answer from your Mac yet. Try again."),
    }
}

/// A failed action gives its card the buttons back at once: the line to show, only when the
/// failure is about this request.
#[uniffi::export]
pub fn answer_failure_line(
    request_id: Option<String>,
    failed_request_id: Option<String>,
    title: String,
    message: String,
) -> Option<String> {
    (request_id.is_some() && request_id == failed_request_id).then(|| format!("{title}. {message}"))
}

/// What an answer on a bot's card does beside its decision.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum BotAnswerEffect {
    /// Adds the app to the bot's allowed ones, then forgets the count of its approvals.
    AllowApp,
    /// One more approval for this app: from the second, "Always allow" is offered.
    CountApproval,
    Nothing,
}

/// `knows_app`: the bot and the app of the card are known.
#[uniffi::export]
pub fn bot_answer_effect(verb: ApprovalVerb, knows_app: bool) -> BotAnswerEffect {
    match verb {
        _ if !knows_app || verb.scope() != ApprovalScope::Session => BotAnswerEffect::Nothing,
        ApprovalVerb::AlwaysAllowApp => BotAnswerEffect::AllowApp,
        _ => BotAnswerEffect::CountApproval,
    }
}

#[uniffi::export]
pub fn allow_app_failure(app: String) -> String {
    format!("Could not add {app}. Try again.")
}

/// How the composer shows a permission mode.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PermissionMode {
    /// What is sent: one of the four, never raised.
    pub mode: String,
    pub chip_title: String,
    pub title: String,
    pub detail: String,
    /// SF Symbol of the Apple apps.
    pub symbol: String,
    /// Full access shows in the warning tone.
    pub is_warning: bool,
    pub accessibility_label: String,
}

/// An unknown mode reads as `supervised`, like the machine.
#[uniffi::export]
pub fn permission_mode(raw: String) -> PermissionMode {
    let mode = validated_runtime_mode(raw);
    let (chip_title, title, detail, symbol) = match mode.as_str() {
        "auto_accept_edits" => (
            "Auto edits",
            "Auto-accept edits",
            "Auto-approve edits, ask before other actions.",
            "shield.lefthalf.filled",
        ),
        "auto" => (
            "Auto",
            "Auto",
            "Supported providers approve routine actions; others still ask.",
            "shield.lefthalf.filled",
        ),
        "full_access" => (
            "Full access",
            "Full access",
            "Allow commands and edits without prompts.",
            "exclamationmark.shield.fill",
        ),
        _ => (
            "Ask first",
            "Supervised",
            "Ask before commands and file changes.",
            "checkmark.shield",
        ),
    };
    PermissionMode {
        is_warning: mode == "full_access",
        mode,
        chip_title: chip_title.into(),
        title: title.into(),
        detail: detail.into(),
        symbol: symbol.into(),
        accessibility_label: format!("Permissions: {title}"),
    }
}

/// The four modes, least access first.
#[uniffi::export]
pub fn permission_modes() -> Vec<PermissionMode> {
    ["supervised", "auto_accept_edits", "auto", "full_access"]
        .iter()
        .map(|m| permission_mode(m.to_string()))
        .collect()
}

/// A tap on the chip in simple mode, where the picker is hidden.
#[uniffi::export]
pub fn permission_simple_mode_note() -> String {
    format!(
        "To change it, turn on \"{}\" in Settings > About.",
        crate::logic::settings::prefs::ADVANCED_TITLE
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::logic::approvals::summary::ApprovalRisk;
    use serde_json::json;

    fn card(kind: serde_json::Value, mobile: bool) -> ApprovalCard {
        approval_card(kind.to_string(), false, mobile).unwrap()
    }

    #[test]
    fn thread_card_speaks_plain_words() {
        let c = card(
            json!({"type":"approval_request","request_id":"r","title":"Exécuter la commande shell",
                "command":"git push origin main","reason":" ","hook_digest":"0123456789"}),
            false,
        );
        assert!(c.pending);
        assert_eq!(
            (
                c.summary.headline.as_str(),
                c.summary.subtitle,
                c.summary.risk
            ),
            ("Run a command", None, None)
        );
        assert_eq!(c.accessibility_label, "Command approval");
        assert_eq!(c.details, ["hook 01234567"]);
        let c = card(
            json!({"request_id":"r","title":"Run tests","command":"rm -rf build"}),
            true,
        );
        assert_eq!(c.summary.risk, Some(ApprovalRisk::Destructive));
        assert_eq!(c.accessibility_label, "Needs your OK: Run a command");
    }

    #[test]
    fn bot_card_keeps_its_sentence() {
        let kind = json!({"request_id":"r","title":"Open com.apple.TextEdit","preview_path":"/api/bots/b/cards/r/preview",
            "preview_target":[0.1,0.2,0.3,0.4]});
        let c = card(kind, false);
        assert_eq!(c.subject, ApprovalSubject::Bot);
        assert_eq!(
            (c.summary.headline.as_str(), c.summary.subtitle, c.command),
            ("Open TextEdit", None, None)
        );
        assert_eq!(c.preview_target, Some(vec![0.1, 0.2, 0.3, 0.4]));
        for bad in [json!([1, 2, 3]), json!([1, 2, 3, "x"]), json!("x")] {
            assert_eq!(
                card(json!({ "preview_target": bad }), false).preview_target,
                None
            );
        }
    }

    /// Written from `TimelineApprovalRow` and `MobileApprovalCard`.
    #[test]
    fn answered_requests_give_one_line_and_its_detail() {
        let kind = json!({"request_id":"r","title":"Push","command":"git push\n--tags","decision":"approve_session"});
        for mobile in [false, true] {
            let c = card(kind.clone(), mobile);
            assert!(!c.pending);
            assert_eq!(
                (c.outcome.word.as_str(), c.action.as_str()),
                ("Allowed for this session", "git push")
            );
            assert_eq!(c.detail.as_deref(), Some("Push\ngit push\n--tags"));
        }
        let c = card(json!({"name":"Tool","body":"b","request_id":"r"}), true);
        assert_eq!((c.command.as_deref(), c.pending), (Some("b"), true));
        assert_eq!(
            kind_label(&ItemKind::parse(r#"{"path":"a"}"#).unwrap()),
            "File change approval"
        );
        assert_eq!(
            kind_label(&ItemKind::parse(r#"{"title":"Lire x"}"#).unwrap()),
            "File read approval"
        );
        assert!(approval_card("[]".into(), false, false).is_none());
    }

    #[test]
    fn long_target_folds() {
        let folds = |t: &str| approval_target(t.into()).folds;
        assert!(!folds("git push origin main"));
        assert!(folds("a\nb\nc\nd\ne"));
        assert!(!folds("a\nb\nc\nd"));
        assert!(folds(&"x".repeat(241)));
    }

    /// Written from `ApprovalTextCut`.
    #[test]
    fn a_very_long_text_loses_its_middle() {
        let t = approval_target(format!("{}{}", "a".repeat(100_000), "é"));
        assert_eq!(
            (t.head.len(), swift::count(&t.tail), t.hidden),
            (96_000, 4_000, 1)
        );
        assert!(t.tail.ends_with('é'));
        assert_eq!(approval_target("a".repeat(100_000)).hidden, 0);
        assert_eq!(
            approval_cut_notice(1, "1".into()),
            "… 1 character in the middle is not shown. The text ends with:"
        );
        assert!(
            approval_cut_notice(2000, "2,000".into())
                .contains("2,000 characters in the middle are")
        );
    }

    #[test]
    fn only_apple_bundle_ids_become_app_names() {
        for (text, shown) in [
            ("Open com.apple.TextEdit", "Open TextEdit"),
            ("Quit com.apple.Safari now", "Quit Safari now"),
            ("Open com.evil.TextEdit", "Open com.evil.TextEdit"),
            ("Quit com.google.Chrome", "Quit com.google.Chrome"),
            ("Type hello.world", "Type hello.world"),
            ("Open v1.2.3", "Open v1.2.3"),
            ("Read Docs/a.b.c", "Read Docs/a.b.c"),
            ("com.apple. x", "com.apple. x"),
        ] {
            assert_eq!(humanize_bot_action(text.into()), shown);
        }
        assert!(is_bot_card(Some("/api/bots/bot_a/cards/r/preview".into())));
        assert!(!is_bot_card(None));
    }

    /// Written from `MobileThreadCards.isLive` and `MThreadRespondingUnlock`.
    #[test]
    fn a_dead_request_cannot_be_answered() {
        let live = |kind: Option<&str>, run: &str| {
            is_request_live("r1".into(), kind.map(Into::into), Some(run.into()))
        };
        assert!(live(None, "") && live(Some("awaiting_input"), "r1"));
        assert!(!live(Some("awaiting_input"), "r2") && !live(Some("running"), "r1"));
        let s = approval_card_state(true, false, false, false);
        assert!(!s.enabled && s.notice.is_some() && s.footnote.is_some());
        assert!(approval_card_state(true, true, true, false).enabled);
        assert!(!approval_card_state(true, true, true, true).enabled);
        let line = |failed: Option<&str>| {
            answer_failure_line(
                Some("q".into()),
                failed.map(Into::into),
                "Not sent".into(),
                "Why".into(),
            )
        };
        assert_eq!(line(Some("q")).as_deref(), Some("Not sent. Why"));
        assert_eq!(line(Some("z")), None);
        assert_eq!(answer_timeout().after_ms, 15_000);
    }

    /// Written from `MobileBotApprovalItem`.
    #[test]
    fn a_session_answer_counts_for_the_app() {
        use ApprovalVerb::*;
        assert_eq!(
            bot_answer_effect(AlwaysAllowApp, true),
            BotAnswerEffect::AllowApp
        );
        assert_eq!(
            bot_answer_effect(AllowSession, true),
            BotAnswerEffect::CountApproval
        );
        assert_eq!(
            bot_answer_effect(AllowSession, false),
            BotAnswerEffect::Nothing
        );
        assert_eq!(bot_answer_effect(Allow, true), BotAnswerEffect::Nothing);
        assert_eq!(
            allow_app_failure("Notes".into()),
            "Could not add Notes. Try again."
        );
    }

    #[test]
    fn permission_modes_keep_their_raw_value() {
        let all = permission_modes();
        let modes: Vec<&str> = all.iter().map(|m| m.mode.as_str()).collect();
        assert_eq!(
            modes,
            ["supervised", "auto_accept_edits", "auto", "full_access"]
        );
        let warnings: Vec<&str> = all
            .iter()
            .filter(|m| m.is_warning)
            .map(|m| m.mode.as_str())
            .collect();
        assert_eq!(warnings, ["full_access"]);
        assert_eq!(all[1].title, "Auto-accept edits");
        let m = permission_mode("root".into());
        assert_eq!(
            (m.mode.as_str(), m.chip_title.as_str(), m.symbol.as_str()),
            ("supervised", "Ask first", "checkmark.shield")
        );
        assert!(permission_simple_mode_note().contains("\"Show advanced settings\""));
    }
}
