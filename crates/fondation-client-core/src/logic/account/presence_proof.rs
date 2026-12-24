//! Proof that the owner is in front of the device, before a sensitive session such as the remote
//! desktop (`PresenceKey.swift`). A key of the system, unlocked by a finger, a face or a code,
//! signs a text of the machine. The app makes the calls and signs; this gives the order.
//!
//! The key is ECDSA P-256, one per machine; a change of the fingers or the faces ends it.
//! Signature: DER, over SHA-256 of the bytes of the message. Public key: 65 bytes, 0x04, X, Y.
//! Never log a key, a nonce or a signature.

use crate::logic::machine_words::words;
use std::sync::{Mutex, MutexGuard};

use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use serde_json::{Map, Value, json};

use crate::logic::plan::CallPlan;
use crate::logic::swift;

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum PresenceStep {
    /// Make the call, then `answered`.
    Call { plan: CallPlan },
    /// Sign the message, then `signed`, or `not_signed`. `new_key`: make a new key first, in the
    /// place of the old one. The user is asked once: the first signature opens the next ones.
    Sign { message: String, new_key: bool },
    /// Goes with the stream, as `presence=<token>`.
    Done { token: String },
    /// The user gave up: say nothing, nothing more is sent.
    Canceled,
    /// This device has no finger, face or code to check.
    Unavailable,
    /// `code`: of the machine, `http_<status>`, `bad_challenge` or `key_invalid`.
    Failed { code: String },
}

/// Why the system did not sign.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum PresenceSignFailure {
    /// The user or the system closed the window, or the check failed.
    Canceled,
    /// Nothing enrolled, no code, locked out.
    Unavailable,
    /// The key does not sign any more.
    KeyInvalid,
}

#[derive(Clone, Copy, PartialEq)]
enum Stage {
    /// Waits for the challenge of the known key, or of the first one.
    First,
    /// Signs and answers it. `retry`: a new key may still be made.
    Prove { register: bool, retry: bool },
    /// Waits for the challenge of a new key.
    Renew,
    /// Waits for, then signs, the challenge whose signature is the token.
    Last,
}

struct Proof {
    stage: Stage,
    challenge_id: String,
    has_key: bool,
}

#[derive(uniffi::Object)]
pub struct PresenceProof {
    purpose: String,
    inner: Mutex<Proof>,
}

/// The title of the system's window: "Connect to Studio".
#[uniffi::export]
pub fn presence_reason(machine: String) -> String {
    let name = swift::trim(&machine);
    if name.is_empty() {
        return words("Connect to your Mac");
    }
    format!("Connect to {name}")
}

impl PresenceProof {
    fn lock(&self) -> MutexGuard<'_, Proof> {
        self.inner.lock().unwrap_or_else(|p| p.into_inner())
    }

    fn challenge(&self) -> PresenceStep {
        PresenceStep::Call {
            plan: CallPlan::post(
                "/api/presence/challenge",
                json!({ "purpose": self.purpose }),
            ),
        }
    }

    /// The challenge of the machine: its id, its message, whether it knows the key.
    fn read_challenge(&self, o: &Map<String, Value>) -> Option<(String, String, bool)> {
        let id = swift::str_of(o, "challenge_id").filter(|id| !id.is_empty())?;
        let message = swift::str_of(o, "message")?;
        let lines: Vec<&str> = message.split('\n').collect();
        // Only a presence message for this purpose is ever signed.
        (lines.len() == 5 && lines[0] == "fondation-presence/1" && lines[3] == self.purpose).then(
            || {
                let known = o.get("registered").and_then(swift::as_bool);
                (id.into(), message.into(), known.unwrap_or(false))
            },
        )
    }

    fn failed(&self, code: String) -> PresenceStep {
        let mut p = self.lock();
        let forgotten = matches!(code.as_str(), "no_key" | "bad_signature" | "key_invalid");
        if forgotten && matches!(p.stage, Stage::Prove { retry: true, .. }) {
            // The machine forgot the key, or it does not sign here any more: a new one, once.
            p.stage = Stage::Renew;
            return self.challenge();
        }
        PresenceStep::Failed { code }
    }
}

