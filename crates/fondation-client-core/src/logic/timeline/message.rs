//! A message of the user (`TimelineUserMessageRow`, `TimelineLinkedItems.swift`,
//! `TimelineSenderFold.swift`, `TimelineSkillChips.swift`, `TimelineMessageAttachments.swift`,
//! `SteerMarker.swift`): what the bubble shows and what stands around it.

use super::item::{Item, Sender, TimelineAsset};
use crate::logic::citations::{
    AssistantCitationChip, ComposerContextReference, collect_assistant_citations,
    collect_composer_contexts,
};
use crate::logic::markdown::file_size;
use crate::logic::swift::split_line_feed;
use crate::logic::swift_text::{
    count, is_newline, longer_than, path_extension, trim, trim_lines, utf16_len,
};

/// Lines of a message that is not opened.
const COLLAPSED_LINES: usize = 12;

/// `$name` of a known skill in `TimelineUserMessage.text`, in UTF-16 units.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TimelineSkillMention {
    pub start: u32,
    pub end: u32,
    pub name: String,
}

/// A file sent with a message.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TimelineAttachment {
    pub asset: TimelineAsset,
    /// A thumbnail; the images come first, then the document cards.
    pub is_image: bool,
    pub is_video: bool,
    /// "1.2 MB".
    pub size: String,
    /// "PDF, 1.2 MB".
    pub value: String,
    /// "Open a.png" on a phone, "Image attachment, a.png, 1.2 MB" on a computer, "Play a.mov".
    pub accessibility_label: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum TimelineSenderKind {
    App,
    Agent,
    Automation,
    /// A guest of a shared thread: the bubble has a tint.
    Guest,
}

/// Who sent a message the user did not write.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TimelineSender {
    pub kind: TimelineSenderKind,
    /// "Sent by Fondation", the title of the agent's thread or of the automation, the guest's name.
    pub label: String,
    pub accessibility_label: String,
    /// SF Symbol name.
    pub symbol: Option<String>,
    /// "Open thread" opens this thread.
    pub thread_id: Option<String>,
    /// "Open automation" opens Settings, Scheduled tasks.
    pub opens_automation: bool,
    /// On a phone the message is folded into one line.
    pub fold: Option<TimelineSenderFold>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TimelineSenderFold {
    /// The agent, or "Automation".
    pub label: String,
    /// The first line of the message, or the title of the task.
    pub summary: String,
    pub accessibility_label: String,
    /// "Double tap to show the message.", then "... hide ..." once open.
    pub hint_closed: String,
    pub hint_open: String,
}

/// The marker under a message sent while the agent works.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TimelineSteer {
    /// The agent has not read it yet.
    pub unread: bool,
    /// Words after the arrow; none on a phone once it is read.
    pub label: Option<String>,
    pub accessibility_label: String,
    pub help: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TimelineUserMessage {
    /// The whole message, for Copy and "Edit from here".
    pub full_text: String,
    /// What the bubble writes, without the links and the health summary.
    pub text: String,
    /// The bubble writes `text` (it is not only made of chips).
    pub shows_text: bool,
    /// The bubble holds something.
    pub has_bubble: bool,
    pub citations: Vec<AssistantCitationChip>,
    pub contexts: Vec<ComposerContextReference>,
    pub skills: Vec<TimelineSkillMention>,
    /// The `<health_summary>` block of a chat started from Health, as sent.
    pub health_summary: Option<String>,
    pub attachments: Vec<TimelineAttachment>,
    /// "Show full message" and "Show less" are offered.
    pub is_long: bool,
    /// Lines to show; none for all.
    pub line_limit: Option<u32>,
    pub steer: Option<TimelineSteer>,
    pub sender: Option<TimelineSender>,
    /// "Copy link" of the message.
    pub link: String,
    /// "Edit from here" is offered: no turn runs.
    pub can_edit: bool,
    /// "Revert files too" is offered: a checkpoint stands before the message.
    pub can_revert_files: bool,
}

/// State around the message.
pub(crate) struct MessageContext<'a> {
    pub mobile: bool,
    pub running: bool,
    pub has_checkpoint: bool,
    pub unread_steer: bool,
    pub expanded: bool,
    pub skills: &'a [String],
}

