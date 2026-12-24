//! `HealthMathTests`, `HealthInsightsTests`, `HealthSummaryAttachmentTests`; the others are written
//! from the Swift code.

use chrono::{FixedOffset, TimeZone};

use super::detail::{HealthDetailRange, detail, health_axis_text, health_range_choices};
use super::insights::{duration, insights, keep_units, latest, value_on};
use super::maths::*;
use super::metrics::*;
use super::model::{HealthQuestion, Page};
use super::phone::*;
use super::summary::*;
use super::texts::*;
use super::views::{ago, page, span, updated_note};
use super::{sample, views};
use crate::logic::calls::testing::Script;
use crate::logic::charts::{ChartDeltaDirection, ChartHue};
use crate::logic::clock::{LocalClock, utc};
use crate::logic::dates::parse_day;

fn day(s: &str) -> i64 {
    parse_day(s).unwrap()
}

/// A Tuesday.
fn tuesday() -> i64 {
    day("2026-12-15")
}

fn one(date: &str, value: f64) -> Day {
    Day {
        date: date.into(),
        value,
        min: None,
        max: None,
        count: None,
        parts: Default::default(),
    }
}

fn parts(list: &[(&str, f64)]) -> std::collections::BTreeMap<String, f64> {
    list.iter().map(|(k, v)| (k.to_string(), *v)).collect()
}

/// Daily values, the last one on `today`.
fn with_days(m: HealthMetric, values: &[f64], today: i64) -> Snapshot {
    let first = today - (values.len() as i64 - 1);
    let days = (first..).zip(values).map(|(d, v)| one(&day_key(d), *v));
    let mut s = Snapshot {
        enabled: true,
        ..Default::default()
    };
    let c = s.category(m);
    c.allowed = true;
    c.days = days.collect();
    s
}

fn runs(list: &[(f64, usize)]) -> Vec<f64> {
    list.iter().flat_map(|(v, n)| vec![*v; *n]).collect()
}

#[test]
fn day_keys_round_trip() {
    assert_eq!(day_key(day("2026-02-28")), "2026-02-28");
    assert_eq!(parse_day("bad"), None);
    assert_eq!(HealthRange::Week.start(tuesday()), day("2026-12-09"));
}

#[test]
fn a_week_compares_with_the_week_before() {
    let days = with_days(
        HealthMetric::Steps,
        &runs(&[(10_000.0, 7), (11_000.0, 7)]),
        tuesday(),
    );
    let m = HealthMetric::Steps;
    let c = compare(days.days(m), m, HealthRange::Week, tuesday());
    assert_eq!(c.current.average, Some(11_000.0));
    assert_eq!(c.previous.average, Some(10_000.0));
    assert!((c.change_percent.unwrap() - 10.0).abs() < 0.0001);
    assert_eq!((c.current.total, c.current.days), (Some(77_000.0), 7));
}

#[test]
fn no_previous_period_means_no_change() {
    let m = HealthMetric::MindfulMinutes;
    let c = compare(&[one("2026-12-14", 5.0)], m, HealthRange::Week, tuesday());
    assert_eq!((c.change_percent, c.current.average), (None, Some(5.0)));
}

#[test]
fn measures_use_daily_lows_and_highs() {
    let m = HealthMetric::RestingHeartRate;
    let d = [
        Day {
            min: Some(52.0),
            max: Some(71.0),
            ..one("2026-12-14", 60.0)
        },
        one("2026-12-13", 58.0),
    ];
    let s = stats(&days(&d, m, day("2026-12-01"), tuesday()), m);
    assert_eq!((s.low, s.high, s.total), (Some(52.0), Some(71.0), None));
}

#[test]
fn six_months_are_weekly_averages_of_days() {
    let d = [
        one("2026-12-08", 100.0),
        one("2026-12-10", 300.0),
        one("2026-12-14", 50.0),
        one("2026-12-15", 150.0),
    ];
    let m = HealthMetric::ExerciseMinutes;
    let s = series(&d, m, HealthRange::SixMonths, tuesday());
    assert_eq!(s.len(), 2);
    assert_eq!(
        (s[0].day, s[0].value, s[0].days),
        (day("2026-12-07"), 200.0, 2)
    );
    assert_eq!(s[1].value, 100.0);
}

#[test]
fn a_year_is_monthly() {
    let d = [
        one("2026-11-02", 10.0),
        one("2026-11-20", 20.0),
        one("2026-12-01", 40.0),
    ];
    let m = HealthMetric::MindfulMinutes;
    let s = series(&d, m, HealthRange::Year, tuesday());
    assert_eq!(s.iter().map(|p| p.value).collect::<Vec<_>>(), [15.0, 40.0]);
}