#[uniffi::export]
impl PresenceProof {
    /// `purpose`: `desktop`. `has_key`: a key for this machine is on the device.
    #[uniffi::constructor]
    pub fn new(purpose: String, has_key: bool) -> Self {
        Self {
            purpose,
            inner: Mutex::new(Proof {
                stage: Stage::First,
                challenge_id: String::new(),
                has_key,
            }),
        }
    }

    pub fn start(&self) -> PresenceStep {
        self.lock().stage = Stage::First;
        self.challenge()
    }

    /// The answer of the last `Call`. Status 0: no answer.
    pub fn answered(&self, status: u16, body: String) -> PresenceStep {
        let o = swift::json_object(&body).unwrap_or_default();
        if status != 200 {
            let code = swift::str_of(&o, "error");
            return self.failed(code.map_or_else(|| format!("http_{status}"), Into::into));
        }
        let stage = self.lock().stage;
        if let Stage::Prove { .. } = stage {
            self.lock().stage = Stage::Last;
            return self.challenge();
        }
        let Some((id, message, registered)) = self.read_challenge(&o) else {
            return PresenceStep::Failed {
                code: "bad_challenge".into(),
            };
        };
        let mut p = self.lock();
        p.challenge_id = id;
        let new_key = match stage {
            Stage::First => {
                let has_key = p.has_key;
                p.stage = Stage::Prove {
                    register: !has_key || !registered,
                    retry: has_key,
                };
                !has_key
            }
            Stage::Renew => {
                p.stage = Stage::Prove {
                    register: true,
                    retry: false,
                };
                true
            }
            _ => false,
        };
        PresenceStep::Sign { message, new_key }
    }

    /// `signature`: DER. `public_key`: the 65 bytes of the key that signed.
    pub fn signed(&self, signature: Vec<u8>, public_key: Vec<u8>) -> PresenceStep {
        let p = self.lock();
        let signature = URL_SAFE_NO_PAD.encode(signature);
        let Stage::Prove { register, .. } = p.stage else {
            return PresenceStep::Done {
                token: format!("{}.{signature}", p.challenge_id),
            };
        };
        let mut body = json!({ "challenge_id": p.challenge_id, "signature": signature });
        let path = if register {
            body["public_key"] = json!(URL_SAFE_NO_PAD.encode(public_key));
            "/api/presence/register"
        } else {
            "/api/presence/verify"
        };
        PresenceStep::Call {
            plan: CallPlan::post(path, body),
        }
    }

