//! The rules of the stream: messages, reconnection, control, and what a gesture sends.

use serde_json::{Map, Value, json};

use super::control::{PreviewController, drive};
use super::stream::*;
use crate::logic::fields::Fields;
use crate::logic::markdown::url_host;
use crate::logic::swift;
use crate::logic::viewer::{Effect, Input, ViewPoint, ViewSize, Viewer, json_number};
use crate::request::QueryItem;

const NO_BROWSER: &str = "The server's browser cannot start.";
const DRAW_MS: i64 = 8_000;
const PANE_MS: i64 = 120;
const COAST_MS: i64 = 16;
const COAST_FROM: f64 = 200.0;
const COAST_UNTIL: f64 = 40.0;
const COAST_SLOWS: f64 = 0.94;

#[derive(Debug, Clone, PartialEq)]
pub(crate) enum Out {
    View(Box<PreviewView>),
    Frame(Vec<u8>),
}

pub(crate) type Effects = Vec<Effect<Out>>;

struct Pane {
    size: ViewSize,
    scale: f64,
    /// Sent once the size rests.
    due: Option<i64>,
}

/// The page goes on after a flick.
struct Coast {
    from: ViewPoint,
    pane: ViewSize,
    velocity: ViewPoint,
    at: i64,
}

/// A finger that scrolls the page.
struct Pan {
    start: ViewPoint,
    pane: ViewSize,
    pending: ViewPoint,
    last: ViewPoint,
}

pub(crate) struct Session {
    options: PreviewOptions,
    max: (u32, u32),
    pub view: PreviewView,
    running: bool,
    open: bool,
    has_frame: bool,
    failures: u32,
    retry_at: Option<i64>,
    /// `Some(None)`: over. Watched once in the life of the view.
    draw_by: Option<Option<i64>>,
    pane: Option<Pane>,
    after_control: Vec<Value>,
    pan: Option<Pan>,
    coast: Option<Coast>,
}

fn is_image(data: &[u8]) -> bool {
    data.starts_with(&[0xFF, 0xD8]) || data.starts_with(b"\x89PNG")
}

fn item(name: &str, value: impl ToString) -> QueryItem {
    QueryItem {
        name: name.into(),
        value: value.to_string(),
    }
}

impl Session {
    pub fn new(options: PreviewOptions) -> Self {
        Session {
            view: PreviewView {
                status: PreviewStatus::Connecting,
                viewport: ViewSize::new(1280.0, 800.0),
                can_operate: false,
                controller: None,
                generation: 0,
                drive: drive(None, false),
                dialog: None,
                file_chooser: None,
                select_menu: None,
                download: None,
                host_setup_command: None,
                not_drawing: false,
                keyboard: false,
                gone: false,
            },
            options,
            max: (1, 1),
            running: false,
            open: false,
            has_frame: false,
            failures: 0,
            retry_at: None,
            draw_by: None,
            pane: None,
            after_control: vec![],
            pan: None,
            coast: None,
        }
    }

    pub fn change(&mut self, f: impl FnOnce(&mut Self, &mut Effects)) -> Effects {
        let before = self.view.clone();
        let mut effects = vec![];
        f(self, &mut effects);
        self.view.drive = drive(self.view.controller, self.view.can_operate);
        if self.view != before {
            effects.push(Effect::Show(Out::View(Box::new(self.view.clone()))));
        }
        effects
    }

    pub fn start(&mut self, max_width: u32, max_height: u32) -> Effects {
        self.max = (max_width.max(1), max_height.max(1));
        self.running = true;
        self.connect()
    }

    fn connect(&mut self) -> Effects {
        self.open = false;
        self.retry_at = None;
        vec![Effect::Open {
            path: "/api/preview-stream/ws".into(),
            query: vec![
                item("threadId", &self.options.thread_id),
                item("tabId", &self.options.tab_id),
                item("maxWidth", self.max.0),
                item("maxHeight", self.max.1),
                item("viewer", &self.options.viewer_id),
            ],
        }]
    }

    pub fn stop(&mut self) -> Effects {
        self.running = false;
        self.open = false;
        self.retry_at = None;
        self.coast = None;
        vec![Effect::Close]
    }