#[test]
fn sleep_is_shown_in_hours() {
    let m = HealthMetric::Sleep;
    let d = [Day {
        parts: parts(&[("deep", 60.0), ("rem", 90.0)]),
        ..one("2026-12-14", 450.0)
    }];
    let p = series(&d, m, HealthRange::Week, tuesday());
    assert_eq!((p[0].value, p[0].parts["deep"]), (7.5, 1.0));
    assert_eq!(m.format(7.5), "7 h 30 min");
}

fn point(day: i64, value: f64) -> Point {
    Point {
        day,
        value,
        low: None,
        high: None,
        days: 1,
        parts: Default::default(),
    }
}

#[test]
fn y_domains() {
    let steps = y_domain(&[point(0, 8_000.0)], HealthMetric::Steps);
    // The goal fits.
    assert!(steps.0 == 0.0 && steps.1 >= 10_000.0);
    let w = y_domain(&[point(0, 80.0), point(1, 78.0)], HealthMetric::Weight);
    assert!(w.0 > 70.0 && w.0 < 78.0 && w.1 > 80.0 && w.1 < 90.0);
    assert_eq!(y_domain(&[], HealthMetric::Weight), (0.0, 1.0));
}

const HOUR: i64 = 3_600_000;

fn los_angeles() -> FixedOffset {
    FixedOffset::west_opt(8 * 3600).unwrap()
}

/// Hours from 22:00 the evening before 2026-12-14.
fn segment(start: f64, hours: f64, stage: HealthSleepStage, source: &str) -> HealthSleepSegment {
    let bed = los_angeles()
        .with_ymd_and_hms(2026, 12, 13, 22, 0, 0)
        .unwrap()
        .timestamp_millis();
    let at = |h: f64| bed + (h * HOUR as f64) as i64;
    HealthSleepSegment {
        start_ms: at(start),
        end_ms: at(start + hours),
        stage,
        source: source.into(),
    }
}

#[test]
fn a_night_takes_one_source_and_the_wake_up_day() {
    use HealthSleepStage::*;
    let n = nights(
        &los_angeles(),
        vec![
            segment(0.0, 1.0, Deep, "watch"),
            segment(1.0, 4.0, Core, "watch"),
            segment(5.0, 2.0, Rem, "watch"),
            segment(7.0, 0.25, Awake, "watch"),
            // The phone recorded the same night: not counted twice.
            segment(0.0, 7.5, Asleep, "phone"),
            segment(-0.5, 8.0, InBed, "phone"),
        ],
    );
    assert_eq!(n.len(), 1);
    assert_eq!((n[0].date.as_str(), n[0].value), ("2026-12-14", 420.0));
    assert_eq!((n[0].parts["awake"], n[0].parts["deep"]), (15.0, 60.0));
}

#[test]
fn in_bed_alone_is_no_sleep() {
    let s = segment(0.0, 1.0, HealthSleepStage::InBed, "phone");
    assert!(nights(&los_angeles(), vec![s]).is_empty());
}

/// Written from `HealthSleepMath`.
#[test]
fn a_nap_after_three_hours_and_unstaged_sleep() {
    use HealthSleepStage::*;
    // A nap the day of the night counts with it; one the evening after is of its own day.
    let n = nights(
        &los_angeles(),
        vec![
            segment(0.0, 6.0, Asleep, "phone"),
            segment(16.0, 1.0, Asleep, "phone"),
            segment(27.0, 0.5, Core, "phone"),
        ],
    );
    let all: Vec<_> = n.iter().map(|d| (d.date.as_str(), d.value)).collect();
    assert_eq!(all, [("2026-12-14", 420.0), ("2026-12-15", 30.0)]);
    assert_eq!(n[0].parts, parts(&[("core", 420.0)]));
}

