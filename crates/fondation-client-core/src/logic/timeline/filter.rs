//! Items the timeline leaves out: tool calls the setting hides (`TimelineDisplayPrefs.swift`), quiet
//! checks of a bot (`BotProactiveTimeline`), repeated failures (`TimelineFailureStreaks`); and how
//! much of a streaming reply shows (`ResponseStreaming`).

use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use super::item::{Item, Type};
use crate::logic::swift_text::{is_newline, is_space, prefix, trim};

/// "Tool calls in chat".
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Hash, uniffi::Enum)]
pub enum TimelineToolCalls {
    #[default]
    ShowAll,
    /// Finished tool calls that succeeded leave.
    HideSuccessful,
    /// Every tool call leaves (iPhone only).
    HideAll,
    /// Only final answers, and what needs the user.
    Zen,
}

/// The mode for a stored value, of the Mac (`hideSuccessful`) or of the iPhone (`hide-successful`).
#[uniffi::export]
pub fn timeline_tool_calls(stored: Option<String>) -> TimelineToolCalls {
    match stored.as_deref() {
        Some("hideSuccessful" | "hide-successful") => TimelineToolCalls::HideSuccessful,
        Some("hide-all") => TimelineToolCalls::HideAll,
        Some("zen") => TimelineToolCalls::Zen,
        _ => TimelineToolCalls::ShowAll,
    }
}

pub(crate) fn is_tool_call(i: &Item) -> bool {
    matches!(
        i.kind.ty,
        Type::CommandExecution
            | Type::FileChange
            | Type::FileSearch
            | Type::WebSearch
            | Type::DynamicTool
            | Type::McpToolCall
    ) && !i.is_mcp_card()
}

fn failed(i: &Item) -> bool {
    if i.is(Type::CommandExecution) {
        return i.kind.exit_code.is_some_and(|c| c != 0);
    }
    matches!(
        i.kind.status.as_deref(),
        Some("failed" | "error" | "declined" | "cancelled" | "canceled" | "denied")
    )
}

fn running(i: &Item, working_run: Option<&str>) -> bool {
    if i.is(Type::CommandExecution) {
        return i.kind.exit_code.is_none() && Some(i.run_id.as_str()) == working_run;
    }
    matches!(
        i.kind.status.as_deref(),
        Some("running" | "in_progress" | "inProgress" | "pending" | "starting")
    )
}

/// `TimelineToolCallFilter.visible`.
pub(crate) fn hide_tool_calls(
    items: &mut Vec<Arc<Item>>,
    mode: TimelineToolCalls,
    working_run: Option<&str>,
) {
    match mode {
        TimelineToolCalls::ShowAll => {}
        TimelineToolCalls::HideSuccessful => {
            items.retain(|i| !is_tool_call(i) || failed(i) || running(i, working_run));
        }
        TimelineToolCalls::HideAll => items.retain(|i| !is_tool_call(i)),
        TimelineToolCalls::Zen => {
            // The last reply of a run is its answer; the earlier ones are progress notes.
            let mut answered: HashSet<String> = HashSet::new();
            let mut keep: Vec<bool> = items
                .iter()
                .rev()
                .map(|i| match i.kind.ty {
                    Type::Reasoning => false,
                    Type::AssistantMessage => answered.insert(i.run_id.clone()),
                    _ => !is_tool_call(i),
                })
                .collect();
            items.retain(|_| keep.pop().unwrap_or(true));
        }
    }
}

/// `BotProactiveText.isProactivePrompt`.
fn is_proactive_prompt(text: &str) -> bool {
    // Asked for every message at each build: most say no here.
    if !text.contains("[Fondation ") {
        return false;
    }
    let head = prefix(text, 2000);
    ["heartbeat", "morning briefing", "evening briefing"]
        .iter()
        .any(|kind| head.contains(&format!("[Fondation {kind} ·")))
}

/// `BotProactiveText.isNothing`: a reply that only says NOTHING.
fn is_nothing(text: &str) -> bool {
    let junk = |c| is_space(c) || is_newline(c) || "*`._\"'".contains(c);
    let t = text.trim_matches(junk);
    t.is_empty() || t.eq_ignore_ascii_case("NOTHING")
}

/// `BotProactiveTimeline.fold`: the invites of a bot's heartbeat and its quiet checks leave. Returns
/// the replies it wrote on its own, marked "Proactive".
pub(crate) fn fold_proactive(items: &mut Vec<Arc<Item>>) -> HashSet<String> {
    let mut proactive = HashSet::new();
    let prompt = |i: &&Arc<Item>| i.is(Type::UserMessage) && is_proactive_prompt(i.text());
    let runs: HashSet<String> = items
        .iter()
        .filter(prompt)
        .map(|i| i.run_id.clone())
        .collect();
    if runs.is_empty() {
        return proactive;
    }
    let mut last: HashMap<&str, &Arc<Item>> = HashMap::new();
    for i in items.iter().filter(|i| i.is(Type::AssistantMessage)) {
        last.insert(&i.run_id, i);
    }
    let mut hidden = HashSet::new();
    for run in &runs {
        let Some(reply) = last.get(run.as_str()).filter(|r| !r.is_streaming()) else {
            continue;
        };
        let text = reply.kind.text.as_ref().or(reply.kind.markdown.as_ref());
        if is_nothing(text.map_or("", String::as_str)) {
            hidden.insert(run.clone());
        } else {
            proactive.insert(reply.id.clone());
        }
    }
    items.retain(|i| {
        !hidden.contains(&i.run_id) && !(i.is(Type::UserMessage) && runs.contains(&i.run_id))
    });
    proactive
}

