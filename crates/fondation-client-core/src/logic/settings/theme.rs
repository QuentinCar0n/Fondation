//! App themes (`FondationTheme.swift`) and the colors computed from the accent (`FStyle`).

use serde::{Deserialize, Serialize};
use serde_json::json;

use super::accent::{AccentPair, color_best_on, color_mix, color_readable_on, selected_accents};
use super::registry::SettingPlatform;
use crate::logic::state::{DeviceState, StateError};

pub const THEME_KEY: &str = "fondation.theme";
const SERIF_KEY: &str = "fondation.theme.claudeSerif";
const CODEX_ACCENT_KEY: &str = "fondation.theme.codexAccent";
const WORKING_INDICATOR_KEY: &str = "fondation.theme.workingIndicator";
/// `/api/kv` key: one theme for every device linked to the machine.
pub const THEME_KV_KEY: &str = "settings.appTheme";

/// Discreet green accent of Codex (an option).
pub const CODEX_GREEN: u32 = 0x10A37F;

/// Every token of one variant of a theme. Colors are 0xRRGGBB.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ThemePalette {
    pub canvas: u32,
    pub sidebar: u32,
    pub border: u32,
    pub divider: u32,
    pub selected_row: u32,
    pub pill: u32,
    pub composer_bg: u32,
    pub composer_border: u32,
    pub card_bg: u32,
    pub card_border: u32,
    pub grouped_card: u32,
    pub bubble: u32,
    pub code_bg: u32,
    pub text: u32,
    pub text_strong: u32,
    pub text_muted: u32,
    pub text_dim: u32,
    pub fg: u32,
    pub fg_muted: u32,
    pub hairline: u32,
    pub hairline_alpha: f64,
    pub panel_divider: u32,
    pub accent: u32,
    pub on_accent: u32,
}

const CLAUDE_DARK: ThemePalette = ThemePalette {
    canvas: 0x262624,
    sidebar: 0x1F1E1D,
    border: 0x3A3936,
    divider: 0x302F2C,
    selected_row: 0x3A3935,
    pill: 0x34332F,
    composer_bg: 0x30302E,
    composer_border: 0x45443F,
    card_bg: 0x2B2A27,
    card_border: 0x403F3B,
    grouped_card: 0x30302E,
    bubble: 0x1F1E1D,
    code_bg: 0x1F1E1D,
    text: 0xE8E6DC,
    text_strong: 0xFAF9F5,
    text_muted: 0xA6A39A,
    text_dim: 0x7A776F,
    fg: 0xF0EEE6,
    fg_muted: 0xA6A39A,
    hairline: 0x3A3936,
    hairline_alpha: 1.0,
    panel_divider: 0x302F2C,
    accent: 0xD97757,
    on_accent: 0xFFFFFF,
};

const CLAUDE_LIGHT: ThemePalette = ThemePalette {
    canvas: 0xFAF9F5,
    sidebar: 0xF0EEE6,
    border: 0xE0DDD2,
    divider: 0xEAE7DD,
    selected_row: 0xE8E5DA,
    pill: 0xEDEAE0,
    composer_bg: 0xFFFFFF,
    composer_border: 0xDDD9CC,
    card_bg: 0xFFFFFF,
    card_border: 0xE0DDD2,
    grouped_card: 0xFFFFFF,
    bubble: 0xF0EEE6,
    code_bg: 0xF0EEE6,
    text: 0x3D3D3A,
    text_strong: 0x141413,
    text_muted: 0x6F6C64,
    text_dim: 0x9C9890,
    fg: 0x141413,
    fg_muted: 0x625F57,
    hairline: 0x141413,
    hairline_alpha: 0.1,
    panel_divider: 0xEAE7DD,
    accent: 0xC6613F,
    on_accent: 0xFFFFFF,
};

