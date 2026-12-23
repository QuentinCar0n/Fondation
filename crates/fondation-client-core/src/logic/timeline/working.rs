//! The working row (`AgentThinkingIndicator.swift`, `FondationWorkingMark.swift`) and the reading
//! sizes (`ReadingMetrics.swift`).

use super::blocks::{TimelineLayout, TimelineTheme};
use crate::logic::text::format::elapsed_timer;

/// "Working indicator".
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, uniffi::Enum)]
pub enum WorkingIndicator {
    #[default]
    Auto,
    Fondation,
    Claude,
    Codex,
    Conductor,
    Minimal,
}

/// `resolved`: the style shown for the setting. Auto follows the theme, then the account.
#[uniffi::export]
pub fn working_indicator(
    setting: WorkingIndicator,
    theme: TimelineTheme,
    provider_instance_id: String,
) -> WorkingIndicator {
    if setting != WorkingIndicator::Auto {
        return setting;
    }
    match theme {
        TimelineTheme::Claude => WorkingIndicator::Claude,
        TimelineTheme::Codex => WorkingIndicator::Codex,
        TimelineTheme::Fondation => {
            let id = provider_instance_id.to_lowercase();
            if id.contains("codex") || id.contains("openai") {
                WorkingIndicator::Codex
            } else if id.contains("claude") || id.contains("anthropic") {
                WorkingIndicator::Claude
            } else {
                WorkingIndicator::Fondation
            }
        }
    }
}

/// The texts of the working row at one instant.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct WorkingRowText {
    /// "Working", or the verb of the Claude style with its ellipsis.
    pub word: String,
    /// The spark of the Claude style, the dot of the Codex style.
    pub mark: Option<String>,
    /// "(12s · ↑ 1.2k tokens · esc to interrupt)"; the bare time for the other styles.
    pub hint: String,
}

const SPARKS: [&str; 10] = ["·", "✢", "✳", "✶", "✻", "✽", "✻", "✶", "✳", "✢"];
const VERBS: [&str; 22] = [
    "Thinking",
    "Pondering",
    "Musing",
    "Cogitating",
    "Percolating",
    "Brewing",
    "Mulling",
    "Noodling",
    "Simmering",
    "Synthesizing",
    "Ruminating",
    "Marinating",
    "Conjuring",
    "Tinkering",
    "Moseying",
    "Puttering",
    "Wrangling",
    "Crafting",
    "Spelunking",
    "Finagling",
    "Hatching",
    "Ideating",
];

/// `time_s` is the animation clock (none: reduced motion, nothing moves), `seed` the thread id. The
/// words change every 3.2 s and the spark 8 times a second: no need to ask more often than that.
#[uniffi::export]
pub fn working_row_text(
    style: WorkingIndicator,
    layout: TimelineLayout,
    time_s: Option<f64>,
    elapsed_s: Option<i64>,
    tokens: Option<u64>,
    seed: String,
) -> WorkingRowText {
    let desktop = layout == TimelineLayout::Desktop;
    let elapsed = elapsed_s.map(|s| elapsed_timer(s.max(0)));
    match style {
        WorkingIndicator::Claude | WorkingIndicator::Auto => {
            let seed = seed
                .chars()
                .fold(0_u64, |h, c| h.wrapping_add(u64::from(u32::from(c))));
            let turn = |every: f64| time_s.map_or(0, |t| (t.max(0.0) / every) as u64);
            let verb = VERBS[(turn(3.2).wrapping_add(seed) % VERBS.len() as u64) as usize];
            let spark = match time_s {
                Some(_) => SPARKS[(turn(0.125) % SPARKS.len() as u64) as usize],
                None => "✻",
            };
            let tokens = tokens.map(|n| format!("↑ {} tokens", token_count(n)));
            let esc = desktop.then(|| "esc to interrupt".to_string());
            let parts: Vec<String> = [elapsed, tokens, esc].into_iter().flatten().collect();
            WorkingRowText {
                word: format!("{verb}…"),
                mark: Some(spark.into()),
                hint: parenthesized(&parts, " · "),
            }
        }
        WorkingIndicator::Codex => {
            let esc = desktop.then(|| "esc to interrupt".to_string());
            let parts: Vec<String> = [elapsed, esc].into_iter().flatten().collect();
            WorkingRowText {
                word: "Working".into(),
                mark: Some("•".into()),
                hint: parenthesized(&parts, " • "),
            }
        }
        _ => WorkingRowText {
            word: "Working".into(),
            mark: None,
            hint: elapsed.unwrap_or_default(),
        },
    }
}

fn parenthesized(parts: &[String], separator: &str) -> String {
    if parts.is_empty() {
        String::new()
    } else {
        format!("({})", parts.join(separator))
    }
}

/// "940" or "1.2k".
pub(crate) fn token_count(n: u64) -> String {
    if n < 1000 {
        n.to_string()
    } else {
        format!("{:.1}k", n as f64 / 1000.0)
    }
}

/// Smootherstep.
fn ease(x: f64) -> f64 {
    let x = x.clamp(0.0, 1.0);
    x * x * x * (x * (x * 6.0 - 15.0) + 10.0)
}

/// Place in a cycle, from 0 to 1.
fn phase(t: f64, period: f64, delay: f64) -> f64 {
    (t - delay).rem_euclid(period) / period
}

/// Angle in degrees of a blade of the Fondation mark: one eased turn of 1.25 s, then rest, every
/// 2.6 s. The apps animate with these numbers; this function is the reference.
#[uniffi::export]
pub fn working_mark_angle(time_s: f64, delay_s: f64) -> f64 {
    ease(phase(time_s, 2.6, delay_s) * 2.6 / 1.25) * 360.0
}

/// Middle of the light that crosses the word, in widths of the word, for a cycle of `period_s` (2.4
/// for Fondation, 2.2 for Codex, 2.0 for Claude).
#[uniffi::export]
pub fn working_word_band(time_s: f64, period_s: f64) -> f64 {
    -0.4 + phase(time_s, period_s, 0.0) * 1.8
}

/// Sizes of the reading views, in points.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ReadingMetrics {
    /// Text of messages and replies.
    pub message: f64,
    /// Title in the thread list of a computer.
    pub list_title: f64,
    /// Space between two rows.
    pub timeline_gap: f64,
    /// Space between a reply and its actions.
    pub reply_actions_gap: f64,
}

/// `scale` on a phone: the text scale of the system (body, 17 points) times Text size / 16. On a
/// computer: Text size, from 10 to 24, over 16. A tablet in the desktop layout keeps 15.
#[uniffi::export]
pub fn reading_metrics(layout: TimelineLayout, scale: f64) -> ReadingMetrics {
    let (message, reply_actions_gap) = match layout {
        TimelineLayout::Mobile => (17.0, 12.0),
        TimelineLayout::Desktop => (15.0, 8.0),
    };
    ReadingMetrics {
        message: f64::round(message * scale),
        list_title: 14.0,
        timeline_gap: 22.0,
        reply_actions_gap,
    }
}