/// Written from `HealthCollector`.
#[test]
fn samples_become_days() {
    let tz = los_angeles();
    let at = |d, h, m| {
        tz.with_ymd_and_hms(2026, 12, d, h, m, 0)
            .unwrap()
            .timestamp_millis()
    };
    let got = collect_in(
        &tz,
        vec![
            HealthSamples::Totals {
                metric: HealthMetric::Steps,
                days: vec![
                    HealthDayTotal {
                        at_ms: at(15, 0, 0),
                        value: 8412.04,
                    },
                    HealthDayTotal {
                        at_ms: at(14, 0, 0),
                        value: 0.0,
                    },
                ],
            },
            HealthSamples::Measures {
                metric: HealthMetric::BodyFat,
                days: vec![HealthDayMeasure {
                    at_ms: at(14, 7, 0),
                    average: 19.64,
                    min: Some(19.55),
                    max: None,
                }],
            },
            HealthSamples::Mindful { sessions: vec![] },
            HealthSamples::Workouts {
                workouts: vec![
                    HealthWorkout {
                        // Ends the day after: it is of the day it starts.
                        start_ms: at(14, 23, 45),
                        end_ms: at(15, 0, 15),
                        activity: HealthActivity::Running,
                    },
                    HealthWorkout {
                        start_ms: at(14, 8, 0),
                        end_ms: at(14, 8, 20),
                        activity: HealthActivity::Hiit,
                    },
                ],
            },
        ],
    );
    assert_eq!(got[&HealthMetric::Steps], [one("2026-12-15", 8412.0)]);
    let fat = &got[&HealthMetric::BodyFat][0];
    assert_eq!((fat.value, fat.min, fat.max), (19.6, Some(19.6), None));
    assert!(!got.contains_key(&HealthMetric::MindfulMinutes));
    let w = &got[&HealthMetric::Workouts];
    assert_eq!((w.len(), w[0].value, w[0].count), (1, 50.0, Some(2)));
    assert_eq!(w[0].parts, parts(&[("hiit", 20.0), ("running", 30.0)]));
}

#[test]
fn values_and_percents_are_written() {
    assert_eq!(percent(6.24), "+6.2%");
    assert_eq!(percent(-12.0), "-12%");
    assert_eq!(percent(0.0), "0%");
    assert_eq!(HealthMetric::Steps.format(8412.0), "8,412 steps");
    assert_eq!(HealthMetric::BodyFat.format(19.64), "19.6%");
    assert_eq!(HealthMetric::Sleep.format(0.5), "30 min");
    assert_eq!(HealthMetric::Weight.format_bare(81.0), "81.0");
    assert_eq!(number(-1234.5, 1), "-1,234.5");
    assert_eq!(health_axis_text(HealthMetric::Sleep, 8.0), "8 h");
    assert_eq!(health_axis_text(HealthMetric::Weight, 81.5), "81.5");
}

#[test]
fn sample_data_is_always_the_same_and_plausible() {
    let a = sample::days(tuesday(), 60);
    assert_eq!(a, sample::days(tuesday(), 60));
    assert_eq!(a[&HealthMetric::Steps].len(), 60);
    let heart = &a[&HealthMetric::RestingHeartRate];
    assert!(heart.iter().all(|d| (40.0..=90.0).contains(&d.value)));
    // A few nights without the watch.
    assert!(a[&HealthMetric::Sleep].len() < 60);
}

fn clock() -> LocalClock {
    utc(2026, 12, 18, 10, 0)
}

#[test]
fn the_local_context_lists_allowed_categories_only() {
    let mut s = sample::snapshot(clock());
    for (m, c) in &mut s.categories {
        c.allowed = *m == HealthMetric::Steps;
    }
    let text = local_context(&s, HealthRange::Week, None, clock().today());
    assert!(text.contains("- Steps: average ") && !text.contains("Weight"));
    assert!(text.contains(" vs previous week, 7/7 days with data"));
    let message = chat_message("How am I doing?", &text);
    assert!(message.starts_with("How am I doing?\n\n<health_summary"));
}

const STATE: &str = r#"{"version":3,"enabled":true,"lastSyncMs":1765800000000,"device":"iPhone",
 "categories":[{"id":"steps","label":"Steps","unit":"steps","allowed":true,"days":[{"date":"2026-12-14","value":8000}]},
   {"id":"later","allowed":true,"days":[]},
   {"id":"sleep","label":"Sleep","unit":"min","allowed":false,"days":[{"date":"2026-12-14","value":420,"parts":{"deep":60}}]}],
 "reads":[{"atMs":1,"threadId":"thr_1","tool":"health_summary","categories":["steps"],"range":"7d","allowed":true}]}"#;

#[test]
fn the_state_of_the_daemon_is_read() {
    let s = Snapshot::parse(STATE).unwrap();
    assert!(s.enabled && s.has_data());
    assert!(s.allowed(HealthMetric::Steps) && !s.allowed(HealthMetric::Sleep));
    assert_eq!(s.days(HealthMetric::Sleep)[0].parts["deep"], 60.0);
    assert_eq!(s.reads[0].thread_id.as_deref(), Some("thr_1"));
    assert_eq!(Snapshot::parse(&s.json().to_string()), Some(s));
}

// MARK: insights

fn friday() -> i64 {
    day("2026-12-18")
}

fn first(s: &Snapshot) -> String {
    insights(s, friday(), 4)
        .first()
        .map_or(String::new(), |i| i.sentence.clone())
}

