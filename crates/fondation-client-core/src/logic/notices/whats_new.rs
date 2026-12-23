//! The "What's New" sheet (`ReleaseNotes.swift`, `WhatsNewPolicy.swift`): once per edition, after
//! an update, never on a fresh install. The app bundles `release-notes.json`.

use std::cmp::Ordering;

use serde::Deserialize;

use crate::logic::state::{DeviceState, StateError};

const SEEN: &str = "fondation.whatsNew.seen";
const LAST_VERSION: &str = "fondation.whatsNew.lastVersion";

/// Which app reads an item: Android reads the ones of the phone, Windows the ones of the desktop.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, uniffi::Enum)]
pub enum ReleasePlatform {
    #[serde(rename = "ios")]
    Mobile,
    #[serde(rename = "mac")]
    Desktop,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, uniffi::Enum)]
#[serde(rename_all = "lowercase")]
pub enum ReleaseKind {
    New,
    Improved,
    Fixed,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct ReleaseItem {
    pub kind: ReleaseKind,
    /// SF Symbol, always set: it stands in for a missing image.
    pub symbol: String,
    pub image: Option<String>,
    pub title: String,
    pub detail: String,
    /// A place in the app (`bots`, `settings/about`).
    pub link: Option<String>,
    /// `None`: everywhere.
    pub platforms: Option<Vec<ReleasePlatform>>,
}

/// The change worth a picture.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct ReleaseHighlight {
    pub image: Option<String>,
    pub symbol: String,
    pub title: String,
    pub detail: String,
    pub link: Option<String>,
}

/// The notes of one version.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct ReleaseEdition {
    pub version: String,
    /// Seen marker: it changes when the notes change.
    pub id: String,
    /// `yyyy-MM-dd`.
    pub date: Option<String>,
    pub subtitle: Option<String>,
    pub highlight: Option<ReleaseHighlight>,
    pub items: Vec<ReleaseItem>,
}

#[derive(Deserialize)]
struct Notes {
    editions: Vec<ReleaseEdition>,
}

/// A titled part of the sheet.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ReleaseSection {
    pub title: String,
    pub symbol: String,
    pub items: Vec<ReleaseItem>,
}

/// Number by number; a missing or odd part counts as 0, and what follows `-`, `+` or a space is
/// left out.
fn compare_versions(a: &str, b: &str) -> Ordering {
    let parts = |v: &str| -> Vec<i64> {
        v.split(['-', '+', ' '])
            .find(|p| !p.is_empty())
            .unwrap_or(v)
            .split('.')
            .filter(|p| !p.is_empty())
            .map(|p| p.parse().unwrap_or(0))
            .collect()
    };
    let (a, b) = (parts(a), parts(b));
    let at = |v: &[i64], i: usize| v.get(i).copied().unwrap_or(0);
    (0..a.len().max(b.len()))
        .map(|i| at(&a, i).cmp(&at(&b, i)))
        .find(|o| o.is_ne())
        .unwrap_or(Ordering::Equal)
}

/// The edition of a version: the newest at or below it, so a patch keeps the notes of its
/// release. Settings > About shows it at any time. `None` with unreadable notes too.
#[uniffi::export]
pub fn release_edition(notes_json: String, app_version: String) -> Option<ReleaseEdition> {
    let notes: Notes = serde_json::from_str(&notes_json).ok()?;
    notes
        .editions
        .into_iter()
        .filter(|e| compare_versions(&e.version, &app_version).is_le())
        // The first of two equal versions.
        .reduce(|a, b| match compare_versions(&a.version, &b.version) {
            Ordering::Less => b,
            _ => a,
        })
}

/// The parts of the sheet for one app: New, Improved, Fixed, without the empty ones.
#[uniffi::export]
pub fn release_sections(edition: ReleaseEdition, platform: ReleasePlatform) -> Vec<ReleaseSection> {
    [
        (ReleaseKind::New, "New", "sparkles"),
        (ReleaseKind::Improved, "Improved", "arrow.up.circle"),
        (ReleaseKind::Fixed, "Fixed", "checkmark.seal"),
    ]
    .into_iter()
    .map(|(kind, title, symbol)| ReleaseSection {
        title: title.into(),
        symbol: symbol.into(),
        items: edition
            .items
            .iter()
            .filter(|i| i.kind == kind)
            .filter(|i| i.platforms.as_ref().is_none_or(|p| p.contains(&platform)))
            .cloned()
            .collect(),
    })
    .filter(|s| !s.items.is_empty())
    .collect()
}

