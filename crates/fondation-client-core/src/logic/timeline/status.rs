//! What a thread is doing, in words (`ThreadStatusLine.swift`, `InlineWorkingDetail.swift`,
//! `FActivity`): the strip above the composer, the row at the end of the thread, the placeholder.

use super::item::{Item, Thread, Type};
use super::tools;
use crate::logic::swift_text::{
    is_newline, last_path_component, longer_than, prefix, trim, trim_lines,
};
use crate::logic::text::human_error::error_title;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ThreadStatusKind {
    Working,
    NeedsApproval,
    NeedsAnswer,
    Failed,
    ReadOnly,
}

/// One line on the state of a thread.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ThreadStatusLine {
    pub kind: ThreadStatusKind,
    pub title: String,
    /// Current step, approval target or failure cause.
    pub detail: Option<String>,
    /// Start of the run, for the timer. None while working: count from now.
    pub started_at_ms: Option<i64>,
    /// The machine cannot be reached: the thread was working when last seen.
    pub stale: bool,
    /// Waits for the user: the amber tone.
    pub needs_you: bool,
    /// What a screen reader says when the line changes: no timer, so it is said once.
    pub announcement: String,
}

impl ThreadStatusLine {
    fn new(kind: ThreadStatusKind, title: &str, detail: Option<String>) -> Self {
        Self {
            kind,
            announcement: match &detail {
                Some(d) => format!("{title}, {d}"),
                None => title.to_string(),
            },
            title: title.to_string(),
            detail,
            started_at_ms: None,
            stale: false,
            needs_you: matches!(
                kind,
                ThreadStatusKind::NeedsApproval | ThreadStatusKind::NeedsAnswer
            ),
        }
    }

    /// The line while the machine cannot be reached.
    pub(crate) fn when_connected(self, connected: bool) -> Self {
        if connected || self.kind != ThreadStatusKind::Working {
            return self;
        }
        Self {
            stale: true,
            ..Self::new(ThreadStatusKind::Working, "Last seen working", None)
        }
    }
}

/// `ThreadStatusLine.of`: `items` are those of the open page, none when it is another thread's.
pub(crate) fn line(
    thread: &Thread,
    items: &[impl AsRef<Item>],
    read_only: bool,
) -> Option<ThreadStatusLine> {
    use ThreadStatusKind as K;
    let new = ThreadStatusLine::new;
    if read_only {
        return Some(new(K::ReadOnly, "View only on this connection", None));
    }
    let run = &thread.run_state;
    if let Some(approval) = open_approval(items) {
        return Some(new(
            K::NeedsApproval,
            "Needs your OK",
            approval_target(approval),
        ));
    }
    // The daemon counts an open question in the pending approvals too.
    if open_question(items).is_some() || is_question(thread) {
        return Some(new(K::NeedsAnswer, "Question for you", None));
    }
    if waits_for_approval(thread) {
        return Some(new(K::NeedsApproval, "Needs your OK", None));
    }
    if run.is_awaiting_input() {
        return Some(new(K::NeedsAnswer, "Question for you", None));
    }
    if run.is_working() {
        let step = if run.kind == "compacting" {
            Some("Compacting the conversation".to_string())
        } else {
            current_step(items, run.run_id.as_deref())
        };
        let title = if run.kind == "starting" {
            "Setting up"
        } else {
            "Working"
        };
        return Some(ThreadStatusLine {
            started_at_ms: run.started_at_ms,
            ..new(K::Working, title, step)
        });
    }
    if matches!(run.kind.as_str(), "failed" | "error" | "errored") {
        let title = error_title(run.code.clone(), None);
        return Some(new(K::Failed, "Failed", Some(title)));
    }
    None
}

/// `strip`: the line above the composer. Quiet while a card or a row of the page says it already.
pub(crate) fn strip(
    thread: &Thread,
    items: &[impl AsRef<Item>],
    read_only: bool,
    away_from_end: bool,
) -> Option<ThreadStatusLine> {
    let line = line(thread, items, read_only)?;
    let quiet = match line.kind {
        // Shown once, at the end of the thread.
        ThreadStatusKind::Working => true,
        ThreadStatusKind::NeedsApproval => open_approval(items).is_some(),
        ThreadStatusKind::NeedsAnswer => open_question(items).is_some(),
        ThreadStatusKind::Failed => !away_from_end && failure_on_page(thread, items),
        ThreadStatusKind::ReadOnly => false,
    };
    (!quiet).then_some(line)
}

