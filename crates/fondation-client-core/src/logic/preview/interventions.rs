//! A page that needs the user, a captcha or a password: the notices (`BrowserInterventionNotifier`).
//! Watch `GET /api/preview-stream/interventions` with a [`LongPoll`] of 4 s.
//!
//! [`LongPoll`]: crate::logic::network::long_poll::LongPoll

use std::collections::{HashMap, HashSet};
use std::sync::Mutex;

use serde_json::Value;

use crate::client::lock;
use crate::logic::fields::Fields;

/// A notification to post.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BrowserNeedsYou {
    /// Id of the notification.
    pub id: String,
    pub title: String,
    pub body: String,
    pub thread_id: String,
    pub tab_id: String,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct BrowserNeeds {
    /// Requests that still wait, for a badge.
    pub pending: Vec<String>,
    pub notices: Vec<BrowserNeedsYou>,
}

#[derive(Default)]
struct Seen {
    ids: HashSet<String>,
    started: bool,
}

/// One per machine: make another one when the machine changes.
#[derive(Default, uniffi::Object)]
pub struct BrowserInterventions {
    inner: Mutex<Seen>,
}

#[uniffi::export]
impl BrowserInterventions {
    #[uniffi::constructor]
    pub fn new() -> Self {
        Self::default()
    }

    /// A new list. The first one is not announced. `titles`: of the active threads, by id. `None`:
    /// not a list.
    pub fn apply(&self, json: String, titles: HashMap<String, String>) -> Option<BrowserNeeds> {
        let list = match serde_json::from_str(&json) {
            Ok(Value::Array(list)) => list,
            _ => return None,
        };
        let items: Vec<Fields> = list.iter().map(Fields::of).collect::<Option<_>>()?;
        let mut seen = lock(&self.inner);
        let quiet = !std::mem::replace(&mut seen.started, true);
        let mut out = BrowserNeeds::default();
        for f in items {
            let Some(id) = f.text("request_id") else {
                continue;
            };
            out.pending.push(id.clone());
            if !seen.ids.insert(id.clone()) || quiet {
                continue;
            }
            let thread_id = f.text("thread_id").unwrap_or_default();
            let reasons = f.texts("reasons").unwrap_or_default();
            let reasons: Vec<_> = reasons
                .iter()
                .map(|r| match r.as_str() {
                    "two_factor" => "verification code",
                    other => other,
                })
                .collect();
            let title = titles.get(&thread_id).cloned().unwrap_or_default();
            let parts = [title, reasons.join(", ")];
            out.notices.push(BrowserNeedsYou {
                id: format!("browser.{id}"),
                title: "A website needs you".into(),
                body: parts
                    .into_iter()
                    .filter(|p| !p.is_empty())
                    .collect::<Vec<_>>()
                    .join(" · "),
                thread_id,
                tab_id: f.text("tab_id").unwrap_or_default(),
            });
        }
        Some(out)
    }
}

/// Written from `BrowserInterventionNotifier`.
#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_request_is_announced_once_and_never_at_the_start() {
        let n = BrowserInterventions::new();
        let titles = || HashMap::from([("t1".to_string(), "Book a train".to_string())]);
        let item = |id: &str, t: &str| {
            format!(
                r#"{{"request_id":"{id}","thread_id":"{t}","tab_id":"b","reasons":["captcha","two_factor"]}}"#
            )
        };
        let first = n.apply(format!("[{}]", item("a", "t1")), titles()).unwrap();
        assert_eq!((first.pending.len(), first.notices.len()), (1, 0));
        let list = format!(
            "[{},{},{}]",
            item("a", "t1"),
            item("b", "t1"),
            item("c", "?")
        );
        let next = n.apply(list.clone(), titles()).unwrap();
        assert_eq!(next.pending, ["a", "b", "c"]);
        assert_eq!(next.notices[0].id, "browser.b");
        assert_eq!(
            next.notices[0].body,
            "Book a train · captcha, verification code"
        );
        assert_eq!(next.notices[1].body, "captcha, verification code");
        assert!(n.apply(list, titles()).unwrap().notices.is_empty());
        assert_eq!(n.apply("{}".into(), titles()), None);
    }
}