const CODEX_DARK: ThemePalette = ThemePalette {
    canvas: 0x0D0D0D,
    sidebar: 0x111111,
    border: 0x2B2B2B,
    divider: 0x1F1F1F,
    selected_row: 0x262626,
    pill: 0x222222,
    composer_bg: 0x171717,
    composer_border: 0x2E2E2E,
    card_bg: 0x141414,
    card_border: 0x2E2E2E,
    grouped_card: 0x1A1A1A,
    bubble: 0x1F1F1F,
    code_bg: 0x171717,
    text: 0xECECEC,
    text_strong: 0xFFFFFF,
    text_muted: 0x9B9B9B,
    text_dim: 0x6B6B6B,
    fg: 0xFFFFFF,
    fg_muted: 0x9B9B9B,
    hairline: 0x2B2B2B,
    hairline_alpha: 1.0,
    panel_divider: 0x1A1A1A,
    accent: 0xFFFFFF,
    on_accent: 0x0D0D0D,
};

const CODEX_LIGHT: ThemePalette = ThemePalette {
    canvas: 0xFFFFFF,
    sidebar: 0xF9F9F9,
    border: 0xE5E5E5,
    divider: 0xEFEFEF,
    selected_row: 0xECECEC,
    pill: 0xF0F0F0,
    composer_bg: 0xFFFFFF,
    composer_border: 0xE0E0E0,
    card_bg: 0xFFFFFF,
    card_border: 0xE5E5E5,
    grouped_card: 0xF4F4F4,
    bubble: 0xF3F3F3,
    code_bg: 0xF7F7F7,
    text: 0x1A1A1A,
    text_strong: 0x000000,
    text_muted: 0x6B6B6B,
    text_dim: 0x9B9B9B,
    fg: 0x0D0D0D,
    fg_muted: 0x6B6B6B,
    hairline: 0x000000,
    hairline_alpha: 0.1,
    panel_divider: 0xEEEEEE,
    accent: 0x0D0D0D,
    on_accent: 0xFFFFFF,
};

const FONDATION_DARK: ThemePalette = ThemePalette {
    canvas: 0x000000,
    sidebar: 0x050503,
    border: 0x303030,
    divider: 0x1D1D1D,
    selected_row: 0x383839,
    pill: 0x282828,
    composer_bg: 0x0B0B0B,
    composer_border: 0x333333,
    card_bg: 0x0C0C0C,
    card_border: 0x3E3E3E,
    grouped_card: 0x1A1B1B,
    bubble: 0x1E1E1E,
    code_bg: 0x191919,
    text: 0xE2E2E2,
    text_strong: 0xF9F9FB,
    text_muted: 0x8A8A8B,
    text_dim: 0x6A6A6A,
    fg: 0xF5F5F5,
    fg_muted: 0xA1A1A1,
    hairline: 0x2A2A2A,
    hairline_alpha: 1.0,
    panel_divider: 0x121212,
    accent: 0x346BF1,
    on_accent: 0xFFFFFF,
};

const FONDATION_LIGHT: ThemePalette = ThemePalette {
    canvas: 0xFFFFFF,
    sidebar: 0xF7F7F7,
    border: 0xE3E3E3,
    divider: 0xEDEDED,
    selected_row: 0xE6E6E7,
    pill: 0xEBEBEB,
    composer_bg: 0xFFFFFF,
    composer_border: 0xDADADA,
    card_bg: 0xFFFFFF,
    card_border: 0xDADADA,
    grouped_card: 0xF4F4F4,
    bubble: 0xF0F0F0,
    code_bg: 0xF2F2F2,
    text: 0x1A1A1A,
    text_strong: 0x000000,
    text_muted: 0x6E6E6E,
    text_dim: 0x9A9A9A,
    fg: 0x0A0A0A,
    fg_muted: 0x636363,
    hairline: 0x000000,
    hairline_alpha: 0.1,
    panel_divider: 0xEDEDED,
    accent: 0x346BF1,
    on_accent: 0xFFFFFF,
};

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ThemeChoice {
    pub id: String,
    pub title: String,
    pub subtitle: String,
}

fn choices(list: &[(&str, &str, &str)]) -> Vec<ThemeChoice> {
    list.iter()
        .map(|(id, title, subtitle)| ThemeChoice {
            id: id.to_string(),
            title: title.to_string(),
            subtitle: subtitle.to_string(),
        })
        .collect()
}

