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

/// Prologue the daemon builds in `cloud_relay::open_channel`: `fondation-relay/1\n<host>\n<device>`.
pub(crate) fn relay_prologue(host_id: &str, device_id: &str) -> Vec<u8> {
    format!("fondation-relay/1\n{host_id}\n{device_id}").into_bytes()
}

/// Bytes message 1 adds around the payload: e (32), encrypted s (32 + 16), payload tag (16).
const HELLO_OVERHEAD: usize = 32 + 32 + TAG_LEN + TAG_LEN;
/// Largest hello payload that fits one Noise message.
pub(crate) const MAX_HELLO_PAYLOAD: usize = MAX_MESSAGE - HELLO_OVERHEAD;

pub(crate) struct NoiseInitiator {
    state: snow::HandshakeState,
    hello_written: bool,
}

impl NoiseInitiator {
    /// `local_static` is the device's private key. Our copy of the key is wiped when the
    /// caller's `Zeroizing` drops; snow 0.10 has no zeroize support, so the copies inside the
    /// handshake and transport state are NOT wiped.
    pub fn new(
        local_static: &Zeroizing<[u8; 32]>,
        remote_static: &[u8; 32],
        prologue: &[u8],
    ) -> Result<Self, ClientError> {
        Self::build(local_static, remote_static, prologue, None)
    }

    /// Test vectors only: a fixed ephemeral key.
    #[cfg(test)]
    fn with_ephemeral(
        local_static: &Zeroizing<[u8; 32]>,
        remote_static: &[u8; 32],
        prologue: &[u8],
        ephemeral: &[u8; 32],
    ) -> Result<Self, ClientError> {
        Self::build(local_static, remote_static, prologue, Some(ephemeral))
    }

    fn build(
        local_static: &Zeroizing<[u8; 32]>,
        remote_static: &[u8; 32],
        prologue: &[u8],
        ephemeral: Option<&[u8; 32]>,
    ) -> Result<Self, ClientError> {
        let params = NOISE_PARAMS
            .parse()
            .map_err(|_| fail("noise pattern unavailable"))?;
        let mut b = snow::Builder::new(params)
            .local_private_key(&local_static[..])
            .and_then(|b| b.remote_public_key(remote_static))
            .and_then(|b| b.prologue(prologue))
            .map_err(|_| fail("noise handshake setup failed"))?;
        if let Some(e) = ephemeral {
            b = b.fixed_ephemeral_key_for_testing_only(e);
        }
        let state = b
            .build_initiator()
            .map_err(|_| fail("noise handshake setup failed"))?;
        Ok(Self {
            state,
            hello_written: false,
        })
    }

    /// Message 1 (`-> e, es, s, ss`) carrying `payload` (the JSON hello). Errors without
    /// touching the handshake: a payload over [`MAX_HELLO_PAYLOAD`], or a second call.
    pub fn write_hello(&mut self, payload: &[u8]) -> Result<Vec<u8>, ClientError> {
        if self.hello_written {
            return Err(fail("noise hello already written"));
        }
        if payload.len() > MAX_HELLO_PAYLOAD {
            return Err(fail("noise hello too large"));
        }
        let mut out = vec![0u8; payload.len() + HELLO_OVERHEAD];
        let n = self
            .state
            .write_message(payload, &mut out)
            .map_err(|_| fail("noise handshake failed"))?;
        self.hello_written = true;
        out.truncate(n);
        Ok(out)
    }

