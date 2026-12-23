//! What a finished turn in a bot's home thread means (`BotProactiveNotice`,
//! `BotProactiveStore.shape`): a quiet check says nothing, a message on the bot's own initiative
//! notifies with its words, anything else is an ordinary turn.

use std::collections::HashSet;

use serde_json::Value;

use super::model::{NoticeCategory, NoticeDraft};
use crate::logic::swift;

/// Wait for the reply hook of the machine before the feed is read again (ms).
pub const PROACTIVE_DELAY_MS: u32 = 1_500;
/// An older item is never notified.
const RECENT_MS: i64 = 180_000;

/// What the last decision counted, kept by bot. Not the feed on screen: the Today tab may read it
/// between the end of the turn and the decision.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct ProactiveBase {
    pub notified: Vec<String>,
    pub quiet_count: i64,
    pub quiet_since: Option<i64>,
}

struct Item<'a> {
    id: &'a str,
    briefing: bool,
    title: &'a str,
    text: Option<&'a str>,
    at: i64,
}

fn proactive_items(feed: &Value) -> Vec<Item<'_>> {
    let s = |v: &'_ Value, k: &str| -> Option<String> { v.get(k)?.as_str().map(Into::into) };
    let done = feed.get("done").and_then(Value::as_array);
    done.into_iter()
        .flatten()
        .filter(|i| matches!(s(i, "kind").as_deref(), Some("proactive" | "briefing")))
        .filter_map(|i| {
            Some(Item {
                id: i.get("id")?.as_str()?,
                briefing: i.get("kind")?.as_str()? == "briefing",
                title: i.get("title")?.as_str()?,
                text: i.get("text").and_then(Value::as_str),
                at: i.get("at")?.as_i64()?,
            })
        })
        .collect()
}

fn quiet(feed: &Value) -> (i64, Option<i64>) {
    let n = |k: &str| {
        feed.pointer(&format!("/quietChecks/{k}"))
            .and_then(Value::as_i64)
    };
    (n("count").unwrap_or(0), n("since"))
}

/// The base of a feed (`GET /api/bots/{id}/today`): keep the one of the feed read last.
#[uniffi::export]
pub fn proactive_base(feed_json: String) -> ProactiveBase {
    let feed: Value = serde_json::from_str(&feed_json).unwrap_or_default();
    let (quiet_count, quiet_since) = quiet(&feed);
    ProactiveBase {
        notified: proactive_items(&feed)
            .into_iter()
            .map(|i| i.id.into())
            .collect(),
        quiet_count,
        quiet_since,
    }
}

/// Whether a draft may be a proactive turn: a finished turn of a bot's home thread whose feed is
/// known and proactive. Then wait `PROACTIVE_DELAY_MS`, read the feed and call
/// `shape_proactive_notice`; otherwise submit the draft as it is.
#[uniffi::export]
pub fn may_be_proactive(
    draft: &NoticeDraft,
    home_thread_id: Option<String>,
    known_feed_json: Option<String>,
) -> bool {
    draft.category == NoticeCategory::TurnFinished
        && draft.thread_id.is_some()
        && draft.thread_id == home_thread_id
        && known_feed_json
            .and_then(|f| serde_json::from_str::<Value>(&f).ok())
            .is_some_and(|f| f.pointer("/proactive/enabled") == Some(&Value::Bool(true)))
}

