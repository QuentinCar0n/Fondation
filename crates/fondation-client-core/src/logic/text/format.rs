//! Short formats (`FStyle.swift`, `ElapsedFormat.swift`, `TimestampFormat.swift`): plain ASCII
//! digits, the same words on every platform.

use crate::logic::swift;

/// Tint of a project badge, stable for a name.
#[uniffi::export]
pub fn badge_tint(name: String) -> u32 {
    const TINTS: [u32; 8] = [
        0xF0A040, 0xB5E13E, 0x7CB7F9, 0x8AD880, 0xE38BD8, 0xF2C94C, 0x9B8CF7, 0x5FD4C8,
    ];
    let hash = name.bytes().fold(5381u32, |h, b| {
        h.wrapping_mul(33).wrapping_add(u32::from(b))
    });
    TINTS[(hash % 8) as usize]
}

/// Two letters of a project badge.
#[uniffi::export]
pub fn monogram(name: String) -> String {
    let mut parts = name.split([' ', '_', '-']).filter(|p| !p.is_empty());
    match (parts.next(), parts.next()) {
        (Some(a), Some(b)) => format!("{}{}", swift::prefix(a, 1), swift::prefix(b, 1)),
        _ => swift::prefix(&name, 2).to_string(),
    }
    .to_uppercase()
}

/// Compact age: `now`, `5m`, `3h`, `2d`.
#[uniffi::export]
pub fn relative_age(at_ms: i64, now_ms: i64) -> String {
    let secs = (now_ms / 1000 - at_ms / 1000).max(0);
    match secs {
        0..60 => "now".into(),
        60..3600 => format!("{}m", secs / 60),
        3600..86_400 => format!("{}h", secs / 3600),
        _ => format!("{}d", secs / 86_400),
    }
}

/// Length of a step: `640ms`, `4.2s`, `42s`, `3m 5s`, `1h 2m 3s`, `1h`. The unit is chosen after
/// rounding: 59.5 s is not `60s`.
#[uniffi::export]
pub fn format_duration(ms: i64) -> String {
    if ms < 0 {
        return "0ms".into();
    }
    if ms < 1_000 {
        return format!("{}ms", ms.max(1));
    }
    if ms < 10_000 {
        return format!("{}s", (ms as f64 / 100.0).round() / 10.0);
    }
    let total = (ms as f64 / 1000.0).round() as i64;
    let (h, m, s) = (total / 3600, total % 3600 / 60, total % 60);
    match (h, m, s) {
        (0, 0, s) => format!("{s}s"),
        (0, m, s) => format!("{m}m {s}s"),
        (h, 0, 0) => format!("{h}h"),
        (h, 0, s) => format!("{h}h {s}s"),
        (h, m, s) => format!("{h}h {m}m {s}s"),
    }
}

/// Live timer that ticks every second: `42s`, `4m 24s`, `3h 5m`, `2d 4h`.
#[uniffi::export]
pub fn elapsed_timer(seconds: i64) -> String {
    let s = seconds.max(0);
    match s {
        0..60 => format!("{s}s"),
        60..3600 => format!("{}m {}s", s / 60, s % 60),
        3600..86_400 => format!("{}h {}m", s / 3600, s % 3600 / 60),
        _ => format!("{}d {}h", s / 86_400, s % 86_400 / 3600),
    }
}

/// Coarse label of a row that refreshes now and then: `42s`, `12m`, `3h 5m`, `2d`.
#[uniffi::export]
pub fn elapsed_short(seconds: i64) -> String {
    let s = seconds.max(0);
    match s {
        0..60 => format!("{s}s"),
        60..3600 => format!("{}m", s / 60),
        3600..86_400 if s % 3600 < 60 => format!("{}h", s / 3600),
        3600..86_400 => format!("{}h {}m", s / 3600, s % 3600 / 60),
        _ => format!("{}d", s / 86_400),
    }
}

/// `elapsed_short` between two instants (Unix ms).
#[uniffi::export]
pub fn elapsed_short_between(from_ms: i64, now_ms: i64) -> String {
    elapsed_short((now_ms - from_ms) / 1000)
}

