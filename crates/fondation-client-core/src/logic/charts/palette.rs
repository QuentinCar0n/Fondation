//! `DataPalette.swift`: hues, surfaces and WCAG contrast. Colors are `0xRRGGBB`.

/// A category hue of the data visuals. The accent hue is the accent of the user and is not here.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ChartHue {
    Orange,
    Red,
    Teal,
    Purple,
    Mint,
    Green,
    Blue,
    Indigo,
    Graphite,
}

/// The colors of one hue in one mode. `*_alpha` go with `mark`.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ChartHueColors {
    /// Bars, lines, ring strokes.
    pub mark: u32,
    /// Text and icons in the hue.
    pub ink: u32,
    pub wash_alpha: f64,
    pub track_alpha: f64,
    /// Where the sweep of a ring starts; it ends on `mark`.
    pub sweep_start: u32,
}

/// The colors of the active app theme the data surfaces read.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ChartThemeColors {
    pub canvas: u32,
    pub grouped_card: u32,
    pub sidebar: u32,
    pub card_bg: u32,
    pub text_strong: u32,
    pub fg_muted: u32,
}

/// Surfaces and text roles of a data screen.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ChartSurface {
    pub page: u32,
    pub card: u32,
    pub inset: u32,
    pub primary: u32,
    pub secondary: u32,
    pub tertiary: u32,
    /// White in dark mode, black in light mode, with the alphas below.
    pub line: u32,
    pub hairline_alpha: f64,
    pub grid_alpha: f64,
    pub separator_alpha: f64,
}

/// `AccentMath.mix`: `a` toward `b`.
pub(crate) fn mix(a: u32, b: u32, t: f64) -> u32 {
    let channel = |shift: u32| {
        let x = f64::from(a >> shift & 0xFF);
        let y = f64::from(b >> shift & 0xFF);
        ((x + (y - x) * t).round() as u32) << shift
    };
    channel(16) | channel(8) | channel(0)
}

/// `DataHue.steps` with the sweep and alphas of each mode.
#[uniffi::export]
pub fn chart_hue_colors(hue: ChartHue, dark: bool) -> ChartHueColors {
    let (mark_light, mark_dark, ink_light, ink_dark) = match hue {
        ChartHue::Orange => (0xF26B1D, 0xFF8A3D, 0xB34700, 0xFF9F5C),
        ChartHue::Red => (0xE5304F, 0xFF4F6E, 0xC21E3F, 0xFF7A90),
        ChartHue::Teal => (0x1597B8, 0x3CC4DE, 0x0A6F8A, 0x5CD0E6),
        ChartHue::Purple => (0x9450DB, 0xB283F2, 0x7A3BC0, 0xC4A1F7),
        ChartHue::Mint => (0x0FA585, 0x34D4AE, 0x00785F, 0x4FE0BD),
        ChartHue::Green => (0x34A02A, 0x5FD350, 0x23771B, 0x74DB66),
        ChartHue::Blue => (0x2F7BEA, 0x5AA0FF, 0x1D5FC2, 0x7DB4FF),
        ChartHue::Indigo => (0x4353D6, 0x8EA5FD, 0x4353D6, 0x8EA5FD),
        ChartHue::Graphite => (0x8A8A90, 0x8E8E94, 0x5E5E64, 0xA8A8AE),
    };
    if dark {
        chart_accent_colors(mark_dark, ink_dark, true)
    } else {
        chart_accent_colors(mark_light, ink_light, false)
    }
}

/// The same steps for a color the app gives: the accent hue uses the accent as mark and ink.
#[uniffi::export]
pub fn chart_accent_colors(mark: u32, ink: u32, dark: bool) -> ChartHueColors {
    ChartHueColors {
        mark,
        ink,
        wash_alpha: if dark { 0.2 } else { 0.12 },
        track_alpha: if dark { 0.24 } else { 0.16 },
        sweep_start: mix(mark, 0x000000, if dark { 0.18 } else { 0.12 }),
    }
}

/// `DataSurface`. `theme` is none for the default theme; `desktop` picks the page of the Mac
/// instead of the one of the iPhone.
#[uniffi::export]
pub fn chart_surface(theme: Option<ChartThemeColors>, dark: bool, desktop: bool) -> ChartSurface {
    let (page, card, inset, primary, secondary) = match &theme {
        None if dark => {
            let page = if desktop { 0x141415 } else { 0x000000 };
            (page, 0x1C1C1E, 0x2C2C2E, 0xF5F5F7, 0x98989F)
        }
        None => {
            let page = if desktop { 0xF5F5F7 } else { 0xF2F2F7 };
            (page, 0xFFFFFF, 0xF2F2F7, 0x1C1C1E, 0x6C6C70)
        }
        Some(t) if dark => {
            let card = t.grouped_card;
            let inset = mix(card, 0xFFFFFF, 0.06);
            (t.canvas, card, inset, t.text_strong, t.fg_muted)
        }
        Some(t) => {
            let mut page = t.canvas;
            for c in [t.grouped_card, t.sidebar] {
                if chart_luminance(c) < chart_luminance(page) {
                    page = c;
                }
            }
            let near_white = chart_luminance(t.card_bg) > 0.9;
            let card = if near_white { t.card_bg } else { 0xFFFFFF };
            (page, card, page, t.text_strong, t.fg_muted)
        }
    };
    ChartSurface {
        page,
        card,
        inset,
        primary,
        secondary,
        tertiary: if dark { 0x6E6E73 } else { 0xA1A1A6 },
        line: if dark { 0xFFFFFF } else { 0x000000 },
        hairline_alpha: if dark { 0.08 } else { 0.07 },
        grid_alpha: if dark { 0.1 } else { 0.08 },
        separator_alpha: if dark { 0.09 } else { 0.08 },
    }
}

/// WCAG 2.x relative luminance, with the threshold of `DataContrast` (0.03928).
#[uniffi::export]
pub fn chart_luminance(color: u32) -> f64 {
    let channel = |v: u32| {
        let c = f64::from(v & 0xFF) / 255.0;
        if c <= 0.03928 {
            c / 12.92
        } else {
            ((c + 0.055) / 1.055).powf(2.4)
        }
    };
    0.2126 * channel(color >> 16) + 0.7152 * channel(color >> 8) + 0.0722 * channel(color)
}

/// WCAG 2.x contrast ratio.
#[uniffi::export]
pub fn chart_contrast(a: u32, b: u32) -> f64 {
    let (a, b) = (chart_luminance(a), chart_luminance(b));
    (a.max(b) + 0.05) / (a.min(b) + 0.05)
}
