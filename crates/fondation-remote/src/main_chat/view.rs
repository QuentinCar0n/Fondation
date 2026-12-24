//! The live view of every chat, and the states worth an entry, both read from the orchestrator
//! state. No model, no store read, no clock: the caller gives the time.

use std::collections::{BTreeMap, HashMap, hash_map::DefaultHasher};
use std::hash::{Hash, Hasher};

use fondation_orchestrator::{OrchestratorState, current_run_id, thread_is_working};
use fondation_protocol::main_chat::{
    ChatDecision, MAIN_CHAT_ID, MAIN_CHAT_STARTED_ORIGIN, chat_event,
};
use fondation_protocol::{RunState, SECRET_APPROVAL_PREFIX, ThreadSummary, TurnItem, TurnItemKind};
use serde::{Deserialize, Serialize};

/// A finished chat stays in the view this long.
const FINISHED_WINDOW_MS: i64 = 24 * 60 * 60 * 1000;
/// A failed chat nobody settled stays longer.
const FAILED_WINDOW_MS: i64 = 7 * FINISHED_WINDOW_MS;
const QUESTION_MAX: usize = 300;
const OPTION_MAX: usize = 120;
const OPTIONS_MAX: usize = 12;
const DETAIL_MAX: usize = 240;

/// `state` of a [`ChatRow`], in the order the view lists them.
pub const STATES: [&str; 6] = [
    "waiting", "blocked", "failed", "running", "queued", "finished",
];

/// When the last turn of a chat ended, noted by the watcher (a thread row has no such date).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Ended {
    pub run_id: String,
    pub at_ms: i64,
}

/// One chat of the view.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize)]
pub struct ChatRow {
    pub thread_id: String,
    pub title: String,
    pub project_id: String,
    pub project_name: String,
    /// One of [`STATES`].
    pub state: &'static str,
    pub since_ms: i64,
    /// What it waits for, oldest first (`waiting` only).
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub waits_for: Vec<Decision>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reset_at_ms: Option<i64>,
    /// The chat that started it, for a sub-agent or a side chat.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub parent_thread_id: Option<String>,
    pub started_by_main_chat: bool,
    pub queued_messages: u32,
}

/// [`ChatDecision`], hashable for the view's revision.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(transparent)]
pub struct Decision(pub ChatDecision);

impl Hash for Decision {
    fn hash<H: Hasher>(&self, h: &mut H) {
        (&self.0.request_id, &self.0.question, &self.0.options).hash(h);
    }
}

/// The view sent to the apps and to the main chat's agent.
#[derive(Debug, Clone, Serialize)]
pub struct Overview {
    pub at_ms: i64,
    /// Changes when a row changes, never with the time alone.
    pub rev: String,
    /// Chats per state, those left out of `chats` included.
    pub counts: BTreeMap<&'static str, usize>,
    pub chats: Vec<ChatRow>,
    /// Chats left out by the limit.
    pub more: usize,
}

/// Which chats of the view the caller wants.
#[derive(Debug, Default)]
pub struct Filter<'a> {
    pub state: Option<&'a str>,
    pub project_id: Option<&'a str>,
    pub limit: usize,
}

/// `text` on one line, at most `max` characters.
pub fn one_line(text: &str, max: usize) -> String {
    let mut out = String::new();
    let mut n = 0;
    for word in text.split_whitespace() {
        for c in (n > 0).then_some(' ').into_iter().chain(word.chars()) {
            if n == max {
                out.truncate(out.trim_end().len());
                out.push('…');
                return out;
            }
            out.push(c);
            n += 1;
        }
    }
    out
}

/// A fork names its source as parent and is a chat of its own.
fn is_fork(t: &ThreadSummary) -> bool {
    t.link_origin.as_deref() == Some("fork")
}

/// The main chat itself, or a chat below it: they never appear and never cause an entry.
pub fn is_own(state: &OrchestratorState, t: &ThreadSummary) -> bool {
    let mut at = Some(t);
    for _ in 0..64 {
        match at {
            Some(t) if t.id == MAIN_CHAT_ID => return true,
            Some(t) if !is_fork(t) => {
                at = t
                    .parent_thread_id
                    .as_ref()
                    .and_then(|p| state.threads.get(p));
            }
            _ => return false,
        }
    }
    false
}