    /// Message 2 from the daemon; on success the transport is ready. The reply payload is
    /// available through [`NoiseSession::reply`]. Errors if no hello was written.
    pub fn read_reply(self, msg: &[u8]) -> Result<NoiseSession, ClientError> {
        if !self.hello_written {
            return Err(fail("noise hello not written"));
        }
        let mut hs = self.state;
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

    /// Decrypts one message. Failures are NON-fatal here (a corrupt or injected message must not
    /// kill the session by itself), so the caller must drop the channel after N consecutive
    /// failures, otherwise an attacker on the path could keep it limping forever. A bad tag, a
    /// truncated or oversized message is an error and does not advance the nonce.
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

    fn prologue() -> Vec<u8> {
        relay_prologue("host-1", "dev-1")
    }

    fn keypair() -> snow::Keypair {
        snow::Builder::new(NOISE_PARAMS.parse().unwrap())
            .generate_keypair()
            .unwrap()
    }

    fn arr(v: &[u8]) -> [u8; 32] {
        v.try_into().unwrap()
    }

    fn zk(v: &[u8]) -> Zeroizing<[u8; 32]> {
        Zeroizing::new(arr(v))
    }

    /// The daemon's responder, built as in `cloud_relay::open_channel`. snow is the same crate
    /// and version as the daemon's, but `fondation-remote` keeps its modules `pub(crate)`, so
    /// the builder chain is copied here. The known-answer test below pins real snow bytes.
    fn responder(private: &[u8], prologue: &[u8]) -> snow::HandshakeState {
        snow::Builder::new(NOISE_PARAMS.parse().expect("noise params"))
            .local_private_key(private)
            .and_then(|b| b.prologue(prologue))
            .and_then(|b| b.build_responder())
            .unwrap()
    }

    fn hex(s: &str) -> Vec<u8> {
        (0..s.len())
            .step_by(2)
            .map(|i| u8::from_str_radix(&s[i..i + 2], 16).unwrap())
            .collect()
    }

    /// A completed handshake: our session and the daemon's transport.
    fn pair() -> (NoiseSession, snow::TransportState) {
        let host = keypair();
        let dev = keypair();
        let mut init =
            NoiseInitiator::new(&zk(&dev.private), &arr(&host.public), &prologue()).unwrap();
        let hello = init.write_hello(b"{}").unwrap();
        let mut hs = responder(&host.private, &prologue());
        let mut payload = vec![0u8; hello.len()];
        hs.read_message(&hello, &mut payload).unwrap();
        let mut out = vec![0u8; 128];
        let n = hs.write_message(b"{}", &mut out).unwrap();
        (
            init.read_reply(&out[..n]).unwrap(),
            hs.into_transport_mode().unwrap(),
        )
    }

    #[test]
    fn prologue_bytes_are_pinned() {
        assert_eq!(relay_prologue("H", "D"), b"fondation-relay/1\nH\nD");
    }

    /// Vector produced by snow (crates/fondation-remote/src/cloud_relay/tests.rs,
    /// noise_vector_for_swift), also pinned by Apple's AccountNoiseTests: initiator static
    /// [1;32], ephemeral [2;32], responder static [3;32], prologue
    /// "fondation-relay/1\nhost_test\ndev_test", hello payload "hello".
    #[test]
    fn known_answer_vector_from_snow() {
        let v = "ce8d3ad1ccb633ec7b70c17814a5c76ecd029685050d344745ba05870e587d59d5ea48b87c259312e4124f5b8ab09dbabfeeac5b1a722c5a59f272aaf50460067c658a409f5c68769b961a1939cb18a543baa574e386f258f0b34bc3ce9f1439ac5353c1b8|ac01b2209e86354fb853237b5de0f4fab13c7fcbf433a61c019369617fecf10bac34d919c3d6d9886fc17bf82f5c4aa230cdba6620839df791e9ed080152f9|c4ce95c3f9e087bfa9f3440e45c59a8c64548896";
        let parts: Vec<Vec<u8>> = v.split('|').map(hex).collect();
        // Public key of the responder static [3;32].
        let rs_pub = x25519_public(&[3u8; 32]);
        let mut init = NoiseInitiator::with_ephemeral(
            &Zeroizing::new([1u8; 32]),
            &rs_pub,
            &relay_prologue("host_test", "dev_test"),
            &[2u8; 32],
        )
        .unwrap();
        assert_eq!(init.write_hello(b"hello").unwrap(), parts[0]);
        let mut session = init.read_reply(&parts[1]).unwrap();
        assert_eq!(session.reply(), br#"{"status":"ok"}"#);
        assert_eq!(session.open(&parts[2]).unwrap(), b"ping");
        assert!(session.open(&parts[2]).is_err(), "replay fails");
    }

    /// Public key for a private key, through snow itself (responder static [3;32]).
    fn x25519_public(private: &[u8; 32]) -> [u8; 32] {
        // snow has no public-key derivation helper; its default resolver does.
        use snow::resolvers::{CryptoResolver, DefaultResolver};
        let mut dh = DefaultResolver
            .resolve_dh(&snow::params::DHChoice::Curve25519)
            .unwrap();
        dh.set(private);
        arr(dh.pubkey())
    }

    #[test]
    fn handshake_with_daemon_responder() {
        let host = keypair();
        let dev = keypair();
        let mut init =
            NoiseInitiator::new(&zk(&dev.private), &arr(&host.public), &prologue()).unwrap();
        let hello = init.write_hello(br#"{"client":"test","mux":2}"#).unwrap();

        let mut hs = responder(&host.private, &prologue());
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
        let mut init =
            NoiseInitiator::new(&zk(&dev.private), &arr(&wrong.public), &prologue()).unwrap();
        let hello = init.write_hello(b"{}").unwrap();
        let mut hs = responder(&host.private, &prologue());
        let mut payload = vec![0u8; hello.len()];
        assert!(hs.read_message(&hello, &mut payload).is_err());
        assert!(init.read_reply(&[7u8; 80]).is_err());
    }

    #[test]
    fn prologue_mismatch_fails() {
        let host = keypair();
        let dev = keypair();
        let mut init =
            NoiseInitiator::new(&zk(&dev.private), &arr(&host.public), &prologue()).unwrap();
        let hello = init.write_hello(b"{}").unwrap();
        let mut hs = responder(&host.private, &relay_prologue("host-1", "other"));
        let mut payload = vec![0u8; hello.len()];
        assert!(hs.read_message(&hello, &mut payload).is_err());
    }

    #[test]
    fn hello_errors_do_not_destroy_the_handshake() {
        let host = keypair();
        let dev = keypair();
        let mut init =
            NoiseInitiator::new(&zk(&dev.private), &arr(&host.public), &prologue()).unwrap();
        assert!(init.write_hello(&vec![0u8; MAX_HELLO_PAYLOAD + 1]).is_err());
        let hello = init.write_hello(&vec![b'x'; MAX_HELLO_PAYLOAD]).unwrap();
        assert_eq!(hello.len(), MAX_MESSAGE);
        // Second call: error, state intact.
        assert!(init.write_hello(b"{}").is_err());
        let mut hs = responder(&host.private, &prologue());
        let mut payload = vec![0u8; hello.len()];
        hs.read_message(&hello, &mut payload).unwrap();
        let mut out = vec![0u8; 128];
        let n = hs.write_message(b"{}", &mut out).unwrap();
        assert!(init.read_reply(&out[..n]).is_ok());
    }

    #[test]
    fn reply_before_hello_is_an_error() {
        let host = keypair();
        let dev = keypair();
        let init = NoiseInitiator::new(&zk(&dev.private), &arr(&host.public), &prologue()).unwrap();
        assert!(init.read_reply(&[0u8; 80]).is_err());
    }

    #[test]
    fn oversized_plaintext_is_refused() {
        let (mut s, _d) = pair();
        assert!(s.seal(&vec![0u8; MAX_PLAINTEXT + 1]).is_err());
        let ct = s.seal(&vec![0u8; MAX_PLAINTEXT]).unwrap();
        assert_eq!(ct.len(), MAX_MESSAGE);
        assert!(s.open(&vec![0u8; MAX_MESSAGE + 1]).is_err());
    }

    #[test]
    fn nonce_exhaustion_is_an_error() {
        let (mut s, _d) = pair();
        s.sent = u64::MAX;
        s.received = u64::MAX;
        assert!(s.seal(b"x").is_err());
        assert!(s.open(&[0u8; 32]).is_err());
    }
}