/// The failure of the current run has its row, which offers the recovery.
fn failure_on_page(thread: &Thread, items: &[impl AsRef<Item>]) -> bool {
    let ours = |i: &&Item| i.is(Type::Error) && i.thread_id == thread.id;
    let Some(error) = items.iter().rev().map(AsRef::as_ref).find(ours) else {
        return false;
    };
    let run = &thread.run_state.run_id;
    run.as_ref().is_none_or(|r| *r == error.run_id) && !handled_since(error, items)
}

/// Whether something happened after a failure: a newer message, or a newer run (a retry adds no
/// message).
pub(crate) fn handled_since(error: &Item, items: &[impl AsRef<Item>]) -> bool {
    let later = items.iter().rev().map(AsRef::as_ref);
    later
        .take_while(|i| i.ordinal > error.ordinal)
        .any(|i| i.is(Type::UserMessage) || !i.run_id.is_empty() && i.run_id != error.run_id)
}

/// `answerCard`: the question that takes the place of the composer. An old request may stay in the
/// history after a cancellation.
pub(crate) fn answer_card<'a, T: AsRef<Item>>(thread: &Thread, items: &'a [T]) -> Option<&'a Item> {
    let run = thread.run_state.run_id.as_deref()?;
    let asks = thread.run_state.is_awaiting_input()
        && (thread.pending_request_kind.is_none() || is_question(thread));
    let live = |i: &&Item| i.thread_id == thread.id && i.run_id == run && is_open_question(i);
    items
        .iter()
        .rev()
        .map(AsRef::as_ref)
        .find(live)
        .filter(|_| asks)
}

fn is_question(thread: &Thread) -> bool {
    thread.pending_request_kind.as_deref() == Some("user_input")
}

fn waits_for_approval(thread: &Thread) -> bool {
    thread.pending_approvals > 0 || thread.pending_request_kind.as_deref() == Some("approval")
}

/// `composerPlaceholder`: none keeps the usual one.
pub(crate) fn placeholder(thread: &Thread) -> Option<&'static str> {
    if is_question(thread) {
        Some("Type your answer")
    } else if waits_for_approval(thread) {
        Some("Answer above, or type to redirect")
    } else if thread.run_state.is_awaiting_input() {
        Some("Type your answer")
    } else {
        None
    }
}

/// The open approval of the page, latest first.
pub(crate) fn open_approval<T: AsRef<Item>>(items: &[T]) -> Option<&Item> {
    items.iter().rev().map(AsRef::as_ref).find(|i| {
        i.is(Type::ApprovalRequest) && i.kind.request_id.is_some() && i.kind.decision.is_none()
    })
}

fn open_question<T: AsRef<Item>>(items: &[T]) -> Option<&Item> {
    items
        .iter()
        .rev()
        .map(AsRef::as_ref)
        .find(|i| is_open_question(i))
}

fn is_open_question(i: &Item) -> bool {
    let k = &i.kind;
    i.is(Type::UserInputRequest)
        && k.request_id.is_some()
        && k.answer.is_none()
        && k.answers.is_none()
        && k.answered != Some(true)
}

/// The command to approve, else the title of the request.
pub(crate) fn approval_target(item: &Item) -> Option<String> {
    let command = item.kind.command.as_deref().filter(|c| !c.is_empty());
    short(command.or(item.kind.title.as_deref()).unwrap_or(""), 60)
}

/// The step the agent is on: the latest work of the run, in plain words. Stops at the first item
/// of an older run.
pub(crate) fn current_step(items: &[impl AsRef<Item>], run_id: Option<&str>) -> Option<String> {
    let of_run = |i: &&Item| run_id.is_none_or(|r| i.run_id == r || i.run_id.is_empty());
    let run = || items.iter().rev().map(AsRef::as_ref).take_while(of_run);
    if let Some(todo) = run().find(|i| i.is(Type::TodoList))
        && let Some(steps) = &todo.kind.items
        && let Some(active) = steps.iter().find(|s| s.status == "in_progress")
    {
        return short(&active.title, 60);
    }
    run().find_map(step)
}

