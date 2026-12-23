//! The screen of a device under a finger or a mouse (`DeviceTouchScreen`, `DeviceScreenTurn`):
//! where the picture is, and what a gesture sends.

use std::sync::Mutex;

use serde_json::json;

use crate::client::lock;
use crate::logic::viewer::{ViewPoint, ViewRect, ViewSize, json_number, unit};

/// A move shorter than this is a tap.
const TAP_SLOP: f64 = 8.0;
const LONG_PRESS_MS: i64 = 450;
const MAX_HOLD_MS: i64 = 2000;
/// Width over height of a phone, before the first picture.
pub(crate) const UNKNOWN_ASPECT: f64 = 0.46;

/// Quarter turn of the picture, so that a landscape device shows upright: the video keeps the
/// portrait axes of the screen.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, uniffi::Enum)]
pub enum DeviceTurn {
    #[default]
    None,
    /// 90 degrees counterclockwise.
    Left,
    Right,
}

impl DeviceTurn {
    /// `orientation`: `portrait`, `landscapeLeft`, `landscapeRight`. A picture already wider than
    /// tall needs none.
    pub fn needed(orientation: &str, picture: Option<ViewSize>) -> Self {
        if picture.is_none_or(|p| p.height <= p.width) {
            return DeviceTurn::None;
        }
        match orientation {
            "landscapeLeft" => DeviceTurn::Left,
            "landscapeRight" => DeviceTurn::Right,
            _ => DeviceTurn::None,
        }
    }

    /// From fractions of the shown picture to fractions of the device's screen.
    fn to_device(self, p: ViewPoint) -> ViewPoint {
        match self {
            DeviceTurn::None => p,
            DeviceTurn::Left => ViewPoint::new(1.0 - p.y, p.x),
            DeviceTurn::Right => ViewPoint::new(p.y, 1.0 - p.x),
        }
    }
}

/// Input of a device, by its tools (`POST /api/devices/{id}/input`). Points are fractions of the
/// screen.
#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum DeviceInput {
    Tap {
        x: f64,
        y: f64,
        /// Long press.
        hold_ms: Option<i64>,
    },
    Swipe {
        x1: f64,
        y1: f64,
        x2: f64,
        y2: f64,
        duration_ms: i64,
    },
    /// `home`, `enter`, `portrait`, `rotateLeft`.
    Key {
        key: String,
    },
    Text {
        text: String,
    },
}

