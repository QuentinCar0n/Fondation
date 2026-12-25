//! Signed statements of Fondation Connect, byte for byte the same as the account service
//! (`services/account/internal/certs`) and FondationKit (`AccountCrypto.swift`).

use std::collections::HashMap;

use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use ed25519_dalek::{Signature, Verifier, VerifyingKey};
use sha2::{Digest, Sha256};

pub fn b64(bytes: &[u8]) -> String {
    URL_SAFE_NO_PAD.encode(bytes)
}

pub fn unb64(s: &str) -> Option<Vec<u8>> {
    URL_SAFE_NO_PAD.decode(s).ok()
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

pub fn sha256(data: &[u8]) -> [u8; 32] {
    Sha256::digest(data).into()
}

pub fn device_id(sign_pub: &[u8]) -> String {
    format!("dev_{}", hex(&sha256(sign_pub)[..12]))
}

pub fn host_id(sign_pub: &[u8]) -> String {
    format!("host_{}", hex(&sha256(sign_pub)[..12]))
}

pub fn root_fingerprint(root_sign_pub: &[u8]) -> String {
    hex(&sha256(root_sign_pub)[..8])
}

pub fn device_cert(id: &str, noise: &[u8], sign: &[u8], issuer: &str) -> Vec<u8> {
    format!(
        "fondation-device-cert/1\ndevice:{id}\nnoise:{}\nsign:{}\nissuer:{issuer}",
        b64(noise),
        b64(sign)
    )
    .into_bytes()
}

pub fn host_cert(id: &str, noise: &[u8], sign: &[u8], issuer: &str) -> Vec<u8> {
    format!(
        "fondation-host-cert/1\nhost:{id}\nnoise:{}\nsign:{}\nissuer:{issuer}",
        b64(noise),
        b64(sign)
    )
    .into_bytes()
}

pub fn proof_of_possession(purpose: &str, id: &str, nonce: &[u8]) -> Vec<u8> {
    format!("fondation-pop/1\n{purpose}\n{id}\n{}", b64(nonce)).into_bytes()
}

/// The first `chars` groups of 5 bits of SHA-256(label, sign, noise) in Crockford base32, with a
/// dash every 4 characters.
fn code(label: &str, sign: &[u8], noise: &[u8], chars: usize) -> String {
    const A: &[u8; 32] = b"0123456789ABCDEFGHJKMNPQRSTVWXYZ";
    let mut h = Sha256::new();
    h.update(label.as_bytes());
    h.update(sign);
    h.update(noise);
    let sum = h.finalize();
    let mut out = String::with_capacity(chars + chars / 4);
    for i in 0..chars {
        if i > 0 && i % 4 == 0 {
            out.push('-');
        }
        let (byte, bit) = (i * 5 / 8, i * 5 % 8);
        let w = u16::from_be_bytes([sum[byte], sum[byte + 1]]);
        out.push(A[usize::from((w >> (11 - bit)) & 31)] as char);
    }
    out
}

/// The 8-character code "XXXX-XXXX" (40 bits) that apps before the 13-character code read.
pub fn approval_code(sign: &[u8], noise: &[u8]) -> String {
    code("fondation-code/1", sign, noise, 8)
}

/// The code a person compares before an approval: 13 characters "XXXX-XXXX-XXXX-X", the first
/// 65 bits of a SHA-256 over both public keys.
pub fn approval_code_v2(sign: &[u8], noise: &[u8]) -> String {
    code("fondation-code/2", sign, noise, 13)
}

/// `approval_code`, then `approval_code_v2`.
pub fn both_codes(sign: &[u8], noise: &[u8]) -> (String, String) {
    (approval_code(sign, noise), approval_code_v2(sign, noise))
}

pub fn verify(sign_pub: &[u8], msg: &[u8], sig: &[u8]) -> bool {
    let (Ok(pk), Ok(sig)) = (<[u8; 32]>::try_from(sign_pub), <[u8; 64]>::try_from(sig)) else {
        return false;
    };
    let Ok(vk) = VerifyingKey::from_bytes(&pk) else {
        return false;
    };
    vk.verify(msg, &Signature::from_bytes(&sig)).is_ok()
}

#[derive(Debug, Clone)]
pub struct ChainDevice {
    pub id: String,
    pub noise: Vec<u8>,
    pub sign: Vec<u8>,
    pub issuer: String,
    pub cert_sig: Vec<u8>,
}

/// Walks a device back to the root through valid signatures (see the Go twin).
pub fn verify_chain(devices: &HashMap<String, ChainDevice>, id: &str, root: &str) -> bool {
    let mut cur = id.to_string();
    let mut seen = std::collections::HashSet::new();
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

#[cfg(test)]
mod tests {
    use super::*;
    use ed25519_dalek::{Signer, SigningKey};

    #[test]
    fn approval_codes_match_the_shared_vectors() {
        // The same file is read by the Go and Swift tests.
        let path = concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../services/account/internal/certs/testdata/approval_code_vectors.json"
        );
        let file: serde_json::Value =
            serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap();
        let mut read = 0;
        for version in file["versions"].as_array().unwrap() {
            let code = match version["version"].as_u64() {
                Some(1) => approval_code,
                _ => approval_code_v2,
            };
            for v in version["vectors"].as_array().unwrap() {
                let key = |f: &str| unb64(v[f].as_str().unwrap()).unwrap();
                let (sign, noise) = (key("sign_pub_b64url"), key("noise_pub_b64url"));
                assert_eq!(hex(&sign), v["sign_pub_hex"], "{}", v["name"]);
                assert_eq!(hex(&noise), v["noise_pub_hex"], "{}", v["name"]);
                assert_eq!(code(&sign, &noise), v["code"], "{}", v["name"]);
                assert_eq!(device_id(&sign), v["device_id"], "{}", v["name"]);
                read += 1;
            }
        }
        assert_eq!(read, 14);
    }

    #[test]
    fn chain_accepts_signed_and_rejects_forged() {
        let root = SigningKey::from_bytes(&[1u8; 32]);
        let child = SigningKey::from_bytes(&[2u8; 32]);
        let rogue = SigningKey::from_bytes(&[3u8; 32]);
        let mk = |k: &SigningKey, issuer_key: &SigningKey, issuer: &str| {
            let sign = k.verifying_key().to_bytes().to_vec();
            let id = device_id(&sign);
            let noise = vec![7u8; 32];
            let sig = issuer_key
                .sign(&device_cert(&id, &noise, &sign, issuer))
                .to_bytes()
                .to_vec();
            ChainDevice {
                id,
                noise,
                sign,
                issuer: issuer.into(),
                cert_sig: sig,
            }
        };
        let root_id = device_id(&root.verifying_key().to_bytes());
        let r = mk(&root, &root, &root_id);
        let c = mk(&child, &root, &root_id);
        let x = mk(&rogue, &rogue, &root_id);
        let map: HashMap<String, ChainDevice> = [r, c.clone(), x.clone()]
            .into_iter()
            .map(|d| (d.id.clone(), d))
            .collect();
        assert!(verify_chain(&map, &c.id, &root_id));
        assert!(verify_chain(&map, &root_id, &root_id));
        assert!(!verify_chain(&map, &x.id, &root_id));
    }
}