/// The notice to submit, or `None` for a quiet check. `bot_title`: its emoji and name. `feed_json`:
/// the feed after the turn; `None` when it could not be read.
#[uniffi::export]
pub fn shape_proactive_notice(
    draft: NoticeDraft,
    bot_title: String,
    base: ProactiveBase,
    feed_json: Option<String>,
    now_ms: i64,
) -> Option<NoticeDraft> {
    let feed = feed_json.and_then(|f| serde_json::from_str::<Value>(&f).ok());
    let Some(feed) = feed else {
        return Some(draft);
    };
    let items = proactive_items(&feed);
    if feed.pointer("/proactive/enabled") != Some(&Value::Bool(true)) && items.is_empty() {
        return Some(draft);
    }
    let notified: HashSet<&str> = base.notified.iter().map(String::as_str).collect();
    let fresh = items
        .iter()
        .find(|i| !notified.contains(i.id) && i.at >= now_ms - RECENT_MS);
    if let Some(i) = fresh {
        // Swift compares the title with the word it gives a proactive message: a briefing of
        // that name reads the same.
        let title = if i.briefing && i.title != "Proactive" {
            format!("✦ {bot_title} · {}", i.title)
        } else {
            format!("✦ {bot_title}")
        };
        let body = swift::trim(i.text.unwrap_or(i.title)).replace("✦ ", "");
        return Some(NoticeDraft {
            title,
            body: swift::prefix(&body, 240).into(),
            ..draft
        });
    }
    let (count, since) = quiet(&feed);
    let silent = count > base.quiet_count || (count > 0 && since != base.quiet_since);
    (!silent).then_some(draft)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const AT: i64 = 1_765_880_000_000;

    fn feed() -> Value {
        json!({"botId":"bot_a","proactive":{"enabled":true},
            "done":[
                {"id":"pro_1","kind":"proactive","at":AT,"title":"Ops finished the build","text":"✦ Ops finished the build. 2 flaky tests."},
                {"id":"pro_2","kind":"briefing","at":1_765_870_000_000i64,"title":"Morning briefing","text":"3 meetings"},
                {"id":"inb_3","kind":"turn","at":AT,"title":"Rename the files"}],
            "quietChecks":{"count":6,"since":1_765_850_000_000i64}})
    }
    fn draft() -> NoticeDraft {
        NoticeDraft {
            body: "Done".into(),
            thread_id: Some("thr_a".into()),
            ..NoticeDraft::new("finished:thr_a", NoticeCategory::TurnFinished, "thr")
        }
    }
    fn shape(base: ProactiveBase, feed: &Value, now: i64) -> Option<NoticeDraft> {
        shape_proactive_notice(
            draft(),
            "🦊 Scout".into(),
            base,
            Some(feed.to_string()),
            now,
        )
    }

    #[test]
    fn notice_against_base() {
        let base = proactive_base(feed().to_string());
        assert_eq!(base.notified, ["pro_1", "pro_2"]);
        let now = AT + 60_000;
        let mut without = base.clone();
        without.notified.retain(|i| i != "pro_1");
        let d = shape(without.clone(), &feed(), now).unwrap();
        assert_eq!(
            (d.title.as_str(), d.body.as_str()),
            ("✦ 🦊 Scout", "Ops finished the build. 2 flaky tests.")
        );
        // An hour later: too old to notify, and nothing else is new.
        assert_eq!(shape(without, &feed(), now + 3_600_000), Some(draft()));
        let mut five = base.clone();
        five.quiet_count = 5;
        assert_eq!(shape(five, &feed(), now), None);
        // A new day: the count starts again, its first check is quiet too.
        let mut new_day = base.clone();
        new_day.quiet_count = 9;
        new_day.quiet_since = Some(1);
        assert_eq!(shape(new_day, &feed(), now), None);
        assert_eq!(shape(base, &feed(), now), Some(draft()));
    }

    #[test]
    fn briefings_carry_their_title_and_other_turns_pass() {
        let base = ProactiveBase {
            notified: vec!["pro_1".into()],
            ..Default::default()
        };
        let d = shape(base, &feed(), 1_765_870_000_000).unwrap();
        assert_eq!(
            (d.title.as_str(), d.body.as_str()),
            ("✦ 🦊 Scout · Morning briefing", "3 meetings")
        );
        let off = json!({"proactive":{"enabled":false},"done":[],"quietChecks":{"count":3}});
        assert_eq!(shape(ProactiveBase::default(), &off, 0), Some(draft()));
        let lost = shape_proactive_notice(draft(), "S".into(), ProactiveBase::default(), None, 0);
        assert_eq!(lost, Some(draft()));
    }

    #[test]
    fn only_the_home_thread_of_a_proactive_bot_waits() {
        let may = |d: NoticeDraft, home: &str, f: Value| {
            may_be_proactive(&d, Some(home.into()), Some(f.to_string()))
        };
        assert!(may(draft(), "thr_a", feed()));
        assert!(!may(draft(), "thr_other", feed()));
        assert!(!may(
            draft(),
            "thr_a",
            json!({"proactive":{"enabled":false}})
        ));
        let card = NoticeDraft {
            category: NoticeCategory::Approval,
            ..draft()
        };
        assert!(!may(card, "thr_a", feed()));
        assert!(!may_be_proactive(&draft(), Some("thr_a".into()), None));
    }
}
