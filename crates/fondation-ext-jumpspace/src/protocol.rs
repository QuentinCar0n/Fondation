//! Pure parts of the remote desktop protocol (spec sections 5.1 and 5.2): who the peer is and
//! what it gets by default, the viewer's device name, input validation and the per viewer frame
//! gate (stale frames, lag, waiting for a keyframe). Everything here is unit-tested.

use serde_json::{Value, json};

use fondation_runtime::server::local_guard::RequestAuth;
use fondation_stream::{Packet, STALE, Want};

/// Longest `text` command forwarded, in characters (longer text is cut).
pub const MAX_TEXT_CHARS: usize = 1024;
/// Largest `clipboard` command forwarded, in bytes (larger text is dropped, never cut).
pub const MAX_CLIPBOARD_BYTES: usize = 256 * 1024;
/// Largest relative pointer move in one message, in points.
const MAX_POINTER_DELTA: f64 = 4096.0;
/// Largest scroll in one message, in pixels.
const MAX_SCROLL: f64 = 10_000.0;
/// Largest magnify or rotate value in one message.
const MAX_GESTURE: f64 = 100.0;
/// Longest device name shown on the Mac, in characters.
const MAX_DEVICE_CHARS: usize = 64;

const BUTTONS: &[&str] = &["left", "right", "middle"];
const MODS: &[&str] = &["cmd", "opt", "ctrl", "shift", "fn"];
const SCROLL_PHASES: &[&str] = &["began", "changed", "ended", "none"];

/// How a viewer reached the daemon (`via` in the status sessions).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Via {
    Local,
    Token,
    Tunnel,
}

impl Via {
    /// From the guard's verdict on the request. No verdict (a router without the guard, as in
    /// tests) counts as local.
    pub fn from_auth(auth: Option<RequestAuth>) -> Via {
        match auth {
            // A paired device's own token: remote, like the tunnel.
            Some(RequestAuth::Tunnel | RequestAuth::Client(_)) => Via::Tunnel,
            Some(RequestAuth::Token) => Via::Token,
            Some(RequestAuth::NoToken) | None => Via::Local,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Via::Local => "local",
            Via::Token => "token",
            Via::Tunnel => "tunnel",
        }
    }
}

/// A viewer's first request: its query values over the peer defaults (60 fps, 12 Mbit/s, full
/// size; 30 fps, 4 Mbit/s, 0.6 through the Connect tunnel), clamped like the simulator streams.
pub fn initial_want(via: Via, fps: Option<u64>, bitrate: Option<u64>, scale: Option<f64>) -> Want {
    let (f, b, s) = match via {
        Via::Tunnel => (30, 4_000_000, 0.6),
        Via::Local | Via::Token => (60, 12_000_000, 1.0),
    };
    Want::clamped(
        Some(fps.unwrap_or(f)),
        Some(bitrate.unwrap_or(b)),
        Some(scale.unwrap_or(s)),
        false,
    )
}

/// `h264` when asked for, else `hevc` (the helper falls back to H.264 on its own).
pub fn codec_of(asked: Option<&str>) -> &'static str {
    match asked {
        Some(c) if c.eq_ignore_ascii_case("h264") => "h264",
        _ => "hevc",
    }
}

/// The client's display name, trimmed, without control characters, at most 64 characters.
pub fn device_name(asked: Option<&str>) -> String {
    let name: String = asked
        .unwrap_or("")
        .chars()
        .filter(|c| !c.is_control())
        .take(MAX_DEVICE_CHARS)
        .collect();
    let name = name.trim();
    if name.is_empty() {
        "Unknown device".to_string()
    } else {
        name.to_string()
    }
}

/// A JSON number as u64 (floats rounded, negatives refused).
pub fn as_u64(v: &Value) -> Option<u64> {
    v.as_u64().or_else(|| {
        v.as_f64()
            .filter(|f| f.is_finite() && *f >= 0.0)
            .map(|f| f.round() as u64)
    })
}

fn num(v: &Value, key: &str) -> Option<f64> {
    v.get(key)?.as_f64().filter(|f| f.is_finite())
}

