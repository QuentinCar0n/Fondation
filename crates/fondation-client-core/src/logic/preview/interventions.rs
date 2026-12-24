//! A page that needs the user, a captcha or a password: the notices (`BrowserInterventionNotifier`).
//! Watch `GET /api/preview-stream/interventions` with a [`LongPoll`] of 4 s.
//!
//! [`LongPoll`]: crate::logic::network::long_poll::LongPoll

use std::collections::{HashMap, HashSet};
use std::sync::Mutex;

use serde_json::Value;

use crate::client::lock;
use crate::logic::fields::Fields;
use crate::logic::swift;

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

/// The card of a `browser_intervention` in the timeline.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BrowserInterventionCard {
    /// "This website needs you", then "Done, thank you".
    pub title: String,
    /// Title of the page, else its address.
    pub page: Option<String>,
    /// "Captcha", "Verification code (2FA)".
    pub reasons: Vec<String>,
    pub is_resolved: bool,
    /// "Take control" and "Hand back" act on this tab; none when it is over.
    pub tab_id: Option<String>,
}

/// `json`: the item (`timeline_item_json`). `None`: not such an item.
#[uniffi::export]
pub fn browser_intervention_card(json: String) -> Option<BrowserInterventionCard> {
    let o = swift::json_object(&json)?;
    let item = Fields(&o);
    let f = item.object("kind").unwrap_or(item);
    if f.text("type")? != "browser_intervention" {
        return None;
    }
    let is_resolved = f.text("status").as_deref() == Some("resolved");
    let filled = |key: &str| f.text(key).filter(|t| !t.is_empty());
    let label = |r: String| match r.as_str() {
        "captcha" => "Captcha".into(),
        "password" => "Password".into(),
        "two_factor" => "Verification code (2FA)".into(),
        "dialog" => "Dialog".into(),
        _ => r,
    };
    Some(BrowserInterventionCard {
        title: if is_resolved {
            "Done, thank you"
        } else {
            "This website needs you"
        }
        .into(),
        page: filled("title").or_else(|| filled("url")),
        reasons: f
            .texts("reasons")
            .unwrap_or_default()
            .into_iter()
            .map(label)
            .collect(),
        is_resolved,
        tab_id: filled("tab_id").filter(|_| !is_resolved),
    })
}

/// Written from `BrowserInterventionNotifier`.
#[cfg(test)]
mod tests {
    use super::*;

    /// Written from the card of the Swift timeline.
    #[test]
    fn a_card_says_what_the_page_wants() {
        let card = |status: &str, title: &str| {
            browser_intervention_card(format!(
                r#"{{"id":"i","kind":{{"type":"browser_intervention","status":"{status}","title":"{title}",
                "url":"https://a.b","tab_id":"t","reasons":["captcha","two_factor","other"]}}}}"#
            ))
            .unwrap()
        };
        let open = card("pending", "");
        assert_eq!(open.title, "This website needs you");
        assert_eq!(open.page.as_deref(), Some("https://a.b"));
        assert_eq!(
            open.reasons,
            ["Captcha", "Verification code (2FA)", "other"]
        );
        assert_eq!(open.tab_id.as_deref(), Some("t"));
        let done = card("resolved", "Log in");
        assert_eq!(
            (done.title.as_str(), done.tab_id),
            ("Done, thank you", None)
        );
        assert_eq!(done.page.as_deref(), Some("Log in"));
        let other = r#"{"type":"command"}"#;
        assert_eq!(browser_intervention_card(other.into()), None);
    }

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
