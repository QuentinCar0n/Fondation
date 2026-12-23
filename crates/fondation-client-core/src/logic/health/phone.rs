//! From the samples of the phone's health store to days (`HealthCollector.swift`,
//! `HealthSleepMath`). On Android the store is Health Connect.
//!
//! What to read there: `StepsRecord`, `ActiveCaloriesBurnedRecord`, the lengths of
//! `ExerciseSessionRecord` for the exercise, `RestingHeartRateRecord`,
//! `HeartRateVariabilityRmssdRecord` (RMSSD, where the iPhone has SDNN: the values differ),
//! `HeartRateRecord`, `SleepSessionRecord`, `WeightRecord`, `BodyFatRecord`,
//! `LeanBodyMassRecord`, `WaistCircumferenceRecord`, `MindfulnessSessionRecord`,
//! `ExerciseSessionRecord`. There is no walking heart rate. Read only, nothing is written.

use std::collections::{BTreeMap, HashMap};

use chrono::{DateTime, Local, TimeZone};

use super::maths::{Day, day_key};
use super::metrics::HealthMetric;
use crate::logic::dates::days_from_civil;

/// A day added up by the health store, across its sources.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct HealthDayTotal {
    /// Any time of the day.
    pub at_ms: i64,
    /// Steps, kilocalories or minutes.
    pub value: f64,
}

