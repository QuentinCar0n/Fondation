//! Bookkeeping of the resumable mux (v2), as the daemon keeps it in `cloud_mux.rs` and
//! FondationKit in `RelayMux.swift`.
//!
//! Every reliable frame (anything but ACK) gets an implicit sequence number and stays buffered
//! until the daemon acknowledges it. A new Noise channel resumes the session: each side says how
//! many reliable frames it received and the other one sends the rest again, in order. Pure
//! value type: it never touches a socket.

use std::collections::VecDeque;

use serde_json::{Value, json};

use super::mux::{FrameKind, decode_frame, encode_frame};

/// Highest mux version this client speaks.
pub(crate) const MUX_VERSION: u64 = 2;
/// Unacknowledged bytes after which local readers pause (the daemon's `MAX_UNACKED_BYTES`).
pub(crate) const MAX_UNACKED_BYTES: usize = 8 << 20;
/// An ACK leaves after this many received frames (or after `ACK_DELAY`).
pub(crate) const ACK_EVERY: u32 = 32;
pub(crate) const ACK_DELAY: std::time::Duration = std::time::Duration::from_millis(150);

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Incoming {
    /// An ACK, consumed here.
    Ack,
    /// A reliable frame to dispatch. Unknown kinds are counted (the daemon sequenced them) and
    /// the caller ignores them.
    Frame {
        kind: FrameKind,
        stream: u32,
        body: Vec<u8>,
    },
    /// Too short to be a frame: ignored, not counted (as the daemon does).
    Ignored,
}

#[derive(Default)]
pub(crate) struct MuxState {
    session: Option<String>,
    resumable: bool,
    tx_seq: u64,
    rx_count: u64,
    unacked: VecDeque<(u64, Vec<u8>)>,
    unacked_bytes: usize,
    since_ack: u32,
}

impl MuxState {
    pub fn has_session(&self) -> bool {
        self.session.is_some()
    }

    pub fn resumable(&self) -> bool {
        self.resumable
    }

    #[cfg(test)]
    pub fn rx_count(&self) -> u64 {
        self.rx_count
    }

    #[cfg(test)]
    pub fn unacked_bytes(&self) -> usize {
        self.unacked_bytes
    }

    pub fn since_ack(&self) -> u32 {
        self.since_ack
    }

    pub fn over_window(&self) -> bool {
        self.resumable && self.unacked_bytes >= MAX_UNACKED_BYTES
    }

    /// Fields of the handshake hello (message 1 payload).
    pub fn hello(&self) -> Value {
        let mut h = json!({ "client": "fondation-core", "mux": MUX_VERSION });
        if let Some(s) = &self.session {
            h["resume"] = json!(s);
            h["rx"] = json!(self.rx_count);
        }
        h
    }

    /// Registers an outgoing reliable frame and returns its plaintext.
    pub fn outgoing(&mut self, stream: u32, kind: FrameKind, body: &[u8]) -> Vec<u8> {
        let plain = encode_frame(stream, kind, body);
        if self.resumable {
            self.tx_seq += 1;
            self.unacked_bytes += plain.len();
            self.unacked.push_back((self.tx_seq, plain.clone()));
        }
        plain
    }

    /// Classifies one decrypted frame from the daemon and updates the counters.
    pub fn incoming(&mut self, plain: &[u8]) -> Incoming {
        let Ok((stream, kind, body)) = decode_frame(plain) else {
            return Incoming::Ignored;
        };
        if kind == FrameKind::Ack {
            if self.resumable && body.len() >= 8 {
                let mut b = [0u8; 8];
                b.copy_from_slice(&body[..8]);
                self.trim(u64::from_be_bytes(b));
            }
            return Incoming::Ack;
        }
        if self.resumable {
            self.rx_count += 1;
            self.since_ack += 1;
        }
        Incoming::Frame { kind, stream, body }
    }

    /// Plaintext of an ACK for everything received so far.
    pub fn ack_frame(&mut self) -> Vec<u8> {
        self.since_ack = 0;
        encode_frame(0, FrameKind::Ack, &self.rx_count.to_be_bytes())
    }

    /// Applies the daemon's handshake reply. `resumed` false means the session (if there was
    /// one) is gone: every local stream must end. `retransmit` are the plaintexts to send again,
    /// in order, before anything new.
    pub fn accept(&mut self, reply: &Value) -> (bool, Vec<Vec<u8>>) {
        let version = reply["mux"].as_u64().unwrap_or(1);
        let Some(sid) = reply["session"].as_str().filter(|_| version >= 2) else {
            self.forget();
            return (false, Vec::new());
        };
        let resumed =
            reply["resumed"].as_bool().unwrap_or(false) && self.session.as_deref() == Some(sid);
        if !resumed {
            self.reset();
        }
        self.session = Some(sid.to_string());
        self.resumable = true;
        self.trim(reply["rx"].as_u64().unwrap_or(0));
        let pending = self.unacked.iter().map(|(_, p)| p.clone()).collect();
        (resumed, pending)
    }

