//! Fingers to commands (`DesktopTouchMachine`).
//!
//! Trackpad (default): one finger moves the pointer (relative, accelerated), a tap clicks, two taps
//! double click, tap then drag drags, a two finger tap is a right click, two fingers scroll.
//! Direct: the finger is the pointer. In both modes a pinch zooms the view here and sends nothing.
//!
//! In trackpad mode the machine keeps an estimate of the Mac's pointer. The Mac sends the real
//! place, taken when no finger is down.

use super::input::{DesktopButton, DesktopCommand, DesktopPhase, DesktopPointerPhase};
use crate::logic::viewer::{ViewPoint, ViewSize};

const TAP_MAX_S: f64 = 0.3;
const TAP_SLOP: f64 = 10.0;
const DOUBLE_TAP_S: f64 = 0.28;
const MULTI_CLICK_S: f64 = 0.4;
const PINCH_RATIO: f64 = 0.12;
const HOLD_TO_PRESS_S: f64 = 0.18;
const SCROLL_GAIN: f64 = 1.5;
/// After the last contact, how long the place sent by the Mac may still be an old one.
const REMOTE_SETTLE_S: f64 = 0.35;

const BASE_GAIN: f64 = 1.6;
/// Points per second under which the gain is the base one.
const GAIN_FROM: f64 = 150.0;
const MAX_GAIN: f64 = 4.8;

/// Points of the Mac per point of the phone, for a finger speed in points per second.
fn gain(speed: f64) -> f64 {
    if !speed.is_finite() || speed <= GAIN_FROM {
        return BASE_GAIN;
    }
    MAX_GAIN.min(BASE_GAIN * (1.0 + (speed - GAIN_FROM) / 500.0))
}

fn accelerate(dx: f64, dy: f64, dt: f64) -> (f64, f64) {
    let g = gain((dx * dx + dy * dy).sqrt() / dt.max(1.0 / 240.0));
    (dx * g, dy * g)
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, uniffi::Enum)]
pub enum DesktopTouchMode {
    #[default]
    Trackpad,
    Direct,
}

#[derive(Debug, Clone, PartialEq)]
pub(crate) enum Output {
    Send(DesktopCommand),
    /// Relative zoom of the view around one of its points.
    Zoom {
        scale: f64,
        anchor: ViewPoint,
    },
    Pan {
        dx: f64,
        dy: f64,
    },
    /// The pointer moved: a zoomed view follows it.
    Cursor(ViewPoint),
}

struct One {
    start: ViewPoint,
    start_t: f64,
    last: ViewPoint,
    last_t: f64,
    moved: bool,
    /// Trackpad: the left button is held.
    dragging: bool,
    /// Trackpad: came right after a tap.
    second: bool,
    /// Direct: `down` was sent.
    pressed: bool,
    /// Direct: 1 to 3.
    clicks: u32,
}

#[derive(PartialEq)]
enum TwoKind {
    Undecided,
    Scroll,
    Pinch,
}

struct Two {
    start_center: ViewPoint,
    start_spread: f64,
    last_center: ViewPoint,
    last_spread: f64,
    start_t: f64,
    kind: TwoKind,
    scroll_began: bool,
}

enum Phase {
    Idle,
    One(One),
    Two(Two),
    /// Fingers left after a two finger gesture: ignored until the last one lifts.
    Draining,
}

/// `normalize`: from a point of the view to a fraction of the video. Times are seconds of a clock
/// that never goes back.
pub(crate) struct TouchMachine {
    pub mode: DesktopTouchMode,
    /// Estimate of the Mac's pointer, 0 to 1.
    pub cursor: ViewPoint,
    /// The Mac's pointer is at `cursor`; else the first contact puts it there.
    pub cursor_synced: bool,
    /// The captured display in points.
    pub display: ViewSize,
    phase: Phase,
    last_touch_t: f64,
    pending_tap: Option<f64>,
    /// Direct: time, place and rank of the last release.
    last_up: Option<(f64, ViewPoint, u32)>,
}

type Normalize<'a> = &'a dyn Fn(ViewPoint) -> ViewPoint;

fn pointer(
    phase: DesktopPointerPhase,
    p: ViewPoint,
    button: DesktopButton,
    clicks: Option<u32>,
) -> Output {
    Output::Send(DesktopCommand::Pointer {
        phase,
        x: p.x,
        y: p.y,
        button,
        clicks,
    })
}

