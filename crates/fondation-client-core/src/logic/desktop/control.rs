//! The input surface over the video (`RemoteDesktopView`, `DesktopInputView`): fingers, mouse,
//! keyboards and local zoom in, commands and the place of the video out.

use std::sync::{Mutex, MutexGuard};

use super::input::{
    DesktopButton, DesktopCommand, DesktopModifier, DesktopPhase, DesktopPointerPhase,
};
use super::keys;
use super::touch::{DesktopTouchMode, Output, TouchMachine};
use super::viewport::Viewport;
use crate::client::lock;
use crate::logic::swift;
use crate::logic::viewer::{ViewPoint, ViewRect, ViewSize};

/// What to do after an event.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct DesktopControlUpdate {
    /// For `DesktopStream::send`, in order.
    pub commands: Vec<DesktopCommand>,
    /// Where to draw the video, in points of the view.
    pub video: ViewRect,
    /// Call `tick` at this time (the clock given to `touches`), even without another event.
    pub tick_at_s: Option<f64>,
    /// Modifiers the key row shows as held.
    pub sticky: Vec<DesktopModifier>,
}

/// Keys of the row above the toolbar that send a key of the Mac.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum DesktopRowKey {
    Escape,
    Tab,
    Left,
    Up,
    Down,
    Right,
}

struct Control {
    machine: TouchMachine,
    view: Viewport,
    display_id: Option<u32>,
    sticky: Vec<DesktopModifier>,
    /// Button held by a mouse.
    mouse: Option<DesktopButton>,
}

fn pointer(
    phase: DesktopPointerPhase,
    p: ViewPoint,
    button: DesktopButton,
    clicks: Option<u32>,
) -> DesktopCommand {
    DesktopCommand::Pointer {
        phase,
        x: p.x,
        y: p.y,
        button,
        clicks,
    }
}

impl Control {
    /// Runs the machine with the present place of the video, and applies its local zoom.
    fn run(
        &mut self,
        f: impl FnOnce(&mut TouchMachine, &dyn Fn(ViewPoint) -> ViewPoint) -> Vec<Output>,
    ) -> Vec<DesktopCommand> {
        let view = self.view;
        let mut commands = vec![];
        for out in f(&mut self.machine, &|p| view.normalize(p)) {
            match out {
                Output::Send(c) => commands.push(c),
                Output::Zoom { scale, anchor } => self.view.zoom_by(scale, anchor),
                Output::Pan { dx, dy } => self.view.pan_by(dx, dy),
                Output::Cursor(n) => self.view.follow(n),
            }
        }
        commands
    }

    /// Press and release, with the sticky modifiers, which then fall.
    fn tap_key(&mut self, code: u16, shift: bool) -> Vec<DesktopCommand> {
        let mut mods = std::mem::take(&mut self.sticky);
        if shift && !mods.contains(&DesktopModifier::Shift) {
            mods.push(DesktopModifier::Shift);
        }
        mods.sort();
        press_and_release(code, &mods)
    }

    fn mouse_to(&mut self, p: ViewPoint) -> ViewPoint {
        let n = self.view.normalize(p);
        self.machine.pointer_placed(n);
        n
    }
}

fn press_and_release(code: u16, mods: &[DesktopModifier]) -> Vec<DesktopCommand> {
    [true, false]
        .map(|down| DesktopCommand::Key {
            code,
            down,
            mods: mods.to_vec(),
        })
        .into()
}

/// One for the life of the screen. Points are those of the view the video is drawn in; times are
/// seconds of a clock that never goes back.
#[derive(uniffi::Object)]
pub struct DesktopControl {
    inner: Mutex<Control>,
}

impl Default for DesktopControl {
    fn default() -> Self {
        Self::new()
    }
}

impl DesktopControl {
    fn answer(c: MutexGuard<'_, Control>, commands: Vec<DesktopCommand>) -> DesktopControlUpdate {
        DesktopControlUpdate {
            commands,
            video: c.view.rect(),
            tick_at_s: c.machine.deadline(),
            sticky: c.sticky.clone(),
        }
    }

    fn act(
        &self,
        f: impl FnOnce(&mut TouchMachine, &dyn Fn(ViewPoint) -> ViewPoint) -> Vec<Output>,
    ) -> DesktopControlUpdate {
        let mut c = lock(&self.inner);
        let commands = c.run(f);
        Self::answer(c, commands)
    }
}