    /// The tab takes the size of the pane, in device pixels.
    pub fn fit_pane(&mut self, size: ViewSize, scale: f64, now: i64) {
        if size.width < 64.0 || size.height < 64.0 {
            return;
        }
        let size = ViewSize::new(size.width.floor(), size.height.floor());
        if self
            .pane
            .as_ref()
            .is_some_and(|p| p.size == size && p.scale == scale)
        {
            return;
        }
        self.pane = Some(Pane {
            size,
            scale,
            due: Some(now + PANE_MS),
        });
    }

    fn send_pane(&mut self, effects: &mut Effects) {
        if let Some(p) = &mut self.pane {
            p.due = None;
            let body = json!({"type": "viewerSize", "width": p.size.width as i64,
                "height": p.size.height as i64, "deviceScaleFactor": json_number(p.scale)});
            effects.push(Effect::Send(body.to_string()));
        }
    }

    pub fn has_control(&self) -> bool {
        self.view.can_operate && self.view.controller == Some(PreviewController::You)
    }

    /// The page gets input only while the user has control.
    pub fn send(&self, body: Value, effects: &mut Effects) {
        let take = body["type"] == "takeControl";
        if self.open && (self.has_control() || (take && self.view.can_operate)) {
            effects.push(Effect::Send(body.to_string()));
        }
    }

    /// Something that needs control: taken first when it is free or the agent's.
    pub fn operate(&mut self, body: Value, effects: &mut Effects) {
        if self.has_control() {
            self.send(body, effects);
        } else if self.view.can_operate
            && self.view.controller != Some(PreviewController::AnotherViewer)
        {
            self.after_control.push(body);
            self.send(json!({"type": "takeControl"}), effects);
        }
    }

    /// CSS point of the page under a point of the pane, where the page is fitted and centered.
    fn page_point(&self, p: ViewPoint, pane: ViewSize) -> Option<ViewPoint> {
        let page = self.view.viewport;
        if page.is_empty() || pane.is_empty() {
            return None;
        }
        let scale = (pane.width / page.width).min(pane.height / page.height);
        let x = (p.x - (pane.width - page.width * scale) / 2.0) / scale;
        let y = (p.y - (pane.height - page.height * scale) / 2.0) / scale;
        (x >= 0.0 && y >= 0.0 && x <= page.width && y <= page.height)
            .then_some(ViewPoint::new(x, y))
    }

    pub fn tap(&self, at: ViewPoint, pane: ViewSize, effects: &mut Effects) {
        let Some(p) = self.page_point(at, pane) else {
            return;
        };
        let (x, y) = (json_number(p.x), json_number(p.y));
        for (action, buttons) in [("down", 1), ("up", 0)] {
            self.send(
                json!({"type": "mouse", "action": action, "x": x, "y": y, "button": "left",
                    "buttons": buttons, "clickCount": 1, "modifiers": 0}),
                effects,
            );
        }
        self.send(json!({"type": "probe", "x": x, "y": y}), effects);
    }

    fn wheel(&self, at: ViewPoint, dx: f64, dy: f64, effects: &mut Effects) {
        let n = json_number;
        self.send(
            json!({"type": "wheel", "x": n(at.x), "y": n(at.y), "deltaX": n(dx), "deltaY": n(dy),
                "modifiers": 0}),
            effects,
        );
    }

    /// Moves of the pane's points to moves of the page: the page follows the finger.
    fn scroll(&self, from: ViewPoint, pane: ViewSize, dx: f64, dy: f64, effects: &mut Effects) {
        if let Some(p) = self.page_point(from, pane) {
            let page = self.view.viewport;
            let k = 1.0 / (pane.width / page.width).min(pane.height / page.height);
            self.wheel(p, dx * k, dy * k, effects);
        }
    }

    pub fn mouse_drag(
        &mut self,
        start: ViewPoint,
        moved: ViewPoint,
        pane: ViewSize,
        ended: bool,
        effects: &mut Effects,
    ) {
        let far = ViewPoint::default().distance(moved);
        let last = self.pan.as_ref().map_or(ViewPoint::default(), |p| p.last);
        let (dx, dy) = (moved.x - last.x, moved.y - last.y);
        let step = dx.abs() + dy.abs();
        if ended {
            self.pan = None;
        }
        if !self.has_control() {
            return;
        }
        if ended && far < 6.0 {
            self.tap(
                ViewPoint::new(start.x + moved.x, start.y + moved.y),
                pane,
                effects,
            );
            return;
        }
        if (!ended && (far < 6.0 || step <= 4.0)) || (ended && step <= 0.5) {
            return;
        }
        if let Some(p) = self.page_point(start, pane) {
            if !ended {
                self.pan = Some(Pan {
                    start,
                    pane,
                    pending: ViewPoint::default(),
                    last: moved,
                });
            }
            self.wheel(p, -dx * 2.0, -dy * 2.0, effects);
        }
    }

