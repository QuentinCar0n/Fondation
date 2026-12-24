//! The snooze at the end of the list of an open thread (`MobileLifecycleLine`).

/// A snooze without an end is stored as a date more than this far away.
const FOREVER_S: i64 = 100 * 365 * 86_400;

/// "Snoozed, 2h left · Wake now", at the end of a snoozed thread.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SnoozeLine {
    pub label: String,
    pub action: String,
    /// The words of the button while the machine answers.
    pub pending: String,
}

#[uniffi::export]
pub fn snooze_line(until_ms: i64, now_ms: i64) -> SnoozeLine {
    let line = |label: String, action: &str, pending: &str| SnoozeLine {
        label,
        action: action.into(),
        pending: pending.into(),
    };
    if until_ms <= now_ms {
        return line("Woke from snooze".into(), "Dismiss", "Dismissing...");
    }
    let s = (until_ms - now_ms) / 1000;
    let left = match s {
        _ if s <= 0 || s > FOREVER_S => None,
        _ if s < 3600 => Some(format!("{}m", (s / 60).max(1))),
        _ if s < 86_400 => Some(format!("{}h", s / 3600)),
        _ => Some(format!("{}d", s / 86_400)),
    };
    let label = left.map_or("Snoozed".into(), |l| format!("Snoozed, {l} left"));
    line(label, "Wake now", "Waking...")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_snooze_says_what_is_left() {
        let label = |s: i64| snooze_line(s * 1000, 0).label;
        assert_eq!(label(20), "Snoozed, 1m left");
        assert_eq!(label(3_599), "Snoozed, 59m left");
        assert_eq!(label(7_300), "Snoozed, 2h left");
        assert_eq!(label(200_000), "Snoozed, 2d left");
        assert_eq!(label(FOREVER_S + 1), "Snoozed");
        let woke = snooze_line(5, 5);
        assert_eq!(
            (woke.label.as_str(), woke.action.as_str()),
            ("Woke from snooze", "Dismiss")
        );
    }
}