#[uniffi::export]
impl DesktopControl {
    #[uniffi::constructor]
    pub fn new() -> Self {
        DesktopControl {
            inner: Mutex::new(Control {
                machine: TouchMachine::new(DesktopTouchMode::Trackpad),
                view: Viewport::new(ViewSize::default(), ViewSize::default()),
                display_id: None,
                sticky: vec![],
                mouse: None,
            }),
        }
    }

    /// The size of the view, of the video in pixels, and the display shown: call it when one of
    /// them changes. `display`: `DesktopView::current_display`.
    pub fn layout(
        &self,
        container: ViewSize,
        video: Option<ViewSize>,
        display: Option<super::packets::DesktopDisplay>,
        display_id: Option<u32>,
    ) -> DesktopControlUpdate {
        let mut c = lock(&self.inner);
        c.view.container = container;
        c.view.video = video.unwrap_or(container);
        c.view.clamp();
        c.machine.display = display
            .filter(|d| d.width > 0 && d.height > 0)
            .map(|d| ViewSize::new(d.width as f64, d.height as f64))
            .or(video)
            .unwrap_or(ViewSize::new(1440.0, 900.0));
        if c.display_id != display_id {
            c.display_id = display_id;
            c.machine.cursor_synced = false;
        }
        Self::answer(c, vec![])
    }

    /// The gesture under way is dropped: forget the fingers that are down.
    pub fn set_mode(&self, mode: DesktopTouchMode) -> DesktopControlUpdate {
        self.act(|m, n| m.set_mode(mode, n))
    }

    /// Every finger on the glass, in the order they came; empty when the last one lifts.
    pub fn touches(&self, points: Vec<ViewPoint>, at_s: f64) -> DesktopControlUpdate {
        self.act(|m, n| m.touches(&points, at_s, n))
    }

    pub fn tick(&self, at_s: f64) -> DesktopControlUpdate {
        self.act(|m, n| m.tick(at_s, n))
    }

    /// The system took the touches, or the screen closes.
    pub fn cancel(&self) -> DesktopControlUpdate {
        self.act(|m, n| m.cancel(n))
    }

    /// `DesktopObserver::on_cursor`. The zoomed view follows the pointer of the Mac.
    pub fn remote_cursor(&self, cursor: ViewPoint, at_s: f64) -> DesktopControlUpdate {
        self.act(|m, _| {
            let taken = m.mode == DesktopTouchMode::Trackpad && m.remote_cursor(cursor, at_s);
            taken
                .then_some(Output::Cursor(m.cursor))
                .into_iter()
                .collect()
        })
    }

    /// A mouse or a trackpad presses. `taps`: rank of the click, 0 when unknown.
    pub fn mouse_down(&self, at: ViewPoint, right: bool, taps: u32) -> DesktopControlUpdate {
        let mut c = lock(&self.inner);
        let n = c.mouse_to(at);
        let button = if right {
            DesktopButton::Right
        } else {
            DesktopButton::Left
        };
        c.mouse = Some(button);
        let commands = vec![
            pointer(DesktopPointerPhase::Move, n, button, None),
            pointer(DesktopPointerPhase::Down, n, button, Some(taps.clamp(1, 3))),
        ];
        Self::answer(c, commands)
    }

    /// Hover, or a move with the button held.
    pub fn mouse_move(&self, at: ViewPoint) -> DesktopControlUpdate {
        let mut c = lock(&self.inner);
        let n = c.mouse_to(at);
        let button = c.mouse.unwrap_or(DesktopButton::Left);
        Self::answer(c, vec![pointer(DesktopPointerPhase::Move, n, button, None)])
    }

    pub fn mouse_up(&self, at: ViewPoint, taps: u32) -> DesktopControlUpdate {
        let mut c = lock(&self.inner);
        let up = c.mouse.take().map(|button| {
            let n = c.view.normalize(at);
            pointer(DesktopPointerPhase::Up, n, button, Some(taps.clamp(1, 3)))
        });
        Self::answer(c, up.into_iter().collect())
    }

    /// Wheel or two fingers on a trackpad. The deltas count for `Changed` only.
    pub fn wheel(&self, dx: f64, dy: f64, phase: DesktopPhase) -> Vec<DesktopCommand> {
        let still = dx == 0.0 && dy == 0.0;
        match phase {
            DesktopPhase::Changed if still => vec![],
            DesktopPhase::Changed => vec![DesktopCommand::Scroll { dx, dy, phase }],
            _ => vec![DesktopCommand::Scroll {
                dx: 0.0,
                dy: 0.0,
                phase,
            }],
        }
    }

