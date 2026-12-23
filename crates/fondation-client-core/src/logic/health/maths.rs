//! Series, averages and comparisons (`HealthMath.swift`). A day is a number of days from
//! 1970-01-01.

use std::collections::{BTreeMap, HashMap};

use serde_json::{Map, Value, json};

use super::metrics::{HealthMetric, METRICS};
use crate::logic::dates::{civil_from_days, days_from_civil, parse_day};
use crate::logic::fields::Fields;
use crate::logic::swift;
use crate::logic::viewer::json_number;

/// The ranges of a chart.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum HealthRange {
    Week,
    Month,
    SixMonths,
    Year,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum HealthBucket {
    Day,
    Week,
    Month,
}

impl HealthRange {
    pub(crate) fn days(self) -> i64 {
        match self {
            Self::Week => 7,
            Self::Month => 30,
            Self::SixMonths => 182,
            Self::Year => 365,
        }
    }

    pub(crate) fn bucket(self) -> HealthBucket {
        match self {
            Self::Week | Self::Month => HealthBucket::Day,
            Self::SixMonths => HealthBucket::Week,
            Self::Year => HealthBucket::Month,
        }
    }

    pub(crate) fn previous(self) -> &'static str {
        match self {
            Self::Week => "previous week",
            Self::Month => "previous 30 days",
            Self::SixMonths => "previous 6 months",
            Self::Year => "previous year",
        }
    }

    pub(crate) fn wire(self) -> &'static str {
        match self {
            Self::Week => "7d",
            Self::Month => "30d",
            Self::SixMonths => "6m",
            Self::Year => "1y",
        }
    }

    /// First day of the range that ends on `today`, both included.
    pub(crate) fn start(self, today: i64) -> i64 {
        today - (self.days() - 1)
    }
}

pub(crate) fn day_key(day: i64) -> String {
    let (y, m, d) = civil_from_days(day);
    format!("{y:04}-{m:02}-{d:02}")
}

fn bucket_start(day: i64, bucket: HealthBucket) -> i64 {
    match bucket {
        HealthBucket::Day => day,
        // 1970-01-01 was a Thursday.
        HealthBucket::Week => day - (day + 3).rem_euclid(7),
        HealthBucket::Month => {
            let (y, m, _) = civil_from_days(day);
            days_from_civil(y, m, 1)
        }
    }
}

/// One day of a category as the machine keeps it: sleep in minutes.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Day {
    pub date: String,
    pub value: f64,
    pub min: Option<f64>,
    pub max: Option<f64>,
    pub count: Option<i64>,
    /// Minutes of each stage of the night, or of each activity.
    pub parts: BTreeMap<String, f64>,
}

impl Day {
    fn read(f: Fields) -> Option<Self> {
        let parts = f.object("parts").map(|p| {
            p.0.iter()
                .filter_map(|(k, v)| Some((k.clone(), v.as_f64()?)))
                .collect()
        });
        Some(Day {
            date: f.text("date")?,
            value: f.number("value")?,
            min: f.number("min"),
            max: f.number("max"),
            count: f.int("count"),
            parts: parts.unwrap_or_default(),
        })
    }

    pub(crate) fn json(&self) -> Value {
        let mut o = json!({"date": self.date, "value": json_number(self.value)});
        let mut put = |key: &str, v: Option<Value>| {
            if let Some(v) = v {
                o[key] = v;
            }
        };
        put("min", self.min.map(json_number));
        put("max", self.max.map(json_number));
        put("count", self.count.map(Value::from));
        let parts: Map<String, Value> = self
            .parts
            .iter()
            .map(|(k, v)| (k.clone(), json_number(*v)))
            .collect();
        put("parts", (!parts.is_empty()).then_some(Value::Object(parts)));
        o
    }
}

#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Category {
    pub allowed: bool,
    pub days: Vec<Day>,
}

