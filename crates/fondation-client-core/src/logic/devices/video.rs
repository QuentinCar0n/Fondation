//! The H.264 stream of a device (`DeviceVideoStream.swift`): the rates by place, the packets, and
//! the session. Without it the screen goes back to JPEG pictures (`super::screen`).

use serde_json::{Value, json};

use super::touch::{DeviceTouch, DeviceTouchPhase};
use crate::logic::desktop::packets::{DesktopCodec, DesktopFormat, DesktopFrame, be, take};
use crate::logic::percent;
use crate::logic::swift;
use crate::logic::viewer::{Effect, Input, Viewer, json_number};
use crate::request::QueryItem;

const PING_EVERY_MS: i64 = 2_000;
const PICTURE_MS: i64 = 6_000;
const FPS_WINDOW_MS: i64 = 500;
const SLOW_RTT_MS: u32 = 250;

/// Where the screen shows. The machine encodes at the level of the most demanding viewer, so a
/// small one never degrades the open device.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum DeviceProfile {
    /// The open device.
    Focus,
    /// A tile of the wall.
    Tile,
    /// A small preview of the jump bar.
    Peek,
}

/// Frames per second, bits per second, scale.
fn rate(profile: DeviceProfile, relay: bool) -> (u32, u32, f64) {
    match (profile, relay) {
        (DeviceProfile::Focus, false) => (60, 8_000_000, 0.75),
        (DeviceProfile::Focus, true) => (30, 1_500_000, 0.5),
        (DeviceProfile::Tile, false) => (15, 1_200_000, 0.35),
        (DeviceProfile::Tile, true) => (8, 400_000, 0.25),
        (DeviceProfile::Peek, _) => (5, 400_000, 0.25),
    }
}

/// Whether a host is on the local network: this machine, `.local`, a private or link-local
/// address, Tailscale. The others get the rates of a relay.
#[uniffi::export]
pub fn is_local_network_host(host: Option<String>) -> bool {
    let host = host.unwrap_or_default().to_lowercase();
    if host == "localhost" || host == "::1" || host.ends_with(".local") || host.starts_with("fe80:")
    {
        return true;
    }
    let parts: Vec<i64> = host.split('.').filter_map(|p| p.parse().ok()).collect();
    match parts[..] {
        [10 | 127, _, _, _] | [192, 168, _, _] | [169, 254, _, _] => true,
        [172, b, _, _] => (16..=31).contains(&b),
        [100, b, _, _] => (64..=127).contains(&b),
        _ => false,
    }
}