    /// Forgets the session (v1 daemon, account changed).
    pub fn forget(&mut self) {
        self.reset();
        self.session = None;
        self.resumable = false;
    }

    fn reset(&mut self) {
        self.tx_seq = 0;
        self.rx_count = 0;
        self.unacked.clear();
        self.unacked_bytes = 0;
        self.since_ack = 0;
    }

    fn trim(&mut self, acked: u64) {
        while self.unacked.front().is_some_and(|(seq, _)| *seq <= acked) {
            if let Some((_, p)) = self.unacked.pop_front() {
                self.unacked_bytes -= p.len();
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn v2_reply(session: &str, resumed: bool, rx: u64) -> Value {
        json!({"status":"ok","mux":2,"session":session,"resumed":resumed,"rx":rx})
    }

    #[test]
    fn hello_carries_resume_only_with_a_session() {
        let mut m = MuxState::default();
        assert_eq!(m.hello(), json!({"client":"fondation-core","mux":2}));
        m.accept(&v2_reply("ab", false, 0));
        m.incoming(&encode_frame(1, FrameKind::Data, b"x"));
        assert_eq!(m.hello()["resume"], "ab");
        assert_eq!(m.hello()["rx"], 1);
    }

    #[test]
    fn frames_are_buffered_until_acked_and_resent_on_resume() {
        let mut m = MuxState::default();
        m.accept(&v2_reply("s1", false, 0));
        let a = m.outgoing(1, FrameKind::Open, b"");
        let b = m.outgoing(1, FrameKind::Data, b"hello");
        let c = m.outgoing(1, FrameKind::Data, b"world");
        assert_eq!(m.unacked_bytes(), a.len() + b.len() + c.len());
        // The daemon acknowledges the first frame.
        let ack = encode_frame(0, FrameKind::Ack, &1u64.to_be_bytes());
        assert_eq!(m.incoming(&ack), Incoming::Ack);
        assert_eq!(m.unacked_bytes(), b.len() + c.len());
        // New channel: the daemon says it received 2 frames; only the third goes out again.
        let (resumed, again) = m.accept(&v2_reply("s1", true, 2));
        assert!(resumed);
        assert_eq!(again, vec![c]);
    }

    #[test]
    fn unknown_session_resets_and_reports_not_resumed() {
        let mut m = MuxState::default();
        m.accept(&v2_reply("s1", false, 0));
        m.outgoing(1, FrameKind::Data, b"x");
        m.incoming(&encode_frame(1, FrameKind::Data, b"y"));
        let (resumed, again) = m.accept(&v2_reply("s2", false, 0));
        assert!(!resumed);
        assert!(again.is_empty());
        assert_eq!(m.rx_count(), 0);
        assert_eq!(m.unacked_bytes(), 0);
        // A "resumed" claim for another session id is refused as well.
        let (resumed, _) = m.accept(&v2_reply("s3", true, 0));
        assert!(!resumed);
    }

    #[test]
    fn v1_daemon_disables_sequencing() {
        let mut m = MuxState::default();
        let (resumed, again) = m.accept(&json!({"status":"ok"}));
        assert!(!resumed && again.is_empty());
        assert!(!m.resumable());
        m.outgoing(1, FrameKind::Data, b"x");
        assert_eq!(m.unacked_bytes(), 0);
        m.incoming(&encode_frame(1, FrameKind::Data, b"y"));
        assert_eq!(m.since_ack(), 0);
    }

    #[test]
    fn ack_policy_counts_every_non_ack_frame_including_unknown_kinds() {
        let mut m = MuxState::default();
        m.accept(&v2_reply("s", false, 0));
        for _ in 0..3 {
            m.incoming(&encode_frame(9, FrameKind::Unknown(77), b"z"));
        }
        assert_eq!(m.since_ack(), 3);
        assert_eq!(m.rx_count(), 3);
        let ack = m.ack_frame();
        assert_eq!(
            decode_frame(&ack).unwrap(),
            (0, FrameKind::Ack, 3u64.to_be_bytes().to_vec())
        );
        assert_eq!(m.since_ack(), 0);
        // Too short: ignored and not counted.
        assert_eq!(m.incoming(&[2, 0]), Incoming::Ignored);
        assert_eq!(m.rx_count(), 3);
    }

    #[test]
    fn window_closes_at_the_daemon_limit() {
        let mut m = MuxState::default();
        m.accept(&v2_reply("s", false, 0));
        let chunk = vec![0u8; 16 * 1024];
        while !m.over_window() {
            m.outgoing(1, FrameKind::Data, &chunk);
        }
        assert!(m.unacked_bytes() >= MAX_UNACKED_BYTES);
        let n = m.tx_seq;
        m.incoming(&encode_frame(0, FrameKind::Ack, &n.to_be_bytes()));
        assert!(!m.over_window());
    }
}