/// A day measured: bpm, ms, kg, cm, or percent (19.6 for 19.6 %).
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct HealthDayMeasure {
    pub at_ms: i64,
    pub average: f64,
    pub min: Option<f64>,
    pub max: Option<f64>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum HealthSleepStage {
    Deep,
    /// Light sleep.
    Core,
    Rem,
    Awake,
    /// Asleep, no stage known.
    Asleep,
    /// Awake or not: never counted as sleep.
    InBed,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct HealthSleepSegment {
    pub start_ms: i64,
    pub end_ms: i64,
    pub stage: HealthSleepStage,
    /// The app that recorded it.
    pub source: String,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct HealthSession {
    pub start_ms: i64,
    pub end_ms: i64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum HealthActivity {
    Running,
    Walking,
    Cycling,
    Swimming,
    Hiking,
    Yoga,
    Strength,
    Hiit,
    Rowing,
    Other,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct HealthWorkout {
    pub start_ms: i64,
    pub end_ms: i64,
    pub activity: HealthActivity,
}

/// Samples of one category.
#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum HealthSamples {
    /// Steps, energy, exercise.
    Totals {
        metric: HealthMetric,
        days: Vec<HealthDayTotal>,
    },
    /// Heart and body.
    Measures {
        metric: HealthMetric,
        days: Vec<HealthDayMeasure>,
    },
    Sleep {
        segments: Vec<HealthSleepSegment>,
    },
    Mindful {
        sessions: Vec<HealthSession>,
    },
    Workouts {
        workouts: Vec<HealthWorkout>,
    },
}

/// The days of the phone.
pub(crate) type Collected = HashMap<HealthMetric, Vec<Day>>;

fn tenth(v: f64) -> f64 {
    (v * 10.0).round() / 10.0
}

fn day_of<Tz: TimeZone>(tz: &Tz, ms: i64) -> String {
    use chrono::Datelike;
    let t: Option<DateTime<Tz>> = tz.timestamp_millis_opt(ms).earliest();
    t.map_or(String::new(), |t| {
        let d = t.date_naive();
        day_key(days_from_civil(
            d.year().into(),
            d.month().into(),
            d.day().into(),
        ))
    })
}

fn day(date: String, value: f64) -> Day {
    Day {
        date,
        value,
        min: None,
        max: None,
        count: None,
        parts: BTreeMap::new(),
    }
}

/// In the zone of the device. A category without a day is left out.
pub(crate) fn collect(samples: Vec<HealthSamples>) -> Collected {
    collect_in(&Local, samples)
}

pub(super) fn collect_in<Tz: TimeZone>(tz: &Tz, samples: Vec<HealthSamples>) -> Collected {
    let mut out = Collected::new();
    for s in samples {
        let (metric, days) = match s {
            HealthSamples::Totals { metric, days } => (
                metric,
                days.into_iter()
                    .filter(|d| d.value > 0.0)
                    .map(|d| day(day_of(tz, d.at_ms), tenth(d.value)))
                    .collect(),
            ),
            HealthSamples::Measures { metric, days } => (
                metric,
                days.into_iter()
                    .map(|d| Day {
                        min: d.min.map(tenth),
                        max: d.max.map(tenth),
                        ..day(day_of(tz, d.at_ms), tenth(d.average))
                    })
                    .collect(),
            ),
            HealthSamples::Sleep { segments } => (HealthMetric::Sleep, nights(tz, segments)),
            HealthSamples::Mindful { sessions } => (
                HealthMetric::MindfulMinutes,
                sessions_by_day(tz, sessions.iter().map(|s| (s.start_ms, s.end_ms, None))),
            ),
            HealthSamples::Workouts { workouts } => (
                HealthMetric::Workouts,
                sessions_by_day(
                    tz,
                    workouts.iter().map(|w| {
                        let name = format!("{:?}", w.activity).to_lowercase();
                        (w.start_ms, w.end_ms, Some(name))
                    }),
                ),
            ),
        };
        let mut days: Vec<Day> = days;
        days.sort_by(|a, b| a.date.cmp(&b.date));
        if !days.is_empty() {
            out.insert(metric, days);
        }
    }
    out
}

/// Minutes and number of sessions by the day they start, with the minutes of each activity.
fn sessions_by_day<Tz: TimeZone>(
    tz: &Tz,
    sessions: impl Iterator<Item = (i64, i64, Option<String>)>,
) -> Vec<Day> {
    let mut days: BTreeMap<String, Day> = BTreeMap::new();
    for (start, end, activity) in sessions {
        let minutes = (end - start) as f64 / 60_000.0;
        let date = day_of(tz, start);
        let d = days.entry(date.clone()).or_insert_with(|| day(date, 0.0));
        d.value += minutes;
        d.count = Some(d.count.unwrap_or(0) + 1);
        if let Some(a) = activity {
            *d.parts.entry(a).or_default() += minutes;
        }
    }
    days.into_values()
        .map(|mut d| {
            d.value = tenth(d.value);
            d.parts.values_mut().for_each(|v| *v = tenth(*v));
            d
        })
        .collect()
}

/// Nights in minutes. A night is of the day it ends. The watch and the phone record the same one:
/// the source with the most sleep in stages wins, so nothing counts twice.
pub(super) fn nights<Tz: TimeZone>(tz: &Tz, segments: Vec<HealthSleepSegment>) -> Vec<Day> {
    /// Longer than this between two parts: another night.
    const GAP_MS: i64 = 3 * 3_600_000;
    /// Minutes in the order of `HealthSleepStage`.
    type Stages = [f64; 6];
    const DEEP: usize = HealthSleepStage::Deep as usize;
    const CORE: usize = HealthSleepStage::Core as usize;
    const REM: usize = HealthSleepStage::Rem as usize;
    const AWAKE: usize = HealthSleepStage::Awake as usize;
    const ASLEEP: usize = HealthSleepStage::Asleep as usize;

    let mut by_source: BTreeMap<String, Vec<HealthSleepSegment>> = BTreeMap::new();
    for s in segments.into_iter().filter(|s| s.end_ms > s.start_ms) {
        by_source.entry(s.source.clone()).or_default().push(s);
    }
    let mut table: BTreeMap<String, Vec<Stages>> = BTreeMap::new();
    for (_, mut list) in by_source {
        list.sort_by_key(|s| s.start_ms);
        let mut night: Option<(i64, Stages)> = None;
        // Two nights of a source that end the same day are one.
        let mut mine: BTreeMap<String, Stages> = BTreeMap::new();
        let mut close = |night: Option<(i64, Stages)>| {
            if let Some((end, stages)) = night {
                let sum = mine.entry(day_of(tz, end)).or_default();
                for (a, b) in sum.iter_mut().zip(stages) {
                    *a += b;
                }
            }
        };
        for s in list {
            if night.is_some_and(|(end, _)| s.start_ms - end > GAP_MS) {
                close(night.take());
            }
            let (end, stages) = night.get_or_insert((s.end_ms, [0.0; 6]));
            *end = (*end).max(s.end_ms);
            stages[s.stage as usize] += (s.end_ms - s.start_ms) as f64 / 60_000.0;
        }
        close(night);
        for (date, stages) in mine {
            table.entry(date).or_default().push(stages);
        }
    }
    let staged = |s: &Stages| s[DEEP] + s[CORE] + s[REM];
    let asleep = |s: &Stages| staged(s) + s[ASLEEP];
    table
        .into_iter()
        .filter_map(|(date, sources)| {
            let best = sources.into_iter().max_by(|a, b| {
                (staged(a), asleep(a))
                    .partial_cmp(&(staged(b), asleep(b)))
                    .unwrap_or(std::cmp::Ordering::Equal)
            })?;
            let total = asleep(&best);
            if total <= 0.0 {
                return None;
            }
            let mut d = day(date, tenth(total));
            for (key, stage) in [
                ("deep", DEEP),
                ("core", CORE),
                ("rem", REM),
                ("awake", AWAKE),
            ] {
                if best[stage] > 0.0 {
                    d.parts.insert(key.into(), tenth(best[stage]));
                }
            }
            // Sleep without stages shows as light sleep.
            if best[ASLEEP] > 0.0 {
                *d.parts.entry("core".into()).or_default() += tenth(best[ASLEEP]);
            }
            Some(d)
        })
        .collect()
}