fn move_to(p: ViewPoint) -> Output {
    pointer(DesktopPointerPhase::Move, p, DesktopButton::Left, None)
}
fn down(p: ViewPoint, clicks: u32) -> Output {
    pointer(
        DesktopPointerPhase::Down,
        p,
        DesktopButton::Left,
        Some(clicks),
    )
}
fn up(p: ViewPoint, clicks: u32) -> Output {
    pointer(
        DesktopPointerPhase::Up,
        p,
        DesktopButton::Left,
        Some(clicks),
    )
}
fn right_click(p: ViewPoint) -> [Output; 2] {
    let b = DesktopButton::Right;
    [
        pointer(DesktopPointerPhase::Down, p, b, Some(1)),
        pointer(DesktopPointerPhase::Up, p, b, Some(1)),
    ]
}
fn scroll(dx: f64, dy: f64, phase: DesktopPhase) -> Output {
    Output::Send(DesktopCommand::Scroll { dx, dy, phase })
}

/// Center and distance of the first two fingers; the distance is 1 at least.
fn pair(points: &[ViewPoint]) -> (ViewPoint, f64) {
    match points {
        [a, b, ..] => (
            ViewPoint::new((a.x + b.x) / 2.0, (a.y + b.y) / 2.0),
            a.distance(*b).max(1.0),
        ),
        _ => (points.first().copied().unwrap_or_default(), 1.0),
    }
}

impl TouchMachine {
    pub fn new(mode: DesktopTouchMode) -> Self {
        TouchMachine {
            mode,
            cursor: ViewPoint::new(0.5, 0.5),
            cursor_synced: false,
            display: ViewSize::new(1440.0, 900.0),
            phase: Phase::Idle,
            last_touch_t: f64::NEG_INFINITY,
            pending_tap: None,
            last_up: None,
        }
    }

    /// When to call `tick`: a click that waits, or a long press in direct mode.
    pub fn deadline(&self) -> Option<f64> {
        match &self.phase {
            Phase::Idle => self.pending_tap.map(|t| t + DOUBLE_TAP_S),
            Phase::One(o) if self.mode == DesktopTouchMode::Direct && !o.pressed => {
                Some(o.start_t + HOLD_TO_PRESS_S)
            }
            _ => None,
        }
    }

    /// The gesture under way is dropped, its buttons released.
    pub fn set_mode(&mut self, mode: DesktopTouchMode, n: Normalize) -> Vec<Output> {
        if mode == self.mode {
            return vec![];
        }
        let out = self.cancel(n);
        self.mode = mode;
        out
    }

    /// The pointer was put somewhere by something else than the fingers (a mouse).
    pub fn pointer_placed(&mut self, p: ViewPoint) {
        self.cursor = p.unit();
        self.cursor_synced = true;
    }

    /// The real place of the Mac's pointer. Taken at rest only: `true` when it was.
    pub fn remote_cursor(&mut self, p: ViewPoint, t: f64) -> bool {
        let rest = matches!(self.phase, Phase::Idle) && self.pending_tap.is_none();
        if !rest || t - self.last_touch_t < REMOTE_SETTLE_S {
            return false;
        }
        self.pointer_placed(p);
        true
    }

    pub fn cancel(&mut self, n: Normalize) -> Vec<Output> {
        let mut out = vec![];
        match std::mem::replace(&mut self.phase, Phase::Idle) {
            Phase::One(o) => {
                if o.dragging {
                    out.push(up(self.cursor, 1));
                }
                if o.pressed {
                    out.push(up(n(o.last), o.clicks));
                }
            }
            Phase::Two(w) if w.kind == TwoKind::Scroll => {
                out.push(scroll(0.0, 0.0, DesktopPhase::Ended));
            }
            _ => {}
        }
        self.pending_tap = None;
        out
    }