#[uniffi::export]
pub fn theme_choices() -> Vec<ThemeChoice> {
    choices(&[
        (
            "fondation",
            "Fondation",
            "Default. Neutral black, blue accent.",
        ),
        ("claude", "Claude", "Warm charcoal and ivory, coral accent."),
        (
            "codex",
            "Codex",
            "Near black, monochrome, monospaced status.",
        ),
    ])
}

/// Styles of the live working row at the end of a thread.
#[uniffi::export]
pub fn working_indicator_choices() -> Vec<ThemeChoice> {
    choices(&[
        ("auto", "Auto", "Follows the theme and the provider."),
        (
            "fondation",
            "Fondation",
            "The Fondation mark turning on its spine.",
        ),
        ("claude", "Claude", "Orange spark, whimsical verbs."),
        ("codex", "Codex", "Monospaced bullet and timer."),
        ("conductor", "Conductor", "Soft pill with orbiting dots."),
        ("minimal", "Minimal", "Small spinner and Working."),
    ])
}

/// The theme a saved id stands for; `t3` is the default theme of the first versions.
fn theme_id(raw: &str) -> Option<&'static str> {
    match raw {
        "fondation" | "t3" => Some("fondation"),
        "claude" => Some("claude"),
        "codex" => Some("codex"),
        _ => None,
    }
}

fn indicator_id(raw: &str) -> Option<&'static str> {
    [
        "auto",
        "fondation",
        "claude",
        "codex",
        "conductor",
        "minimal",
    ]
    .into_iter()
    .find(|v| *v == raw)
}

/// The palette of a theme, for its preview card. An unknown id gives the default theme.
/// `mobile`: the phone's own dark surfaces of the default theme.
#[uniffi::export]
pub fn theme_palette(id: String, dark: bool, mobile: bool, codex_green: bool) -> ThemePalette {
    match theme_id(&id).unwrap_or("fondation") {
        "claude" if dark => CLAUDE_DARK,
        "claude" => CLAUDE_LIGHT,
        "codex" => {
            let mut p = if dark { CODEX_DARK } else { CODEX_LIGHT };
            if codex_green {
                p.accent = CODEX_GREEN;
                p.on_accent = 0xFFFFFF;
            }
            p
        }
        _ if dark && mobile => ThemePalette {
            canvas: 0x0A0A0A,
            card_bg: 0x111111,
            composer_bg: 0x1A1B1B,
            fg_muted: 0x9E9E9E,
            ..FONDATION_DARK
        },
        _ if dark => FONDATION_DARK,
        _ => FONDATION_LIGHT,
    }
}

/// The theme saved on this device.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ThemeSettings {
    /// `fondation`, `claude` or `codex`.
    pub theme: String,
    /// Claude: serif titles.
    pub claude_serif: bool,
    /// Codex: the discreet green accent instead of the monochrome one.
    pub codex_green: bool,
    pub working_indicator: String,
}

