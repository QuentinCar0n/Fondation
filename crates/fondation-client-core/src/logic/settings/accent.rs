//! Accent palettes and contrast math (`AccentPalette.swift`). Colors are 0xRRGGBB, sRGB 8 bits.

use serde::Deserialize;

use super::registry::SettingPlatform;
use crate::logic::state::DeviceState;

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct AccentPalette {
    pub id: String,
    pub name: String,
    /// Accent of the light appearance.
    pub light: u32,
    pub dark: u32,
}

struct Palette(&'static str, &'static str, u32, u32);

/// Display order: cold to warm, then neutral. The first one is the default.
const ALL: [Palette; 8] = [
    Palette("indigo", "Indigo", 0x4353D6, 0x8EA5FD),
    Palette("tide", "Tide", 0x006D9B, 0x67C4F2),
    Palette("sage", "Sage", 0x267543, 0x7CD194),
    Palette("saffron", "Saffron", 0x905D00, 0xFCBE62),
    Palette("clay", "Clay", 0xB04613, 0xF59A76),
    Palette("rose", "Rose", 0xBE2357, 0xF290A2),
    Palette("amethyst", "Amethyst", 0x7D40C8, 0xBE9DF7),
    Palette("graphite", "Graphite", 0x393D45, 0xDADEE5),
];

impl Palette {
    fn accent(&self, dark: bool) -> u32 {
        if dark { self.3 } else { self.2 }
    }

    fn record(&self) -> AccentPalette {
        AccentPalette {
            id: self.0.into(),
            name: self.1.into(),
            light: self.2,
            dark: self.3,
        }
    }
}

/// The palette id a saved id stands for: old ids of the first versions keep working.
#[uniffi::export]
pub fn accent_canonical_id(id: String) -> String {
    match id.as_str() {
        "fondation" | "t3code" => "indigo".into(),
        "chat" | "t3chat" => "rose".into(),
        "grove" => "sage".into(),
        "ocean" => "tide".into(),
        "ember" => "clay".into(),
        "iris" => "amethyst".into(),
        _ => id,
    }
}

fn find(id: &str) -> Option<&'static Palette> {
    let key = accent_canonical_id(id.to_string());
    ALL.iter().find(|p| p.0 == key)
}

#[uniffi::export]
pub fn accent_palettes() -> Vec<AccentPalette> {
    ALL.iter().map(Palette::record).collect()
}

/// `None` for a custom or unknown id.
#[uniffi::export]
pub fn accent_palette(id: String) -> Option<AccentPalette> {
    find(&id).map(Palette::record)
}

/// Almost black label color.
pub const INK: u32 = 0x0E0E10;
const WHITE: u32 = 0xFFFFFF;

fn channels(c: u32) -> [f64; 3] {
    [(c >> 16) & 0xFF, (c >> 8) & 0xFF, c & 0xFF].map(f64::from)
}

/// WCAG 2.x relative luminance.
pub fn luminance(c: u32) -> f64 {
    let f = |v: f64| {
        let s = v / 255.0;
        if s <= 0.04045 {
            s / 12.92
        } else {
            ((s + 0.055) / 1.055).powf(2.4)
        }
    };
    let [r, g, b] = channels(c);
    0.2126 * f(r) + 0.7152 * f(g) + 0.0722 * f(b)
}

/// WCAG contrast ratio of two colors, 1 to 21.
#[uniffi::export]
pub fn color_contrast(a: u32, b: u32) -> f64 {
    let (a, b) = (luminance(a), luminance(b));
    (a.max(b) + 0.05) / (a.min(b) + 0.05)
}

/// White or ink, whichever reads best on `background`.
#[uniffi::export]
pub fn color_best_on(background: u32) -> u32 {
    if color_contrast(background, WHITE) >= color_contrast(background, INK) {
        WHITE
    } else {
        INK
    }
}

/// `preferred` when it reaches 4.5:1 on `background`, else white or ink.
#[uniffi::export]
pub fn color_readable_on(background: u32, preferred: u32) -> u32 {
    if color_contrast(background, preferred) >= 4.5 {
        preferred
    } else {
        color_best_on(background)
    }
}

