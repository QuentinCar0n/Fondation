//! Health (like the Health section of the Claude apps): daily summaries of the user's Apple
//! Health data, kept on the user's own Mac and readable by agents only where the user allows.
//!
//! The iPhone app reads HealthKit (read only), computes one value per day and category on the
//! phone, and sends those summaries here over the Fondation Connect tunnel. Raw samples never
//! leave the phone; nothing goes to any cloud. The daemon keeps them in `health.json` of its data
//! dir (13 months at most) and serves them to the apps:
//!
//! - `GET    /api/health-data`: settings, synced days per category, the agent read log;
//! - `PUT    /api/health-data/settings`: `{ enabled?, access?: { category: bool } }`;
//! - `POST   /api/health-data/sync`: `{ device, days: { category: [day] } }` (refused while off);
//! - `DELETE /api/health-data/data`: forgets every synced day and the read log;
//! - `GET    /api/health-data/summary?category=&range=`: the summary agents get, under the same
//!   consent and read log as the `health_summary` tool (403 while off or not allowed);
//! - `GET    /api/health-data/context?range=&category=`: the text attached to "Ask about my health".
//!
//! Agents read through the `fondation-health` MCP server (`mcp.rs`), given to a session only
//! while Health is on and at least one category is allowed. Every read is logged here (what and
//! when, never values) and shown on the Health page. Values are never written to logs.

pub mod mcp;
#[cfg(test)]
mod tests;

use std::collections::{BTreeMap, HashMap};
use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock};

use axum::extract::{Query, State};
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post, put};
use axum::{Json, Router};
use chrono::{Datelike, Duration as Days, NaiveDate};
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::{FondationRuntime, now_ms};

/// Days kept per category (13 months: a full year plus the month before it).
pub const KEEP_DAYS: i64 = 400;
/// Agent and chat reads kept in the log.
pub const MAX_READS: usize = 300;

/// How a category's days combine over a period.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    /// A daily total (steps, minutes, energy): the period has a total and a daily average.
    Total,
    /// A measurement (heart rate, weight): average, lowest, highest, latest.
    Measure,
}

/// One health category: id (as the apps send it), label, unit, kind.
#[derive(Debug, Clone, Copy)]
pub struct Category {
    pub id: &'static str,
    pub label: &'static str,
    pub unit: &'static str,
    pub kind: Kind,
}

pub const CATEGORIES: &[Category] = &[
    Category {
        id: "steps",
        label: "Steps",
        unit: "steps",
        kind: Kind::Total,
    },
    Category {
        id: "activeEnergy",
        label: "Active energy",
        unit: "kcal",
        kind: Kind::Total,
    },
    Category {
        id: "exerciseMinutes",
        label: "Exercise",
        unit: "min",
        kind: Kind::Total,
    },
    Category {
        id: "restingHeartRate",
        label: "Resting heart rate",
        unit: "bpm",
        kind: Kind::Measure,
    },
    Category {
        id: "hrv",
        label: "Heart rate variability",
        unit: "ms",
        kind: Kind::Measure,
    },
    Category {
        id: "walkingHeartRate",
        label: "Walking heart rate",
        unit: "bpm",
        kind: Kind::Measure,
    },
    Category {
        id: "heartRate",
        label: "Heart rate",
        unit: "bpm",
        kind: Kind::Measure,
    },
    Category {
        id: "sleep",
        label: "Sleep",
        unit: "min",
        kind: Kind::Total,
    },
    Category {
        id: "weight",
        label: "Weight",
        unit: "kg",
        kind: Kind::Measure,
    },
    Category {
        id: "bodyFat",
        label: "Body fat",
        unit: "%",
        kind: Kind::Measure,
    },
    Category {
        id: "leanBodyMass",
        label: "Lean body mass",
        unit: "kg",
        kind: Kind::Measure,
    },
    Category {
        id: "waist",
        label: "Waist",
        unit: "cm",
        kind: Kind::Measure,
    },
    Category {
        id: "mindfulMinutes",
        label: "Mindful minutes",
        unit: "min",
        kind: Kind::Total,
    },
    Category {
        id: "workouts",
        label: "Workouts",
        unit: "min",
        kind: Kind::Total,
    },
];

