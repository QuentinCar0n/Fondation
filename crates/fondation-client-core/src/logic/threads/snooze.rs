//! When a snoozed thread comes back (`MacChrome.swift`, `SettingsPrefs.swift`): the choices of the
//! user, their words, and the dialog "Custom snooze". Times are of the wall clock: the app turns
//! a day and an hour into an instant with the time zone of the device.

use serde::Deserialize;

const DAY: i64 = 86_400;
/// Wake time of "Indefinitely": the year 9999, since the daemon reads `null` as "not snoozed".
const INDEFINITELY_MS: i64 = 253_402_300_000_000;
const WEEKDAYS: [&str; 7] = [
    "sunday",
    "monday",
    "tuesday",
    "wednesday",
    "thursday",
    "friday",
    "saturday",
];

#[derive(Deserialize)]
struct Choice {
    when: String,
    amount: Option<i64>,
    unit: Option<String>,
    time: Option<String>,
}

/// One line of the Snooze menu.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SnoozePreset {
    /// "In 3 hours", "This evening", "Next week".
    pub label: String,
    /// From now, for a delay.
    pub after_minutes: Option<i64>,
    /// Else the day, from today, and the minute of that day.
    pub day: i64,
    pub minute_of_day: i64,
    /// The detail says the day too: "Mon 9:00 AM".
    pub with_weekday: bool,
}

fn defaults() -> Vec<Choice> {
    let choice = |when: &str, amount: i64, time: &str| Choice {
        when: when.into(),
        amount: Some(amount),
        unit: None,
        time: Some(time.into()),
    };
    vec![
        choice("after", 1, ""),
        choice("after", 3, ""),
        choice("today", 1, "18:00"),
        choice("tomorrow", 1, "09:00"),
        choice("monday", 1, "09:00"),
    ]
}

fn delay_label(minutes: i64) -> String {
    let (n, unit) = if minutes % 1440 == 0 {
        (minutes / 1440, "day")
    } else if minutes % 60 == 0 {
        (minutes / 60, "hour")
    } else {
        (minutes, "minute")
    };
    format!("In {n} {unit}{}", if n == 1 { "" } else { "s" })
}

fn capitalized(word: &str) -> String {
    let mut c = word.chars();
    c.next()
        .map(|f| f.to_uppercase().chain(c).collect())
        .unwrap_or_default()
}

/// The choice and the second it wakes at, counted from midnight today. `None`: already past.
fn preset(c: &Choice, weekday: i64, now: i64) -> Option<(i64, SnoozePreset)> {
    if c.when == "indefinitely" {
        return None;
    }
    if c.when == "after" {
        let unit = match c.unit.as_deref() {
            Some("days") => 1440,
            Some("minutes") => 1,
            _ => 60,
        };
        let minutes = c.amount.unwrap_or(1).checked_mul(unit)?;
        let wake = now.checked_add(minutes.checked_mul(60)?)?;
        let p = SnoozePreset {
            label: delay_label(minutes),
            after_minutes: Some(minutes),
            day: 0,
            minute_of_day: 0,
            with_weekday: wake >= DAY,
        };
        return (minutes > 0).then_some((wake, p));
    }
    let day = match c.when.as_str() {
        "tomorrow" => 1,
        name => WEEKDAYS.iter().position(|d| *d == name).map_or(0, |i| {
            match (i as i64 - weekday).rem_euclid(7) {
                0 => 7,
                o => o,
            }
        }),
    };
    let time = c.time.as_deref().unwrap_or("09:00");
    let mut parts = time.split(':').map(|p| p.parse::<i64>().ok());
    let mut part = |limit: i64, otherwise: i64| {
        parts
            .next()
            .flatten()
            .filter(|n| (0..limit).contains(n))
            .unwrap_or(otherwise)
    };
    let (hour, minute) = (part(24, 9), part(60, 0));
    let wake = day * DAY + (hour * 60 + minute) * 60;
    let next_week = day > 1 && c.when == "monday";
    let label = match day {
        0 if hour < 12 => "This morning".into(),
        0 if hour < 17 => "This afternoon".into(),
        0 => "This evening".into(),
        1 => "Tomorrow".into(),
        _ if next_week => "Next week".into(),
        7 => format!("Next {}", capitalized(&c.when)),
        _ => capitalized(&c.when),
    };
    let p = SnoozePreset {
        label,
        after_minutes: None,
        day,
        minute_of_day: hour * 60 + minute,
        with_weekday: next_week,
    };
    (wake > now).then_some((wake, p))
}

