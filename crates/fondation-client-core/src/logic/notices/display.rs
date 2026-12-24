//! How notices show: the chip of a notice in the timeline (`FNoticeContent`) and the stack of
//! banners that shows one at a time (`NoticeStackLimit`).

use super::model::NoticePriority;
use crate::logic::swift;

/// A `system_notice` or `notification` item of the timeline.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TimelineNotice {
    pub label: String,
    /// Behind a tap on the chip; `None` when the label says it all.
    pub body: Option<String>,
    /// `exclamationmark.triangle` or `info.circle` (SF Symbols).
    pub symbol: String,
    pub warning: bool,
}

#[uniffi::export]
pub fn timeline_notice(
    level: Option<String>,
    title: Option<String>,
    message: Option<String>,
) -> TimelineNotice {
    let level = level.unwrap_or_default().to_lowercase();
    let warning = matches!(level.as_str(), "warning" | "warn" | "error");
    let (title, message) = (title.unwrap_or_default(), message.unwrap_or_default());
    let (heading, text) = (swift::trim(&title), swift::trim(&message));
    let word = if warning { "Warning" } else { "Notice" };
    let whole = || Some(text.to_string()).filter(|t| !t.is_empty());
    let (label, body) = if !heading.is_empty() {
        (heading, whole())
    } else if !swift::has_line_feed(text) && swift::count(text) <= 64 {
        (if text.is_empty() { word } else { text }, None)
    } else {
        (word, whole())
    };
    TimelineNotice {
        label: label.into(),
        symbol: if warning || !heading.is_empty() {
            "exclamationmark.triangle"
        } else {
            "info.circle"
        }
        .into(),
        body,
        warning,
    }
}

/// Weight of a notice among the banners above the composer. The thread's own banners have 2 for
/// an error, 1 for a warning, 0 otherwise.
#[uniffi::export]
pub fn notice_stack_priority(priority: NoticePriority) -> i32 {
    match priority {
        NoticePriority::Low => -1,
        NoticePriority::Normal => 0,
        _ => 1,
    }
}

/// Which banners of a stack show. The hidden ones stay alive: their timers go on.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BannerStack {
    /// Positions to show.
    pub shown: Vec<u32>,
    /// `+2 more`, or `Show less` when unfolded; `None` for one banner or none.
    pub chip: Option<String>,
    pub chip_label: Option<String>,
    /// Folded again when one banner is left.
    pub expanded: bool,
}

/// `priorities`: one per banner in order; `None` for a banner that draws nothing.
#[uniffi::export]
pub fn banner_stack(priorities: Vec<Option<i32>>, expanded: bool) -> BannerStack {
    let live: Vec<(u32, i32)> = (0..)
        .zip(priorities)
        .filter_map(|(i, p)| Some((i, p?)))
        .collect();
    let hidden = live.len().saturating_sub(1);
    let expanded = expanded && hidden > 0;
    let shown = if expanded {
        live.iter().map(|(i, _)| *i).collect()
    } else {
        // The first of equals.
        live.iter()
            .copied()
            .reduce(|best, x| if x.1 > best.1 { x } else { best })
            .map(|(i, _)| i)
            .into_iter()
            .collect()
    };
    let text = |folded: String, open: &str| {
        (hidden > 0).then(|| if expanded { open.into() } else { folded })
    };
    BannerStack {
        shown,
        chip: text(format!("+{hidden} more"), "Show less"),
        chip_label: text(format!("{hidden} more notices"), "Show fewer notices"),
        expanded,
    }
}

/// When a notice came: "now", "2 min. ago", "yesterday", "3 wk. ago" (the named, abbreviated
/// relative dates of the Apple apps).
#[uniffi::export]
pub fn notice_age(at_ms: i64, now_ms: i64) -> String {
    let s = (now_ms - at_ms) / 1000;
    let (n, unit, last) = match s {
        ..1 => return "now".into(),
        1..60 => (s, "sec.", ""),
        60..3_600 => (s / 60, "min.", ""),
        3_600..86_400 => (s / 3_600, "hr.", ""),
        86_400..604_800 => (s / 86_400, "days", "yesterday"),
        604_800..2_592_000 => (s / 604_800, "wk.", "last wk."),
        2_592_000..31_536_000 => (s / 2_592_000, "mo.", "last mo."),
        _ => (s / 31_536_000, "yr.", "last yr."),
    };
    if n == 1 && !last.is_empty() {
        last.into()
    } else {
        format!("{n} {unit} ago")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn notice(level: &str, title: &str, message: &str) -> TimelineNotice {
        timeline_notice(Some(level.into()), Some(title.into()), Some(message.into()))
    }

    /// Written from `FNoticeContent.make` and `FondationTimelineStyleTests`.
    #[test]
    fn short_notice_is_its_own_label_and_a_long_one_hides() {
        let n = notice("info", "", " Model changed ");
        assert_eq!(
            (n.label.as_str(), n.body, n.symbol.as_str(), n.warning),
            ("Model changed", None, "info.circle", false)
        );
        let long = "x".repeat(65);
        let n = notice("WARN", "", &long);
        assert_eq!(
            (n.label.as_str(), n.body.as_deref(), n.warning),
            ("Warning", Some(long.as_str()), true)
        );
        assert_eq!(notice("info", "", "a\nb").label, "Notice");
        assert_eq!(
            (notice("error", "", "").label, notice("", "", " ").label),
            ("Warning".into(), "Notice".into())
        );
        let n = notice("info", "Claude Code notice", "Hello");
        assert_eq!(
            (n.label.as_str(), n.body.as_deref()),
            ("Claude Code notice", Some("Hello"))
        );
        assert_eq!(
            (n.symbol.as_str(), n.warning),
            ("exclamationmark.triangle", false)
        );
        assert_eq!(notice("", "T", "").body, None);
    }

    #[test]
    fn empty_banners_do_not_count() {
        let s = banner_stack(vec![None, Some(0), Some(2), Some(2), None], false);
        assert_eq!((s.shown, s.chip.as_deref()), (vec![2], Some("+2 more")));
        let s = banner_stack(vec![None, Some(0), Some(2)], true);
        assert_eq!(
            (s.shown, s.chip.as_deref(), s.expanded),
            (vec![1, 2], Some("Show less"), true)
        );
        let s = banner_stack(vec![None, Some(0)], true);
        assert_eq!((s.shown, s.chip, s.expanded), (vec![1], None, false));
        assert!(banner_stack(vec![], false).shown.is_empty());
        assert_eq!(notice_stack_priority(NoticePriority::Critical), 1);
        assert_eq!(notice_stack_priority(NoticePriority::Low), -1);
    }

    #[test]
    fn a_date_reads_in_words() {
        let ago = |s: i64| notice_age(0, s * 1000);
        assert_eq!([ago(0), ago(-5), ago(30)], ["now", "now", "30 sec. ago"]);
        assert_eq!([ago(150), ago(7_200)], ["2 min. ago", "2 hr. ago"]);
        assert_eq!([ago(90_000), ago(200_000)], ["yesterday", "2 days ago"]);
        assert_eq!([ago(700_000), ago(2_000_000)], ["last wk.", "3 wk. ago"]);
        assert_eq!([ago(2_600_000), ago(70_000_000)], ["last mo.", "2 yr. ago"]);
    }
}
