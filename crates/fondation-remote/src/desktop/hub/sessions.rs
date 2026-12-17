//! Viewers and sessions of the remote desktop: joining, consent, going live, leaving, stop all,
//! the shared capture settings and keyframe requests (spec section 6).

use std::time::Instant;

use jumpspace_policy::stream::KeyframeDecision;
use serde_json::{Value, json};
use tokio::sync::mpsc;

use super::*;
use crate::sim_stream::{Want, combine_wants};

impl Desktop {
    /// Registers a viewer: asks for consent, or makes it live at once. `None` when remote
    /// desktop was turned off meanwhile.
    pub fn add_viewer(
        &self,
        req: ViewerRequest,
        ctl: mpsc::UnboundedSender<Ctl>,
    ) -> Option<Joined> {
        let settings = self.settings();
        if !settings.enabled {
            return None;
        }
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let session = uuid::Uuid::new_v4().to_string();
        let mut st = self.state.lock();
        let hello = viewer_hello(&st, req.display);
        tracing::info!(device = %req.device, via = req.via.as_str(), "desktop_viewer_joined");
        st.viewers.insert(
            id,
            Viewer {
                session: session.clone(),
                device: req.device.clone(),
                device_id: req.device_id.clone(),
                via: req.via,
                want: req.want,
                codec: req.codec,
                display: req.display,
                live: false,
                started: Instant::now(),
                since_ms: 0,
                ctl,
            },
        );
        st.empty_since = None;
        if settings.ask_each_time {
            send(
                &st,
                json!({
                    "type": "consent", "session": session, "device": req.device,
                    "timeout_ms": self.cfg.consent_timeout.as_millis() as u64,
                }),
            );
        } else {
            self.go_live(&mut st, id);
        }
        Some(Joined {
            id,
            hello,
            ask: settings.ask_each_time,
        })
    }

    pub(super) fn go_live(&self, st: &mut State, id: u64) {
        let Some(v) = st.viewers.get_mut(&id) else {
            return;
        };
        if v.live {
            return;
        }
        v.live = true;
        v.started = Instant::now();
        v.since_ms = unix_ms();
        tracing::info!(device = %v.device, via = v.via.as_str(), "desktop_session_start");
        let _ = v.ctl.send(Ctl::Live);
        if let Some(d) = v.display {
            st.display = Some(d);
        }
        send_sessions(st);
        apply_capture(st);
    }

    /// A viewer left (or was closed).
    pub fn remove_viewer(&self, id: u64) {
        let mut st = self.state.lock();
        let Some(v) = st.viewers.remove(&id) else {
            return;
        };
        if v.live {
            log_end(&v);
            send_sessions(&st);
            apply_capture(&mut st);
        }
        if st.viewers.is_empty() {
            st.empty_since = Some(Instant::now());
        }
    }

    /// Ends every session (`POST /api/desktop/stop`, settings off). Returns how many viewers
    /// were told.
    pub fn stop_all(&self, source: &'static str) -> usize {
        let mut st = self.state.lock();
        self.close_all(&mut st, "stopped", None, source)
    }

    /// Ends the sessions of one Connect device (it was revoked). Returns how many viewers were
    /// told.
    pub fn stop_device(&self, device_id: &str) -> usize {
        let mut st = self.state.lock();
        let mut ended = false;
        let mut n = 0;
        for v in st.viewers.values_mut() {
            if v.device_id.as_deref() != Some(device_id) {
                continue;
            }
            if v.live {
                v.live = false;
                ended = true;
                log_end(v);
            }
            let _ = v
                .ctl
                .send(Ctl::Close("not_allowed", Some(NOT_ALLOWED.to_string())));
            n += 1;
        }
        if n > 0 {
            tracing::info!(viewers = n, "desktop_device_revoked");
        }
        if ended {
            send_sessions(&st);
        }
        apply_capture(&mut st);
        n
    }

    /// Ends every session and tells each viewer `state` before closing it. The capture stops at
    /// once; the viewer tasks remove themselves.
    pub(super) fn close_all(
        &self,
        st: &mut State,
        state: &'static str,
        message: Option<&str>,
        source: &'static str,
    ) -> usize {
        let mut ended = false;
        for v in st.viewers.values_mut() {
            if v.live {
                v.live = false;
                ended = true;
                log_end(v);
            }
            let _ = v.ctl.send(Ctl::Close(state, message.map(str::to_string)));
        }
        let n = st.viewers.len();
        if n > 0 {
            tracing::info!(viewers = n, source, state, "desktop_stop_all");
        }
        if ended {
            send_sessions(st);
        }
        apply_capture(st);
        n
    }

