//! Commands to the Mac (`DesktopInput.swift`), one JSON text message each.

use serde_json::{Map, Value, json};

use crate::logic::viewer::json_number;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum DesktopButton {
    Left,
    Right,
    Middle,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum DesktopPointerPhase {
    Move,
    Down,
    Up,
}

/// Phase of `scroll` and `gesture`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum DesktopPhase {
    Began,
    Changed,
    Ended,
    None,
}

/// In the order they are sent.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, uniffi::Enum)]
pub enum DesktopModifier {
    Cmd,
    Opt,
    Ctrl,
    Shift,
    Fn,
}

#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum DesktopCommand {
    /// `x`, `y` from 0 to 1 in the captured display.
    Pointer {
        phase: DesktopPointerPhase,
        x: f64,
        y: f64,
        button: DesktopButton,
        clicks: Option<u32>,
    },
    /// Relative move in points of the Mac, with the buttons held.
    PointerDelta {
        dx: f64,
        dy: f64,
        buttons: Vec<DesktopButton>,
    },
    /// In pixels; a positive `dy` moves the content down (natural scrolling).
    Scroll {
        dx: f64,
        dy: f64,
        phase: DesktopPhase,
    },
    /// Virtual key code of macOS.
    Key {
        code: u16,
        down: bool,
        mods: Vec<DesktopModifier>,
    },
    Text {
        text: String,
    },
    Gesture {
        kind: String,
        value: f64,
        phase: DesktopPhase,
    },
    /// Replaces the clipboard of the Mac.
    Clipboard {
        text: String,
    },
    Keyframe,
    Rate {
        fps: u32,
        bitrate: u32,
        scale: f64,
    },
    Display {
        id: u32,
    },
    /// Seconds of a clock that never goes back.
    Ping {
        t: f64,
    },
}

fn lower(v: impl std::fmt::Debug) -> Value {
    format!("{v:?}").to_lowercase().into()
}

impl DesktopCommand {
    /// Keys in alphabetical order.
    pub(crate) fn json(&self) -> String {
        let (kind, fields) = match self {
            Self::Pointer {
                phase,
                x,
                y,
                button,
                clicks,
            } => {
                let mut o = json!({"phase": lower(phase), "x": json_number(*x),
                    "y": json_number(*y), "button": lower(button)});
                if let Some(n) = clicks {
                    o["clicks"] = (*n).into();
                }
                ("pointer", o)
            }
            Self::PointerDelta { dx, dy, buttons } => (
                "pointer_delta",
                json!({"dx": json_number(*dx), "dy": json_number(*dy),
                    "buttons": buttons.iter().map(lower).collect::<Vec<_>>()}),
            ),
            Self::Scroll { dx, dy, phase } => (
                "scroll",
                json!({"dx": json_number(*dx), "dy": json_number(*dy), "phase": lower(phase)}),
            ),
            Self::Key { code, down, mods } => {
                let mut mods = mods.clone();
                mods.sort();
                mods.dedup();
                (
                    "key",
                    json!({"code": code, "down": down,
                        "mods": mods.iter().map(lower).collect::<Vec<_>>()}),
                )
            }
            Self::Text { text } => ("text", json!({"text": text})),
            Self::Gesture { kind, value, phase } => (
                "gesture",
                json!({"kind": kind, "value": json_number(*value), "phase": lower(phase)}),
            ),
            Self::Clipboard { text } => ("clipboard", json!({"text": text})),
            Self::Keyframe => ("keyframe", json!({})),
            Self::Rate {
                fps,
                bitrate,
                scale,
            } => (
                "rate",
                json!({"fps": fps, "bitrate": bitrate, "scale": json_number(*scale)}),
            ),
            Self::Display { id } => ("display", json!({"id": id})),
            Self::Ping { t } => ("ping", json!({"t": json_number(*t)})),
        };
        let mut o: Map<String, Value> = match fields {
            Value::Object(o) => o,
            _ => Map::new(),
        };
        o.insert("type".into(), kind.into());
        Value::Object(o).to_string()
    }

    /// Drives the Mac: sent only while the session is live.
    pub(crate) fn is_input(&self) -> bool {
        !matches!(
            self,
            Self::Keyframe | Self::Rate { .. } | Self::Display { .. } | Self::Ping { .. }
        )
    }
}

/// Quality chosen in the toolbar.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum DesktopQuality {
    Smooth,
    Balanced,
    Saver,
}

impl DesktopQuality {
    pub(crate) fn command(self) -> DesktopCommand {
        let (fps, bitrate, scale) = match self {
            Self::Smooth => (60, 12_000_000, 1.0),
            Self::Balanced => (30, 4_000_000, 0.6),
            Self::Saver => (15, 1_500_000, 0.5),
        };
        DesktopCommand::Rate {
            fps,
            bitrate,
            scale,
        }
    }
}

#[uniffi::export]
pub fn desktop_quality_title(quality: DesktopQuality) -> String {
    match quality {
        DesktopQuality::Smooth => "Smooth (60 fps)",
        DesktopQuality::Balanced => "Balanced (30 fps)",
        DesktopQuality::Saver => "Data saver (15 fps)",
    }
    .into()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn commands_are_json_with_sorted_keys_and_mods_in_spec_order() {
        use DesktopCommand::*;
        for (command, text) in [
            (
                Key {
                    code: 8,
                    down: true,
                    mods: vec![DesktopModifier::Shift, DesktopModifier::Cmd],
                },
                r#"{"code":8,"down":true,"mods":["cmd","shift"],"type":"key"}"#,
            ),
            (
                PointerDelta {
                    dx: 2.0,
                    dy: -1.0,
                    buttons: vec![DesktopButton::Left],
                },
                r#"{"buttons":["left"],"dx":2,"dy":-1,"type":"pointer_delta"}"#,
            ),
            (
                Pointer {
                    phase: DesktopPointerPhase::Move,
                    x: 0.5,
                    y: 0.25,
                    button: DesktopButton::Left,
                    clicks: None,
                },
                r#"{"button":"left","phase":"move","type":"pointer","x":0.5,"y":0.25}"#,
            ),
            (Display { id: 3 }, r#"{"id":3,"type":"display"}"#),
            (Keyframe, r#"{"type":"keyframe"}"#),
            (Ping { t: 1.5 }, r#"{"t":1.5,"type":"ping"}"#),
            (
                Scroll {
                    dx: 0.0,
                    dy: 1.5,
                    phase: DesktopPhase::Began,
                },
                r#"{"dx":0,"dy":1.5,"phase":"began","type":"scroll"}"#,
            ),
            (
                Clipboard { text: "a".into() },
                r#"{"text":"a","type":"clipboard"}"#,
            ),
        ] {
            assert_eq!(command.json(), text);
        }
    }

    /// Written from `DesktopQuality`.
    #[test]
    fn quality_presets() {
        assert_eq!(
            DesktopQuality::Balanced.command().json(),
            r#"{"bitrate":4000000,"fps":30,"scale":0.6,"type":"rate"}"#
        );
        assert_eq!(
            DesktopQuality::Smooth.command().json(),
            r#"{"bitrate":12000000,"fps":60,"scale":1,"type":"rate"}"#
        );
        assert_eq!(
            desktop_quality_title(DesktopQuality::Saver),
            "Data saver (15 fps)"
        );
        assert!(!DesktopQuality::Saver.command().is_input());
        assert!(DesktopCommand::Text { text: "a".into() }.is_input());
    }
}