fn step(item: &Item) -> Option<String> {
    let k = &item.kind;
    let some = |v: &'_ Option<String>| v.clone().filter(|v| !v.is_empty());
    Some(match k.ty {
        Type::CommandExecution => match some(&k.command) {
            Some(c) => format!("Running {}", short(&c, 40).unwrap_or(c)),
            None => "Running a command".into(),
        },
        Type::FileChange => match some(&k.path) {
            Some(p) => format!("Editing {}", last_path_component(&p)),
            None => "Editing files".into(),
        },
        Type::FileSearch => "Searching files".into(),
        Type::WebSearch => "Searching the web".into(),
        Type::DynamicTool => {
            let name = k.name.as_deref().unwrap_or("");
            match tools::label(name, k.summary.as_deref(), k.status.as_deref()) {
                Some(label) => label,
                None if name.is_empty() => "Using a tool".into(),
                None => format!("Using {}", tools::bare_name(name)),
            }
        }
        Type::Subagent => {
            let who = k.subagent_name.as_ref().or(k.role.as_ref());
            match who.filter(|w| !w.is_empty()) {
                Some(who) => format!("Running {who}"),
                None => "Running a subagent".into(),
            }
        }
        Type::Reasoning => "Thinking".into(),
        Type::AssistantMessage if item.is_streaming() => "Writing the reply".into(),
        Type::Compaction => "Compacting the conversation".into(),
        _ => return None,
    })
}

/// First line, trimmed and cut to `max` characters.
pub(crate) fn short(s: &str, max: usize) -> Option<String> {
    let line = trim(s.split(is_newline).find(|l| !l.is_empty())?);
    if line.is_empty() {
        None
    } else if longer_than(line, max) {
        Some(format!("{}…", prefix(line, max - 1)))
    } else {
        Some(line.to_string())
    }
}

/// `InlineWorking.detail`: what follows "Working" at the end of the thread. "Thinking" says nothing
/// more than the row.
pub(crate) fn inline_detail(thread: &Thread, items: &[impl AsRef<Item>]) -> Option<String> {
    let run = &thread.run_state;
    if !run.is_working() {
        return None;
    }
    if run.kind == "starting" {
        return Some("Setting up".into());
    }
    current_step(items, run.run_id.as_deref()).filter(|s| s != "Thinking")
}

/// `FActivity.label`: the plain activity row, from the last item of the turn.
pub(crate) fn activity_label(last: Option<&Item>) -> String {
    let Some(k) = last.map(|i| &i.kind) else {
        return "Working".into();
    };
    match k.ty {
        Type::CommandExecution if k.exit_code.is_none() => "Running a command",
        Type::FileChange => "Editing a file",
        Type::Reasoning => "Thinking",
        Type::WebSearch => "Searching the web",
        Type::FileSearch => "Searching files",
        Type::DynamicTool | Type::McpToolCall => {
            let label = k
                .name
                .as_deref()
                .and_then(|name| tools::label(name, k.summary.as_deref(), k.status.as_deref()));
            return label.unwrap_or_else(|| "Using a tool".into());
        }
        Type::Subagent => "Running an agent",
        Type::TodoList | Type::ProposedPlan => "Planning",
        Type::AssistantMessage => "Writing",
        _ => "Working",
    }
    .into()
}

/// `FActivity.detail`: shown when the activity row opens.
pub(crate) fn activity_detail(last: Option<&Item>) -> Option<String> {
    let k = &last?.kind;
    let raw = match k.ty {
        Type::CommandExecution => k.command.clone(),
        Type::FileChange => k.path.clone(),
        Type::WebSearch | Type::FileSearch => k.query.clone(),
        Type::DynamicTool | Type::McpToolCall => k.name.as_deref().map(tools::bare_name),
        _ => None,
    }?;
    let text = trim_lines(&raw);
    (!text.is_empty()).then(|| text.to_string())
}
