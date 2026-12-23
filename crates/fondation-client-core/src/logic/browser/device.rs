//! The device toolbar: size of the page, presets, ratio lock and rotation.

use crate::logic::swift;
use crate::logic::viewer::{ViewSize, clamp};

const RESPONSIVE: &str = "Responsive";
const CUSTOM: &str = "Custom";
const PRESETS: [(&str, f64, f64); 5] = [
    (RESPONSIVE, 0.0, 0.0),
    ("iPhone 16", 393.0, 852.0),
    ("iPhone 16 Pro Max", 440.0, 956.0),
    ("iPad mini", 744.0, 1133.0),
    ("iPad Pro 13", 1032.0, 1376.0),
];

/// Entry of the menu of sizes. "Custom" is not in it.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct BrowserPreset {
    pub name: String,
    /// "iPhone 16  393×852".
    pub label: String,
}

#[uniffi::export]
pub fn browser_presets() -> Vec<BrowserPreset> {
    PRESETS
        .map(|(name, w, h)| BrowserPreset {
            name: name.into(),
            label: if w == 0.0 {
                name.into()
            } else {
                format!("{name}  {w}×{h}")
            },
        })
        .into()
}

/// The toolbar. Start with `browser_device_default`.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct BrowserDevice {
    /// Name of a preset, or "Custom".
    pub preset: String,
    pub custom: ViewSize,
    pub rotated: bool,
    pub lock_aspect: bool,
}

/// What a new tab starts with. `size`: `BrowserTabDefaults`, none when the page fills the panel.
#[uniffi::export]
pub fn browser_device_default(size: Option<ViewSize>) -> BrowserDevice {
    BrowserDevice {
        preset: if size.is_some() { CUSTOM } else { RESPONSIVE }.into(),
        custom: size.unwrap_or(ViewSize::new(1280.0, 800.0)),
        rotated: false,
        lock_aspect: false,
    }
}

#[derive(Debug, Clone, Copy, PartialEq, uniffi::Enum)]
pub enum BrowserDeviceChange {
    SetWidth {
        width: u32,
    },
    SetHeight {
        height: u32,
    },
    ToggleLock,
    Rotate,
    /// Drag of the bottom left corner, from the size it had when the drag began.
    Drag {
        from: ViewSize,
        dx: f64,
        dy: f64,
    },
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct BrowserDeviceView {
    /// The fields W and H.
    pub size: ViewSize,
    /// Size of the page on the screen: all the room, or the chosen size when it fits.
    pub page: ViewSize,
    pub can_rotate: bool,
}

fn side(v: f64) -> f64 {
    clamp(v, 50.0, 4000.0)
}

fn size(d: &BrowserDevice, room: ViewSize) -> ViewSize {
    if d.preset == CUSTOM {
        return d.custom;
    }
    match PRESETS.iter().find(|p| p.0 == d.preset && p.1 > 0.0) {
        None => room,
        Some((_, w, h)) if d.rotated => ViewSize::new(*h, *w),
        Some((_, w, h)) => ViewSize::new(*w, *h),
    }
}

/// `room`: the panel. `open`: the toolbar is shown.
#[uniffi::export]
pub fn browser_device_view(device: BrowserDevice, room: ViewSize, open: bool) -> BrowserDeviceView {
    let size = size(&device, room);
    let responsive = device.preset == RESPONSIVE;
    BrowserDeviceView {
        size,
        page: if open && !responsive {
            ViewSize::new(size.width.min(room.width), size.height.min(room.height))
        } else {
            room
        },
        can_rotate: !responsive,
    }
}

#[uniffi::export]
pub fn browser_choose_preset(mut device: BrowserDevice, preset: String) -> BrowserDevice {
    device.preset = preset;
    device.rotated = false;
    device
}

#[uniffi::export]
pub fn browser_device_change(
    mut device: BrowserDevice,
    room: ViewSize,
    change: BrowserDeviceChange,
) -> BrowserDevice {
    let now = size(&device, room);
    let ratio = device.lock_aspect && !now.is_empty();
    let custom = match change {
        BrowserDeviceChange::SetWidth { width } => {
            let w = f64::from(width);
            let h = if ratio {
                (w * now.height / now.width).round()
            } else {
                now.height.trunc()
            };
            ViewSize::new(side(w), side(h))
        }
        BrowserDeviceChange::SetHeight { height } => {
            let h = f64::from(height);
            let w = if ratio {
                (h * now.width / now.height).round()
            } else {
                now.width.trunc()
            };
            ViewSize::new(side(w), side(h))
        }
        // The page is centered: the corner moves half of what the width gains.
        BrowserDeviceChange::Drag { from, dx, dy } => ViewSize::new(
            side(from.width - dx * 2.0).round(),
            side(from.height + dy).round(),
        ),
        BrowserDeviceChange::ToggleLock => {
            device.lock_aspect = !device.lock_aspect;
            // The present size is frozen, so that its ratio can be kept.
            if !device.lock_aspect || device.preset != RESPONSIVE || room.width <= 0.0 {
                return device;
            }
            ViewSize::new(room.width.round(), room.height.round())
        }
        BrowserDeviceChange::Rotate => {
            if device.preset == CUSTOM {
                device.custom = ViewSize::new(device.custom.height, device.custom.width);
            } else if device.preset != RESPONSIVE {
                device.rotated = !device.rotated;
            }
            return device;
        }
    };
    BrowserDevice {
        preset: CUSTOM.into(),
        custom,
        rotated: false,
        ..device
    }
}

/// A field W or H on Return or when it loses the focus. `None`: show the current value again.
#[uniffi::export]
pub fn browser_dimension_input(draft: String, current: u32) -> Option<u32> {
    let n: u32 = swift::trim_spaces(&draft).parse().ok()?;
    (n > 0 && n != current).then_some(n)
}

/// Written from `SurfaceViews.swift`.
#[cfg(test)]
mod tests {
    use super::BrowserDeviceChange::*;
    use super::*;