/// A read by an agent or a chat. Never a value.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Read {
    pub at_ms: i64,
    pub thread_id: Option<String>,
    pub tool: String,
    pub categories: Vec<String>,
    pub range: String,
    pub allowed: bool,
}

/// `GET /api/health-data`.
#[derive(Debug, Clone, Default, PartialEq)]
pub(crate) struct Snapshot {
    pub version: u64,
    pub enabled: bool,
    pub last_sync_ms: i64,
    pub device: Option<String>,
    pub categories: HashMap<HealthMetric, Category>,
    pub reads: Vec<Read>,
}

impl Snapshot {
    pub fn parse(json: &str) -> Option<Self> {
        Self::read(Fields(&swift::json_object(json)?))
    }

    pub fn read(f: Fields) -> Option<Self> {
        let categories = f.list("categories", |f| {
            let days = f.list("days", Day::read)?;
            Some((
                // A category this version does not know is left out.
                HealthMetric::from_wire(&f.text("id")?),
                Category {
                    allowed: f.flag("allowed")?,
                    days,
                },
            ))
        })?;
        Some(Snapshot {
            version: f.int("version")?.try_into().ok()?,
            enabled: f.flag("enabled")?,
            last_sync_ms: f.int("lastSyncMs")?,
            device: f.text("device"),
            categories: categories
                .into_iter()
                .filter_map(|(m, c)| Some((m?, c)))
                .collect(),
            reads: f.list("reads", |f| {
                Some(Read {
                    at_ms: f.int("atMs")?,
                    thread_id: f.text("threadId"),
                    tool: f.text("tool")?,
                    categories: f.texts("categories")?,
                    range: f.text("range")?,
                    allowed: f.flag("allowed")?,
                })
            })?,
        })
    }

    pub fn json(&self) -> Value {
        let categories: Vec<_> = METRICS
            .into_iter()
            .filter_map(|m| Some((m, self.categories.get(&m)?)))
            .map(|(m, c)| {
                json!({"id": m.wire(), "allowed": c.allowed,
                    "days": c.days.iter().map(Day::json).collect::<Vec<_>>()})
            })
            .collect();
        let reads: Vec<_> = self
            .reads
            .iter()
            .map(|r| {
                json!({"atMs": r.at_ms, "threadId": r.thread_id, "tool": r.tool,
                    "categories": r.categories, "range": r.range, "allowed": r.allowed})
            })
            .collect();
        json!({"version": self.version, "enabled": self.enabled, "lastSyncMs": self.last_sync_ms,
            "device": self.device, "categories": categories, "reads": reads})
    }

    pub fn days(&self, m: HealthMetric) -> &[Day] {
        self.categories.get(&m).map_or(&[], |c| &c.days)
    }

    pub fn allowed(&self, m: HealthMetric) -> bool {
        self.categories.get(&m).is_some_and(|c| c.allowed)
    }

    pub fn has_data(&self) -> bool {
        self.categories.values().any(|c| !c.days.is_empty())
    }

    /// The category, made when it is not there.
    pub fn category(&mut self, m: HealthMetric) -> &mut Category {
        self.categories.entry(m).or_insert(Category {
            allowed: false,
            days: vec![],
        })
    }
}

/// A point of a chart, in display units.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Point {
    pub day: i64,
    pub value: f64,
    pub low: Option<f64>,
    pub high: Option<f64>,
    /// Days with data behind it.
    pub days: u32,
    pub parts: BTreeMap<String, f64>,
}

/// The days from `from` to `to`, both included, the oldest first.
pub(crate) fn days(all: &[Day], m: HealthMetric, from: i64, to: i64) -> Vec<Point> {
    let mut out: Vec<Point> = all
        .iter()
        .filter_map(|d| {
            let day = parse_day(&d.date).filter(|day| (from..=to).contains(day))?;
            Some(Point {
                day,
                value: m.display(d.value),
                low: d.min.map(|v| m.display(v)),
                high: d.max.map(|v| m.display(v)),
                days: 1,
                parts: d
                    .parts
                    .iter()
                    .map(|(k, v)| (k.clone(), m.display(*v)))
                    .collect(),
            })
        })
        .collect();
    out.sort_by_key(|p| p.day);
    out
}