    pub fn not_signed(&self, failure: PresenceSignFailure) -> PresenceStep {
        match failure {
            PresenceSignFailure::Canceled => PresenceStep::Canceled,
            PresenceSignFailure::Unavailable => PresenceStep::Unavailable,
            PresenceSignFailure::KeyInvalid => self.failed("key_invalid".into()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Runs a proof against answers written in advance. Gives the paths, the bodies, how many
    /// keys were made, and the end.
    struct Run {
        paths: Vec<String>,
        bodies: Vec<Value>,
        created: u8,
        end: PresenceStep,
    }

    fn run(
        has_key: bool,
        registered: bool,
        message: impl Fn(usize) -> String,
        verify: &str,
        mut sign_failures: Vec<PresenceSignFailure>,
    ) -> Run {
        let proof = PresenceProof::new("desktop".into(), has_key);
        let mut r = Run {
            paths: vec![],
            bodies: vec![],
            created: 0,
            end: PresenceStep::Canceled,
        };
        let (mut challenges, mut step) = (0, proof.start());
        loop {
            step = match step {
                PresenceStep::Call { plan } => {
                    let what = plan.path.rsplit('/').next().unwrap().to_string();
                    r.bodies
                        .push(serde_json::from_str(&plan.body.unwrap()).unwrap());
                    r.paths.push(what.clone());
                    match what.as_str() {
                        "challenge" => {
                            challenges += 1;
                            let c = json!({"challenge_id": format!("c{challenges}"),
                                "message": message(challenges), "registered": registered});
                            proof.answered(200, c.to_string())
                        }
                        "verify" if !verify.is_empty() => {
                            proof.answered(401, json!({ "error": verify }).to_string())
                        }
                        _ => proof.answered(200, r#"{"ok":true}"#.into()),
                    }
                }
                PresenceStep::Sign { new_key, .. } => {
                    r.created += u8::from(new_key);
                    if sign_failures.is_empty() {
                        proof.signed(vec![0xFB, 0xFF], vec![4, r.created])
                    } else {
                        proof.not_signed(sign_failures.remove(0))
                    }
                }
                end => {
                    r.end = end;
                    return r;
                }
            };
        }
    }

    fn good(n: usize) -> String {
        format!("fondation-presence/1\nhost_1\ndev_a\ndesktop\nnonce{n}")
    }
    fn failed(code: &str) -> PresenceStep {
        PresenceStep::Failed { code: code.into() }
    }

    #[test]
    fn prove_refuses_a_foreign_message() {
        for message in [
            "other/1\nhost_1\ndev_a\ndesktop\nn",
            "fondation-presence/1\nhost_1\ndev_a\nfiles\nn",
            "fondation-presence/1\nhost_1\ndev_a\ndesktop\nn\n",
        ] {
            let r = run(true, true, |_| message.into(), "", vec![]);
            assert_eq!(r.end, failed("bad_challenge"));
            assert_eq!(r.paths, ["challenge"]);
        }
    }

    #[test]
    fn prove_registers_first_then_signs_a_fresh_challenge() {
        let r = run(false, false, good, "", vec![]);
        assert_eq!(r.paths, ["challenge", "register", "challenge"]);
        assert_eq!(r.created, 1);
        assert_eq!(r.bodies[1]["challenge_id"], "c1");
        assert_eq!(r.bodies[1]["public_key"], "BAE");
        // base64url without padding.
        assert_eq!(
            r.end,
            PresenceStep::Done {
                token: "c2.-_8".into()
            }
        );
        // A key the machine does not know is registered, not made again.
        let r = run(true, false, good, "", vec![]);
        assert_eq!((r.paths[1].as_str(), r.created), ("register", 0));
    }

    #[test]
    fn prove_with_a_known_key_verifies_then_signs_a_fresh_challenge() {
        let r = run(true, true, good, "", vec![]);
        assert_eq!(r.paths, ["challenge", "verify", "challenge"]);
        assert_eq!(r.created, 0);
        assert!(r.bodies[1].get("public_key").is_none());
        assert_eq!(
            r.end,
            PresenceStep::Done {
                token: "c2.-_8".into()
            }
        );
    }

    #[test]
    fn prove_re_enrolls_once_after_no_key() {
        let r = run(true, true, good, "no_key", vec![]);
        assert_eq!(
            r.paths,
            ["challenge", "verify", "challenge", "register", "challenge"]
        );
        assert_eq!(r.created, 1);
        assert_eq!(
            r.end,
            PresenceStep::Done {
                token: "c3.-_8".into()
            }
        );
        let other = run(true, true, good, "locked", vec![]);
        assert_eq!(other.end, failed("locked"));
    }

    #[test]
    fn a_key_that_does_not_sign_is_replaced_once() {
        use PresenceSignFailure::*;
        let r = run(true, true, good, "", vec![KeyInvalid]);
        assert_eq!(r.paths, ["challenge", "challenge", "register", "challenge"]);
        assert_eq!(r.created, 1);
        let r = run(true, true, good, "", vec![KeyInvalid, KeyInvalid]);
        assert_eq!(r.end, failed("key_invalid"));
        assert_eq!(
            run(true, true, good, "", vec![Canceled]).end,
            PresenceStep::Canceled
        );
        let none = run(true, true, good, "", vec![Unavailable]);
        assert_eq!(none.end, PresenceStep::Unavailable);
    }

    #[test]
    fn a_refusal_without_a_code_gives_its_status() {
        let proof = PresenceProof::new("desktop".into(), true);
        proof.start();
        assert_eq!(proof.answered(503, "busy".into()), failed("http_503"));
        assert_eq!(presence_reason("  ".into()), "Connect to your Mac");
        assert_eq!(presence_reason(" Studio ".into()), "Connect to Studio");
    }
}
