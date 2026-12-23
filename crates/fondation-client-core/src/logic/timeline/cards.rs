//! What each kind of item draws (`TurnItemRow`): the card, its texts and its actions.

use super::agents::{self, TimelineSubagent, TimelineSubagentReport};
use super::failure::TimelineFailure;
use super::handoff::TimelineHandoff;
use super::item::{Item, Kind, Type, Workflow, WorkflowMember};
use super::machines::{self, TimelineHandoffRequest, TimelineLinkRequest};
use super::message::TimelineUserMessage;
use super::plans::TimelinePlan;
use super::tools;
use crate::logic::swift_text::{collapse, longer_than, trim, trim_lines};

/// An item ready to draw.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct TimelineEntry {
    pub item_id: String,
    pub run_id: String,
    pub ordinal: u64,
    pub created_at_ms: i64,
    pub updated_at_ms: i64,
    pub card: TimelineCard,
}

#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
#[allow(clippy::large_enum_variant)] // made once and handed over, never kept in bulk
pub enum TimelineCard {
    User {
        message: TimelineUserMessage,
    },
    Assistant {
        reply: TimelineReply,
    },
    Reasoning {
        reasoning: TimelineReasoning,
    },
    ProposedPlan {
        plan: TimelineProposedPlan,
    },
    Plan {
        plan: TimelinePlan,
    },
    Command {
        command: TimelineCommand,
    },
    /// "Open diff" opens this path.
    FileChange {
        path: Option<String>,
        added: u32,
        removed: u32,
    },
    /// A page of an MCP server.
    McpApp {
        server: String,
        html: String,
    },
    McpSignIn {
        server: String,
        summary: Option<String>,
    },
    Tool {
        line: TimelineToolLine,
    },
    Subagent {
        agent: TimelineSubagent,
    },
    SubagentReport {
        report: TimelineSubagentReport,
    },
    /// Approvals, questions, secrets, browser help, feedback: `TimelineModel.item_json` goes to the
    /// functions of the approvals.
    Request {
        kind: TimelineRequestKind,
        request_id: Option<String>,
    },
    HandoffRequest {
        request: TimelineHandoffRequest,
    },
    LinkRequest {
        request: TimelineLinkRequest,
    },
    Checkpoint {
        git_ref: String,
        added: u32,
        removed: u32,
        /// "Rollback" is offered with this id.
        rollback_id: Option<String>,
    },
    /// A quiet line with an icon: compaction, fork.
    Lifecycle {
        symbol: String,
        label: String,
        /// "Open fork" and the thread it opens.
        action: Option<String>,
        thread_id: Option<String>,
    },
    Handoff {
        handoff: TimelineHandoff,
    },
    CreatedThread {
        created: TimelineCreatedThread,
    },
    Workflow {
        workflow: TimelineWorkflow,
    },
    HtmlVisual {
        title: String,
        html: String,
        height: u32,
    },
    /// "New session".
    FreshSession,
    Notice {
        notice: TimelineNotice,
    },
    /// "Run interrupted". "Retry" is offered when the worktree setup failed.
    RunInterrupted {
        message: Option<String>,
        can_retry: bool,
    },
    Failure {
        failure: TimelineFailure,
    },
    /// Draws nothing.
    Empty,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum TimelineRequestKind {
    Approval,
    UserInput,
    Secret,
    Browser,
    Feedback,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TimelineReply {
    /// The Markdown to show now ("Response streaming" applied).
    pub text: String,
    pub streaming: bool,
    /// The bar with Copy, Read aloud and the rest. On a phone only the latest reply has it, the
    /// others keep the actions in a long press menu.
    pub shows_actions: bool,
    /// The bar stays visible without the pointer (the latest finished reply).
    pub pins_actions: bool,
    /// A bot wrote it on its own: the "Proactive" mark.
    pub proactive: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TimelineReasoning {
    /// "Thinking" or "Thought".
    pub label: String,
    /// The text on one line, beside the label of a closed row.
    pub summary: Option<String>,
    pub text: String,
    pub in_progress: bool,
}

/// The card of a plan to approve.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TimelineProposedPlan {
    pub title: String,
    pub markdown: String,
    /// "Expand plan" and "Collapse plan" are offered.
    pub is_long: bool,
    /// None: "Approve and run" and "Revise" are offered (Revise sends "Adjust the plan").
    pub approved: Option<bool>,
    /// "Approved" or "Revision asked".
    pub decision_label: Option<String>,
    /// Phone: the first title of the plan, else the title of the item.
    pub heading: String,
    /// Phone: the plan without the title shown above it.
    pub body: String,
    /// Phone: what Copy and "Save to workspace" write.
    pub copied: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TimelineCommand {
    pub command: String,
    pub command_id: Option<String>,
    pub exit_code: Option<i32>,
    pub failed: bool,
    pub duration_ms: Option<u64>,
    /// "640 ms", "2.4s".
    pub duration: Option<String>,
    /// A closed row shows the duration (a second or more).
    pub shows_duration: bool,
    /// "<command>, tool call failed".
    pub accessibility_label: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TimelineToolLine {
    /// SF Symbol name.
    pub symbol: String,
    pub text: String,
    /// A sentence, not a name in the code font.
    pub is_sentence: bool,
    /// Name of the tool, for the tooltip of a sentence.
    pub tool_name: Option<String>,
    pub summary: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TimelineCreatedThread {
    pub title: Option<String>,
    pub symbol: String,
    /// "Open chat" opens this thread; in the other environment, read only, when `environment_id` is
    /// set.
    pub thread_id: Option<String>,
    pub environment_id: Option<String>,
    /// "Open <title>" or "Open created thread".
    pub help: String,
    /// "Open thread <title>" on a phone.
    pub accessibility_label: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TimelineWorkflow {
    pub title: String,
    pub description: Option<String>,
    /// "3 agents".
    pub agents: Option<String>,
    /// Phases with at least one member.
    pub phases: Vec<TimelineWorkflowPhase>,
    /// Members of no phase.
    pub members: Vec<TimelineWorkflowMember>,
    pub script: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TimelineWorkflowPhase {
    pub title: String,
    /// "1/3".
    pub count: String,
    pub members: Vec<TimelineWorkflowMember>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TimelineWorkflowMember {
    pub title: String,
    pub status: String,
    /// SF Symbol name; none for a spinner.
    pub symbol: Option<String>,
    pub detail: Option<String>,
    pub thread_id: Option<String>,
}

/// A notice of the system: its own label when short, else a chip that opens to its text.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TimelineNotice {
    pub label: String,
    pub body: Option<String>,
    pub symbol: String,
    pub is_warning: bool,
}

/// `FNoticeContent.make`.
#[uniffi::export]
pub fn timeline_notice(
    level: Option<String>,
    title: Option<String>,
    message: Option<String>,
) -> TimelineNotice {
    notice(level.as_deref(), title.as_deref(), message.as_deref())
}

pub(crate) fn notice(
    level: Option<&str>,
    title: Option<&str>,
    message: Option<&str>,
) -> TimelineNotice {
    let level = level.unwrap_or("").to_lowercase();
    let is_warning = matches!(level.as_str(), "warning" | "warn" | "error");
    let text = trim_lines(message.unwrap_or(""));
    let heading = trim_lines(title.unwrap_or(""));
    let word = if is_warning { "Warning" } else { "Notice" };
    let (label, body) = if !heading.is_empty() {
        (heading, text)
    } else if text.contains('\n') || longer_than(text, 64) {
        (word, text)
    } else {
        (if text.is_empty() { word } else { text }, "")
    };
    TimelineNotice {
        label: label.into(),
        body: (!body.is_empty()).then(|| body.into()),
        symbol: if is_warning || !heading.is_empty() {
            "exclamationmark.triangle"
        } else {
            "info.circle"
        }
        .into(),
        is_warning,
    }
}

/// `TimelineWorkLabels.compaction`: "Context compaction 120,000 → 8,000 tokens".
pub(crate) fn compaction_label(before: Option<u64>, after: Option<u64>) -> String {
    match before.filter(|b| *b > 0) {
        Some(b) => format!(
            "Context compaction {} → {} tokens",
            thousands(b),
            thousands(after.unwrap_or(0))
        ),
        None => "Context compaction".into(),
    }
}

fn thousands(n: u64) -> String {
    let digits = n.to_string();
    let mut out = String::new();
    for (i, d) in digits.chars().enumerate() {
        if i > 0 && (digits.len() - i).is_multiple_of(3) {
            out.push(',');
        }
        out.push(d);
    }
    out
}

/// "640 ms" or "2.4s".
pub(crate) fn command_duration(ms: u64) -> String {
    if ms < 1000 {
        format!("{ms} ms")
    } else {
        format!("{:.1}s", ms as f64 / 1000.0)
    }
}

/// The cards that depend on nothing but the item; none for those the model builds.
pub(crate) fn plain_card(item: &Item) -> Option<TimelineCard> {
    let k = &item.kind;
    let request = |kind| TimelineCard::Request {
        kind,
        request_id: k.request_id.clone(),
    };
    Some(match k.ty {
        Type::CommandExecution => TimelineCard::Command {
            command: command(k),
        },
        Type::FileChange => TimelineCard::FileChange {
            path: k.path.clone(),
            added: k.added.unwrap_or(0),
            removed: k.removed.unwrap_or(0),
        },
        Type::DynamicTool if k.app_html.is_some() => TimelineCard::McpApp {
            server: k
                .server
                .clone()
                .or_else(|| k.name.clone())
                .unwrap_or_else(|| "MCP".into()),
            html: k.app_html.clone().unwrap_or_default(),
        },
        Type::SystemNotice if item.is_mcp_card() => {
            let mut lines = k.message.as_deref().unwrap_or("").split('\n');
            TimelineCard::McpSignIn {
                server: lines.next().unwrap_or("").into(),
                summary: lines.next().map(Into::into),
            }
        }
        Type::SystemNotice if item.is_fresh_session() => TimelineCard::FreshSession,
        Type::SystemNotice | Type::Notification => TimelineCard::Notice {
            notice: notice(
                k.level.as_deref(),
                k.title.as_deref(),
                k.message.as_deref().or(k.body.as_deref()),
            ),
        },
        Type::Unknown => TimelineCard::Notice {
            notice: notice(None, None, Some("This item needs a newer Fondation.")),
        },
        Type::FileSearch | Type::WebSearch | Type::DynamicTool => {
            TimelineCard::Tool { line: tool_line(k) }
        }
        Type::SubagentReport => TimelineCard::SubagentReport {
            report: agents::report(item),
        },
        Type::ApprovalRequest => request(TimelineRequestKind::Approval),
        Type::UserInputRequest => request(TimelineRequestKind::UserInput),
        Type::SecretRequest => request(TimelineRequestKind::Secret),
        Type::BrowserIntervention => request(TimelineRequestKind::Browser),
        Type::FeedbackRequest => request(TimelineRequestKind::Feedback),
        Type::HandoffRequest => TimelineCard::HandoffRequest {
            request: machines::handoff_request(item),
        },
        Type::LinkRequest => TimelineCard::LinkRequest {
            request: machines::link_request(item),
        },
        Type::ProposedPlan => TimelineCard::ProposedPlan {
            plan: proposed_plan(k),
        },
        Type::Checkpoint => TimelineCard::Checkpoint {
            git_ref: k.git_ref.clone().unwrap_or_default(),
            added: k.added.unwrap_or(0),
            removed: k.removed.unwrap_or(0),
            rollback_id: k
                .checkpoint_id
                .clone()
                .filter(|_| k.git_ref.as_deref() != Some("none")),
        },
        Type::Compaction => TimelineCard::Lifecycle {
            symbol: "arrow.down.right.and.arrow.up.left".into(),
            label: compaction_label(k.tokens_before, k.tokens_after),
            action: None,
            thread_id: None,
        },
        Type::Fork => fork(k),
        Type::CreatedThread => TimelineCard::CreatedThread {
            created: created_thread(k),
        },
        Type::WorkflowOpening => match &k.workflow {
            Some(w) => TimelineCard::Workflow {
                workflow: workflow(w),
            },
            None => TimelineCard::Empty,
        },
        Type::HtmlVisual => TimelineCard::HtmlVisual {
            title: k.title.clone().unwrap_or_else(|| "Visual".into()),
            html: k.html.clone().unwrap_or_default(),
            height: k.height_px.unwrap_or(240),
        },
        // The Mac and the iPhone draw nothing for these.
        Type::McpToolCall
        | Type::ContextCompaction
        | Type::ThreadCreated
        | Type::RunInterruptRequest
        | Type::Newer => TimelineCard::Empty,
        Type::UserMessage
        | Type::AssistantMessage
        | Type::Reasoning
        | Type::TodoList
        | Type::Subagent
        | Type::Handoff
        | Type::RunInterruptResult
        | Type::Error => return None,
    })
}

fn command(k: &Kind) -> TimelineCommand {
    let command = k.command.clone().unwrap_or_default();
    let failed = k.exit_code.is_some_and(|c| c != 0);
    TimelineCommand {
        accessibility_label: if failed {
            format!("{command}, tool call failed")
        } else {
            command.clone()
        },
        command,
        command_id: k.command_id.clone(),
        exit_code: k.exit_code,
        failed,
        duration_ms: k.duration_ms,
        duration: k.duration_ms.map(command_duration),
        shows_duration: k.duration_ms.is_some_and(|ms| ms >= 1000),
    }
}

/// `file_search`, `web_search` and `dynamic_tool`: a sentence for the tools of the daemon, the name
/// for the others.
fn tool_line(k: &Kind) -> TimelineToolLine {
    let (symbol, raw) = match k.ty {
        Type::WebSearch => ("globe", "web_search"),
        Type::FileSearch => ("magnifyingglass", "file_search"),
        _ => ("wrench.and.screwdriver", "dynamic_tool"),
    };
    let tool = k.name.as_deref().filter(|_| k.ty == Type::DynamicTool);
    let sentence =
        tool.and_then(|name| tools::label(name, k.summary.as_deref(), k.status.as_deref()));
    let known = k.ty == Type::DynamicTool
        && tools::label(k.name.as_deref().unwrap_or(""), None, None).is_some();
    TimelineToolLine {
        symbol: symbol.into(),
        is_sentence: sentence.is_some(),
        tool_name: tool.filter(|_| sentence.is_some()).map(Into::into),
        text: sentence.unwrap_or_else(|| {
            let name = k.name.as_deref().or(k.query.as_deref());
            name.unwrap_or(raw).into()
        }),
        summary: k.summary.clone().filter(|s| !s.is_empty() && !known),
    }
}

fn fork(k: &Kind) -> TimelineCard {
    // Seen from the source thread, then from the fork.
    let (label, action, thread_id) = match (&k.target_thread_id, &k.source_thread_id) {
        (Some(target), _) => ("Conversation fork", Some("Open fork"), Some(target)),
        (None, Some(source)) => (
            "Forked from conversation",
            Some("Open source conversation"),
            Some(source),
        ),
        (None, None) => ("Forked from conversation", None, None),
    };
    TimelineCard::Lifecycle {
        symbol: "arrow.triangle.branch".into(),
        label: label.into(),
        action: action.map(Into::into),
        thread_id: thread_id.cloned(),
    }
}

fn created_thread(k: &Kind) -> TimelineCreatedThread {
    let title = trim_lines(k.title.as_deref().unwrap_or(""));
    let title = (!title.is_empty()).then(|| title.to_string());
    let shown = title.as_deref();
    TimelineCreatedThread {
        symbol: if k.side_chat == Some(true) {
            "bubble.left.and.text.bubble.right"
        } else {
            "plus.bubble"
        }
        .into(),
        thread_id: k.target_thread_id.clone(),
        environment_id: k.environment_id.clone(),
        help: format!("Open {}", shown.unwrap_or("created thread")),
        accessibility_label: format!("Open thread {}", shown.unwrap_or("Created thread")),
        title,
    }
}

fn workflow(w: &Workflow) -> TimelineWorkflow {
    let members = |list: &[WorkflowMember]| list.iter().map(member).collect::<Vec<_>>();
    let phases = w.phases.iter().filter(|p| !p.members.is_empty()).map(|p| {
        let settled = p
            .members
            .iter()
            .filter(|m| !matches!(m.status.as_str(), "pending" | "running" | "waiting"))
            .count();
        TimelineWorkflowPhase {
            title: p.title.clone(),
            count: format!("{settled}/{}", p.members.len()),
            members: members(&p.members),
        }
    });
    let filled = |s: &Option<String>| s.clone().filter(|s| !s.is_empty());
    TimelineWorkflow {
        title: w.title.clone(),
        description: filled(&w.description),
        agents: filled(&w.agents),
        phases: phases.collect(),
        members: members(&w.unphased_members),
        script: w.script.clone(),
    }
}

fn member(m: &WorkflowMember) -> TimelineWorkflowMember {
    let detail = collapse(&m.progress.as_deref().unwrap_or("").replace('`', ""));
    let symbol = match m.status.as_str() {
        "running" | "waiting" => None,
        "completed" => Some("checkmark.circle"),
        "failed" => Some("xmark.circle"),
        "stopped" => Some("stop.circle"),
        _ => Some("circle.dashed"),
    };
    TimelineWorkflowMember {
        title: m.title.clone(),
        status: m.status.clone(),
        symbol: symbol.map(Into::into),
        detail: (!detail.is_empty()).then_some(detail),
        thread_id: m.child_thread_id.clone(),
    }
}

fn proposed_plan(k: &Kind) -> TimelineProposedPlan {
    let markdown = k.markdown.clone().unwrap_or_default();
    let title = k.title.clone().unwrap_or_else(|| "Proposed plan".into());
    let decision = k
        .approved
        .map(|yes| if yes { "Approved" } else { "Revision asked" });
    TimelineProposedPlan {
        is_long: longer_than(&markdown, 900) || markdown.split('\n').count() > 14,
        approved: k.approved,
        decision_label: decision.map(Into::into),
        heading: plan_heading(&markdown).unwrap_or_else(|| title.clone()),
        body: plan_body(&markdown),
        copied: format!("{}\n", markdown.trim_end()),
        title,
        markdown,
    }
}

/// `MobilePlanText.title`: the first Markdown title that is not empty.
fn plan_heading(markdown: &str) -> Option<String> {
    let titles = markdown
        .split('\n')
        .map(trim)
        .filter(|l| l.starts_with('#'));
    let mut texts = titles.map(|l| trim(l.trim_start_matches('#')));
    texts.find(|t| !t.is_empty()).map(Into::into)
}

/// `stripTitle`: without the title line, when nothing stands before it.
fn plan_body(markdown: &str) -> String {
    let mut lines: Vec<&str> = markdown.split('\n').collect();
    let first = lines.iter().position(|l| !trim(l).is_empty());
    if let Some(at) = first.filter(|at| trim(lines[*at]).starts_with('#')) {
        lines.remove(at);
    }
    trim_lines(&lines.join("\n")).to_string()
}

/// What the output of a command shows, below its row.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TimelineCommandOutput {
    /// None: `message` stands in its place.
    pub text: Option<String>,
    pub message: Option<String>,
    /// "Earlier output not shown".
    pub is_cut: bool,
    /// "Exit code 2".
    pub exit_line: Option<String>,
}

/// Prefix of the error the apps keep when the daemon no longer has an output, before its
/// `kept_since_ms`.
const OUTPUT_GONE: &str = "fondation.output-gone:";
/// The daemon keeps the last MB of an output.
const OUTPUT_RING: usize = 1024 * 1024;

/// `output`: none until it arrives. `error`: why it could not be read, or
/// `fondation.output-gone:<kept_since_ms>` when the daemon answers `available: false`.
#[uniffi::export]
pub fn timeline_command_output(
    output: Option<String>,
    error: Option<String>,
    exit_code: Option<i32>,
    created_at_ms: i64,
) -> TimelineCommandOutput {
    let failed = exit_code.filter(|c| *c != 0);
    if let Some(text) = output.as_ref().filter(|t| !t.is_empty()) {
        return TimelineCommandOutput {
            is_cut: text.len() >= OUTPUT_RING - 4,
            exit_line: failed.map(|c| format!("Exit code {c}")),
            text: output,
            message: None,
        };
    }
    let gone = |e: &String| e.strip_prefix(OUTPUT_GONE)?.parse::<i64>().ok();
    let message = match &error {
        Some(e) => match gone(e) {
            Some(since) if created_at_ms < since => "Output is no longer available.".into(),
            Some(_) => "No output.".into(),
            None => format!("Couldn't load output: {e}"),
        },
        None if output.is_some() => "No output.".into(),
        None => "Loading output…".into(),
    };
    TimelineCommandOutput {
        text: None,
        message: Some(message),
        is_cut: false,
        exit_line: None,
    }
}
