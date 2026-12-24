//! The git, pull request and issue screens of a phone: their rules and texts, from the wire to
//! what a row shows (`MobileThreadGit.swift`, `MobileScreensReview.swift`, `MobilePR*.swift`,
//! `MobileMiscIssues.swift`).

mod issues;
mod links;
mod pull_activity;
mod pull_detail;
mod pull_list;
mod pull_sheets;
mod review;
mod thread_git;

pub use issues::*;
pub use links::*;
pub use pull_activity::*;
pub use pull_detail::*;
pub use pull_list::*;
pub use pull_sheets::*;
pub use review::*;
pub use thread_git::*;

use crate::logic::dates::iso_ms;

/// Color role of a glyph. The theme gives the color.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ForgeTone {
    Success,
    Danger,
    Warning,
    Merged,
    Primary,
    Muted,
}

/// "<1m", "5m", "3h", "2d", "4mo", "1y"; empty for a date that cannot be read.
pub(super) fn short_age(at: &str, now_ms: i64) -> String {
    let Some(at) = iso_ms(at) else {
        return String::new();
    };
    let minutes = (now_ms - at) / 60_000;
    let (hours, days) = (minutes / 60, minutes / 1440);
    match () {
        _ if minutes < 1 => "<1m".into(),
        _ if minutes < 60 => format!("{minutes}m"),
        _ if hours < 24 => format!("{hours}h"),
        _ if days < 30 => format!("{days}d"),
        _ if days < 365 => format!("{}mo", days / 30),
        _ => format!("{}y", days / 365),
    }
}

pub(super) fn filter_options(all: &[(&str, &str)], now: &str) -> Vec<FilterOption> {
    all.iter()
        .map(|(id, title)| FilterOption {
            id: (*id).into(),
            title: (*title).into(),
            selected: *id == now,
        })
        .collect()
}

/// The file name and the folder of a path.
pub(super) fn name_and_folder(path: &str) -> (String, String) {
    match path.rsplit_once('/') {
        Some((folder, name)) => (name.into(), folder.into()),
        None => (path.into(), String::new()),
    }
}

/// `#RRGGBB` without the sign, as a number.
pub(super) fn hex_color(color: &str) -> Option<u32> {
    (color.len() == 6)
        .then(|| u32::from_str_radix(color, 16).ok())
        .flatten()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ages() {
        let now = iso_ms("2026-03-10T12:00:00Z").unwrap();
        for (at, text) in [
            ("2026-03-10T11:59:30Z", "<1m"),
            ("2026-03-10T11:55:00.250Z", "4m"),
            ("2026-03-10T09:00:00Z", "3h"),
            ("2026-03-08T12:00:00Z", "2d"),
            ("2025-11-10T12:00:00Z", "4mo"),
            ("2025-01-10T12:00:00Z", "1y"),
            ("soon", ""),
        ] {
            assert_eq!(short_age(at, now), text, "{at}");
        }
        assert_eq!(hex_color("d73a4a"), Some(0xd73a4a));
        assert_eq!(hex_color(""), None);
    }
}
