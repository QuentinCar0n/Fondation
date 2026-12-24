//! Cards about other machines and the worktree (`TimelineMachineCards.swift`,
//! `MobileThreadLinkRequest.swift`).

use std::collections::HashSet;

use serde::Deserialize;

use super::item::{Item, Thread};
use crate::logic::error::LogicError;
use crate::logic::markdown::url_host;
use crate::logic::swift_text::{trim, trim_lines};

/// A machine a thread can move to.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct HandoffCandidate {
    pub environment_id: String,
    pub label: String,
    #[serde(default)]
    pub linked: bool,
    #[serde(default)]
    pub has_project: bool,
    #[serde(default)]
    pub can_clone: bool,
    #[serde(default)]
    pub reason: Option<String>,
}

impl HandoffCandidate {
    /// A machine with a reason is disabled, unless only the project is missing and can be cloned.
    fn selectable(&self) -> bool {
        self.reason.is_none() || self.can_clone && !self.has_project
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct HandoffOption {
    pub environment_id: String,
    /// "<label>: <reason>" when it cannot be chosen.
    pub title: String,
    pub selectable: bool,
}

/// A request to go on with the thread on another machine.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TimelineHandoffRequest {
    pub request_id: Option<String>,
    pub options: Vec<HandoffOption>,
    /// The machine the agent asks for, when it can be chosen.
    pub selected: Option<String>,
    pub reason: Option<String>,
    pub pending: bool,
    /// "Not moved" or "Moving to <machine>", once answered.
    pub answer: Option<String>,
}

/// The main button of the card for the chosen machine, and what it sends.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct HandoffMove {
    /// `move`, `link_move` or `clone_move`. "Not now" sends `decline` without a machine.
    pub action: String,
    /// "Move", "Link and move" or "Add project and move".
    pub title: String,
    /// None: the button is disabled.
    pub environment_id: Option<String>,
}

fn candidates(item: &Item) -> Vec<HandoffCandidate> {
    let k = &item.kind;
    if let Some(list) = k.candidates.as_ref().filter(|c| !c.is_empty()) {
        return list.clone();
    }
    // Older requests name one machine.
    let target = k.target_env_id.as_ref().filter(|t| !t.is_empty());
    let known = |id: &String| HandoffCandidate {
        environment_id: id.clone(),
        label: id.clone(),
        linked: true,
        has_project: true,
        can_clone: false,
        reason: None,
    };
    target.map(known).into_iter().collect()
}

pub(crate) fn handoff_request(item: &Item) -> TimelineHandoffRequest {
    let list = candidates(item);
    let k = &item.kind;
    let status = k.status.as_deref().unwrap_or("pending");
    let selected = list
        .iter()
        .find(|c| Some(&c.environment_id) == k.target_env_id.as_ref() && c.selectable());
    let option = |c: &HandoffCandidate| HandoffOption {
        environment_id: c.environment_id.clone(),
        title: match &c.reason {
            Some(reason) if !c.selectable() => format!("{}: {reason}", c.label),
            _ => c.label.clone(),
        },
        selectable: c.selectable(),
    };
    let answer = match status.strip_prefix("accepted:") {
        Some(id) => {
            let known = list.iter().find(|c| c.environment_id == id);
            Some(format!("Moving to {}", known.map_or(id, |c| &c.label)))
        }
        None if status == "declined" => Some("Not moved".into()),
        None => None,
    };
    TimelineHandoffRequest {
        request_id: k.request_id.clone(),
        options: list.iter().map(option).collect(),
        selected: selected.map(|c| c.environment_id.clone()),
        reason: k.reason.clone(),
        pending: status == "pending",
        answer,
    }
}