pub fn category(id: &str) -> Option<&'static Category> {
    CATEGORIES.iter().find(|c| c.id == id)
}

/// One day of one category, as computed on the phone.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Day {
    /// `YYYY-MM-DD`, the phone's local calendar day.
    pub date: String,
    pub value: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub min: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max: Option<f64>,
    /// Workouts that day, sessions in a reading.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub count: Option<u32>,
    /// Sleep stages (`deep`, `core`, `rem`, `awake`, minutes) or workout types (minutes).
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub parts: BTreeMap<String, f64>,
}

/// One read of health data by an agent or a chat (never its values).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Read {
    pub at_ms: i64,
    #[serde(default)]
    pub thread_id: Option<String>,
    /// `health_summary`, `health_categories`, `chat_context`.
    pub tool: String,
    #[serde(default)]
    pub categories: Vec<String>,
    #[serde(default)]
    pub range: String,
    /// False when Health was off or a category was not allowed: nothing was returned.
    pub allowed: bool,
}

#[derive(Debug, Default, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Saved {
    #[serde(default)]
    version: u64,
    #[serde(default)]
    enabled: bool,
    /// Categories agents may read. Missing means no.
    #[serde(default)]
    access: BTreeMap<String, bool>,
    /// Category to its days, sorted by date.
    #[serde(default)]
    days: BTreeMap<String, Vec<Day>>,
    #[serde(default)]
    last_sync_ms: i64,
    #[serde(default)]
    device: Option<String>,
    #[serde(default)]
    reads: Vec<Read>,
}

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SettingsPatch {
    pub enabled: Option<bool>,
    pub access: Option<BTreeMap<String, bool>>,
}

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncBody {
    #[serde(default)]
    pub device: Option<String>,
    #[serde(default)]
    pub days: BTreeMap<String, Vec<Day>>,
}

#[derive(Debug, PartialEq)]
pub enum SyncError {
    Off,
    Invalid(Vec<String>),
}

/// Health data of one data dir.
pub struct HealthStore {
    path: PathBuf,
    inner: Mutex<Saved>,
}

pub fn parse_date(s: &str) -> Option<NaiveDate> {
    if s.len() != 10 {
        return None;
    }
    NaiveDate::parse_from_str(s, "%Y-%m-%d").ok()
}

fn valid_number(v: f64) -> bool {
    v.is_finite() && (0.0..1_000_000.0).contains(&v)
}

fn round1(v: f64) -> f64 {
    (v * 10.0).round() / 10.0
}

impl HealthStore {
    pub fn open(data_dir: &Path) -> Self {
        let path = data_dir.join("health.json");
        let saved = std::fs::read(&path)
            .ok()
            .and_then(|b| serde_json::from_slice::<Saved>(&b).ok())
            .unwrap_or_default();
        Self {
            path,
            inner: Mutex::new(saved),
        }
    }

