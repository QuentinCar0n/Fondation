//! How often a scheduled task runs and when it runs next (`MSSchedule`, `MSTaskText`,
//! `MSTaskNextRun`).

use serde::Deserialize;

use crate::logic::clock::LocalClock;

/// What the texts need of a task of `/api/schedules`.
#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
#[serde(default)]
struct Task {
    enabled: bool,
    interval_secs: u64,
    cron_expr: Option<String>,
    last_run_at_ms: Option<i64>,
}

/// What they need of `schedule.<id>.options`.
#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase", default)]
struct Options {
    mode: Option<String>,
    #[serde(alias = "time_of_day")]
    time_of_day: Option<String>,
    weekdays: Option<Vec<u32>>,
    #[serde(alias = "run_at_ms")]
    run_at_ms: Option<i64>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ScheduleText {
    /// "Weekdays at 09:00", with " · Paused" when it is off.
    pub cadence: String,
    /// "Next run in 5 minutes"; none while it is off or when nothing says it.
    pub next_run: Option<String>,
    /// It runs on a request: no "Run now", but its deliveries.
    pub webhook: bool,
}

const UNITS: [(u64, &str); 5] = [
    (604_800, "week"),
    (86_400, "day"),
    (3_600, "hour"),
    (60, "minute"),
    (1, "second"),
];
const DAYS: [&str; 7] = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
const LONG_DAYS: [&str; 7] = [
    "Sunday",
    "Monday",
    "Tuesday",
    "Wednesday",
    "Thursday",
    "Friday",
    "Saturday",
];

/// "Every day", "Every 1 day 2 hours"; "Never" for a task without an interval, which never runs.
#[uniffi::export]
pub fn schedule_interval_text(secs: u64) -> String {
    if secs == 0 {
        return "Never".into();
    }
    if let Some((_, unit)) = UNITS.iter().find(|(size, _)| *size == secs) {
        return format!("Every {unit}");
    }
    let mut left = secs;
    let mut parts = Vec::new();
    for (size, unit) in UNITS {
        let n = left / size;
        left %= size;
        if n > 0 {
            parts.push(format!("{n} {unit}{}", if n == 1 { "" } else { "s" }));
        }
    }
    format!("Every {}", parts.join(" "))
}

fn repeat(days: &[u32]) -> String {
    let on = |d: u32| days.contains(&d);
    let known: Vec<u32> = [1, 2, 3, 4, 5, 6, 0]
        .into_iter()
        .filter(|d| on(*d))
        .collect();
    match known[..] {
        [] => "Never".into(),
        [_, _, _, _, _, _, _] => "Every day".into(),
        [1, 2, 3, 4, 5] => "Weekdays".into(),
        _ => known
            .iter()
            .map(|d| DAYS[*d as usize])
            .collect::<Vec<_>>()
            .join(", "),
    }
}

/// "09:30" as minutes of the day.
fn minutes(time: &str) -> Option<i64> {
    let mut parts = time.split(':').map(|p| p.parse::<i64>().ok());
    let (h, m) = (parts.next()??, parts.next()??);
    ((0..24).contains(&h) && (0..60).contains(&m)).then_some(h * 60 + m)
}

fn cadence(task: &Task, options: Option<&Options>, clock: LocalClock) -> String {
    match options.and_then(|o| Some((o, o.mode.as_deref()?))) {
        Some((_, "webhook")) => "On webhook".into(),
        Some((o, "fixed_time")) => {
            let time = o.time_of_day.as_deref().unwrap_or_default();
            let shown = minutes(time).map_or_else(
                || time.to_string(),
                |m| clock.time(clock.start_ms(clock.today()) + m * 60_000),
            );
            format!(
                "{} at {shown}",
                repeat(o.weekdays.as_deref().unwrap_or_default())
            )
        }
        Some((o, "once")) => {
            let at = o.run_at_ms.unwrap_or(0);
            format!("Once, {} at {}", clock.date(at), clock.time(at))
        }
        _ => match task.cron_expr.as_deref() {
            Some("webhook") => "On webhook".into(),
            Some(expr) => format!("Cron {expr}"),
            None => schedule_interval_text(task.interval_secs),
        },
    }
}

fn next(task: &Task, options: Option<&Options>, clock: LocalClock) -> Option<i64> {
    let mode = options
        .and_then(|o| o.mode.as_deref())
        .unwrap_or("interval");
    match mode {
        "fixed_time" => {
            let o = options?;
            let at = minutes(o.time_of_day.as_deref()?)?;
            let days = o.weekdays.as_deref().unwrap_or_default();
            (0..=7).map(|n| clock.today() + n).find_map(|day| {
                let ms = clock.start_ms(day) + at * 60_000;
                let weekday = (day + 4).rem_euclid(7) as u32;
                (ms > clock.now_ms && (days.is_empty() || days.contains(&weekday))).then_some(ms)
            })
        }
        "once" => options?.run_at_ms.filter(|_| task.last_run_at_ms.is_none()),
        "interval" if task.interval_secs > 0 => {
            Some(task.last_run_at_ms.unwrap_or(clock.now_ms) + task.interval_secs as i64 * 1000)
        }
        _ => None,
    }
}

fn next_text(at: i64, clock: LocalClock) -> String {
    let left = (at - clock.now_ms) as f64 / 1000.0;
    if left <= 0.0 {
        return "Next run due".into();
    }
    let days = clock.day(at) - clock.today();
    if days == 0 {
        let count =
            |n: i64, unit: &str| format!("Next run in {n} {unit}{}", if n == 1 { "" } else { "s" });
        let minutes = (left / 60.0).round() as i64;
        return match minutes {
            _ if left < 60.0 => "Next run in less than a minute".into(),
            m if m < 60 => count(m, "minute"),
            _ => count((left / 3600.0).round() as i64, "hour"),
        };
    }
    let time = clock.time(at);
    if days == 1 {
        return format!("Next run tomorrow at {time}");
    }
    if days <= 7 {
        let day = LONG_DAYS[(clock.day(at) + 4).rem_euclid(7) as usize];
        return format!("Next run next {day} at {time}");
    }
    let year = |ms| crate::logic::dates::civil_from_days(clock.day(ms)).0;
    let date = if year(at) == year(clock.now_ms) {
        clock.month_day(at)
    } else {
        clock.date(at)
    };
    format!("Next run {date} at {time}")
}

/// The lines of a task in the list. `options_json`: `schedule.<id>.options`, when there is one.
#[uniffi::export]
pub fn schedule_text(
    task_json: &str,
    options_json: Option<String>,
    clock: LocalClock,
) -> ScheduleText {
    let task: Task = serde_json::from_str(task_json).unwrap_or_default();
    let options: Option<Options> = options_json.and_then(|o| serde_json::from_str(&o).ok());
    let mut text = cadence(&task, options.as_ref(), clock);
    let webhook = task.cron_expr.as_deref() == Some("webhook")
        || options.as_ref().and_then(|o| o.mode.as_deref()) == Some("webhook");
    if !task.enabled {
        text += " · Paused";
    }
    ScheduleText {
        cadence: text,
        next_run: task
            .enabled
            .then(|| next(&task, options.as_ref(), clock))
            .flatten()
            .map(|at| next_text(at, clock)),
        webhook,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::logic::clock::utc;
    use serde_json::{Value, json};

    /// Wednesday 2026-12-23, 10:00.
    fn clock() -> LocalClock {
        LocalClock {
            hour24: true,
            ..utc(2026, 12, 23, 10, 0)
        }
    }

    fn text(task: Value, options: Option<Value>) -> ScheduleText {
        let mut task = task;
        task.as_object_mut()
            .unwrap()
            .entry("enabled")
            .or_insert(true.into());
        schedule_text(&task.to_string(), options.map(|o| o.to_string()), clock())
    }

    #[test]
    fn intervals() {
        for (secs, text) in [
            (0, "Never"),
            (3600, "Every hour"),
            (604_800, "Every week"),
            (93_600, "Every 1 day 2 hours"),
            (7200, "Every 2 hours"),
        ] {
            assert_eq!(schedule_interval_text(secs), text);
        }
    }

    #[test]
    fn the_cadence_and_the_next_run() {
        let now = clock().now_ms;
        let t = text(
            json!({"interval_secs": 3600, "last_run_at_ms": now - 3_300_000}),
            None,
        );
        assert_eq!(
            (t.cadence.as_str(), t.next_run.as_deref()),
            ("Every hour", Some("Next run in 5 minutes"))
        );
        let off = text(json!({"enabled": false, "interval_secs": 3600}), None);
        assert_eq!(
            (off.cadence.as_str(), off.next_run),
            ("Every hour · Paused", None)
        );
        let fixed = |days: Value, time: &str| {
            text(
                json!({"interval_secs": 60}),
                Some(json!({"mode": "fixed_time", "timeOfDay": time, "weekdays": days})),
            )
        };
        let t = fixed(json!([1, 2, 3, 4, 5]), "09:00");
        assert_eq!(
            (t.cadence.as_str(), t.next_run.as_deref()),
            ("Weekdays at 09:00", Some("Next run tomorrow at 09:00"))
        );
        let t = fixed(json!([1]), "09:00");
        assert_eq!(
            (t.cadence.as_str(), t.next_run.as_deref()),
            ("Mon at 09:00", Some("Next run next Monday at 09:00"))
        );
        assert_eq!(fixed(json!([0, 6]), "11:00").cadence, "Sat, Sun at 11:00");
        assert_eq!(
            fixed(json!([0, 1, 2, 3, 4, 5, 6]), "11:00")
                .next_run
                .as_deref(),
            Some("Next run in 1 hour")
        );
        let once = json!({"mode": "once", "runAtMs": now + 20 * 86_400_000_i64});
        let t = text(json!({}), Some(once.clone()));
        assert_eq!(
            (t.cadence.as_str(), t.next_run.as_deref()),
            (
                "Once, Jan 12, 2027 at 10:00",
                Some("Next run Jan 12, 2027 at 10:00")
            )
        );
        assert_eq!(
            text(json!({"last_run_at_ms": 1}), Some(once)).next_run,
            None
        );
    }

    #[test]
    fn a_webhook_has_no_next_run() {
        let t = text(json!({"cron_expr": "webhook"}), None);
        assert_eq!(
            (t.cadence.as_str(), t.next_run.clone(), t.webhook),
            ("On webhook", None, true)
        );
        let t = text(
            json!({"interval_secs": 60}),
            Some(json!({"mode": "webhook"})),
        );
        assert!(t.webhook && t.next_run.is_none());
        assert_eq!(
            text(json!({"cron_expr": "0 9 * * *"}), None).cadence,
            "Cron 0 9 * * *"
        );
    }

    #[test]
    fn a_run_that_is_late_is_due() {
        let t = text(json!({"interval_secs": 60, "last_run_at_ms": 1}), None);
        assert_eq!(t.next_run.as_deref(), Some("Next run due"));
    }
}