/// The choices of `pref.threads.snoozeOptions` that are still ahead, the soonest first, one for
/// each minute. `weekday`: 0 is Sunday. `second_of_day`: the wall clock now.
#[uniffi::export]
pub fn snooze_presets(options: String, weekday: u8, second_of_day: u32) -> Vec<SnoozePreset> {
    let choices: Vec<Choice> = serde_json::from_str(&options).unwrap_or_else(|_| defaults());
    let now = i64::from(second_of_day);
    let mut found: Vec<_> = choices
        .iter()
        .filter_map(|c| preset(c, i64::from(weekday % 7), now))
        .collect();
    found.sort_by_key(|(wake, _)| *wake);
    found.dedup_by_key(|(wake, _)| wake.div_euclid(60));
    found.into_iter().map(|(_, p)| p).collect()
}

#[uniffi::export]
pub fn snooze_indefinitely_ms() -> i64 {
    INDEFINITELY_MS
}

#[uniffi::export]
pub fn is_snoozed_indefinitely(until_ms: i64) -> bool {
    until_ms >= INDEFINITELY_MS - 1000
}

fn number(text: &str) -> Option<f64> {
    let n: f64 = text.trim().replace(',', ".").parse().ok()?;
    n.is_finite().then_some(n)
}

/// "Snooze for" of the dialog in milliseconds; `None`: "Enter a positive duration.". A comma is a
/// decimal point. `unit`: `minutes`, `hours` or `days`.
#[uniffi::export]
pub fn custom_snooze_ms(amount: String, unit: String) -> Option<i64> {
    let minutes = match unit.as_str() {
        "minutes" => 1.0,
        "days" => 1440.0,
        _ => 60.0,
    };
    let ms = number(&amount)? * minutes * 60_000.0;
    (ms > 0.0 && ms < INDEFINITELY_MS as f64).then_some(ms as i64)
}

/// The amount after a click on minus or plus, never under 0.
#[uniffi::export]
pub fn step_custom_snooze(amount: String, by: i32) -> String {
    let next = (number(&amount).unwrap_or(0.0) + f64::from(by)).max(0.0);
    format!("{next}")
}

/// Title of the toast when some snoozes failed.
#[uniffi::export]
pub fn snooze_failure_title(failed: u32, total: u32) -> String {
    if failed == total {
        return "Failed to snooze threads".into();
    }
    let noun = if failed == 1 { "thread" } else { "threads" };
    format!("Failed to snooze {failed} {noun}")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn labels(options: &str, weekday: u8, hour: u32) -> Vec<String> {
        snooze_presets(options.into(), weekday, hour * 3600)
            .into_iter()
            .map(|p| p.label)
            .collect()
    }

    #[test]
    fn the_defaults_of_a_wednesday_morning() {
        assert_eq!(
            labels("", 3, 10),
            [
                "In 1 hour",
                "In 3 hours",
                "This evening",
                "Tomorrow",
                "Next week"
            ]
        );
        // The evening is over, and a delay that passes midnight says its day.
        let late = snooze_presets("".into(), 3, 22 * 3600);
        assert_eq!(late.len(), 4);
        assert!(!late[0].with_weekday && late[1].with_weekday);
        assert_eq!((late[3].day, late[3].with_weekday), (5, true));
    }

    #[test]
    fn days_by_name() {
        let on = |day: &str| format!(r#"[{{"when":"{day}","time":"08:30"}}]"#);
        assert_eq!(labels(&on("monday"), 0, 9), ["Tomorrow"]);
        assert_eq!(labels(&on("monday"), 1, 9), ["Next week"]);
        assert_eq!(labels(&on("friday"), 5, 9), ["Next Friday"]);
        assert_eq!(labels(&on("saturday"), 3, 9), ["Saturday"]);
        assert!(labels(&on("today"), 3, 9).is_empty());
        assert_eq!(labels(&on("today"), 3, 8), ["This morning"]);
    }

    #[test]
    fn delays_and_doubles() {
        let json = r#"[{"when":"after","amount":1440,"unit":"minutes"},{"when":"after","amount":90,"unit":"minutes"},
            {"when":"after","amount":1,"unit":"days"},{"when":"indefinitely"},{"when":"after","amount":0}]"#;
        assert_eq!(labels(json, 1, 1), ["In 90 minutes", "In 1 day"]);
    }

    #[test]
    fn the_custom_dialog() {
        let ms = |n: &str, unit: &str| custom_snooze_ms(n.into(), unit.into());
        assert_eq!(ms("1,5", "hours"), Some(5_400_000));
        assert_eq!(ms(" 2 ", "days"), Some(172_800_000));
        for bad in ["0", "-1", "x", "", "inf"] {
            assert_eq!(ms(bad, "minutes"), None);
        }
        assert_eq!(step_custom_snooze("2".into(), 1), "3");
        assert_eq!(step_custom_snooze("0".into(), -1), "0");
        assert_eq!(step_custom_snooze("1,5".into(), 1), "2.5");
        assert_eq!(snooze_failure_title(2, 2), "Failed to snooze threads");
        assert_eq!(snooze_failure_title(1, 2), "Failed to snooze 1 thread");
        assert!(is_snoozed_indefinitely(snooze_indefinitely_ms()));
    }
}
