//! Device keys and signed statements of Fondation Connect, byte for byte what the account
//! service (`services/account/internal/certs`), the daemon (`cloud_certs.rs`) and FondationKit
//! (`AccountCrypto.swift`) compute. Private keys never appear in errors or logs.
//!
//! Stored identity (`device_key`): 64 bytes, base64url: the Noise private key then the signing
//! seed; the public keys are derived on load. A first pass of this crate stored 96 bytes (public
//! Noise key included); such a value no longer decodes. On an install with no account session
//! it is replaced by a new identity before the next sign-in. On a signed-in install it is a
//! clear error (`account_sign_out()` then sign in again): the device would otherwise change
//! identity silently.

use std::collections::{HashMap, HashSet};

use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use ed25519_dalek::{Signature, Signer, SigningKey, Verifier, VerifyingKey};
use sha2::{Digest, Sha256};
use zeroize::Zeroizing;

use crate::error::ClientError;

pub(crate) fn b64(bytes: &[u8]) -> String {
    URL_SAFE_NO_PAD.encode(bytes)
}

pub(crate) fn unb64(s: &str) -> Option<Vec<u8>> {
    URL_SAFE_NO_PAD.decode(s.trim_end_matches('=')).ok()
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

pub(crate) fn sha256(data: &[u8]) -> [u8; 32] {
    Sha256::digest(data).into()
}

pub(crate) fn device_id(sign_pub: &[u8]) -> String {
    format!("dev_{}", hex(&sha256(sign_pub)[..12]))
}

pub(crate) fn host_id(sign_pub: &[u8]) -> String {
    format!("host_{}", hex(&sha256(sign_pub)[..12]))
}

/// A short name made from a text, for the keys of a secure store.
pub(crate) fn fingerprint(text: &str) -> String {
    hex(&sha256(text.as_bytes())[..16])
}

/// The "root key" of an account, as its screens show it.
pub(crate) fn root_fingerprint(root_sign_pub: &[u8]) -> String {
    hex(&sha256(root_sign_pub)[..8])
}

pub(crate) fn device_cert(id: &str, noise: &[u8], sign: &[u8], issuer: &str) -> Vec<u8> {
    format!(
        "fondation-device-cert/1\ndevice:{id}\nnoise:{}\nsign:{}\nissuer:{issuer}",
        b64(noise),
        b64(sign)
    )
    .into_bytes()
}

pub(crate) fn host_cert(id: &str, noise: &[u8], sign: &[u8], issuer: &str) -> Vec<u8> {
    format!(
        "fondation-host-cert/1\nhost:{id}\nnoise:{}\nsign:{}\nissuer:{issuer}",
        b64(noise),
        b64(sign)
    )
    .into_bytes()
}

pub(crate) fn revocation(target: &str, issuer: &str, at_s: i64) -> Vec<u8> {
    format!("fondation-revoke/1\ntarget:{target}\nissuer:{issuer}\nat:{at_s}").into_bytes()
}

pub(crate) fn proof_of_possession(purpose: &str, id: &str, nonce: &[u8]) -> Vec<u8> {
    format!("fondation-pop/1\n{purpose}\n{id}\n{}", b64(nonce)).into_bytes()
}

/// First 40 bits of a SHA-256, Crockford base32, `XXXX-XXXX`: what two screens compare before a
/// device or a machine is approved.
pub(crate) fn approval_code(sign: &[u8], noise: &[u8]) -> String {
    let mut h = Sha256::new();
    h.update(b"fondation-code/1");
    h.update(sign);
    h.update(noise);
    let sum = h.finalize();
    let v =
        (u64::from(sum[0]) << 32) | u64::from(u32::from_be_bytes([sum[1], sum[2], sum[3], sum[4]]));
    const A: &[u8; 32] = b"0123456789ABCDEFGHJKMNPQRSTVWXYZ";
    let mut out = String::with_capacity(9);
    for i in (0..8).rev() {
        out.push(A[((v >> (i * 5)) & 31) as usize] as char);
        if i == 4 {
            out.push('-');
        }
    }
    out
}

pub(crate) fn verify(sign_pub: &[u8], msg: &[u8], sig: &[u8]) -> bool {
    let (Ok(pk), Ok(sig)) = (<[u8; 32]>::try_from(sign_pub), <[u8; 64]>::try_from(sig)) else {
        return false;
    };
    let Ok(vk) = VerifyingKey::from_bytes(&pk) else {
        return false;
    };
    vk.verify(msg, &Signature::from_bytes(&sig)).is_ok()
}

#[derive(Debug, Clone)]
pub(crate) struct ChainDevice {
    pub id: String,
    pub noise: Vec<u8>,
    pub sign: Vec<u8>,
    pub issuer: String,
    pub cert_sig: Vec<u8>,
}

/// Walks a device back to the root through valid signatures (same walk as the other twins).
pub(crate) fn verify_chain(devices: &HashMap<String, ChainDevice>, id: &str, root: &str) -> bool {
    let mut cur = id.to_string();
    let mut seen = HashSet::new();
    for _ in 0..64 {
        let Some(d) = devices.get(&cur) else {
            return false;
        };
        if !seen.insert(cur.clone()) || device_id(&d.sign) != d.id {
            return false;
        }
        let Some(issuer) = devices.get(&d.issuer) else {
            return false;
        };
        if !verify(
            &issuer.sign,
            &device_cert(&d.id, &d.noise, &d.sign, &d.issuer),
            &d.cert_sig,
        ) {
            return false;
        }
        if cur == root {
            return d.issuer == root;
        }
        if d.issuer == cur {
            return false;
        }
        cur = d.issuer.clone();
    }
    false
}

/// X25519 public key of a Noise private key.
fn noise_public_of(private: &[u8; 32]) -> [u8; 32] {
    curve25519_dalek::MontgomeryPoint::mul_base_clamped(*private).to_bytes()
}

/// This device's two key pairs. The private halves live in the platform `SecureStore` only
/// (key `device_key`) and are wiped from memory on drop.
pub(crate) struct DeviceKeys {
    noise_private: Zeroizing<[u8; 32]>,
    noise_public: [u8; 32],
    sign_seed: Zeroizing<[u8; 32]>,
    signing: SigningKey,
}

impl DeviceKeys {
    pub fn generate() -> Result<Self, ClientError> {
        let mut private = Zeroizing::new([0u8; 32]);
        let mut sign_seed = Zeroizing::new([0u8; 32]);
        rand::RngCore::fill_bytes(&mut rand::rngs::OsRng, &mut private[..]);
        rand::RngCore::fill_bytes(&mut rand::rngs::OsRng, &mut sign_seed[..]);
        Ok(Self::from_parts(private, sign_seed))
    }

    /// The public key is always derived from the private one, never read from storage.
    fn from_parts(noise_private: Zeroizing<[u8; 32]>, sign_seed: Zeroizing<[u8; 32]>) -> Self {
        let signing = SigningKey::from_bytes(&sign_seed);
        let noise_public = noise_public_of(&noise_private);
        Self {
            noise_private,
            noise_public,
            sign_seed,
            signing,
        }
    }

    /// The value kept under the `device_key` store key: noise private then signing seed (64
    /// bytes, base64url). Wiped when dropped; move the string out with `std::mem::take` rather
    /// than copying it.
    pub fn to_store(&self) -> Zeroizing<String> {
        let mut raw = Zeroizing::new(Vec::with_capacity(64));
        raw.extend_from_slice(&self.noise_private[..]);
        raw.extend_from_slice(&self.sign_seed[..]);
        Zeroizing::new(b64(&raw))
    }

    /// `None` for anything that is not a value written by [`DeviceKeys::to_store`].
    pub fn from_store(value: &str) -> Option<Self> {
        let raw = Zeroizing::new(unb64(value)?);
        if raw.len() != 64 {
            return None;
        }
        let mut private = Zeroizing::new([0u8; 32]);
        private.copy_from_slice(&raw[..32]);
        let mut seed = Zeroizing::new([0u8; 32]);
        seed.copy_from_slice(&raw[32..]);
        Some(Self::from_parts(private, seed))
    }

    pub fn noise_private(&self) -> &Zeroizing<[u8; 32]> {
        &self.noise_private
    }
    pub fn noise_pub(&self) -> [u8; 32] {
        self.noise_public
    }
    pub fn sign_pub(&self) -> [u8; 32] {
        self.signing.verifying_key().to_bytes()
    }
    pub fn device_id(&self) -> String {
        device_id(&self.sign_pub())
    }
    pub fn sign(&self, msg: &[u8]) -> Vec<u8> {
        self.signing.sign(msg).to_bytes().to_vec()
    }

    /// Device block of every sign-in request: keys, proof bound to the credential, and a
    /// self-signed certificate used only when the account has no device yet.
    pub fn sign_in_payload(
        &self,
        credential: &str,
        name: &str,
        platform: &str,
    ) -> serde_json::Value {
        let id = self.device_id();
        let pop = self.sign(&proof_of_possession(
            "signin",
            &id,
            &sha256(credential.as_bytes()),
        ));
        let root = self.sign(&device_cert(&id, &self.noise_public, &self.sign_pub(), &id));
        serde_json::json!({
            "name": name,
            "platform": platform,
            "noise_pub": b64(&self.noise_public),
            "sign_pub": b64(&self.sign_pub()),
            "pop_sig": b64(&pop),
            "root_cert_sig": b64(&root),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Vectors shared with `services/account/internal/certs/vectors_test.go`: sign key bytes
    /// 0..31, noise key bytes 255..224.
    #[test]
    fn shared_vectors() {
        let sign: Vec<u8> = (0u8..32).collect();
        let noise: Vec<u8> = (0u8..32).map(|i| 255 - i).collect();
        assert_eq!(approval_code(&sign, &noise), "QYBE-BVNM");
        assert_eq!(device_id(&sign), "dev_630dcd2966c4336691125448");
    }

    #[test]
    fn statement_layouts() {
        assert_eq!(
            String::from_utf8(device_cert("dev_a", &[1; 3], &[2; 3], "dev_r")).unwrap(),
            "fondation-device-cert/1\ndevice:dev_a\nnoise:AQEB\nsign:AgIC\nissuer:dev_r"
        );
        assert_eq!(
            String::from_utf8(host_cert("host_a", &[1; 3], &[2; 3], "dev_r")).unwrap(),
            "fondation-host-cert/1\nhost:host_a\nnoise:AQEB\nsign:AgIC\nissuer:dev_r"
        );
        assert_eq!(
            String::from_utf8(proof_of_possession("signin", "dev_a", &[3; 3])).unwrap(),
            "fondation-pop/1\nsignin\ndev_a\nAwMD"
        );
        assert_eq!(
            String::from_utf8(revocation("dev_a", "dev_r", 7)).unwrap(),
            "fondation-revoke/1\ntarget:dev_a\nissuer:dev_r\nat:7"
        );
    }

    #[test]
    fn noise_public_is_derived_like_snow_does() {
        let kp = snow::Builder::new(crate::connect::noise::NOISE_PARAMS.parse().unwrap())
            .generate_keypair()
            .unwrap();
        let private: [u8; 32] = kp.private.clone().try_into().unwrap();
        assert_eq!(noise_public_of(&private).to_vec(), kp.public);
        // A stored value is only the two private halves: nothing public can be swapped in.
        let k = DeviceKeys::generate().unwrap();
        assert_eq!(unb64(&k.to_store()).unwrap().len(), 64);
        assert!(DeviceKeys::from_store(&b64(&[0u8; 96])).is_none());
    }

    #[test]
    fn keys_round_trip_through_the_store_value() {
        let k = DeviceKeys::generate().unwrap();
        let v = k.to_store();
        let back = DeviceKeys::from_store(&v).unwrap();
        assert_eq!(back.device_id(), k.device_id());
        assert_eq!(back.noise_pub(), k.noise_pub());
        assert_eq!(&back.noise_private()[..], &k.noise_private()[..]);
        assert!(DeviceKeys::from_store("").is_none());
        assert!(DeviceKeys::from_store("AAAA").is_none());
    }

    #[test]
    fn sign_in_payload_is_verifiable() {
        let k = DeviceKeys::generate().unwrap();
        let p = k.sign_in_payload("a@fondation-test.invalid:12345678", "n", "linux");
        let sign = unb64(p["sign_pub"].as_str().unwrap()).unwrap();
        let id = device_id(&sign);
        assert_eq!(id, k.device_id());
        let pop = unb64(p["pop_sig"].as_str().unwrap()).unwrap();
        let msg = proof_of_possession("signin", &id, &sha256(b"a@fondation-test.invalid:12345678"));
        assert!(verify(&sign, &msg, &pop));
        let root = unb64(p["root_cert_sig"].as_str().unwrap()).unwrap();
        let noise = unb64(p["noise_pub"].as_str().unwrap()).unwrap();
        assert!(verify(&sign, &device_cert(&id, &noise, &sign, &id), &root));
        assert_eq!(p["platform"], "linux");
    }

    #[test]
    fn chain_walk() {
        let root = DeviceKeys::generate().unwrap();
        let leaf = DeviceKeys::generate().unwrap();
        let entry = |k: &DeviceKeys, issuer: &DeviceKeys| {
            let id = k.device_id();
            let sig = issuer.sign(&device_cert(
                &id,
                &k.noise_pub(),
                &k.sign_pub(),
                &issuer.device_id(),
            ));
            ChainDevice {
                id: id.clone(),
                noise: k.noise_pub().to_vec(),
                sign: k.sign_pub().to_vec(),
                issuer: issuer.device_id(),
                cert_sig: sig,
            }
        };
        let mut m = HashMap::new();
        m.insert(root.device_id(), entry(&root, &root));
        m.insert(leaf.device_id(), entry(&leaf, &root));
        assert!(verify_chain(&m, &leaf.device_id(), &root.device_id()));
        m.get_mut(&leaf.device_id()).unwrap().cert_sig[0] ^= 1;
        assert!(!verify_chain(&m, &leaf.device_id(), &root.device_id()));
    }
}
