//! The page of a category (`HealthDetail.swift`, `HealthDay.swift`, `HealthCharts.swift`).

use std::collections::BTreeMap;

use super::insights::{Latest, latest};
use super::maths::{HealthBucket, HealthRange, Point, Snapshot, compare, days, series, y_domain};
use super::metrics::{HealthMetric, HealthMetricInfo, info, number, short_number};
use super::views::{DAY_MS, HealthBars, day_label, delta, month_day, parts, span, weekday};
use crate::logic::charts::{
    ChartDelta, ChartDeltaDirection, ChartHue, ChartTrend, ChartTrendOptions, ChartTrendPoint,
    ChartTrendStyle, ChartValuePart, chart_ring_percent, chart_trend,
};
use crate::logic::dates::{civil_from_days, days_from_civil};

/// The picker above the chart; the default is `Month`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum HealthDetailRange {
    Day,
    Week,
    Month,
    SixMonths,
    Year,
}

impl HealthDetailRange {
    /// The range of its chart, and of the question asked from it.
    pub(crate) fn range(self) -> HealthRange {
        match self {
            Self::Day | Self::Week => HealthRange::Week,
            Self::Month => HealthRange::Month,
            Self::SixMonths => HealthRange::SixMonths,
            Self::Year => HealthRange::Year,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct HealthRangeChoice {
    pub range: HealthDetailRange,
    /// "6M".
    pub label: String,
    pub spoken: String,
    /// What `HealthModel::ask` takes for this choice.
    pub chart_range: HealthRange,
}

#[uniffi::export]
pub fn health_range_choices() -> Vec<HealthRangeChoice> {
    [
        (HealthDetailRange::Day, "D", "One day"),
        (HealthDetailRange::Week, "W", "One week"),
        (HealthDetailRange::Month, "M", "One month"),
        (HealthDetailRange::SixMonths, "6M", "Six months"),
        (HealthDetailRange::Year, "Y", "One year"),
    ]
    .map(|(range, label, spoken)| HealthRangeChoice {
        range,
        label: label.into(),
        spoken: spoken.into(),
        chart_range: range.range(),
    })
    .into()
}

/// The stages from the bottom of a bar to its top: key, title, hue.
const STAGES: [(&str, &str, ChartHue); 4] = [
    ("deep", "Deep", ChartHue::Purple),
    ("core", "Core", ChartHue::Blue),
    ("rem", "REM", ChartHue::Teal),
    ("awake", "Awake", ChartHue::Orange),
];

/// A bar of the chart, a row of "All data" and the text under the finger.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct HealthPointView {
    /// Days from 1970-01-01 (`LocalDate.ofEpochDay`): the first day of a week or a month.
    pub day: i64,
    /// "Yesterday", "Week of Dec 7", "December 2026".
    pub label: String,
    pub text: String,
    /// "Daily average, 5 days" or "52 to 71 bpm".
    pub note: Option<String>,
    /// Hours of the stages, in the order of `HealthChart::stages`; empty but for sleep.
    pub stages: Vec<f64>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct HealthTick {
    pub day: i64,
    pub label: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct HealthStageKey {
    pub title: String,
    pub hue: ChartHue,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct HealthChart {
    /// Dates are the midnight, in UTC, of `HealthPointView::day`. A bar goes over its whole day,
    /// week or month; a line is drawn at the start.
    pub trend: ChartTrend,
    pub style: ChartTrendStyle,
    /// As many as `trend.points`.
    pub points: Vec<HealthPointView>,
    /// The legend of sleep, whose bars are stacked; else empty.
    pub stages: Vec<HealthStageKey>,
    pub ticks: Vec<HealthTick>,
    pub goal: Option<f64>,
    /// "Goal 10,000 steps"; "Goal" for sleep.
    pub goal_label: Option<String>,
    /// "Only 2 readings in this range."
    pub few: Option<String>,
}

/// A part of a night or of the workouts, as a bar and a row.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct HealthPart {
    pub title: String,
    pub hue: ChartHue,
    /// Stages: of the whole night. Activities: of the longest one.
    pub fraction: f64,
    /// "1 h 12 min", "240 min".
    pub text: String,
    /// "17%", "5 sessions".
    pub note: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct HealthStat {
    pub title: String,
    pub text: String,
}

/// The day against the goal.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct HealthGoalView {
    pub value: f64,
    pub goal: f64,
    /// "84%", above "of goal".
    pub percent: String,
    /// "1,588 steps to go".
    pub sentence: String,
    /// "Daily goal 10,000 steps".
    pub caption: String,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct HealthUsualView {
    pub sentence: String,
    pub bars: HealthBars,
}

/// "Range that day": the lowest, the average and the highest.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct HealthBandView {
    pub low: Vec<ChartValuePart>,
    pub average: Vec<ChartValuePart>,
    pub high: Vec<ChartValuePart>,
    /// Place of the average between the two, from 0 to 1.
    pub position: f64,
}

/// Cards that are there only for `Day`.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct HealthDayCards {
    pub goal: Option<HealthGoalView>,
    /// "Compared with usual".
    pub usual: Option<HealthUsualView>,
    pub band: Option<HealthBandView>,
}

/// In the order of the page.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct HealthDetail {
    pub metric: HealthMetricInfo,
    /// "Daily average", "Last night".
    pub headline: String,
    /// Empty: `empty_title`, and nothing of the chart.
    pub parts: Vec<ChartValuePart>,
    /// "Yesterday", or "Nov 17 to Dec 16, 2026".
    pub dates: String,
    /// "+6.2% vs previous week".
    pub delta: Option<ChartDelta>,
    pub day: Option<HealthDayCards>,
    /// Of the range, or "Last 7 days" for a day.
    pub chart: Option<HealthChart>,
    pub empty_title: Option<String>,
    pub empty_message: Option<String>,
    /// Empty for a day.
    pub stats: Vec<HealthStat>,
    /// "Average night by stage" or "Stages"; "By activity" for the workouts.
    pub breakdown_title: Option<String>,
    /// Empty workouts: "No workouts in this range".
    pub breakdown: Vec<HealthPart>,
    /// "Ask about this" is off: "Allow Sleep in Accounts to ask about it."
    pub ask_refused: Option<String>,
}

pub(crate) fn detail(
    s: &Snapshot,
    m: HealthMetric,
    shown: HealthDetailRange,
    today: i64,
) -> HealthDetail {
    let mut out = match shown {
        HealthDetailRange::Day => day_view(s, m, today),
        _ => range_view(s, m, shown.range(), today),
    };
    out.ask_refused =
        (!s.allowed(m)).then(|| format!("Allow {} in Accounts to ask about it.", m.title()));
    out
}

fn empty(m: HealthMetric) -> HealthDetail {
    HealthDetail {
        metric: info(m),
        headline: String::new(),
        parts: vec![],
        dates: String::new(),
        delta: None,
        day: None,
        chart: None,
        empty_title: None,
        empty_message: None,
        stats: vec![],
        breakdown_title: None,
        breakdown: vec![],
        ask_refused: None,
    }
}

fn range_view(s: &Snapshot, m: HealthMetric, range: HealthRange, today: i64) -> HealthDetail {
    let all = s.days(m);
    let from = range.start(today);
    let points = series(all, m, range, today);
    let c = compare(all, m, range, today);
    let mut out = HealthDetail {
        headline: if m.is_total() {
            "Daily average"
        } else {
            "Average"
        }
        .into(),
        parts: c.current.average.map_or(vec![], |v| parts(m, v)),
        dates: span(from, today),
        delta: c
            .current
            .average
            .zip(c.previous.average)
            .map(|(a, b)| delta(m, a, b, Some(format!("vs {}", range.previous())))),
        ..empty(m)
    };
    if points.is_empty() {
        out.empty_title = Some(format!("No {} in this range", m.title().to_lowercase()));
        out.empty_message = Some("Try a longer range, or sync from your phone.".into());
    } else {
        let goal = m
            .goal()
            .filter(|_| m == HealthMetric::Sleep || range.bucket() == HealthBucket::Day);
        let few = (points.len() < 3).then(|| {
            let readings = if points.len() == 1 {
                "reading"
            } else {
                "readings"
            };
            format!("Only {} {readings} in this range.", points.len())
        });
        out.chart = Some(HealthChart {
            few,
            ticks: ticks(range, &points),
            ..chart(m, &points, range.bucket(), goal, None, today)
        });
    }

    let stat = |title: &str, text: String| HealthStat {
        title: title.into(),
        text,
    };
    let value = |v: Option<f64>| v.map_or("None".into(), |v| m.format(v));
    out.stats = vec![
        stat("Low", value(c.current.low)),
        stat("Average", value(c.current.average)),
        stat("High", value(c.current.high)),
    ];
    if let Some(total) = c.current.total.filter(|_| m != HealthMetric::Sleep) {
        out.stats.push(stat("Total", m.format(total)));
    }
    let every_day = days(all, m, from, today);
    if let Some(goal) = m.goal() {
        let met = every_day.iter().filter(|p| p.value >= goal).count();
        let text = format!("{met} of {} days", c.current.days);
        out.stats.push(stat("Goal met", text));
    }
    let text = format!("{} of {}", c.current.days, range.days());
    out.stats.push(stat("Days with data", text));

    match m {
        HealthMetric::Sleep => {
            out.breakdown_title = Some("Average night by stage".into());
            let n = points.len().max(1) as f64;
            out.breakdown = stages(|key| points.iter().map(|p| part(p, key)).sum::<f64>() / n);
        }
        HealthMetric::Workouts => {
            out.breakdown_title = Some("By activity".into());
            out.breakdown = activities(&every_day);
        }
        _ => {}
    }
    out
}

fn day_view(s: &Snapshot, m: HealthMetric, today: i64) -> HealthDetail {
    let Some(l) = latest(s, m, today) else {
        return HealthDetail {
            empty_title: Some(format!("No {} yet", m.title().to_lowercase())),
            empty_message: Some("Sync from your phone to see this day.".into()),
            ..empty(m)
        };
    };
    let week = days(s.days(m), m, l.day - 6, l.day);
    let that_day = week.last();
    let mut out = HealthDetail {
        headline: match m {
            HealthMetric::Sleep => "Last night",
            m if m.is_total() => "Total",
            _ => "Latest",
        }
        .into(),
        parts: parts(m, l.value),
        dates: day_label(l.day, today),
        day: Some(HealthDayCards {
            goal: m.goal().map(|goal| goal_view(m, l.value, goal)),
            usual: l.usual.map(|usual| usual_view(m, &l, usual, today)),
            band: that_day.filter(|_| !m.is_total()).and_then(|p| {
                let (low, high) = (p.low?, p.high?);
                (high > low).then(|| HealthBandView {
                    low: parts(m, low),
                    average: parts(m, p.value),
                    high: parts(m, high),
                    position: (p.value - low) / (high - low).max(0.0001),
                })
            }),
        }),
        ..empty(m)
    };
    if let Some(p) = that_day.filter(|_| m == HealthMetric::Sleep) {
        out.breakdown_title = Some("Stages".into());
        out.breakdown = stages(|key| part(p, key));
    }
    let ticks = (l.day - 6..=l.day)
        .map(|day| HealthTick {
            day,
            label: weekday(day)[..1].into(),
        })
        .collect();
    out.chart = Some(HealthChart {
        ticks,
        // The week of a night has no stages: they are in their own card.
        stages: vec![],
        ..chart(m, &week, HealthBucket::Day, m.goal(), Some(l.day), today)
    });
    out
}

fn goal_view(m: HealthMetric, value: f64, goal: f64) -> HealthGoalView {
    HealthGoalView {
        value,
        goal,
        percent: format!("{}%", chart_ring_percent(value, goal)),
        sentence: if value >= goal {
            "Goal reached".into()
        } else {
            format!("{} to go", m.format(goal - value))
        },
        caption: format!("Daily goal {}", m.format(goal)),
    }
}

fn usual_view(m: HealthMetric, l: &Latest, usual: f64, today: i64) -> HealthUsualView {
    let d = delta(m, l.value, usual, None);
    let percent = d.percent_text.trim_start_matches(['+', '-']);
    HealthUsualView {
        sentence: match d.direction {
            ChartDeltaDirection::Flat => "About the same as usual.".into(),
            ChartDeltaDirection::Up => format!("{percent} above your usual level."),
            ChartDeltaDirection::Down => format!("{percent} below your usual level."),
        },
        bars: HealthBars {
            current_label: day_label(l.day, today),
            current: l.value,
            current_text: m.format(l.value),
            usual_label: "Usual, 30 days".into(),
            usual,
            usual_text: m.format(usual),
        },
    }
}

fn part(p: &Point, key: &str) -> f64 {
    p.parts.get(key).copied().unwrap_or(0.0)
}

fn stages(hours: impl Fn(&str) -> f64) -> Vec<HealthPart> {
    let all = STAGES.map(|(key, title, hue)| (title, hue, hours(key)));
    let total = all.iter().map(|s| s.2).sum::<f64>().max(0.01);
    all.map(|(title, hue, hours)| HealthPart {
        title: title.into(),
        hue,
        fraction: hours / total,
        text: HealthMetric::Sleep.format(hours),
        note: format!("{}%", number(hours / total * 100.0, 0)),
    })
    .into()
}

/// The longest first.
fn activities(days: &[Point]) -> Vec<HealthPart> {
    let mut sums: BTreeMap<&str, (f64, u32)> = BTreeMap::new();
    for (k, v) in days.iter().flat_map(|p| &p.parts) {
        let e = sums.entry(k).or_default();
        *e = (e.0 + v, e.1 + 1);
    }
    let mut rows: Vec<_> = sums.into_iter().collect();
    rows.sort_by(|a, b| b.1.0.total_cmp(&a.1.0));
    let top = rows.first().map_or(1.0, |r| r.1.0);
    rows.into_iter()
        .map(|(name, (minutes, days))| HealthPart {
            title: name.into(),
            hue: ChartHue::Green,
            fraction: if top > 0.0 { minutes / top } else { 0.0 },
            text: format!("{} min", number(minutes, 0)),
            note: format!("{days} sessions"),
        })
        .collect()
}

fn bucket_label(day: i64, bucket: HealthBucket, today: i64) -> String {
    match bucket {
        HealthBucket::Day => day_label(day, today),
        HealthBucket::Week => format!("Week of {}", month_day(day)),
        HealthBucket::Month => {
            let (year, month, _) = civil_from_days(day);
            format!("{} {year}", MONTHS[(month - 1) as usize])
        }
    }
}

const MONTHS: [&str; 12] = [
    "January",
    "February",
    "March",
    "April",
    "May",
    "June",
    "July",
    "August",
    "September",
    "October",
    "November",
    "December",
];

fn chart(
    m: HealthMetric,
    points: &[Point],
    bucket: HealthBucket,
    goal: Option<f64>,
    selected: Option<i64>,
    today: i64,
) -> HealthChart {
    let style = if m.is_total() {
        ChartTrendStyle::Bar
    } else {
        ChartTrendStyle::Line
    };
    let stacked = m == HealthMetric::Sleep && selected.is_none();
    let mut trend = chart_trend(
        points
            .iter()
            .map(|p| ChartTrendPoint {
                date_ms: p.day * DAY_MS,
                value: p.value,
                low: p.low,
                high: p.high,
            })
            .collect(),
        ChartTrendOptions {
            style,
            zero_based: Some(m.is_total()),
            shows_average: !stacked,
            goal,
            selection_ms: selected.map(|d| d * DAY_MS),
        },
    );
    if stacked {
        (trend.y_min, trend.y_max) = y_domain(points, m);
    }
    HealthChart {
        trend,
        style,
        points: points
            .iter()
            .map(|p| HealthPointView {
                day: p.day,
                label: bucket_label(p.day, bucket, today),
                text: m.format(p.value),
                note: match (p.low, p.high) {
                    _ if bucket != HealthBucket::Day => {
                        Some(format!("Daily average, {} days", p.days))
                    }
                    (Some(low), Some(high)) if low != high => {
                        Some(format!("{} to {}", m.format_bare(low), m.format(high)))
                    }
                    _ => None,
                },
                stages: if stacked {
                    STAGES.map(|(key, ..)| part(p, key)).into()
                } else {
                    vec![]
                },
            })
            .collect(),
        stages: if stacked {
            STAGES
                .map(|(_, title, hue)| HealthStageKey {
                    title: title.into(),
                    hue,
                })
                .into()
        } else {
            vec![]
        },
        ticks: vec![],
        goal,
        goal_label: goal.map(|g| match m {
            HealthMetric::Sleep => "Goal".into(),
            m => format!("Goal {}", m.format(g)),
        }),
        few: None,
    }
}

/// Every day of a week, every 7 days of a month, else the first days of the months.
fn ticks(range: HealthRange, points: &[Point]) -> Vec<HealthTick> {
    let (Some(first), Some(last)) = (points.first(), points.last()) else {
        return vec![];
    };
    let (first, last) = (first.day, last.day);
    let tick = |day: i64, label: String| HealthTick { day, label };
    let months = |step: i64| {
        let (y, m, d) = civil_from_days(first);
        let start = y * 12 + m - 1 + i64::from(d > 1);
        (start..)
            .step_by(step as usize)
            .map(|n| days_from_civil(n.div_euclid(12), n.rem_euclid(12) + 1, 1))
            .take_while(|day| *day <= last)
            .map(|day| tick(day, month_day(day)[..3].into()))
            .collect()
    };
    match range {
        HealthRange::Week => (first..=last).map(|d| tick(d, weekday(d).into())).collect(),
        HealthRange::Month => (first..=last)
            .step_by(7)
            .map(|d| tick(d, month_day(d)))
            .collect(),
        HealthRange::SixMonths => months(1),
        HealthRange::Year => months(2),
    }
}

/// A value of the vertical axis: "8 h", "10,000", "81.5".
#[uniffi::export]
pub fn health_axis_text(metric: HealthMetric, value: f64) -> String {
    match metric {
        HealthMetric::Sleep => format!("{} h", number(value, 0)),
        _ => short_number(value),
    }
}