fn lowest(points: &[Point]) -> Option<f64> {
    points
        .iter()
        .map(|p| p.low.unwrap_or(p.value))
        .reduce(f64::min)
}

fn highest(points: &[Point]) -> Option<f64> {
    points
        .iter()
        .map(|p| p.high.unwrap_or(p.value))
        .reduce(f64::max)
}

/// The days of a range, or an average day per week or month.
pub(crate) fn series(all: &[Day], m: HealthMetric, range: HealthRange, today: i64) -> Vec<Point> {
    let points = days(all, m, range.start(today), today);
    if range.bucket() == HealthBucket::Day {
        return points;
    }
    points
        .chunk_by(|a, b| bucket_start(a.day, range.bucket()) == bucket_start(b.day, range.bucket()))
        .map(|g| {
            let n = g.len() as f64;
            let mut parts = BTreeMap::new();
            for (k, v) in g.iter().flat_map(|p| &p.parts) {
                *parts.entry(k.clone()).or_default() += v / n;
            }
            Point {
                day: bucket_start(g[0].day, range.bucket()),
                value: g.iter().map(|p| p.value).sum::<f64>() / n,
                low: lowest(g),
                high: highest(g),
                days: g.len() as u32,
                parts,
            }
        })
        .collect()
}

#[derive(Debug, Clone, Default, PartialEq)]
pub(crate) struct Stats {
    pub days: usize,
    pub average: Option<f64>,
    pub low: Option<f64>,
    pub high: Option<f64>,
    /// Of the days that add up.
    pub total: Option<f64>,
}

pub(crate) fn stats(points: &[Point], m: HealthMetric) -> Stats {
    if points.is_empty() {
        return Stats::default();
    }
    let values = || points.iter().map(|p| p.value);
    let sum: f64 = values().sum();
    let (low, high) = if m.is_total() {
        (values().reduce(f64::min), values().reduce(f64::max))
    } else {
        (lowest(points), highest(points))
    };
    Stats {
        days: points.len(),
        average: Some(sum / points.len() as f64),
        low,
        high,
        total: m.is_total().then_some(sum),
    }
}

#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Comparison {
    pub current: Stats,
    pub previous: Stats,
    /// Of the averages.
    pub change_percent: Option<f64>,
}

/// A range against the one of the same length just before, on the days themselves.
pub(crate) fn compare(all: &[Day], m: HealthMetric, range: HealthRange, today: i64) -> Comparison {
    let from = range.start(today);
    let current = stats(&days(all, m, from, today), m);
    let previous = stats(&days(all, m, range.start(from - 1), from - 1), m);
    let change_percent = match (current.average, previous.average) {
        (Some(a), Some(b)) if b.abs() > f64::EPSILON => Some((a - b) / b * 100.0),
        _ => None,
    };
    Comparison {
        current,
        previous,
        change_percent,
    }
}

/// The band of the vertical axis: from zero with room for the goal, or around the measures.
pub(crate) fn y_domain(points: &[Point], m: HealthMetric) -> (f64, f64) {
    let (Some(top), Some(bottom)) = (
        highest(points).into_iter().chain(m.goal()).reduce(f64::max),
        lowest(points),
    ) else {
        return (0.0, 1.0);
    };
    if m == HealthMetric::Sleep && points.iter().any(|p| !p.parts.is_empty()) {
        // The stages are stacked, awake included.
        let stacked = points.iter().map(|p| p.parts.values().sum::<f64>());
        return (0.0, (stacked.fold(0.0, f64::max) * 1.1).max(10.0));
    }
    if m.is_total() {
        return (0.0, (top * 1.1).max(1.0));
    }
    let span = (top - bottom).max((top.abs() * 0.02).max(1.0));
    ((bottom - span * 0.15).max(0.0), top + span * 0.15)
}
