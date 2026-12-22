//! Manifest types, version comparison and Ed25519 / SHA-256 verification (pure, tested).

use std::cmp::Ordering;
use std::fmt;
use std::str::FromStr;

use base64::Engine;
use ed25519_dalek::{Signature, Signer, SigningKey, Verifier, VerifyingKey};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::PRODUCT;

const B64: base64::engine::GeneralPurpose = base64::engine::general_purpose::STANDARD;

/// Release channel. `stable` follows the latest non-prerelease GitHub Release, `beta` also
/// accepts prereleases (tags such as `v0.3.0-beta.1`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Channel {
    #[default]
    Stable,
    Beta,
}

impl FromStr for Channel {
    type Err = String;
    fn from_str(s: &str) -> Result<Self, Self::Err> {
        match s.trim().to_ascii_lowercase().as_str() {
            "stable" => Ok(Channel::Stable),
            "beta" => Ok(Channel::Beta),
            other => Err(format!(
                "Unknown update channel '{other}'. Use stable or beta."
            )),
        }
    }
}

impl fmt::Display for Channel {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            Channel::Stable => "stable",
            Channel::Beta => "beta",
        })
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Artifact {
    pub target: String,
    /// Absolute URL, or a path relative to the manifest URL (usually the asset name).
    pub url: String,
    pub sha256: String,
    /// Base64 Ed25519 signature over [`signed_message`].
    pub signature: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub size: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Manifest {
    #[serde(default)]
    pub product: String,
    pub version: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub channel: Option<Channel>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub minimum_version: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub published_at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notes_url: Option<String>,
    #[serde(default)]
    pub artifacts: Vec<Artifact>,
}

/// Result of a release check.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ReleaseCheck {
    pub from_version: String,
    /// Newer version offered for this platform, `None` when up to date.
    pub target_version: Option<String>,
    /// The running version is below the manifest's minimum version.
    pub required: bool,
}

/// Semver comparison of `a` and `b`: numeric core, then a pre-release sorts before the release,
/// pre-release identifiers compared numerically when both are numbers (`beta.10 > beta.9`).
pub fn compare_versions(a: &str, b: &str) -> Ordering {
    fn split(v: &str) -> (Vec<u64>, Option<&str>) {
        let v = v.trim().trim_start_matches('v');
        let v = v.split_once('+').map_or(v, |(c, _)| c);
        let (core, pre) = match v.split_once('-') {
            Some((c, p)) => (c, Some(p)),
            None => (v, None),
        };
        (
            core.split('.').map(|p| p.parse().unwrap_or(0)).collect(),
            pre,
        )
    }
    fn cmp_pre(x: &str, y: &str) -> Ordering {
        let (mut xs, mut ys) = (x.split('.'), y.split('.'));
        loop {
            match (xs.next(), ys.next()) {
                (None, None) => return Ordering::Equal,
                (None, Some(_)) => return Ordering::Less,
                (Some(_), None) => return Ordering::Greater,
                (Some(p), Some(q)) => {
                    let o = match (p.parse::<u64>(), q.parse::<u64>()) {
                        (Ok(n), Ok(m)) => n.cmp(&m),
                        (Ok(_), Err(_)) => Ordering::Less,
                        (Err(_), Ok(_)) => Ordering::Greater,
                        _ => p.cmp(q),
                    };
                    if o != Ordering::Equal {
                        return o;
                    }
                }
            }
        }
    }
    let (ca, pa) = split(a);
    let (cb, pb) = split(b);
    for i in 0..ca.len().max(cb.len()) {
        let (x, y) = (
            ca.get(i).copied().unwrap_or(0),
            cb.get(i).copied().unwrap_or(0),
        );
        if x != y {
            return x.cmp(&y);
        }
    }
    match (pa, pb) {
        (None, None) => Ordering::Equal,
        (Some(_), None) => Ordering::Less,
        (None, Some(_)) => Ordering::Greater,
        (Some(x), Some(y)) => cmp_pre(x, y),
    }
}

pub fn is_prerelease(version: &str) -> bool {
    version.trim_start_matches('v').contains('-')
}

/// Compares the manifest with the running version for one platform.
pub fn evaluate(manifest: &Manifest, current: &str, target: &str) -> ReleaseCheck {
    let offered = manifest.artifacts.iter().any(|a| a.target == target);
    let newer = compare_versions(&manifest.version, current) == Ordering::Greater;
    let required = manifest
        .minimum_version
        .as_deref()
        .is_some_and(|min| compare_versions(current, min) == Ordering::Less);
    ReleaseCheck {
        from_version: current.to_string(),
        target_version: (newer && offered).then(|| manifest.version.clone()),
        required,
    }
}