fn one_of(v: &Value, allowed: &[&'static str]) -> Option<&'static str> {
    let s = v.as_str()?;
    allowed.iter().copied().find(|a| *a == s)
}

/// An optional field that must be one of `allowed` when present.
fn optional_one_of(
    v: &Value,
    key: &str,
    allowed: &[&'static str],
    default: &'static str,
) -> Option<&'static str> {
    match v.get(key) {
        None | Some(Value::Null) => Some(default),
        Some(x) => one_of(x, allowed),
    }
}

/// The names of `allowed` listed in the array `v[key]`, once each, in `allowed` order.
fn names(v: &Value, key: &str, allowed: &[&'static str]) -> Vec<&'static str> {
    let listed: Vec<&str> = v
        .get(key)
        .and_then(Value::as_array)
        .map(|a| a.iter().filter_map(Value::as_str).collect())
        .unwrap_or_default();
    allowed
        .iter()
        .copied()
        .filter(|a| listed.contains(a))
        .collect()
}

/// The helper command for one input message of a viewer, rebuilt from the known fields only and
/// clamped to the spec ranges (pure, unit-tested). `None` drops the message: unknown type,
/// missing or invalid field, out of range key code, empty text, clipboard over 256 KiB.
pub fn sanitize_input(v: &Value) -> Option<Value> {
    match v.get("type")?.as_str()? {
        "pointer" => {
            let phase = one_of(v.get("phase")?, &["move", "down", "up"])?;
            let x = num(v, "x")?.clamp(0.0, 1.0);
            let y = num(v, "y")?.clamp(0.0, 1.0);
            let button = optional_one_of(v, "button", BUTTONS, "left")?;
            let mut out = json!({
                "type": "pointer", "phase": phase, "x": x, "y": y, "button": button,
            });
            if let Some(c) = num(v, "clicks") {
                out["clicks"] = json!((c.round() as i64).clamp(1, 3));
            }
            Some(out)
        }
        "pointer_delta" => {
            let dx = num(v, "dx")?.clamp(-MAX_POINTER_DELTA, MAX_POINTER_DELTA);
            let dy = num(v, "dy")?.clamp(-MAX_POINTER_DELTA, MAX_POINTER_DELTA);
            Some(json!({
                "type": "pointer_delta", "dx": dx, "dy": dy,
                "buttons": names(v, "buttons", BUTTONS),
            }))
        }
        "scroll" => {
            let dx = num(v, "dx")?.clamp(-MAX_SCROLL, MAX_SCROLL);
            let dy = num(v, "dy")?.clamp(-MAX_SCROLL, MAX_SCROLL);
            let phase = optional_one_of(v, "phase", SCROLL_PHASES, "none")?;
            Some(json!({ "type": "scroll", "dx": dx, "dy": dy, "phase": phase }))
        }
        "key" => {
            let code = v.get("code")?.as_i64().filter(|c| (0..=127).contains(c))?;
            let down = v.get("down")?.as_bool()?;
            Some(json!({
                "type": "key", "code": code, "down": down, "mods": names(v, "mods", MODS),
            }))
        }
        "text" => {
            let text: String = v
                .get("text")?
                .as_str()?
                .chars()
                .take(MAX_TEXT_CHARS)
                .collect();
            (!text.is_empty()).then(|| json!({ "type": "text", "text": text }))
        }
        "gesture" => {
            let kind = one_of(v.get("kind")?, &["magnify", "rotate"])?;
            let value = num(v, "value")?.clamp(-MAX_GESTURE, MAX_GESTURE);
            let phase = optional_one_of(v, "phase", SCROLL_PHASES, "none")?;
            Some(json!({ "type": "gesture", "kind": kind, "value": value, "phase": phase }))
        }
        "clipboard" => {
            let text = v.get("text")?.as_str()?;
            (text.len() <= MAX_CLIPBOARD_BYTES)
                .then(|| json!({ "type": "clipboard", "text": text }))
        }
        _ => None,
    }
}

/// What a viewer does with one packet from the helper.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Admit {
    Send,
    Skip,
    /// Skip, and ask the helper for a keyframe (the viewer lost frames).
    SkipAndRequestKey,
}

/// Per viewer frame gate (pure, unit-tested). A new viewer, and one that lagged, waits for the
/// next keyframe; a frame that arrived from the helper more than [`STALE`] ago is never sent.
/// Format and clipboard packets always pass.
#[derive(Debug)]
pub struct Gate {
    want_key: bool,
}

impl Default for Gate {
    fn default() -> Self {
        Gate { want_key: true }
    }
}

impl Gate {
    /// The viewer's queue overflowed: drop everything up to the next keyframe.
    pub fn lagged(&mut self) {
        self.want_key = true;
    }

    pub fn admit(&mut self, p: &Packet) -> Admit {
        if p.kind != 2 {
            return Admit::Send;
        }
        if p.at.elapsed() > STALE {
            self.want_key = true;
            return Admit::SkipAndRequestKey;
        }
        if self.want_key && !p.is_key() {
            return Admit::Skip;
        }
        self.want_key = false;
        Admit::Send
    }
}
