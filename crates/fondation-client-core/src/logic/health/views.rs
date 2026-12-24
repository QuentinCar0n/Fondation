//! What the page draws, ready (`HealthPage.swift`, `HealthSummary.swift`, `HealthTabs.swift`).
//! The page of a category is in [`super::detail`].

use super::insights::{Insight, Latest, insights, keep_units, latest, value_on};
use super::maths::{HealthRange, Snapshot, series};
use super::metrics::{
    HealthMetric, HealthMetricInfo, HealthSection, HealthSectionInfo, METRICS, SECTIONS, info,
    section_info, short_number,
};
use super::texts::HealthPlatform;
use crate::logic::charts::{
    ChartDelta, ChartHue, ChartValuePart, chart_delta, chart_minutes_parts,
};
use crate::logic::clock::LocalClock;
use crate::logic::dates::civil_from_days;
use crate::logic::machine_words::{machine_word, words};
use crate::logic::plan::counted;

pub(super) const DAY_MS: i64 = 86_400_000;
/// Writes the days, which have no zone.
const DAYS: LocalClock = LocalClock {
    now_ms: 0,
    utc_offset_min: 0,
    hour24: true,
};
const FLAT_BAND: f64 = 0.01;

/// "Today", "Yesterday", "Mon, Dec 14".
pub(super) fn day_label(day: i64, today: i64) -> String {
    match today - day {
        0 => "Today".into(),
        1 => "Yesterday".into(),
        _ => format!("{}, {}", weekday(day), month_day(day)),
    }
}

pub(super) fn weekday(day: i64) -> &'static str {
    DAYS.weekday(day * DAY_MS)
}

/// "Dec 14".
pub(super) fn month_day(day: i64) -> String {
    DAYS.month_day(day * DAY_MS)
}

/// "Nov 17 to Dec 16, 2026"; the first year only when it is another one.
pub(super) fn span(from: i64, to: i64) -> String {
    let same_year = civil_from_days(from).0 == civil_from_days(to).0;
    let first = if same_year {
        month_day(from)
    } else {
        DAYS.date(from * DAY_MS)
    };
    format!("{first} to {}", DAYS.date(to * DAY_MS))
}

/// "now", "5 minutes ago", "yesterday", "2 weeks ago".
pub(crate) fn ago(ms: i64, now_ms: i64) -> String {
    let s = (now_ms - ms).max(0) / 1000;
    let several = |n: i64, unit: &str| counted(n as usize, unit, &format!("{unit}s")) + " ago";
    match s {
        0 => "now".into(),
        1..60 => several(s, "second"),
        60..3600 => several(s / 60, "minute"),
        3600..86_400 => several(s / 3600, "hour"),
        _ => match s / 86_400 {
            1 => "yesterday".into(),
            d @ 2..7 => several(d, "day"),
            7..14 => "last week".into(),
            d @ 14..30 => several(d / 7, "week"),
            30..60 => "last month".into(),
            d @ 60..365 => several(d / 30, "month"),
            365..730 => "last year".into(),
            d => several(d / 365, "year"),
        },
    }
}

/// The value as numbers with their units, for a large text.
pub(super) fn parts(m: HealthMetric, v: f64) -> Vec<ChartValuePart> {
    if m == HealthMetric::Sleep {
        return chart_minutes_parts(v * 60.0);
    }
    vec![ChartValuePart {
        number: m.format_bare(v),
        unit: Some(info(m).unit),
    }]
}

pub(super) fn delta(m: HealthMetric, now: f64, usual: f64, label: Option<String>) -> ChartDelta {
    chart_delta(now, usual, m.higher_is_better(), FLAT_BAND, label)
}

/// A goal of today: a ring, and its line in the legend.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct HealthRing {
    pub metric: HealthMetric,
    /// "Sleep last night".
    pub title: String,
    pub hue: ChartHue,
    /// 0 without a value.
    pub value: f64,
    pub goal: f64,
    /// Empty: write "None yet".
    pub parts: Vec<ChartValuePart>,
    /// "/ 10,000 steps".
    pub goal_text: String,
    pub spoken: String,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct HealthToday {
    /// "Friday, Dec 18".
    pub date: String,
    pub rings: Vec<HealthRing>,
}

/// Two bars: this period and the usual one.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct HealthBars {
    pub current_label: String,
    pub current: f64,
    pub current_text: String,
    pub usual_label: String,
    pub usual: f64,
    pub usual_text: String,
}

/// A highlight: a sentence, with bars or a line under it.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct HealthHighlight {
    pub metric: HealthMetricInfo,
    pub sentence: String,
    pub bars: Option<HealthBars>,
    /// Empty without a line.
    pub trend: Vec<f64>,
}