    /// Every finger on the glass, in the order they came; empty when the last one lifts.
    pub fn touches(&mut self, points: &[ViewPoint], t: f64, n: Normalize) -> Vec<Output> {
        self.last_touch_t = t;
        let mut out = vec![];
        self.phase = match (std::mem::replace(&mut self.phase, Phase::Idle), points) {
            (Phase::Idle, []) => Phase::Idle,
            (Phase::Idle, [p]) => self.begin_one(*p, t, &mut out),
            (Phase::Idle, _) => {
                self.flush_tap(&mut out);
                Self::begin_two(points, t)
            }
            (Phase::One(o), []) => {
                self.end_one(o, t, n, &mut out);
                Phase::Idle
            }
            (Phase::One(mut o), [p]) => {
                self.move_one(&mut o, *p, t, n, &mut out);
                Phase::One(o)
            }
            (Phase::One(o), _) => {
                // A second finger: the first gesture ends cleanly.
                if o.dragging {
                    out.push(up(self.cursor, 1));
                }
                if o.second {
                    self.flush_tap(&mut out);
                }
                if o.pressed {
                    out.push(up(n(o.last), o.clicks));
                }
                Self::begin_two(points, t)
            }
            (Phase::Two(mut w), [_, _, ..]) => {
                Self::move_two(&mut w, points, &mut out);
                Phase::Two(w)
            }
            (Phase::Two(w), rest) => {
                self.end_two(w, t, n, &mut out);
                if rest.is_empty() {
                    Phase::Idle
                } else {
                    Phase::Draining
                }
            }
            (Phase::Draining, []) => Phase::Idle,
            (Phase::Draining, _) => Phase::Draining,
        };
        out
    }

    pub fn tick(&mut self, t: f64, n: Normalize) -> Vec<Output> {
        let mut out = vec![];
        if self.deadline().is_none_or(|at| t < at) {
            return out;
        }
        match std::mem::replace(&mut self.phase, Phase::Idle) {
            Phase::One(mut o) => {
                self.press(&mut o, n, &mut out);
                self.phase = Phase::One(o);
            }
            _ => self.flush_tap(&mut out),
        }
        out
    }

    fn begin_one(&mut self, p: ViewPoint, t: f64, out: &mut Vec<Output>) -> Phase {
        let mut o = One {
            start: p,
            start_t: t,
            last: p,
            last_t: t,
            moved: false,
            dragging: false,
            second: false,
            pressed: false,
            clicks: 1,
        };
        match self.mode {
            DesktopTouchMode::Trackpad => {
                if !self.cursor_synced {
                    self.cursor_synced = true;
                    out.push(move_to(self.cursor));
                }
                if let Some(tap) = self.pending_tap {
                    if t - tap <= DOUBLE_TAP_S {
                        o.second = true;
                    } else {
                        self.flush_tap(out);
                    }
                }
            }
            DesktopTouchMode::Direct => {
                if let Some((at, place, clicks)) = self.last_up
                    && t - at <= MULTI_CLICK_S
                    && place.distance(p) <= TAP_SLOP * 3.0
                {
                    o.clicks = (clicks + 1).min(3);
                }
            }
        }
        Phase::One(o)
    }

    fn move_one(&mut self, o: &mut One, p: ViewPoint, t: f64, n: Normalize, out: &mut Vec<Output>) {
        o.moved = o.moved || p.distance(o.start) > TAP_SLOP;
        match self.mode {
            DesktopTouchMode::Trackpad if o.moved => {
                if o.second && !o.dragging {
                    self.pending_tap = None;
                    o.dragging = true;
                    out.push(down(self.cursor, 1));
                }
                let (dx, dy) = accelerate(p.x - o.last.x, p.y - o.last.y, t - o.last_t);
                if dx != 0.0 || dy != 0.0 {
                    self.cursor = ViewPoint::new(
                        self.cursor.x + dx / self.display.width.max(1.0),
                        self.cursor.y + dy / self.display.height.max(1.0),
                    )
                    .unit();
                    let buttons = if o.dragging {
                        vec![DesktopButton::Left]
                    } else {
                        vec![]
                    };
                    out.push(Output::Send(DesktopCommand::PointerDelta {
                        dx,
                        dy,
                        buttons,
                    }));
                    out.push(Output::Cursor(self.cursor));
                }
            }
            DesktopTouchMode::Trackpad => {}
            DesktopTouchMode::Direct => {
                if !o.pressed && o.moved {
                    self.press(o, n, out);
                }
                if o.pressed {
                    self.cursor = n(p);
                    out.push(move_to(self.cursor));
                }
            }
        }
        o.last = p;
        o.last_t = t;
    }