#[test]
fn sleep_more_than_usual() {
    let s = with_days(
        HealthMetric::Sleep,
        &runs(&[(420.0, 28), (460.0, 7)]),
        friday(),
    );
    assert_eq!(
        first(&s),
        "You slept 40 min more than usual each night this week."
    );
    let (now, _, usual, _) = insights(&s, friday(), 4)[0].comparison.unwrap();
    assert!((now - 460.0 / 60.0).abs() < 1e-9);
    assert_eq!(usual, 7.0);
}

#[test]
fn sentences_against_the_usual_level() {
    let of = |m, list: &[(f64, usize)]| first(&with_days(m, &runs(list), friday()));
    assert_eq!(
        of(HealthMetric::Sleep, &[(420.0, 28), (425.0, 7)]),
        "Your sleep this week is close to your usual 7 h."
    );
    assert_eq!(
        of(HealthMetric::Steps, &[(8000.0, 28), (6000.0, 7)]),
        "You walked 25% less than usual this week."
    );
    assert_eq!(of(HealthMetric::Steps, &[(8000.0, 1), (9000.0, 1)]), "");
    // Written from the Swift code.
    assert_eq!(
        of(HealthMetric::Weight, &[(80.0, 14), (79.0, 76), (78.5, 14)]),
        "Your weight is down 1.5 kg over the last 3 months."
    );
    assert_eq!(
        of(HealthMetric::Workouts, &[(30.0, 2)]),
        "You worked out twice this week, more than your usual 0."
    );
}

#[test]
fn resting_heart_trend() {
    let list = runs(&[(62.0, 7), (60.0, 21), (58.0, 7)]);
    let s = with_days(HealthMetric::RestingHeartRate, &list, friday());
    assert_eq!(
        first(&s),
        "Your resting heart rate is trending down: 58 bpm this week, 62 a month ago."
    );
    assert!(insights(&s, friday(), 4)[0].trend.len() > 20);
}

#[test]
fn latest_and_usual() {
    let list = runs(&[(8000.0, 10), (12000.0, 1)]);
    let s = with_days(HealthMetric::Steps, &list, friday());
    let l = latest(&s, HealthMetric::Steps, friday()).unwrap();
    assert_eq!((l.value, l.usual), (12000.0, Some(8000.0)));
    assert_eq!(value_on(&s, HealthMetric::Steps, friday()), Some(12000.0));
}

#[test]
fn durations_and_units() {
    assert_eq!(duration(40.0), "40 min");
    assert_eq!(duration(-65.0), "1 h 5 min");
    assert_eq!(duration(120.0), "2 h");
    let nb = '\u{A0}';
    assert_eq!(
        keep_units("usual 7 h 27 min."),
        format!("usual 7{nb}h{nb}27{nb}min.")
    );
    assert_eq!(
        keep_units("down: 57 bpm this week"),
        format!("down: 57{nb}bpm this week")
    );
    assert_eq!(keep_units("You walked 9% less"), "You walked 9% less");
}

#[test]
fn the_picker_and_the_sections() {
    let choices = health_range_choices();
    let labels: Vec<_> = choices.iter().map(|c| c.label.as_str()).collect();
    assert_eq!(labels, ["D", "W", "M", "6M", "Y"]);
    assert_eq!(HealthDetailRange::Day.range(), HealthRange::Week);
    let sections = health_sections();
    assert_eq!(sections.iter().map(|s| s.metrics.len()).sum::<usize>(), 14);
    for s in &sections {
        for m in &s.metrics {
            assert!(m.hue == s.hue && !m.about.is_empty());
            assert_eq!(HealthMetric::from_wire(m.metric.wire()), Some(m.metric));
        }
    }
}

// MARK: the summary of a message

const HEADER: &str = "Health summary from Apple Health (iPhone), daily summaries computed on the phone, 2026-11-17 to 2026-12-16 (30 days). Read only; values are daily averages unless noted.";
const STEPS: &str = "- Steps (steps per day): average 20,069, low 23, high 34,780, previous period 13,980 (+43.6%), 30/30 days with data";

fn chip(lines: &[&str]) -> HealthSummaryView {
    let message = chat_message("q", &lines.join("\n"));
    health_summary_view(message["q\n\n".len()..].into()).unwrap()
}

#[test]
fn a_summary_becomes_a_chip() {
    let s = chip(&[HEADER, STEPS]);
    assert!(s.complete);
    assert_eq!(
        (s.days, s.notes.as_slice()),
        (Some(30), &[HEADER.into()][..])
    );
    assert_eq!(s.metrics.len(), 1);
    assert_eq!(s.metrics[0].name, "Steps");
    assert_eq!(s.metrics[0].unit.as_deref(), Some("steps per day"));
    assert_eq!(
        s.metrics[0].facts,
        [
            "average 20,069",
            "low 23",
            "high 34,780",
            "previous period 13,980 (+43.6%)",
            "30/30 days with data"
        ]
    );
    assert_eq!(s.title, "Health summary · Steps · 30 days");
}

