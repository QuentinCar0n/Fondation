//! Noise_IK initiator of Fondation Connect, on `snow` like the daemon's responder
//! (`crates/fondation-remote/src/cloud_relay.rs`, `answer_handshake`).
//!
//! The prologue is chosen by the caller (`fondation-relay/1\n<host id>\n<device id>`). Keys and
//! plaintexts never appear in errors or logs.

use zeroize::Zeroizing;

use crate::error::ClientError;

/// Same pattern as `cloud_relay::NOISE_PARAMS`.
pub(crate) const NOISE_PARAMS: &str = "Noise_IK_25519_ChaChaPoly_SHA256";
/// Largest Noise message (ciphertext with its tag), per the Noise specification.
pub(crate) const MAX_MESSAGE: usize = 65535;
const TAG_LEN: usize = 16;
/// Largest plaintext one `seal` accepts. The daemon sends one mux frame per message and never
/// splits, so a longer plaintext is refused here, not chunked: callers cut their DATA frames.
pub(crate) const MAX_PLAINTEXT: usize = MAX_MESSAGE - TAG_LEN;

fn fail(detail: &str) -> ClientError {
    ClientError::Network {
        detail: detail.to_string(),
    }
}

pub(crate) struct NoiseInitiator {
    state: Option<snow::HandshakeState>,
}

impl NoiseInitiator {
    /// A bad key length cannot happen (arrays); a build failure shows at `read_reply`.
    pub fn new(local_static: [u8; 32], remote_static: [u8; 32], prologue: &[u8]) -> Self {
        let local = Zeroizing::new(local_static);
        let state = NOISE_PARAMS.parse().ok().and_then(|p| {
            snow::Builder::new(p)
                .local_private_key(&*local)
                .and_then(|b| b.remote_public_key(&remote_static))
                .and_then(|b| b.prologue(prologue))
                .and_then(|b| b.build_initiator())
                .ok()
        });
        Self { state }
    }

    /// Message 1 (`-> e, es, s, ss`) carrying `payload` (the JSON hello). Empty if the
    /// handshake state could not be built.
    pub fn write_hello(&mut self, payload: &[u8]) -> Vec<u8> {
        let Some(hs) = self.state.as_mut() else {
            return Vec::new();
        };
        let mut out = vec![0u8; payload.len() + 256];
        match hs.write_message(payload, &mut out) {
            Ok(n) => {
                out.truncate(n);
                out
            }
            Err(_) => {
                self.state = None;
                Vec::new()
            }
        }
    }

    /// Message 2 from the daemon; on success the transport is ready. The reply payload is
    /// available through [`NoiseSession::reply`].
    pub fn read_reply(self, msg: &[u8]) -> Result<NoiseSession, ClientError> {
        let mut hs = self
            .state
            .ok_or_else(|| fail("noise handshake unavailable"))?;
        if msg.len() > MAX_MESSAGE {
            return Err(fail("noise reply too large"));
        }
        let mut payload = vec![0u8; msg.len()];
        let n = hs
            .read_message(msg, &mut payload)
            .map_err(|_| fail("noise handshake failed"))?;
        payload.truncate(n);
        let transport = hs
            .into_transport_mode()
            .map_err(|_| fail("noise handshake failed"))?;
        Ok(NoiseSession {
            transport,
            reply: payload,
            sent: 0,
            received: 0,
        })
    }
}

pub(crate) struct NoiseSession {
    transport: snow::TransportState,
    reply: Vec<u8>,
    sent: u64,
    received: u64,
}

impl NoiseSession {
    /// The handshake reply payload (JSON status from the daemon).
    pub fn reply(&self) -> &[u8] {
        &self.reply
    }

    /// Encrypts one message. `Err` for a plaintext over [`MAX_PLAINTEXT`] or an exhausted
    /// nonce (2^64 - 1 messages); the session must then be replaced.
    pub fn seal(&mut self, plain: &[u8]) -> Result<Vec<u8>, ClientError> {
        if plain.len() > MAX_PLAINTEXT {
            return Err(fail("noise plaintext too large"));
        }
        if self.sent == u64::MAX {
            return Err(fail("noise nonce exhausted"));
        }
        let mut out = vec![0u8; plain.len() + TAG_LEN];
        let n = self
            .transport
            .write_message(plain, &mut out)
            .map_err(|_| fail("noise encrypt failed"))?;
        self.sent += 1;
        out.truncate(n);
        Ok(out)
    }