    fn persist(&self, saved: &Saved) {
        let Ok(bytes) = serde_json::to_vec(saved) else {
            return;
        };
        #[cfg(windows)]
        {
            let _ = fondation_platform::secret_file::write_private(&self.path, &bytes);
        }
        #[cfg(unix)]
        let tmp = self.path.with_extension("json.tmp");
        #[cfg(unix)]
        if std::fs::write(&tmp, bytes).is_ok() {
            // Health data: readable by the user only.
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let _ = std::fs::set_permissions(&tmp, std::fs::Permissions::from_mode(0o600));
            }
            let _ = std::fs::rename(&tmp, &self.path);
        }
    }

    pub fn enabled(&self) -> bool {
        self.inner.lock().enabled
    }

    #[cfg(test)]
    pub fn allowed(&self, category: &str) -> bool {
        let s = self.inner.lock();
        s.enabled && s.access.get(category).copied().unwrap_or(false)
    }

    /// Categories agents may read now (none while Health is off).
    pub fn allowed_categories(&self) -> Vec<&'static str> {
        let s = self.inner.lock();
        if !s.enabled {
            return Vec::new();
        }
        CATEGORIES
            .iter()
            .filter(|c| s.access.get(c.id).copied().unwrap_or(false))
            .map(|c| c.id)
            .collect()
    }

    /// The page's state: settings, every synced day, the read log (newest first).
    pub fn state(&self) -> Value {
        let s = self.inner.lock();
        let categories: Vec<Value> = CATEGORIES
            .iter()
            .map(|c| {
                json!({
                    "id": c.id,
                    "label": c.label,
                    "unit": c.unit,
                    "allowed": s.access.get(c.id).copied().unwrap_or(false),
                    "days": s.days.get(c.id).cloned().unwrap_or_default(),
                })
            })
            .collect();
        let reads: Vec<&Read> = s.reads.iter().rev().take(100).collect();
        json!({
            "version": s.version,
            "enabled": s.enabled,
            "lastSyncMs": s.last_sync_ms,
            "device": s.device,
            "categories": categories,
            "reads": reads,
        })
    }

    pub fn set_settings(&self, patch: SettingsPatch) -> Result<(), Vec<String>> {
        let mut s = self.inner.lock();
        if let Some(access) = &patch.access {
            let unknown: Vec<String> = access
                .keys()
                .filter(|k| category(k).is_none())
                .map(|k| format!("unknown category {k}"))
                .collect();
            if !unknown.is_empty() {
                return Err(unknown);
            }
        }
        if let Some(enabled) = patch.enabled {
            s.enabled = enabled;
        }
        if let Some(access) = patch.access {
            for (k, v) in access {
                s.access.insert(k, v);
            }
        }
        s.version += 1;
        self.persist(&s);
        Ok(())
    }

    /// Merges days from the phone: a day sent again replaces the stored one.
    pub fn sync(&self, body: SyncBody, now: i64, today: NaiveDate) -> Result<usize, SyncError> {
        let mut errors = Vec::new();
        for (cat, days) in &body.days {
            if category(cat).is_none() {
                errors.push(format!("unknown category {cat}"));
                continue;
            }
            if days.len() as i64 > KEEP_DAYS {
                errors.push(format!("{cat}: at most {KEEP_DAYS} days per sync"));
            }
            for d in days {
                let ok_date = parse_date(&d.date).is_some_and(|x| x <= today + Days::days(1));
                let ok_values = valid_number(d.value)
                    && d.min.is_none_or(valid_number)
                    && d.max.is_none_or(valid_number)
                    && d.parts.len() <= 32
                    && d.parts
                        .iter()
                        .all(|(k, v)| k.len() <= 40 && valid_number(*v));
                if !ok_date || !ok_values {
                    // Never echo the value itself.
                    errors.push(format!(
                        "{cat}: invalid day {}",
                        d.date.chars().take(10).collect::<String>()
                    ));
                }
            }
        }
        if !errors.is_empty() {
            errors.truncate(20);
            return Err(SyncError::Invalid(errors));
        }
        let mut s = self.inner.lock();
        if !s.enabled {
            return Err(SyncError::Off);
        }
        let oldest = today - Days::days(KEEP_DAYS - 1);
        let mut accepted = 0;
        for (cat, days) in body.days {
            let stored = s.days.entry(cat).or_default();
            let mut by_date: BTreeMap<String, Day> =
                stored.drain(..).map(|d| (d.date.clone(), d)).collect();
            for d in days {
                accepted += 1;
                by_date.insert(d.date.clone(), d);
            }
            *stored = by_date
                .into_values()
                .filter(|d| parse_date(&d.date).is_some_and(|x| x >= oldest))
                .collect();
        }
        s.days.retain(|_, v| !v.is_empty());
        s.last_sync_ms = now;
        if let Some(device) = body.device {
            let device: String = device.trim().chars().take(60).collect();
            s.device = (!device.is_empty()).then_some(device);
        }
        s.version += 1;
        self.persist(&s);
        Ok(accepted)
    }

    /// Forgets every synced day, the device and the read log. Settings stay.
    pub fn delete_data(&self) {
        let mut s = self.inner.lock();
        s.days.clear();
        s.reads.clear();
        s.last_sync_ms = 0;
        s.device = None;
        s.version += 1;
        self.persist(&s);
    }

    pub fn log_read(&self, read: Read) {
        let mut s = self.inner.lock();
        s.reads.push(read);
        let over = s.reads.len().saturating_sub(MAX_READS);
        if over > 0 {
            s.reads.drain(..over);
        }
        s.version += 1;
        self.persist(&s);
    }

    #[cfg(test)]
    pub fn reads(&self) -> Vec<Read> {
        self.inner.lock().reads.clone()
    }

    pub fn days(&self, category: &str) -> Vec<Day> {
        self.inner
            .lock()
            .days
            .get(category)
            .cloned()
            .unwrap_or_default()
    }

    pub fn last_sync(&self) -> (i64, Option<String>) {
        let s = self.inner.lock();
        (s.last_sync_ms, s.device.clone())
    }
}

