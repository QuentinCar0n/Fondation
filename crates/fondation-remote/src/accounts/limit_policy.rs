//! What happens when an account reports its usage limit: the limit book, the hourly switch
//! guard and the reaction. Pure: the caller keeps the book and the guard in the store.

use std::collections::BTreeMap;

use fondation_protocol::AccountLimitAction;
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
struct Limited {
    limited_until_ms: i64,
    last_limited_at_ms: i64,
}

/// When each account instance last reported a limit, and until when it is skipped.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct LimitBook {
    #[serde(default)]
    instances: BTreeMap<String, Limited>,
}

impl LimitBook {
    /// Skip time when the provider gives no reset time.
    pub const NO_RESET_MS: i64 = 3_600_000;

    /// Records a limit. A reset at or before now (none given) skips the account for one hour.
    pub fn record(&mut self, instance: &str, reset_at_ms: i64, now_ms: i64) {
        let until = if reset_at_ms > now_ms {
            reset_at_ms
        } else {
            now_ms + Self::NO_RESET_MS
        };
        self.instances.insert(
            instance.to_string(),
            Limited {
                limited_until_ms: until,
                last_limited_at_ms: now_ms,
            },
        );
    }

    /// Until when the instance is skipped, `None` when it is not limited at `now_ms`.
    pub fn limited_until(&self, instance: &str, now_ms: i64) -> Option<i64> {
        self.instances
            .get(instance)
            .map(|l| l.limited_until_ms)
            .filter(|until| *until > now_ms)
    }

    /// The instance's limits were refilled: it is no longer skipped. False when it was not.
    pub fn forget(&mut self, instance: &str) -> bool {
        self.instances.remove(instance).is_some()
    }

    fn last_limited(&self, instance: &str) -> Option<i64> {
        self.instances.get(instance).map(|l| l.last_limited_at_ms)
    }

    /// Drops entries long past their reset, so the book stays small.
    pub fn prune(&mut self, now_ms: i64) {
        self.instances
            .retain(|_, l| l.limited_until_ms + 7 * 24 * Self::NO_RESET_MS > now_ms);
    }
}

/// An account a limited thread could continue on.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Candidate {
    pub instance_id: String,
    pub provider: String,
    pub signed_in: bool,
    pub usage_full: bool,
    pub created_at_ms: i64,
}

/// Same provider, not `from`, signed in, not limited, not full; ordered by least recently
/// limited (never limited first), then by creation.
pub fn candidates(
    book: &LimitBook,
    from: &str,
    provider: &str,
    all: &[Candidate],
    now_ms: i64,
) -> Vec<String> {
    let mut out: Vec<&Candidate> = all
        .iter()
        .filter(|c| {
            c.provider == provider
                && c.instance_id != from
                && c.signed_in
                && !c.usage_full
                && book.limited_until(&c.instance_id, now_ms).is_none()
        })
        .collect();
    out.sort_by_key(|c| {
        (
            book.last_limited(&c.instance_id).unwrap_or(i64::MIN),
            c.created_at_ms,
        )
    });
    out.into_iter().map(|c| c.instance_id.clone()).collect()
}

/// Last automatic switch of each thread.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct SwitchGuard {
    #[serde(default)]
    threads: BTreeMap<String, i64>,
}

impl SwitchGuard {
    pub const WINDOW_MS: i64 = 3_600_000;

    /// At most one automatic switch per thread per hour.
    pub fn allow(&self, thread_id: &str, now_ms: i64) -> bool {
        self.threads
            .get(thread_id)
            .is_none_or(|at| now_ms - at > Self::WINDOW_MS)
    }

