//! Messages of the stream (`DesktopPackets.swift`). Binary: `[u8 kind][payload]`, one packet per
//! message, big endian. Text: JSON `hello`, `state`, `pong`.

use serde_json::{Map, Value};

use crate::logic::swift;
use crate::logic::viewer::ViewPoint;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum DesktopCodec {
    H264,
    Hevc,
}

impl DesktopCodec {
    /// SPS and PPS for H.264; VPS, SPS and PPS for HEVC.
    fn parameter_sets(self) -> usize {
        match self {
            DesktopCodec::H264 => 2,
            DesktopCodec::Hevc => 3,
        }
    }

    pub(crate) fn name(self) -> &'static str {
        match self {
            DesktopCodec::H264 => "h264",
            DesktopCodec::Hevc => "hevc",
        }
    }
}

/// How to set up the decoder. A new one comes before the frames that need it.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DesktopFormat {
    pub codec: DesktopCodec,
    pub width: u32,
    pub height: u32,
    /// In the order of the codec: SPS, PPS, or VPS, SPS, PPS. Without start codes.
    pub parameter_sets: Vec<Vec<u8>>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DesktopFrame {
    pub keyframe: bool,
    /// Capture time in microseconds, clock of the Mac.
    pub capture_time_us: u64,
    /// NAL units, each after its length on 4 bytes, big endian (AVCC, HVCC).
    pub nal: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq)]
pub(crate) enum DesktopPacket {
    Format(DesktopFormat),
    Frame(DesktopFrame),
    Clipboard(String),
    /// Pointer of the Mac, 0 to 1 in the captured display.
    Cursor(ViewPoint),
}

/// A display of the Mac.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DesktopDisplay {
    pub id: u32,
    pub name: String,
    pub width: i64,
    pub height: i64,
    pub main: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ServerState {
    Disabled,
    WaitingConsent,
    Live,
    Denied,
    NotAllowed,
    Locked,
    PermissionMissing,
    Unavailable,
    Stopped,
}

/// What the device shows while the Mac has not answered.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct WaitInfo {
    /// Empty: older daemon.
    pub mac: String,
    /// 0: unknown.
    pub timeout_ms: i64,
    pub remaining_ms: i64,
    /// The device is already allowed: the Mac asks each time.
    pub known: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub(crate) enum ServerMessage {
    Hello {
        displays: Vec<DesktopDisplay>,
        display: Option<u32>,
    },
    State {
        state: ServerState,
        message: Option<String>,
        reason: Option<String>,
        wait: Option<WaitInfo>,
    },
    Pong {
        t: f64,
    },
}

pub(crate) fn be(bytes: &[u8]) -> u64 {
    bytes.iter().fold(0, |n, b| n << 8 | u64::from(*b))
}

/// Takes `n` bytes from the front.
pub(crate) fn take<'a>(b: &mut &'a [u8], n: usize) -> Option<&'a [u8]> {
    let (head, rest) = b.split_at_checked(n)?;
    *b = rest;
    Some(head)
}

/// `None`: unknown kind or damaged packet.
pub(crate) fn parse(message: &[u8]) -> Option<DesktopPacket> {
    let (kind, payload) = message.split_first()?;
    match kind {
        1 => parse_format(payload).map(DesktopPacket::Format),
        2 => parse_frame(payload).map(DesktopPacket::Frame),
        4 => parse_cursor(payload).map(DesktopPacket::Cursor),
        5 => String::from_utf8(payload.to_vec())
            .ok()
            .map(DesktopPacket::Clipboard),
        _ => None,
    }
}

fn parse_cursor(b: &[u8]) -> Option<ViewPoint> {
    let axis = |b: &[u8]| be(b) as f64 / 65535.0;
    (b.len() == 4).then(|| ViewPoint::new(axis(&b[..2]), axis(&b[2..])))
}