/// The store of a data dir (one per daemon, several in tests).
pub fn shared(data_dir: &Path) -> Arc<HealthStore> {
    static ALL: OnceLock<Mutex<HashMap<PathBuf, Arc<HealthStore>>>> = OnceLock::new();
    ALL.get_or_init(|| Mutex::new(HashMap::new()))
        .lock()
        .entry(data_dir.to_path_buf())
        .or_insert_with(|| Arc::new(HealthStore::open(data_dir)))
        .clone()
}

fn store_of(rt: &FondationRuntime) -> Arc<HealthStore> {
    shared(rt.store.data_dir())
}

pub fn today() -> NaiveDate {
    chrono::Local::now().date_naive()
}

// ── Summaries ──

/// A period, both ends included.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Period {
    pub from: NaiveDate,
    pub to: NaiveDate,
}

impl Period {
    pub fn days(&self) -> i64 {
        (self.to - self.from).num_days() + 1
    }

    /// The period of the same length just before.
    pub fn previous(&self) -> Period {
        let n = self.days();
        Period {
            from: self.from - Days::days(n),
            to: self.from - Days::days(1),
        }
    }

    fn contains(&self, d: NaiveDate) -> bool {
        d >= self.from && d <= self.to
    }
}

/// `7d`, `30d`, `90d`, `6m`, `1y` (and `1w`, `1m`) ending today; or `from`/`to` dates.
pub fn period(
    range: &str,
    from: Option<&str>,
    to: Option<&str>,
    today: NaiveDate,
) -> Result<Period, String> {
    if from.is_some() || to.is_some() {
        let to = to
            .map_or(Some(today), parse_date)
            .ok_or("to is not YYYY-MM-DD")?;
        let from = from
            .map_or(Some(to - Days::days(6)), parse_date)
            .ok_or("from is not YYYY-MM-DD")?;
        if from > to {
            return Err("from is after to".into());
        }
        if (to - from).num_days() >= KEEP_DAYS {
            return Err(format!("at most {KEEP_DAYS} days"));
        }
        return Ok(Period { from, to });
    }
    let n = match range {
        "" | "7d" | "1w" => 7,
        "14d" => 14,
        "30d" | "1m" => 30,
        "90d" | "3m" => 90,
        "180d" | "6m" => 182,
        "365d" | "1y" => 365,
        other => return Err(format!("unknown range {other}: use 7d, 30d, 90d, 6m or 1y")),
    };
    Ok(Period {
        from: today - Days::days(n - 1),
        to: today,
    })
}

/// Statistics of a category's days in a period.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Stats {
    pub days_with_data: usize,
    pub avg: Option<f64>,
    pub min: Option<f64>,
    pub max: Option<f64>,
    pub total: Option<f64>,
    pub latest: Option<(String, f64)>,
}