#[test]
fn several_metrics_in_a_summary() {
    let sleep = "- Sleep (min): average 412, low 300, high 520, 28/30 days with data, stages per night (min): deep 60, rem 90, core 250";
    let heart = "- Resting heart rate (bpm): average 54, low 50, high 60, 30/30 days with data";
    let s = chip(&[HEADER, STEPS, sleep]);
    assert_eq!(s.title, "Health summary · Steps, Sleep · 30 days");
    assert_eq!(
        s.metrics[1].facts.last().unwrap(),
        "stages per night (min): deep 60, rem 90, core 250"
    );
    assert_eq!(
        chip(&[HEADER, STEPS, sleep, heart]).title,
        "Health summary · 3 metrics · 30 days"
    );
}

#[test]
fn cut_short_and_empty_summaries() {
    let cut = format!("<health_summary source=\"x\">\n{HEADER}\n{STEPS}");
    let s = health_summary_view(cut).unwrap();
    assert!(!s.complete && s.metrics[0].name == "Steps");
    assert_eq!(health_summary_view("hello".into()), None);
    assert_eq!(chip(&[STEPS]).title, "Health summary · Steps");
    let local =
        "Health summary from Apple Health (sample data), last 7 days. Daily summaries, read only.";
    assert_eq!(chip(&[local]).title, "Health summary · 7 days");
    let none = chip(&[HEADER, "No data synced yet."]);
    assert_eq!(none.notes.last().unwrap(), "No data synced yet.");
}

// MARK: the page, written from the Swift views

#[test]
fn dates_are_written() {
    let now = clock().now_ms;
    let minute = 60_000;
    for (back, text) in [
        (0, "now"),
        (minute, "1 minute ago"),
        (3 * 60 * minute, "3 hours ago"),
        (30 * 60 * minute, "yesterday"),
        (72 * 60 * minute, "3 days ago"),
        (8 * 24 * 60 * minute, "last week"),
    ] {
        assert_eq!(ago(now - back, now), text);
    }
    assert_eq!(
        span(day("2026-11-17"), day("2026-12-16")),
        "Nov 17 to Dec 16, 2026"
    );
    assert_eq!(
        span(day("2025-12-19"), day("2026-12-18")),
        "Dec 19, 2025 to Dec 18, 2026"
    );
    assert_eq!(views::day_label(friday() - 1, friday()), "Yesterday");
    assert_eq!(views::day_label(friday() - 4, friday()), "Mon, Dec 14");
    let tail = "Syncs with your Mac when it's back";
    assert_eq!(updated_note(None, clock()), tail);
    assert_eq!(
        updated_note(Some(now - 60 * minute), clock()),
        format!("Updated 09:00 · {tail}")
    );
    assert_eq!(
        updated_note(Some(now - 24 * 60 * minute), clock()),
        format!("Updated Dec 17, 2026 at 10:00 · {tail}")
    );
}

#[test]
fn the_page_of_the_sample_data() {
    let s = sample::snapshot(clock());
    let p = page(&s, HealthPlatform::Desktop, clock());
    let today = p.today.unwrap();
    assert_eq!(today.date, "Friday, Dec 18");
    let titles: Vec<_> = today.rings.iter().map(|r| r.title.as_str()).collect();
    assert_eq!(titles, ["Steps", "Sleep last night", "Mindful"]);
    assert_eq!(today.rings[0].goal_text, "/ 10,000 steps");
    assert_eq!(today.rings[1].goal_text, "/ 8\u{A0}h");
    assert!((1..=4).contains(&p.highlights.len()));
    assert_eq!(p.sections.len(), 6);
    let steps = &p.sections[0].cards[0];
    assert_eq!(steps.trend.len(), 14);
    assert_eq!(steps.date.as_deref(), Some("Today"));
    assert_eq!(
        steps.delta.as_ref().unwrap().subtitle.is_some(),
        steps.spoken.contains("usual")
    );
    assert_eq!(p.records.len(), 14);
    assert_eq!(p.records[0].dates, "2025-11-14 to 2026-12-18");
    assert_eq!(p.reads[0].title, "Agent: Sleep (30d)");
    assert_eq!(p.reads[2].detail, "Thu, Dec 17, refused");
    assert_eq!(p.source, "Apple Health on iPhone");
    assert_eq!(p.synced, "Last sync 4 minutes ago");
    assert_eq!(
        p.footnote,
        "From Apple Health on iPhone, synced 4 minutes ago. Stored on this Mac only."
    );

    let none = page(&Snapshot::default(), HealthPlatform::Android, clock());
    assert!(!none.has_data && none.today.is_none() && none.sections.is_empty());
    assert_eq!(none.records[0].dates, "Nothing synced");
    assert_eq!(
        (none.source.as_str(), none.synced.as_str()),
        ("Health Connect", "Not synced yet")
    );
}