/// Fill of a button that must stand out from the page: the accent when it reaches 3:1 against
/// it, else white on a dark page and ink on a light one.
#[uniffi::export]
pub fn color_control_fill(accent: u32, page: u32) -> u32 {
    if color_contrast(accent, page) >= 3.0 {
        accent
    } else {
        color_best_on(page)
    }
}

/// The page color `color_control_fill` measures against.
#[uniffi::export]
pub fn color_page_background(dark: bool) -> u32 {
    if dark { 0x1C1C1E } else { WHITE }
}

/// Linear mix of `a` towards `b`; 0 gives `a`.
#[uniffi::export]
pub fn color_mix(a: u32, b: u32, t: f64) -> u32 {
    let (a, b) = (channels(a), channels(b));
    (0..3).fold(0, |out, i| {
        // `round` is half away from zero, as Swift's `rounded()`.
        (out << 8) | (a[i] + (b[i] - a[i]) * t).round() as u32
    })
}

/// The accents in use, both appearances.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct AccentPair {
    pub light: u32,
    pub dark: u32,
}

impl AccentPair {
    pub fn get(&self, dark: bool) -> u32 {
        if dark { self.dark } else { self.light }
    }
}

struct Keys {
    base: &'static str,
    light: &'static str,
    dark: &'static str,
    custom: Option<&'static str>,
}

const DESKTOP: Keys = Keys {
    base: "pref.appearance.theme",
    light: "pref.appearance.themeLight",
    dark: "pref.appearance.themeDark",
    custom: Some("pref.appearance.customThemes"),
};
const MOBILE: Keys = Keys {
    base: "fondation.mobile.theme",
    light: "fondation.mobile.themeLight",
    dark: "fondation.mobile.themeDark",
    custom: None,
};

#[derive(Deserialize)]
struct CustomAccent {
    name: String,
    accent: u32,
}

fn selected_id(state: &DeviceState, keys: &Keys, dark: bool) -> String {
    state
        .pref_str(if dark { keys.dark } else { keys.light })
        .filter(|half| !half.is_empty())
        .or_else(|| state.pref_str(keys.base))
        .unwrap_or_else(|| "fondation".into())
}

fn resolve(state: &DeviceState, keys: &Keys, dark: bool) -> u32 {
    let id = selected_id(state, keys, dark);
    if let Some(p) = find(&id) {
        return p.accent(dark);
    }
    if let (Some(name), Some(key)) = (id.strip_prefix("custom:"), keys.custom)
        && let Some(raw) = state.pref_str(key)
        && let Ok(list) = serde_json::from_str::<Vec<CustomAccent>>(&raw)
        && let Some(t) = list.iter().find(|t| t.name == name)
    {
        return t.accent;
    }
    ALL[0].accent(dark)
}

/// `AccentStore`: the accents of the selection saved on this device. `Both` reads as desktop.
#[uniffi::export]
pub fn selected_accents(state: &DeviceState, platform: SettingPlatform) -> AccentPair {
    let keys = match platform {
        SettingPlatform::Mobile => &MOBILE,
        SettingPlatform::Desktop | SettingPlatform::Both => &DESKTOP,
    };
    AccentPair {
        light: resolve(state, keys, false),
        dark: resolve(state, keys, true),
    }
}

#[cfg(test)]
mod tests {
    use super::super::theme::{CODEX_GREEN, theme_palette};
    use super::*;
    use serde_json::json;

    #[test]
    fn retry_fill_stands_out_from_the_page_in_light_and_dark() {
        let mut accents = vec![
            0x6B000F, 0x0E0E10, 0x1F1F22, 0xFFFFFF, 0xF2F2F7, 0x4F46E5, 0xDB2777, 0x05980C,
        ];
        accents.extend(ALL.iter().flat_map(|p| [p.3, p.2]));
        for dark in [true, false] {
            let page = color_page_background(dark);
            for &accent in &accents {
                let fill = color_control_fill(accent, page);
                assert!(color_contrast(fill, page) >= 3.0, "{accent:x} {dark}");
                assert!(color_contrast(color_best_on(fill), fill) >= 4.5);
                let details = color_readable_on(page, accent);
                assert!(color_contrast(details, page) >= 4.5, "{accent:x} {dark}");
            }
        }
        assert_eq!(color_control_fill(0x4F46E5, 0xFFFFFF), 0x4F46E5);
    }

