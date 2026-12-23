//! Grouping of the items into rows (`TimelineBlock.build` of both apps): the message, then the
//! "Worked for" fold, then the plan and the answer.

use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use super::item::{Item, Type};
use crate::logic::text::format::format_duration;

/// Which app the timeline is for.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, uniffi::Enum)]
pub enum TimelineLayout {
    /// Android, as on the iPhone and iPad: consecutive sub-agents make one row.
    #[default]
    Mobile,
    /// Windows, as on the Mac: a sub-agent with its own thread has its own row, one without stays in
    /// the fold.
    Desktop,
}

/// A row before it is drawn.
#[derive(Debug, Clone)]
pub(crate) enum Block {
    Item(Arc<Item>),
    Work {
        items: Vec<Arc<Item>>,
        start_ms: i64,
        duration_ms: i64,
        running: bool,
    },
    Agents(Vec<Arc<Item>>),
}

impl Block {
    pub fn items(&self) -> &[Arc<Item>] {
        match self {
            Block::Item(i) => std::slice::from_ref(i),
            Block::Work { items, .. } | Block::Agents(items) => items,
        }
    }

    /// The text of a streaming reply grew: nothing else moves.
    pub fn replace(&mut self, item: &Arc<Item>) -> bool {
        let slot = match self {
            Block::Item(i) => Some(i).filter(|i| i.id == item.id),
            Block::Work { items, .. } | Block::Agents(items) => {
                items.iter_mut().rfind(|i| i.id == item.id)
            }
        };
        let Some(slot) = slot else { return false };
        *slot = item.clone();
        if let Block::Work {
            start_ms,
            duration_ms,
            ..
        } = self
        {
            *duration_ms = (*duration_ms).max(item.updated_at_ms - *start_ms);
        }
        true
    }

    /// Stable while the row holds the same first item.
    pub fn id(&self) -> String {
        let first = &self.items()[0];
        match self {
            Block::Item(i) => i.id.clone(),
            Block::Work { .. } => format!("work_{}_{}", first.run_id, first.id),
            Block::Agents(_) => format!("agents_{}_{}", first.run_id, first.id),
        }
    }
}

/// Rows of their own, out of the fold.
fn is_standalone(i: &Item, layout: TimelineLayout) -> bool {
    match i.kind.ty {
        Type::UserMessage
        | Type::ApprovalRequest
        | Type::UserInputRequest
        | Type::SecretRequest
        | Type::BrowserIntervention
        | Type::ProposedPlan
        | Type::Error
        | Type::ContextCompaction
        | Type::HtmlVisual
        | Type::ThreadCreated
        | Type::FeedbackRequest
        | Type::HandoffRequest
        | Type::LinkRequest
        | Type::Compaction
        | Type::Fork
        | Type::RunInterruptResult
        | Type::CreatedThread
        | Type::WorkflowOpening
        | Type::Handoff
        | Type::SubagentReport => true,
        Type::Subagent => match layout {
            TimelineLayout::Mobile => true,
            TimelineLayout::Desktop => i.kind.child_thread_id.is_some(),
        },
        // The Mac leaves the "New session" divider in the fold.
        Type::SystemNotice if layout == TimelineLayout::Mobile && i.is_fresh_session() => true,
        _ => i.is_mcp_card(),
    }
}

/// `items` went through the filters and `plans::arrange`. `hide_running`: the fold of the running
/// turn is hidden, the activity row tells what runs.
pub(crate) fn build(
    items: &[Arc<Item>],
    working_run: Option<&str>,
    hide_running: bool,
    layout: TimelineLayout,
) -> Vec<Block> {
    let mut out = Vec::new();
    // A run starts at the message that opened it: an agent may send its whole reply at once. Only
    // the first fold of the run counts from there.
    let mut run_start: HashMap<&str, i64> = HashMap::new();
    let mut at = 0;
    while at < items.len() {
        let first = &items[at];
        let same_run = |i: &&Arc<Item>| i.run_id == first.run_id;
        if first.is(Type::Subagent) && layout == TimelineLayout::Mobile {
            let group = items[at..].iter().take_while(|i| i.is(Type::Subagent));
            let group: Vec<_> = group.take_while(same_run).cloned().collect();
            at += group.len();
            out.push(Block::Agents(group));
            continue;
        }
        if is_standalone(first, layout) {
            if !first.is(Type::ThreadCreated) {
                out.push(Block::Item(first.clone()));
            }
            if first.is(Type::UserMessage) && !run_start.contains_key(first.run_id.as_str()) {
                run_start.insert(&first.run_id, first.created_at_ms);
            }
            at += 1;
            continue;
        }
        let run = items[at..].iter().take_while(same_run);
        let len = run.take_while(|i| !is_standalone(i, layout)).count();
        let run = &items[at..at + len];
        at += len;
        let running = working_run == Some(first.run_id.as_str());
        let start = run_start.get(first.run_id.as_str()).copied();
        let used = group_run(run, running, hide_running, start, &mut out);
        if used {
            run_start.remove(first.run_id.as_str());
        }
    }
    out
}