impl DeviceInput {
    pub(crate) fn json(&self) -> String {
        let n = json_number;
        match self {
            Self::Tap { x, y, hold_ms } => {
                let mut o = json!({"type": "tap", "x": n(*x), "y": n(*y)});
                if let Some(ms) = hold_ms {
                    o["holdMs"] = (*ms).into();
                }
                o
            }
            Self::Swipe {
                x1,
                y1,
                x2,
                y2,
                duration_ms,
            } => json!({"type": "swipe", "x1": n(*x1), "y1": n(*y1), "x2": n(*x2), "y2": n(*y2),
                "durationMs": duration_ms}),
            Self::Key { key } => json!({"type": "key", "key": key}),
            Self::Text { text } => json!({"type": "text", "text": text}),
        }
        .to_string()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum DeviceTouchPhase {
    Down,
    Move,
    Up,
}

/// A touch sent at once on the video socket (`DeviceScreen::touch`).
#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct DeviceTouch {
    pub phase: DeviceTouchPhase,
    pub x: f64,
    pub y: f64,
}

fn fraction(p: ViewPoint, size: ViewSize) -> ViewPoint {
    if size.is_empty() {
        return ViewPoint::default();
    }
    ViewPoint::new(unit(p.x / size.width), unit(p.y / size.height))
}

/// A whole gesture as an input: a tap, a long press, Home (up from the bottom edge), else a swipe.
fn gesture(
    start: ViewPoint,
    end: ViewPoint,
    size: ViewSize,
    duration_ms: i64,
    turn: DeviceTurn,
) -> DeviceInput {
    let s = turn.to_device(fraction(start, size));
    let e = turn.to_device(fraction(end, size));
    if start.distance(end) < TAP_SLOP {
        return DeviceInput::Tap {
            x: s.x,
            y: s.y,
            hold_ms: (duration_ms >= LONG_PRESS_MS).then(|| duration_ms.min(MAX_HOLD_MS)),
        };
    }
    let up_from_the_edge = s.y >= 0.95 && e.y <= s.y - 0.12 && (e.x - s.x).abs() < 0.3;
    if turn == DeviceTurn::None && up_from_the_edge && size.height > size.width {
        return DeviceInput::Key { key: "home".into() };
    }
    DeviceInput::Swipe {
        x1: s.x,
        y1: s.y,
        x2: e.x,
        y2: e.y,
        duration_ms: duration_ms.max(1),
    }
}

/// The picture in the room it has, centered, with its proportions.
pub(crate) fn fitted(room: ViewSize, aspect: f64) -> ViewRect {
    if room.is_empty() || aspect <= 0.0 {
        return ViewRect::default();
    }
    let (width, height) = if room.width / room.height > aspect {
        (room.height * aspect, room.height)
    } else {
        (room.width, room.width / aspect)
    };
    ViewRect {
        x: (room.width - width) / 2.0,
        y: (room.height - height) / 2.0,
        width,
        height,
    }
}

/// What to do and to draw after a touch.
#[derive(Debug, Clone, Default, PartialEq, uniffi::Record)]
pub struct DeviceTouchUpdate {
    /// For `DeviceScreen::touch`.
    pub touch: Option<DeviceTouch>,
    /// For `DeviceInputs::send`.
    pub input: Option<DeviceInput>,
    /// A light line under the finger, from here to the finger.
    pub trail_from: Option<ViewPoint>,
    /// A small ring where the finger tapped, for about 120 ms.
    pub ring: Option<ViewPoint>,
}

/// How the picture is shown now.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct DevicePictureLayout {
    /// Room for the picture.
    pub room: ViewSize,
    /// Size of the picture, none before the first one.
    pub picture: Option<ViewSize>,
    /// `portrait`, `landscapeLeft`, `landscapeRight`, as the daemon confirmed it.
    pub orientation: String,
    /// `DeviceScreenView::direct_touch`: touches leave as they happen.
    pub direct: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct DevicePicturePlace {
    /// Where the (turned) picture is.
    pub rect: ViewRect,
    pub turn: DeviceTurn,
}

struct Drag {
    start: ViewPoint,
    at_ms: i64,
    /// Last point sent; none: the gesture is decided at its end.
    sent: Option<ViewPoint>,
}

#[derive(Default)]
struct Surface {
    rect: ViewRect,
    turn: DeviceTurn,
    direct: bool,
    drag: Option<Drag>,
}

/// One finger or a mouse on the picture. Points are those of the view; times are milliseconds of
/// any clock that never goes back.
#[derive(Default, uniffi::Object)]
pub struct DeviceTouchSurface {
    inner: Mutex<Surface>,
}

impl Surface {
    /// The point in the picture.
    fn local(&self, p: ViewPoint) -> ViewPoint {
        ViewPoint::new(p.x - self.rect.x, p.y - self.rect.y)
    }

    fn size(&self) -> ViewSize {
        ViewSize::new(self.rect.width, self.rect.height)
    }

    fn touch(&self, phase: DeviceTouchPhase, local: ViewPoint) -> Option<DeviceTouch> {
        let p = self.turn.to_device(fraction(local, self.size()));
        Some(DeviceTouch {
            phase,
            x: p.x,
            y: p.y,
        })
    }
}

#[uniffi::export]
impl DeviceTouchSurface {
    #[uniffi::constructor]
    pub fn new() -> Self {
        Self::default()
    }

    /// Call it when something of the layout changes. A gesture under way keeps its kind.
    pub fn layout(&self, layout: DevicePictureLayout) -> DevicePicturePlace {
        let turn = DeviceTurn::needed(&layout.orientation, layout.picture);
        let aspect = match layout.picture.filter(|p| !p.is_empty()) {
            None => UNKNOWN_ASPECT,
            Some(p) if turn == DeviceTurn::None => p.width / p.height,
            Some(p) => p.height / p.width,
        };
        let mut s = lock(&self.inner);
        s.rect = fitted(layout.room, aspect);
        s.turn = turn;
        s.direct = layout.direct;
        DevicePicturePlace { rect: s.rect, turn }
    }

    pub fn down(&self, at: ViewPoint, now_ms: i64) -> DeviceTouchUpdate {
        let mut s = lock(&self.inner);
        let (start, size) = (s.local(at), s.size());
        // Up from the bottom edge may be Home: known at the end only.
        let edge = fraction(start, size).y >= 0.95 && size.height > size.width;
        let direct = s.direct && !edge;
        s.drag = Some(Drag {
            start,
            at_ms: now_ms,
            sent: direct.then_some(start),
        });
        DeviceTouchUpdate {
            touch: direct
                .then(|| s.touch(DeviceTouchPhase::Down, start))
                .flatten(),
            ..Default::default()
        }
    }