/// A category on the home tab.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct HealthMetricCard {
    pub metric: HealthMetricInfo,
    /// "Yesterday"; none without data.
    pub date: Option<String>,
    /// Empty: write "No data".
    pub parts: Vec<ChartValuePart>,
    /// Against the usual level: "vs usual".
    pub delta: Option<ChartDelta>,
    /// The last 14 days with data of the month, bars or a line as `metric.is_total` says; empty
    /// under two.
    pub trend: Vec<f64>,
    pub spoken: String,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct HealthCardSection {
    pub section: HealthSectionInfo,
    pub cards: Vec<HealthMetricCard>,
}

/// A row of Records and of Agent access.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct HealthRecordRow {
    pub metric: HealthMetricInfo,
    /// "2025-11-14 to 2026-12-18", or "Nothing synced".
    pub dates: String,
    /// "400 days".
    pub count: String,
    /// Agents may read it.
    pub allowed: bool,
}

/// A read by an agent. Never a value.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct HealthReadRow {
    pub time: String,
    /// "Agent: Sleep (30d)".
    pub title: String,
    /// "Fri, Dec 18, refused".
    pub detail: String,
    pub allowed: bool,
    pub thread_id: Option<String>,
}

/// The tabs of the page. Chats: `health_chats`; the texts that do not change: `health_texts`.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct HealthPage {
    /// Without data: the empty card (`HealthTexts::empty_message`).
    pub has_data: bool,
    pub today: Option<HealthToday>,
    pub highlights: Vec<HealthHighlight>,
    /// Those with data.
    pub sections: Vec<HealthCardSection>,
    /// The fourteen categories.
    pub records: Vec<HealthRecordRow>,
    /// The first 40.
    pub reads: Vec<HealthReadRow>,
    /// "Apple Health on iPhone".
    pub source: String,
    /// "Last sync 5 minutes ago".
    pub synced: String,
    /// Under the home tab, with a lock.
    pub footnote: String,
}

/// The health store of the device that sent the days: "Apple Health on iPhone". Days of an iPhone
/// may be on the machine of an Android phone.
fn store_name(s: &Snapshot, platform: HealthPlatform) -> String {
    let apple = match &s.device {
        Some(d) => d.contains("iPhone") || d.contains("iPad"),
        None => platform == HealthPlatform::Desktop,
    };
    let store = if apple {
        "Apple Health"
    } else {
        "Health Connect"
    };
    match &s.device {
        Some(d) => format!("{store} on {d}"),
        None => store.into(),
    }
}

pub(crate) fn page(s: &Snapshot, platform: HealthPlatform, clock: LocalClock) -> HealthPage {
    let today = clock.today();
    let source = store_name(s, platform);
    let synced = (s.last_sync_ms > 0).then(|| ago(s.last_sync_ms, clock.now_ms));
    HealthPage {
        has_data: s.has_data(),
        today: today_view(s, today),
        highlights: insights(s, today, 4).into_iter().map(highlight).collect(),
        sections: SECTIONS
            .into_iter()
            .filter_map(|section| cards(s, section, today))
            .collect(),
        records: METRICS.into_iter().map(|m| record(s, m)).collect(),
        reads: reads(s, clock),
        footnote: match &synced {
            Some(when) => format!(
                "From {source}, synced {when}. Stored on this {mac} only.",
                mac = machine_word(None)
            ),
            None => words("Stored on your Mac only. Nothing goes to any cloud."),
        },
        synced: match synced {
            Some(when) => format!("Last sync {when}"),
            None => super::texts::health_texts(platform).not_synced,
        },
        source,
    }
}

fn today_view(s: &Snapshot, today: i64) -> Option<HealthToday> {
    use HealthMetric::{ExerciseMinutes, MindfulMinutes, Sleep, Steps};
    let last = if s.days(MindfulMinutes).is_empty() {
        ExerciseMinutes
    } else {
        MindfulMinutes
    };
    let rings: Vec<_> = [Steps, Sleep, last]
        .into_iter()
        .filter(|m| !s.days(*m).is_empty())
        .filter_map(|m| {
            let goal = m.goal()?;
            let value = value_on(s, m, today);
            let text = value.map_or("none yet".into(), |v| m.format(v));
            Some(HealthRing {
                metric: m,
                title: match m {
                    Sleep => "Sleep last night".into(),
                    MindfulMinutes => "Mindful".into(),
                    m => m.title().into(),
                },
                hue: m.section().hue(),
                value: value.unwrap_or(0.0),
                goal,
                parts: value.map_or(vec![], |v| match m {
                    Sleep => parts(m, v),
                    // The unit is with the goal.
                    _ => vec![ChartValuePart {
                        number: m.format_bare(v),
                        unit: None,
                    }],
                }),
                goal_text: match m {
                    Sleep => format!("/ {goal}\u{A0}h"),
                    m => format!("/ {}", m.format(goal)),
                },
                spoken: format!("{}, {text} of {}", m.title(), m.format(goal)),
            })
        })
        .collect();
    let names = [
        "Sunday",
        "Monday",
        "Tuesday",
        "Wednesday",
        "Thursday",
        "Friday",
        "Saturday",
    ];
    let name = names[(today + 4).rem_euclid(7) as usize];
    (!rings.is_empty()).then(|| HealthToday {
        date: format!("{name}, {}", month_day(today)),
        rings,
    })
}