/// `u16 width, u16 height, u8 count, (u16 size, set)*`: always H.264.
fn parse_format(mut b: &[u8]) -> Option<DesktopFormat> {
    let head = take(&mut b, 5)?;
    let mut parameter_sets = vec![];
    for _ in 0..head[4] {
        let n = be(take(&mut b, 2)?) as usize;
        parameter_sets.push(take(&mut b, n)?.to_vec());
    }
    (parameter_sets.len() >= 2).then(|| DesktopFormat {
        codec: DesktopCodec::H264,
        width: be(&head[..2]) as u32,
        height: be(&head[2..4]) as u32,
        parameter_sets,
    })
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum VideoState {
    Connecting,
    Live,
    /// The pictures take over.
    Unavailable(Option<String>),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum VideoOut {
    /// Something of `Video` changed.
    Changed,
    Format(DesktopFormat),
    Frame(DesktopFrame),
}

type Effects = Vec<Effect<VideoOut>>;

pub(crate) struct Video {
    device: String,
    relay: bool,
    profile: DeviceProfile,
    pub state: VideoState,
    pub size: Option<(u32, u32)>,
    pub fps: u32,
    pub rtt_ms: Option<u32>,
    /// The machine takes touches on this socket.
    pub direct_touch: bool,
    open: bool,
    running: bool,
    lowered: bool,
    ping_at: i64,
    picture_by: Option<i64>,
    format: Option<DesktopFormat>,
    awaiting_key: bool,
    frames: u32,
    window_start: Option<i64>,
}

impl Video {
    pub fn new(device: String, relay: bool, profile: DeviceProfile) -> Self {
        Video {
            device,
            relay,
            profile,
            state: VideoState::Connecting,
            size: None,
            fps: 0,
            rtt_ms: None,
            direct_touch: false,
            open: false,
            running: false,
            lowered: false,
            ping_at: 0,
            picture_by: None,
            format: None,
            awaiting_key: false,
            frames: 0,
            window_start: None,
        }
    }

    pub fn start(&mut self, now: i64) -> Effects {
        self.running = true;
        self.connect(now)
    }

    fn connect(&mut self, now: i64) -> Effects {
        self.state = VideoState::Connecting;
        self.open = false;
        self.format = None;
        self.awaiting_key = false;
        self.frames = 0;
        self.window_start = None;
        self.picture_by = Some(now + PICTURE_MS);
        let (fps, bitrate, scale) = rate(self.profile, self.relay);
        let tile = u8::from(self.profile != DeviceProfile::Focus);
        let query = [
            ("fps", fps.to_string()),
            ("bitrate", bitrate.to_string()),
            ("scale", scale.to_string()),
            ("tile", tile.to_string()),
        ]
        .map(|(name, value)| QueryItem {
            name: name.into(),
            value,
        });
        let id = percent::encode(&self.device, "-._~");
        vec![
            Effect::Open {
                path: format!("/api/devices/{id}/stream"),
                query: query.into(),
            },
            Effect::Show(VideoOut::Changed),
        ]
    }

    pub fn stop(&mut self) -> Effects {
        self.running = false;
        self.open = false;
        self.picture_by = None;
        vec![Effect::Close]
    }

    fn fail(&mut self, reason: Option<String>) -> Effects {
        self.state = VideoState::Unavailable(reason);
        let mut e = self.stop();
        e.push(Effect::Show(VideoOut::Changed));
        e
    }

    fn send(&self, body: Value) -> Effects {
        if self.running {
            vec![Effect::Send(body.to_string())]
        } else {
            vec![]
        }
    }

    /// Another place on the screen, on the same socket.
    pub fn set_profile(&mut self, profile: DeviceProfile) -> Effects {
        if profile == self.profile {
            return vec![];
        }
        self.profile = profile;
        self.lowered = false;
        let (fps, bitrate, scale) = rate(profile, self.relay);
        self.send(
            json!({"type": "rate", "fps": fps, "bitrate": bitrate, "scale": scale,
            "tile": profile != DeviceProfile::Focus}),
        )
    }

    pub fn touch(&self, t: DeviceTouch) -> Effects {
        let phase = match t.phase {
            DeviceTouchPhase::Down => "down",
            DeviceTouchPhase::Move => "move",
            DeviceTouchPhase::Up => "up",
        };
        self.send(
            json!({"type": "touch", "phase": phase, "x": json_number(t.x),
            "y": json_number(t.y)}),
        )
    }

    pub fn decoder_lost(&mut self) -> Effects {
        self.awaiting_key = true;
        self.send(json!({"type": "keyframe"}))
    }

    fn told(&mut self, text: &str, now: i64) -> Effects {
        let Some(o) = swift::json_object(text) else {
            return vec![];
        };
        match swift::str_of(&o, "type") {
            Some("hello") => {
                self.direct_touch = o.get("hid").and_then(swift::as_bool).unwrap_or(false);
            }
            Some("pong") => {
                let Some(t) = o.get("t").and_then(Value::as_f64) else {
                    return vec![];
                };
                let rtt = ((now as f64 / 1000.0 - t) * 1000.0 + 1e-3).max(0.0) as u32;
                self.rtt_ms = Some(rtt);
                let mut e = self.adapt(rtt);
                e.push(Effect::Show(VideoOut::Changed));
                return e;
            }
            Some("unavailable") => {
                return self.fail(swift::str_of(&o, "reason").map(str::to_string));
            }
            _ => return vec![],
        }
        vec![Effect::Show(VideoOut::Changed)]
    }

    /// A slow link: fewer frames, once.
    fn adapt(&mut self, rtt: u32) -> Effects {
        if rtt <= SLOW_RTT_MS || self.lowered {
            return vec![];
        }
        self.lowered = true;
        let (fps, bitrate, scale) = rate(self.profile, self.relay);
        if fps <= 20 {
            return vec![];
        }
        self.send(
            json!({"type": "rate", "fps": 20, "bitrate": bitrate.min(900_000),
            "scale": scale}),
        )
    }

    fn packet(&mut self, message: &[u8], now: i64) -> Effects {
        match message.split_first() {
            Some((1, b)) => {
                let Some(f) = parse_format(b).filter(|f| self.format.as_ref() != Some(f)) else {
                    return vec![];
                };
                self.size = Some((f.width, f.height));
                self.format = Some(f.clone());
                vec![
                    Effect::Show(VideoOut::Format(f)),
                    Effect::Show(VideoOut::Changed),
                ]
            }
            Some((2, b)) if b.len() > 9 && self.format.is_some() => {
                let keyframe = b[0] & 1 == 1;
                if self.awaiting_key && !keyframe {
                    return vec![];
                }
                self.awaiting_key = false;
                let mut e = vec![Effect::Show(VideoOut::Frame(DesktopFrame {
                    keyframe,
                    capture_time_us: be(&b[1..9]),
                    nal: b[9..].to_vec(),
                }))];
                let mut changed = self.state != VideoState::Live;
                self.state = VideoState::Live;
                self.picture_by = None;
                let start = *self.window_start.get_or_insert(now);
                self.frames += 1;
                if now - start >= FPS_WINDOW_MS {
                    let fps = f64::from(self.frames) * 1000.0 / (now - start) as f64;
                    changed |= self.fps != fps.round() as u32;
                    self.fps = fps.round() as u32;
                    self.frames = 0;
                    self.window_start = Some(now);
                }
                if changed {
                    e.push(Effect::Show(VideoOut::Changed));
                }
                e
            }
            _ => vec![],
        }
    }

    fn ping(&mut self, now: i64) -> Effects {
        self.ping_at = now + PING_EVERY_MS;
        self.send(json!({"type": "ping", "t": json_number(now as f64 / 1000.0)}))
    }
}

impl Viewer for Video {
    type Out = VideoOut;

    fn input(&mut self, input: Input, now: i64) -> Effects {
        if !self.running {
            return vec![];
        }
        match input {
            Input::Opened => {
                self.open = true;
                self.ping(now)
            }
            Input::Text(text) => self.told(&text, now),
            Input::Binary(data) => self.packet(&data, now),
            // One new try after a cut, then the pictures.
            Input::Closed { .. } if self.state == VideoState::Live => self.connect(now),
            Input::Closed { .. } => self.fail(None),
            Input::Tick if self.picture_by.is_some_and(|at| now >= at) => {
                self.fail(Some("No video from the host.".into()))
            }
            Input::Tick if self.open && now >= self.ping_at => self.ping(now),
            Input::Tick => vec![],
        }
    }

    fn deadline(&self) -> Option<i64> {
        let ping = self.open.then_some(self.ping_at);
        [ping, self.picture_by].into_iter().flatten().min()
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    pub(crate) fn format(w: u8) -> Vec<u8> {
        vec![1, 0, w, 0, 9, 2, 0, 1, 7, 0, 1, 8]
    }
    pub(crate) fn frame(key: bool) -> Vec<u8> {
        vec![2, u8::from(key), 0, 0, 0, 0, 0, 0, 0, 5, 0, 0, 0, 1, 9]
    }
    fn closed() -> Input {
        Input::Closed {
            code: None,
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
    fn frames(e: &Effects) -> usize {
        e.iter()
            .filter(|e| matches!(e, Effect::Show(VideoOut::Frame(_))))
            .count()
    }
    fn live(relay: bool) -> Video {
        let mut v = Video::new("A/1".into(), relay, DeviceProfile::Focus);
        v.start(0);
        v.input(Input::Opened, 0);
        v.input(Input::Binary(format(4)), 0);
        v.input(Input::Binary(frame(true)), 0);
        assert_eq!(v.state, VideoState::Live);
        v
    }

    #[test]
    fn tiles_ask_for_less_than_the_focused_screen() {
        for relay in [false, true] {
            let [focus, tile, peek] = [
                DeviceProfile::Focus,
                DeviceProfile::Tile,
                DeviceProfile::Peek,
            ]
            .map(|p| rate(p, relay));
            assert!(tile.0 < focus.0 && tile.1 < focus.1);
            assert!(peek.0 <= tile.0 && peek.2 <= tile.2);
            // Never less than the daemon accepts.
            assert!(peek.0 >= 5 && peek.1 >= 400_000 && peek.2 >= 0.25);
        }
        assert_eq!(rate(DeviceProfile::Focus, false).0, 60);
        assert_eq!(rate(DeviceProfile::Focus, true).0, 30);
    }

    /// Written from `isLocalHost`.
    #[test]
    fn local_hosts() {
        let l = |h: &str| is_local_network_host(Some(h.into()));
        for yes in [
            "localhost",
            "Mini.local",
            "::1",
            "fe80::1",
            "10.0.0.1",
            "127.0.0.1",
            "192.168.1.9",
            "172.16.0.1",
            "172.31.0.1",
            "169.254.1.1",
            "100.64.0.1",
            "100.127.0.1",
        ] {
            assert!(l(yes), "{yes}");
        }
        for no in [
            "",
            "example.com",
            "172.32.0.1",
            "100.128.0.1",
            "8.8.8.8",
            "10.0.1",
        ] {
            assert!(!l(no), "{no}");
        }
        assert!(!is_local_network_host(None));
    }

    /// The rest is written from `DeviceVideoStream.swift`.
    #[test]
    fn the_address_carries_the_rate() {
        let mut v = Video::new("A/1".into(), true, DeviceProfile::Tile);
        let Effect::Open { path, query } = &v.start(0)[0] else {
            panic!()
        };
        assert_eq!(path, "/api/devices/A%2F1/stream");
        let q: Vec<_> = query
            .iter()
            .map(|q| format!("{}={}", q.name, q.value))
            .collect();
        assert_eq!(q, ["fps=8", "bitrate=400000", "scale=0.25", "tile=1"]);
    }

    #[test]
    fn no_picture_in_six_seconds_gives_up() {
        let mut v = Video::new("a".into(), false, DeviceProfile::Focus);
        v.start(0);
        v.input(Input::Opened, 10);
        assert_eq!(sent(&v.input(Input::Tick, 2_010)).len(), 1);
        v.input(Input::Tick, 6_000);
        assert_eq!(
            v.state,
            VideoState::Unavailable(Some("No video from the host.".into()))
        );
        assert_eq!(v.deadline(), None);
        assert_eq!(v.input(Input::Binary(format(4)), 6_001), vec![]);
    }

    #[test]
    fn one_new_try_after_a_cut() {
        let mut v = live(false);
        assert!(matches!(v.input(closed(), 1)[0], Effect::Open { .. }));
        assert_eq!(v.state, VideoState::Connecting);
        v.input(closed(), 2);
        assert_eq!(v.state, VideoState::Unavailable(None));
        let mut v = live(false);
        v.input(
            Input::Text(r#"{"type":"unavailable","reason":"off"}"#.into()),
            1,
        );
        assert_eq!(v.state, VideoState::Unavailable(Some("off".into())));
    }

    #[test]
    fn a_slow_link_lowers_the_rate_once_per_place() {
        let mut v = live(false);
        let pong = || Input::Text(r#"{"type":"pong","t":0}"#.into());
        assert_eq!(sent(&v.input(pong(), 250)).len(), 0);
        assert_eq!(
            sent(&v.input(pong(), 251)),
            [r#"{"bitrate":900000,"fps":20,"scale":0.75,"type":"rate"}"#]
        );
        assert_eq!(sent(&v.input(pong(), 900)).len(), 0);
        assert_eq!(v.rtt_ms, Some(900));
        assert_eq!(
            sent(&v.set_profile(DeviceProfile::Peek)),
            [r#"{"bitrate":400000,"fps":5,"scale":0.25,"tile":true,"type":"rate"}"#]
        );
        assert_eq!(sent(&v.input(pong(), 900)).len(), 0, "already slow enough");
        assert_eq!(v.set_profile(DeviceProfile::Peek), vec![]);
    }

    #[test]
    fn packets_touches_and_a_lost_decoder() {
        let mut v = Video::new("a".into(), false, DeviceProfile::Focus);
        v.start(0);
        assert_eq!(
            frames(&v.input(Input::Binary(frame(true)), 0)),
            0,
            "no format yet"
        );
        assert_eq!(
            v.input(Input::Binary(vec![1, 0, 4, 0, 9, 1, 0, 1, 7]), 0),
            vec![]
        );
        v.input(Input::Binary(format(4)), 0);
        assert_eq!(v.size, Some((4, 9)));
        assert_eq!(frames(&v.input(Input::Binary(frame(false)), 0)), 1);
        v.input(Input::Text(r#"{"type":"hello","hid":true}"#.into()), 0);
        assert!(v.direct_touch);
        let t = DeviceTouch {
            phase: DeviceTouchPhase::Move,
            x: 0.5,
            y: 1.0,
        };
        assert_eq!(
            sent(&v.touch(t)),
            [r#"{"phase":"move","type":"touch","x":0.5,"y":1}"#]
        );
        assert_eq!(sent(&v.decoder_lost()), [r#"{"type":"keyframe"}"#]);
        assert_eq!(frames(&v.input(Input::Binary(frame(false)), 0)), 0);
        assert_eq!(frames(&v.input(Input::Binary(frame(true)), 0)), 1);
        assert_eq!(v.stop(), vec![Effect::Close]);
        assert_eq!(v.touch(t), vec![]);
    }
}