    pub fn finger_pan(&mut self, event: PreviewPan, now: i64, effects: &mut Effects) {
        if !self.has_control() {
            self.pan = None;
            return;
        }
        match event {
            PreviewPan::Began { at, pane } => {
                self.coast = None;
                self.pan = Some(Pan {
                    start: at,
                    pane,
                    pending: ViewPoint::default(),
                    last: ViewPoint::default(),
                });
            }
            PreviewPan::Moved { translation } => {
                if let Some(p) = &mut self.pan {
                    p.pending.x += translation.x - p.last.x;
                    p.pending.y += translation.y - p.last.y;
                    p.last = translation;
                    if p.pending.x.abs() + p.pending.y.abs() >= 2.0 {
                        self.flush_pan(effects);
                    }
                }
            }
            PreviewPan::Ended { velocity } => {
                self.flush_pan(effects);
                if let Some(p) = self.pan.take()
                    && velocity.distance(ViewPoint::default()) > COAST_FROM
                {
                    self.coast = Some(Coast {
                        from: p.start,
                        pane: p.pane,
                        velocity,
                        at: now + COAST_MS,
                    });
                }
            }
            PreviewPan::Canceled => self.pan = None,
        }
    }

    fn flush_pan(&mut self, effects: &mut Effects) {
        let Some(p) = &mut self.pan else { return };
        let moved = std::mem::take(&mut p.pending);
        let (start, pane) = (p.start, p.pane);
        if moved != ViewPoint::default() {
            self.scroll(start, pane, -moved.x, -moved.y, effects);
        }
    }

    fn coast(&mut self, now: i64, effects: &mut Effects) {
        let Some(c) = self.coast.take_if(|c| now >= c.at) else {
            return;
        };
        if !self.has_control() {
            return;
        }
        let v = c.velocity;
        self.scroll(c.from, c.pane, -v.x * 0.016, -v.y * 0.016, effects);
        let velocity = ViewPoint::new(v.x * COAST_SLOWS, v.y * COAST_SLOWS);
        if velocity.distance(ViewPoint::default()) > COAST_UNTIL {
            self.coast = Some(Coast {
                velocity,
                // A late timer does not bunch the steps.
                at: now + COAST_MS,
                ..c
            });
        }
    }

    fn key(&self, key: &str, code: u32, effects: &mut Effects) {
        for action in ["down", "up"] {
            let mut body = json!({"type": "key", "action": action, "key": key, "code": key,
                "keyCode": code, "modifiers": 0});
            if key == "Enter" && action == "down" {
                body["text"] = "\r".into();
            }
            self.send(body, effects);
        }
    }

    /// A key of a real keyboard that types no text.
    pub fn press(
        &self,
        key: &str,
        code: &str,
        key_code: u32,
        modifiers: u32,
        effects: &mut Effects,
    ) {
        for action in ["down", "up"] {
            self.send(
                json!({"type": "key", "action": action, "key": key, "code": code,
                    "keyCode": key_code, "modifiers": modifiers}),
                effects,
            );
        }
    }

    pub fn enter(&self, effects: &mut Effects) {
        self.key("Enter", 13, effects);
    }

    /// True: empty the hidden field.
    pub fn typed(&self, old: &str, new: &str, effects: &mut Effects) -> bool {
        if !self.has_control() {
            return true;
        }
        let (before, after) = (swift::count(old), swift::count(new));
        if after > before && new.starts_with(old) {
            self.send(json!({"type": "text", "text": new[old.len()..]}), effects);
        }
        for _ in after..before {
            self.key("Backspace", 8, effects);
        }
        after > 200
    }

