//! A message typed during a running turn: the machine steers or queues it and says why
//! (`FollowUpRouting.swift`).

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, MutexGuard};

use serde::{Deserialize, Deserializer};

use crate::logic::swift;

fn or_default<'de, D: Deserializer<'de>, T: Default + Deserialize<'de>>(
    d: D,
) -> Result<T, D::Error> {
    Ok(Option::deserialize(d)?.unwrap_or_default())
}

fn user() -> String {
    "user".into()
}

fn decided_by<'de, D: Deserializer<'de>>(d: D) -> Result<String, D::Error> {
    Ok(Option::deserialize(d)?.unwrap_or_else(user))
}

/// One routed message.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct FollowUpRecord {
    pub client_msg_id: String,
    /// `steer` or `queue`.
    pub mode: String,
    /// `rule`, `model`, `fallback` or `user`.
    #[serde(default = "user", deserialize_with = "decided_by")]
    pub decided_by: String,
    #[serde(default, deserialize_with = "or_default")]
    pub reason: String,
    #[serde(default, deserialize_with = "or_default")]
    pub text: String,
    #[serde(default, deserialize_with = "or_default")]
    pub at_ms: i64,
    #[serde(default, deserialize_with = "or_default")]
    pub also_queued: bool,
    /// The message started a turn: it has no label.
    #[serde(default, deserialize_with = "or_default")]
    pub started_turn: bool,
}

impl FollowUpRecord {
    fn is_steer(&self) -> bool {
        self.mode == "steer"
    }
}

/// The answer of `/api/threads/{id}/followup` or `/followups/{msg}/switch`.
#[uniffi::export]
pub fn follow_up_record(body: String) -> Option<FollowUpRecord> {
    serde_json::from_str(&body).ok()
}

/// The small label of a routed message.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FollowUpLabel {
    /// `Steered` or `Queued`.
    pub label: String,
    /// `Steered: about the running task`.
    pub help: String,
    /// Id for the one-tap switch.
    pub client_msg_id: String,
    /// A copy of a steered message also runs after the turn: the switch is no longer offered.
    pub also_queued: bool,
}

fn label(r: &FollowUpRecord) -> FollowUpLabel {
    let label = if r.is_steer() { "Steered" } else { "Queued" };
    FollowUpLabel {
        label: label.into(),
        help: format!("{label}: {}", r.reason),
        client_msg_id: r.client_msg_id.clone(),
        also_queued: r.also_queued,
    }
}

#[derive(Default)]
struct Labels {
    threads: HashMap<String, Vec<FollowUpRecord>>,
    loaded: HashSet<String>,
}

/// The recent decisions per thread, read by the rows of the timeline. One for the app.
#[derive(Default, uniffi::Object)]
pub struct FollowUpLabels {
    inner: Mutex<Labels>,
}

impl FollowUpLabels {
    fn inner(&self) -> MutexGuard<'_, Labels> {
        self.inner.lock().unwrap_or_else(|p| p.into_inner())
    }

    fn newest(
        &self,
        thread: &str,
        test: impl Fn(&FollowUpRecord) -> bool,
    ) -> Option<FollowUpLabel> {
        let inner = self.inner();
        inner
            .threads
            .get(thread)?
            .iter()
            .rev()
            .find(|r| test(r))
            .map(label)
    }
}

#[uniffi::export]
impl FollowUpLabels {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Default::default()
    }

    /// `true` the first time a thread opens this session: read `/api/threads/{id}/followups`, so
    /// that the sends of other devices show too.
    pub fn should_load(&self, thread_id: String) -> bool {
        self.inner().loaded.insert(thread_id)
    }

    /// The answer (200) of `/api/threads/{id}/followups`. An unreadable one changes nothing.
    pub fn set(&self, thread_id: String, body: String) {
        if let Ok(list) = serde_json::from_str(&body) {
            self.inner().threads.insert(thread_id, list);
        }
    }

    /// The decision for a message just sent or switched.
    pub fn upsert(&self, thread_id: String, record: FollowUpRecord) {
        let mut inner = self.inner();
        let list = inner.threads.entry(thread_id).or_default();
        list.retain(|r| r.client_msg_id != record.client_msg_id);
        list.push(record);
    }

    /// The label of a steer row, found by its text (the row carries no id): the newest one.
    pub fn steer(&self, thread_id: String, text: String) -> Option<FollowUpLabel> {
        let text = swift::trim(&text);
        self.newest(&thread_id, |r| r.is_steer() && swift::trim(&r.text) == text)
    }

    /// The label of a queued message: its run id is the id of the record.
    pub fn queued(&self, thread_id: String, run_id: String) -> Option<FollowUpLabel> {
        self.newest(&thread_id, |r| !r.is_steer() && r.client_msg_id == run_id)
    }
}

/// Body of the banner "Couldn't switch the message"; `None` when the switch was taken.
#[uniffi::export]
pub fn follow_up_switch_failure(status: u16, body: String) -> Option<String> {
    if (200..300).contains(&status) && follow_up_record(body.clone()).is_some() {
        return None;
    }
    Some(if body.is_empty() {
        "The daemon did not answer.".into()
    } else {
        body
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_daemon_record_decodes_with_its_reason() {
        let r = follow_up_record(r#"{"client_msg_id":"fu_1","mode":"steer","decided_by":"rule","reason":"about the running task","text":"no, the other file","at_ms":5}"#.into()).unwrap();
        assert_eq!(label(&r).help, "Steered: about the running task");
        assert!(!r.also_queued && !r.started_turn);
        let r =
            follow_up_record(r#"{"client_msg_id":"x","mode":"queue","decided_by":null}"#.into())
                .unwrap();
        assert_eq!((r.decided_by.as_str(), r.reason.as_str()), ("user", ""));
    }

    fn record(id: &str, mode: &str, reason: &str, text: &str) -> String {
        format!(r#"{{"client_msg_id":"{id}","mode":"{mode}","reason":"{reason}","text":"{text}"}}"#)
    }

    #[test]
    fn the_label_finds_the_newest_steer_by_text_and_a_queued_message_by_run_id() {
        let l = FollowUpLabels::new();
        assert!(l.should_load("t1".into()) && !l.should_load("t1".into()));
        let list = [
            record("a", "steer", "x", "also this"),
            record("b", "queue", "y", "new idea"),
        ];
        l.set("t1".into(), format!("[{}]", list.join(",")));
        l.set("t1".into(), "broken".into());
        let c = follow_up_record(record("c", "steer", "you chose", "also this")).unwrap();
        l.upsert("t1".into(), c);
        let steer = |t: &str, text: &str| l.steer(t.into(), text.into()).map(|x| x.client_msg_id);
        assert_eq!(steer("t1", " also this\n").as_deref(), Some("c"));
        assert_eq!(steer("t1", "new idea"), None);
        assert_eq!(l.queued("t1".into(), "b".into()).unwrap().help, "Queued: y");
        assert_eq!(steer("t2", "also this"), None);
    }

    /// Written from `switchFollowUp`.
    #[test]
    fn a_refused_switch_says_why() {
        let f = |s, b: &str| follow_up_switch_failure(s, b.into());
        assert_eq!(f(200, &record("a", "steer", "", "")), None);
        assert_eq!(f(0, "").as_deref(), Some("The daemon did not answer."));
        assert_eq!(f(409, "Too late").as_deref(), Some("Too late"));
    }
}
