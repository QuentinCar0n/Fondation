//! Made-up data for demos and pictures (`HealthSampleData.swift`): always the same, never mixed
//! with real data, and marked "Sample data" on the page.

use std::collections::{BTreeMap, HashMap};

use super::maths::{Category, Day, Read, Snapshot, day_key};
use super::metrics::{HealthMetric, HealthSection, METRICS};
use crate::logic::clock::LocalClock;

/// SplitMix64.
struct Rng(u64);

impl Rng {
    /// 0 to 1.
    fn next(&mut self) -> f64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^= z >> 31;
        (z >> 11) as f64 / (1_u64 << 53) as f64
    }

    fn around(&mut self, middle: f64, spread: f64) -> f64 {
        middle + (self.next() * 2.0 - 1.0) * spread
    }
}

/// The order of the draws makes the data: keep it.
pub(super) fn days(today: i64, count: i64) -> HashMap<HealthMetric, Vec<Day>> {
    use HealthMetric::*;
    let mut rng = Rng(42);
    let mut out: HashMap<HealthMetric, Vec<Day>> = HashMap::new();
    let tenth = |v: f64| (v * 10.0).round() / 10.0;
    for i in (0..count).rev() {
        let day = today - i;
        let mut add =
            |m, value: f64, band: Option<(f64, f64)>, n: Option<i64>, parts: &[(&str, f64)]| {
                out.entry(m).or_default().push(Day {
                    date: day_key(day),
                    value: tenth(value),
                    min: band.map(|b| tenth(b.0)),
                    max: band.map(|b| tenth(b.1)),
                    count: n,
                    parts: parts
                        .iter()
                        .map(|(k, v)| (k.to_string(), *v))
                        .collect::<BTreeMap<_, _>>(),
                });
            };
        let mut one = |m, value: f64| add(m, value, None, None, &[]);
        // 0 is Sunday.
        let weekend = matches!((day + 4).rem_euclid(7), 0 | 6);
        let pick = |on: f64, off: f64| if weekend { on } else { off };
        let progress = (count - i) as f64 / count as f64;
        let season = (i as f64 / 58.0).sin();
        let steps =
            (rng.around(pick(10_400.0, 8_200.0), 2_600.0) + progress * 1_400.0 + season * 600.0)
                .max(1800.0);
        one(Steps, steps.round());
        one(
            ActiveEnergy,
            (steps * 0.047 + rng.around(120.0, 60.0)).round(),
        );
        let exercise = rng.around(pick(44.0, 27.0), 18.0) + progress * 6.0;
        one(ExerciseMinutes, exercise.max(0.0).round());
        let rhr = 62.0 - progress * 4.0 + rng.around(0.0, 2.2) + season * 0.8;
        let band = ((rhr - 4.0).round(), (rhr + 3.0).round());
        add(RestingHeartRate, rhr.round(), Some(band), None, &[]);
        let mut one = |m, value: f64| add(m, value, None, None, &[]);
        one(
            Hrv,
            rng.around(46.0 + progress * 7.0, 9.0).max(18.0).round(),
        );
        one(
            WalkingHeartRate,
            (rng.around(104.0, 5.0) - progress * 3.0).round(),
        );
        let hr = rng.around(74.0, 4.0);
        let band = ((rhr - 3.0).round(), (hr + rng.around(58.0, 18.0)).round());
        add(HeartRate, hr.round(), Some(band), None, &[]);
        // Some nights without the watch.
        if rng.next() > 0.06 {
            let asleep = rng.around(pick(465.0, 425.0), 45.0);
            let deep = asleep * rng.around(0.16, 0.03);
            let rem = asleep * rng.around(0.22, 0.04);
            let core = asleep - deep - rem;
            let awake = rng.around(24.0, 12.0);
            let parts = [
                ("deep", deep),
                ("rem", rem),
                ("core", core),
                ("awake", awake),
            ];
            add(Sleep, asleep, None, None, &parts);
        }
        let mut one = |m, value: f64| add(m, value, None, None, &[]);
        if rng.next() > 0.3 {
            let w = 81.6 - progress * 3.1 + rng.around(0.0, 0.45);
            one(Weight, w);
            one(BodyFat, 21.8 - progress * 2.2 + rng.around(0.0, 0.35));
            one(LeanBodyMass, w * (1.0 - (21.8 - progress * 2.2) / 100.0));
        }
        if i % 14 == 3 {
            one(Waist, 88.5 - progress * 3.0 + rng.around(0.0, 0.4));
        }
        if rng.next() > 0.45 {
            one(MindfulMinutes, rng.around(11.0, 6.0).round());
        }
        if rng.next() > pick(0.35, 0.6) {
            let kinds = ["Running", "Cycling", "Strength", "Yoga"];
            let kind = kinds[(rng.next() * 4.0) as usize % 4];
            let middle = if kind == "Cycling" { 55.0 } else { 38.0 };
            let minutes = rng.around(middle, 12.0).round();
            add(Workouts, minutes, None, Some(1), &[(kind, minutes)]);
        }
    }
    out
}

pub(super) fn snapshot(clock: LocalClock) -> Snapshot {
    let mut all = days(clock.today(), 400);
    let read = |minutes_ago: i64, n: u8, categories: &[HealthMetric], range: &str, allowed| Read {
        at_ms: clock.now_ms - minutes_ago * 60_000,
        thread_id: Some(format!("thr_demo{n}")),
        tool: "health_summary".into(),
        categories: categories.iter().map(|m| m.wire().into()).collect(),
        range: range.into(),
        allowed,
    };
    Snapshot {
        version: 1,
        enabled: true,
        last_sync_ms: clock.now_ms - 4 * 60_000,
        device: Some("iPhone".into()),
        categories: METRICS
            .into_iter()
            .map(|m| {
                let category = Category {
                    allowed: m.section() != HealthSection::Body,
                    days: all.remove(&m).unwrap_or_default(),
                };
                (m, category)
            })
            .collect(),
        reads: vec![
            read(25, 1, &[HealthMetric::Sleep], "30d", true),
            read(
                180,
                2,
                &[HealthMetric::Steps, HealthMetric::ExerciseMinutes],
                "7d",
                true,
            ),
            read(27 * 60, 3, &[HealthMetric::Weight], "1y", false),
        ],
    }
}