/// A chat another chat runs: its parent gets its result (#12).
fn is_child(t: &ThreadSummary) -> bool {
    t.parent_thread_id.is_some() && !t.is_side_chat && !is_fork(t)
}

/// The exact decision of an open request or an unanswered plan.
pub fn decision_of(item: &TurnItem) -> Option<ChatDecision> {
    let mut d = ChatDecision {
        question_count: 1,
        ..Default::default()
    };
    match &item.kind {
        TurnItemKind::ApprovalRequest {
            request_id,
            title,
            command,
            ..
        } => {
            d.kind = "approval".into();
            d.request_id = request_id.clone();
            d.question = one_line(title, QUESTION_MAX);
            d.command = command
                .as_deref()
                .filter(|c| !c.trim().is_empty())
                .map(|c| one_line(c, QUESTION_MAX));
            d.options = vec!["Approve once".into(), "Approve for this session".into()];
            if request_id.starts_with(SECRET_APPROVAL_PREFIX) {
                d.options.push("Always approve".into());
            }
            d.options.push("Decline".into());
        }
        TurnItemKind::UserInputRequest {
            request_id,
            prompt,
            options,
            questions,
            ..
        } => {
            d.kind = "user_input".into();
            d.request_id = request_id.clone();
            let cut = |o: &String| one_line(o, OPTION_MAX);
            match questions.first() {
                Some(q) => {
                    d.question = one_line(&q.question, QUESTION_MAX);
                    d.options = q
                        .options
                        .iter()
                        .map(|o| cut(&o.label))
                        .take(OPTIONS_MAX)
                        .collect();
                    d.question_count = questions.len() as u32;
                }
                None => {
                    d.question = one_line(prompt, QUESTION_MAX);
                    d.options = options.iter().map(cut).take(OPTIONS_MAX).collect();
                }
            }
        }
        TurnItemKind::SecretRequest {
            request_id, label, ..
        } => {
            d.kind = "secret".into();
            d.request_id = request_id.clone();
            d.question = one_line(label, QUESTION_MAX);
        }
        TurnItemKind::FeedbackRequest {
            request_id, prompt, ..
        } => {
            d.kind = "feedback".into();
            d.request_id = request_id.clone();
            d.question = one_line(prompt, QUESTION_MAX);
        }
        TurnItemKind::LinkRequest {
            request_id, hint, ..
        } => {
            d.kind = "link".into();
            d.request_id = request_id.clone();
            d.question = one_line(hint, QUESTION_MAX);
        }
        TurnItemKind::HandoffRequest {
            request_id,
            target_env_id,
            ..
        } => {
            d.kind = "handoff".into();
            d.request_id = request_id.clone();
            d.question = one_line(target_env_id, QUESTION_MAX);
        }
        TurnItemKind::ProposedPlan { title, .. } => {
            d.kind = "plan".into();
            d.request_id = item.id.clone();
            d.question = one_line(title, QUESTION_MAX);
            d.options = vec!["Approve".into(), "Decline".into()];
        }
        _ => return None,
    }
    Some(d)
}

/// What each chat waits for, oldest first. One pass over the open requests and the plans.
fn decisions(state: &OrchestratorState) -> HashMap<&str, Vec<(&TurnItem, ChatDecision)>> {
    let plans = state.plan_items.values().filter(|i| {
        matches!(&i.kind, TurnItemKind::ProposedPlan { approved: None, .. })
            // A plan of an earlier turn was answered by going on. One of a stopped turn or of a
            // settled chat waits for nobody.
            && state.threads.get(&i.thread_id).is_some_and(|t| {
                matches!(t.run_state, RunState::Completed { .. })
                    && t.settled_at_ms.is_none()
                    && t.queued_turns == 0
                    && current_run_id(&t.run_state) == Some(i.run_id.as_str())
            })
    });
    let mut out: HashMap<&str, Vec<(&TurnItem, ChatDecision)>> = HashMap::new();
    for item in state.open_requests.values().chain(plans) {
        if let Some(d) = decision_of(item) {
            out.entry(&item.thread_id).or_default().push((item, d));
        }
    }
    for list in out.values_mut() {
        list.sort_by(|a, b| (a.0.created_at_ms, &a.0.id).cmp(&(b.0.created_at_ms, &b.0.id)));
    }
    out
}

