//! Highlights (`HealthInsights.swift`): the person against their own usual level, the four weeks
//! before, in plain words. Never against others, never advice.

use std::sync::LazyLock;

use regex::Regex;

use super::maths::{Snapshot, days};
use super::metrics::{HealthMetric, short_number};

pub(crate) struct Insight {
    pub metric: HealthMetric,
    pub sentence: String,
    /// This period and the usual one, with their labels.
    pub comparison: Option<(f64, &'static str, f64, &'static str)>,
    /// Daily values.
    pub trend: Vec<f64>,
}

/// Average of a number of days that end some days before today, and how many have data.
fn average(s: &Snapshot, m: HealthMetric, today: i64, n: i64, ago: i64) -> Option<(f64, usize)> {
    let end = today - ago;
    let points = days(s.days(m), m, end - (n - 1), end);
    let sum: f64 = points.iter().map(|p| p.value).sum();
    (!points.is_empty()).then(|| (sum / points.len() as f64, points.len()))
}

/// `average` with at least `least` days.
fn known(s: &Snapshot, m: HealthMetric, today: i64, n: i64, ago: i64, least: usize) -> Option<f64> {
    average(s, m, today, n, ago)
        .filter(|(_, count)| *count >= least)
        .map(|(v, _)| v)
}

/// The first `limit` of: sleep, steps, resting heart rate, workouts, weight.
pub(crate) fn insights(s: &Snapshot, today: i64, limit: usize) -> Vec<Insight> {
    [sleep, steps, resting_heart, workouts, weight]
        .into_iter()
        .filter_map(|f| f(s, today))
        .take(limit)
        .collect()
}

fn sleep(s: &Snapshot, today: i64) -> Option<Insight> {
    let m = HealthMetric::Sleep;
    let (week, usual) = (known(s, m, today, 7, 0, 3)?, known(s, m, today, 28, 7, 7)?);
    let diff = (week - usual) * 60.0;
    let sentence = if diff.abs() < 15.0 {
        format!(
            "Your sleep this week is close to your usual {}.",
            m.format(usual)
        )
    } else {
        let more = if diff > 0.0 { "more" } else { "less" };
        format!(
            "You slept {} {more} than usual each night this week.",
            duration(diff)
        )
    };
    Some(Insight {
        metric: m,
        sentence,
        comparison: Some((week, "This week", usual, "Usual")),
        trend: vec![],
    })
}

fn steps(s: &Snapshot, today: i64) -> Option<Insight> {
    let m = HealthMetric::Steps;
    let week = known(s, m, today, 7, 0, 3)?;
    let usual = known(s, m, today, 28, 7, 7).filter(|v| *v > 0.0)?;
    let percent = (week - usual) / usual * 100.0;
    let sentence = if percent.abs() < 5.0 {
        "You are walking about as much as usual this week.".into()
    } else {
        let more = if percent > 0.0 { "more" } else { "less" };
        format!(
            "You walked {}% {more} than usual this week.",
            percent.abs().round() as i64
        )
    };
    Some(Insight {
        metric: m,
        sentence,
        comparison: Some((week, "Daily average this week", usual, "Usual")),
        trend: vec![],
    })
}

fn trend(s: &Snapshot, m: HealthMetric, today: i64, back: i64) -> Vec<f64> {
    let points = days(s.days(m), m, today - back, today);
    points.into_iter().map(|p| p.value).collect()
}

fn resting_heart(s: &Snapshot, today: i64) -> Option<Insight> {
    let m = HealthMetric::RestingHeartRate;
    let (now, before) = (known(s, m, today, 7, 0, 3)?, known(s, m, today, 7, 28, 3)?);
    let sentence = if (now - before).abs() < 1.0 {
        format!("Your resting heart rate is steady at {}.", m.format(now))
    } else {
        format!(
            "Your resting heart rate is trending {}: {} this week, {} a month ago.",
            if now < before { "down" } else { "up" },
            m.format(now),
            m.format_bare(before)
        )
    };
    Some(Insight {
        metric: m,
        sentence,
        comparison: None,
        trend: trend(s, m, today, 34),
    })
}

fn workouts(s: &Snapshot, today: i64) -> Option<Insight> {
    let m = HealthMetric::Workouts;
    let count = |n, ago| average(s, m, today, n, ago).map_or(0, |(_, count)| count);
    let week = count(7, 0);
    let usual = count(28, 7) as f64 / 4.0;
    if week + usual.round() as usize == 0 {
        return None;
    }
    let times = match week {
        1 => "once".into(),
        2 => "twice".into(),
        n => format!("{n} times"),
    };
    let more = week as f64 - usual;
    let tail = if more.abs() < 0.75 {
        "as usual".into()
    } else {
        let more = if more > 0.0 { "more" } else { "less" };
        format!("{more} than your usual {}", short_number(usual))
    };
    Some(Insight {
        metric: m,
        sentence: format!("You worked out {times} this week, {tail}."),
        comparison: Some((week as f64, "This week", usual, "Usual week")),
        trend: vec![],
    })
}

fn weight(s: &Snapshot, today: i64) -> Option<Insight> {
    let m = HealthMetric::Weight;
    let diff = known(s, m, today, 14, 0, 3)? - known(s, m, today, 14, 90, 3)?;
    (diff.abs() >= 0.3).then(|| Insight {
        metric: m,
        sentence: format!(
            "Your weight is {} {} over the last 3 months.",
            if diff < 0.0 { "down" } else { "up" },
            m.format(diff.abs())
        ),
        comparison: None,
        trend: trend(s, m, today, 104),
    })
}

/// "40 min", "1 h 5 min".
pub(crate) fn duration(minutes: f64) -> String {
    HealthMetric::Sleep.format(minutes.abs() / 60.0)
}

/// No line ends between a number and its unit, nor between the hours and the minutes.
pub(crate) fn keep_units(sentence: &str) -> String {
    static UNIT: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(r"(\d) (h|min|bpm|kg|steps|ms|kcal|sessions)\b").expect("a constant pattern")
    });
    static HOURS: LazyLock<Regex> =
        LazyLock::new(|| Regex::new(r"\bh (\d)").expect("a constant pattern"));
    let s = UNIT.replace_all(sentence, "$1\u{A0}$2");
    HOURS.replace_all(&s, "h\u{A0}$1").into_owned()
}

/// The last day of a metric.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Latest {
    pub day: i64,
    pub value: f64,
    /// Average of the 30 days before; none under 5 days.
    pub usual: Option<f64>,
}

pub(crate) fn latest(s: &Snapshot, m: HealthMetric, today: i64) -> Option<Latest> {
    let all = days(s.days(m), m, i64::MIN, today);
    let last = all.last()?;
    let before: Vec<f64> = all
        .iter()
        .filter(|p| (last.day - 30..last.day).contains(&p.day))
        .map(|p| p.value)
        .collect();
    let usual = before.iter().sum::<f64>() / before.len() as f64;
    Some(Latest {
        day: last.day,
        value: last.value,
        usual: (before.len() >= 5).then_some(usual),
    })
}

pub(crate) fn value_on(s: &Snapshot, m: HealthMetric, day: i64) -> Option<f64> {
    days(s.days(m), m, day, day).first().map(|p| p.value)
}
