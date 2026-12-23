//! Text and code sizes of the desktop settings (`AppFonts.swift`). The app loads the fonts.

use crate::logic::settings::prefs::ReplyTextStyle;
use crate::logic::state::DeviceState;

/// Fonts saved on this device. A size the user never set keeps the view's own.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct DesktopFonts {
    /// Factor of message and reply text.
    pub text_scale: f64,
    /// Monospace family; empty for the system's.
    pub mono_family: String,
    /// Code size the user chose (13 is the reference).
    pub code_size: Option<f64>,
    /// The composer has its own font: `prompt_family` (empty for the system's) and
    /// `prompt_size`; otherwise it is message text.
    pub separate: bool,
    pub prompt_family: String,
    pub prompt_size: Option<f64>,
    pub terminal_family: String,
    pub terminal_size: f64,
    pub reply_style: ReplyTextStyle,
}

#[uniffi::export]
pub fn desktop_fonts(state: &DeviceState) -> DesktopFonts {
    let size = |k: &str| state.pref_f64(k);
    let family = |k: &str| state.pref_str(k).unwrap_or_default();
    let mono = family("pref.appearance.monoFontFamily");
    let or_mono = |own: String| if own.is_empty() { mono.clone() } else { own };
    let code_size = size("pref.appearance.codeFontSize");
    let separate = state
        .pref_bool("pref.appearance.separateFonts")
        .unwrap_or(false);
    let (terminal_family, terminal_size) = if separate {
        (
            or_mono(family("pref.appearance.terminalFontFamily")),
            size("pref.appearance.terminalFontSize").unwrap_or(12.0),
        )
    } else {
        (mono.clone(), code_size.map_or(12.0, |s| s - 1.0))
    };
    let text_size = size("pref.appearance.uiFontSize").unwrap_or(16.0);
    DesktopFonts {
        text_scale: text_size.clamp(10.0, 24.0) / 16.0,
        separate,
        prompt_family: or_mono(family("pref.appearance.promptFontFamily")),
        prompt_size: size("pref.appearance.promptFontSize"),
        terminal_family,
        terminal_size,
        reply_style: ReplyTextStyle {
            design: "system".into(),
            mono_name: (!mono.is_empty()).then(|| mono.clone()),
            code_size,
            render_math: state
                .pref_bool("pref.appearance.renderMath")
                .unwrap_or(true),
        },
        mono_family: mono,
        code_size,
    }
}

/// Message text of `size` points at the default text size.
#[uniffi::export]
pub fn scaled_text_size(fonts: &DesktopFonts, size: f64) -> f64 {
    (size * fonts.text_scale).round()
}

/// Code of `size` points at the default code size, in half points.
#[uniffi::export]
pub fn scaled_code_size(fonts: &DesktopFonts, size: f64) -> f64 {
    fonts
        .code_size
        .map_or(size, |c| (size * c / 13.0 * 2.0).round() / 2.0)
}

/// Size of the composer's text.
#[uniffi::export]
pub fn prompt_text_size(fonts: &DesktopFonts, size: f64) -> f64 {
    if fonts.separate {
        fonts.prompt_size.unwrap_or(size)
    } else {
        scaled_text_size(fonts, size)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn fonts(values: serde_json::Value) -> DesktopFonts {
        let d = DeviceState::in_memory();
        for (k, v) in values.as_object().unwrap() {
            d.set_pref(&format!("pref.appearance.{k}"), v.clone())
                .unwrap();
        }
        desktop_fonts(&d)
    }

    #[test]
    fn unset_keys_keep_each_views_default() {
        let f = fonts(json!({}));
        assert_eq!(f.text_scale, 1.0);
        assert_eq!(scaled_code_size(&f, 11.5), 11.5);
        assert_eq!((f.terminal_family.as_str(), f.terminal_size), ("", 12.0));
        assert!(f.reply_style.render_math);
    }

    #[test]
    fn text_and_code_sizes_scale() {
        let f = fonts(json!({"uiFontSize": 20, "codeFontSize": 15, "monoFontFamily": "Menlo"}));
        assert_eq!(f.text_scale, 1.25);
        assert_eq!(scaled_text_size(&f, 14.0), 18.0);
        assert_eq!(prompt_text_size(&f, 14.0), 18.0);
        assert_eq!(scaled_code_size(&f, 13.0), 15.0);
        assert_eq!(
            (f.terminal_family.as_str(), f.terminal_size),
            ("Menlo", 14.0)
        );
        assert_eq!(fonts(json!({"uiFontSize": 40})).text_scale, 1.5);
    }

    #[test]
    fn separate_fonts_give_the_terminal_its_own_font() {
        let f = fonts(
            json!({"separateFonts": true, "monoFontFamily": "Menlo", "terminalFontSize": 16}),
        );
        assert_eq!(
            (f.terminal_family.as_str(), f.terminal_size),
            ("Menlo", 16.0)
        );
        assert_eq!(
            (f.prompt_family.as_str(), prompt_text_size(&f, 14.0)),
            ("Menlo", 14.0)
        );
        let f = fonts(json!({"separateFonts": true, "terminalFontFamily": "Courier"}));
        assert_eq!(
            (f.terminal_family.as_str(), f.terminal_size),
            ("Courier", 12.0)
        );
    }

    #[test]
    fn math_is_on_until_turned_off() {
        let f = fonts(json!({"renderMath": false, "monoFontFamily": "Menlo", "codeFontSize": 15}));
        let s = f.reply_style;
        assert_eq!(
            (s.mono_name.as_deref(), s.code_size, s.render_math),
            (Some("Menlo"), Some(15.0), false)
        );
    }
}