fn started_at(s: &RunState) -> Option<i64> {
    match s {
        RunState::Starting { started_at_ms, .. }
        | RunState::Running { started_at_ms, .. }
        | RunState::AwaitingInput { started_at_ms, .. }
        | RunState::Compacting { started_at_ms, .. }
        | RunState::AwaitingCheckpoint { started_at_ms, .. } => Some(*started_at_ms),
        _ => None,
    }
}

/// Every running, waiting, blocked, failed and recently finished chat of every project.
pub fn overview(
    state: &OrchestratorState,
    ended: &BTreeMap<String, Ended>,
    now_ms: i64,
    filter: &Filter<'_>,
) -> Overview {
    let waits = decisions(state);
    let mut rows: Vec<ChatRow> = Vec::new();
    for t in state.threads.values() {
        if t.archived_at_ms.is_some() || filter.project_id.is_some_and(|p| p != t.project_id) {
            continue;
        }
        let wait = waits.get(t.id.as_str());
        let end = || {
            ended
                .get(&t.id)
                .filter(|e| current_run_id(&t.run_state) == Some(e.run_id.as_str()))
                .map_or(t.updated_at_ms, |e| e.at_ms)
        };
        let recent = |at: i64, window: i64| t.settled_at_ms.is_none() && now_ms - at <= window;
        let mut detail = None;
        let mut reset_at_ms = None;
        let (name, since_ms) = match (&t.run_state, wait) {
            (_, Some(w)) => ("waiting", w[0].0.created_at_ms),
            (RunState::AwaitingInput { .. }, None) => ("waiting", t.updated_at_ms),
            (RunState::PausedUsageLimit { reset_at_ms: r, .. }, _) => {
                reset_at_ms = Some(*r);
                ("blocked", t.updated_at_ms)
            }
            (RunState::Failed { message, .. }, _) if recent(end(), FAILED_WINDOW_MS) => {
                detail = Some(one_line(message, DETAIL_MAX)).filter(|m| !m.is_empty());
                ("failed", end())
            }
            (s, _) if thread_is_working(s) => ("running", started_at(s).unwrap_or(t.updated_at_ms)),
            (_, _) if t.queued_turns > 0 => ("queued", t.updated_at_ms),
            (RunState::Completed { .. }, _) if recent(end(), FINISHED_WINDOW_MS) => {
                ("finished", end())
            }
            _ => continue,
        };
        if is_own(state, t) {
            continue;
        }
        rows.push(ChatRow {
            thread_id: t.id.clone(),
            title: one_line(&t.title, OPTION_MAX),
            project_id: t.project_id.clone(),
            project_name: project_name(state, &t.project_id),
            state: name,
            since_ms,
            waits_for: wait
                .map(|w| w.iter().map(|(_, d)| Decision(d.clone())).collect())
                .unwrap_or_default(),
            detail,
            reset_at_ms,
            parent_thread_id: t.parent_thread_id.clone(),
            started_by_main_chat: t.link_origin.as_deref() == Some(MAIN_CHAT_STARTED_ORIGIN),
            queued_messages: t.queued_turns,
        });
    }
    let mut counts: BTreeMap<&'static str, usize> = STATES.iter().map(|s| (*s, 0)).collect();
    for r in &rows {
        *counts.entry(r.state).or_default() += 1;
    }
    if let Some(s) = filter.state {
        rows.retain(|r| r.state == s);
    }
    let rank = |r: &ChatRow| STATES.iter().position(|s| *s == r.state);
    // What needs the person first; the longest wait first, the latest end first.
    rows.sort_by(|a, b| {
        rank(a).cmp(&rank(b)).then_with(|| {
            let by_age = a.since_ms.cmp(&b.since_ms);
            let by_age = if a.state == "waiting" {
                by_age
            } else {
                by_age.reverse()
            };
            by_age.then_with(|| a.thread_id.cmp(&b.thread_id))
        })
    });
    let mut h = DefaultHasher::new();
    rows.hash(&mut h);
    let more = rows.len().saturating_sub(filter.limit);
    rows.truncate(filter.limit);
    Overview {
        at_ms: now_ms,
        rev: format!("{:016x}", h.finish()),
        counts,
        chats: rows,
        more,
    }
}