/// Forces the sheet for a proof or a test bench.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum WhatsNewFlag {
    Auto,
    Always,
    Never,
}

/// From the value of `FONDATION_WHATS_NEW` (the last argument, else the environment).
#[uniffi::export]
pub fn whats_new_flag(value: Option<String>) -> WhatsNewFlag {
    match value.as_deref() {
        Some("1" | "YES" | "true") => WhatsNewFlag::Always,
        Some("0" | "NO" | "false") => WhatsNewFlag::Never,
        _ => WhatsNewFlag::Auto,
    }
}

/// Once per launch: the edition to show by itself. `had_prior_usage`: the app was used before (a
/// saved connection, a finished onboarding), which tells an update from a fresh install.
/// `is_bench_build`: a test build never shows it unless forced. A forced launch saves nothing.
#[uniffi::export]
pub fn whats_new_at_launch(
    state: &DeviceState,
    notes_json: String,
    app_version: String,
    flag: WhatsNewFlag,
    is_bench_build: bool,
    had_prior_usage: bool,
) -> Result<Option<ReleaseEdition>, StateError> {
    let edition = release_edition(notes_json, app_version.clone());
    match flag {
        WhatsNewFlag::Never => return Ok(None),
        WhatsNewFlag::Always => return Ok(edition),
        WhatsNewFlag::Auto => {}
    }
    let seen = state.pref_str(SEEN);
    let fresh = seen.is_none() && state.pref_str(LAST_VERSION).is_none() && !had_prior_usage;
    state.set_pref(LAST_VERSION, app_version.into())?;
    let Some(edition) = edition.filter(|_| !is_bench_build) else {
        return Ok(None);
    };
    if fresh {
        // The notes of the version a user starts with are not news.
        state.set_pref(SEEN, edition.id.into())?;
        return Ok(None);
    }
    Ok(Some(edition).filter(|e| seen.as_ref() != Some(&e.id)))
}

