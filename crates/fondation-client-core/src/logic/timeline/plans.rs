//! The agent's plan in the thread (`PlanCard.swift`, `TimelinePlanRows`): one per turn, out of the
//! fold, and an open one follows the next message while the agent works.

use std::collections::HashMap;
use std::sync::Arc;

use super::item::{Item, Todo, Type};

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum PlanStepState {
    Pending,
    Active,
    Done,
}

/// Where a plan row stands.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum PlanPlace {
    /// The plan of the running turn.
    Live,
    /// A plan of a turn that is over: nothing turns.
    Still,
    /// "Plan from before your last message", in the running turn.
    Carried,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PlanStep {
    pub title: String,
    pub state: PlanStepState,
    /// "In progress", "Paused", "Done" or "To do".
    pub spoken: String,
}

/// The plan of a `todo_list` item.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TimelinePlan {
    /// The same wherever the row is: the key of its fold.
    pub plan_id: String,
    pub steps: Vec<PlanStep>,
    pub place: PlanPlace,
    pub done: u32,
    /// Number, from 1, of the step at hand: the running one, else the next to do. None when all is
    /// done.
    pub current: Option<u32>,
    pub current_title: Option<String>,
    /// "1 of 5", then "All done".
    pub count: String,
    /// None: the user did not choose (open on a computer or a tablet, closed on a phone).
    pub open: Option<bool>,
}

const CARRIED: &str = "plan_carried_";
const MOVED: &str = "plan_moved_";

/// State from the status of any provider.
pub(crate) fn step_state(status: &str) -> PlanStepState {
    match status.to_lowercase().replace('-', "_").as_str() {
        "in_progress" | "inprogress" | "active" | "running" | "doing" | "started" => {
            PlanStepState::Active
        }
        "done" | "completed" | "complete" | "finished" | "success" | "succeeded" => {
            PlanStepState::Done
        }
        _ => PlanStepState::Pending,
    }
}

pub(crate) fn plan(item: &Item, working_run: Option<&str>, open: Option<bool>) -> TimelinePlan {
    let place = place(item, working_run);
    let entries = item.kind.items.as_deref().unwrap_or(&[]);
    let step = |t: &Todo| {
        let state = step_state(&t.status);
        PlanStep {
            title: t.title.clone(),
            state,
            spoken: match state {
                PlanStepState::Active if place == PlanPlace::Live => "In progress",
                PlanStepState::Active => "Paused",
                PlanStepState::Done => "Done",
                PlanStepState::Pending => "To do",
            }
            .into(),
        }
    };
    let steps: Vec<PlanStep> = entries.iter().map(step).collect();
    let first = |state| steps.iter().position(|s| s.state == state);
    let current = first(PlanStepState::Active).or_else(|| first(PlanStepState::Pending));
    let done = steps
        .iter()
        .filter(|s| s.state == PlanStepState::Done)
        .count();
    TimelinePlan {
        plan_id: source_id(&item.id).to_string(),
        place,
        done: done as u32,
        current: current.map(|i| i as u32 + 1),
        current_title: current.map(|i| steps[i].title.clone()),
        count: match current {
            Some(_) => format!("{done} of {}", steps.len()),
            None => "All done".into(),
        },
        open,
        steps,
    }
}

/// Id of the plan itself.
pub(crate) fn source_id(id: &str) -> &str {
    id.strip_prefix(CARRIED)
        .or_else(|| id.strip_prefix(MOVED))
        .unwrap_or(id)
}

pub(crate) fn place(item: &Item, working_run: Option<&str>) -> PlanPlace {
    if item.id.starts_with(CARRIED) {
        PlanPlace::Carried
    } else if working_run == Some(item.run_id.as_str()) {
        PlanPlace::Live
    } else {
        PlanPlace::Still
    }
}

/// `arranged`: the latest plan of each turn, no empty plan, and the open plan the last message left
/// above it moved to the running turn.
pub(crate) fn arrange(items: &mut Vec<Arc<Item>>, working_run: Option<&str>) {
    let is_plan = |i: &Item| i.is(Type::TodoList);
    let is_empty = |i: &Item| is_plan(i) && i.kind.items.as_ref().is_none_or(Vec::is_empty);
    if !items.iter().any(|i| is_plan(i)) {
        return;
    }
    latest_per_run(items);
    if let Some(run) = working_run {
        follow_last_message(items, run);
    }
    // An emptied plan leaves last: while it is there, the plan it replaced is not carried over.
    items.retain(|i| !is_empty(i));
}

pub(crate) fn latest_per_run(items: &mut Vec<Arc<Item>>) {
    let mut last: HashMap<String, usize> = HashMap::new();
    for (at, i) in items
        .iter()
        .enumerate()
        .filter(|(_, i)| i.is(Type::TodoList))
    {
        last.insert(i.run_id.clone(), at);
    }
    let mut at = 0;
    items.retain(|i| {
        at += 1;
        !i.is(Type::TodoList) || last.get(&i.run_id) == Some(&(at - 1))
    });
}

fn follow_last_message(items: &mut Vec<Arc<Item>>, run: &str) {
    let is_message = |i: &Arc<Item>| i.is(Type::UserMessage);
    let is_plan = |i: &Arc<Item>| i.is(Type::TodoList);
    let Some(sent) = items.iter().rposition(is_message) else {
        return;
    };
    let Some(at) = items[..sent].iter().rposition(is_plan) else {
        return;
    };
    if items[sent..].iter().any(is_plan) {
        return;
    }
    let (plan, message) = (&items[at], &items[sent]);
    // Only the plan of this turn or of the one just before: an agent that worked a whole turn
    // without its plan has left it.
    let start = items.iter().position(|i| i.run_id == run).unwrap_or(sent);
    let before = items[..start].iter().rfind(|i| is_message(i));
    let of_turn = plan.run_id == run || before.is_some_and(|m| m.run_id == plan.run_id);
    let steps = plan.kind.items.as_deref().unwrap_or(&[]);
    if !of_turn
        || steps
            .iter()
            .all(|s| step_state(&s.status) == PlanStepState::Done)
    {
        return;
    }
    // Worked on since a message sent during the turn: still the live plan.
    let live = plan.run_id == run && plan.updated_at_ms > message.created_at_ms;
    let moved = Item {
        id: format!("{}{}", if live { MOVED } else { CARRIED }, plan.id),
        run_id: run.to_string(),
        ordinal: items.last().map_or(plan.ordinal, |i| i.ordinal),
        created_at_ms: message.created_at_ms,
        ..Item::clone(plan)
    };
    items.remove(at);
    items.push(Arc::new(moved));
}