pub(crate) fn user_message(item: &Item, cx: &MessageContext) -> TimelineUserMessage {
    let full = item.text();
    let (health_summary, shown) = split_health(full);
    let cited = collect_assistant_citations(shown.clone());
    let contexts = collect_composer_contexts(cited.rest);
    let text = contexts.rest;
    let is_long = longer_than(&shown, 900) || split_line_feed(&shown).count() > COLLAPSED_LINES + 2;
    let sender = item
        .kind
        .sender
        .as_ref()
        .and_then(|s| sender(s, full, cx.mobile));
    let files = item.kind.attachments.iter().flatten();
    let mut attachments: Vec<_> = files.map(|a| attachment(a, cx.mobile)).collect();
    attachments.sort_by_key(|a| !a.is_image);
    TimelineUserMessage {
        shows_text: !text.is_empty() || cited.chips.is_empty() && contexts.references.is_empty(),
        has_bubble: !shown.is_empty(),
        skills: skill_mentions(&text, cx.skills),
        text,
        citations: cited.chips,
        contexts: contexts.references,
        health_summary,
        attachments,
        is_long,
        line_limit: (is_long && !cx.expanded).then_some(COLLAPSED_LINES as u32),
        steer: item
            .is_steer()
            .then(|| timeline_steer(cx.unread_steer, cx.mobile, None, false)),
        sender,
        link: format!("fondation://thread/{}?message={}", item.thread_id, item.id),
        can_edit: !cx.running,
        can_revert_files: cx.has_checkpoint,
        full_text: full.to_string(),
    }
}

/// `HealthSummaryAttachment.extract`: the first block, whose tag stands at the start of a line, and
/// the text without it.
fn split_health(text: &str) -> (Option<String>, String) {
    const OPEN: &str = "<health_summary";
    const CLOSE: &str = "</health_summary>";
    let opens = |at: &usize| {
        let after = &text[at + OPEN.len()..];
        (*at == 0 || text[..*at].ends_with('\n'))
            && (after.is_empty() || after.starts_with([' ', '>', '\n']))
    };
    let Some(open) = text.match_indices(OPEN).map(|(at, _)| at).find(opens) else {
        return (None, text.to_string());
    };
    let Some(tag) = text[open..].find('>') else {
        return (None, text.to_string());
    };
    let body = open + tag + 1;
    let end = text[body..]
        .find(CLOSE)
        .map_or(text.len(), |at| body + at + CLOSE.len());
    let parts = [trim_lines(&text[..open]), trim_lines(&text[end..])];
    let rest: Vec<&str> = parts.into_iter().filter(|p| !p.is_empty()).collect();
    (Some(text[open..end].to_string()), rest.join("\n\n"))
}

/// `SkillMentionText.ranges`: `$name` at the start of a word, the name known.
pub(crate) fn skill_mentions(text: &str, skills: &[String]) -> Vec<TimelineSkillMention> {
    let mut out = Vec::new();
    if skills.is_empty() {
        return out;
    }
    let is_name = |c: char| c.is_ascii_alphanumeric() || matches!(c, ':' | '_' | '.' | '-');
    let (mut from, mut units) = (0, 0);
    while let Some(at) = text[from..].find('$') {
        let start = from + at;
        let rest = &text[start + 1..];
        let run = &rest[..rest.len() - rest.trim_start_matches(is_name).len()];
        if !run.starts_with(|c: char| c.is_ascii_alphanumeric()) {
            units += utf16_len(&text[from..=start]);
            from = start + 1;
            continue;
        }
        let name = run.trim_end_matches('.');
        let begins = text[..start]
            .chars()
            .next_back()
            .is_none_or(char::is_whitespace);
        units += utf16_len(&text[from..start]);
        if begins && skills.iter().any(|s| s == name) {
            out.push(TimelineSkillMention {
                start: units,
                end: units + 1 + name.len() as u32,
                name: name.to_string(),
            });
        }
        // The whole run is read once, as the regular expression does.
        units += 1 + run.len() as u32;
        from = start + 1 + run.len();
    }
    out
}

/// First line that holds something.
pub(crate) fn first_line(text: &str) -> &str {
    text.split(is_newline)
        .map(trim)
        .find(|l| !l.is_empty())
        .unwrap_or("")
}

