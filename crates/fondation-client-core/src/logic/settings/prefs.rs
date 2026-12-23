//! Readers of device settings that several views share (`SharedPrefs.swift`, `UIMode.swift`,
//! `MobilePreferences.swift`, `BrowserDefaults.swift`, `GlassOpacity.swift`, `DiffColors.swift`).

use crate::logic::state::{DeviceState, StateError};

const WORD_WRAP: &str = "pref.appearance.wordWrap";
const UI_MODE: &str = "fondation.ui.mode";

/// Defaults of the diff panel, the code blocks and the terminal.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DiffPrefs {
    pub hides_whitespace: bool,
    /// Files are open when the panel opens.
    pub files_expanded: bool,
    pub split: bool,
    /// Long lines wrap in code blocks, diffs and file previews.
    pub wraps_lines: bool,
    pub added_color: u32,
    pub removed_color: u32,
    pub confirms_terminal_close: bool,
}

/// Colors of added and removed lines for a stored "Diff colors": blue and orange, or the default
/// red and green for anything else.
#[uniffi::export]
pub fn diff_colors(stored: Option<String>) -> Vec<u32> {
    if stored.as_deref() == Some("blue-orange") {
        vec![0x3B82F6, 0xF97316]
    } else {
        vec![0x7DCA96, 0xE5646B]
    }
}

#[uniffi::export]
pub fn diff_prefs(state: &DeviceState) -> DiffPrefs {
    let colors = diff_colors(state.pref_str("pref.diff.colors"));
    DiffPrefs {
        hides_whitespace: state.pref_bool("pref.diff.hideWhitespace").unwrap_or(false),
        files_expanded: state.pref_str("pref.diff.fileState").as_deref() != Some("collapsed"),
        split: state.pref_str("pref.diff.layout").as_deref() == Some("split"),
        wraps_lines: state.pref_bool(WORD_WRAP).unwrap_or(false),
        added_color: colors[0],
        removed_color: colors[1],
        confirms_terminal_close: state.pref_bool("pref.confirmTerminalClose").unwrap_or(true),
    }
}

/// Title and detail of the switch in About.
pub const ADVANCED_TITLE: &str = "Show advanced settings";
pub const ADVANCED_DETAIL: &str = "Every setting and control. Off keeps Fondation simple.";

/// Whether the full interface shows. Simple is the default, also for an unknown value.
#[uniffi::export]
pub fn is_advanced_mode(state: &DeviceState) -> bool {
    state.pref_str(UI_MODE).as_deref() == Some("advanced")
}

#[uniffi::export]
pub fn set_advanced_mode(state: &DeviceState, on: bool) -> Result<(), StateError> {
    state.set_pref(UI_MODE, if on { "advanced" } else { "simple" }.into())
}

/// The glass of the desktop window for a "Glass opacity" percent (40 to 100, 80 by default).
#[derive(Debug, Clone, Copy, PartialEq, uniffi::Enum)]
pub enum GlassStyle {
    Clear,
    Regular,
    /// Regular glass over the window color at this opacity (0 to 0.9).
    Backed {
        alpha: f64,
    },
}

#[uniffi::export]
pub fn glass_style(percent: f64) -> GlassStyle {
    if percent < 60.0 {
        GlassStyle::Clear
    } else if percent <= 80.0 {
        GlassStyle::Regular
    } else {
        GlassStyle::Backed {
            alpha: ((percent - 80.0) / (100.0 - 80.0) * 0.9).min(0.9),
        }
    }
}

/// What a new browser tab starts with (desktop; the phone keeps the built-in tab).
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct BrowserTabDefaults {
    /// Device toolbar size; `None`: the page fills the panel.
    pub viewport_width: Option<u32>,
    pub viewport_height: Option<u32>,
    pub zoom: f64,
    /// Pages are told to prefer dark.
    pub dark: bool,
    pub recording_fps: u32,
}

/// Swift's `Double(String)`: the whole text, no spaces.
fn parse_double(s: &str) -> Option<f64> {
    s.parse().ok()
}

