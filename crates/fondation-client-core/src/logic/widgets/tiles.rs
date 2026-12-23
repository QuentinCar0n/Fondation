//! Live notifications of a turn and of a dictation (`FondationTurnActivity.swift`,
//! `FondationDictationActivity.swift`), and the band of a day (`Timeline.swift`). The one of a bot
//! is in `bots::activity`.

use chrono::{DateTime, Local, TimeZone, Timelike};

use crate::logic::misc::status::{status_of_turn, status_view};
use crate::logic::plan::counted;

/// The notification of a running turn, made by the app while it receives the activity. Its
/// buttons: Stop; and while an approval waits, Allow (once) and Not now, for that request only.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TurnTile {
    /// "Working", "Needs you", "Done", "Failed", "Stopped".
    pub headline: String,
    /// SF Symbol of the Apple apps.
    pub symbol: String,
    /// The turn is over: the last state, then the notification goes.
    pub is_final: bool,
}

/// `phase`: the kind of the run state of the thread.
#[uniffi::export]
pub fn turn_tile(phase: String) -> TurnTile {
    let is_final = matches!(
        phase.as_str(),
        "completed" | "idle" | "settled" | "failed" | "error" | "errored"
    );
    let v = status_view(status_of_turn(phase));
    TurnTile {
        headline: v.label,
        symbol: v.symbol,
        is_final,
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum DictationTileStatus {
    Recording,
    Paused,
    /// The microphone picks nothing up.
    Warning,
    Transcribing,
    Done,
    Saved,
}

/// `segments`: those still to transcribe.
#[uniffi::export]
pub fn dictation_tile_headline(status: DictationTileStatus, segments: u32) -> String {
    match status {
        DictationTileStatus::Recording => "Recording".into(),
        DictationTileStatus::Paused => "Paused".into(),
        DictationTileStatus::Warning => "Mic not picking up".into(),
        DictationTileStatus::Transcribing if segments > 0 => format!(
            "Transcribing… {}",
            counted(segments as usize, "segment", "segments")
        ),
        DictationTileStatus::Transcribing => "Transcribing…".into(),
        DictationTileStatus::Done => "Transcribed".into(),
        DictationTileStatus::Saved => "Saved, transcribes in Fondation".into(),
    }
}

/// Place of a span in a window of time, as parts of its width.
#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct DaySpanFrame {
    pub x: f64,
    pub width: f64,
}

/// Cut at the window; `None`: outside, or empty.
#[uniffi::export]
pub fn day_span_frame(
    start_ms: i64,
    end_ms: i64,
    from_ms: i64,
    to_ms: i64,
) -> Option<DaySpanFrame> {
    let (start, end) = (start_ms.max(from_ms), end_ms.min(to_ms));
    let total = (to_ms - from_ms) as f64;
    (total > 0.0 && end > start).then(|| DaySpanFrame {
        x: (start - from_ms) as f64 / total,
        width: (end - start) as f64 / total,
    })
}

/// The hours of the window that are multiples of `step`, in the zone of the device.
#[uniffi::export]
pub fn day_ticks(from_ms: i64, to_ms: i64, step: u32) -> Vec<i64> {
    ticks_in(&Local, from_ms, to_ms, step)
}

pub(super) fn ticks_in<Tz: TimeZone>(tz: &Tz, from_ms: i64, to_ms: i64, step: u32) -> Vec<i64> {
    const HOUR_MS: i64 = 3_600_000;
    let local = |ms: i64| -> Option<DateTime<Tz>> { tz.timestamp_millis_opt(ms).earliest() };
    let Some(first) = local(from_ms).filter(|_| step > 0 && to_ms > from_ms) else {
        return vec![];
    };
    let past = i64::from(first.minute() * 60 + first.second()) * 1000 + from_ms.rem_euclid(1000);
    let start = from_ms - past + if past > 0 { HOUR_MS } else { 0 };
    (start..=to_ms)
        .step_by(HOUR_MS as usize)
        .filter(|ms| local(*ms).is_some_and(|t| t.hour() % step == 0))
        .collect()
}