fn parse_format(mut b: &[u8]) -> Option<DesktopFormat> {
    let head = take(&mut b, 6)?;
    let codec = match head[0] {
        1 => DesktopCodec::H264,
        2 => DesktopCodec::Hevc,
        _ => return None,
    };
    let (width, height) = (be(&head[1..3]) as u32, be(&head[3..5]) as u32);
    let mut parameter_sets = vec![];
    for _ in 0..head[5] {
        let n = be(take(&mut b, 2)?) as usize;
        if n == 0 {
            return None;
        }
        parameter_sets.push(take(&mut b, n)?.to_vec());
    }
    (parameter_sets.len() >= codec.parameter_sets() && width > 0 && height > 0).then_some(
        DesktopFormat {
            codec,
            width,
            height,
            parameter_sets,
        },
    )
}

fn parse_frame(b: &[u8]) -> Option<DesktopFrame> {
    let (head, nal) = b.split_at_checked(9)?;
    nal_units_fit(nal).then(|| DesktopFrame {
        keyframe: head[0] & 1 == 1,
        capture_time_us: be(&head[1..]),
        nal: nal.to_vec(),
    })
}

/// The lengths cover the block exactly, and there is at least one unit.
pub(crate) fn nal_units_fit(mut b: &[u8]) -> bool {
    if b.is_empty() {
        return false;
    }
    while !b.is_empty() {
        let unit = take(&mut b, 4)
            .map(|n| be(n) as usize)
            .filter(|n| *n > 0)
            .and_then(|n| take(&mut b, n));
        if unit.is_none() {
            return false;
        }
    }
    true
}

/// One display of `hello` and of `/api/desktop/status`; `None` without an id.
pub(crate) fn display(v: &Value) -> Option<DesktopDisplay> {
    let o = v.as_object()?;
    let id = u32::try_from(
        o.get("id")
            .filter(|v| v.is_number())
            .and_then(swift::as_int)?,
    )
    .ok()?;
    let side = |key: &str| {
        let v = o.get(key).filter(|v| v.is_number());
        v.and_then(swift::as_int).unwrap_or(0)
    };
    Some(DesktopDisplay {
        id,
        name: swift::str_of(o, "name").map_or_else(|| format!("Display {id}"), str::to_string),
        width: side("width"),
        height: side("height"),
        main: o.get("main").and_then(Value::as_bool).unwrap_or(false),
    })
}

/// The whole list, or nothing when one entry is unreadable.
pub(crate) fn displays(v: Option<&Value>) -> Vec<DesktopDisplay> {
    v.and_then(Value::as_array)
        .and_then(|list| list.iter().map(display).collect())
        .unwrap_or_default()
}

/// `NSNumber.intValue`: a fraction is cut.
fn number(o: &Map<String, Value>, key: &str) -> Option<f64> {
    match o.get(key)? {
        Value::Bool(b) => Some(f64::from(u8::from(*b))),
        v => v.as_f64(),
    }
}

