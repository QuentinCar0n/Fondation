//! The automations of the attached machine, as the screens hold them (`AutomationsStore.swift`).

use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard};

use serde::Deserialize;
use serde_json::json;

use super::calls::{automation_error_text, post};
use super::format::moved;
use super::model::*;
use crate::logic::plan::{CallPlan, is_ok, segment};

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct AutomationsView {
    /// False until the first answer, and on a machine without automations: the section hides.
    pub available: bool,
    pub automations: Vec<Automation>,
    /// All of them are stopped.
    pub stopped: bool,
    pub needs_review: i64,
}

#[derive(Default)]
struct Book {
    epoch: u64,
    available: bool,
    automations: Vec<Automation>,
    stopped: bool,
    templates: Vec<AutomationTemplate>,
    details: HashMap<String, AutomationDetail>,
    runs: HashMap<String, Vec<AutomationRunRow>>,
    reports: HashMap<String, Vec<AutomationRunItem>>,
}

/// Give each answer of `automation_plan` to the function of its call, with the `epoch` read
/// before the call: the answer of a machine that was left is dropped. They say whether the
/// answer was taken; a failure changes nothing.
#[derive(Default, uniffi::Object)]
pub struct AutomationBook {
    inner: Mutex<Book>,
}

impl AutomationBook {
    fn lock(&self) -> MutexGuard<'_, Book> {
        self.inner.lock().unwrap_or_else(|p| p.into_inner())
    }

    fn take(&self, epoch: u64, f: impl FnOnce(&mut Book) -> Option<()>) -> bool {
        let mut b = self.lock();
        b.epoch == epoch && f(&mut b).is_some()
    }

    /// The queue of an automation in a new order, and the call that says so.
    fn order(&self, id: &str, order: impl FnOnce(Vec<String>) -> Vec<String>) -> Option<CallPlan> {
        let mut b = self.lock();
        let queue = &mut b.details.get_mut(id)?.queue;
        let keys = order(queue.iter().map(|q| q.key.clone()).collect());
        queue.sort_by_key(|q| keys.iter().position(|k| *k == q.key));
        Some(post(id, "queue/reorder").body(json!({ "order": keys })))
    }
}

#[uniffi::export]
impl AutomationBook {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::default()
    }

    pub fn epoch(&self) -> u64 {
        self.lock().epoch
    }

    /// Another machine.
    pub fn reset(&self) {
        let mut b = self.lock();
        *b = Book {
            epoch: b.epoch + 1,
            ..Default::default()
        };
    }

    pub fn view(&self) -> AutomationsView {
        let b = self.lock();
        AutomationsView {
            available: b.available,
            automations: b.automations.clone(),
            stopped: b.stopped,
            needs_review: b.automations.iter().map(|a| a.needs_review).sum(),
        }
    }

    pub fn templates(&self) -> Vec<AutomationTemplate> {
        self.lock().templates.clone()
    }

    pub fn detail(&self, id: String) -> Option<AutomationDetail> {
        self.lock().details.get(&id).cloned()
    }

    pub fn runs(&self, id: String) -> Vec<AutomationRunRow> {
        self.lock().runs.get(&id).cloned().unwrap_or_default()
    }

    /// The issues with a report.
    pub fn reports(&self, id: String) -> Vec<AutomationRunItem> {
        self.lock().reports.get(&id).cloned().unwrap_or_default()
    }

    pub fn read_all(&self, epoch: u64, status: u16, body: String) -> bool {
        #[derive(Deserialize)]
        struct Listed {
            automations: Vec<Automation>,
            stopped: Option<bool>,
        }
        self.take(epoch, |b| {
            if status == 404 {
                b.available = false;
                b.automations.clear();
                return None;
            }
            let list = is_ok(status).then(|| serde_json::from_str::<Listed>(&body).ok());
            let list = list.flatten()?;
            b.available = true;
            b.stopped = list.stopped.unwrap_or(false);
            b.automations = list.automations;
            b.automations.iter_mut().for_each(Automation::fill);
            Some(())
        })
    }

    pub fn read_templates(&self, epoch: u64, status: u16, body: String) -> bool {
        self.take(epoch, |b| {
            b.templates = is_ok(status).then(|| serde_json::from_str(&body).ok())??;
            Some(())
        })
    }

    pub fn read_detail(&self, epoch: u64, id: String, status: u16, body: String) -> bool {
        self.take(epoch, |b| {
            let Some(d) = is_ok(status)
                .then(|| AutomationDetail::read(&body))
                .flatten()
            else {
                if status == 404 {
                    b.details.remove(&id);
                }
                return None;
            };
            if let Some(a) = b.automations.iter_mut().find(|a| a.id == id) {
                *a = d.automation.clone();
            }
            b.stopped = d.stopped;
            b.details.insert(id, d);
            Some(())
        })
    }

    pub fn read_runs(&self, epoch: u64, id: String, status: u16, body: String) -> bool {
        self.take(epoch, |b| {
            let rows = is_ok(status).then(|| read_runs(&body))??;
            b.runs.insert(id, rows);
            Some(())
        })
    }

    pub fn read_reports(&self, epoch: u64, id: String, status: u16, body: String) -> bool {
        self.take(epoch, |b| {
            let mut items = is_ok(status).then(|| read_items(&body))??;
            items.retain(|i| i.has_report);
            b.reports.insert(id, items);
            Some(())
        })
    }

    /// The answer of `Create`: the new automation, in the list at once. None: say
    /// `automation_error_text`, or "Request failed" for an answer that cannot be read.
    pub fn created(&self, epoch: u64, status: u16, body: String) -> Option<Automation> {
        let a = is_ok(status).then(|| read_automation(&body))??;
        let mut b = self.lock();
        if b.epoch == epoch && b.automations.iter().all(|x| x.id != a.id) {
            b.automations.push(a.clone());
        }
        Some(a)
    }

    /// The answer of `Remove`: none when it is gone, else why not.
    pub fn removed(&self, epoch: u64, id: String, status: u16, body: String) -> Option<String> {
        if status != 404 && !is_ok(status) {
            return automation_error_text(status, body);
        }
        self.take(epoch, |b| {
            b.automations.retain(|a| a.id != id);
            b.details.remove(&id);
            Some(())
        });
        None
    }

    // These change the screen first. Send the call they give, then read the automation again,
    // whether it worked or not. None: nothing to change.

    /// Rows of the queue dragged from the places `from` to before the place `to`.
    pub fn reorder(&self, id: String, from: Vec<u32>, to: u32) -> Option<CallPlan> {
        self.order(&id, |keys| moved(&keys, &from, to))
    }

    pub fn move_to_front(&self, id: String, key: String) -> Option<CallPlan> {
        self.order(&id, |mut keys| {
            keys.retain(|k| *k != key);
            keys.insert(0, key);
            keys
        })
    }

    pub fn remove_from_queue(&self, id: String, key: String) -> CallPlan {
        if let Some(d) = self.lock().details.get_mut(&id) {
            d.queue.retain(|q| q.key != key);
        }
        post(&id, &format!("queue/{}/remove", segment(&key)))
    }

    pub fn dismiss_review(&self, id: String, item_id: String) -> CallPlan {
        if let Some(d) = self.lock().details.get_mut(&id) {
            d.review.retain(|r| r.id != item_id);
        }
        post(&id, &format!("review/{}/dismiss", segment(&item_id)))
    }
}