#[uniffi::export]
pub fn browser_tab_defaults(state: &DeviceState, app_is_dark: bool) -> BrowserTabDefaults {
    let fills = state
        .pref_str("pref.browser.defaultViewport")
        .is_none_or(|v| v == "fill");
    let side = |key: &str, fallback: i64| {
        (!fills).then(|| state.pref_int(key).unwrap_or(fallback).clamp(50, 4000) as u32)
    };
    let zoom = state
        .pref_str("pref.browser.defaultZoom")
        .and_then(|z| parse_double(&z))
        .unwrap_or(1.0);
    BrowserTabDefaults {
        viewport_width: side("pref.browser.defaultViewportW", 1280),
        viewport_height: side("pref.browser.defaultViewportH", 800),
        zoom: zoom.clamp(0.3, 3.0),
        dark: match state.pref_str("pref.browser.defaultAppearance").as_deref() {
            Some("light") => false,
            Some("dark") => true,
            _ => app_is_dark,
        },
        recording_fps: if state.pref_str("pref.browser.recordingFps").as_deref() == Some("60") {
            60
        } else {
            30
        },
    }
}

const FONTS: [(&str, &str, &str); 3] = [
    ("system", "System", "SF Pro"),
    ("rounded", "Rounded", "SF Pro Rounded"),
    ("serif", "Serif", "New York"),
];
const MONO_FONTS: [(&str, &str, &str); 2] =
    [("system", "System", "SF Mono"), ("menlo", "Menlo", "Menlo")];

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FontChoice {
    pub id: String,
    pub label: String,
    /// Name of the Apple font; each app writes the one it uses.
    pub detail: String,
}

fn fonts(list: &[(&str, &str, &str)]) -> Vec<FontChoice> {
    list.iter()
        .map(|(id, label, detail)| FontChoice {
            id: id.to_string(),
            label: label.to_string(),
            detail: detail.to_string(),
        })
        .collect()
}

/// Choices of Font on the phone.
#[uniffi::export]
pub fn mobile_fonts() -> Vec<FontChoice> {
    fonts(&FONTS)
}

#[uniffi::export]
pub fn mobile_mono_fonts() -> Vec<FontChoice> {
    fonts(&MONO_FONTS)
}

/// Once per launch of the phone app: values saved under former keys move to their current key,
/// never over one already there, and fonts that were never bundled go back to the system font.
#[uniffi::export]
pub fn migrate_mobile_prefs(state: &DeviceState) -> Result<(), StateError> {
    for (old, new) in [
        (
            "fondation.mobile.usageShowUsed",
            "fondation.mobile.usage.limitsShowUsed",
        ),
        ("fondation.mobile.wordBreak", WORD_WRAP),
    ] {
        if state.pref(new).is_none()
            && let Some(v) = state.pref_bool(old)
        {
            state.set_pref(new, v.into())?;
        }
        state.remove_pref(old)?;
    }
    for (key, known) in [
        ("fondation.mobile.font", &FONTS[..]),
        ("fondation.mobile.monoFont", &MONO_FONTS[..]),
    ] {
        if let Some(f) = state.pref_str(key)
            && !known.iter().any(|k| k.0 == f)
        {
            state.set_pref(key, "system".into())?;
        }
    }
    Ok(())
}

/// Appearance forced by the phone app.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ColorSchemeChoice {
    Light,
    Dark,
    /// Follows the device.
    System,
}

/// Dark is the default, also for an unknown value.
#[uniffi::export]
pub fn mobile_color_scheme(stored: Option<String>) -> ColorSchemeChoice {
    match stored.as_deref() {
        Some("light") => ColorSchemeChoice::Light,
        Some("system") => ColorSchemeChoice::System,
        _ => ColorSchemeChoice::Dark,
    }
}

/// Scale of the agent's reply text for a Text size (16 is 1; 11 to 22).
#[uniffi::export]
pub fn mobile_reply_scale(base_font_size: f64) -> f64 {
    base_font_size.clamp(11.0, 22.0) / 16.0
}

/// Look of Markdown replies.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ReplyTextStyle {
    /// `system`, `rounded` or `serif`.
    pub design: String,
    /// Named monospace family; `None`: the system's.
    pub mono_name: Option<String>,
    /// Fixed code size; `None`: it follows the text size.
    pub code_size: Option<f64>,
    pub render_math: bool,
}