pub fn stats(kind: Kind, days: &[Day], p: Period) -> Stats {
    let inside: Vec<&Day> = days
        .iter()
        .filter(|d| parse_date(&d.date).is_some_and(|x| p.contains(x)))
        .collect();
    if inside.is_empty() {
        return Stats::default();
    }
    let n = inside.len() as f64;
    let sum: f64 = inside.iter().map(|d| d.value).sum();
    let lows = inside.iter().map(|d| d.min.unwrap_or(d.value));
    let highs = inside.iter().map(|d| d.max.unwrap_or(d.value));
    let (min, max) = match kind {
        // A daily total's extremes are its lowest and highest day.
        Kind::Total => (
            inside.iter().map(|d| d.value).fold(f64::INFINITY, f64::min),
            inside
                .iter()
                .map(|d| d.value)
                .fold(f64::NEG_INFINITY, f64::max),
        ),
        Kind::Measure => (
            lows.fold(f64::INFINITY, f64::min),
            highs.fold(f64::NEG_INFINITY, f64::max),
        ),
    };
    let last = inside.iter().max_by(|a, b| a.date.cmp(&b.date)).copied();
    Stats {
        days_with_data: inside.len(),
        avg: Some(round1(sum / n)),
        min: Some(round1(min)),
        max: Some(round1(max)),
        total: (kind == Kind::Total).then_some(round1(sum)),
        latest: last.map(|d| (d.date.clone(), round1(d.value))),
    }
}

/// Bucket size of a series: days up to a month, weeks up to six months, months beyond.
pub fn granularity_for(p: Period) -> &'static str {
    match p.days() {
        0..=31 => "day",
        32..=190 => "week",
        _ => "month",
    }
}

fn bucket_start(d: NaiveDate, granularity: &str) -> NaiveDate {
    match granularity {
        "week" => d - Days::days(i64::from(d.weekday().num_days_from_monday())),
        "month" => d.with_day(1).unwrap_or(d),
        _ => d,
    }
}

/// The period's days averaged per bucket (a week's average day, not its total).
pub fn series(days: &[Day], p: Period, granularity: &str) -> Vec<Value> {
    let mut buckets: BTreeMap<NaiveDate, Vec<f64>> = BTreeMap::new();
    for d in days {
        if let Some(x) = parse_date(&d.date).filter(|x| p.contains(*x)) {
            buckets
                .entry(bucket_start(x, granularity))
                .or_default()
                .push(d.value);
        }
    }
    buckets
        .into_iter()
        .map(|(start, vals)| {
            let avg = vals.iter().sum::<f64>() / vals.len() as f64;
            json!({ "start": start.format("%Y-%m-%d").to_string(), "value": round1(avg), "days": vals.len() })
        })
        .collect()
}

/// Average minutes per sleep stage over the period's nights.
fn stage_averages(days: &[Day], p: Period) -> BTreeMap<String, f64> {
    let mut sums: BTreeMap<String, (f64, usize)> = BTreeMap::new();
    for d in days
        .iter()
        .filter(|d| parse_date(&d.date).is_some_and(|x| p.contains(x)))
    {
        for (k, v) in &d.parts {
            let e = sums.entry(k.clone()).or_insert((0.0, 0));
            e.0 += v;
            e.1 += 1;
        }
    }
    sums.into_iter()
        .map(|(k, (s, n))| (k, round1(s / n as f64)))
        .collect()
}

/// One category's summary over a period, with the previous period to compare.
pub fn summarize(c: &Category, days: &[Day], p: Period, granularity: Option<&str>) -> Value {
    let now = stats(c.kind, days, p);
    let before = stats(c.kind, days, p.previous());
    let delta_pct = match (now.avg, before.avg) {
        (Some(a), Some(b)) if b.abs() > f64::EPSILON => Some(round1((a - b) / b * 100.0)),
        _ => None,
    };
    let g = granularity.unwrap_or_else(|| granularity_for(p));
    let mut out = json!({
        "category": c.id,
        "label": c.label,
        "unit": c.unit,
        "from": p.from.format("%Y-%m-%d").to_string(),
        "to": p.to.format("%Y-%m-%d").to_string(),
        "periodDays": p.days(),
        "daysWithData": now.days_with_data,
        "average": now.avg,
        "min": now.min,
        "max": now.max,
        "previousAverage": before.avg,
        "changePercent": delta_pct,
        "granularity": g,
        "series": series(days, p, g),
    });
    if let Some(total) = now.total {
        out["total"] = json!(total);
    }
    if let Some((date, value)) = now.latest {
        out["latest"] = json!({ "date": date, "value": value });
    }
    if c.id == "sleep" || c.id == "workouts" {
        let parts = stage_averages(days, p);
        if !parts.is_empty() {
            out[if c.id == "sleep" {
                "stageAverages"
            } else {
                "typeAverages"
            }] = json!(parts);
        }
    }
    out
}