    pub fn answer_dialog(&self, answer: PreviewDialogAnswer, effects: &mut Effects) {
        let mut o = Map::new();
        o.insert("type".into(), "dialog".into());
        o.insert("accept".into(), answer.accept.into());
        let kind = self.view.dialog.as_ref().map(|d| d.kind);
        let auth = kind == Some(PreviewDialogKind::Auth);
        let mut put = |key: &str, v: Option<String>| {
            if let Some(v) = v {
                o.insert(key.into(), v.into());
            }
        };
        let accept = answer.accept;
        let prompt = kind == Some(PreviewDialogKind::Prompt);
        put(
            "promptText",
            (accept && prompt).then(|| answer.text.clone()),
        );
        put(
            "authChallengeId",
            self.view
                .dialog
                .as_ref()
                .and_then(|d| d.auth_challenge_id.clone()),
        );
        put("username", (accept && auth).then_some(answer.text));
        put("password", (accept && auth).then_some(answer.password));
        self.send(Value::Object(o), effects);
    }

    pub fn answer_select(&mut self, index: u32, effects: &mut Effects) {
        if let Some(menu) = self.view.select_menu.take() {
            self.send(
                json!({"type": "selectMenu", "id": menu.id, "index": index}),
                effects,
            );
        }
    }

    fn told(&mut self, text: &str, now: i64, effects: &mut Effects) {
        let Some(o) = swift::json_object(text) else {
            return;
        };
        let f = Fields(&o);
        match f.text("type").as_deref() {
            Some("viewport") => {
                if let (Some(w), Some(h)) = (f.number("width"), f.number("height")) {
                    self.view.viewport = ViewSize::new(w, h);
                }
            }
            Some("control") => self.control(f, now, effects),
            Some("unavailable") => {
                let message = f.text("message").unwrap_or(NO_BROWSER.into());
                if let Some((_, command)) = message.split_once("then try again: ") {
                    self.view.host_setup_command = Some(command.into());
                }
                self.fail(message);
            }
            Some("hostSetup") => self.view.host_setup_command = f.text("command"),
            Some("fileChooser") => {
                if let Some(id) = f.text("id") {
                    let multiple = f.flag("multiple").unwrap_or(false);
                    self.view.file_chooser = Some(PreviewFileChooser {
                        id,
                        multiple,
                        accept: f.text("accept").unwrap_or_default(),
                        title: if multiple {
                            "The page asks for files."
                        } else {
                            "The page asks for a file."
                        }
                        .into(),
                        button: if multiple {
                            "Choose files"
                        } else {
                            "Choose file"
                        }
                        .into(),
                    });
                }
            }
            Some("fileChooserClosed") => self.view.file_chooser = None,
            Some("selectMenu") => {
                let options = f.list("options", |f| {
                    Some(PreviewSelectOption {
                        label: f.text("label").unwrap_or_default(),
                        disabled: f.flag("disabled").unwrap_or(false),
                    })
                });
                if let (Some(id), Some(options)) = (f.text("id"), options) {
                    self.view.select_menu = Some(PreviewSelectMenu {
                        id,
                        options,
                        selected_index: f.int("selectedIndex").and_then(|i| i.try_into().ok()),
                    });
                }
            }
            Some("selectMenuClosed") => self.view.select_menu = None,
            Some("download") => {
                if let (Some(id), Some(name)) = (f.text("id"), f.text("fileName")) {
                    let url = f.text("url").unwrap_or_default();
                    self.view.download = Some(PreviewDownload {
                        path: "/api/preview-stream/download".into(),
                        query: vec![
                            item("threadId", &self.options.thread_id),
                            item("tabId", &self.options.tab_id),
                            item("id", id),
                        ],
                        host: url_host(&url).filter(|h| !h.is_empty()).map(Into::into),
                        file_name: name,
                    });
                }
            }
            Some("probe") => {
                // The keyboard opens on a field that takes text.
                let editable = f.flag("editable").unwrap_or(false);
                self.view.keyboard = editable && self.has_control();
            }
            _ => {}
        }
    }