    pub fn row_key(&self, key: DesktopRowKey) -> DesktopControlUpdate {
        let code = match key {
            DesktopRowKey::Escape => keys::ESCAPE,
            DesktopRowKey::Tab => keys::TAB,
            DesktopRowKey::Left => keys::LEFT,
            DesktopRowKey::Up => keys::UP,
            DesktopRowKey::Down => keys::DOWN,
            DesktopRowKey::Right => keys::RIGHT,
        };
        let mut c = lock(&self.inner);
        let commands = c.tap_key(code, false);
        Self::answer(c, commands)
    }

    pub fn toggle_modifier(&self, modifier: DesktopModifier) -> DesktopControlUpdate {
        let mut c = lock(&self.inner);
        match c.sticky.iter().position(|m| *m == modifier) {
            Some(i) => drop(c.sticky.remove(i)),
            None => c.sticky.push(modifier),
        }
        Self::answer(c, vec![])
    }

    /// The software keyboard was hidden: nothing stays held.
    pub fn keyboard_hidden(&self) -> DesktopControlUpdate {
        let mut c = lock(&self.inner);
        c.sticky.clear();
        Self::answer(c, vec![])
    }

    /// Text of the software keyboard. With a held modifier, one character is a shortcut.
    pub fn insert_text(&self, text: String) -> DesktopControlUpdate {
        let mut c = lock(&self.inner);
        let commands = if text == "\n" {
            c.tap_key(keys::RETURN, false)
        } else if let Some((code, shift)) = (!c.sticky.is_empty())
            .then(|| keys::key_for(&text))
            .flatten()
        {
            c.tap_key(code, shift)
        } else {
            vec![DesktopCommand::Text { text }]
        };
        Self::answer(c, commands)
    }

    pub fn delete_backward(&self) -> DesktopControlUpdate {
        let mut c = lock(&self.inner);
        let commands = c.tap_key(keys::DELETE, false);
        Self::answer(c, commands)
    }

    /// A key of a real keyboard, by its USB HID usage. `None`: leave it to the system.
    pub fn hardware_key(
        &self,
        hid_usage: u32,
        mods: Vec<DesktopModifier>,
        down: bool,
    ) -> Option<DesktopCommand> {
        keys::mac_key_code(hid_usage).map(|code| DesktopCommand::Key { code, down, mods })
    }
}

/// "Paste to Mac": the text goes to the clipboard of the Mac, then Command V.
#[uniffi::export]
pub fn desktop_paste(text: String) -> Vec<DesktopCommand> {
    if text.is_empty() {
        return vec![];
    }
    let mut commands = vec![DesktopCommand::Clipboard { text }];
    commands.extend(press_and_release(keys::V, &[DesktopModifier::Cmd]));
    commands
}

/// One line of the text the Mac offers.
#[uniffi::export]
pub fn desktop_clipboard_line(text: String) -> String {
    swift::split_line_feed(swift::trim(&text))
        .collect::<Vec<_>>()
        .join(" ")
}

/// Tests written from `RemoteDesktopView.swift`.
#[cfg(test)]
mod tests {
    use super::*;

    fn p(x: f64, y: f64) -> ViewPoint {
        ViewPoint::new(x, y)
    }
    fn control() -> DesktopControl {
        let c = DesktopControl::new();
        c.layout(
            ViewSize::new(400.0, 250.0),
            Some(ViewSize::new(1600.0, 1000.0)),
            None,
            Some(1),
        );
        c
    }
    fn json(commands: &[DesktopCommand]) -> Vec<String> {
        commands.iter().map(DesktopCommand::json).collect()
    }