/// The reply style of the phone settings.
#[uniffi::export]
pub fn mobile_reply_style(state: &DeviceState) -> ReplyTextStyle {
    let font = state
        .pref_str("fondation.mobile.font")
        .filter(|f| FONTS.iter().any(|k| k.0 == f));
    let size = state
        .pref_f64("fondation.mobile.codeFontSize")
        .unwrap_or(13.0);
    ReplyTextStyle {
        design: font.unwrap_or_else(|| "system".into()),
        mono_name: (state.pref_str("fondation.mobile.monoFont").as_deref() == Some("menlo"))
            .then(|| "Menlo".into()),
        code_size: state
            .pref_bool("fondation.mobile.codeCustomSize")
            .unwrap_or(false)
            .then(|| size.clamp(8.0, 20.0)),
        render_math: state
            .pref_bool("fondation.mobile.renderMath")
            .unwrap_or(true),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn with(values: &[(&str, serde_json::Value)]) -> std::sync::Arc<DeviceState> {
        let d = DeviceState::in_memory();
        for (k, v) in values {
            d.set_pref(k, v.clone()).unwrap();
        }
        d
    }

    /// Written from `SharedPrefs.swift`.
    #[test]
    fn shared_prefs_have_one_default_each() {
        let p = diff_prefs(&with(&[]));
        assert!(!p.hides_whitespace && p.files_expanded && !p.split && !p.wraps_lines);
        assert!(p.confirms_terminal_close);
        let p = diff_prefs(&with(&[
            ("pref.diff.hideWhitespace", true.into()),
            ("pref.diff.fileState", "collapsed".into()),
            ("pref.diff.layout", "split".into()),
            (WORD_WRAP, true.into()),
            ("pref.confirmTerminalClose", false.into()),
        ]));
        assert!(p.hides_whitespace && !p.files_expanded && p.split && p.wraps_lines);
        assert!(!p.confirms_terminal_close);
        assert!(diff_prefs(&with(&[("pref.diff.fileState", "odd".into())])).files_expanded);
    }

    #[test]
    fn stored_choice_selects_the_colors() {
        for d in [None, Some("bogus"), Some("red-green")] {
            assert_eq!(diff_colors(d.map(Into::into)), [0x7DCA96, 0xE5646B]);
        }
        assert_eq!(
            diff_colors(Some("blue-orange".into())),
            [0x3B82F6, 0xF97316]
        );
    }

    /// Written from `UIMode.swift`.
    #[test]
    fn simple_mode_is_the_default() {
        let d = with(&[(UI_MODE, "odd".into())]);
        assert!(!is_advanced_mode(&d));
        set_advanced_mode(&d, true).unwrap();
        assert!(is_advanced_mode(&d));
        set_advanced_mode(&d, false).unwrap();
        assert_eq!(d.pref_str(UI_MODE).as_deref(), Some("simple"));
    }

    #[test]
    fn glass_follows_the_percent() {
        assert_eq!(glass_style(80.0), GlassStyle::Regular);
        assert_eq!(glass_style(60.0), GlassStyle::Regular);
        assert_eq!(glass_style(40.0), GlassStyle::Clear);
        assert_eq!(glass_style(59.0), GlassStyle::Clear);
        assert_eq!(glass_style(90.0), GlassStyle::Backed { alpha: 0.45 });
        assert_eq!(glass_style(100.0), GlassStyle::Backed { alpha: 0.9 });
        assert_eq!(glass_style(150.0), GlassStyle::Backed { alpha: 0.9 });
    }

    #[test]
    fn unset_keys_keep_the_built_in_tab() {
        let t = browser_tab_defaults(&with(&[]), true);
        assert_eq!((t.viewport_width, t.viewport_height), (None, None));
        assert_eq!((t.zoom, t.dark, t.recording_fps), (1.0, true, 30));
        assert!(!browser_tab_defaults(&with(&[]), false).dark);
    }

    #[test]
    fn saved_values_apply() {
        let d = with(&[
            ("pref.browser.defaultViewport", "iphone-se".into()),
            ("pref.browser.defaultViewportW", 375.into()),
            ("pref.browser.defaultViewportH", 667.into()),
            ("pref.browser.defaultZoom", "1.25".into()),
            ("pref.browser.defaultAppearance", "light".into()),
            ("pref.browser.recordingFps", "60".into()),
        ]);
        let t = browser_tab_defaults(&d, true);
        assert_eq!(
            (t.viewport_width, t.viewport_height),
            (Some(375), Some(667))
        );
        assert_eq!((t.zoom, t.dark, t.recording_fps), (1.25, false, 60));
        d.set_pref("pref.browser.defaultViewportW", 9.into())
            .unwrap();
        assert_eq!(browser_tab_defaults(&d, true).viewport_width, Some(50));
    }

    #[test]
    fn zoom_stays_in_the_browser_range() {
        let zoom = |z: &str| {
            browser_tab_defaults(&with(&[("pref.browser.defaultZoom", z.into())]), true).zoom
        };
        assert_eq!((zoom("5"), zoom(".25"), zoom("big")), (3.0, 0.3, 1.0));
    }

    #[test]
    fn migrate_moves_the_former_keys_once() {
        const NEW: &str = "fondation.mobile.usage.limitsShowUsed";
        const OLD: &str = "fondation.mobile.usageShowUsed";
        const BREAK: &str = "fondation.mobile.wordBreak";
        let d = with(&[(OLD, true.into()), (BREAK, true.into())]);
        migrate_mobile_prefs(&d).unwrap();
        assert_eq!((d.pref_bool(NEW), d.pref(OLD)), (Some(true), None));
        assert_eq!((d.pref_bool(WORD_WRAP), d.pref(BREAK)), (Some(true), None));
        // A value already under the current key wins over a former one.
        for (new, old) in [(NEW, OLD), (WORD_WRAP, BREAK)] {
            d.set_pref(new, false.into()).unwrap();
            d.set_pref(old, true.into()).unwrap();
        }
        migrate_mobile_prefs(&d).unwrap();
        assert_eq!(
            (d.pref_bool(NEW), d.pref_bool(WORD_WRAP)),
            (Some(false), Some(false))
        );
        assert_eq!((d.pref(OLD), d.pref(BREAK)), (None, None));
    }

    #[test]
    fn migrate_drops_fonts_that_were_never_bundled() {
        const F: &str = "fondation.mobile.font";
        const M: &str = "fondation.mobile.monoFont";
        let d = with(&[(F, "dm-sans".into()), (M, "meslo".into())]);
        migrate_mobile_prefs(&d).unwrap();
        assert_eq!(d.pref_str(F).as_deref(), Some("system"));
        assert_eq!(d.pref_str(M).as_deref(), Some("system"));
        d.set_pref(F, "serif".into()).unwrap();
        d.set_pref(M, "menlo".into()).unwrap();
        migrate_mobile_prefs(&d).unwrap();
        assert_eq!(d.pref_str(F).as_deref(), Some("serif"));
        assert_eq!(d.pref_str(M).as_deref(), Some("menlo"));
        let s = mobile_reply_style(&d);
        assert_eq!(
            (s.design.as_str(), s.mono_name.as_deref()),
            ("serif", Some("Menlo"))
        );
    }

    #[test]
    fn reply_scale_follows_text_size_within_its_range() {
        assert_eq!(mobile_reply_scale(16.0), 1.0);
        assert_eq!(mobile_reply_scale(20.0), 1.25);
        assert_eq!(mobile_reply_scale(40.0), 22.0 / 16.0);
        assert_eq!(mobile_reply_scale(2.0), 11.0 / 16.0);
    }

    #[test]
    fn color_scheme_is_dark_by_default_and_system_follows_the_device() {
        let s = |v: &str| mobile_color_scheme(Some(v.into()));
        assert_eq!(mobile_color_scheme(None), ColorSchemeChoice::Dark);
        assert_eq!(s("light"), ColorSchemeChoice::Light);
        assert_eq!(s("dark"), ColorSchemeChoice::Dark);
        assert_eq!(s("system"), ColorSchemeChoice::System);
        assert_eq!(s(""), ColorSchemeChoice::Dark);
    }

    /// Written from `MobilePref.textStyle`.
    #[test]
    fn code_size_counts_only_when_it_is_custom() {
        let d = with(&[("fondation.mobile.codeFontSize", 40.into())]);
        assert_eq!(mobile_reply_style(&d).code_size, None);
        assert!(mobile_reply_style(&d).render_math);
        d.set_pref("fondation.mobile.codeCustomSize", true.into())
            .unwrap();
        assert_eq!(mobile_reply_style(&d).code_size, Some(20.0));
    }
}