#[test]
fn a_range_of_a_category() {
    let mut s = with_days(
        HealthMetric::Steps,
        &runs(&[(10_000.0, 7), (11_000.0, 6), (9_000.0, 1)]),
        tuesday(),
    );
    let m = HealthMetric::Steps;
    let d = detail(&s, m, HealthDetailRange::Week, tuesday());
    assert_eq!(d.headline, "Daily average");
    assert_eq!(d.dates, "Dec 9 to Dec 15, 2026");
    assert_eq!(
        d.delta.unwrap().subtitle.as_deref(),
        Some("vs previous week")
    );
    let stats: Vec<_> = d
        .stats
        .iter()
        .map(|s| (s.title.as_str(), s.text.as_str()))
        .collect();
    assert_eq!(
        stats,
        [
            ("Low", "9,000 steps"),
            ("Average", "10,714 steps"),
            ("High", "11,000 steps"),
            ("Total", "75,000 steps"),
            ("Goal met", "6 of 7 days"),
            ("Days with data", "7 of 7"),
        ]
    );
    let c = d.chart.unwrap();
    assert_eq!(c.goal_label.as_deref(), Some("Goal 10,000 steps"));
    assert_eq!(c.points[6].label, "Today");
    assert_eq!((c.ticks[0].label.as_str(), c.ticks.len()), ("Wed", 7));
    assert_eq!((c.few, d.ask_refused), (None, None));

    let year = detail(&s, m, HealthDetailRange::Year, tuesday());
    let c = year.chart.unwrap();
    assert_eq!(c.goal, None);
    assert_eq!(c.points[0].label, "December 2026");
    assert_eq!(c.points[0].note.as_deref(), Some("Daily average, 14 days"));
    assert_eq!(c.few.as_deref(), Some("Only 1 reading in this range."));

    s.category(m).allowed = false;
    let none = detail(
        &s,
        HealthMetric::Weight,
        HealthDetailRange::Month,
        tuesday(),
    );
    assert_eq!(none.empty_title.as_deref(), Some("No weight in this range"));
    assert_eq!(none.stats[0].text, "None");
    let refused = detail(&s, m, HealthDetailRange::Day, tuesday()).ask_refused;
    assert_eq!(
        refused.as_deref(),
        Some("Allow Steps in Accounts to ask about it.")
    );
}

#[test]
fn months_and_months_of_ticks() {
    let s = sample::snapshot(clock());
    let label = |r, i: usize| {
        let c = detail(&s, HealthMetric::Hrv, r, friday()).chart.unwrap();
        (c.ticks[i].label.clone(), c.ticks.len())
    };
    assert_eq!(label(HealthDetailRange::Month, 1), ("Nov 26".into(), 5));
    assert_eq!(label(HealthDetailRange::SixMonths, 0), ("Jul".into(), 6));
    assert_eq!(label(HealthDetailRange::Year, 0), ("Dec".into(), 7));
}

#[test]
fn a_night_with_its_stages() {
    let mut s = with_days(
        HealthMetric::Sleep,
        &runs(&[(480.0, 10), (420.0, 1)]),
        tuesday(),
    );
    let c = s.category(HealthMetric::Sleep);
    c.days[10].parts = parts(&[("deep", 60.0), ("core", 270.0), ("rem", 90.0)]);
    let d = detail(&s, HealthMetric::Sleep, HealthDetailRange::Day, tuesday());
    assert_eq!(
        (d.headline.as_str(), d.dates.as_str()),
        ("Last night", "Today")
    );
    let cards = d.day.unwrap();
    let goal = cards.goal.unwrap();
    assert_eq!(
        (goal.percent.as_str(), goal.sentence.as_str()),
        ("88%", "1 h to go")
    );
    assert_eq!(cards.usual.unwrap().sentence, "12% below your usual level.");
    assert_eq!(cards.band, None);
    let stages: Vec<_> = d
        .breakdown
        .iter()
        .map(|p| (p.title.as_str(), p.text.as_str(), p.note.as_str()))
        .collect();
    assert_eq!(
        stages,
        [
            ("Deep", "1 h", "14%"),
            ("Core", "4 h 30 min", "64%"),
            ("REM", "1 h 30 min", "21%"),
            ("Awake", "0 min", "0%"),
        ]
    );
    let month = detail(&s, HealthMetric::Sleep, HealthDetailRange::Month, tuesday());
    let c = month.chart.unwrap();
    assert_eq!((c.stages.len(), c.trend.y_max), (4, 10.0));
    assert_eq!(c.points[10].stages, [1.0, 4.5, 1.5, 0.0]);
}