fn fmt_num(v: f64) -> String {
    if v.abs() >= 1000.0 {
        let n = v.round() as i64;
        let s = n.abs().to_string();
        let mut out = String::new();
        for (i, ch) in s.chars().enumerate() {
            if i > 0 && (s.len() - i).is_multiple_of(3) {
                out.push(',');
            }
            out.push(ch);
        }
        if n < 0 { format!("-{out}") } else { out }
    } else if (v - v.round()).abs() < 0.05 {
        format!("{}", v.round() as i64)
    } else {
        format!("{v:.1}")
    }
}

/// The text attached to a chat started from Health: one line per allowed category.
pub fn context_text(store: &HealthStore, categories: &[&str], p: Period) -> String {
    let (last_sync, device) = store.last_sync();
    let mut lines = vec![format!(
        "Health summary from Apple Health{}, daily summaries computed on the phone, {} to {} ({} days). Read only; values are daily averages unless noted.",
        device.map(|d| format!(" ({d})")).unwrap_or_default(),
        p.from.format("%Y-%m-%d"),
        p.to.format("%Y-%m-%d"),
        p.days(),
    )];
    if last_sync == 0 {
        lines.push("No data synced yet.".into());
    }
    for id in categories {
        let Some(c) = category(id) else { continue };
        let days = store.days(c.id);
        let now = stats(c.kind, &days, p);
        let Some(avg) = now.avg else {
            continue;
        };
        let before = stats(c.kind, &days, p.previous());
        let mut line = format!(
            "- {} ({}{}): average {}, low {}, high {}",
            c.label,
            c.unit,
            if c.kind == Kind::Total {
                " per day"
            } else {
                ""
            },
            fmt_num(avg),
            fmt_num(now.min.unwrap_or(avg)),
            fmt_num(now.max.unwrap_or(avg)),
        );
        if let Some(b) = before.avg.filter(|b| b.abs() > f64::EPSILON) {
            line.push_str(&format!(
                ", previous period {} ({:+.1}%)",
                fmt_num(b),
                (avg - b) / b * 100.0
            ));
        }
        line.push_str(&format!(
            ", {}/{} days with data",
            now.days_with_data,
            p.days()
        ));
        if c.id == "sleep" {
            let stages = stage_averages(&days, p);
            if !stages.is_empty() {
                let parts: Vec<String> = stages
                    .iter()
                    .map(|(k, v)| format!("{k} {}", fmt_num(*v)))
                    .collect();
                line.push_str(&format!(", stages per night (min): {}", parts.join(", ")));
            }
        }
        if c.kind == Kind::Measure
            && let Some((date, v)) = &now.latest
        {
            line.push_str(&format!(", latest {} on {date}", fmt_num(*v)));
        }
        lines.push(line);
    }
    lines.join("\n")
}

/// What a summary read asks for (the `health_summary` tool arguments, or the route's query).
#[derive(Debug, Default, Clone, Copy)]
pub struct SummaryRequest<'a> {
    pub range: Option<&'a str>,
    pub from: Option<&'a str>,
    pub to: Option<&'a str>,
    pub category: Option<&'a str>,
    pub granularity: Option<&'a str>,
}

/// Why a summary read returned nothing.
#[derive(Debug, Clone, PartialEq)]
pub enum SummaryRefusal {
    Off,
    NotAllowed(String),
    UnknownCategory(String),
    BadRange(String),
}