/// `HandoffMoveAction.for`: `item_json` is the request, `picked` the machine the user chose (none:
/// the one the agent asked for).
#[uniffi::export]
pub fn handoff_move(item_json: String, picked: Option<String>) -> Result<HandoffMove, LogicError> {
    let item = Item::read(&item_json).map_err(LogicError::json)?;
    let picked = picked.or_else(|| item.kind.target_env_id.clone());
    let list = candidates(&item);
    let chosen = list
        .iter()
        .find(|c| Some(&c.environment_id) == picked.as_ref() && c.selectable());
    let (action, title) = match chosen {
        Some(c) if c.can_clone && !c.has_project => ("clone_move", "Add project and move"),
        Some(c) if !c.linked => ("link_move", "Link and move"),
        _ => ("move", "Move"),
    };
    Ok(HandoffMove {
        action: action.into(),
        title: title.into(),
        environment_id: chosen.map(|c| c.environment_id.clone()),
    })
}

/// What the agents of a linked machine may do.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct LinkAccessLevel {
    /// Sent to the daemon.
    pub id: String,
    pub label: String,
    pub detail: String,
    /// "Supervised" is chosen at first.
    pub is_default: bool,
}

/// The levels, least first. `for_writing` leaves out "Read only": a thread does not move over such a
/// link.
#[uniffi::export]
pub fn link_access_levels(for_writing: bool) -> Vec<LinkAccessLevel> {
    let levels = [
        (
            "read-only",
            "Read only",
            "Read projects and threads. Cannot start, message or change anything.",
        ),
        (
            "approval-required",
            "Supervised",
            "Ask before commands and file changes.",
        ),
        (
            "auto-accept-edits",
            "Auto-accept edits",
            "Auto-approve edits, ask before other actions.",
        ),
        (
            "auto",
            "Auto",
            "Supported providers approve routine actions; others still ask.",
        ),
        (
            "full-access",
            "Full access",
            "Allow commands and edits without prompts.",
        ),
    ];
    let level = |(id, label, detail): (&str, &str, &str)| LinkAccessLevel {
        id: id.into(),
        label: label.into(),
        detail: detail.into(),
        is_default: id == "approval-required",
    };
    let skip = usize::from(for_writing);
    levels.into_iter().skip(skip).map(level).collect()
}

/// `linkDestination`: the host of an address, else the text.
#[uniffi::export]
pub fn link_destination(address: String) -> String {
    destination(&address)
}

fn destination(address: &str) -> String {
    let t = trim(address);
    let host = url_host(t).filter(|h| !h.is_empty());
    host.unwrap_or_else(|| t.to_string())
}

/// A request to link a machine, as the card shows it.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TimelineLinkRequest {
    pub request_id: Option<String>,
    /// None: the user chooses a machine.
    pub url: Option<String>,
    pub hint: Option<String>,
    pub approved: Option<bool>,
    /// "Link <machine> to this environment", or the answer once given: "Linked <machine>",
    /// "Declined".
    pub title: String,
    /// "Review link…" or "Choose machine…".
    pub button: String,
}

pub(crate) fn link_request(item: &Item) -> TimelineLinkRequest {
    let k = &item.kind;
    let url = k.url.clone().filter(|u| !u.is_empty());
    let target = url.as_deref().map(destination);
    let title = match (k.approved, target) {
        (Some(true), Some(t)) => format!("Linked {t}"),
        (Some(true), None) => "Linked a machine".into(),
        (Some(false), _) => "Declined".into(),
        (None, Some(t)) => format!("Link {t} to this environment"),
        (None, None) => "Link a machine to this environment".into(),
    };
    let button = if url.is_some() {
        "Review link…"
    } else {
        "Choose machine…"
    };
    TimelineLinkRequest {
        request_id: k.request_id.clone(),
        url,
        hint: k.hint.clone().filter(|h| !trim(h).is_empty()),
        approved: k.approved,
        title,
        button: button.into(),
    }
}

/// A machine the app knows.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct LinkMachine {
    pub id: String,
    pub label: String,
    pub linked: bool,
}

/// What the user did in the sheet of a link request.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct LinkSheetInput {
    /// Address asked by the agent.
    pub url: Option<String>,
    /// Machine picked, or `__another__` for "Another address…".
    pub choice: Option<String>,
    pub address: String,
    pub code: String,
    /// `LinkSheet.target_key` when the code was typed: it does not count for another target.
    pub code_for: String,
    /// `LinkSheet.target_key` when the user chose "Use a pairing code instead".
    pub manual_for: Option<String>,
}