pub(crate) fn parse_text(text: &str) -> Option<ServerMessage> {
    let o = swift::json_object(text)?;
    match swift::str_of(&o, "type")? {
        "hello" => Some(ServerMessage::Hello {
            displays: displays(o.get("displays")),
            display: number(&o, "display").map(|n| n as u32),
        }),
        "state" => {
            let state = match swift::str_of(&o, "state")? {
                "disabled" => ServerState::Disabled,
                "waiting_consent" => ServerState::WaitingConsent,
                "live" => ServerState::Live,
                "denied" => ServerState::Denied,
                "not_allowed" => ServerState::NotAllowed,
                "locked" => ServerState::Locked,
                "permission_missing" => ServerState::PermissionMissing,
                "unavailable" => ServerState::Unavailable,
                "stopped" => ServerState::Stopped,
                _ => return None,
            };
            let own = |key: &str| swift::str_of(&o, key).map(str::to_string);
            let wait = (state == ServerState::WaitingConsent).then(|| {
                let timeout_ms = number(&o, "timeout_ms").unwrap_or(0.0) as i64;
                WaitInfo {
                    mac: own("mac").unwrap_or_default(),
                    timeout_ms,
                    remaining_ms: number(&o, "remaining_ms").map_or(timeout_ms, |n| n as i64),
                    known: o.get("known").and_then(swift::as_bool).unwrap_or(true),
                }
            });
            Some(ServerMessage::State {
                state,
                message: own("message"),
                reason: own("reason"),
                wait,
            })
        }
        "pong" => Some(ServerMessage::Pong {
            t: number(&o, "t").unwrap_or(0.0),
        }),
        _ => None,
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    pub(crate) fn format_packet(codec: u8, w: u16, h: u16, sets: &[&[u8]]) -> Vec<u8> {
        let mut b = vec![1, codec];
        b.extend(w.to_be_bytes());
        b.extend(h.to_be_bytes());
        b.push(sets.len() as u8);
        for s in sets {
            b.extend((s.len() as u16).to_be_bytes());
            b.extend(*s);
        }
        b
    }

    pub(crate) fn frame_packet(key: bool, time: u64, nals: &[&[u8]]) -> Vec<u8> {
        let mut b = vec![2, u8::from(key)];
        b.extend(time.to_be_bytes());
        for n in nals {
            b.extend((n.len() as u32).to_be_bytes());
            b.extend(*n);
        }
        b
    }

    #[test]
    fn hevc_format_carries_vps_sps_pps() {
        let sets: [&[u8]; 3] = [&[0x40, 0x01], &[0x42, 0x01, 0x01], &[0x44, 0x01]];
        assert_eq!(
            parse(&format_packet(2, 2880, 1800, &sets)),
            Some(DesktopPacket::Format(DesktopFormat {
                codec: DesktopCodec::Hevc,
                width: 2880,
                height: 1800,
                parameter_sets: sets.iter().map(|s| s.to_vec()).collect(),
            }))
        );
    }

    #[test]
    fn h264_format_carries_sps_pps() {
        let Some(DesktopPacket::Format(f)) = parse(&format_packet(
            1,
            1280,
            800,
            &[&[0x67, 0x42], &[0x68, 0xCE]],
        )) else {
            panic!("not a format")
        };
        assert_eq!(
            (f.codec, f.width, f.height),
            (DesktopCodec::H264, 1280, 800)
        );
        assert_eq!(f.parameter_sets.len(), 2);
    }

    #[test]
    fn format_refuses_missing_sets_unknown_codec_and_truncation() {
        assert_eq!(parse(&format_packet(2, 10, 10, &[&[1], &[2]])), None);
        assert_eq!(parse(&format_packet(9, 10, 10, &[&[1], &[2], &[3]])), None);
        assert_eq!(parse(&format_packet(1, 10, 10, &[&[1], &[]])), None);
        assert_eq!(parse(&format_packet(1, 0, 10, &[&[1], &[2]])), None);
        let mut d = format_packet(1, 10, 10, &[&[1, 2, 3], &[4, 5]]);
        d.pop();
        assert_eq!(parse(&d), None);
        assert_eq!(parse(&[]), None);
        assert_eq!(parse(&[7, 1, 2]), None);
    }

    #[test]
    fn frame_flags_time_and_nal_units() {
        let d = frame_packet(true, 0x0102_0304_0506_0708, &[&[0x26, 0x01, 0xAF], &[2, 1]]);
        let Some(DesktopPacket::Frame(f)) = parse(&d) else {
            panic!("not a frame")
        };
        assert!(f.keyframe);
        assert_eq!(f.capture_time_us, 0x0102_0304_0506_0708);
        // The length prefixes stay, as the decoder wants them.
        assert_eq!(f.nal, [0, 0, 0, 3, 0x26, 0x01, 0xAF, 0, 0, 0, 2, 2, 1]);
        let Some(DesktopPacket::Frame(p)) = parse(&frame_packet(false, 5, &[&[9]])) else {
            panic!("not a frame")
        };
        assert!(!p.keyframe);
        assert_eq!(p.capture_time_us, 5);
    }

    #[test]
    fn frame_refuses_bad_lengths() {
        let mut d = frame_packet(true, 1, &[&[1, 2, 3]]);
        d.pop();
        assert_eq!(parse(&d), None);
        assert_eq!(parse(&[2, 1, 0, 0, 0, 0, 0, 0, 0, 1]), None);
        assert_eq!(parse(&frame_packet(true, 1, &[&[]])), None);
    }

    #[test]
    fn cursor_and_clipboard_packets() {
        assert_eq!(
            parse(&[4, 0xFF, 0xFF, 0, 0]),
            Some(DesktopPacket::Cursor(ViewPoint::new(1.0, 0.0)))
        );
        assert_eq!(parse(&[4, 0x80, 0]), None);
        let mut d = vec![5];
        d.extend("héllo".bytes());
        assert_eq!(parse(&d), Some(DesktopPacket::Clipboard("héllo".into())));
        assert_eq!(parse(&[5, 0xFF]), None);
    }

    fn state(
        text: &str,
    ) -> (
        ServerState,
        Option<String>,
        Option<String>,
        Option<WaitInfo>,
    ) {
        match parse_text(text) {
            Some(ServerMessage::State {
                state,
                message,
                reason,
                wait,
            }) => (state, message, reason, wait),
            other => panic!("{other:?}"),
        }
    }

    #[test]
    fn text_messages() {
        let hello = r#"{"type":"hello","display":2,"displays":[
            {"id":1,"name":"Built-in","width":1512,"height":982,"main":true},{"id":2}]}"#;
        let Some(ServerMessage::Hello { displays, display }) = parse_text(hello) else {
            panic!("no hello")
        };
        assert_eq!(display, Some(2));
        assert_eq!((displays[0].width, displays[0].main), (1512, true));
        assert_eq!(
            displays[1],
            DesktopDisplay {
                id: 2,
                name: "Display 2".into(),
                width: 0,
                height: 0,
                main: false
            }
        );
        // One unreadable display: no list at all.
        assert_eq!(
            parse_text(r#"{"type":"hello","displays":[{"id":1},{"name":"x"}]}"#),
            Some(ServerMessage::Hello {
                displays: vec![],
                display: None
            })
        );
        let s = state(r#"{"type":"state","state":"permission_missing","message":"x"}"#);
        assert_eq!(
            (s.0, s.1.as_deref()),
            (ServerState::PermissionMissing, Some("x"))
        );
        let s = state(r#"{"type":"state","state":"not_allowed","message":"m"}"#);
        assert_eq!((s.0, s.1.as_deref()), (ServerState::NotAllowed, Some("m")));
        assert_eq!(
            parse_text(r#"{"type":"pong","t":12.5}"#),
            Some(ServerMessage::Pong { t: 12.5 })
        );
        for ignored in [
            r#"{"type":"state","state":"bogus"}"#,
            r#"{"type":"other"}"#,
            "[]",
            "x",
        ] {
            assert_eq!(parse_text(ignored), None);
        }
    }

    #[test]
    fn waiting_state_carries_the_mac_and_the_deadline() {
        let s = state(
            r#"{"type":"state","state":"waiting_consent","mac":"Studio","timeout_ms":120000,"remaining_ms":90000,"known":false}"#,
        );
        assert_eq!(
            s.3,
            Some(WaitInfo {
                mac: "Studio".into(),
                timeout_ms: 120_000,
                remaining_ms: 90_000,
                known: false
            })
        );
        assert_eq!(state(r#"{"type":"state","state":"live"}"#).3, None);
        // An older daemon: no details, still waiting.
        assert_eq!(
            state(r#"{"type":"state","state":"waiting_consent"}"#).3,
            Some(WaitInfo {
                mac: String::new(),
                timeout_ms: 0,
                remaining_ms: 0,
                known: true
            })
        );
        let s = state(r#"{"type":"state","state":"denied","reason":"timeout"}"#);
        assert_eq!(s.2.as_deref(), Some("timeout"));
    }
}