    pub fn moved(&self, at: ViewPoint) -> DeviceTouchUpdate {
        let mut s = lock(&self.inner);
        let p = s.local(at);
        let origin = ViewPoint::new(s.rect.x, s.rect.y);
        let Some(drag) = &mut s.drag else {
            return DeviceTouchUpdate::default();
        };
        let Some(sent) = &mut drag.sent else {
            let start = drag.start;
            let from = ViewPoint::new(start.x + origin.x, start.y + origin.y);
            return DeviceTouchUpdate {
                trail_from: (start.distance(p) >= TAP_SLOP).then_some(from),
                ..Default::default()
            };
        };
        if sent.distance(p) < 2.0 {
            return DeviceTouchUpdate::default();
        }
        *sent = p;
        DeviceTouchUpdate {
            touch: s.touch(DeviceTouchPhase::Move, p),
            ..Default::default()
        }
    }

    pub fn up(&self, at: ViewPoint, now_ms: i64) -> DeviceTouchUpdate {
        let mut s = lock(&self.inner);
        let Some(drag) = s.drag.take() else {
            return DeviceTouchUpdate::default();
        };
        let p = s.local(at);
        let live = drag.sent.is_some();
        DeviceTouchUpdate {
            touch: live.then(|| s.touch(DeviceTouchPhase::Up, p)).flatten(),
            input: (!live).then(|| gesture(drag.start, p, s.size(), now_ms - drag.at_ms, s.turn)),
            trail_from: None,
            ring: (drag.start.distance(p) < TAP_SLOP).then_some(at),
        }
    }
}

/// "Type on device": what Return sends, the text that waits first.
#[uniffi::export]
pub fn device_type_and_return(text: String) -> Vec<DeviceInput> {
    let text = (!text.is_empty()).then_some(DeviceInput::Text { text });
    text.into_iter()
        .chain([DeviceInput::Key {
            key: "enter".into(),
        }])
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    const PORTRAIT: ViewSize = ViewSize {
        width: 1206.0,
        height: 2622.0,
    };
    const SHOWN: ViewSize = ViewSize {
        width: 800.0,
        height: 368.0,
    };
    fn p(x: f64, y: f64) -> ViewPoint {
        ViewPoint::new(x, y)
    }
    fn near(a: f64, b: f64) {
        assert!((a - b).abs() < 1e-9, "{a} and {b}");
    }

    #[test]
    fn only_a_portrait_picture_of_a_landscape_device_turns() {
        let t = |o: &str, s| DeviceTurn::needed(o, s);
        assert_eq!(t("landscapeLeft", Some(PORTRAIT)), DeviceTurn::Left);
        assert_eq!(t("landscapeRight", Some(PORTRAIT)), DeviceTurn::Right);
        assert_eq!(t("portrait", Some(PORTRAIT)), DeviceTurn::None);
        let wide = ViewSize::new(2622.0, 1206.0);
        assert_eq!(t("landscapeLeft", Some(wide)), DeviceTurn::None);
        assert_eq!(t("landscapeLeft", None), DeviceTurn::None);
    }

    #[test]
    fn turns_map_shown_corners_to_the_screen() {
        for (turn, from, to) in [
            (DeviceTurn::Left, (0.0, 0.0), (1.0, 0.0)),
            (DeviceTurn::Left, (1.0, 0.0), (1.0, 1.0)),
            (DeviceTurn::Left, (0.0, 1.0), (0.0, 0.0)),
            (DeviceTurn::Left, (1.0, 1.0), (0.0, 1.0)),
            (DeviceTurn::Left, (0.5, 0.5), (0.5, 0.5)),
            (DeviceTurn::Right, (0.0, 0.0), (0.0, 1.0)),
            (DeviceTurn::Right, (1.0, 0.0), (0.0, 0.0)),
            (DeviceTurn::Right, (1.0, 1.0), (1.0, 0.0)),
            (DeviceTurn::None, (0.2, 0.7), (0.2, 0.7)),
        ] {
            assert_eq!(turn.to_device(p(from.0, from.1)), p(to.0, to.1));
        }
    }

    #[test]
    fn a_tap_on_the_turned_picture_lands_on_the_screen_point() {
        let at = p(200.0, 36.8);
        let DeviceInput::Tap { x, y, hold_ms } = gesture(at, at, SHOWN, 80, DeviceTurn::Left)
        else {
            panic!()
        };
        near(x, 0.9);
        near(y, 0.25);
        assert_eq!(hold_ms, None);
    }

    #[test]
    fn a_swipe_across_the_turned_picture_runs_along_the_screen() {
        let g = gesture(
            p(80.0, 184.0),
            p(720.0, 184.0),
            SHOWN,
            200,
            DeviceTurn::Left,
        );
        let DeviceInput::Swipe { x1, y1, y2, .. } = g else {
            panic!()
        };
        near(x1, 0.5);
        near(y1, 0.1);
        near(y2, 0.9);
    }

    #[test]
    fn home_only_from_the_bottom_of_an_upright_picture() {
        let up = gesture(
            p(400.0, 366.0),
            p(400.0, 200.0),
            SHOWN,
            150,
            DeviceTurn::Left,
        );
        assert!(matches!(up, DeviceInput::Swipe { .. }));
        let tall = ViewSize::new(368.0, 800.0);
        let up = gesture(
            p(180.0, 790.0),
            p(190.0, 400.0),
            tall,
            150,
            DeviceTurn::None,
        );
        assert_eq!(up.json(), r#"{"key":"home","type":"key"}"#);
        let wide = gesture(
            p(400.0, 366.0),
            p(400.0, 200.0),
            SHOWN,
            150,
            DeviceTurn::None,
        );
        assert!(matches!(wide, DeviceInput::Swipe { .. }));
    }

    /// Written from `DeviceTouchScreen`.
    #[test]
    fn presses_and_swipes_on_the_wire() {
        let size = ViewSize::new(100.0, 200.0);
        let tap = |ms| gesture(p(50.0, 50.0), p(52.0, 50.0), size, ms, DeviceTurn::None).json();
        assert_eq!(tap(449), r#"{"type":"tap","x":0.5,"y":0.25}"#);
        assert_eq!(
            tap(5_000),
            r#"{"holdMs":2000,"type":"tap","x":0.5,"y":0.25}"#
        );
        let swipe = gesture(p(50.0, 50.0), p(50.0, 400.0), size, 0, DeviceTurn::None);
        assert_eq!(
            swipe.json(),
            r#"{"durationMs":1,"type":"swipe","x1":0.5,"x2":0.5,"y1":0.25,"y2":1}"#
        );
        assert_eq!(device_type_and_return(String::new()).len(), 1);
        assert_eq!(
            device_type_and_return("a".into())[0].json(),
            r#"{"text":"a","type":"text"}"#
        );
    }

    fn surface(direct: bool) -> DeviceTouchSurface {
        let s = DeviceTouchSurface::new();
        let place = s.layout(DevicePictureLayout {
            room: ViewSize::new(300.0, 200.0),
            picture: Some(ViewSize::new(500.0, 1000.0)),
            orientation: "portrait".into(),
            direct,
        });
        assert_eq!(
            place.rect,
            ViewRect {
                x: 100.0,
                y: 0.0,
                width: 100.0,
                height: 200.0
            }
        );
        s
    }

    #[test]
    fn a_direct_touch_follows_the_finger() {
        let s = surface(true);
        let touch = |u: DeviceTouchUpdate| u.touch.map(|t| (t.phase, t.x, t.y));
        let u = s.down(p(150.0, 100.0), 0);
        assert_eq!(touch(u), Some((DeviceTouchPhase::Down, 0.5, 0.5)));
        assert_eq!(touch(s.moved(p(151.0, 100.0))), None);
        let u = s.moved(p(175.0, 100.0));
        assert_eq!(touch(u), Some((DeviceTouchPhase::Move, 0.75, 0.5)));
        let u = s.up(p(999.0, 100.0), 90);
        assert_eq!((u.input.clone(), u.ring), (None, None));
        assert_eq!(touch(u), Some((DeviceTouchPhase::Up, 1.0, 0.5)));
        // From the bottom edge: decided at the end.
        assert_eq!(s.down(p(150.0, 195.0), 100).touch, None);
        let u = s.moved(p(150.0, 100.0));
        assert_eq!(u.trail_from, Some(p(150.0, 195.0)));
        assert_eq!(
            s.up(p(150.0, 100.0), 200).input,
            Some(DeviceInput::Key { key: "home".into() })
        );
    }

    #[test]
    fn without_the_video_a_gesture_is_one_input() {
        let s = surface(false);
        assert_eq!(s.down(p(150.0, 50.0), 0), DeviceTouchUpdate::default());
        assert_eq!(s.moved(p(152.0, 50.0)).trail_from, None);
        let u = s.up(p(152.0, 50.0), 500);
        assert_eq!(u.ring, Some(p(152.0, 50.0)));
        assert!(matches!(
            u.input,
            Some(DeviceInput::Tap {
                hold_ms: Some(500),
                ..
            })
        ));
        assert_eq!(s.up(p(1.0, 1.0), 1), DeviceTouchUpdate::default());
        assert_eq!(fitted(ViewSize::new(100.0, 400.0), 0.5).height, 200.0);
    }
}