    #[test]
    fn legacy_ids_resolve_to_closest_palette() {
        let id = |s: &str| accent_palette(s.into()).map(|p| p.id);
        for (old, new) in [
            ("iris", "amethyst"),
            ("t3code", "indigo"),
            ("fondation", "indigo"),
            ("t3chat", "rose"),
            ("chat", "rose"),
            ("grove", "sage"),
            ("ocean", "tide"),
            ("ember", "clay"),
        ] {
            assert_eq!(id(old).as_deref(), Some(new));
        }
        assert_eq!(id("custom:Mine"), None);
    }

    #[test]
    fn every_palette_meets_wcag_aa() {
        for p in &ALL {
            for bg in [0xFFFFFF, 0xF7F7F7] {
                assert!(color_contrast(p.2, bg) >= 4.5, "{} light", p.1);
            }
            for bg in [0x0A0A0A, 0x262624] {
                assert!(color_contrast(p.3, bg) >= 4.5, "{} dark", p.1);
            }
            for c in [p.2, p.3] {
                assert!(color_contrast(color_best_on(c), c) >= 4.5, "{}", p.1);
            }
        }
    }

    #[test]
    fn every_theme_label_on_accent_meets_wcag_aa() {
        for theme in ["claude", "codex", "fondation"] {
            for dark in [true, false] {
                let p = theme_palette(theme.into(), dark, false, false);
                let label = color_readable_on(p.accent, p.on_accent);
                assert!(color_contrast(label, p.accent) >= 4.5, "{theme} {dark}");
            }
        }
        let green = color_readable_on(CODEX_GREEN, 0xFFFFFF);
        assert!(color_contrast(green, CODEX_GREEN) >= 4.5);
        assert_eq!(color_readable_on(0x8EA5FD, 0xFFFFFF), INK);
        assert_eq!(color_readable_on(0x4353D6, 0xFFFFFF), 0xFFFFFF);
    }

    #[test]
    fn fixed_fill_buttons_pick_a_readable_label() {
        for fill in [0xD97757, 0xFF9500, 0xED734A] {
            assert!(color_contrast(color_best_on(fill), fill) >= 4.5);
        }
    }

    #[test]
    fn store_reads_selection_and_halves() {
        let d = DeviceState::in_memory();
        d.set_pref(DESKTOP.base, json!("iris")).unwrap();
        let read = || selected_accents(&d, SettingPlatform::Desktop);
        assert_eq!(
            read(),
            AccentPair {
                light: 0x7D40C8,
                dark: 0xBE9DF7
            }
        );
        d.set_pref(DESKTOP.dark, json!("ocean")).unwrap();
        assert_eq!(
            read(),
            AccentPair {
                light: 0x7D40C8,
                dark: 0x67C4F2
            }
        );
        // The phone has its own keys, and nothing chosen gives indigo.
        assert_eq!(
            selected_accents(&d, SettingPlatform::Mobile),
            AccentPair {
                light: 0x4353D6,
                dark: 0x8EA5FD
            }
        );
    }

    /// Written from `AccentStore.resolve`: custom themes are a desktop feature.
    #[test]
    fn custom_themes_give_one_accent_for_both_appearances() {
        let d = DeviceState::in_memory();
        d.set_pref(DESKTOP.base, json!("custom:Mine")).unwrap();
        d.set_pref(
            "pref.appearance.customThemes",
            json!(r#"[{"name":"Mine","accent":1193046}]"#),
        )
        .unwrap();
        assert_eq!(
            selected_accents(&d, SettingPlatform::Desktop),
            AccentPair {
                light: 0x123456,
                dark: 0x123456
            }
        );
        d.set_pref(DESKTOP.base, json!("custom:Gone")).unwrap();
        assert_eq!(
            selected_accents(&d, SettingPlatform::Desktop).light,
            0x4353D6
        );
        d.set_pref(MOBILE.base, json!("custom:Mine")).unwrap();
        assert_eq!(
            selected_accents(&d, SettingPlatform::Mobile).light,
            0x4353D6
        );
    }

    #[test]
    fn mix_is_linear() {
        assert_eq!(color_mix(0, 0xFFFFFF, 0.0), 0);
        assert_eq!(color_mix(0, 0xFFFFFF, 1.0), 0xFFFFFF);
        assert_eq!(color_mix(0, 0xFFFFFF, 0.5), 0x808080);
    }
}