/// Refuses to install `offered` unless it is strictly newer than `current`.
pub fn ensure_upgrade(current: &str, offered: &str) -> Result<(), String> {
    match compare_versions(offered, current) {
        Ordering::Greater => Ok(()),
        Ordering::Equal => Err(format!("Version {offered} is already installed.")),
        Ordering::Less => Err(format!(
            "Refusing to downgrade from {current} to {offered}."
        )),
    }
}

/// Message covered by an artifact signature.
pub fn signed_message(version: &str, target: &str, sha256_hex: &str) -> String {
    format!(
        "{PRODUCT}\n{version}\n{target}\n{}",
        sha256_hex.to_ascii_lowercase()
    )
}

pub fn sha256_hex(bytes: &[u8]) -> String {
    Sha256::digest(bytes)
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

pub fn decode_public_key(pubkey_b64: &str) -> Result<VerifyingKey, String> {
    let bytes: [u8; 32] = B64
        .decode(pubkey_b64.trim())
        .ok()
        .and_then(|v| v.try_into().ok())
        .ok_or("The update signing key is invalid.")?;
    VerifyingKey::from_bytes(&bytes).map_err(|_| "The update signing key is invalid.".to_string())
}

fn decode_signature(sig_b64: &str) -> Result<Signature, String> {
    let bytes: [u8; 64] = B64
        .decode(sig_b64.trim())
        .ok()
        .and_then(|v| v.try_into().ok())
        .ok_or("The update signature is invalid.")?;
    Ok(Signature::from_bytes(&bytes))
}

/// Checks downloaded bytes against the manifest entry and the release key.
pub fn verify_artifact(
    bytes: &[u8],
    version: &str,
    artifact: &Artifact,
    pubkey_b64: &str,
) -> Result<(), String> {
    let digest = sha256_hex(bytes);
    if !digest.eq_ignore_ascii_case(artifact.sha256.trim()) {
        return Err("The downloaded update does not match its checksum.".into());
    }
    let key = decode_public_key(pubkey_b64)?;
    let sig = decode_signature(&artifact.signature)?;
    key.verify(
        signed_message(version, &artifact.target, &digest).as_bytes(),
        &sig,
    )
    .map_err(|_| "The update signature is invalid.".to_string())
}

/// Verifies the detached signature over the raw manifest bytes, then parses it.
pub fn verify_manifest(bytes: &[u8], sig_b64: &str, pubkey_b64: &str) -> Result<Manifest, String> {
    let key = decode_public_key(pubkey_b64)?;
    let sig = decode_signature(sig_b64)
        .map_err(|_| "The release manifest signature is invalid.".to_string())?;
    key.verify(bytes, &sig)
        .map_err(|_| "The release manifest signature is invalid.".to_string())?;
    let manifest: Manifest = serde_json::from_slice(bytes)
        .map_err(|_| "The release manifest is invalid.".to_string())?;
    if !manifest.product.is_empty() && manifest.product != PRODUCT {
        return Err("The release manifest is invalid.".into());
    }
    Ok(manifest)
}

// ---------------------------------------------------------------------------------------------
// Signing side (release tooling and tests)
// ---------------------------------------------------------------------------------------------

/// Reads a private key: base64 of a 32-byte seed (format of Sparkle `generate_keys -x` and of
/// `scripts/release/gen-update-key.sh`) or of a legacy 64-byte seed+public pair.
pub fn signing_key_from_b64(secret_b64: &str) -> Result<SigningKey, String> {
    let bytes = B64
        .decode(secret_b64.trim())
        .map_err(|_| "The private signing key is not valid base64.".to_string())?;
    let seed: [u8; 32] = match bytes.len() {
        32 | 64 => bytes[..32].try_into().expect("32 bytes"),
        _ => return Err("The private signing key must be 32 or 64 bytes.".into()),
    };
    Ok(SigningKey::from_bytes(&seed))
}

pub fn generate_signing_key() -> SigningKey {
    let mut seed = [0u8; 32];
    rand::RngCore::fill_bytes(&mut rand::rngs::OsRng, &mut seed);
    SigningKey::from_bytes(&seed)
}

pub fn secret_to_b64(key: &SigningKey) -> String {
    B64.encode(key.to_bytes())
}

pub fn public_key_b64(key: &SigningKey) -> String {
    B64.encode(key.verifying_key().to_bytes())
}

/// Base64 Ed25519 signature over raw bytes (manifest signature, Sparkle `sparkle:edSignature`).
pub fn sign_bytes(key: &SigningKey, bytes: &[u8]) -> String {
    B64.encode(key.sign(bytes).to_bytes())
}

/// Builds a signed artifact entry for `bytes`.
pub fn sign_artifact(
    key: &SigningKey,
    bytes: &[u8],
    version: &str,
    target: &str,
    url: &str,
) -> Artifact {
    let digest = sha256_hex(bytes);
    Artifact {
        target: target.into(),
        url: url.into(),
        signature: sign_bytes(key, signed_message(version, target, &digest).as_bytes()),
        sha256: digest,
        size: Some(bytes.len() as u64),
    }
}

/// Resolves an artifact URL relative to the manifest URL.
pub fn resolve_url(manifest_url: &str, url: &str) -> String {
    if url.contains("://") {
        return url.to_string();
    }
    match manifest_url.rfind('/') {
        Some(i) => format!("{}/{}", &manifest_url[..i], url.trim_start_matches('/')),
        None => url.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn key() -> (SigningKey, String) {
        let sk = SigningKey::from_bytes(&[7u8; 32]);
        let pk = public_key_b64(&sk);
        (sk, pk)
    }

    fn manifest(sk: &SigningKey, version: &str) -> Manifest {
        Manifest {
            product: PRODUCT.into(),
            version: version.into(),
            channel: Some(Channel::Stable),
            minimum_version: None,
            published_at: None,
            notes_url: None,
            artifacts: vec![sign_artifact(
                sk,
                b"bin",
                version,
                "aarch64-macos",
                "fondationd-aarch64-macos",
            )],
        }
    }

    #[test]
    fn versions_compare_as_semver() {
        assert_eq!(compare_versions("0.10.0", "0.9.9"), Ordering::Greater);
        assert_eq!(compare_versions("v1.2", "1.2.0"), Ordering::Equal);
        assert_eq!(compare_versions("1.0.0-beta.1", "1.0.0"), Ordering::Less);
        assert_eq!(
            compare_versions("1.0.0-beta.10", "1.0.0-beta.9"),
            Ordering::Greater
        );
        assert_eq!(
            compare_versions("1.0.0-alpha", "1.0.0-beta"),
            Ordering::Less
        );
        assert_eq!(compare_versions("1.0.0+abc", "1.0.0"), Ordering::Equal);
        assert!(is_prerelease("v0.2.0-beta.1"));
        assert!(!is_prerelease("0.2.0"));
    }

    #[test]
    fn channel_parses() {
        assert_eq!("Beta".parse::<Channel>().unwrap(), Channel::Beta);
        assert_eq!("stable".parse::<Channel>().unwrap().to_string(), "stable");
        assert!("nightly".parse::<Channel>().is_err());
    }

    #[test]
    fn valid_manifest_is_accepted() {
        let (sk, pk) = key();
        let bytes = serde_json::to_vec_pretty(&manifest(&sk, "0.2.0")).unwrap();
        let sig = sign_bytes(&sk, &bytes);
        let m = verify_manifest(&bytes, &sig, &pk).unwrap();
        assert_eq!(m.version, "0.2.0");
        let check = evaluate(&m, "0.1.0", "aarch64-macos");
        assert_eq!(check.target_version.as_deref(), Some("0.2.0"));
        assert!(verify_artifact(b"bin", &m.version, &m.artifacts[0], &pk).is_ok());
    }

    #[test]
    fn manifest_with_invalid_signature_is_refused() {
        let (sk, pk) = key();
        let bytes = serde_json::to_vec(&manifest(&sk, "0.2.0")).unwrap();
        let sig = sign_bytes(&sk, &bytes);
        // Tampered bytes (version bumped after signing).
        let tampered = String::from_utf8(bytes.clone())
            .unwrap()
            .replace("0.2.0", "9.9.9");
        assert_eq!(
            verify_manifest(tampered.as_bytes(), &sig, &pk).unwrap_err(),
            "The release manifest signature is invalid."
        );
        // Signed by another key.
        let other = SigningKey::from_bytes(&[9u8; 32]);
        let forged = sign_bytes(&other, &bytes);
        assert_eq!(
            verify_manifest(&bytes, &forged, &pk).unwrap_err(),
            "The release manifest signature is invalid."
        );
        // Garbage signature.
        assert!(verify_manifest(&bytes, "not-base64!", &pk).is_err());
        // Artifact signature replayed for another version.
        let m = manifest(&sk, "0.2.0");
        assert_eq!(
            verify_artifact(b"bin", "0.3.0", &m.artifacts[0], &pk).unwrap_err(),
            "The update signature is invalid."
        );
    }

    #[test]
    fn wrong_checksum_is_refused() {
        let (sk, pk) = key();
        let m = manifest(&sk, "0.2.0");
        assert_eq!(
            verify_artifact(b"other bytes", "0.2.0", &m.artifacts[0], &pk).unwrap_err(),
            "The downloaded update does not match its checksum."
        );
        // Checksum edited to match other bytes: the signature no longer matches.
        let mut a = m.artifacts[0].clone();
        a.sha256 = sha256_hex(b"other bytes");
        assert_eq!(
            verify_artifact(b"other bytes", "0.2.0", &a, &pk).unwrap_err(),
            "The update signature is invalid."
        );
    }

    #[test]
    fn downgrade_is_refused() {
        let (sk, _) = key();
        let m = manifest(&sk, "0.1.0");
        assert_eq!(evaluate(&m, "0.2.0", "aarch64-macos").target_version, None);
        assert_eq!(
            ensure_upgrade("0.2.0", "0.1.0").unwrap_err(),
            "Refusing to downgrade from 0.2.0 to 0.1.0."
        );
        assert!(ensure_upgrade("0.2.0", "0.2.0").is_err());
        assert!(ensure_upgrade("0.2.0-beta.2", "0.2.0").is_ok());
        assert!(ensure_upgrade("0.2.0", "0.2.0-beta.3").is_err());
    }

    #[test]
    fn evaluate_respects_platform_and_minimum() {
        let (sk, _) = key();
        let mut m = manifest(&sk, "0.2.0");
        m.minimum_version = Some("0.1.5".into());
        let r = evaluate(&m, "0.1.0", "aarch64-macos");
        assert!(r.required);
        assert_eq!(evaluate(&m, "0.1.0", "x86_64-linux").target_version, None);
    }

    /// The Windows release: its zip under the `x86_64-windows` key, the key this build reports
    /// on Windows.
    #[test]
    fn manifest_accepts_windows_target() {
        let (sk, pk) = key();
        let zip = b"PK\x03\x04 zip bytes";
        let mut m = manifest(&sk, "0.3.0");
        m.artifacts.push(sign_artifact(
            &sk,
            zip,
            "0.3.0",
            "x86_64-windows",
            "fondationd-x86_64-pc-windows-msvc.zip",
        ));
        let bytes = serde_json::to_vec(&m).unwrap();
        let m = verify_manifest(&bytes, &sign_bytes(&sk, &bytes), &pk).unwrap();
        let r = evaluate(&m, "0.2.0", "x86_64-windows");
        assert_eq!(r.target_version.as_deref(), Some("0.3.0"));
        let a = m
            .artifacts
            .iter()
            .find(|a| a.target == "x86_64-windows")
            .unwrap();
        assert!(verify_artifact(zip, "0.3.0", a, &pk).is_ok());
        // The signature of one target is not accepted for another.
        let mut other = a.clone();
        other.target = "x86_64-linux".into();
        assert!(verify_artifact(zip, "0.3.0", &other, &pk).is_err());
        if cfg!(all(windows, target_arch = "x86_64")) {
            assert_eq!(crate::platform_target(), "x86_64-windows");
        }
    }

    #[test]
    fn keys_round_trip_and_accept_legacy_pair() {
        let sk = generate_signing_key();
        let b64 = secret_to_b64(&sk);
        assert_eq!(
            signing_key_from_b64(&b64).unwrap().to_bytes(),
            sk.to_bytes()
        );
        let mut pair = sk.to_bytes().to_vec();
        pair.extend_from_slice(&sk.verifying_key().to_bytes());
        assert_eq!(
            signing_key_from_b64(&B64.encode(pair)).unwrap().to_bytes(),
            sk.to_bytes()
        );
        assert!(signing_key_from_b64("AAAA").is_err());
        assert!(decode_public_key(&public_key_b64(&sk)).is_ok());
    }

    #[test]
    fn urls_resolve_relative_to_manifest() {
        assert_eq!(
            resolve_url("http://h:1/rel/m.json", "fondationd-0.2.0"),
            "http://h:1/rel/fondationd-0.2.0"
        );
        assert_eq!(resolve_url("file:///tmp/r/m.json", "a"), "file:///tmp/r/a");
        assert_eq!(
            resolve_url("http://h/m.json", "https://cdn/x"),
            "https://cdn/x"
        );
    }
}