/// The user closed the sheet, any way. One that was not closed shows again at the next launch.
#[uniffi::export]
pub fn whats_new_seen(state: &DeviceState, edition_id: String) -> Result<(), StateError> {
    state.set_pref(SEEN, edition_id.into())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn notes() -> String {
        let edition = |version: &str, id: &str| {
            json!({"version": version, "id": id, "items": [
                {"kind":"new","symbol":"sparkles","title":"A","detail":"a"},
                {"kind":"fixed","symbol":"hand.raised","title":"B","detail":"b","platforms":["mac"]},
                {"kind":"improved","symbol":"info.circle","title":"C","detail":"c","platforms":["ios"]}]})
        };
        json!({"editions": [edition("0.2.0", "e2"), edition("0.1.0", "e1")]}).to_string()
    }
    fn id(version: &str) -> Option<String> {
        release_edition(notes(), version.into()).map(|e| e.id)
    }

    #[test]
    fn edition_matches_version_or_nearest_below() {
        for (version, edition) in [
            ("0.2.0", Some("e2")),
            ("0.2.3", Some("e2")),
            ("0.1.9", Some("e1")),
            ("1.0", Some("e2")),
            ("0.0.9", None),
        ] {
            assert_eq!(id(version).as_deref(), edition, "{version}");
        }
        assert_eq!(release_edition("broken".into(), "1".into()), None);
    }

    #[test]
    fn semantic_version_compares_numbers() {
        assert_eq!(compare_versions("0.10.0", "0.9.9"), Ordering::Greater);
        assert_eq!(compare_versions("1.0", "1.0.0"), Ordering::Equal);
        assert_eq!(compare_versions("1.2.0-beta.1", "1.2.0"), Ordering::Equal);
    }

    #[test]
    fn sections_follow_kind_order_and_platform() {
        let titles = |p| {
            let e = release_edition(notes(), "0.1.0".into()).unwrap();
            release_sections(e, p)
                .into_iter()
                .map(|s| s.title)
                .collect::<Vec<_>>()
        };
        assert_eq!(titles(ReleasePlatform::Mobile), ["New", "Improved"]);
        assert_eq!(titles(ReleasePlatform::Desktop), ["New", "Fixed"]);
    }

    fn saved(seen: Option<&str>, last: Option<&str>) -> std::sync::Arc<DeviceState> {
        let d = DeviceState::in_memory();
        for (k, v) in [(SEEN, seen), (LAST_VERSION, last)] {
            if let Some(v) = v {
                d.set_pref(k, v.into()).unwrap();
            }
        }
        d
    }
    fn launch(
        d: &DeviceState,
        version: &str,
        flag: WhatsNewFlag,
        bench: bool,
        prior: bool,
    ) -> Option<String> {
        whats_new_at_launch(d, notes(), version.into(), flag, bench, prior)
            .unwrap()
            .map(|e| e.id)
    }
    fn auto(d: &DeviceState, version: &str) -> Option<String> {
        launch(d, version, WhatsNewFlag::Auto, false, false)
    }

    #[test]
    fn fresh_install_shows_nothing_and_marks_the_edition_seen() {
        let d = saved(None, None);
        assert_eq!(auto(&d, "0.2.0"), None);
        assert_eq!(
            (
                d.pref_str(SEEN).as_deref(),
                d.pref_str(LAST_VERSION).as_deref()
            ),
            (Some("e2"), Some("0.2.0"))
        );
        assert_eq!(auto(&d, "0.2.0"), None);
    }

    #[test]
    fn upgrade_shows_until_it_is_closed() {
        let d = saved(Some("e1"), Some("0.1.0"));
        assert_eq!(auto(&d, "0.2.0").as_deref(), Some("e2"));
        assert_eq!(auto(&d, "0.2.0").as_deref(), Some("e2"));
        whats_new_seen(&d, "e2".into()).unwrap();
        assert_eq!(auto(&d, "0.2.0"), None);
        assert_eq!(auto(&d, "0.2.1"), None);
        assert_eq!(d.pref_str(LAST_VERSION).as_deref(), Some("0.2.1"));
    }

    #[test]
    fn user_of_a_build_before_this_feature_is_an_upgrade() {
        let d = saved(None, None);
        assert_eq!(
            launch(&d, "0.2.0", WhatsNewFlag::Auto, false, true).as_deref(),
            Some("e2")
        );
        assert_eq!(
            auto(&saved(Some("e1"), None), "0.2.0").as_deref(),
            Some("e2")
        );
        assert_eq!(auto(&saved(Some("e1"), None), "0.1.0"), None);
    }

    #[test]
    fn flags_force_the_sheet_and_save_nothing() {
        let d = saved(Some("e2"), None);
        assert_eq!(
            launch(&d, "0.2.0", WhatsNewFlag::Always, true, false).as_deref(),
            Some("e2")
        );
        assert_eq!(d.pref_str(LAST_VERSION), None);
        let d = saved(Some("e1"), Some("0.1.0"));
        assert_eq!(launch(&d, "0.2.0", WhatsNewFlag::Never, false, false), None);
        assert_eq!(launch(&d, "0.2.0", WhatsNewFlag::Auto, true, false), None);
        let flag = |v: Option<&str>| whats_new_flag(v.map(Into::into));
        assert_eq!(
            [flag(None), flag(Some("1")), flag(Some("NO"))],
            [
                WhatsNewFlag::Auto,
                WhatsNewFlag::Always,
                WhatsNewFlag::Never
            ]
        );
    }

    /// `bundledNotesDecodeAndCoverTheVersionFile`, on the file of the Apple apps.
    #[test]
    fn bundled_notes_decode_and_cover_the_version_file() {
        let root = concat!(env!("CARGO_MANIFEST_DIR"), "/../..");
        let read = |p: &str| std::fs::read_to_string(format!("{root}/{p}")).unwrap();
        let notes =
            read("apple/Packages/FondationKit/Sources/FondationKit/WhatsNew/release-notes.json");
        let e = release_edition(notes, read("VERSION").trim().into()).unwrap();
        for p in [ReleasePlatform::Mobile, ReleasePlatform::Desktop] {
            assert!(!release_sections(e.clone(), p).is_empty());
        }
    }
}
