//! The session of `/api/desktop/stream` (`DesktopStream.swift`): consent, reconnection, frames
//! the decoder can take, and what the screen says.

use crate::logic::machine_words::{machine_word, words};
use std::sync::Arc;

use super::input::{DesktopCommand, DesktopQuality};
use super::packets::{
    self, DesktopCodec, DesktopDisplay, DesktopFormat, DesktopFrame, DesktopPacket, ServerMessage,
    ServerState,
};
use crate::client::FondationClient;
use crate::logic::swift;
use crate::logic::viewer::{Effect, Input, Link, ViewPoint, Viewer};
use crate::request::QueryItem;

const PING_EVERY_MS: i64 = 2_000;
/// No answer of the daemon. The consent has its own limit.
const ANSWER_MS: i64 = 10_000;
const MAX_RECONNECTS: u32 = 2;
/// After a cut, a proof this recent is not asked again: the daemon keeps it 5 minutes.
const PROOF_REUSE_MS: i64 = 240_000;
const FPS_WINDOW_MS: i64 = 500;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum DesktopEndKind {
    Disabled,
    Unavailable,
    PermissionMissing,
    /// Refused on the Mac.
    Denied,
    NoAnswer,
    /// Removed from the list on the Mac.
    NotAllowed,
    Stopped,
    ConnectionLost,
    /// The person did not prove presence: nothing was opened.
    NotConnected,
}

/// Why the session is over, as the card says it.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DesktopEnd {
    pub kind: DesktopEndKind,
    pub title: String,
    pub message: String,
    pub can_retry: bool,
    /// The button asks for a new consent: "Ask again", else "Try again".
    pub asks_again: bool,
}