/// Failures that repeat: the same cause with only new messages and the steps of the failed runs
/// between them. The last one is drawn and carries the count.
#[derive(Debug, Default, PartialEq, Eq)]
pub(crate) struct FailureStreaks {
    /// Earlier failures, and the copies of a message the old Retry sent again.
    pub hidden: HashSet<String>,
    /// Runs of the hidden failures: their steps leave with them.
    pub hidden_runs: HashSet<String>,
    pub counts: HashMap<String, u32>,
}

impl FailureStreaks {
    pub fn new(items: &[Arc<Item>]) -> Self {
        let mut out = Self::default();
        let errors = items.iter().filter(|i| i.is(Type::Error));
        let failed: HashSet<&str> = errors.map(|i| i.run_id.as_str()).collect();
        if failed.is_empty() {
            return out;
        }
        // The failure at the end of the current streak, its key and count.
        let mut current: Option<(&Item, [&str; 3], u32)> = None;
        let mut last_prompt: Option<&Item> = None;
        let close = |current: &mut Option<(&Item, [&str; 3], u32)>, out: &mut Self| {
            if let Some((item, _, count)) = current.take().filter(|c| c.2 > 1) {
                out.counts.insert(item.id.clone(), count);
            }
        };
        for (at, item) in items.iter().enumerate() {
            match item.kind.ty {
                Type::Error => {
                    let provider = failed_provider(item, &items[at + 1..], None);
                    let key = [
                        item.kind.code.as_deref().unwrap_or(""),
                        item.kind.message.as_deref().unwrap_or(""),
                        provider.unwrap_or(""),
                    ];
                    match current {
                        Some((before, k, count)) if k == key => {
                            out.hidden.insert(before.id.clone());
                            out.hidden_runs.insert(before.run_id.clone());
                            current = Some((item, key, count + 1));
                        }
                        _ => {
                            close(&mut current, &mut out);
                            current = Some((item, key, 1));
                        }
                    }
                }
                Type::UserMessage => {
                    if current.is_some() && last_prompt.is_some_and(|p| is_resend(item, p)) {
                        out.hidden.insert(item.id.clone());
                    } else if !item.is_steer() {
                        last_prompt = Some(item);
                    }
                }
                Type::Checkpoint => {}
                ty if ty != Type::AssistantMessage && failed.contains(item.run_id.as_str()) => {}
                _ => close(&mut current, &mut out),
            }
        }
        close(&mut current, &mut out);
        out.hidden_runs.remove("");
        out
    }

    /// `visible`: user messages always stay, but for the copies.
    pub fn hide(&self, items: &mut Vec<Arc<Item>>) {
        if self.hidden.is_empty() {
            return;
        }
        items.retain(|i| {
            !self.hidden.contains(&i.id)
                && (i.is(Type::UserMessage) || !self.hidden_runs.contains(&i.run_id))
        });
    }
}

/// The same message sent again.
fn is_resend(item: &Item, prompt: &Item) -> bool {
    let files = |i: &Item| -> Vec<String> {
        let files = i.kind.attachments.iter().flatten();
        files.map(|a| a.hash_blake3.clone()).collect()
    };
    !item.is_steer()
        && !prompt.is_steer()
        && !item.text().is_empty()
        && item.text() == prompt.text()
        && item.kind.sender.is_none()
        && prompt.kind.sender.is_none()
        && files(item) == files(prompt)
}

/// `failedProvider`: the account that ran a failed turn. An older item does not say it: the thread
/// left that account at the next handoff, else it still has it. `after`: the items that follow.
pub(crate) fn failed_provider<'a>(
    item: &'a Item,
    after: &'a [Arc<Item>],
    current: Option<&'a str>,
) -> Option<&'a str> {
    let filled = |p: &'a Option<String>| p.as_deref().filter(|p| !p.is_empty());
    filled(&item.kind.provider_instance_id)
        .or_else(|| {
            let mut handoffs = after.iter().filter(|i| i.is(Type::Handoff));
            filled(&handoffs.find(|i| !i.is_model_switch())?.kind.from_provider)
        })
        .or(current)
}

/// "Response streaming" (Windows, as on the Mac): how much of a streaming reply shows.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Hash, uniffi::Enum)]
pub enum TimelineStreaming {
    /// The text as it arrives. The iPhone always does this.
    #[default]
    Live,
    /// Nothing until the turn ends.
    Turn,
    /// Each paragraph or code block once it is complete.
    Paragraph,
}

/// The mode for a stored value.
#[uniffi::export]
pub fn timeline_streaming(stored: Option<String>) -> TimelineStreaming {
    match stored.as_deref() {
        Some("turn") => TimelineStreaming::Turn,
        Some("paragraph") => TimelineStreaming::Paragraph,
        _ => TimelineStreaming::Live,
    }
}

/// The part of a streaming reply to show now.
#[uniffi::export]
pub fn timeline_streaming_text(mode: TimelineStreaming, text: String) -> String {
    match mode {
        TimelineStreaming::Live => text,
        TimelineStreaming::Turn => String::new(),
        TimelineStreaming::Paragraph => finished_blocks(&text).to_string(),
    }
}

/// Text up to the end of the last complete block: a paragraph and its blank line, or a code block
/// whose closing fence is there. An open fence hides what follows it.
pub(crate) fn finished_blocks(text: &str) -> &str {
    let (mut end, mut start) = (0, 0);
    let (mut fence, mut blank) = (false, true);
    while let Some(len) = text[start..].find('\n') {
        let line = trim(&text[start..start + len]);
        let after = start + len + 1;
        if line.starts_with("```") || line.starts_with("~~~") {
            fence = !fence;
            if !fence {
                end = after;
            }
            blank = false;
        } else if !fence {
            if line.is_empty() && !blank {
                end = start;
            }
            blank = line.is_empty();
        }
        start = after;
    }
    text[..end].trim_matches(is_newline)
}
