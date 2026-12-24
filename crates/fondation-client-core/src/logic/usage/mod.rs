//! USAGE: which limit matters, when the ring changes color, and the texts of the usage pages
//! (`UsageRingMath.swift`, derived figures of `FondationAPI+Activity.swift`). The page of the
//! desktop app and its account bar are in the modules.

mod figures;
mod limits;
mod phone;
mod prices;
mod report;

pub(crate) use figures::capitalized;
pub use figures::*;
pub use limits::*;
pub use phone::*;
pub use prices::*;
pub use report::*;

/// Color band of a used percent: accent, orange from 80 %, red from 95 %.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum UsageLevel {
    Normal,
    Warning,
    Critical,
}

#[uniffi::export]
pub fn usage_level(used_percent: f64) -> UsageLevel {
    if used_percent >= 95.0 {
        UsageLevel::Critical
    } else if used_percent >= 80.0 {
        UsageLevel::Warning
    } else {
        UsageLevel::Normal
    }
}

/// One limit window of one account.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct UsageWindow {
    pub id: String,
    pub used_percent: f64,
    pub resets_at_ms: Option<i64>,
}

/// Used percent from 0 to 100. A window whose reset time has passed is back to 0.
#[uniffi::export]
pub fn effective_usage(used_percent: f64, resets_at_ms: Option<i64>, now_ms: i64) -> f64 {
    if resets_at_ms.is_some_and(|r| r <= now_ms) {
        return 0.0;
    }
    used_percent.clamp(0.0, 100.0)
}

/// Position of the most constrained window: the highest percent; on a tie, the one that resets
/// last (never, for a window without a reset).
#[uniffi::export]
pub fn most_constrained_window(windows: Vec<UsageWindow>, now_ms: i64) -> Option<u32> {
    let key = |w: &UsageWindow| {
        (
            effective_usage(w.used_percent, w.resets_at_ms, now_ms),
            w.resets_at_ms.unwrap_or(i64::MAX),
        )
    };
    let mut best: Option<usize> = None;
    for (i, w) in windows.iter().enumerate() {
        // The first of equals stays, as `max(by:)` does.
        if best.is_none_or(|b| key(&windows[b]) < key(w)) {
            best = Some(i);
        }
    }
    best.map(|i| i as u32)
}

/// Time left before a reset: `2h 14m`, `3d 4h`, `12m`, `now`. `None` without a reset time.
#[uniffi::export]
pub fn usage_countdown(resets_at_ms: Option<i64>, now_ms: i64) -> Option<String> {
    let s = (resets_at_ms? - now_ms) / 1000;
    if s <= 0 {
        return Some("now".into());
    }
    let (d, h, m) = (s / 86_400, s % 86_400 / 3600, s % 3600 / 60);
    Some(match (d, h) {
        (0, 0) => format!("{}m", m.max(1)),
        (0, h) => format!("{h}h {m}m"),
        (d, 0) => format!("{d}d"),
        (d, h) => format!("{d}d {h}h"),
    })
}

/// Length of a window in words. `None` when unknown.
#[uniffi::export]
pub fn usage_window_label(minutes: Option<i64>) -> Option<String> {
    let m = minutes.filter(|m| *m > 0)?;
    Some(if m % 1440 == 0 {
        match m / 1440 {
            1 => "Daily window".into(),
            28..=31 => "Monthly window".into(),
            d => format!("{d}-day window"),
        }
    } else if m % 60 == 0 {
        format!("{}-hour window", m / 60)
    } else {
        format!("{m}-minute window")
    })
}

/// Why an account shows no limits.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum UsageIssue {
    NotSignedIn,
    SignInExpired,
    UsageAccessOff,
    Unreachable,
    Other,
}

/// Read from the machine's error text.
#[uniffi::export]
pub fn usage_issue(message: Option<String>) -> UsageIssue {
    let m = message.unwrap_or_default().to_lowercase();
    let has = |words: &[&str]| words.iter().any(|w| m.contains(w));
    if has(&["usage access"]) {
        UsageIssue::UsageAccessOff
    } else if has(&["expired"]) {
        UsageIssue::SignInExpired
    } else if has(&["sign in", "not signed", "log in"]) {
        UsageIssue::NotSignedIn
    } else if has(&["could not reach", "did not answer", "timed out"]) {
        UsageIssue::Unreachable
    } else {
        UsageIssue::Other
    }
}

#[uniffi::export]
pub fn usage_issue_title(issue: UsageIssue) -> String {
    match issue {
        UsageIssue::NotSignedIn => "Not signed in",
        UsageIssue::SignInExpired => "Sign-in expired",
        UsageIssue::UsageAccessOff => "Usage access off for this account",
        UsageIssue::Unreachable => "Provider unreachable",
        UsageIssue::Other => "Limits unavailable",
    }
    .into()
}

/// What a screen reader says of the ring.
#[uniffi::export]
pub fn usage_ring_label(
    used_percent: Option<f64>,
    account: Option<String>,
    window: Option<String>,
) -> String {
    match (used_percent, account, window) {
        (Some(p), Some(a), Some(w)) => {
            format!("Usage, {}% of {a} {w} limit used", p.round() as i64)
        }
        _ => "Usage, no limits reported".into(),
    }
}