/// The one gated summary read, shared by the `health_summary` tool and
/// `GET /api/health-data/summary`: refused while Health is off, a named category must be
/// allowed, no category means every allowed one. Logged as `tool` (never values).
pub fn read_summary(
    store: &HealthStore,
    thread_id: Option<&str>,
    tool: &str,
    req: SummaryRequest<'_>,
) -> Result<Value, SummaryRefusal> {
    let log = |categories: Vec<String>, range: String, allowed: bool| {
        store.log_read(Read {
            at_ms: now_ms(),
            thread_id: thread_id.map(str::to_string),
            tool: tool.to_string(),
            categories,
            range,
            allowed,
        });
    };
    if !store.enabled() {
        log(Vec::new(), String::new(), false);
        return Err(SummaryRefusal::Off);
    }
    let range = req.range.unwrap_or("7d").to_string();
    let p = period(&range, req.from, req.to, today()).map_err(SummaryRefusal::BadRange)?;
    let granularity = req
        .granularity
        .filter(|g| ["day", "week", "month"].contains(g));
    let allowed = store.allowed_categories();
    let requested: Vec<&str> = match req.category {
        Some(id) => {
            if category(id).is_none() {
                return Err(SummaryRefusal::UnknownCategory(id.to_string()));
            }
            if !allowed.contains(&id) {
                log(vec![id.to_string()], range, false);
                return Err(SummaryRefusal::NotAllowed(id.to_string()));
            }
            vec![id]
        }
        None => allowed,
    };
    log(
        requested.iter().map(|c| c.to_string()).collect(),
        range,
        true,
    );
    let list: Vec<Value> = requested
        .iter()
        .filter_map(|id| category(id))
        .map(|c| summarize(c, &store.days(c.id), p, granularity))
        .collect();
    Ok(json!({ "summaries": list }))
}

// ── HTTP ──

fn bad(status: StatusCode, msg: impl Into<String>) -> Response {
    (status, Json(json!({ "error": msg.into() }))).into_response()
}

async fn api_state(State(rt): State<Arc<FondationRuntime>>) -> Json<Value> {
    Json(store_of(&rt).state())
}

async fn api_settings(
    State(rt): State<Arc<FondationRuntime>>,
    Json(patch): Json<SettingsPatch>,
) -> Response {
    let store = store_of(&rt);
    match store.set_settings(patch) {
        Ok(()) => Json(store.state()).into_response(),
        Err(e) => (
            StatusCode::UNPROCESSABLE_ENTITY,
            Json(json!({ "error": "invalid settings", "errors": e })),
        )
            .into_response(),
    }
}

async fn api_sync(State(rt): State<Arc<FondationRuntime>>, Json(body): Json<SyncBody>) -> Response {
    let store = store_of(&rt);
    match store.sync(body, now_ms(), today()) {
        Ok(n) => Json(json!({ "accepted": n, "lastSyncMs": store.last_sync().0 })).into_response(),
        Err(SyncError::Off) => bad(
            StatusCode::CONFLICT,
            concat!("Health is off on this ", fondation_platform::host_word!()),
        ),
        Err(SyncError::Invalid(errors)) => (
            StatusCode::UNPROCESSABLE_ENTITY,
            Json(json!({ "error": "invalid days", "errors": errors })),
        )
            .into_response(),
    }
}

async fn api_delete(State(rt): State<Arc<FondationRuntime>>) -> Json<Value> {
    let store = store_of(&rt);
    store.delete_data();
    Json(store.state())
}

#[derive(Debug, Default, Deserialize)]
pub struct RangeQuery {
    #[serde(default)]
    pub range: Option<String>,
    #[serde(default)]
    pub from: Option<String>,
    #[serde(default)]
    pub to: Option<String>,
    #[serde(default)]
    pub category: Option<String>,
    #[serde(default)]
    pub granularity: Option<String>,
}

/// Same answer and same consent as the `health_summary` tool (any local process can call this
/// route, an agent's shell included): allowed categories only, logged as `app_summary`.
async fn api_summary(
    State(rt): State<Arc<FondationRuntime>>,
    Query(q): Query<RangeQuery>,
) -> Response {
    summary_response(&store_of(&rt), &q)
}