pub fn project_name(state: &OrchestratorState, id: &str) -> String {
    state
        .projects
        .get(id)
        .map(|p| one_line(&p.name, OPTION_MAX))
        .unwrap_or_default()
}

/// A state of a chat worth an entry in the main chat.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Signal {
    /// One per state: the request, the paused run, or the ended run.
    pub key: String,
    pub thread_id: String,
    pub run_id: String,
    pub event: &'static str,
    pub decision: Option<ChatDecision>,
    pub detail: Option<String>,
    pub reset_at_ms: Option<i64>,
    /// The turn is over: this state cannot be cleared, only replaced by a new turn.
    pub ends: bool,
}

/// The states of every chat that call for an entry now. `quiet_end` names the chats whose
/// finished turns are routine (a bot's home chat).
pub fn signals(
    state: &OrchestratorState,
    quiet_end: impl Fn(&ThreadSummary) -> bool,
) -> Vec<Signal> {
    let mut waits = decisions(state);
    let mut out = Vec::new();
    for t in state.threads.values() {
        let list = waits.remove(t.id.as_str()).unwrap_or_default();
        let run_id = current_run_id(&t.run_state).unwrap_or_default().to_string();
        let base = Signal {
            key: format!("end:{run_id}"),
            thread_id: t.id.clone(),
            run_id,
            event: chat_event::FINISHED,
            decision: None,
            detail: None,
            reset_at_ms: None,
            ends: true,
        };
        let mut found: Vec<Signal> = list
            .into_iter()
            .map(|(item, d)| Signal {
                key: if d.kind == "plan" {
                    format!("plan:{}", item.id)
                } else {
                    format!("req:{}", d.request_id)
                },
                run_id: item.run_id.clone(),
                event: chat_event::NEEDS_DECISION,
                decision: Some(d),
                ends: false,
                ..base.clone()
            })
            .collect();
        match &t.run_state {
            // A request the state keeps no card of (link, handoff): the watcher reads its row.
            RunState::AwaitingInput { request_id, .. } if found.is_empty() => found.push(Signal {
                key: format!("req:{request_id}"),
                event: chat_event::NEEDS_DECISION,
                decision: Some(ChatDecision {
                    kind: t.pending_request_kind.clone().unwrap_or_default(),
                    request_id: request_id.clone(),
                    question_count: 1,
                    ..Default::default()
                }),
                ends: false,
                ..base
            }),
            RunState::PausedUsageLimit {
                run_id,
                reset_at_ms,
                ..
            } => found.push(Signal {
                key: format!("paused:{run_id}"),
                event: chat_event::BLOCKED,
                detail: Some("Usage limit reached".into()),
                reset_at_ms: Some(*reset_at_ms),
                ends: false,
                ..base
            }),
            _ if is_child(t) => {}
            RunState::Failed { message, .. } => found.push(Signal {
                event: chat_event::FAILED,
                detail: Some(one_line(message, DETAIL_MAX)).filter(|m| !m.is_empty()),
                ..base
            }),
            // Another turn is about to start, or a plan of this turn already asks.
            RunState::Completed { .. } if t.queued_turns > 0 || !found.is_empty() => {}
            RunState::Completed { .. } if t.request_expired => found.push(Signal {
                event: chat_event::BLOCKED,
                detail: Some("A request ended with no answer".into()),
                ..base
            }),
            RunState::Completed { .. } if !quiet_end(t) => found.push(base),
            _ => {}
        }
        if found.is_empty() || t.archived_at_ms.is_some() || is_own(state, t) {
            continue;
        }
        out.append(&mut found);
    }
    out
}