#[uniffi::export]
pub fn theme_settings(state: &DeviceState) -> ThemeSettings {
    ThemeSettings {
        theme: state
            .pref_str(THEME_KEY)
            .and_then(|v| theme_id(&v))
            .unwrap_or("fondation")
            .into(),
        claude_serif: state.pref_bool(SERIF_KEY).unwrap_or(true),
        codex_green: state.pref_bool(CODEX_ACCENT_KEY).unwrap_or(false),
        working_indicator: state
            .pref_str(WORKING_INDICATOR_KEY)
            .and_then(|v| indicator_id(&v))
            .unwrap_or("auto")
            .into(),
    }
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Synced {
    theme: String,
    claude_serif: Option<bool>,
    codex_green: Option<bool>,
    working_indicator: Option<String>,
}

/// The value of `settings.appTheme` to write after a change on this device.
#[uniffi::export]
pub fn theme_sync_payload(state: &DeviceState) -> String {
    let s = theme_settings(state);
    json!({
        "theme": s.theme,
        "claudeSerif": s.claude_serif,
        "codexGreen": s.codex_green,
        "workingIndicator": s.working_indicator,
    })
    .to_string()
}

/// Applies the machine's `settings.appTheme`. A payload whose theme is unknown changes nothing;
/// an absent or unknown option keeps the device's.
#[uniffi::export]
pub fn apply_theme_payload(state: &DeviceState, payload: String) -> Result<(), StateError> {
    let Ok(s) = serde_json::from_str::<Synced>(&payload) else {
        return Ok(());
    };
    let Some(theme) = theme_id(&s.theme) else {
        return Ok(());
    };
    let now = theme_settings(state);
    if now.theme != theme {
        state.set_pref(THEME_KEY, theme.into())?;
    }
    if let Some(v) = s.claude_serif.filter(|v| *v != now.claude_serif) {
        state.set_pref(SERIF_KEY, v.into())?;
    }
    if let Some(v) = s.codex_green.filter(|v| *v != now.codex_green) {
        state.set_pref(CODEX_ACCENT_KEY, v.into())?;
    }
    if let Some(v) = s.working_indicator.as_deref().and_then(indicator_id)
        && v != now.working_indicator
    {
        state.set_pref(WORKING_INDICATOR_KEY, v.into())?;
    }
    Ok(())
}

/// The colors of the running theme that depend on the accent, for one appearance. The other
/// tokens come from `palette`, or are the app's own values of the default theme when it is
/// `None`.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ThemeColors {
    pub palette: Option<ThemePalette>,
    pub accent: u32,
    /// Label on the accent, at least 4.5:1.
    pub on_accent: u32,
    /// Light tinted fill: selection, badges, active chips.
    pub accent_soft: u32,
    /// Keyboard focus ring: `accent` at this opacity.
    pub focus_ring_alpha: f64,
    pub selected_row: u32,
    /// Bubble of the user's messages.
    pub bubble: u32,
    pub send_fill: u32,
    pub send_glyph: u32,
}

fn colors(settings: &ThemeSettings, accents: AccentPair, dark: bool) -> ThemeColors {
    let palette = (settings.theme != "fondation")
        .then(|| theme_palette(settings.theme.clone(), dark, false, settings.codex_green));
    let store = accents.get(dark);
    let accent = palette.as_ref().map_or(store, |p| p.accent);
    let on_accent = palette.as_ref().map_or_else(
        || color_best_on(store),
        |p| color_readable_on(p.accent, p.on_accent),
    );
    let pick = |d, l| if dark { d } else { l };
    let monochrome = settings.theme == "codex" && !settings.codex_green;
    ThemeColors {
        accent,
        on_accent,
        accent_soft: color_mix(
            pick(0x161618, 0xFFFFFF),
            accent,
            if dark { 0.22 } else { 0.12 },
        ),
        focus_ring_alpha: 0.55,
        selected_row: palette.as_ref().map_or_else(
            || {
                color_mix(
                    pick(0x2E2E30, 0xEAEAEB),
                    store,
                    if dark { 0.14 } else { 0.10 },
                )
            },
            |p| p.selected_row,
        ),
        bubble: palette.as_ref().map_or_else(
            || {
                color_mix(
                    pick(0x1E1E1E, 0xF0F0F0),
                    store,
                    if dark { 0.06 } else { 0.05 },
                )
            },
            |p| p.bubble,
        ),
        send_fill: match &palette {
            Some(p) if monochrome => p.fg,
            _ => accent,
        },
        send_glyph: match &palette {
            Some(p) if monochrome => p.canvas,
            _ => on_accent,
        },
        palette,
    }
}

/// The colors for the settings saved on this device.
#[uniffi::export]
pub fn theme_colors(state: &DeviceState, platform: SettingPlatform, dark: bool) -> ThemeColors {
    colors(
        &theme_settings(state),
        selected_accents(state, platform),
        dark,
    )
}