#[test]
fn a_measure_has_the_band_of_its_day_and_workouts_their_activities() {
    let mut s = with_days(HealthMetric::HeartRate, &[60.0], tuesday());
    let d = &mut s.category(HealthMetric::HeartRate).days[0];
    (d.min, d.max) = (Some(50.0), Some(90.0));
    let w = &mut s.category(HealthMetric::Workouts).days;
    w.push(Day {
        parts: parts(&[("running", 30.0), ("yoga", 60.0)]),
        ..one("2026-12-14", 90.0)
    });
    w.push(Day {
        parts: parts(&[("running", 40.0)]),
        ..one("2026-12-15", 40.0)
    });
    let d = detail(
        &s,
        HealthMetric::HeartRate,
        HealthDetailRange::Day,
        tuesday(),
    );
    assert_eq!(d.headline, "Latest");
    assert_eq!(d.day.unwrap().band.unwrap().position, 0.25);
    let c = d.chart.unwrap();
    assert!(c.trend.shows_band);
    assert_eq!(c.points[0].note.as_deref(), Some("50 to 90 bpm"));
    let d = detail(
        &s,
        HealthMetric::Workouts,
        HealthDetailRange::Week,
        tuesday(),
    );
    let rows: Vec<_> = d
        .breakdown
        .iter()
        .map(|p| (p.title.as_str(), p.text.as_str(), p.note.as_str()))
        .collect();
    assert_eq!(
        rows,
        [
            ("running", "70 min", "2 sessions"),
            ("yoga", "60 min", "1 sessions")
        ]
    );
    assert_eq!(d.breakdown[0].hue, ChartHue::Green);
}

#[test]
fn chats_and_prompts() {
    let chat = |id: &str, title: &str, updated_at_ms| HealthChat {
        thread_id: id.into(),
        title: title.into(),
        updated_at_ms,
    };
    let got = health_chats(vec![
        chat("a", "Health · Steps", 1),
        chat("b", "Fix the build", 5),
        chat("c", "Health · Sleep check-in", 3),
    ]);
    assert_eq!(got, [chat("c", "Sleep check-in", 3), chat("a", "Steps", 1)]);
    assert_eq!(health_prompts().len(), 6);
    assert_eq!(
        health_metric_prompt(HealthMetric::Hrv, HealthRange::Month),
        "Look at my heart rate variability over the last 30 days. What stands out, and what should I keep an eye on?"
    );
}

// MARK: the state, written from HealthModel.swift

fn state_json(last_sync_ms: i64) -> String {
    let mut s = Snapshot::parse(STATE).unwrap();
    s.last_sync_ms = last_sync_ms;
    s.json().to_string()
}

fn model(folder: &std::path::Path) -> Page {
    Page::new(folder, None, None)
}

fn snapshot(p: &Page) -> Snapshot {
    p.read(|s| s.clone())
}

#[tokio::test]
async fn the_last_state_stays_without_the_machine() {
    let dir = tempfile::tempdir().unwrap();
    let p = model(dir.path());
    p.load(&Script::new([("GET /api/health-data", 200, state_json(5))]))
        .await;
    assert!(!p.is_away());
    p.load(&Script::new([("GET /api/health-data", 0, String::new())]))
        .await;
    assert!(p.is_away());
    assert_eq!(snapshot(&p).last_sync_ms, 5);
    assert_eq!(snapshot(&model(dir.path())), snapshot(&p));
}

#[tokio::test]
async fn health_turns_on_here_before_the_machine_knows() {
    let dir = tempfile::tempdir().unwrap();
    let p = model(dir.path());
    let c = Script::new([("PUT /api/health-data/settings", 0, String::new())]);
    p.turn_on(&c, vec![HealthMetric::Steps]).await;
    let s = snapshot(&p);
    assert!(s.enabled && p.is_away());
    assert!(s.allowed(HealthMetric::Steps) && !s.allowed(HealthMetric::Sleep));
    let body: serde_json::Value =
        serde_json::from_str(c.bodies.lock().unwrap()[0].as_ref().unwrap()).unwrap();
    assert_eq!(body["enabled"], true);
    assert_eq!(body["access"].as_object().unwrap().len(), 14);
    assert!(snapshot(&model(dir.path())).enabled);
}

