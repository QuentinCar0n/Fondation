//! Mux frame layout of Fondation Connect, as `cloud_mux::frame` in the daemon:
//! `kind (1 byte) | stream id (u32, big-endian) | body`. The ACK body is the receiver's
//! cumulative frame count (u64, big-endian), see `cloud_mux.rs`.

use super::noise::MAX_PLAINTEXT;
use crate::error::ClientError;

/// Kind codes (daemon: `FRAME_*`; `FRAME_CONTROL` is 4 on the Apple side). A code this client
/// does not know decodes as `Unknown`: the mux layer ignores such frames.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum FrameKind {
    Open,
    Data,
    Close,
    Control,
    Ack,
    Unknown(u8),
}

impl FrameKind {
    fn from_byte(b: u8) -> Self {
        match b {
            1 => Self::Open,
            2 => Self::Data,
            3 => Self::Close,
            4 => Self::Control,
            5 => Self::Ack,
            other => Self::Unknown(other),
        }
    }

    fn code(self) -> u8 {
        match self {
            Self::Open => 1,
            Self::Data => 2,
            Self::Close => 3,
            Self::Control => 4,
            Self::Ack => 5,
            Self::Unknown(b) => b,
        }
    }
}

const HEADER: usize = 5;
/// Largest body one frame can carry: a Noise plaintext minus the frame header. Callers cut
/// larger DATA payloads into frames of at most this size.
pub(crate) const MAX_DATA_BODY: usize = MAX_PLAINTEXT - HEADER;

pub(crate) fn encode_frame(stream_id: u32, kind: FrameKind, body: &[u8]) -> Vec<u8> {
    let mut v = Vec::with_capacity(HEADER + body.len());
    v.push(kind.code());
    v.extend_from_slice(&stream_id.to_be_bytes());
    v.extend_from_slice(body);
    v
}

fn bad(detail: &str) -> ClientError {
    ClientError::Network {
        detail: detail.to_string(),
    }
}

pub(crate) fn decode_frame(bytes: &[u8]) -> Result<(u32, FrameKind, Vec<u8>), ClientError> {
    if bytes.len() < HEADER {
        return Err(bad("mux frame truncated"));
    }
    if bytes.len() > MAX_PLAINTEXT {
        return Err(bad("mux frame too large"));
    }
    let kind = FrameKind::from_byte(bytes[0]);
    let sid = u32::from_be_bytes([bytes[1], bytes[2], bytes[3], bytes[4]]);
    Ok((sid, kind, bytes[HEADER..].to_vec()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mux_round_trip() {
        let f = encode_frame(7, FrameKind::Data, b"abc");
        assert_eq!(
            decode_frame(&f).unwrap(),
            (7, FrameKind::Data, b"abc".to_vec())
        );
        // Daemon vector: `cloud_mux::frame(FRAME_DATA, 7, b"abc")` is kind 2, sid 7 big-endian,
        // then the payload (crates/fondation-remote/src/cloud_mux.rs `frame`; it has no test of
        // its own, so the bytes are written out from its body).
        let daemon = [2u8, 0, 0, 0, 7, b'a', b'b', b'c'];
        assert_eq!(f, daemon);
        assert_eq!(
            decode_frame(&daemon).unwrap(),
            (7, FrameKind::Data, b"abc".to_vec())
        );
        // ACK as the daemon builds it: `frame(FRAME_ACK, 0, &rx.to_be_bytes())`.
        let ack = [5u8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 2];
        assert_eq!(
            decode_frame(&ack).unwrap(),
            (0, FrameKind::Ack, 258u64.to_be_bytes().to_vec())
        );
    }

    #[test]
    fn bad_frames_are_rejected() {
        assert!(decode_frame(&[]).is_err());
        assert!(decode_frame(&[2, 0, 0, 0]).is_err());
        assert_eq!(
            decode_frame(&[9, 0, 0, 0, 1, 7]).unwrap(),
            (1, FrameKind::Unknown(9), vec![7])
        );
        assert_eq!(
            decode_frame(&[0, 0, 0, 0, 1]).unwrap().1,
            FrameKind::Unknown(0)
        );
        let max = encode_frame(1, FrameKind::Data, &vec![0u8; MAX_DATA_BODY]);
        assert_eq!(max.len(), MAX_PLAINTEXT);
        assert!(decode_frame(&max).is_ok());
        assert!(decode_frame(&vec![2u8; MAX_PLAINTEXT + 1]).is_err());
        assert_eq!(
            decode_frame(&[3, 0, 0, 0, 1]).unwrap(),
            (1, FrameKind::Close, vec![])
        );
    }

    #[test]
    fn random_bytes_never_panic() {
        // xorshift, fixed seed: deterministic fuzz.
        let mut x = 0x2545F4914F6CDD1Du64;
        let mut next = move || {
            x ^= x << 13;
            x ^= x >> 7;
            x ^= x << 17;
            x
        };
        for _ in 0..20_000 {
            let len = (next() % 40) as usize;
            let buf: Vec<u8> = (0..len).map(|_| next() as u8).collect();
            if let Ok((sid, kind, body)) = decode_frame(&buf) {
                assert_eq!(encode_frame(sid, kind, &body), buf);
            }
        }
    }
}
