//! What the user opened or closed, kept out of the rows (`WorkFoldExpansion.swift`, `PlanFolds`,
//! `TimelineExpandedMessages`): a row is made again at each step of a turn.

use std::collections::{HashMap, HashSet};
use std::sync::{Mutex, PoisonError};

#[derive(Default)]
struct Open {
    work: HashMap<String, bool>,
    plans: HashMap<String, bool>,
    messages: HashSet<String>,
    /// Counts the changes.
    version: u64,
}

/// Shared by the timelines of an app, for the time it runs. Call `TimelineModel.update` after a
/// change.
#[derive(Default, uniffi::Object)]
pub struct TimelineFolds {
    open: Mutex<Open>,
}

#[uniffi::export]
impl TimelineFolds {
    #[uniffi::constructor]
    pub fn new() -> Self {
        Self::default()
    }

    /// Opens or closes a "Worked for" fold. While its turn runs, the choice follows the run: the
    /// first item of the fold can change.
    pub fn set_work_open(&self, run_id: String, first_item_id: String, running: bool, open: bool) {
        self.change(|o| {
            if running {
                o.work.insert(live_key(&run_id), open);
            }
            o.work.insert(work_key(&run_id, &first_item_id), open);
        });
    }

    /// Folds or opens a plan, by `TimelinePlan.plan_id`.
    pub fn set_plan_open(&self, plan_id: String, open: bool) {
        self.change(|o| {
            o.plans.insert(plan_id, open);
        });
    }

    /// "Show full message" and "Show less".
    pub fn set_message_open(&self, item_id: String, open: bool) {
        self.change(|o| {
            if open {
                o.messages.insert(item_id);
            } else {
                o.messages.remove(&item_id);
            }
        });
    }
}

fn work_key(run_id: &str, first_item_id: &str) -> String {
    format!("{run_id}_{first_item_id}")
}

fn live_key(run_id: &str) -> String {
    format!("live_{run_id}")
}

impl TimelineFolds {
    fn with<T>(&self, f: impl FnOnce(&mut Open) -> T) -> T {
        f(&mut self.open.lock().unwrap_or_else(PoisonError::into_inner))
    }

    fn change(&self, f: impl FnOnce(&mut Open)) {
        self.with(|o| {
            o.version += 1;
            f(o);
        });
    }

    pub(crate) fn version(&self) -> u64 {
        self.with(|o| o.version)
    }

    pub(crate) fn is_work_open(&self, run_id: &str, first_item_id: &str, running: bool) -> bool {
        self.with(|o| {
            let own = o.work.get(&work_key(run_id, first_item_id));
            let live = || o.work.get(&live_key(run_id)).filter(|_| running);
            own.or_else(live).copied().unwrap_or(false)
        })
    }

    pub(crate) fn plan_open(&self, plan_id: &str) -> Option<bool> {
        self.with(|o| o.plans.get(plan_id).copied())
    }

    pub(crate) fn is_message_open(&self, item_id: &str) -> bool {
        self.with(|o| o.messages.contains(item_id))
    }
}