    fn end_one(&mut self, mut o: One, t: f64, n: Normalize, out: &mut Vec<Output>) {
        let tap = !o.moved && t - o.start_t <= TAP_MAX_S;
        match self.mode {
            DesktopTouchMode::Trackpad => {
                if o.dragging {
                    out.push(up(self.cursor, 1));
                } else if tap && o.second {
                    self.pending_tap = None;
                    for clicks in [1, 2] {
                        out.extend([down(self.cursor, clicks), up(self.cursor, clicks)]);
                    }
                } else if tap {
                    self.pending_tap = Some(t);
                } else if o.second {
                    // Held without moving after a tap: the tap is still a click.
                    self.flush_tap(out);
                }
            }
            DesktopTouchMode::Direct => {
                if !o.pressed {
                    self.press(&mut o, n, out);
                }
                self.cursor = n(if tap { o.start } else { o.last });
                out.push(up(self.cursor, o.clicks));
                self.last_up = Some((t, o.start, o.clicks));
            }
        }
    }

    /// Direct: the button goes down where the finger came.
    fn press(&mut self, o: &mut One, n: Normalize, out: &mut Vec<Output>) {
        o.pressed = true;
        self.cursor = n(o.start);
        out.extend([move_to(self.cursor), down(self.cursor, o.clicks)]);
    }

    fn flush_tap(&mut self, out: &mut Vec<Output>) {
        if self.pending_tap.take().is_some() {
            out.extend([down(self.cursor, 1), up(self.cursor, 1)]);
        }
    }

    fn begin_two(points: &[ViewPoint], t: f64) -> Phase {
        let (center, spread) = pair(points);
        Phase::Two(Two {
            start_center: center,
            start_spread: spread,
            last_center: center,
            last_spread: spread,
            start_t: t,
            kind: TwoKind::Undecided,
            scroll_began: false,
        })
    }

    fn move_two(w: &mut Two, points: &[ViewPoint], out: &mut Vec<Output>) {
        let (c, d) = pair(points);
        if w.kind == TwoKind::Undecided {
            if (d / w.start_spread - 1.0).abs() > PINCH_RATIO {
                w.kind = TwoKind::Pinch;
            } else if c.distance(w.start_center) > TAP_SLOP {
                w.kind = TwoKind::Scroll;
            }
        }
        let (dx, dy) = (c.x - w.last_center.x, c.y - w.last_center.y);
        match w.kind {
            TwoKind::Pinch => {
                out.push(Output::Zoom {
                    scale: d / w.last_spread,
                    anchor: c,
                });
                if c != w.last_center {
                    out.push(Output::Pan { dx, dy });
                }
            }
            TwoKind::Scroll => {
                let (dx, dy) = (dx * SCROLL_GAIN, dy * SCROLL_GAIN);
                if !w.scroll_began {
                    w.scroll_began = true;
                    out.push(scroll(dx, dy, DesktopPhase::Began));
                } else if dx != 0.0 || dy != 0.0 {
                    out.push(scroll(dx, dy, DesktopPhase::Changed));
                }
            }
            TwoKind::Undecided => {}
        }
        w.last_center = c;
        w.last_spread = d;
    }