fn highlight(i: Insight) -> HealthHighlight {
    let text = |v: f64| match i.metric {
        HealthMetric::Workouts => format!("{} sessions", short_number(v)),
        m => m.format(v),
    };
    HealthHighlight {
        metric: info(i.metric),
        sentence: keep_units(&i.sentence),
        bars: i
            .comparison
            .map(|(current, current_label, usual, usual_label)| HealthBars {
                current_label: current_label.into(),
                current,
                current_text: text(current),
                usual_label: usual_label.into(),
                usual,
                usual_text: text(usual),
            }),
        trend: if i.trend.len() > 1 { i.trend } else { vec![] },
    }
}

fn cards(s: &Snapshot, section: HealthSection, today: i64) -> Option<HealthCardSection> {
    let cards: Vec<_> = METRICS
        .into_iter()
        .filter(|m| m.section() == section && !s.days(*m).is_empty())
        .map(|m| card(s, m, today))
        .collect();
    (!cards.is_empty()).then(|| HealthCardSection {
        section: section_info(section),
        cards,
    })
}

fn card(s: &Snapshot, m: HealthMetric, today: i64) -> HealthMetricCard {
    let last = latest(s, m, today);
    let month = series(s.days(m), m, HealthRange::Month, today);
    let trend = &month[month.len().saturating_sub(14)..];
    let date = last.as_ref().map(|l| day_label(l.day, today));
    let against = |l: &Latest, label| l.usual.map(|u| delta(m, l.value, u, label));
    let spoken = match (&last, &date) {
        (Some(l), Some(date)) => {
            let usual = against(l, None).map_or(String::new(), |d| format!(", {}", d.spoken));
            format!("{}, {}, {date}{usual}", m.title(), m.format(l.value))
        }
        _ => format!("{}, no data", m.title()),
    };
    HealthMetricCard {
        metric: info(m),
        parts: last.as_ref().map_or(vec![], |l| parts(m, l.value)),
        delta: last
            .as_ref()
            .and_then(|l| against(l, Some("vs usual".into()))),
        trend: if trend.len() > 1 {
            trend.iter().map(|p| p.value).collect()
        } else {
            vec![]
        },
        date,
        spoken,
    }
}

fn record(s: &Snapshot, m: HealthMetric) -> HealthRecordRow {
    let days = s.days(m);
    HealthRecordRow {
        metric: info(m),
        dates: match (days.first(), days.last()) {
            (Some(a), Some(b)) => format!("{} to {}", a.date, b.date),
            _ => "Nothing synced".into(),
        },
        count: format!("{} days", days.len()),
        allowed: s.allowed(m),
    }
}

fn reads(s: &Snapshot, clock: LocalClock) -> Vec<HealthReadRow> {
    s.reads
        .iter()
        .take(40)
        .map(|r| {
            let names: Vec<_> = r
                .categories
                .iter()
                .filter_map(|c| Some(HealthMetric::from_wire(c)?.title()))
                .collect();
            let what = if names.is_empty() {
                "categories list".into()
            } else {
                names.join(", ")
            };
            let who = match r.tool.as_str() {
                "chat_context" => "Chat context",
                _ => "Agent",
            };
            let range = match r.range.as_str() {
                "" => String::new(),
                range => format!(" ({range})"),
            };
            let refused = if r.allowed { "" } else { ", refused" };
            HealthReadRow {
                time: clock.time(r.at_ms),
                title: format!("{who}: {what}{range}"),
                detail: format!(
                    "{}, {}{refused}",
                    clock.weekday(r.at_ms),
                    clock.month_day(r.at_ms)
                ),
                allowed: r.allowed,
                thread_id: r.thread_id.clone(),
            }
        })
        .collect()
}

/// The machine is away: "Updated 10:42 AM · Syncs with your Mac when it's back".
pub(crate) fn updated_note(updated_at_ms: Option<i64>, clock: LocalClock) -> String {
    let tail = words("Syncs with your Mac when it's back");
    let Some(ms) = updated_at_ms else {
        return tail;
    };
    let time = clock.time(ms);
    let when = if clock.day(ms) == clock.today() {
        time
    } else {
        format!("{} at {time}", clock.date(ms))
    };
    format!("Updated {when} · {tail}")
}