    const ROOM: ViewSize = ViewSize {
        width: 900.0,
        height: 700.0,
    };
    fn preset(name: &str) -> BrowserDevice {
        browser_choose_preset(browser_device_default(None), name.into())
    }
    fn wh(d: &BrowserDevice) -> (f64, f64) {
        let s = browser_device_view(d.clone(), ROOM, true).size;
        (s.width, s.height)
    }

    #[test]
    fn presets_rotate_and_fit_the_room() {
        assert_eq!(browser_presets()[0].label, "Responsive");
        assert_eq!(browser_presets()[1].label, "iPhone 16  393×852");
        let d = preset("iPhone 16");
        let v = browser_device_view(d.clone(), ROOM, true);
        assert_eq!(v.page, ViewSize::new(393.0, 700.0));
        assert_eq!(browser_device_view(d.clone(), ROOM, false).page, ROOM);
        let d = browser_device_change(d, ROOM, Rotate);
        assert_eq!(wh(&d), (852.0, 393.0));
        let r = preset(RESPONSIVE);
        let v = browser_device_view(r.clone(), ROOM, true);
        assert!(v.page == ROOM && !v.can_rotate);
        assert_eq!(browser_device_change(r.clone(), ROOM, Rotate), r);
    }

    #[test]
    fn a_side_makes_the_size_custom_and_the_lock_keeps_the_ratio() {
        let d = browser_device_change(preset("iPhone 16"), ROOM, SetWidth { width: 500 });
        assert_eq!((d.preset.as_str(), wh(&d)), (CUSTOM, (500.0, 852.0)));
        let d = browser_device_change(preset(RESPONSIVE), ROOM, ToggleLock);
        assert_eq!((d.preset.as_str(), wh(&d)), (CUSTOM, (900.0, 700.0)));
        let d = browser_device_change(d, ROOM, SetHeight { height: 350 });
        assert_eq!(wh(&d), (450.0, 350.0));
        let d = browser_device_change(d, ROOM, SetWidth { width: 9 });
        assert_eq!(wh(&d), (50.0, 50.0));
        let d = browser_device_change(d, ROOM, ToggleLock);
        assert!(!d.lock_aspect);
        let from = ViewSize::new(400.0, 300.0);
        let d = browser_device_change(
            d,
            ROOM,
            Drag {
                from,
                dx: -50.2,
                dy: 9_999.0,
            },
        );
        assert_eq!(wh(&d), (500.0, 4000.0));
        let d = browser_device_change(d, ROOM, Rotate);
        assert_eq!(wh(&d), (4000.0, 500.0));
        assert_eq!(wh(&browser_device_default(Some(from))), (400.0, 300.0));
    }

    #[test]
    fn a_field_takes_a_new_whole_number() {
        let f = |s: &str| browser_dimension_input(s.into(), 393);
        assert_eq!(f(" 400 "), Some(400));
        for none in ["393", "0", "-4", "4.5", "x", ""] {
            assert_eq!(f(none), None);
        }
    }
}