    fn end_two(&mut self, w: Two, t: f64, n: Normalize, out: &mut Vec<Output>) {
        match w.kind {
            TwoKind::Scroll => out.push(scroll(0.0, 0.0, DesktopPhase::Ended)),
            TwoKind::Undecided if t - w.start_t <= TAP_MAX_S => {
                if self.mode == DesktopTouchMode::Direct {
                    self.cursor = n(w.start_center);
                    out.push(move_to(self.cursor));
                }
                out.extend(right_click(self.cursor));
            }
            _ => {}
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use DesktopPointerPhase::{Down, Move, Up};

    fn p(x: f64, y: f64) -> ViewPoint {
        ViewPoint::new(x, y)
    }

    /// The machine with the normalize of the Swift tests: a view of 100 by 100.
    struct M(TouchMachine);
    fn percent(q: ViewPoint) -> ViewPoint {
        p(q.x / 100.0, q.y / 100.0)
    }
    impl M {
        fn outputs(&mut self, points: &[ViewPoint], t: f64) -> Vec<Output> {
            self.0.touches(points, t, &percent)
        }
        fn at(&mut self, points: &[ViewPoint], t: f64) -> Vec<DesktopCommand> {
            sends(self.outputs(points, t))
        }
        fn tick(&mut self, t: f64) -> Vec<DesktopCommand> {
            sends(self.0.tick(t, &percent))
        }
    }
    fn sends(out: Vec<Output>) -> Vec<DesktopCommand> {
        out.into_iter()
            .filter_map(|o| match o {
                Output::Send(c) => Some(c),
                _ => None,
            })
            .collect()
    }
    /// Pointer already in the middle, display of 1000 by 500.
    fn trackpad() -> M {
        let mut m = TouchMachine::new(DesktopTouchMode::Trackpad);
        m.cursor_synced = true;
        m.display = ViewSize::new(1000.0, 500.0);
        M(m)
    }
    fn direct() -> M {
        M(TouchMachine::new(DesktopTouchMode::Direct))
    }
    fn ptr(phase: DesktopPointerPhase, x: f64, y: f64, clicks: Option<u32>) -> DesktopCommand {
        button(phase, x, y, clicks, DesktopButton::Left)
    }
    fn button(
        phase: DesktopPointerPhase,
        x: f64,
        y: f64,
        clicks: Option<u32>,
        button: DesktopButton,
    ) -> DesktopCommand {
        DesktopCommand::Pointer {
            phase,
            x,
            y,
            button,
            clicks,
        }
    }
    fn near(a: f64, b: f64) {
        assert!((a - b).abs() < 1e-9, "{a} and {b}");
    }

    #[test]
    fn first_contact_places_the_mac_pointer_on_the_estimate() {
        let mut m = M(TouchMachine::new(DesktopTouchMode::Trackpad));
        assert_eq!(m.at(&[p(10.0, 10.0)], 0.0), [ptr(Move, 0.5, 0.5, None)]);
        assert!(m.0.cursor_synced);
    }

    #[test]
    fn mac_cursor_replaces_the_estimate_only_at_rest() {
        let mut m = M(TouchMachine::new(DesktopTouchMode::Trackpad));
        assert!(m.0.remote_cursor(p(0.2, 0.3), 10.0));
        assert!(m.0.cursor_synced);
        assert_eq!(m.0.cursor, p(0.2, 0.3));
        assert_eq!(m.at(&[p(10.0, 10.0)], 11.0), []);
        assert!(!m.0.remote_cursor(p(0.9, 0.9), 11.1));
        m.at(&[], 11.2);
        assert!(!m.0.remote_cursor(p(0.9, 0.9), 11.3));
        m.tick(12.0);
        assert!(m.0.remote_cursor(p(0.9, 0.9), 12.0));
        assert_eq!(m.0.cursor, p(0.9, 0.9));
    }

    #[test]
    fn tap_clicks_after_the_double_tap_window() {
        let mut m = trackpad();
        assert_eq!(m.at(&[p(50.0, 50.0)], 0.0), []);
        assert_eq!(m.at(&[], 0.08), []);
        near(m.0.deadline().unwrap(), 0.08 + DOUBLE_TAP_S);
        assert_eq!(m.tick(0.2), []);
        assert_eq!(
            m.tick(0.4),
            [ptr(Down, 0.5, 0.5, Some(1)), ptr(Up, 0.5, 0.5, Some(1))]
        );
        assert_eq!(m.0.deadline(), None);
    }

    #[test]
    fn double_tap_double_clicks() {
        let mut m = trackpad();
        m.at(&[p(50.0, 50.0)], 0.0);
        m.at(&[], 0.05);
        m.at(&[p(52.0, 51.0)], 0.15);
        assert_eq!(
            m.at(&[], 0.2),
            [
                ptr(Down, 0.5, 0.5, Some(1)),
                ptr(Up, 0.5, 0.5, Some(1)),
                ptr(Down, 0.5, 0.5, Some(2)),
                ptr(Up, 0.5, 0.5, Some(2)),
            ]
        );
        assert_eq!(m.tick(1.0), []);
    }

    #[test]
    fn one_finger_drag_moves_with_acceleration() {
        let mut m = trackpad();
        m.at(&[p(100.0, 100.0)], 0.0);
        // Under the slop: nothing.
        assert_eq!(m.at(&[p(104.0, 100.0)], 0.05), []);
        // 20 points in 0.2 s: the base gain.
        let slow = m.at(&[p(124.0, 100.0)], 0.25);
        let DesktopCommand::PointerDelta { dx, dy, buttons } = &slow[0] else {
            panic!("no delta")
        };
        near(*dx, 20.0 * BASE_GAIN);
        assert_eq!((*dy, buttons.len()), (0.0, 0));
        near(m.0.cursor.x, 0.5 + 32.0 / 1000.0);
        // 40 points in 0.02 s: more.
        let fast = m.at(&[p(164.0, 100.0)], 0.27);
        assert!(
            matches!(&fast[0], DesktopCommand::PointerDelta { dx, .. } if dx / 40.0 > BASE_GAIN)
        );
        assert_eq!(m.at(&[], 0.3), []);
        assert_eq!(m.0.deadline(), None);
    }

    #[test]
    fn tap_then_drag_holds_the_left_button() {
        let mut m = trackpad();
        m.at(&[p(50.0, 50.0)], 0.0);
        m.at(&[], 0.05);
        m.at(&[p(50.0, 50.0)], 0.15);
        let out = m.at(&[p(80.0, 50.0)], 0.3);
        assert_eq!(out[0], ptr(Down, 0.5, 0.5, Some(1)));
        assert!(
            matches!(&out[1], DesktopCommand::PointerDelta { buttons, .. }
            if buttons == &[DesktopButton::Left])
        );
        let out = m.at(&[], 0.5);
        assert!(matches!(out[..], [DesktopCommand::Pointer { phase: Up, x, .. }] if x > 0.5));
        assert_eq!(m.tick(2.0), []);
    }

    /// Written from `endOne`: a second contact held in place.
    #[test]
    fn a_tap_then_a_still_finger_is_one_click() {
        let mut m = trackpad();
        m.at(&[p(50.0, 50.0)], 0.0);
        m.at(&[], 0.05);
        m.at(&[p(50.0, 50.0)], 0.15);
        assert_eq!(
            m.at(&[], 0.9),
            [ptr(Down, 0.5, 0.5, Some(1)), ptr(Up, 0.5, 0.5, Some(1))]
        );
    }

    #[test]
    fn two_finger_tap_right_clicks() {
        let mut m = trackpad();
        m.at(&[p(40.0, 40.0)], 0.0);
        m.at(&[p(40.0, 40.0), p(90.0, 40.0)], 0.02);
        let right = |phase| button(phase, 0.5, 0.5, Some(1), DesktopButton::Right);
        // Sent when the first finger lifts; nothing for the last one.
        assert_eq!(m.at(&[p(90.0, 40.0)], 0.12), [right(Down), right(Up)]);
        assert_eq!(m.at(&[], 0.14), []);
        let mut m = trackpad();
        m.at(&[p(40.0, 40.0), p(90.0, 40.0)], 0.0);
        assert_eq!(m.at(&[p(90.0, 40.0)], 0.1), [right(Down), right(Up)]);
        assert_eq!(m.at(&[], 0.12), []);
        // Direct: under the fingers, after a move. Held longer: nothing.
        let mut m = direct();
        m.at(&[p(40.0, 40.0), p(60.0, 40.0)], 0.0);
        let out = m.at(&[], 0.1);
        assert_eq!(out[0], ptr(Move, 0.5, 0.4, None));
        assert_eq!(
            out[1],
            button(Down, 0.5, 0.4, Some(1), DesktopButton::Right)
        );
        m.at(&[p(40.0, 40.0), p(60.0, 40.0)], 1.0);
        assert_eq!(m.at(&[], 1.5), []);
    }

    #[test]
    fn two_finger_drag_scrolls_with_phases() {
        let mut m = trackpad();
        let s = |dy, phase| DesktopCommand::Scroll { dx: 0.0, dy, phase };
        m.at(&[p(100.0, 100.0), p(150.0, 100.0)], 0.0);
        assert_eq!(
            m.at(&[p(100.0, 120.0), p(150.0, 120.0)], 0.05),
            [s(20.0 * SCROLL_GAIN, DesktopPhase::Began)]
        );
        assert_eq!(
            m.at(&[p(100.0, 130.0), p(150.0, 130.0)], 0.1),
            [s(10.0 * SCROLL_GAIN, DesktopPhase::Changed)]
        );
        assert_eq!(m.at(&[p(100.0, 130.0), p(150.0, 130.0)], 0.12), []);
        assert_eq!(m.at(&[], 0.15), [s(0.0, DesktopPhase::Ended)]);
    }

    #[test]
    fn pinch_zooms_locally_and_sends_nothing() {
        let mut m = trackpad();
        m.at(&[p(100.0, 100.0), p(200.0, 100.0)], 0.0);
        let out = m.outputs(&[p(80.0, 100.0), p(220.0, 100.0)], 0.05);
        let [Output::Zoom { scale, anchor }] = out[..] else {
            panic!("{out:?}")
        };
        near(scale, 1.4);
        assert_eq!(anchor, p(150.0, 100.0));
        assert_eq!(m.outputs(&[], 0.4), []);
    }

    #[test]
    fn direct_mode_tap_clicks_at_the_finger() {
        let mut m = direct();
        assert_eq!(m.at(&[p(25.0, 75.0)], 0.0), []);
        assert_eq!(
            m.at(&[], 0.05),
            [
                ptr(Move, 0.25, 0.75, None),
                ptr(Down, 0.25, 0.75, Some(1)),
                ptr(Up, 0.25, 0.75, Some(1)),
            ]
        );
        // Again at the same place: a double click. Three is the most.
        for (t, clicks) in [(0.2, 2), (0.4, 3), (0.6, 3)] {
            m.at(&[p(26.0, 75.0)], t);
            assert_eq!(
                m.at(&[], t + 0.05).last(),
                Some(&ptr(Up, 0.26, 0.75, Some(clicks)))
            );
        }
        m.at(&[p(90.0, 75.0)], 0.8);
        assert_eq!(m.at(&[], 0.85).last(), Some(&ptr(Up, 0.9, 0.75, Some(1))));
    }

    #[test]
    fn direct_mode_drag_presses_moves_and_releases() {
        let mut m = direct();
        m.at(&[p(10.0, 10.0)], 0.0);
        assert_eq!(
            m.at(&[p(40.0, 10.0)], 0.1),
            [
                ptr(Move, 0.1, 0.1, None),
                ptr(Down, 0.1, 0.1, Some(1)),
                ptr(Move, 0.4, 0.1, None),
            ]
        );
        assert_eq!(m.at(&[], 0.2), [ptr(Up, 0.4, 0.1, Some(1))]);
    }

    #[test]
    fn direct_mode_long_press_presses_on_tick() {
        let mut m = direct();
        m.at(&[p(50.0, 50.0)], 0.0);
        near(m.0.deadline().unwrap(), HOLD_TO_PRESS_S);
        assert_eq!(m.tick(0.1), []);
        assert_eq!(m.tick(0.3).last(), Some(&ptr(Down, 0.5, 0.5, Some(1))));
        assert_eq!(m.at(&[], 0.5), [ptr(Up, 0.5, 0.5, Some(1))]);
    }

    #[test]
    fn mode_switch_releases_a_held_button() {
        let mut m = trackpad();
        m.at(&[p(50.0, 50.0)], 0.0);
        m.at(&[], 0.05);
        m.at(&[p(50.0, 50.0)], 0.1);
        m.at(&[p(90.0, 50.0)], 0.2);
        let out = sends(m.0.set_mode(DesktopTouchMode::Direct, &percent));
        assert!(matches!(
            out[..],
            [DesktopCommand::Pointer { phase: Up, .. }]
        ));
        assert_eq!(m.0.mode, DesktopTouchMode::Direct);
        assert_eq!(m.0.set_mode(DesktopTouchMode::Direct, &percent), []);
    }

    #[test]
    fn cursor_estimate_stays_inside_the_display() {
        let mut m = trackpad();
        m.at(&[p(0.0, 0.0)], 0.0);
        m.at(&[p(2000.0, 0.0)], 1.0);
        assert_eq!(m.0.cursor.x, 1.0);
    }

    #[test]
    fn acceleration_is_monotonic_and_bounded() {
        let mut last = 0.0;
        for s in (0..=5000).step_by(50) {
            let g = gain(f64::from(s));
            assert!(g >= last && g <= MAX_GAIN);
            last = g;
        }
        assert_eq!(last, MAX_GAIN);
        assert_eq!(gain(f64::NAN), BASE_GAIN);
    }
}