/// The fold of a run, then its plan, its live reply and its answer. Returns whether a fold was made.
fn group_run(
    run: &[Arc<Item>],
    running: bool,
    hide_running: bool,
    start: Option<i64>,
    out: &mut Vec<Block>,
) -> bool {
    let is_reply = |i: &Arc<Item>| i.is(Type::AssistantMessage);
    let is_plan = |i: &Arc<Item>| i.is(Type::TodoList);
    let answer = run.iter().rposition(is_reply).filter(|_| !running);
    let plan = run.iter().rfind(|i| is_plan(i));
    let kept =
        |(at, i): (usize, &Arc<Item>)| (Some(at) != answer && !is_plan(i)).then(|| i.clone());
    let mut work: Vec<Arc<Item>> = run.iter().enumerate().filter_map(kept).collect();
    let mut live = None;
    if running && hide_running {
        live = work.iter().rfind(|i| is_reply(i)).cloned();
        work.clear();
    }
    let has_work = !work.is_empty();
    if has_work {
        let first = run.iter().map(|i| i.created_at_ms).min().unwrap_or(0);
        let start = start.map_or(first, |s| s.min(first));
        let end = run.iter().map(|i| i.updated_at_ms).max().unwrap_or(start);
        let checkpoint = work.iter().find(|i| i.is(Type::Checkpoint));
        let measured = checkpoint.and_then(|c| c.kind.duration_ms).unwrap_or(0);
        out.push(Block::Work {
            items: work,
            start_ms: start,
            duration_ms: (end - start).max(measured as i64),
            running,
        });
    }
    let rows = [plan.cloned(), live, answer.map(|at| run[at].clone())];
    out.extend(rows.into_iter().flatten().map(Block::Item));
    has_work
}

/// Numbers of a fold.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct TimelineWorkStats {
    pub commands: u32,
    /// Distinct files.
    pub files: u32,
    pub added: u64,
    pub removed: u64,
    pub tools: u32,
    pub failed: u32,
    /// "Ran 3 commands, edited 2 files, used 1 tool"; empty when nothing counts.
    pub sentence: String,
}

pub(crate) fn stats(items: &[Arc<Item>]) -> TimelineWorkStats {
    let mut s = TimelineWorkStats::default();
    let mut paths = HashSet::new();
    for i in items {
        let k = &i.kind;
        match k.ty {
            Type::CommandExecution => {
                s.commands += 1;
                s.failed += u32::from(k.exit_code.is_some_and(|c| c != 0));
            }
            Type::FileChange => {
                paths.insert(k.path.as_ref().unwrap_or(&i.id));
                s.added += u64::from(k.added.unwrap_or(0));
                s.removed += u64::from(k.removed.unwrap_or(0));
            }
            Type::DynamicTool | Type::McpToolCall | Type::WebSearch | Type::FileSearch => {
                s.tools += 1;
            }
            _ => {}
        }
    }
    s.files = paths.len() as u32;
    let part = |verb: &str, n: u32, noun: &str| {
        (n > 0).then(|| format!("{verb} {n} {noun}{}", if n == 1 { "" } else { "s" }))
    };
    let parts = [
        part("ran", s.commands, "command"),
        part("edited", s.files, "file"),
        part("used", s.tools, "tool"),
        (s.failed > 0).then(|| format!("{} failed", s.failed)),
    ];
    let parts: Vec<String> = parts.into_iter().flatten().collect();
    s.sentence = parts.join(", ");
    if let Some(first) = s.sentence.get_mut(..1) {
        first.make_ascii_uppercase();
    }
    s
}

/// How the app writes some labels.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, uniffi::Enum)]
pub enum TimelineTheme {
    #[default]
    Fondation,
    Claude,
    /// The words of the Codex command line.
    Codex,
}

/// `TimelineWorkLabels.worked`: "Worked for 2s". A running fold ticks each second, from the start of
/// the turn.
#[uniffi::export]
pub fn timeline_worked_label(running: bool, duration_ms: i64, theme: TimelineTheme) -> String {
    let duration = format_duration(duration_ms);
    match (running, theme) {
        (true, TimelineTheme::Codex) => format!("Working ({duration})"),
        (true, _) => format!("Working for {duration}"),
        (false, _) => format!("Worked for {duration}"),
    }
}