#[tokio::test]
async fn the_first_sync_sends_everything_and_the_next_ones_two_weeks() {
    let dir = tempfile::tempdir().unwrap();
    let p = model(dir.path());
    let days = |n: usize| {
        let s = with_days(HealthMetric::Steps, &vec![100.0; n], friday());
        Collected::from([(HealthMetric::Steps, s.days(HealthMetric::Steps).to_vec())])
    };
    let sent = |c: &Script| {
        let body = c.bodies.lock().unwrap()[0].clone().unwrap();
        let v: serde_json::Value = serde_json::from_str(&body).unwrap();
        assert_eq!(v["device"], "Pixel");
        v["days"]["steps"].as_array().unwrap().len()
    };
    let steps = |status| {
        Script::new([
            ("POST /api/health-data/sync", status, String::from("{}")),
            ("GET /api/health-data", status, state_json(9)),
        ])
    };
    assert_eq!(p.begin_sync(), Some(400));
    assert_eq!(p.begin_sync(), None);
    // The machine is away: the days of the phone are shown.
    let c = steps(0);
    p.sync(&c, "Pixel".into(), days(40), friday()).await;
    assert_eq!(sent(&c), 40);
    assert!(p.is_away());
    assert_eq!(snapshot(&p).days(HealthMetric::Steps).len(), 40);

    assert_eq!(p.begin_sync(), Some(400));
    let c = steps(200);
    p.sync(&c, "Pixel".into(), days(40), friday()).await;
    c.done();
    assert_eq!(p.begin_sync(), Some(14));
    let c = steps(200);
    p.sync(&c, "Pixel".into(), days(40), friday()).await;
    assert_eq!(sent(&c), 14);
}

/// The screen closes during a sync, or during a question: both can start again.
#[tokio::test]
async fn work_whose_caller_goes_away_does_not_stay_under_way() {
    use futures_util::FutureExt;
    struct Never;
    impl crate::logic::calls::DaemonCalls for Never {
        fn call<'a>(
            &'a self,
            _: &'static str,
            _: String,
            _: Option<String>,
            _: u64,
        ) -> crate::logic::calls::CallFuture<'a> {
            Box::pin(std::future::pending())
        }
    }
    let dir = tempfile::tempdir().unwrap();
    let p = model(dir.path());
    assert!(p.begin_sync().is_some() && p.begin_sync().is_none());
    let sync = p.sync(&Never, "Pixel".into(), Default::default(), 20_000);
    assert!(sync.now_or_never().is_none());
    assert!(p.begin_sync().is_some());
}

#[tokio::test]
async fn a_question_starts_a_chat_with_the_summary() {
    let dir = tempfile::tempdir().unwrap();
    let p = model(dir.path());
    let q = || HealthQuestion {
        title: "Sleep".into(),
        prompt: "How do I sleep?".into(),
        range: HealthRange::Month,
        metric: Some(HealthMetric::Sleep),
    };
    let context = "GET /api/health-data/context?range=30d&category=sleep";
    let c = Script::new([
        (context, 200, r#"{"text":"- Sleep: 7 h"}"#.into()),
        (
            "POST /api/shell/no-project",
            200,
            r#"{"project_id":"none"}"#.to_string(),
        ),
        ("POST /api/dispatch", 200, "{}".into()),
        ("POST /api/dispatch", 200, "{}".into()),
    ]);
    let thread = p.start_chat(&c, q(), friday()).await.unwrap();
    c.done();
    let bodies = c.bodies.lock().unwrap().clone();
    let made = bodies[2].as_ref().unwrap();
    assert!(made.contains("Health · Sleep") && made.contains(&thread));
    assert!(bodies[3].as_ref().unwrap().contains("- Sleep: 7 h"));

    let c = Script::new([(context, 403, r#"{"errors":["No","Never"]}"#.to_string())]);
    assert_eq!(p.start_chat(&c, q(), friday()).await, None);
    assert_eq!(p.error().as_deref(), Some("No\nNever"));
}

#[tokio::test]
async fn sample_data_never_calls_the_machine() {
    let dir = tempfile::tempdir().unwrap();
    let p = Page::new(dir.path(), Some(clock()), None);
    let c = Script::new(Vec::<(&str, u16, String)>::new());
    p.load(&c).await;
    p.set_access(&c, HealthMetric::Weight, true).await;
    assert!(snapshot(&p).allowed(HealthMetric::Weight));
    assert_eq!(p.begin_sync(), None);
    let text = p.context(&c, HealthRange::Week, None, friday()).await;
    assert!(text.unwrap().contains("(sample data)"));
    p.delete_data(&c).await;
    assert!(!snapshot(&p).has_data());
    p.turn_off(&c).await;
    assert!(!snapshot(&p).enabled);
    assert!(!dir.path().join("health-snapshot.json").exists());
}

#[test]
fn a_delta_near_the_usual_level_is_flat() {
    let d = views::delta(HealthMetric::Steps, 100.5, 100.0, None);
    assert_eq!(d.direction, ChartDeltaDirection::Flat);
}