impl DesktopEnd {
    fn new(kind: DesktopEndKind, message: Option<&str>) -> Self {
        use DesktopEndKind::*;
        let (title, text) = match kind {
            Disabled => (
                "Remote desktop is off",
                "Remote desktop is off on this Mac. Turn it on in Fondation Settings on the Mac.",
            ),
            Unavailable => ("Mac helper unavailable", "The Mac helper is not running."),
            PermissionMissing => (
                "Permissions needed on the Mac",
                "Fondation Computer Helper needs Screen Recording and Accessibility on the Mac.",
            ),
            Denied => ("Request declined", "Your Mac declined the request."),
            NoAnswer => (
                "No answer",
                "No one answered on your Mac. Make sure someone is at the Mac, then ask again.",
            ),
            NotAllowed => (
                "Not allowed anymore",
                "This device is no longer allowed to control your Mac. Ask again to send a new request.",
            ),
            Stopped => ("Session ended", "Session ended on the Mac."),
            ConnectionLost => ("Connection lost", "Lost the connection to the Mac."),
            NotConnected => ("Not connected", ""),
        };
        DesktopEnd {
            kind,
            title: words(title),
            message: message.map_or_else(|| words(text), Into::into),
            can_retry: !matches!(kind, Disabled | PermissionMissing),
            asks_again: matches!(kind, Denied | NoAnswer | NotAllowed),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum DesktopState {
    Connecting,
    WaitingConsent,
    Live,
    /// The Mac is locked: the session goes on when it is unlocked.
    Locked,
    Ended {
        end: DesktopEnd,
    },
}

/// The request shown on the Mac.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DesktopWait {
    /// Name of the Mac; empty with an older daemon.
    pub mac: String,
    pub timeout_ms: i64,
    /// This device is already allowed: the Mac asks each time.
    pub known: bool,
    /// Unix milliseconds, clock of this device. None: unknown.
    pub deadline_ms: Option<i64>,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct DesktopView {
    pub state: DesktopState,
    pub displays: Vec<DesktopDisplay>,
    /// Id of the display captured.
    pub display: Option<u32>,
    /// The display captured, else the main one.
    pub current_display: Option<DesktopDisplay>,
    /// Pixels of the video.
    pub width: Option<u32>,
    pub height: Option<u32>,
    pub codec: Option<DesktopCodec>,
    pub fps: u32,
    pub rtt_ms: Option<u32>,
    /// A frame came since the connection.
    pub has_video: bool,
    /// Text of the Mac's clipboard, offered with "Copy". Never copied without a tap.
    pub clipboard_offer: Option<String>,
    /// Text of the daemon with its last state, for a report.
    pub server_message: Option<String>,
    pub wait: Option<DesktopWait>,
    pub quality: Option<DesktopQuality>,
}

/// What a session tells the app, in order, on a thread of its own.
#[uniffi::export(with_foreign)]
pub trait DesktopObserver: Send + Sync {
    /// Something of the view changed.
    fn on_view(&self, view: DesktopView);
    /// Set the decoder up. If it refuses, call `DesktopStream::decoder_refused`.
    fn on_format(&self, format: DesktopFormat);
    /// To decode and show at once. The first after a format is a key frame.
    fn on_frame(&self, frame: DesktopFrame);
    /// The pointer of the Mac, 0 to 1, up to 20 times a second.
    fn on_cursor(&self, cursor: ViewPoint);
    /// Ask the person to prove presence (`ProofMode`), then call `DesktopStream::proof`.
    fn on_proof_needed(&self);
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum DesktopProof {
    /// `<challenge id>.<signature>`.
    Token {
        token: String,
    },
    /// `method`: what the system asked with, "Fingerprint" for example.
    Canceled {
        method: String,
    },
    /// No screen lock on this device.
    Unavailable,
    /// The daemon does not know proofs, or refused it: the Mac asks instead.
    Refused,
    Failed,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DesktopOptions {
    /// Name of this device, shown on the Mac.
    pub device: String,
    /// This device decodes HEVC in hardware.
    pub hevc: bool,
    /// Through Fondation Connect: the person proves presence first.
    pub needs_proof: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub(crate) enum Out {
    View(Box<DesktopView>),
    Format(DesktopFormat),
    Frame(DesktopFrame),
    Cursor(ViewPoint),
    NeedProof,
}

type Effects = Vec<Effect<Out>>;

pub(crate) struct Session {
    options: DesktopOptions,
    view: DesktopView,
    running: bool,
    proving: bool,
    proven_at: Option<i64>,
    reconnects: u32,
    /// The socket is open.
    open: bool,
    ping_at: i64,
    answer_by: Option<i64>,
    format: Option<DesktopFormat>,
    /// Frames that lean on another one are dropped until a key frame.
    awaiting_key: bool,
    frames: u32,
    window_start: Option<i64>,
}

impl Session {
    pub fn new(options: DesktopOptions) -> Self {
        Session {
            options,
            view: DesktopView {
                state: DesktopState::Connecting,
                displays: vec![],
                display: None,
                current_display: None,
                width: None,
                height: None,
                codec: None,
                fps: 0,
                rtt_ms: None,
                has_video: false,
                clipboard_offer: None,
                server_message: None,
                wait: None,
                quality: None,
            },
            running: false,
            proving: false,
            proven_at: None,
            reconnects: 0,
            open: false,
            ping_at: 0,
            answer_by: None,
            format: None,
            awaiting_key: true,
            frames: 0,
            window_start: None,
        }
    }

    /// Runs `change`, then shows the view if it moved. Several changes in one call show once,
    /// after what they send.
    fn change(&mut self, change: impl FnOnce(&mut Self, &mut Effects)) -> Effects {
        let before = self.view.clone();
        let mut effects = vec![];
        change(self, &mut effects);
        let v = &mut self.view;
        v.current_display = v
            .displays
            .iter()
            .find(|d| Some(d.id) == v.display)
            .or_else(|| v.displays.iter().find(|d| d.main))
            .or(v.displays.first())
            .cloned();
        if *v != before {
            effects.push(Effect::Show(Out::View(Box::new(v.clone()))));
        }
        effects
    }

    fn send(&self, command: &DesktopCommand, effects: &mut Effects) {
        let live = self.view.state == DesktopState::Live;
        if self.running && !self.proving && (live || !command.is_input()) {
            effects.push(Effect::Send(command.json()));
        }
    }

    fn connect(&mut self, presence: Option<String>, now: i64, effects: &mut Effects) {
        self.proving = false;
        self.open = false;
        self.view.state = DesktopState::Connecting;
        self.view.has_video = false;
        self.format = None;
        self.awaiting_key = true;
        self.frames = 0;
        self.window_start = None;
        self.answer_by = Some(now + ANSWER_MS);
        effects.push(Effect::Open {
            path: "/api/desktop/stream".into(),
            query: stream_query(&self.options, self.view.display, presence),
        });
    }

    pub fn start(&mut self, now: i64) -> Effects {
        self.change(|s, e| s.begin(false, now, e))
    }

    fn begin(&mut self, reuse_proof: bool, now: i64, effects: &mut Effects) {
        self.running = true;
        self.reconnects = 0;
        let recent = self.proven_at.is_some_and(|at| now - at < PROOF_REUSE_MS);
        if self.options.needs_proof && !(reuse_proof && recent) {
            self.view.state = DesktopState::Connecting;
            self.proving = true;
            self.answer_by = None;
            effects.extend([Effect::Close, Effect::Show(Out::NeedProof)]);
        } else {
            self.connect(None, now, effects);
        }
    }

    pub fn proof(&mut self, proof: DesktopProof, now: i64) -> Effects {
        if !self.running || !self.proving {
            return vec![];
        }
        self.change(|s, e| match proof {
            DesktopProof::Token { token } => {
                s.proven_at = Some(now);
                s.connect(Some(token), now, e);
            }
            // Nothing is sent to the Mac, so nobody is asked there.
            DesktopProof::Canceled { method } => {
                let text = format!(
                    "{method} was canceled. Nothing was sent to the {mac}.",
                    mac = machine_word(None)
                );
                s.end(DesktopEndKind::NotConnected, Some(&text), e);
            }
            DesktopProof::Unavailable => s.end(
                DesktopEndKind::NotConnected,
                Some(&words(
                    "Set up a screen lock on this device to connect to the Mac.",
                )),
                e,
            ),
            DesktopProof::Refused => s.connect(None, now, e),
            DesktopProof::Failed => s.end(
                DesktopEndKind::ConnectionLost,
                Some(&words("Could not reach the Mac.")),
                e,
            ),
        })
    }

    pub fn stop(&mut self) -> Effects {
        self.running = false;
        self.proving = false;
        self.open = false;
        self.answer_by = None;
        vec![Effect::Close]
    }

    /// After a cut, soon after the last proof, presence is not asked again.
    pub fn retry(&mut self, now: i64) -> Effects {
        let lost = self.lost();
        self.stop();
        self.change(|s, e| {
            e.push(Effect::Close);
            s.begin(lost, now, e);
        })
    }

    fn lost(&self) -> bool {
        matches!(&self.view.state, DesktopState::Ended { end }
            if end.kind == DesktopEndKind::ConnectionLost)
    }

    fn end(&mut self, kind: DesktopEndKind, message: Option<&str>, effects: &mut Effects) {
        effects.extend(self.stop());
        self.view.state = DesktopState::Ended {
            end: DesktopEnd::new(kind, message),
        };
    }

    fn told(&mut self, message: ServerMessage, now: i64, effects: &mut Effects) {
        match message {
            ServerMessage::Hello { displays, display } => {
                let main = displays.iter().find(|d| d.main).map(|d| d.id);
                self.view.display = display.or(self.view.display).or(main);
                self.view.displays = displays;
            }
            ServerMessage::Pong { t } => {
                let ms = (now as f64 / 1000.0 - t) * 1000.0;
                // The tolerance undoes the rounding of the seconds.
                self.view.rtt_ms = Some((ms + 1e-3).max(0.0) as u32);
            }
            ServerMessage::State {
                state,
                message,
                reason,
                wait,
            } => {
                self.view.server_message = message;
                if let Some(w) = wait {
                    self.view.wait = Some(DesktopWait {
                        mac: w.mac,
                        timeout_ms: w.timeout_ms,
                        known: w.known,
                        deadline_ms: (w.remaining_ms > 0).then(|| now + w.remaining_ms),
                    });
                }
                self.entered(state, reason.as_deref(), effects);
            }
        }
    }

    fn entered(&mut self, state: ServerState, reason: Option<&str>, effects: &mut Effects) {
        let kind = match state {
            ServerState::WaitingConsent | ServerState::Live | ServerState::Locked => {
                self.answer_by = None;
                let was_live = self.view.state == DesktopState::Live;
                self.view.state = match state {
                    ServerState::WaitingConsent => DesktopState::WaitingConsent,
                    ServerState::Locked => DesktopState::Locked,
                    _ => DesktopState::Live,
                };
                if state == ServerState::Live {
                    self.send(&DesktopCommand::Keyframe, effects);
                    if let Some(q) = self.view.quality.filter(|_| !was_live) {
                        self.send(&q.command(), effects);
                    }
                }
                return;
            }
            ServerState::Denied if reason == Some("timeout") => DesktopEndKind::NoAnswer,
            ServerState::Denied => DesktopEndKind::Denied,
            ServerState::Disabled => DesktopEndKind::Disabled,
            ServerState::NotAllowed => DesktopEndKind::NotAllowed,
            ServerState::PermissionMissing => DesktopEndKind::PermissionMissing,
            ServerState::Unavailable => DesktopEndKind::Unavailable,
            ServerState::Stopped => DesktopEndKind::Stopped,
        };
        self.end(kind, None, effects);
    }

    fn packet(&mut self, packet: DesktopPacket, now: i64, effects: &mut Effects) {
        match packet {
            DesktopPacket::Cursor(p) => effects.push(Effect::Show(Out::Cursor(p))),
            DesktopPacket::Clipboard(text) => self.view.clipboard_offer = Some(text),
            DesktopPacket::Format(f) => {
                if self.format.as_ref() == Some(&f) {
                    return;
                }
                self.view.width = Some(f.width);
                self.view.height = Some(f.height);
                self.view.codec = Some(f.codec);
                self.awaiting_key = true;
                self.format = Some(f.clone());
                effects.push(Effect::Show(Out::Format(f)));
            }
            DesktopPacket::Frame(f) => {
                if self.format.is_none() || (self.awaiting_key && !f.keyframe) {
                    self.send(&DesktopCommand::Keyframe, effects);
                    return;
                }
                self.awaiting_key = false;
                self.view.has_video = true;
                self.reconnects = 0;
                effects.push(Effect::Show(Out::Frame(f)));
                let start = *self.window_start.get_or_insert(now);
                self.frames += 1;
                let elapsed = now - start;
                if elapsed >= FPS_WINDOW_MS {
                    let fps = f64::from(self.frames) * 1000.0 / elapsed as f64;
                    self.view.fps = fps.round() as u32;
                    self.frames = 0;
                    self.window_start = Some(now);
                }
            }
        }
    }

    /// The decoder lost its place, or did not take the format.
    fn decoder_lost(&mut self, format_refused: bool) -> Effects {
        self.change(|s, e| {
            if format_refused {
                s.format = None;
            }
            s.awaiting_key = true;
            s.send(&DesktopCommand::Keyframe, e);
        })
    }

    fn select_display(&mut self, id: u32) -> Effects {
        if self.view.display == Some(id) {
            return vec![];
        }
        self.change(|s, e| {
            s.view.display = Some(id);
            s.send(&DesktopCommand::Display { id }, e);
        })
    }

    fn set_quality(&mut self, quality: DesktopQuality) -> Effects {
        self.change(|s, e| {
            s.view.quality = Some(quality);
            s.send(&quality.command(), e);
        })
    }

    fn ping(&mut self, now: i64, effects: &mut Effects) {
        self.ping_at = now + PING_EVERY_MS;
        let t = now as f64 / 1000.0;
        self.send(&DesktopCommand::Ping { t }, effects);
    }
}

fn stream_query(
    options: &DesktopOptions,
    display: Option<u32>,
    presence: Option<String>,
) -> Vec<QueryItem> {
    let codec = if options.hevc {
        DesktopCodec::Hevc
    } else {
        DesktopCodec::H264
    };
    [
        ("device", Some(options.device.clone())),
        ("display", display.map(|d| d.to_string())),
        ("codec", Some(codec.name().to_string())),
        ("presence", presence),
    ]
    .into_iter()
    .filter_map(|(name, value)| {
        value.map(|value| QueryItem {
            name: name.into(),
            value,
        })
    })
    .collect()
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
                s.ping(now, e);
            }
            Input::Text(text) => {
                if let Some(m) = packets::parse_text(&text) {
                    s.told(m, now, e);
                }
            }
            Input::Binary(data) => {
                if let Some(p) = packets::parse(&data) {
                    s.packet(p, now, e);
                }
            }
            Input::Closed { .. } => {
                let connected = matches!(s.view.state, DesktopState::Live | DesktopState::Locked);
                if connected && s.reconnects < MAX_RECONNECTS {
                    s.reconnects += 1;
                    s.connect(None, now, e);
                    return;
                }
                let text = (s.view.state == DesktopState::Connecting)
                    .then(|| words("Could not reach remote desktop on the Mac."));
                s.end(DesktopEndKind::ConnectionLost, text.as_deref(), e);
            }
            Input::Tick => {
                if s.answer_by.is_some_and(|at| now >= at) {
                    s.end(
                        DesktopEndKind::ConnectionLost,
                        Some(&words("No answer from the Mac.")),
                        e,
                    );
                } else if s.open && now >= s.ping_at {
                    s.ping(now, e);
                }
            }
        })
    }

    fn deadline(&self) -> Option<i64> {
        let ping = self.open.then_some(self.ping_at);
        [ping, self.answer_by].into_iter().flatten().min()
    }
}

/// One screen of the Mac on this device. Dropping it ends the session.
#[derive(uniffi::Object)]
pub struct DesktopStream {
    link: Arc<Link<Session>>,
}

#[uniffi::export]
impl DesktopStream {
    /// Nothing is opened before `start`.
    #[uniffi::constructor]
    pub fn new(
        client: Arc<FondationClient>,
        options: DesktopOptions,
        observer: Arc<dyn DesktopObserver>,
    ) -> Self {
        let show = Box::new(move |out| match out {
            Out::View(v) => observer.on_view(*v),
            Out::Format(f) => observer.on_format(f),
            Out::Frame(f) => observer.on_frame(f),
            Out::Cursor(p) => observer.on_cursor(p),
            Out::NeedProof => observer.on_proof_needed(),
        });
        DesktopStream {
            link: Link::new(client, Session::new(options), show),
        }
    }

    pub fn view(&self) -> DesktopView {
        self.link.read(|s| s.view.clone())
    }

    pub fn start(&self) {
        self.link.with(Session::start);
    }

    /// The answer to `on_proof_needed`.
    pub fn proof(&self, proof: DesktopProof) {
        self.link.with(|s, now| s.proof(proof, now));
    }

    /// The screen closes. The request leaves the Mac too.
    pub fn stop(&self) {
        self.link.with(|s, _| s.stop());
    }

    /// "Try again", "Ask again".
    pub fn retry(&self) {
        self.link.with(Session::retry);
    }

    /// The app is in front again: a session that was cut starts again.
    pub fn came_to_front(&self) {
        self.link
            .with(|s, now| if s.lost() { s.retry(now) } else { vec![] });
    }

    /// Commands that drive the Mac are dropped unless the session is live.
    pub fn send(&self, commands: Vec<DesktopCommand>) {
        self.link.with(|s, _| {
            let mut effects = vec![];
            for c in &commands {
                s.send(c, &mut effects);
            }
            effects
        });
    }

    pub fn select_display(&self, id: u32) {
        self.link.with(|s, _| s.select_display(id));
    }

    /// Said again each time the session becomes live.
    pub fn set_quality(&self, quality: DesktopQuality) {
        self.link.with(|s, _| s.set_quality(quality));
    }

    /// "Copy" or "Dismiss" on the clipboard of the Mac.
    pub fn clear_clipboard_offer(&self) {
        self.link
            .with(|s, _| s.change(|s, _| s.view.clipboard_offer = None));
    }

    /// The decoder does not take the last format: the frames stop until another one.
    pub fn decoder_refused(&self) {
        self.link.with(|s, _| s.decoder_lost(true));
    }

    /// The decoder was lost (the app was in the background): a key frame is asked.
    pub fn decoder_lost(&self) {
        self.link.with(|s, _| s.decoder_lost(false));
    }
}

impl Drop for DesktopStream {
    fn drop(&mut self) {
        self.stop();
    }
}

/// What covers the video.
#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum DesktopOverlay {
    None,
    /// With a spinner, or a lock.
    Status {
        locked: bool,
        text: String,
    },
    Waiting {
        card: DesktopWaitCard,
    },
    /// The card of the missing permissions (`desktop_permissions_card`).
    Permissions,
    Ended {
        end: DesktopEnd,
    },
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct DesktopWaitCard {
    pub title: String,
    pub text: String,
    /// Time left, `1:42`. None: a spinner.
    pub clock: Option<String>,
    /// Part of the ring still drawn, 0 to 1.
    pub left: Option<f64>,
    pub label: String,
}

fn clock(ms: i64) -> String {
    let s = (ms.max(0) + 999) / 1000;
    format!("{}:{:02}", s / 60, s % 60)
}

/// Call it again each second while it is `Waiting`.
#[uniffi::export]
pub fn desktop_overlay(view: DesktopView, now_ms: i64) -> DesktopOverlay {
    let status = |locked, text: &str| DesktopOverlay::Status {
        locked,
        text: text.into(),
    };
    match view.state {
        DesktopState::Connecting => status(false, &words("Connecting to the Mac…")),
        DesktopState::Live if view.has_video => DesktopOverlay::None,
        DesktopState::Live => status(false, "Starting the screen…"),
        DesktopState::Locked => status(true, &words("The Mac is locked.")),
        DesktopState::Ended { end } if end.kind == DesktopEndKind::PermissionMissing => {
            DesktopOverlay::Permissions
        }
        DesktopState::Ended { end } => DesktopOverlay::Ended { end },
        DesktopState::WaitingConsent => DesktopOverlay::Waiting {
            card: wait_card(view.wait.as_ref(), now_ms),
        },
    }
}

fn wait_card(wait: Option<&DesktopWait>, now_ms: i64) -> DesktopWaitCard {
    let mac = wait.map_or("", |w| swift::trim(&w.mac));
    let your_mac = words("your Mac");
    let mac = if mac.is_empty() { &your_mac } else { mac };
    let left = wait
        .and_then(|w| w.deadline_ms)
        .map(|at| (at - now_ms).max(0));
    let total = wait.map_or(1, |w| w.timeout_ms.max(1));
    let clock = left.map(clock);
    DesktopWaitCard {
        title: format!("Waiting for {mac}"),
        text: words(if wait.is_some_and(|w| !w.known) {
            "Allow this device on the Mac. Choose Always allow to skip this step next time."
        } else {
            "Allow this session on the Mac to start."
        }),
        left: left.map(|l| (l as f64 / total as f64).min(1.0)),
        label: format!(
            "Waiting for {mac} to allow this device{}",
            clock
                .as_ref()
                .map(|c| format!(", {c} left"))
                .unwrap_or_default()
        ),
        clock,
    }
}

/// The Swift tests cover the texts and the URL; the rest is written from `DesktopStream.swift`.
#[cfg(test)]
mod tests {
    use super::super::packets::tests::{format_packet, frame_packet};
    use super::*;

    fn options(needs_proof: bool) -> DesktopOptions {
        DesktopOptions {
            device: "Q's tablet".into(),
            hevc: true,
            needs_proof,
        }
    }
    fn closed() -> Input {
        Input::Closed {
            code: None,
            reason: "x".into(),
        }
    }
    fn text(s: &str) -> Input {
        Input::Text(s.into())
    }
    fn state(name: &str) -> Input {
        text(&format!(r#"{{"type":"state","state":"{name}"}}"#))
    }
    fn sent(e: &Effects) -> Vec<&str> {
        e.iter()
            .filter_map(|e| match e {
                Effect::Send(s) => Some(s.as_str()),
                _ => None,
            })
            .collect()
    }
    fn opened(e: &Effects) -> Option<String> {
        e.iter().find_map(|e| match e {
            Effect::Open { path, query } => Some(format!(
                "{path}?{}",
                query
                    .iter()
                    .map(|q| format!("{}={}", q.name, q.value))
                    .collect::<Vec<_>>()
                    .join("&")
            )),
            _ => None,
        })
    }
    fn ended(s: &Session) -> &DesktopEnd {
        match &s.view.state {
            DesktopState::Ended { end } => end,
            other => panic!("{other:?}"),
        }
    }
    fn live(s: &mut Session, now: i64) {
        s.input(Input::Opened, now);
        s.input(state("live"), now);
    }
    fn started() -> Session {
        let mut s = Session::new(options(false));
        s.start(0);
        s
    }

    #[test]
    fn stream_url_asks_only_device_display_codec() {
        let mut s = started();
        s.input(text(r#"{"type":"hello","display":3}"#), 1);
        live(&mut s, 1);
        let e = s.input(closed(), 2);
        assert_eq!(
            opened(&e).unwrap(),
            "/api/desktop/stream?device=Q's tablet&display=3&codec=hevc"
        );
        let mut s = Session::new(DesktopOptions {
            hevc: false,
            ..options(false)
        });
        assert_eq!(
            opened(&s.start(0)).unwrap(),
            "/api/desktop/stream?device=Q's tablet&codec=h264"
        );
    }

    #[test]
    fn a_session_opens_waits_and_goes_live() {
        let mut s = started();
        assert_eq!(s.deadline(), Some(ANSWER_MS));
        let e = s.input(Input::Opened, 500);
        assert_eq!(sent(&e), [r#"{"t":0.5,"type":"ping"}"#]);
        assert_eq!(s.deadline(), Some(2_500));
        s.input(
            text(r#"{"type":"state","state":"waiting_consent","mac":"Studio","timeout_ms":120000,"remaining_ms":90000,"known":false}"#),
            1_000,
        );
        assert_eq!(s.view.state, DesktopState::WaitingConsent);
        assert_eq!(s.view.wait.as_ref().unwrap().deadline_ms, Some(91_000));
        // The consent has its own limit: only pings go on.
        let e = s.input(Input::Tick, 20_000);
        assert_eq!(sent(&e).len(), 1);
        let e = s.input(state("live"), 20_100);
        assert_eq!(sent(&e), [r#"{"type":"keyframe"}"#]);
        s.input(text(r#"{"type":"pong","t":20}"#), 20_042);
        assert_eq!(s.view.rtt_ms, Some(42));
    }

    #[test]
    fn a_daemon_that_says_nothing_is_given_up_after_ten_seconds() {
        let mut s = started();
        s.input(Input::Opened, 100);
        s.input(Input::Tick, 9_999);
        assert_eq!(s.view.state, DesktopState::Connecting);
        let e = s.input(Input::Tick, 10_000);
        assert!(e.contains(&Effect::Close));
        assert_eq!(ended(&s).message, "No answer from the Mac.");
        assert_eq!(s.deadline(), None);
    }

    #[test]
    fn a_cut_reconnects_twice_and_a_picture_counts_again() {
        let mut s = started();
        live(&mut s, 0);
        for _ in 0..2 {
            assert!(opened(&s.input(closed(), 1)).is_some());
            assert_eq!(s.view.state, DesktopState::Connecting);
            live(&mut s, 1);
        }
        assert!(opened(&s.input(closed(), 2)).is_none());
        assert_eq!(ended(&s).message, "Lost the connection to the Mac.");

        let mut s = started();
        live(&mut s, 0);
        s.input(closed(), 1);
        live(&mut s, 1);
        s.input(
            Input::Binary(format_packet(2, 9, 9, &[&[1], &[2], &[3]])),
            2,
        );
        s.input(Input::Binary(frame_packet(true, 1, &[&[1]])), 2);
        assert_eq!(s.reconnects, 0);
        // Refused while connecting: no other try.
        s.input(closed(), 3);
        s.input(closed(), 4);
        assert_eq!(
            ended(&s).message,
            "Could not reach remote desktop on the Mac."
        );
        assert_eq!(s.input(state("live"), 5), []);
    }

    #[test]
    fn frames_wait_for_a_format_and_a_key_frame() {
        let mut s = started();
        live(&mut s, 0);
        let keyframe = [r#"{"type":"keyframe"}"#];
        let frame = |key| Input::Binary(frame_packet(key, 1, &[&[1]]));
        let format = |w| Input::Binary(format_packet(1, w, 9, &[&[1], &[2]]));
        let shown = |e: &Effects| {
            e.iter()
                .filter(|e| matches!(e, Effect::Show(Out::Frame(_) | Out::Format(_))))
                .count()
        };
        assert_eq!(sent(&s.input(frame(true), 0)), keyframe);
        assert_eq!(shown(&s.input(format(8), 0)), 1);
        assert_eq!(shown(&s.input(format(8), 0)), 0, "the same format again");
        assert_eq!(sent(&s.input(frame(false), 0)), keyframe);
        assert_eq!(shown(&s.input(frame(true), 0)), 1);
        assert!(s.view.has_video);
        assert_eq!(shown(&s.input(frame(false), 0)), 1);
        // The decoder was lost.
        assert_eq!(sent(&s.decoder_lost(false)), keyframe);
        assert_eq!(shown(&s.input(frame(false), 0)), 0);
        assert_eq!(shown(&s.input(frame(true), 0)), 1);
        // It does not take the format: the same one may come again.
        s.decoder_lost(true);
        assert_eq!(shown(&s.input(frame(true), 0)), 0);
        assert_eq!(shown(&s.input(format(8), 0)), 1);
        assert_eq!(
            (s.view.width, s.view.codec),
            (Some(8), Some(DesktopCodec::H264))
        );
    }

    #[test]
    fn frames_per_second_are_measured_on_half_a_second() {
        let mut s = started();
        live(&mut s, 0);
        s.input(Input::Binary(format_packet(1, 9, 9, &[&[1], &[2]])), 0);
        for i in 0..=30 {
            s.input(Input::Binary(frame_packet(true, 1, &[&[1]])), i * 17);
        }
        // 31 frames in 510 ms.
        assert_eq!(s.view.fps, 61);
    }

    #[test]
    fn input_leaves_only_while_live_and_quality_is_said_again() {
        let mut s = started();
        s.input(Input::Opened, 0);
        let type_a = DesktopCommand::Text { text: "a".into() };
        let send = |s: &Session, c: &DesktopCommand| {
            let mut e = vec![];
            s.send(c, &mut e);
            e.len()
        };
        assert_eq!(send(&s, &type_a), 0);
        assert_eq!(send(&s, &DesktopCommand::Keyframe), 1);
        assert_eq!(sent(&s.set_quality(DesktopQuality::Saver)).len(), 1);
        let e = s.input(state("live"), 1);
        assert_eq!(sent(&e).len(), 2, "a key frame and the quality");
        assert_eq!(send(&s, &type_a), 1);
        s.input(state("locked"), 2);
        assert_eq!(send(&s, &type_a), 0);
        assert_eq!(sent(&s.input(state("live"), 3)).len(), 2);
        // Another display once, the same one never.
        assert_eq!(sent(&s.select_display(4)), [r#"{"id":4,"type":"display"}"#]);
        assert_eq!(s.select_display(4), []);
    }

    #[test]
    fn hello_picks_the_display() {
        let mut s = started();
        let two = r#"[{"id":1,"width":5,"height":5},{"id":2,"main":true}]"#;
        s.input(text(&format!(r#"{{"type":"hello","displays":{two}}}"#)), 0);
        assert_eq!(s.view.display, Some(2));
        s.input(
            text(&format!(
                r#"{{"type":"hello","display":1,"displays":{two}}}"#
            )),
            0,
        );
        assert_eq!(s.view.current_display.as_ref().unwrap().id, 1);
        s.input(text(&format!(r#"{{"type":"hello","displays":{two}}}"#)), 0);
        assert_eq!(s.view.display, Some(1));
    }

    #[test]
    fn presence_is_proven_before_anything_is_opened() {
        let mut s = Session::new(options(true));
        let e = s.start(0);
        assert!(e.contains(&Effect::Show(Out::NeedProof)) && opened(&e).is_none());
        assert_eq!(s.deadline(), None, "the person takes the time they want");
        let e = s.proof(
            DesktopProof::Token {
                token: "c.s".into(),
            },
            5,
        );
        assert!(opened(&e).unwrap().ends_with("&codec=hevc&presence=c.s"));
        live(&mut s, 5);
        // The reconnection of the session gives no proof: the daemon keeps the last one.
        assert!(!opened(&s.input(closed(), 6)).unwrap().contains("presence"));
        s.input(closed(), 7);
        assert!(s.lost());
        assert!(opened(&s.retry(PROOF_REUSE_MS)).is_some());
        s.input(closed(), PROOF_REUSE_MS);
        assert!(opened(&s.retry(PROOF_REUSE_MS + 5)).is_none(), "too old");
        // Ended for another reason: asked again, however recent.
        s.proof(DesktopProof::Token { token: "d".into() }, 300_000);
        s.input(state("stopped"), 300_000);
        assert!(opened(&s.retry(300_001)).is_none());

        let after = |p| {
            let mut s = Session::new(options(true));
            s.start(0);
            let e = s.proof(p, 0);
            (opened(&e), s)
        };
        let (open, s) = after(DesktopProof::Canceled {
            method: "Fingerprint".into(),
        });
        assert_eq!((open, ended(&s).kind), (None, DesktopEndKind::NotConnected));
        assert_eq!(
            ended(&s).message,
            "Fingerprint was canceled. Nothing was sent to the Mac."
        );
        assert!(after(DesktopProof::Refused).0.is_some());
        assert_eq!(
            ended(&after(DesktopProof::Failed).1).message,
            "Could not reach the Mac."
        );
        assert!(ended(&after(DesktopProof::Unavailable).1).can_retry);
    }

    #[test]
    fn end_reasons_offer_to_ask_again() {
        use DesktopEndKind::*;
        let after = |message: &str| {
            let mut s = started();
            s.input(text(message), 0);
            ended(&s).clone()
        };
        let denied = after(r#"{"type":"state","state":"denied"}"#);
        assert!(denied.kind == Denied && denied.asks_again && denied.can_retry);
        let timeout = after(r#"{"type":"state","state":"denied","reason":"timeout"}"#);
        assert!(timeout.kind == NoAnswer && timeout.asks_again && timeout.can_retry);
        let stopped = after(r#"{"type":"state","state":"stopped"}"#);
        assert!(stopped.kind == Stopped && !stopped.asks_again && stopped.can_retry);
        let not_allowed = after(r#"{"type":"state","state":"not_allowed"}"#);
        assert!(not_allowed.asks_again && !not_allowed.message.contains("Settings"));
        for (name, kind) in [
            ("disabled", Disabled),
            ("permission_missing", PermissionMissing),
        ] {
            let end = after(&format!(r#"{{"type":"state","state":"{name}"}}"#));
            assert!(end.kind == kind && !end.can_retry);
        }
        assert_eq!(
            after(r#"{"type":"state","state":"unavailable"}"#).title,
            "Mac helper unavailable"
        );
    }

    #[test]
    fn overlays_say_what_happens() {
        let mut s = started();
        let over = |s: &Session, now| desktop_overlay(s.view.clone(), now);
        assert!(
            matches!(over(&s, 0), DesktopOverlay::Status { locked: false, text }
            if text == "Connecting to the Mac…")
        );
        s.input(state("waiting_consent"), 0);
        let DesktopOverlay::Waiting { card } = over(&s, 0) else {
            panic!()
        };
        assert_eq!(card.title, "Waiting for your Mac");
        assert_eq!(card.text, "Allow this session on the Mac to start.");
        assert_eq!((card.clock, card.left), (None, None));
        s.input(
            text(r#"{"type":"state","state":"waiting_consent","mac":" Studio ","timeout_ms":120000,"known":false}"#),
            0,
        );
        let DesktopOverlay::Waiting { card } = over(&s, 30_000) else {
            panic!()
        };
        assert_eq!(
            card.label,
            "Waiting for Studio to allow this device, 1:30 left"
        );
        assert_eq!(card.left, Some(0.75));
        assert!(card.text.starts_with("Allow this device on the Mac."));
        s.input(state("live"), 0);
        assert!(matches!(over(&s, 0), DesktopOverlay::Status { text, .. }
            if text == "Starting the screen…"));
        s.input(state("permission_missing"), 0);
        assert_eq!(over(&s, 0), DesktopOverlay::Permissions);
        assert_eq!(clock(102_000), "1:42");
        assert_eq!(clock(200), "0:01");
    }
}