fn sender(sender: &Sender, text: &str, mobile: bool) -> Option<TimelineSender> {
    let named = trim_lines(sender.label.as_deref().unwrap_or(""));
    let or = |default: &str| if named.is_empty() { default } else { named }.to_string();
    let (kind, label, symbol) = match sender.attribution.as_str() {
        "app" => (TimelineSenderKind::App, "Sent by Fondation".into(), None),
        "agent" => (
            TimelineSenderKind::Agent,
            or("Agent"),
            Some("bubble.left.and.bubble.right"),
        ),
        "automation" => (
            TimelineSenderKind::Automation,
            or("Automation"),
            Some("calendar.badge.clock"),
        ),
        "guest" => (TimelineSenderKind::Guest, or("Guest"), None),
        _ => return None,
    };
    let summary = first_line(text);
    let fold = |label: &str, summary: &str, noun: &str| TimelineSenderFold {
        label: label.into(),
        summary: summary.into(),
        accessibility_label: format!("{label}: {summary}"),
        hint_closed: format!("Double tap to show the {noun}."),
        hint_open: format!("Double tap to hide the {noun}."),
    };
    let fold = match kind {
        TimelineSenderKind::Agent if mobile => Some(fold(&label, summary, "message")),
        TimelineSenderKind::Automation if mobile => {
            let shown = if named.is_empty() { summary } else { named };
            Some(fold("Automation", shown, "prompt"))
        }
        _ => None,
    };
    Some(TimelineSender {
        accessibility_label: match kind {
            TimelineSenderKind::Guest => format!("{label} (guest)"),
            _ => label.clone(),
        },
        label,
        symbol: symbol.map(Into::into),
        thread_id: sender
            .thread_id
            .clone()
            .filter(|_| kind == TimelineSenderKind::Agent),
        opens_automation: kind == TimelineSenderKind::Automation && sender.task_id.is_some(),
        kind,
        fold,
    })
}

/// The words of a file: a message in the thread, or a file of the composer.
#[uniffi::export]
pub fn timeline_attachment(asset: TimelineAsset, mobile: bool) -> TimelineAttachment {
    attachment(&asset, mobile)
}

fn attachment(a: &TimelineAsset, mobile: bool) -> TimelineAttachment {
    let ext = path_extension(&a.filename);
    let kind = if a.mime == "application/pdf" {
        "PDF".to_string()
    } else if ext.is_empty() || count(ext) > 8 {
        "File".to_string()
    } else {
        ext.to_uppercase()
    };
    let size = file_size(a.size_bytes);
    let name = &a.filename;
    let is_image = a.mime.starts_with("image/");
    let is_video = a.mime.starts_with("video/");
    TimelineAttachment {
        asset: a.clone(),
        is_image,
        is_video,
        value: format!("{kind}, {size}"),
        accessibility_label: if is_video {
            format!("Play {name}")
        } else if mobile {
            format!("Open {name}")
        } else if is_image {
            format!("Image attachment, {name}, {size}")
        } else {
            format!("File attachment, {name}, {size}")
        },
        size,
    }
}

/// Name for a download: "report (1).pdf" when "report.pdf" is taken. `taken` lists the names of the
/// folder.
#[uniffi::export]
pub fn timeline_download_name(filename: String, taken: Vec<String>) -> String {
    // As `NSString` reads a path: a slash at the end is not part of the name.
    let name = filename.trim_end_matches('/');
    let filename = if name.is_empty() { &filename } else { name };
    let ext = path_extension(filename);
    let stem = match ext {
        "" => filename,
        ext => &filename[..filename.len() - ext.len() - 1],
    };
    let numbered = (1..).map(|n| match ext {
        "" => format!("{stem} ({n})"),
        ext => format!("{stem} ({n}).{ext}"),
    });
    std::iter::once(filename.to_string())
        .chain(numbered)
        .find(|name| !taken.contains(name))
        .unwrap_or_default()
}

/// `SteerMarker`. `record_help` is the help of the follow-up record when the daemon decided about
/// the message ("Steered: <reason>"), `also_queued` says a copy runs after the turn. With a record
/// that is not queued, the marker opens a menu with "Also run after this turn".
#[uniffi::export]
pub fn timeline_steer(
    unread: bool,
    mobile: bool,
    record_help: Option<String>,
    also_queued: bool,
) -> TimelineSteer {
    let full = if unread {
        "Steered · waiting to be read"
    } else {
        "Steered"
    };
    let label = match (mobile, unread) {
        (true, true) => Some("Waiting to be read"),
        (true, false) => None,
        (false, _) => Some(full),
    };
    TimelineSteer {
        unread,
        label: label.map(Into::into),
        accessibility_label: full.into(),
        help: match record_help {
            Some(help) if also_queued => format!("{help}. Also queued to run after this turn."),
            Some(help) => help,
            None if unread => {
                "Waiting for the agent to read this. It reads steers between steps, after a \
                 running command finishes."
                    .into()
            }
            None => "Steered the active turn".into(),
        },
    }
}