    fn control(&mut self, f: Fields, now: i64, effects: &mut Effects) {
        if self.draw_by.is_none() && !self.has_frame {
            self.draw_by = Some(Some(now + DRAW_MS));
        }
        self.view.can_operate = f.flag("canOperate").unwrap_or(false);
        self.view.controller = Some(match f.text("controller").as_deref() {
            Some("you") => PreviewController::You,
            Some("agent") => PreviewController::Agent,
            Some("another-viewer") => PreviewController::AnotherViewer,
            _ => PreviewController::Unclaimed,
        });
        self.view.generation = f.int("generation").unwrap_or(0);
        self.view.dialog = f.object("dialog").and_then(|d| {
            let kind = match d.text("type")?.as_str() {
                "auth" => PreviewDialogKind::Auth,
                "prompt" => PreviewDialogKind::Prompt,
                _ => PreviewDialogKind::Message,
            };
            let message = d.text("message").filter(|m| !m.is_empty());
            Some(PreviewDialog {
                kind,
                message: message.unwrap_or_else(|| {
                    if kind == PreviewDialogKind::Auth {
                        "Sign in".into()
                    } else {
                        "The page shows a dialog.".into()
                    }
                }),
                default_text: d.text("defaultValue").unwrap_or_default(),
                auth_challenge_id: d.text("authChallengeId"),
            })
        });
        if self.view.controller != Some(PreviewController::You) {
            self.view.select_menu = None;
            self.view.keyboard = false;
            self.coast = None;
        } else {
            for body in std::mem::take(&mut self.after_control) {
                self.send(body, effects);
            }
        }
    }

    fn fail(&mut self, message: String) {
        self.view.status = PreviewStatus::Failed { message };
    }

    fn closed(&mut self, code: Option<u16>, reason: String, now: i64) {
        self.open = false;
        self.coast = None;
        self.pan = None;
        self.view.controller = None;
        self.view.can_operate = false;
        self.view.dialog = None;
        self.view.keyboard = false;
        self.view.file_chooser = None;
        self.view.select_menu = None;
        match code {
            Some(4404) => {
                self.view.gone = true;
                self.fail("This browser tab was closed.".into());
            }
            Some(4500 | 4503) => {
                if !matches!(self.view.status, PreviewStatus::Failed { .. }) {
                    self.fail(if reason.is_empty() {
                        NO_BROWSER.into()
                    } else {
                        reason
                    });
                }
            }
            _ => {
                self.view.status = PreviewStatus::Connecting;
                let delay = (500_i64 << self.failures.min(5)).min(10_000);
                self.failures += 1;
                self.retry_at = Some(now + delay);
            }
        }
    }
}

impl Viewer for Session {
    type Out = Out;

