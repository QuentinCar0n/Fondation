//! Colors of a widget (`CustomWidgetTheme.swift`, `CWColor`): twelve themes, the overrides of its
//! `style`, and the names of the spec.

use serde_json::{Map, Value};

use crate::logic::swift;

/// 0xAARRGGBB in light and in dark.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct WidgetColor {
    pub light: u32,
    pub dark: u32,
}

/// Where a gradient starts or ends.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum WidgetPlace {
    TopLeading,
    Top,
    TopTrailing,
    Leading,
    Center,
    Trailing,
    BottomLeading,
    Bottom,
    BottomTrailing,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum WidgetFill {
    Plain {
        color: WidgetColor,
    },
    /// Two colors at least, evenly spaced.
    Linear {
        colors: Vec<WidgetColor>,
        from: WidgetPlace,
        to: WidgetPlace,
    },
}

/// Very faint, over the ground, in the ink.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum WidgetTexture {
    /// Squares of 1 pt at 3 to 8 %, one for 14 square points, always at the same places.
    Grain,
    /// Dots of 1.4 pt every 8 pt from 4 pt, at 10 %.
    Dots,
    /// Lines of 1 pt that rise to the right, every 8 pt, at 4.5 %.
    Lines,
}

const fn both(light: u32, dark: u32) -> WidgetColor {
    WidgetColor {
        light: 0xFF00_0000 | light,
        dark: 0xFF00_0000 | dark,
    }
}

impl WidgetColor {
    pub(super) fn alpha(self, a: f64) -> Self {
        let a = ((a * 255.0).round() as u32) << 24;
        WidgetColor {
            light: a | self.light & 0xFF_FFFF,
            dark: a | self.dark & 0xFF_FFFF,
        }
    }
}

#[derive(Clone, Copy)]
struct Theme {
    /// From the top left to the bottom right.
    ground: [WidgetColor; 2],
    ink: WidgetColor,
    tint: WidgetColor,
    on_tint: WidgetColor,
}

const fn theme(
    light: [u32; 2],
    dark: [u32; 2],
    ink: WidgetColor,
    tint: WidgetColor,
    on_tint: WidgetColor,
) -> Theme {
    Theme {
        ground: [both(light[0], dark[0]), both(light[1], dark[1])],
        ink,
        tint,
        on_tint,
    }
}

fn themes(name: &str) -> Option<Theme> {
    Some(match name {
        "paper" => theme(
            [0xFFFFFF, 0xF3F4F6],
            [0x1F1F22, 0x141416],
            both(0x111214, 0xF5F5F7),
            both(0x2563EB, 0x7AA7FF),
            both(0xFFFFFF, 0x0B1730),
        ),
        "midnight" => theme(
            [0x243058, 0x0E1430],
            [0x161D3A, 0x070A18],
            both(0xF2F5FF, 0xF2F5FF),
            both(0xA7BEFF, 0x9DB4FF),
            both(0x0E1430, 0x070A18),
        ),
        "ocean" => theme(
            [0x2A9AD6, 0x0B4F8A],
            [0x0D5288, 0x05213D],
            both(0xFFFFFF, 0xEAF7FF),
            both(0xB8F0FF, 0x7FD8F5),
            both(0x08345C, 0x05213D),
        ),
        "sunset" => theme(
            [0xFF9A5C, 0xE2405E],
            [0xB93A2E, 0x5E1733],
            both(0xFFFFFF, 0xFFF1E8),
            both(0xFFF3DC, 0xFFD6B0),
            both(0xC2362F, 0x5E1733),
        ),
        "forest" => theme(
            [0x2F6B3F, 0x173A24],
            [0x1C3A25, 0x0B1A11],
            both(0xF1F8EC, 0xE8F5E1),
            both(0xB9F28C, 0xA6E879),
            both(0x173A24, 0x0B1A11),
        ),
        "lime" => theme(
            [0xE4FBA8, 0xB4EC4F],
            [0x3B5A12, 0x162505],
            both(0x1A2E05, 0xEEFCCF),
            both(0x2F4A0C, 0xD9F99D),
            both(0xEEFCCF, 0x162505),
        ),
        "grape" => theme(
            [0x9466F7, 0x5521B5],
            [0x5B21B6, 0x24084F],
            both(0xFFFFFF, 0xF5EEFF),
            both(0xF0E4FF, 0xD8C2FF),
            both(0x4C1D95, 0x24084F),
        ),
        "sand" => theme(
            [0xFAF3E8, 0xEBDCC6],
            [0x2E2620, 0x1A1512],
            both(0x2B2118, 0xF3E9DC),
            both(0xB4532A, 0xF0A47A),
            both(0xFFFFFF, 0x2B2118),
        ),
        "rose" => theme(
            [0xFFEEF2, 0xFFCAD6],
            [0x4D1628, 0x260A14],
            both(0x4A0E22, 0xFFE8EE),
            both(0xE11D48, 0xFB7193),
            both(0xFFFFFF, 0x260A14),
        ),
        "graphite" => theme(
            [0x2C2C2F, 0x19191B],
            [0x202022, 0x0E0E0F],
            both(0xF5F5F7, 0xF5F5F7),
            both(0xF28B63, 0xF28B63),
            both(0x19191B, 0x0E0E0F),
        ),
        "sky" => theme(
            [0xD4ECFF, 0x8CCBFA],
            [0x21406A, 0x0B1C33],
            both(0x0B2540, 0xE8F3FF),
            both(0x0B5FB0, 0x8FCBFF),
            both(0xFFFFFF, 0x0B1C33),
        ),
        "mint" => theme(
            [0xDDFBEC, 0xA6EFCC],
            [0x0A4F3D, 0x032920],
            both(0x053B2C, 0xDDFBEC),
            both(0x047857, 0x6EE7B7),
            both(0xFFFFFF, 0x032920),
        ),
        _ => return None,
    })
}