/// The sheet, computed again after each change.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct LinkSheet {
    /// Machines of the daemon, then those of the app, one per label.
    pub machines: Vec<LinkMachine>,
    pub picks_machine: bool,
    pub selected: Option<String>,
    pub target_name: Option<String>,
    pub target_key: String,
    /// The machine is linked: nothing to type.
    pub uses_existing: bool,
    pub needs_address: bool,
    /// Host of the address the user must check; none hides the warning.
    pub address_warning: Option<String>,
    /// The machine is known but not connected: "Reconnect" or a pairing code.
    pub waiting: bool,
    /// The code that counts for this target.
    pub code: String,
    pub ready: bool,
    /// "Use this link" or "Link".
    pub button: String,
    /// "Link a machine" or "Link <machine>".
    pub title: String,
}

/// Choice of an address that is no known machine.
const ANOTHER: &str = "__another__";

/// `MobileLinkRequestSheet`.
#[uniffi::export]
pub fn link_sheet(
    peers: Vec<LinkMachine>,
    known: Vec<LinkMachine>,
    input: LinkSheetInput,
) -> LinkSheet {
    let mut seen = HashSet::new();
    let machines: Vec<LinkMachine> = peers
        .into_iter()
        .chain(known)
        .filter(|m| seen.insert(m.label.clone()))
        .collect();
    let url = input.url.filter(|u| !u.is_empty());
    let selected = input.choice.or_else(|| match machines.as_slice() {
        _ if url.is_some() => Some(ANOTHER.to_string()),
        [only] => Some(only.id.clone()),
        _ => None,
    });
    let machine = machines.iter().find(|m| Some(&m.id) == selected.as_ref());
    let uses_existing = machine.is_some_and(|m| m.linked);
    let needs_address = selected.as_deref() == Some(ANOTHER);
    let address = trim(&input.address);
    let target_key = format!(
        "{}\n{}",
        selected.as_deref().unwrap_or("none"),
        if needs_address { address } else { "" }
    );
    let code = if input.code_for == target_key {
        input.code
    } else {
        String::new()
    };
    let target_name = machine
        .map(|m| m.label.clone())
        .or_else(|| url.as_deref().map(destination));
    let picks_machine = url.is_none();
    LinkSheet {
        ready: selected.is_some()
            && (uses_existing || !(needs_address && address.is_empty()) && !trim(&code).is_empty()),
        waiting: machine.is_some()
            && !uses_existing
            && input.manual_for.as_ref() != Some(&target_key),
        address_warning: (needs_address && !uses_existing && !address.is_empty())
            .then(|| destination(address)),
        button: if uses_existing {
            "Use this link"
        } else {
            "Link"
        }
        .into(),
        title: match &target_name {
            Some(name) if !picks_machine => format!("Link {name}"),
            _ => "Link a machine".into(),
        },
        picks_machine,
        target_name,
        target_key,
        uses_existing,
        needs_address,
        code,
        selected,
        machines,
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct WorktreeStage {
    pub id: String,
    pub label: String,
    /// `pending`, `running`, `done`, `failed`, `skipped` or `warning`.
    pub status: String,
    pub detail: Option<String>,
    /// Last lines of its output.
    pub tail: Vec<String>,
}

/// "Worktree setup" of a thread.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct WorktreeSetup {
    pub phase: String,
    pub branch: Option<String>,
    pub base_ref: Option<String>,
    pub worktree_path: Option<String>,
    pub setup_script_name: Option<String>,
    pub setup_script_command: Option<String>,
    pub stages: Vec<WorktreeStage>,
    pub error: Option<String>,
    pub started_at_ms: Option<i64>,
    pub ended_at_ms: Option<i64>,
    pub headline: String,
    /// The folded row of a setup that did not end well.
    pub summary: Option<String>,
    /// The "Background setup" chip.
    pub setup_script_running: bool,
}

impl WorktreeSetup {
    fn titled(mut self) -> Self {
        let failed = self.stages.iter().any(|s| s.status == "failed");
        let (headline, summary) = match self.phase.as_str() {
            "running" => ("Setting up worktree…", None),
            "done" if failed => (
                "Setup script failed",
                Some("Worktree ready, setup script failed"),
            ),
            "done" => ("Worktree ready", None),
            "failed" => ("Worktree setup failed", Some("Worktree setup failed")),
            "cancelled" => ("Worktree setup cancelled", Some("Worktree setup cancelled")),
            _ => ("Worktree setup cancelled", None),
        };
        self.headline = headline.into();
        self.summary = summary.map(Into::into);
        let script = self.stages.iter().find(|s| s.id == "setup-script");
        self.setup_script_running = script.is_some_and(|s| s.status == "running");
        self
    }
}

fn stage_label(id: &str, script_name: Option<&str>) -> String {
    match id {
        "fetch" => "Fetch base branch",
        "checkout" => "Check out files",
        "submodules" => "Init submodules",
        "setup-script" => script_name.unwrap_or("Run setup script"),
        _ => "Start agent",
    }
    .into()
}

/// The answer of `GET /api/threads/<id>/worktree-setup`; none without a phase or stages. A stage
/// without an id or a status is dropped.
#[uniffi::export]
pub fn worktree_setup(json: String) -> Option<WorktreeSetup> {
    #[derive(Deserialize)]
    struct Wire {
        phase: String,
        stages: Vec<serde_json::Value>,
        branch: Option<String>,
        base_ref: Option<String>,
        worktree_path: Option<String>,
        setup_script_name: Option<String>,
        setup_script_command: Option<String>,
        error: Option<String>,
        started_at_ms: Option<i64>,
        ended_at_ms: Option<i64>,
    }
    #[derive(Deserialize)]
    struct Stage {
        id: String,
        status: String,
        detail: Option<String>,
        #[serde(default)]
        tail: Vec<String>,
    }
    let wire: Wire = serde_json::from_str(&json).ok()?;
    let name = wire.setup_script_name.as_deref();
    let stage = |v: serde_json::Value| {
        let s: Stage = serde_json::from_value(v).ok()?;
        Some(WorktreeStage {
            label: stage_label(&s.id, name),
            id: s.id,
            status: s.status,
            detail: s.detail,
            tail: s.tail,
        })
    };
    let stages = wire.stages.into_iter().filter_map(stage).collect();
    let setup = WorktreeSetup {
        phase: wire.phase,
        branch: wire.branch,
        base_ref: wire.base_ref,
        worktree_path: wire.worktree_path,
        setup_script_name: wire.setup_script_name,
        setup_script_command: wire.setup_script_command,
        stages,
        error: wire.error,
        started_at_ms: wire.started_at_ms,
        ended_at_ms: wire.ended_at_ms,
        headline: String::new(),
        summary: None,
        setup_script_running: false,
    };
    Some(setup.titled())
}

/// `derive`: a daemon without that route. A thread with a worktree has been set up; none without.
pub(crate) fn derived_setup(thread: &Thread, setup_script: Option<&str>) -> Option<WorktreeSetup> {
    let path = thread.worktree_path.clone()?;
    let script = trim_lines(setup_script.unwrap_or(""));
    let has_script = !script.is_empty();
    let name = has_script.then(|| "Setup script".to_string());
    let stage = |id: &str| {
        let skipped = id == "submodules" || id == "setup-script" && !has_script;
        WorktreeStage {
            id: id.into(),
            label: stage_label(id, name.as_deref()),
            status: if skipped { "skipped" } else { "done" }.into(),
            detail: None,
            tail: Vec::new(),
        }
    };
    let stages = ["fetch", "checkout", "submodules", "setup-script", "agent"];
    let setup = WorktreeSetup {
        phase: "done".into(),
        branch: thread.branch.clone(),
        base_ref: Some("main".into()),
        worktree_path: Some(path),
        stages: stages.map(stage).into(),
        setup_script_name: name,
        setup_script_command: has_script.then(|| script.to_string()),
        error: None,
        started_at_ms: None,
        ended_at_ms: None,
        headline: String::new(),
        summary: None,
        setup_script_running: false,
    };
    Some(setup.titled())
}