    fn input(&mut self, input: Input, now: i64) -> Effects {
        if !self.running {
            return vec![];
        }
        self.change(|s, e| match input {
            Input::Opened => {
                s.open = true;
                s.send_pane(e);
            }
            Input::Text(text) => s.told(&text, now, e),
            Input::Binary(data) => {
                s.failures = 0;
                e.push(Effect::Send(r#"{"type":"ack"}"#.into()));
                if is_image(&data) {
                    s.has_frame = true;
                    s.view.not_drawing = false;
                    s.view.status = PreviewStatus::Streaming;
                    e.push(Effect::Show(Out::Frame(data)));
                }
            }
            Input::Closed { code, reason } => s.closed(code, reason, now),
            Input::Tick => {
                if s.retry_at.is_some_and(|at| now >= at) {
                    e.extend(s.connect());
                }
                if let Some(Some(at)) = s.draw_by
                    && now >= at
                {
                    s.draw_by = Some(None);
                    s.view.not_drawing = !s.has_frame && s.view.controller.is_some();
                }
                let due = s.pane.as_ref().and_then(|p| p.due);
                if due.is_some_and(|at| now >= at) {
                    if s.open {
                        s.send_pane(e);
                    } else if let Some(p) = &mut s.pane {
                        // Said when the socket opens.
                        p.due = None;
                    }
                }
                s.coast(now, e);
            }
        })
    }

    fn deadline(&self) -> Option<i64> {
        if !self.running {
            return None;
        }
        [
            self.retry_at,
            self.draw_by.flatten(),
            self.pane.as_ref().and_then(|p| p.due),
            self.coast.as_ref().map(|c| c.at),
        ]
        .into_iter()
        .flatten()
        .min()
    }
}

/// Written from `PreviewStream.swift` and `PreviewStreamMobile.swift`: they have no Swift tests.
#[cfg(test)]
mod tests {
    use super::*;

    const PANE: ViewSize = ViewSize {
        width: 640.0,
        height: 500.0,
    };
    fn p(x: f64, y: f64) -> ViewPoint {
        ViewPoint::new(x, y)
    }
    fn started() -> Session {
        let mut s = Session::new(PreviewOptions {
            thread_id: "thr".into(),
            tab_id: "tab".into(),
            viewer_id: "android:1".into(),
        });
        s.start(800, 0);
        s
    }
    fn text(s: &mut Session, v: Value, now: i64) -> Effects {
        s.input(Input::Text(v.to_string()), now)
    }
    fn control(who: &str) -> Value {
        json!({"type": "control", "canOperate": true, "controller": who})
    }
    fn driving() -> Session {
        let mut s = started();
        s.input(Input::Opened, 0);
        text(&mut s, control("you"), 0);
        s
    }
    fn closed(code: u16) -> Input {
        Input::Closed {
            code: Some(code),
            reason: String::new(),
        }
    }
    fn sent(e: &Effects) -> Vec<&str> {
        e.iter()
            .filter_map(|e| match e {
                Effect::Send(s) => Some(s.as_str()),
                _ => None,
            })
            .collect()
    }
    fn opens(e: &Effects) -> bool {
        e.iter().any(|e| matches!(e, Effect::Open { .. }))
    }
    fn with(s: &mut Session, f: impl FnOnce(&mut Session, &mut Effects)) -> Vec<String> {
        let e = s.change(f);
        sent(&e).into_iter().map(Into::into).collect()
    }
    fn failure(s: &Session) -> &str {
        match &s.view.status {
            PreviewStatus::Failed { message } => message,
            other => panic!("{other:?}"),
        }
    }
    fn jpeg() -> Input {
        Input::Binary(vec![0xFF, 0xD8, 1])
    }

    #[test]
    fn frames_are_acknowledged_and_show() {
        let mut s = started();
        s.input(Input::Opened, 0);
        let e = s.input(jpeg(), 0);
        assert_eq!(sent(&e), [r#"{"type":"ack"}"#]);
        assert_eq!(s.view.status, PreviewStatus::Streaming);
        // Damaged: acknowledged, not shown.
        let e = s.input(Input::Binary(vec![]), 0);
        assert_eq!(e.len(), 1);
    }

    #[test]
    fn reconnects_slower_and_slower_until_a_frame() {
        let mut s = started();
        let mut now = 0;
        for delay in [500, 1000, 2000, 4000, 8000, 10_000, 10_000] {
            s.input(closed(1006), now);
            assert_eq!(s.deadline(), Some(now + delay));
            assert!(!opens(&s.input(Input::Tick, now + delay - 1)));
            now += delay;
            assert!(opens(&s.input(Input::Tick, now)));
        }
        s.input(jpeg(), now);
        s.input(closed(1006), now);
        assert_eq!(s.deadline(), Some(now + 500));
        assert_eq!(s.view.status, PreviewStatus::Connecting);
    }

    #[test]
    fn a_closed_tab_and_a_missing_browser_do_not_reconnect() {
        let mut s = started();
        s.input(closed(4404), 0);
        assert_eq!(failure(&s), "This browser tab was closed.");
        assert!(s.view.gone && s.deadline().is_none());
        let mut s = started();
        s.input(closed(4500), 0);
        assert_eq!(failure(&s), NO_BROWSER);
        let mut s = started();
        text(
            &mut s,
            json!({"type": "unavailable", "message": "No Chrome. Install it, then try again: npx x"}),
            0,
        );
        s.input(closed(4503), 0);
        assert!(
            failure(&s).starts_with("No Chrome."),
            "the first reason stays"
        );
        assert_eq!(s.view.host_setup_command.as_deref(), Some("npx x"));
    }

    #[test]
    fn a_page_that_is_not_drawn_is_told_after_eight_seconds() {
        let mut s = started();
        s.input(Input::Opened, 0);
        text(&mut s, control("agent"), 1_000);
        s.input(Input::Tick, 9_000);
        assert!(s.view.not_drawing);
        s.input(jpeg(), 9_500);
        assert!(!s.view.not_drawing && s.deadline().is_none());
    }

    #[test]
    fn the_pane_is_sent_once_it_rests_and_at_each_connection() {
        let mut s = started();
        s.fit_pane(ViewSize::new(63.0, 500.0), 2.0, 0);
        assert!(s.pane.is_none());
        s.fit_pane(ViewSize::new(640.7, 500.0), 2.0, 0);
        let size = r#"{"deviceScaleFactor":2,"height":500,"type":"viewerSize","width":640}"#;
        assert_eq!(sent(&s.input(Input::Opened, 0)), [size]);
        s.fit_pane(ViewSize::new(640.2, 500.0), 2.0, 10);
        assert_eq!(s.deadline(), None, "the same size");
        s.fit_pane(ViewSize::new(700.0, 500.0), 2.0, 10);
        s.fit_pane(ViewSize::new(710.0, 500.0), 2.0, 50);
        assert_eq!(sent(&s.input(Input::Tick, 130)).len(), 0);
        assert!(sent(&s.input(Input::Tick, 170))[0].contains("710"));
        s.input(closed(1006), 200);
        assert!(sent(&s.input(Input::Opened, 900))[0].contains("710"));
    }

    #[test]
    fn input_needs_control_and_actions_take_it() {
        let mut s = started();
        s.input(Input::Opened, 0);
        let go = json!({"type": "navigate", "url": "https://a.b"});
        let g = go.clone();
        assert!(
            with(&mut s, |s, e| s.operate(g, e)).is_empty(),
            "no control yet"
        );
        text(&mut s, control("agent"), 0);
        assert!(with(&mut s, |s, e| s.tap(p(1.0, 60.0), PANE, e)).is_empty());
        let g = go.clone();
        assert_eq!(
            with(&mut s, |s, e| s.operate(g, e)),
            [r#"{"type":"takeControl"}"#]
        );
        let e = text(&mut s, control("you"), 0);
        assert_eq!(sent(&e), [go.to_string()]);
        assert_eq!(sent(&text(&mut s, control("you"), 0)).len(), 0, "sent once");
        text(&mut s, control("another-viewer"), 0);
        assert!(with(&mut s, |s, e| s.operate(go, e)).is_empty());
    }

    #[test]
    fn taps_go_to_the_point_of_the_page() {
        // 1280 by 800 in 640 by 500: half size, 50 points above.
        let mut s = driving();
        let out = with(&mut s, |s, e| s.tap(p(100.0, 150.0), PANE, e));
        assert_eq!(
            out[0],
            r#"{"action":"down","button":"left","buttons":1,"clickCount":1,"modifiers":0,"type":"mouse","x":200,"y":200}"#
        );
        assert!(out[1].contains(r#""action":"up""#) && out[1].contains(r#""buttons":0"#));
        assert_eq!(out[2], r#"{"type":"probe","x":200,"y":200}"#);
        assert!(
            with(&mut s, |s, e| s.tap(p(100.0, 20.0), PANE, e)).is_empty(),
            "above"
        );
        text(&mut s, json!({"type": "probe", "editable": true}), 0);
        assert!(s.view.keyboard);
        text(&mut s, control("agent"), 0);
        assert!(!s.view.keyboard);
    }

    #[test]
    fn a_mouse_drag_scrolls_twice_its_move() {
        let mut s = driving();
        let at = p(100.0, 150.0);
        let mut drag = |x, y, ended| with(&mut s, |s, e| s.mouse_drag(at, p(x, y), PANE, ended, e));
        assert!(drag(0.0, 5.0, false).is_empty());
        assert_eq!(
            drag(0.0, 10.0, false),
            [r#"{"deltaX":0,"deltaY":-20,"modifiers":0,"type":"wheel","x":200,"y":200}"#]
        );
        assert!(drag(0.0, 13.0, false).is_empty(), "too small a step");
        assert!(
            drag(0.0, 13.0, true)[0].contains(r#""deltaY":-6"#),
            "the rest"
        );
        assert_eq!(drag(2.0, 0.0, true).len(), 3, "a click");
    }

    #[test]
    fn a_finger_scrolls_the_page_and_a_flick_goes_on() {
        let mut s = driving();
        let mut pan = |event, now| with(&mut s, |s, e| s.finger_pan(event, now, e));
        let at = p(100.0, 150.0);
        pan(PreviewPan::Began { at, pane: PANE }, 0);
        let moved = |x, y| PreviewPan::Moved {
            translation: p(x, y),
        };
        assert!(pan(moved(0.0, -1.0), 0).is_empty());
        // Half size: twice as far in the page.
        assert!(pan(moved(0.0, -3.0), 0)[0].contains(r#""deltaY":6"#));
        let ended = PreviewPan::Ended {
            velocity: p(0.0, -1000.0),
        };
        assert!(pan(ended, 10).is_empty());
        assert_eq!(s.deadline(), Some(26));
        assert!(sent(&s.input(Input::Tick, 26))[0].contains(r#""deltaY":32"#));
        let mut steps = 1;
        while let Some(at) = s.deadline() {
            steps += sent(&s.input(Input::Tick, at)).len();
        }
        // 1000 * 0.94^n > 40.
        assert_eq!(steps, 53);
        s.finger_pan(PreviewPan::Began { at, pane: PANE }, 0, &mut vec![]);
        let slow = PreviewPan::Ended {
            velocity: p(100.0, 0.0),
        };
        s.finger_pan(slow, 0, &mut vec![]);
        assert_eq!(s.deadline(), None);
    }

    #[test]
    fn the_keyboard_types_erases_and_submits() {
        let mut s = driving();
        let mut clear = false;
        let out = with(&mut s, |s, e| clear = s.typed("ab", "abé", e));
        assert_eq!(out, [r#"{"text":"é","type":"text"}"#]);
        let out = with(&mut s, |s, e| clear = s.typed("ab", "", e));
        assert_eq!((out.len(), clear), (4, false));
        assert!(out[0].contains(r#""code":"Backspace""#) && out[0].contains(r#""keyCode":8"#));
        let long = "x".repeat(201);
        with(&mut s, |s, e| clear = s.typed(&long[..200], &long, e));
        assert!(clear);
        let out = with(&mut s, |s, e| s.enter(e));
        assert!(out[0].contains(r#""text":"\r""#) && !out[1].contains("text"));
        let out = with(&mut s, |s, e| s.press("ArrowLeft", "ArrowLeft", 37, 10, e));
        assert!(out[0].contains(r#""action":"down""#) && out[1].contains(r#""action":"up""#));
        assert!(out[0].contains(r#""keyCode":37,"modifiers":10"#));
        text(&mut s, control("agent"), 0);
        assert!(with(&mut s, |s, e| clear = s.typed("", "a", e)).is_empty() && clear);
    }

    #[test]
    fn dialogs_menus_files_and_downloads() {
        let mut s = driving();
        let mut c = control("you");
        c["dialog"] = json!({"type": "auth", "authChallengeId": "c1"});
        text(&mut s, c.clone(), 0);
        assert_eq!(s.view.dialog.as_ref().unwrap().message, "Sign in");
        let answer = |accept| PreviewDialogAnswer {
            accept,
            text: "me".into(),
            password: "pw".into(),
        };
        assert_eq!(
            with(&mut s, |s, e| s.answer_dialog(answer(true), e)),
            [
                r#"{"accept":true,"authChallengeId":"c1","password":"pw","type":"dialog","username":"me"}"#
            ]
        );
        assert_eq!(
            with(&mut s, |s, e| s.answer_dialog(answer(false), e)),
            [r#"{"accept":false,"authChallengeId":"c1","type":"dialog"}"#]
        );
        c["dialog"] = json!({"type": "prompt", "message": "Name?", "defaultValue": "x"});
        text(&mut s, c, 0);
        assert!(
            with(&mut s, |s, e| s.answer_dialog(answer(true), e))[0]
                .contains(r#""promptText":"me""#)
        );

        text(
            &mut s,
            json!({"type": "selectMenu", "id": "m", "options": [{"label": "A"}, {"disabled": true}]}),
            0,
        );
        let menu = s.view.select_menu.clone().unwrap();
        assert_eq!(
            (menu.selected_index, menu.options[1].disabled),
            (None, true)
        );
        assert_eq!(
            with(&mut s, |s, e| s.answer_select(1, e)),
            [r#"{"id":"m","index":1,"type":"selectMenu"}"#]
        );
        assert_eq!(s.view.select_menu, None);

        text(
            &mut s,
            json!({"type": "fileChooser", "id": "f", "multiple": true}),
            0,
        );
        assert_eq!(s.view.file_chooser.as_ref().unwrap().button, "Choose files");
        text(
            &mut s,
            json!({"type": "download", "id": "d", "fileName": "a.pdf", "url": "https://h.com/a"}),
            0,
        );
        let d = s.view.download.clone().unwrap();
        assert_eq!(
            (d.host.as_deref(), d.query[2].value.as_str()),
            (Some("h.com"), "d")
        );
        s.input(closed(1006), 0);
        assert!(s.view.file_chooser.is_none() && s.view.controller.is_none());
    }
}