    pub fn set_want(&self, id: u64, want: Want) {
        let mut st = self.state.lock();
        let Some(v) = st.viewers.get_mut(&id) else {
            return;
        };
        v.want = want;
        if v.live {
            apply_capture(&mut st);
        }
    }

    pub fn set_display(&self, id: u64, display: u32) {
        let mut st = self.state.lock();
        let Some(v) = st.viewers.get_mut(&id) else {
            return;
        };
        v.display = Some(display);
        if v.live {
            st.display = Some(display);
            apply_capture(&mut st);
        }
    }

    /// Forwards a validated input command of a live viewer.
    pub fn send_input(&self, id: u64, cmd: Value) {
        let st = self.state.lock();
        if st.viewers.get(&id).is_some_and(|v| v.live) {
            send(&st, cmd);
        }
    }

    /// A keyframe is needed (a viewer went live, lagged or asked). Jumpspace's rule: at most one
    /// forced keyframe per 150 ms; a request inside that window is owed and served by the
    /// keeper unless a keyframe went out meanwhile.
    pub fn request_key(&self) {
        let mut st = self.state.lock();
        let Some(c) = st.capture else {
            return;
        };
        let interval = 1.0 / c.want.fps.max(1) as f64;
        let k = &mut st.keyframes;
        let decision = k
            .policy
            .request(now_secs(), k.emitted, k.last_capture, interval, false);
        if matches!(decision, KeyframeDecision::Force { .. }) {
            send(&st, json!({ "type": "keyframe" }));
        }
    }

    pub(super) fn key_due(&self) {
        let mut st = self.state.lock();
        if st.capture.is_none() {
            return;
        }
        let k = &mut st.keyframes;
        let emitted = k.emitted;
        if k.policy.deadline().is_some() && k.policy.due(now_secs(), emitted) {
            send(&st, json!({ "type": "keyframe" }));
        }
    }
}

fn log_end(v: &Viewer) {
    tracing::info!(
        device = %v.device,
        via = v.via.as_str(),
        duration_ms = v.started.elapsed().as_millis() as u64,
        "desktop_session_end"
    );
}

/// `{"type":"hello","displays":[..],"display":id}` for a viewer: the display it asked for, the
/// one in use, else the main one.
pub(super) fn viewer_hello(st: &State, asked: Option<u32>) -> String {
    let main = st
        .displays
        .iter()
        .find(|d| d["main"].as_bool() == Some(true))
        .or_else(|| st.displays.first())
        .and_then(|d| d["id"].as_u64())
        .and_then(|d| u32::try_from(d).ok());
    let display = asked.or(st.display).or(main).unwrap_or(0);
    json!({ "type": "hello", "displays": st.displays, "display": display }).to_string()
}

/// `sessions` with every live viewer, oldest first.
fn send_sessions(st: &State) {
    let mut live: Vec<&Viewer> = st.viewers.values().filter(|v| v.live).collect();
    live.sort_by_key(|v| v.started);
    let active: Vec<Value> = live
        .iter()
        .map(|v| json!({ "session": v.session, "device": v.device }))
        .collect();
    send(st, json!({ "type": "sessions", "active": active }));
}

/// Points the capture at what the live viewers need: `start` for a new capture, a new display
/// or codec, `rate` for new numbers, `stop` when nobody is live.
fn apply_capture(st: &mut State) {
    let live: Vec<&Viewer> = st.viewers.values().filter(|v| v.live).collect();
    let combined = combine_wants(live.iter().map(|v| &v.want), None);
    let codec = if live.iter().any(|v| v.codec == "h264") {
        "h264"
    } else {
        "hevc"
    };
    let Some(want) = combined else {
        if st.capture.take().is_some() {
            send(st, json!({ "type": "stop" }));
        }
        return;
    };
    let next = Capture {
        display: st.display,
        want,
        codec,
    };
    match st.capture {
        Some(c) if c == next => {}
        Some(c) if c.display == next.display && c.codec == next.codec => send(
            st,
            json!({
                "type": "rate", "fps": want.fps, "bitrate": want.bitrate, "scale": want.scale,
            }),
        ),
        _ => send(
            st,
            json!({
                "type": "start", "display": next.display, "fps": want.fps,
                "bitrate": want.bitrate, "scale": want.scale, "codec": codec,
            }),
        ),
    }
    st.capture = Some(next);
}

/// Message of the `not_allowed` state.
pub const NOT_ALLOWED: &str =
    "Allow this device on the Mac: Fondation Settings, Devices, Remote desktop.";