fn summary_response(store: &HealthStore, q: &RangeQuery) -> Response {
    let req = SummaryRequest {
        range: q.range.as_deref().filter(|s| !s.is_empty()),
        from: q.from.as_deref(),
        to: q.to.as_deref(),
        category: q.category.as_deref(),
        granularity: q.granularity.as_deref(),
    };
    match read_summary(store, None, "app_summary", req) {
        Ok(v) => Json(v).into_response(),
        Err(SummaryRefusal::Off) => {
            tracing::warn!(reason = "off", "health_summary_refused");
            bad(
                StatusCode::FORBIDDEN,
                concat!("Health is off on this ", fondation_platform::host_word!()),
            )
        }
        Err(SummaryRefusal::NotAllowed(id)) => {
            tracing::warn!(reason = "not_allowed", category = %id, "health_summary_refused");
            bad(
                StatusCode::FORBIDDEN,
                format!("Reading {id} is not allowed: turn it on in Health, Accounts"),
            )
        }
        Err(SummaryRefusal::UnknownCategory(id)) => {
            bad(StatusCode::BAD_REQUEST, format!("unknown category {id}"))
        }
        Err(SummaryRefusal::BadRange(e)) => bad(StatusCode::BAD_REQUEST, e),
    }
}

/// The context of "Ask about my health" / "Ask about this": allowed categories only, logged.
async fn api_context(
    State(rt): State<Arc<FondationRuntime>>,
    Query(q): Query<RangeQuery>,
) -> Response {
    let store = store_of(&rt);
    if !store.enabled() {
        return bad(
            StatusCode::CONFLICT,
            concat!("Health is off on this ", fondation_platform::host_word!()),
        );
    }
    let range = q.range.clone().unwrap_or_else(|| "30d".into());
    let p = match period(&range, q.from.as_deref(), q.to.as_deref(), today()) {
        Ok(p) => p,
        Err(e) => return bad(StatusCode::BAD_REQUEST, e),
    };
    let allowed = store.allowed_categories();
    let cats: Vec<&str> = match q.category.as_deref() {
        Some(id) => allowed.iter().copied().filter(|c| *c == id).collect(),
        None => allowed.clone(),
    };
    store.log_read(Read {
        at_ms: now_ms(),
        thread_id: None,
        tool: "chat_context".into(),
        categories: cats.iter().map(|c| c.to_string()).collect(),
        range,
        allowed: !cats.is_empty(),
    });
    if cats.is_empty() {
        return bad(
            StatusCode::FORBIDDEN,
            "No category is allowed: turn one on in Health, Accounts",
        );
    }
    Json(json!({ "text": context_text(&store, &cats, p), "categories": cats })).into_response()
}

/// The app routes need the API token (Mac app) or the tunnel (phone). Without the guard any
/// local process, an agent's shell included, read every category (refused ones too) and could
/// turn access on for itself. Agents read through `/mcp/health`, which checks `allowed`.
async fn require_app(req: axum::extract::Request, next: axum::middleware::Next) -> Response {
    if crate::local_guard::current_request_auth() == Some(crate::local_guard::RequestAuth::NoToken)
    {
        tracing::warn!(path = %req.uri().path(), "health_route_refused_without_token");
        return bad(
            StatusCode::UNAUTHORIZED,
            "Health data needs the Fondation API token (Authorization: Bearer).",
        );
    }
    next.run(req).await
}

pub fn health_router(rt: Arc<FondationRuntime>) -> Router {
    Router::new()
        .route("/api/health-data", get(api_state))
        .route("/api/health-data/settings", put(api_settings))
        .route("/api/health-data/sync", post(api_sync))
        .route("/api/health-data/data", axum::routing::delete(api_delete))
        .route("/api/health-data/summary", get(api_summary))
        .route("/api/health-data/context", get(api_context))
        .route_layer(axum::middleware::from_fn(require_app))
        .route(
            "/mcp/health/{thread_id}",
            post(mcp::handle).get(mcp::no_stream).delete(mcp::no_stream),
        )
        .with_state(rt)
}