    /// Decrypts one message. A bad tag, a truncated or oversized message is an error and does
    /// not advance the nonce.
    pub fn open(&mut self, cipher: &[u8]) -> Result<Vec<u8>, ClientError> {
        if cipher.len() < TAG_LEN || cipher.len() > MAX_MESSAGE {
            return Err(fail("noise message has a bad length"));
        }
        if self.received == u64::MAX {
            return Err(fail("noise nonce exhausted"));
        }
        let mut out = vec![0u8; cipher.len()];
        let n = self
            .transport
            .read_message(cipher, &mut out)
            .map_err(|_| fail("noise decrypt failed"))?;
        self.received += 1;
        out.truncate(n);
        Ok(out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const PROLOGUE: &[u8] = b"fondation-relay/1\nhost-1\ndev-1";

    fn keypair() -> snow::Keypair {
        snow::Builder::new(NOISE_PARAMS.parse().unwrap())
            .generate_keypair()
            .unwrap()
    }

    fn arr(v: &[u8]) -> [u8; 32] {
        v.try_into().unwrap()
    }

    /// The daemon's responder, built as in `cloud_relay::open_channel`.
    fn responder(private: &[u8], prologue: &[u8]) -> snow::HandshakeState {
        snow::Builder::new(NOISE_PARAMS.parse().expect("noise params"))
            .local_private_key(private)
            .and_then(|b| b.prologue(prologue))
            .and_then(|b| b.build_responder())
            .unwrap()
    }

    #[test]
    fn handshake_with_daemon_responder() {
        let host = keypair();
        let dev = keypair();
        let mut init = NoiseInitiator::new(arr(&dev.private), arr(&host.public), PROLOGUE);
        let hello = init.write_hello(br#"{"client":"test","mux":2}"#);

        // Responder side, as `answer_handshake`.
        let mut hs = responder(&host.private, PROLOGUE);
        let mut payload = vec![0u8; hello.len()];
        let n = hs.read_message(&hello, &mut payload).unwrap();
        assert_eq!(&payload[..n], br#"{"client":"test","mux":2}"#);
        assert_eq!(hs.get_remote_static().unwrap(), &dev.public[..]);
        let reply = br#"{"status":"ok"}"#;
        let mut out = vec![0u8; reply.len() + 128];
        let n = hs.write_message(reply, &mut out).unwrap();
        let mut daemon = hs.into_transport_mode().unwrap();

        let mut session = init.read_reply(&out[..n]).unwrap();
        assert_eq!(session.reply(), reply);

        let ct = session.seal(b"to daemon").unwrap();
        let mut buf = vec![0u8; ct.len()];
        let n = daemon.read_message(&ct, &mut buf).unwrap();
        assert_eq!(&buf[..n], b"to daemon");

        let mut ct = vec![0u8; 64];
        let n = daemon.write_message(b"to client", &mut ct).unwrap();
        assert_eq!(session.open(&ct[..n]).unwrap(), b"to client");

        // Tampering is an error, not a panic, and the session still works afterwards.
        let mut ct = vec![0u8; 64];
        let n = daemon.write_message(b"next", &mut ct).unwrap();
        let mut bad = ct[..n].to_vec();
        bad[0] ^= 1;
        assert!(session.open(&bad).is_err());
        assert!(session.open(&[1, 2, 3]).is_err());
        assert_eq!(session.open(&ct[..n]).unwrap(), b"next");
    }

    #[test]
    fn wrong_remote_key_fails() {
        let host = keypair();
        let dev = keypair();
        let wrong = keypair();
        let mut init = NoiseInitiator::new(arr(&dev.private), arr(&wrong.public), PROLOGUE);
        let hello = init.write_hello(b"{}");
        let mut hs = responder(&host.private, PROLOGUE);
        let mut payload = vec![0u8; hello.len()];
        // The real host cannot read a hello made for another key; nothing to answer.
        assert!(hs.read_message(&hello, &mut payload).is_err());
        assert!(init.read_reply(&[7u8; 80]).is_err());
    }

    #[test]
    fn prologue_mismatch_fails() {
        let host = keypair();
        let dev = keypair();
        let mut init = NoiseInitiator::new(arr(&dev.private), arr(&host.public), PROLOGUE);
        let hello = init.write_hello(b"{}");
        let mut hs = responder(&host.private, b"fondation-relay/1\nhost-1\nother");
        let mut payload = vec![0u8; hello.len()];
        assert!(hs.read_message(&hello, &mut payload).is_err());
    }

    #[test]
    fn oversized_plaintext_is_refused() {
        let host = keypair();
        let dev = keypair();
        let mut init = NoiseInitiator::new(arr(&dev.private), arr(&host.public), PROLOGUE);
        let hello = init.write_hello(b"{}");
        let mut hs = responder(&host.private, PROLOGUE);
        let mut payload = vec![0u8; hello.len()];
        hs.read_message(&hello, &mut payload).unwrap();
        let mut out = vec![0u8; 128];
        let n = hs.write_message(b"{}", &mut out).unwrap();
        let mut s = init.read_reply(&out[..n]).unwrap();
        assert!(s.seal(&vec![0u8; MAX_PLAINTEXT + 1]).is_err());
        let ct = s.seal(&vec![0u8; MAX_PLAINTEXT]).unwrap();
        assert_eq!(ct.len(), MAX_MESSAGE);
        assert!(s.open(&vec![0u8; MAX_MESSAGE + 1]).is_err());
    }
}