/// The colors iOS gives these names.
fn system(name: &str) -> Option<WidgetColor> {
    Some(match name {
        "background" => both(0xFFFFFF, 0x000000),
        "secondaryBackground" => SECOND_GROUND,
        "separator" => WidgetColor {
            light: 0x4A3C_3C43,
            dark: 0x9954_5458,
        },
        "red" => both(0xFF3B30, 0xFF453A),
        "orange" => both(0xFF9500, 0xFF9F0A),
        "yellow" => both(0xFFCC00, 0xFFD60A),
        "green" => both(0x34C759, 0x30D158),
        "mint" => both(0x00C7BE, 0x63E6E2),
        "teal" => both(0x30B0C7, 0x40C8E0),
        "cyan" => both(0x32ADE6, 0x64D2FF),
        "blue" => BLUE,
        "indigo" => both(0x5856D6, 0x5E5CE6),
        "purple" => both(0xAF52DE, 0xBF5AF2),
        "pink" => both(0xFF2D55, 0xFF375F),
        "brown" => both(0xA2845E, 0xAC8E68),
        "gray" => both(0x8E8E93, 0x8E8E93),
        "white" => both(0xFFFFFF, 0xFFFFFF),
        "black" => both(0x000000, 0x000000),
        "clear" => WidgetColor { light: 0, dark: 0 },
        _ => return None,
    })
}

const BLUE: WidgetColor = both(0x007AFF, 0x0A84FF);
const SECOND_GROUND: WidgetColor = both(0xF2F2F7, 0x1C1C1E);
const LABEL: WidgetColor = both(0x000000, 0xFFFFFF);
const SECOND_LABEL: WidgetColor = WidgetColor {
    light: 0x993C_3C43,
    dark: 0x99EB_EBF5,
};
const FILL: WidgetColor = WidgetColor {
    light: 0x1F76_7680,
    dark: 0x3D76_7680,
};

/// `#RRGGBB` or `#RRGGBBAA`.
fn hex(s: &str) -> Option<WidgetColor> {
    let h = swift::trim_spaces(s).strip_prefix('#')?;
    if !h.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    let v = u32::from_str_radix(h, 16).ok()?;
    let v = match h.len() {
        6 => 0xFF00_0000 | v,
        8 => v.rotate_right(8),
        _ => return None,
    };
    Some(WidgetColor { light: v, dark: v })
}

pub(super) struct Look<'a> {
    theme: Option<Theme>,
    style: &'a Map<String, Value>,
}

impl<'a> Look<'a> {
    pub fn new(style: &'a Map<String, Value>) -> Self {
        let theme = style.get("theme").and_then(Value::as_str).and_then(themes);
        Look { theme, style }
    }