/// The working row style in effect: Auto follows the theme, then the provider of the thread.
#[uniffi::export]
pub fn resolved_working_indicator(
    style: String,
    theme: String,
    provider_instance_id: String,
) -> String {
    match indicator_id(&style) {
        Some("auto") | None => {}
        Some(v) => return v.into(),
    }
    match theme_id(&theme) {
        Some("claude") => return "claude".into(),
        Some("codex") => return "codex".into(),
        _ => {}
    }
    let id = provider_instance_id.to_lowercase();
    let has = |names: [&str; 2]| names.iter().any(|n| id.contains(n));
    if has(["codex", "openai"]) {
        "codex".into()
    } else if has(["claude", "anthropic"]) {
        "claude".into()
    } else {
        "fondation".into()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn legacy_default_id_reads_as_fondation() {
        assert_eq!(theme_id("t3"), Some("fondation"));
        assert_eq!(theme_id("fondation"), Some("fondation"));
        assert_eq!(theme_id("nope"), None);
    }

    #[test]
    fn default_theme_keeps_historic_tokens() {
        let d = DeviceState::in_memory();
        assert_eq!(theme_settings(&d).theme, "fondation");
        for dark in [true, false] {
            assert_eq!(
                theme_colors(&d, SettingPlatform::Desktop, dark).palette,
                None
            );
        }
    }

    #[test]
    fn claude_and_codex_have_both_variants() {
        let d = DeviceState::in_memory();
        let get = |dark| {
            theme_colors(&d, SettingPlatform::Mobile, dark)
                .palette
                .unwrap()
        };
        d.set_pref(THEME_KEY, "claude".into()).unwrap();
        assert_eq!(get(true).canvas, 0x262624);
        assert_eq!(get(false).canvas, 0xFAF9F5);
        assert_eq!(get(true).accent, 0xD97757);
        d.set_pref(THEME_KEY, "codex".into()).unwrap();
        assert_eq!(get(true).accent, 0xFFFFFF);
        d.set_pref(CODEX_ACCENT_KEY, true.into()).unwrap();
        assert_eq!(get(true).accent, CODEX_GREEN);
    }

    #[test]
    fn sync_payload_round_trips() {
        let a = DeviceState::in_memory();
        a.set_pref(THEME_KEY, "claude".into()).unwrap();
        a.set_pref(SERIF_KEY, false.into()).unwrap();
        let b = DeviceState::in_memory();
        apply_theme_payload(&b, theme_sync_payload(&a)).unwrap();
        assert_eq!(theme_settings(&b), theme_settings(&a));
        apply_theme_payload(&b, r#"{"theme":"unknown","claudeSerif":true}"#.into()).unwrap();
        assert_eq!(theme_settings(&b), theme_settings(&a));
        apply_theme_payload(&b, r#"{"theme":"t3","workingIndicator":"bogus"}"#.into()).unwrap();
        assert_eq!(theme_settings(&b).theme, "fondation");
        assert!(!theme_settings(&b).claude_serif);
    }

    /// Written from `FStyle`: label contrast, tints and the send button of each theme.
    #[test]
    fn computed_colors_follow_the_theme() {
        let d = DeviceState::in_memory();
        let c = theme_colors(&d, SettingPlatform::Desktop, true);
        assert_eq!((c.accent, c.on_accent), (0x8EA5FD, 0x0E0E10));
        assert_eq!(c.accent_soft, color_mix(0x161618, 0x8EA5FD, 0.22));
        assert_eq!((c.send_fill, c.send_glyph), (c.accent, c.on_accent));
        d.set_pref(THEME_KEY, "claude".into()).unwrap();
        // White would be 3.1:1 on the coral.
        assert_eq!(
            theme_colors(&d, SettingPlatform::Desktop, true).on_accent,
            0x0E0E10
        );
        d.set_pref(THEME_KEY, "codex".into()).unwrap();
        let c = theme_colors(&d, SettingPlatform::Desktop, false);
        assert_eq!((c.send_fill, c.send_glyph), (0x0D0D0D, 0xFFFFFF));
        d.set_pref(CODEX_ACCENT_KEY, true.into()).unwrap();
        let c = theme_colors(&d, SettingPlatform::Desktop, false);
        assert_eq!((c.send_fill, c.send_glyph), (CODEX_GREEN, c.on_accent));
    }

    #[test]
    fn auto_indicator_follows_theme_then_provider() {
        let r =
            |s: &str, t: &str, p: &str| resolved_working_indicator(s.into(), t.into(), p.into());
        assert_eq!(r("minimal", "claude", "codex"), "minimal");
        assert_eq!(r("auto", "claude", "codex"), "claude");
        assert_eq!(r("auto", "fondation", "OpenAI-1"), "codex");
        assert_eq!(r("auto", "fondation", "my-anthropic"), "claude");
        assert_eq!(r("auto", "fondation", "gemini"), "fondation");
    }
}