/// Date skeletons (ICU) of a "Time format" setting, given to the platform's localized pattern
/// generator with its locale and time zone: `DateTimePatternGenerator` on Android, the
/// `DateTimeFormatter` templates or ICU on Windows.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TimeSkeletons {
    /// `3:45 PM` or `15:45`. `j` is the clock of the locale.
    pub time: String,
    /// `Mon 3:45 PM`.
    pub weekday_time: String,
    /// `Dec 13, 3:45 PM`.
    pub day_time: String,
    /// Full date with seconds, for tooltips.
    pub full: String,
}

/// `stored`: `locale` (the default, also when missing or unknown), `12h` or `24h`.
#[uniffi::export]
pub fn time_skeletons(stored: Option<String>) -> TimeSkeletons {
    let clock = match stored.as_deref() {
        Some("12h") => "hmma",
        Some("24h") => "HHmm",
        _ => "jmm",
    };
    TimeSkeletons {
        time: clock.into(),
        weekday_time: format!("EEE{clock}"),
        day_time: format!("MMMd{clock}"),
        full: format!("EEEEyMMMMd{}", clock.replace("mm", "mmss")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Written from `FStyle.badgeTint` and `monogram`.
    #[test]
    fn badges_are_stable() {
        // 5381 * 33 + 'a' = 177670, 177670 % 8 = 6.
        assert_eq!(badge_tint("a".into()), 0x9B8CF7);
        assert_eq!(badge_tint("".into()), 0xF2C94C);
        for (name, letters) in [
            ("my-app", "MA"),
            ("fondation", "FO"),
            ("a_b c", "AB"),
            ("-x-", "-X"),
            ("é", "É"),
            ("", ""),
        ] {
            assert_eq!(monogram(name.into()), letters);
        }
    }

    /// Written from `FStyle.relative`.
    #[test]
    fn ages_have_one_unit() {
        let age = |secs: i64| relative_age(1_000_000, 1_000_000 + secs * 1000);
        assert_eq!(
            [
                age(-5),
                age(59),
                age(60),
                age(3599),
                age(3600),
                age(86_400 * 9)
            ],
            ["now", "now", "1m", "59m", "1h", "9d"]
        );
    }

    /// Written from `FStyle.duration`.
    #[test]
    fn durations_round_before_the_unit() {
        for (ms, text) in [
            (-1, "0ms"),
            (0, "1ms"),
            (640, "640ms"),
            (999, "999ms"),
            (1000, "1s"),
            (4240, "4.2s"),
            (9_960, "10s"),
            (42_000, "42s"),
            (59_500, "1m 0s"),
            (185_000, "3m 5s"),
            (3_600_000, "1h"),
            (3_603_000, "1h 3s"),
            (3_723_000, "1h 2m 3s"),
        ] {
            assert_eq!(format_duration(ms), text, "{ms}");
        }
    }

    #[test]
    fn timer_ticks_through_units() {
        for (s, text) in [
            (0, "0s"),
            (42, "42s"),
            (264, "4m 24s"),
            (3 * 3600 + 300, "3h 5m"),
            (48 * 3600 + 1500, "2d 0h"),
            (-5, "0s"),
        ] {
            assert_eq!(elapsed_timer(s), text);
        }
    }

    #[test]
    fn short_never_prints_thousands_of_minutes() {
        for (s, text) in [
            (30, "30s"),
            (720, "12m"),
            (3600, "1h"),
            (3 * 3600 + 300, "3h 5m"),
            (2904 * 60, "2d"),
        ] {
            assert_eq!(elapsed_short(s), text);
        }
        let now = 1_000_000_000;
        assert_eq!(elapsed_short_between(now - 90_000, now), "1m");
    }

    #[test]
    fn stored_clock_picks_the_skeletons() {
        assert_eq!(time_skeletons(None).time, "jmm");
        assert_eq!(time_skeletons(Some("odd".into())).time, "jmm");
        assert_eq!(time_skeletons(Some("12h".into())).day_time, "MMMdhmma");
        let s = time_skeletons(Some("24h".into()));
        assert_eq!(
            (s.weekday_time.as_str(), s.full.as_str()),
            ("EEEHHmm", "EEEEyMMMMdHHmmss")
        );
    }
}