/// Tokens of a total: input, output and both caches. Reasoning tokens are inside the output.
#[uniffi::export]
pub fn usage_total_tokens(input: u64, output: u64, cache_read: u64, cache_write: u64) -> u64 {
    input + output + cache_read + cache_write
}

/// Progress of the scan of the agents' logs, 0 to 1: by bytes, else by files.
#[uniffi::export]
pub fn usage_scan_fraction(
    bytes_done: u64,
    bytes_total: u64,
    files_done: u64,
    files_total: u64,
) -> f64 {
    let part = |done: u64, total: u64| (done as f64 / total as f64).min(1.0);
    if bytes_total > 0 {
        part(bytes_done, bytes_total)
    } else if files_total > 0 {
        part(files_done, files_total)
    } else {
        0.0
    }
}

/// Title of a thread in the usage tables.
#[uniffi::export]
pub fn usage_thread_title(title: String, deleted: Option<bool>) -> String {
    if deleted == Some(true) {
        "Deleted conversation".into()
    } else {
        title
    }
}

#[cfg(test)]
mod page_tests;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn level_thresholds() {
        use UsageLevel::*;
        for (p, level) in [
            (0.0, Normal),
            (79.9, Normal),
            (80.0, Warning),
            (94.9, Warning),
            (95.0, Critical),
            (100.0, Critical),
        ] {
            assert_eq!(usage_level(p), level);
        }
    }

    #[test]
    fn effective_used_resets_and_clamps() {
        assert_eq!(effective_usage(70.0, Some(1_000), 2_000), 0.0);
        assert_eq!(effective_usage(70.0, Some(3_000), 2_000), 70.0);
        assert_eq!(effective_usage(130.0, None, 2_000), 100.0);
        assert_eq!(effective_usage(-3.0, None, 2_000), 0.0);
    }

    #[test]
    fn most_constrained_picks_highest_then_latest_reset() {
        let w = |used_percent, resets_at_ms| UsageWindow {
            id: String::new(),
            used_percent,
            resets_at_ms,
        };
        let pick = |l: &[UsageWindow]| most_constrained_window(l.to_vec(), 10_000);
        let l = [
            w(62.0, Some(20_000)),
            w(99.0, Some(5_000)),
            w(40.0, Some(90_000)),
        ];
        assert_eq!(pick(&l), Some(0));
        assert_eq!(
            pick(&[w(50.0, Some(20_000)), w(50.0, Some(80_000))]),
            Some(1)
        );
        assert_eq!(pick(&[w(50.0, None), w(50.0, Some(80_000))]), Some(0));
        assert_eq!(pick(&[]), None);
    }

    #[test]
    fn countdown() {
        assert_eq!(usage_countdown(None, 0), None);
        for (secs, text) in [
            (-1, "now"),
            (20, "1m"),
            (2 * 3600 + 14 * 60, "2h 14m"),
            (3 * 86_400 + 4 * 3600, "3d 4h"),
            (2 * 86_400, "2d"),
        ] {
            assert_eq!(usage_countdown(Some(secs * 1000), 0).as_deref(), Some(text));
        }
    }

    #[test]
    fn span_label() {
        for (m, text) in [
            (300, Some("5-hour window")),
            (10_080, Some("7-day window")),
            (1440, Some("Daily window")),
            (43_200, Some("Monthly window")),
            (45, Some("45-minute window")),
            (0, None),
        ] {
            assert_eq!(usage_window_label(Some(m)).as_deref(), text);
        }
        assert_eq!(usage_window_label(None), None);
    }

    #[test]
    fn issue_from_daemon_messages() {
        for (text, issue) in [
            (
                "Sign in to Claude Code to see limits.",
                UsageIssue::NotSignedIn,
            ),
            ("Sign in to Codex to see limits.", UsageIssue::NotSignedIn),
            (
                "The Claude sign-in expired. Open Claude Code to refresh it.",
                UsageIssue::SignInExpired,
            ),
            (
                "Could not reach Anthropic to read limits.",
                UsageIssue::Unreachable,
            ),
            (
                "Allow usage access to show this agent's limits.",
                UsageIssue::UsageAccessOff,
            ),
            ("Claude did not return usable limits.", UsageIssue::Other),
        ] {
            assert_eq!(usage_issue(Some(text.into())), issue, "{text}");
        }
        assert_eq!(usage_issue_title(usage_issue(None)), "Limits unavailable");
    }

    #[test]
    fn accessibility_label() {
        assert_eq!(
            usage_ring_label(
                Some(61.6),
                Some("Claude Personal".into()),
                Some("5-hour".into())
            ),
            "Usage, 62% of Claude Personal 5-hour limit used"
        );
        assert_eq!(
            usage_ring_label(None, None, None),
            "Usage, no limits reported"
        );
    }

    /// Written from `FondationAPI+Activity.swift`.
    #[test]
    fn derived_figures() {
        assert_eq!(usage_total_tokens(1, 2, 3, 4), 10);
        assert_eq!(usage_scan_fraction(1, 4, 9, 9), 0.25);
        assert_eq!(usage_scan_fraction(9, 4, 0, 0), 1.0);
        assert_eq!(usage_scan_fraction(0, 0, 1, 2), 0.5);
        assert_eq!(usage_scan_fraction(0, 0, 0, 0), 0.0);
        assert_eq!(
            usage_thread_title("T".into(), Some(true)),
            "Deleted conversation"
        );
        assert_eq!(usage_thread_title("T".into(), None), "T");
    }
}