    pub fn note(&mut self, thread_id: &str, now_ms: i64) {
        self.threads.retain(|_, at| now_ms - *at <= Self::WINDOW_MS);
        self.threads.insert(thread_id.to_string(), now_ms);
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LimitReaction {
    Nothing,
    Offer,
    Switch(String),
}

/// `Switch` only when the action is `Switch`, the guard allows it and a candidate exists; a
/// `Switch` setting that cannot switch falls back to `Offer`.
pub fn react(
    action: AccountLimitAction,
    guard: &SwitchGuard,
    thread_id: &str,
    cands: &[String],
    now_ms: i64,
) -> LimitReaction {
    match action {
        AccountLimitAction::Wait => LimitReaction::Nothing,
        AccountLimitAction::Offer => LimitReaction::Offer,
        AccountLimitAction::Switch => match cands.first() {
            Some(c) if guard.allow(thread_id, now_ms) => LimitReaction::Switch(c.clone()),
            _ => LimitReaction::Offer,
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn cand(id: &str, provider: &str, signed_in: bool, full: bool, created: i64) -> Candidate {
        Candidate {
            instance_id: id.into(),
            provider: provider.into(),
            signed_in,
            usage_full: full,
            created_at_ms: created,
        }
    }

    #[test]
    fn no_reset_time_means_one_hour() {
        let mut b = LimitBook::default();
        b.record("a", 0, 1000);
        assert_eq!(b.limited_until("a", 1000), Some(1000 + 3_600_000));
        assert_eq!(b.limited_until("a", 1000 + 3_600_001), None);
        b.record("b", 5000, 1000);
        assert_eq!(b.limited_until("b", 1000), Some(5000));
    }

    #[test]
    fn candidates_skip_limited_signed_out_full_and_other_providers() {
        let mut b = LimitBook::default();
        b.record("lim", 10_000, 0);
        let all = vec![
            cand("from", "claude", true, false, 0),
            cand("lim", "claude", true, false, 1),
            cand("out", "claude", false, false, 2),
            cand("full", "claude", true, true, 3),
            cand("cx", "codex", true, false, 4),
            cand("ok", "claude", true, false, 5),
        ];
        assert_eq!(candidates(&b, "from", "claude", &all, 100), vec!["ok"]);
    }

    #[test]
    fn least_recently_limited_comes_first() {
        let mut b = LimitBook::default();
        b.record("old", 0, 0);
        b.record("recent", 0, 3_000_000);
        let now = 10_000_000;
        let all = vec![
            cand("recent", "claude", true, false, 1),
            cand("old", "claude", true, false, 2),
            cand("never2", "claude", true, false, 9),
            cand("never1", "claude", true, false, 3),
        ];
        assert_eq!(
            candidates(&b, "x", "claude", &all, now),
            vec!["never1", "never2", "old", "recent"]
        );
    }

    #[test]
    fn one_automatic_switch_per_thread_per_hour() {
        let mut g = SwitchGuard::default();
        g.note("t", 0);
        assert_eq!(
            react(AccountLimitAction::Switch, &g, "t", &["b".into()], 10),
            LimitReaction::Offer
        );
        assert_eq!(
            react(
                AccountLimitAction::Switch,
                &g,
                "t",
                &["b".into()],
                3_600_001
            ),
            LimitReaction::Switch("b".into())
        );
        assert_eq!(
            react(AccountLimitAction::Switch, &g, "u", &[], 10),
            LimitReaction::Offer
        );
    }

    #[test]
    fn wait_never_offers() {
        assert_eq!(
            react(
                AccountLimitAction::Wait,
                &SwitchGuard::default(),
                "t",
                &["b".into()],
                0
            ),
            LimitReaction::Nothing
        );
        assert_eq!(
            react(
                AccountLimitAction::Offer,
                &SwitchGuard::default(),
                "t",
                &["b".into()],
                0
            ),
            LimitReaction::Offer
        );
    }

    #[test]
    fn book_and_guard_round_trip_as_json() {
        let mut b = LimitBook::default();
        b.record("a", 0, 5);
        let v = serde_json::to_value(&b).unwrap();
        assert_eq!(serde_json::from_value::<LimitBook>(v).unwrap(), b);
        assert_eq!(
            serde_json::from_value::<SwitchGuard>(serde_json::json!({})).unwrap(),
            SwitchGuard::default()
        );
    }
}
