//! The summary a chat started from Health carries (`HealthSummaryAttachment.swift`,
//! `HealthModel.chatMessage`). The agent gets it as text; the timeline shows the question and a
//! chip. `timeline` cuts the block out of the message; its content is read here.

use std::sync::LazyLock;

use regex::Regex;

use super::maths::{HealthRange, Snapshot, compare};
use super::metrics::{HealthMetric, METRICS, percent};
use crate::logic::swift;

pub(crate) const CHAT_PREFIX: &str = "Health · ";
const OPEN: &str = "<health_summary source=\"Fondation Health\" note=\"Daily summaries the user shared from Apple Health. Not medical advice; suggest a clinician for medical concerns.\">";
const CLOSE: &str = "</health_summary>";

/// The first message of the chat.
pub(crate) fn chat_message(prompt: &str, context: &str) -> String {
    format!("{prompt}\n\n{OPEN}\n{context}\n{CLOSE}")
}

/// The text of the machine's `context`, made here for the sample data.
pub(crate) fn local_context(
    s: &Snapshot,
    range: HealthRange,
    metric: Option<HealthMetric>,
    today: i64,
) -> String {
    let mut lines = vec![format!(
        "Health summary from Apple Health (sample data), last {} days. Daily summaries, read only.",
        range.days()
    )];
    let wanted = METRICS
        .into_iter()
        .filter(|m| metric.is_none_or(|only| only == *m) && s.allowed(*m));
    for m in wanted {
        let c = compare(s.days(m), m, range, today);
        let Some(average) = c.current.average else {
            continue;
        };
        let text = |v: Option<f64>| m.format(v.unwrap_or(average));
        let change = c
            .change_percent
            .map(|p| format!(", {} vs {}", percent(p), range.previous()));
        lines.push(format!(
            "- {}: average {}, low {}, high {}{}, {}/{} days with data",
            m.title(),
            m.format(average),
            text(c.current.low),
            text(c.current.high),
            change.unwrap_or_default(),
            c.current.days,
            range.days()
        ));
    }
    lines.join("\n")
}

/// "Steps (steps per day): average 20,069, low 23".
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct HealthSummaryLine {
    pub name: String,
    pub unit: Option<String>,
    pub facts: Vec<String>,
}

/// The chip under the question, and what it opens.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct HealthSummaryView {
    /// "Health summary · Steps, Sleep · 30 days".
    pub title: String,
    /// Lines that are not about a category.
    pub notes: Vec<String>,
    pub metrics: Vec<HealthSummaryLine>,
    pub days: Option<u32>,
    /// False when the message was cut.
    pub complete: bool,
}

/// `block`: the block of a message, with its tags. `None`: it is not one.
#[uniffi::export]
pub fn health_summary_view(block: String) -> Option<HealthSummaryView> {
    let rest = block.strip_prefix("<health_summary")?;
    let (_, body) = rest.split_once('>')?;
    let (body, complete) = match body.split_once(CLOSE) {
        Some((body, _)) => (body, true),
        None => (body, false),
    };
    let (mut notes, mut metrics) = (vec![], vec![]);
    for line in body.split(swift::is_newline).map(swift::trim_spaces) {
        match line.strip_prefix("- ").and_then(metric_line) {
            _ if line.is_empty() => {}
            Some(m) => metrics.push(m),
            None => notes.push(line.to_string()),
        }
    }
    let days = notes.iter().find_map(|n| days_in(n));
    let mut title = vec!["Health summary".to_string()];
    match &metrics[..] {
        [] => {}
        [a] => title.push(a.name.clone()),
        [a, b] => title.push(format!("{}, {}", a.name, b.name)),
        many => title.push(format!("{} metrics", many.len())),
    }
    title.extend(days.map(|d| match d {
        1 => "1 day".into(),
        d => format!("{d} days"),
    }));
    Some(HealthSummaryView {
        title: title.join(" · "),
        notes,
        metrics,
        days,
        complete,
    })
}

fn metric_line(line: &str) -> Option<HealthSummaryLine> {
    let (label, facts) = line.split_once(": ")?;
    let with_unit = label.strip_suffix(')').and_then(|l| l.rsplit_once(" ("));
    let (name, unit) = match with_unit {
        Some((name, unit)) => (name, Some(unit.to_string())),
        None => (label, None),
    };
    if name.is_empty() {
        return None;
    }
    let mut out: Vec<String> = vec![];
    // The numbers have a comma without a space.
    for fact in facts.split(", ").map(swift::trim_spaces) {
        match out.last_mut() {
            _ if fact.is_empty() => {}
            // "stages per night (min): deep 60, rem 90" is one fact.
            Some(last) if last.contains(": ") => *last += &format!(", {fact}"),
            _ => out.push(fact.into()),
        }
    }
    Some(HealthSummaryLine {
        name: name.into(),
        unit,
        facts: out,
    })
}

/// "(30 days)" or "last 30 days".
fn days_in(note: &str) -> Option<u32> {
    static IN_BRACKETS: LazyLock<Regex> =
        LazyLock::new(|| Regex::new(r"\((\d+) days?\)").expect("a constant pattern"));
    static LAST: LazyLock<Regex> =
        LazyLock::new(|| Regex::new(r"last (\d+) days?").expect("a constant pattern"));
    [&IN_BRACKETS, &LAST]
        .into_iter()
        .find_map(|re| re.captures(note)?[1].parse().ok())
}