    #[test]
    fn sticky_modifiers_fall_after_one_key() {
        let c = control();
        c.toggle_modifier(DesktopModifier::Shift);
        let held = c.toggle_modifier(DesktopModifier::Cmd).sticky;
        assert_eq!(held, [DesktopModifier::Shift, DesktopModifier::Cmd]);
        c.toggle_modifier(DesktopModifier::Shift);
        let u = c.insert_text("C".into());
        assert_eq!(
            json(&u.commands),
            [
                r#"{"code":8,"down":true,"mods":["cmd","shift"],"type":"key"}"#,
                r#"{"code":8,"down":false,"mods":["cmd","shift"],"type":"key"}"#,
            ]
        );
        assert!(u.sticky.is_empty());
        let text = |t: &str| json(&c.insert_text(t.into()).commands);
        assert_eq!(text("C"), [r#"{"text":"C","type":"text"}"#]);
        assert_eq!(text("\n").len(), 2);
        // Held, but no key writes it: plain text, and the modifier stays.
        c.toggle_modifier(DesktopModifier::Cmd);
        assert_eq!(text("é"), [r#"{"text":"é","type":"text"}"#]);
        assert_eq!(c.keyboard_hidden().sticky, []);
        assert!(json(&c.delete_backward().commands)[0].contains(r#""code":51"#));
        assert!(json(&c.row_key(DesktopRowKey::Up).commands)[1].contains(r#""code":126"#));
    }

    #[test]
    fn hardware_keys_and_paste() {
        let c = control();
        assert_eq!(
            c.hardware_key(0x06, vec![DesktopModifier::Cmd], true),
            Some(DesktopCommand::Key {
                code: 8,
                down: true,
                mods: vec![DesktopModifier::Cmd]
            })
        );
        assert_eq!(c.hardware_key(0x01, vec![], true), None);
        assert_eq!(
            json(&desktop_paste("a".into())),
            [
                r#"{"text":"a","type":"clipboard"}"#,
                r#"{"code":9,"down":true,"mods":["cmd"],"type":"key"}"#,
                r#"{"code":9,"down":false,"mods":["cmd"],"type":"key"}"#,
            ]
        );
        assert_eq!(desktop_paste(String::new()), []);
        assert_eq!(desktop_clipboard_line(" a\nb \n".into()), "a b");
    }

    #[test]
    fn a_mouse_moves_presses_and_releases() {
        let c = control();
        let at = p(200.0, 125.0);
        assert_eq!(
            json(&c.mouse_move(at).commands),
            [r#"{"button":"left","phase":"move","type":"pointer","x":0.5,"y":0.5}"#]
        );
        let u = c.mouse_down(at, true, 7);
        assert_eq!(
            json(&u.commands),
            [
                r#"{"button":"right","phase":"move","type":"pointer","x":0.5,"y":0.5}"#,
                r#"{"button":"right","clicks":3,"phase":"down","type":"pointer","x":0.5,"y":0.5}"#,
            ]
        );
        assert!(json(&c.mouse_move(at).commands)[0].contains("right"));
        assert!(json(&c.mouse_up(at, 0).commands)[0].contains(r#""clicks":1"#));
        assert_eq!(c.mouse_up(at, 0).commands, []);
        // The place is known: the next finger does not move the pointer.
        assert_eq!(c.touches(vec![at], 1.0).commands, []);
        assert_eq!(c.wheel(0.0, 0.0, DesktopPhase::Changed), []);
        assert_eq!(c.wheel(3.0, 0.0, DesktopPhase::Changed).len(), 1);
        assert_eq!(
            json(&c.wheel(3.0, 4.0, DesktopPhase::Ended)),
            [r#"{"dx":0,"dy":0,"phase":"ended","type":"scroll"}"#]
        );
    }

    #[test]
    fn a_pinch_moves_the_video_and_the_cursor_pulls_it() {
        let c = control();
        c.mouse_move(p(200.0, 125.0));
        c.touches(vec![p(150.0, 125.0), p(250.0, 125.0)], 0.0);
        let u = c.touches(vec![p(100.0, 125.0), p(300.0, 125.0)], 0.1);
        assert_eq!(u.commands, []);
        assert_eq!((u.video.width, u.video.x), (800.0, -200.0));
        c.touches(vec![], 0.2);
        // The pointer of the Mac goes to the right edge.
        let u = c.remote_cursor(p(1.0, 0.5), 5.0);
        assert_eq!(u.video.x, -400.0);
        // In direct mode the view does not follow it.
        c.set_mode(DesktopTouchMode::Direct);
        assert_eq!(c.remote_cursor(p(0.0, 0.5), 9.0).video.x, -400.0);
    }

    #[test]
    fn another_display_places_the_pointer_again() {
        let c = control();
        c.touches(vec![p(1.0, 1.0)], 0.0);
        c.cancel();
        let size = ViewSize::new(400.0, 250.0);
        c.layout(size, None, None, Some(1));
        assert_eq!(c.touches(vec![p(1.0, 1.0)], 1.0).commands, []);
        c.cancel();
        c.layout(size, None, None, Some(2));
        assert_eq!(c.touches(vec![p(1.0, 1.0)], 2.0).commands.len(), 1);
    }
}