    /// The color a style gives to a name, else the one of the theme.
    fn own(&self, name: &str, depth: u8) -> Option<WidgetColor> {
        self.read(self.style.get(name)?, depth + 1)
    }

    fn named(&self, name: &str, depth: u8) -> Option<WidgetColor> {
        let theme = self.theme;
        Some(match name {
            "ink" | "primary" => self
                .own("ink", depth)
                .or(theme.map(|t| t.ink))
                .unwrap_or(LABEL),
            "ink2" | "secondary" => self
                .own("ink", depth)
                .or(theme.map(|t| t.ink))
                .map_or(SECOND_LABEL, |c| c.alpha(0.64)),
            "tertiary" => theme.map_or(LABEL, |t| t.ink).alpha(0.42),
            "surface" | "fill" => theme.map_or(FILL, |t| t.ink.alpha(0.13)),
            "tint" | "accent" => self
                .own("tint", depth)
                .or(theme.map(|t| t.tint))
                .unwrap_or(BLUE),
            "onTint" => theme.map_or(both(0xFFFFFF, 0xFFFFFF), |t| t.on_tint),
            _ => return None,
        })
    }

    fn read(&self, v: &Value, depth: u8) -> Option<WidgetColor> {
        if depth >= 4 {
            return None;
        }
        if let Some(s) = v.as_str() {
            return hex(s)
                .or_else(|| self.named(s, depth))
                .or_else(|| system(s));
        }
        if let Some(first) = v
            .get("linear")
            .and_then(Value::as_array)
            .and_then(|a| a.first())
        {
            return self.read(first, depth + 1);
        }
        let light = self.read(v.get("light")?, depth + 1)?;
        let dark = self.read(v.get("dark")?, depth + 1)?;
        Some(WidgetColor {
            light: light.light,
            dark: dark.dark,
        })
    }

    pub fn color(&self, v: &Value) -> Option<WidgetColor> {
        self.read(v, 0)
    }

    /// A name of the spec that always has a color.
    pub fn name(&self, name: &str) -> WidgetColor {
        self.named(name, 0).unwrap_or(LABEL)
    }

    pub fn fill(&self, v: &Value) -> Option<WidgetFill> {
        let Some(stops) = v.get("linear").and_then(Value::as_array) else {
            return self.color(v).map(|color| WidgetFill::Plain { color });
        };
        let colors: Vec<_> = stops.iter().filter_map(|c| self.color(c)).collect();
        let at = |key: &str, or| {
            place(v.get(key).and_then(Value::as_str))
                .filter(|p| *p != WidgetPlace::Center)
                .unwrap_or(or)
        };
        (colors.len() >= 2).then(|| WidgetFill::Linear {
            colors,
            from: at("from", WidgetPlace::Top),
            to: at("to", WidgetPlace::Bottom),
        })
    }

    /// `style.background`, else the gradient of the theme.
    pub fn ground(&self) -> WidgetFill {
        let own = self.style.get("background").and_then(|b| self.fill(b));
        own.unwrap_or_else(|| match self.theme {
            Some(t) => WidgetFill::Linear {
                colors: t.ground.into(),
                from: WidgetPlace::TopLeading,
                to: WidgetPlace::BottomTrailing,
            },
            None => WidgetFill::Plain {
                color: SECOND_GROUND,
            },
        })
    }

    pub fn texture(&self) -> Option<WidgetTexture> {
        Some(match self.style.get("texture")?.as_str()? {
            "dots" => WidgetTexture::Dots,
            "lines" => WidgetTexture::Lines,
            _ => WidgetTexture::Grain,
        })
    }
}

pub(super) fn place(s: Option<&str>) -> Option<WidgetPlace> {
    Some(match s? {
        "topLeading" => WidgetPlace::TopLeading,
        "top" => WidgetPlace::Top,
        "topTrailing" => WidgetPlace::TopTrailing,
        "leading" => WidgetPlace::Leading,
        "center" => WidgetPlace::Center,
        "trailing" => WidgetPlace::Trailing,
        "bottomLeading" => WidgetPlace::BottomLeading,
        "bottom" => WidgetPlace::Bottom,
        "bottomTrailing" => WidgetPlace::BottomTrailing,
        _ => return None,
    })
}
