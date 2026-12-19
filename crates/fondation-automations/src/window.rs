//! Night window and budget rules (SPEC section 4). Pure functions on local wall-clock time; the
//! start of a night itself is decided by the daemon's scheduler (`fixed_time_due`).

use chrono::{Datelike, Duration, NaiveDateTime, NaiveTime};

use crate::model::Trigger;

pub fn parse_hm(s: &str) -> Option<NaiveTime> {
    let (h, m) = s.trim().split_once(':')?;
    NaiveTime::from_hms_opt(h.parse().ok()?, m.parse().ok()?, 0)
}

fn day_allowed(trigger: &Trigger, start: NaiveDateTime) -> bool {
    let wd = start.weekday().num_days_from_sunday() as u8;
    trigger.weekdays.is_empty() || trigger.weekdays.contains(&wd)
}

/// The window containing `now`, as (start, end), if any. A window whose end is not after its
/// start crosses midnight; its weekday is the day it starts on.
pub fn window_at(trigger: &Trigger, now: NaiveDateTime) -> Option<(NaiveDateTime, NaiveDateTime)> {
    let start_t = parse_hm(&trigger.time_of_day)?;
    let end_t = parse_hm(&trigger.end_time)?;
    let span = if end_t > start_t {
        end_t - start_t
    } else {
        end_t - start_t + Duration::days(1)
    };
    for back in [0i64, 1] {
        let day = now.date() - Duration::days(back);
        let start = day.and_time(start_t);
        let end = start + span;
        if start <= now && now < end && day_allowed(trigger, start) {
            return Some((start, end));
        }
    }
    None
}

pub fn in_window(trigger: &Trigger, now: NaiveDateTime) -> bool {
    window_at(trigger, now).is_some()
}

/// Next window start strictly after `now` (or the current one's start when inside it), within
/// eight days; `None` when the trigger cannot be parsed or allows no day.
pub fn next_start(trigger: &Trigger, now: NaiveDateTime) -> Option<NaiveDateTime> {
    if let Some((start, _)) = window_at(trigger, now) {
        return Some(start);
    }
    let start_t = parse_hm(&trigger.time_of_day)?;
    (0..8).find_map(|d| {
        let start = (now.date() + Duration::days(d)).and_time(start_t);
        (start > now && day_allowed(trigger, start)).then_some(start)
    })
}

/// True while a new issue may start: the night's spend is still under the budget. A budget of
/// 0 or less means no budget.
pub fn budget_allows(spent_usd: f64, budget_usd: f64) -> bool {
    budget_usd <= 0.0 || spent_usd < budget_usd
}

/// Dollars per million tokens used when the provider gives no usage data (blended input and
/// output of a frontier model, rounded up so the estimate errs on the safe side).
pub const ESTIMATE_USD_PER_MTOK: f64 = 15.0;

pub fn estimate_cost(approx_tokens: u64) -> f64 {
    approx_tokens as f64 / 1_000_000.0 * ESTIMATE_USD_PER_MTOK
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::NaiveDate;

    fn at(d: u32, h: u32, m: u32) -> NaiveDateTime {
        // December 2026: the 16th is a Wednesday.
        NaiveDate::from_ymd_opt(2026, 12, d)
            .unwrap()
            .and_hms_opt(h, m, 0)
            .unwrap()
    }

    #[test]
    fn default_window_is_one_to_six() {
        let t = Trigger::default();
        assert!(!in_window(&t, at(16, 0, 59)));
        assert!(in_window(&t, at(16, 1, 0)));
        assert!(in_window(&t, at(16, 5, 59)));
        assert!(!in_window(&t, at(16, 6, 0)));
        assert_eq!(next_start(&t, at(16, 14, 0)), Some(at(17, 1, 0)));
        assert_eq!(next_start(&t, at(16, 2, 0)), Some(at(16, 1, 0)));
    }

    #[test]
    fn window_across_midnight_belongs_to_its_start_day() {
        let t = Trigger {
            time_of_day: "23:00".into(),
            end_time: "02:00".into(),
            // Wednesday only.
            weekdays: vec![3],
        };
        assert!(in_window(&t, at(16, 23, 30)));
        // Thursday 01:00 is still Wednesday's night.
        assert!(in_window(&t, at(17, 1, 0)));
        assert!(!in_window(&t, at(17, 23, 30)));
        assert!(!in_window(&t, at(16, 1, 0)));
        assert_eq!(next_start(&t, at(17, 12, 0)), Some(at(23, 23, 0)));
    }

    #[test]
    fn budget_stops_at_the_cap() {
        assert!(budget_allows(9.99, 10.0));
        assert!(!budget_allows(10.0, 10.0));
        assert!(budget_allows(100.0, 0.0));
        assert!((estimate_cost(1_000_000) - ESTIMATE_USD_PER_MTOK).abs() < 1e-9);
    }

    #[test]
    fn broken_trigger_has_no_window() {
        let t = Trigger {
            time_of_day: "x".into(),
            ..Trigger::default()
        };
        assert!(!in_window(&t, at(16, 2, 0)));
        assert_eq!(next_start(&t, at(16, 2, 0)), None);
    }
}
