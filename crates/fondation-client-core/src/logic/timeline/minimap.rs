//! Ticks along the thread (`TimelineMinimapView`): one per row, a sample when they do not fit.

use unicode_segmentation::UnicodeSegmentation;

use std::collections::HashSet;

use crate::logic::swift_text::{is_newline, prefix, trim};

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum MinimapKind {
    User,
    Assistant,
    Work,
    /// A card that waits for the user.
    Attention,
    Error,
    Other,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MinimapEntry {
    /// `TimelineRow.id`.
    pub id: String,
    pub kind: MinimapKind,
    /// The card beside the tick under the pointer.
    pub preview: String,
    /// Driver of the account that wrote a reply, for its mark.
    pub driver_kind: Option<String>,
    /// "Your message: fix the privacy policy".
    pub accessibility_label: String,
}

pub(crate) fn entry(
    id: String,
    kind: MinimapKind,
    preview: String,
    driver_kind: Option<String>,
) -> MinimapEntry {
    let text = if preview.is_empty() {
        "Untitled"
    } else {
        &preview
    };
    let accessibility_label = match kind {
        MinimapKind::User => format!("Your message: {text}"),
        MinimapKind::Assistant => format!("Reply: {text}"),
        MinimapKind::Attention => format!("Needs your attention: {text}"),
        MinimapKind::Error => format!("Error: {text}"),
        MinimapKind::Work | MinimapKind::Other => text.to_string(),
    };
    MinimapEntry {
        id,
        kind,
        preview,
        driver_kind,
        accessibility_label,
    }
}

fn plain(text: &str, limit: usize) -> String {
    // Character by character: the "#" of a keycap emoji is not a mark.
    let marks = text
        .graphemes(true)
        .take_while(|c| matches!(*c, "#" | ">" | "*" | "-" | "`" | " "));
    let text = &text[marks.map(str::len).sum::<usize>()..];
    prefix(&text.replace(['`', '*'], ""), limit).to_string()
}

/// A message on one line.
pub(crate) fn collapsed(text: &str, limit: usize) -> String {
    // Enough words for the limit: a message of a megabyte is not joined whole.
    let mut joined = String::new();
    for word in text.split_whitespace() {
        if !joined.is_empty() {
            joined.push(' ');
        }
        joined.push_str(word);
        if joined.len() > limit * 16 + 64 {
            break;
        }
    }
    plain(&joined, limit)
}

/// The first line that holds something.
pub(crate) fn first_line(text: &str) -> String {
    let mut lines = text.split(is_newline).map(trim);
    plain(lines.find(|l| !l.is_empty()).unwrap_or(""), 120)
}

/// The rail for the rows on screen.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct MinimapLayout {
    /// Height of a tick, 3 to 7 points.
    pub pitch: f64,
    /// Entries drawn, in order.
    pub shown: Vec<u32>,
    /// The grey band over the rows on screen; none when nothing is.
    pub band: Option<MinimapBand>,
    /// First and last entry on screen, for `minimap_step`.
    pub visible: Option<MinimapRange>,
    /// The chevrons work: there is a message of the user.
    pub can_step: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct MinimapBand {
    pub top: f64,
    pub height: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct MinimapRange {
    pub first: u32,
    pub last: u32,
}

/// Chevrons and their margins.
const CHROME: f64 = 2.0 * (12.0 + 6.0) + 16.0;

/// `max_height`: height for the whole rail; none when it is not bounded.
#[uniffi::export]
pub fn minimap_layout(
    entries: Vec<MinimapEntry>,
    visible_ids: Vec<String>,
    max_height: Option<f64>,
) -> MinimapLayout {
    let count = entries.len();
    let (pitch, room) = match max_height {
        Some(h) => {
            let pitch = ((h - CHROME) / count.max(1) as f64).clamp(3.0, 7.0);
            (pitch, (((h - CHROME) / pitch).floor()).max(1.0) as usize)
        }
        None => (7.0, count),
    };
    let kinds: Vec<MinimapKind> = entries.iter().map(|e| e.kind).collect();
    let shown = sample(&kinds, room);
    let ids: HashSet<&str> = visible_ids.iter().map(String::as_str).collect();
    let on_screen = |e: &MinimapEntry| ids.contains(e.id.as_str());
    let first = entries.iter().position(on_screen);
    let range = first.map(|first| {
        let last = entries.iter().rposition(on_screen).unwrap_or(first);
        (first, last)
    });
    let band = range.map(|(first, last)| {
        let from = shown.partition_point(|i| *i < first);
        let to = shown.partition_point(|i| *i <= last);
        if to > from {
            MinimapBand {
                top: from as f64 * pitch,
                height: (to - from) as f64 * pitch,
            }
        } else {
            // No tick drawn in the range: a thin band between its two neighbours.
            MinimapBand {
                top: (to as f64 * pitch - pitch / 2.0).max(0.0),
                height: pitch,
            }
        }
    });
    MinimapLayout {
        pitch,
        shown: shown.into_iter().map(|i| i as u32).collect(),
        band,
        visible: range.map(|(first, last)| MinimapRange {
            first: first as u32,
            last: last as u32,
        }),
        can_step: kinds.contains(&MinimapKind::User),
    }
}

/// `sample`: all when they fit, else messages of the user, cards and errors first, then an even
/// choice of the others.
pub(crate) fn sample(kinds: &[MinimapKind], room: usize) -> Vec<usize> {
    if kinds.len() <= room || room == 0 {
        return (0..kinds.len()).collect();
    }
    let is_key = |i: &usize| {
        matches!(
            kinds[*i],
            MinimapKind::User | MinimapKind::Attention | MinimapKind::Error
        )
    };
    let (key, others): (Vec<usize>, Vec<usize>) = (0..kinds.len()).partition(is_key);
    let spread = |from: &[usize], n: usize| -> Vec<usize> {
        let step = from.len() as f64 / n as f64;
        let pick = |k: usize| from[((k as f64 * step) as usize).min(from.len() - 1)];
        (0..n).map(pick).collect()
    };
    let mut kept = if key.len() >= room {
        spread(&key, room)
    } else if others.is_empty() {
        key
    } else {
        let free = spread(&others, room - key.len());
        key.into_iter().chain(free).collect()
    };
    kept.sort_unstable();
    kept.dedup();
    kept
}

/// The drawn tick under `y`: an index in `MinimapLayout.shown`. A press that moves over 3 points
/// scrubs from tick to tick, else it is a click when it ends.
#[uniffi::export]
pub fn minimap_index(y: f64, pitch: f64, shown_count: u32) -> Option<u32> {
    let last = shown_count.checked_sub(1)?;
    Some(((y / pitch).floor().max(0.0) as u32).min(last))
}

/// `step`: the message of the user before (`forward` false) or after the rows on screen, else after
/// `current`, the last one a chevron went to.
#[uniffi::export]
pub fn minimap_step(
    entries: Vec<MinimapEntry>,
    forward: bool,
    visible: Option<MinimapRange>,
    current: Option<u32>,
) -> Option<u32> {
    let mut users = entries
        .iter()
        .enumerate()
        .filter(|(_, e)| e.kind == MinimapKind::User)
        .map(|(i, _)| i as u32);
    match (forward, visible.map(|v| v.first).or(current)) {
        (true, Some(from)) => users.find(|i| *i > from),
        (true, None) => users.next(),
        (false, Some(from)) => users.rfind(|i| *i < from),
        (false, None) => users.next_back(),
    }
}

#[cfg(test)]
mod tests {
    use super::plain;

    #[test]
    fn a_keycap_emoji_is_not_a_mark() {
        assert_eq!(plain("## A `title`", 40), "A title");
        assert_eq!(
            plain("#\u{fe0f}\u{20e3} Tag list", 40),
            "#\u{fe0f}\u{20e3} Tag list"
        );
    }
}
