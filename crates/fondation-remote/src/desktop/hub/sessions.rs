//! Viewers and sessions of the remote desktop: joining, the approval request and its answer,
//! going live, leaving, stop all, the shared capture settings and keyframe requests (spec
//! section 6).

use std::time::Instant;

use jumpspace_policy::stream::KeyframeDecision;
use serde_json::{Value, json};
use tokio::sync::mpsc;

use super::*;
use crate::desktop::settings::AllowedDevice;
use crate::sim_stream::{Want, combine_wants};

/// Where the answer to an approval request came from (logs; the helper is not told about its
/// own answers).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Source {
    /// The helper's floating panel.
    Helper,
    /// The Mac app (notification, banner or settings) through `POST /api/desktop/requests/answer`.
    Mac,
    /// The viewer's own deadline.
    Timer,
}

impl Source {
    fn as_str(self) -> &'static str {
        match self {
            Source::Helper => "helper",
            Source::Mac => "mac",
            Source::Timer => "timer",
        }
    }
}

impl Desktop {
    /// Registers a viewer: asks for approval on the Mac when `req.ask`, else makes it live at
    /// once. `None` when remote desktop was turned off meanwhile.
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
        if req.ask && req.device_id.is_some() {
            // One open request per device: a newer one (Ask again, a reconnect) replaces it, so
            // the Mac never stacks panels for the same device.
            let mut replaced = Vec::new();
            for v in st.viewers.values_mut() {
                if v.asking && v.device_id == req.device_id {
                    v.asking = false;
                    replaced.push(v.session.clone());
                    let _ = v
                        .ctl
                        .send(Ctl::Close("stopped", Some(REPLACED.to_string())));
                }
            }
            for session in replaced {
                send(&st, json!({ "type": "consent_cancel", "session": session }));
            }
        }
        st.viewers.insert(
            id,
            Viewer {
                session: session.clone(),
                device: req.device.clone(),
                device_id: req.device_id.clone(),
                platform: req.platform.clone(),
                asking: req.ask,
                known: req.known,
                asked_ms: unix_ms(),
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
        if req.ask {
            tracing::info!(
                device = %req.device, via = req.via.as_str(), known = req.known,
                "desktop_consent_asked"
            );
            send(
                &st,
                json!({
                    "type": "consent", "session": session, "device": req.device,
                    "timeout_ms": self.cfg.consent_timeout.as_millis() as u64,
                    "can_always": req.device_id.is_some(), "known": req.known,
                    "platform": req.platform,
                }),
            );
        } else {
            self.go_live(&mut st, id);
        }
        Some(Joined {
            id,
            session,
            hello,
            ask: req.ask,
        })
    }

    /// Answers the approval request of `session` once: the first answer wins, a later one (or
    /// one for a session that is gone) returns false. "Always allow" adds the Connect device to
    /// the allowed list without asking again, replacing `replace` or else the older entry of the
    /// same name ([`Desktop::stale_entry`], the device before a reinstall); without a Connect
    /// device it counts as "Allow once". The other places that show the request are told to
    /// close it.
    pub fn answer(
        &self,
        session: &str,
        decision: Decision,
        replace: Option<&str>,
        source: Source,
    ) -> bool {
        let target = {
            let st = self.state.lock();
            st.viewers
                .iter()
                .find(|(_, v)| v.session == session && v.asking)
                .map(|(k, v)| {
                    (
                        *k,
                        v.device_id.clone(),
                        v.device.clone(),
                        v.platform.clone(),
                    )
                })
        };
        let Some((vid, device_id, device, platform)) = target else {
            return false;
        };
        let mut decision = decision;
        if decision == Decision::Always {
            decision = Decision::Once;
            if let Some(id) = &device_id {
                let mut allowed = AllowedDevice::new(id.clone(), device.clone());
                allowed.platform = platform;
                allowed.ask = false;
                let replace = match replace {
                    Some(r) => Some(r.to_string()),
                    None => self.stale_entry(id, &device).map(|d| d.id),
                };
                let patch = SettingsPatch {
                    allow_device: Some(allowed),
                    revoke_device: replace.filter(|r| r != id),
                    ..Default::default()
                };
                match self.update_settings(patch) {
                    Ok(_) => decision = Decision::Always,
                    // Still let this session in: the person at the Mac allowed it.
                    Err(e) => tracing::warn!(error = %e, "desktop_settings_save_failed"),
                }
            }
        }
        let mut st = self.state.lock();
        let Some(v) = st.viewers.get_mut(&vid).filter(|v| v.asking) else {
            return false;
        };
        v.asking = false;
        tracing::info!(
            device = %v.device, via = v.via.as_str(), decision = decision.as_str(),
            source = source.as_str(), "desktop_consent_answered"
        );
        match decision {
            Decision::Once | Decision::Always => self.go_live(&mut st, vid),
            Decision::Deny => {
                let _ = v.ctl.send(Ctl::Close("denied", Some(DECLINED.to_string())));
            }
            Decision::Timeout => {
                let _ = v
                    .ctl
                    .send(Ctl::Close("denied", Some(NO_ANSWER.to_string())));
            }
        }
        if source != Source::Helper {
            send(&st, json!({ "type": "consent_cancel", "session": session }));
        }
        true
    }

    /// An allowed device with the same name as `device` and another id: most likely the same
    /// device before a reinstall gave it a new Connect identity.
    pub fn stale_entry(&self, device_id: &str, device: &str) -> Option<AllowedDevice> {
        self.settings
            .lock()
            .devices
            .iter()
            .find(|d| d.id != device_id && d.name.eq_ignore_ascii_case(device))
            .cloned()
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
        if v.asking {
            // The viewer gave up: the panel on the Mac goes away.
            tracing::info!(device = %v.device, via = v.via.as_str(), "desktop_consent_cancelled");
            send(
                &st,
                json!({ "type": "consent_cancel", "session": v.session }),
            );
        }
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

/// Message of the `not_allowed` state (a revoked device, or a tunnel stream without one).
pub const NOT_ALLOWED: &str = "This device is no longer allowed to control the Mac.";
/// Message of the `denied` state after Deny on the Mac.
pub const DECLINED: &str = "Declined on the Mac.";
/// Message of the `stopped` state of a request replaced by a newer one of the same device.
pub const REPLACED: &str = "A newer request from this device replaced this one.";
/// Message of the `denied` state when nobody answered on the Mac in time.
pub const NO_ANSWER: &str = "No answer on the Mac.";
