//! Rules of the main window of the desktop app: what the palette finds, the banners above the
//! composer, and whether the app and its daemon can work together. Ported from `Palette.swift`,
//! `ShellViews.swift` and `WireCompatibility.swift`.

mod banners;

pub use banners::*;

use crate::logic::swift;

/// Positions of the entries a query finds. An entry is all its texts joined by a space; every word
/// of the query must be in it. Case and accents do not count. An empty query finds all.
#[uniffi::export]
pub fn palette_matches(query: String, entries: Vec<String>) -> Vec<u32> {
    let query = swift::fold(&query);
    let words: Vec<&str> = query.split_whitespace().collect();
    entries
        .iter()
        .enumerate()
        .filter(|(_, e)| {
            let text = swift::fold(e);
            words.iter().all(|w| text.contains(w))
        })
        .map(|(i, _)| i as u32)
        .collect()
}

/// Whether the app and the daemon understand each other.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum DaemonFit {
    Fits,
    /// They work together, but one of them is of another protocol: a banner says so.
    Differs,
    DaemonTooOld,
    AppTooOld,
}

/// The protocol of this app.
#[uniffi::export]
pub fn app_protocol_version() -> u16 {
    fondation_protocol::PROTOCOL_VERSION
}

/// `protocol` and `min_protocol`: of the daemon's environment.
#[uniffi::export]
pub fn daemon_fit(protocol: u16, min_protocol: u16) -> DaemonFit {
    let app = fondation_protocol::PROTOCOL_VERSION;
    if protocol < fondation_protocol::MIN_PROTOCOL_VERSION {
        DaemonFit::DaemonTooOld
    } else if app < min_protocol {
        DaemonFit::AppTooOld
    } else if protocol != app {
        DaemonFit::Differs
    } else {
        DaemonFit::Fits
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use fondation_protocol::{MIN_PROTOCOL_VERSION, PROTOCOL_VERSION};

    #[test]
    fn every_word_must_be_there_without_case_or_accents() {
        let entries = vec![
            "New chat in Café thread chat new".to_string(),
            "Go to file".to_string(),
        ];
        let find = |q: &str| palette_matches(q.into(), entries.clone());
        assert_eq!(find(""), [0, 1]);
        assert_eq!(find("  "), [0, 1]);
        assert_eq!(find("cafe NEW"), [0]);
        assert_eq!(find("file go"), [1]);
        assert!(find("file chat").is_empty());
    }

    #[test]
    fn the_older_side_is_named() {
        assert_eq!(daemon_fit(PROTOCOL_VERSION, 1), DaemonFit::Fits);
        assert_eq!(daemon_fit(PROTOCOL_VERSION + 1, 1), DaemonFit::Differs);
        assert_eq!(
            daemon_fit(PROTOCOL_VERSION + 1, PROTOCOL_VERSION + 1),
            DaemonFit::AppTooOld
        );
        assert_eq!(
            daemon_fit(MIN_PROTOCOL_VERSION - 1, 0),
            DaemonFit::DaemonTooOld
        );
    }
}
