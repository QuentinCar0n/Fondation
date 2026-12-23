//! The journal of a bot in plain words, and its numbers (`BotDayText.swift`,
//! `BotJournalVisuals.swift`).

use super::model::{BotJournalDecision, BotJournalEntry, BotJournalOutcome};
use super::wire::capitalized;
use crate::logic::clock::LocalClock;

/// An action in words, never the id of a tool.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotActionLook {
    pub text: String,
    /// SF Symbol, for a row without a capture.
    pub symbol: String,
}

#[uniffi::export]
pub fn bot_action_look(tool: String) -> BotActionLook {
    let (text, symbol) = match tool.as_str() {
        "app_list" => ("List apps", "square.grid.2x2"),
        "open_app" => ("Open app", "square.grid.2x2"),
        "type_text" => ("Type text", "keyboard"),
        "read_window" => ("Read window", "text.viewfinder"),
        "screenshot" => ("Take a screenshot", "camera.viewfinder"),
        "click" => ("Click", "cursorarrow.click"),
        "double_click" => ("Double-click", "cursorarrow.click"),
        "right_click" => ("Right-click", "cursorarrow.click"),
        "scroll" => ("Scroll", "arrow.up.and.down"),
        "drag" => ("Drag", "hand.draw"),
        "key" | "keys" => ("Press keys", "keyboard"),
        "wait" => ("Wait", "bolt"),
        _ => ("", "bolt"),
    };
    BotActionLook {
        text: if text.is_empty() {
            capitalized(&tool.replace(['_', '-'], " "))
        } else {
            text.into()
        },
        symbol: symbol.into(),
    }
}

/// The time of an action: "15:05" today, "Dec 18, 2026 at 15:05" another day.
#[uniffi::export]
pub fn bot_journal_time(at_ms: i64, clock: LocalClock) -> String {
    let time = clock.time(at_ms);
    if clock.day(at_ms) == clock.today() {
        time
    } else {
        format!("{} at {time}", clock.date(at_ms))
    }
}

/// Numbers of the entries on screen.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotJournalSummary {
    pub actions: u32,
    /// Those the user had to answer.
    pub asked: u32,
    pub problems: u32,
    pub median_ms: Option<i64>,
    /// Actions over the time they cover, oldest first: 16 bars, or one, or none. The sparkline
    /// shows from two.
    pub buckets: Vec<u32>,
}

#[uniffi::export]
pub fn bot_journal_summary(entries: Vec<BotJournalEntry>) -> BotJournalSummary {
    use BotJournalDecision::{ApprovedOnce, ApprovedSession, Denied, Timeout};
    const BARS: usize = 16;
    let count = |test: &dyn Fn(&&BotJournalEntry) -> bool| entries.iter().filter(test).count();
    let mut durations: Vec<i64> = entries.iter().map(|e| e.duration_ms).collect();
    durations.sort_unstable();
    let times: Vec<i64> = entries
        .iter()
        .map(|e| e.created_at)
        .filter(|t| *t > 0)
        .collect();
    let buckets = match (times.iter().min(), times.iter().max()) {
        (Some(lo), Some(hi)) if hi > lo => {
            let mut bars = vec![0; BARS];
            for t in &times {
                let share = (t - lo) as f64 / (hi - lo) as f64;
                bars[((share * BARS as f64) as usize).min(BARS - 1)] += 1;
            }
            bars
        }
        (Some(_), _) => vec![times.len() as u32],
        _ => vec![],
    };
    BotJournalSummary {
        actions: entries.len() as u32,
        asked: count(&|e| {
            matches!(
                e.decision,
                ApprovedOnce | ApprovedSession | Denied | Timeout
            )
        }) as u32,
        problems: count(&|e| {
            !matches!(
                e.outcome,
                BotJournalOutcome::Ok | BotJournalOutcome::Unknown { .. }
            )
        }) as u32,
        median_ms: durations.get(durations.len() / 2).copied(),
        buckets,
    }
}
