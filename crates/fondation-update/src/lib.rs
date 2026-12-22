//! Release channel for `fondationd`: signed manifests published as GitHub Release assets,
//! verification (Ed25519 + SHA-256), downgrade protection and atomic install with rollback.
//!
//! A release publishes two assets next to the binaries:
//! - `fondationd-manifest.json`: the [`Manifest`] (version, channel, one [`Artifact`] per target);
//! - `fondationd-manifest.json.sig`: base64 Ed25519 signature over the exact manifest bytes.
//!
//! Each artifact also carries its own signature over `fondationd\n<version>\n<target>\n<sha256>`,
//! so a signature can never be replayed for another version or platform, even if a manifest
//! from another release is served.
//!
//! The same Ed25519 key signs the Sparkle appcast of the macOS app (Sparkle uses Ed25519 too),
//! so a release needs a single `UPDATE_SIGNING_KEY` secret.

pub mod fetch;
pub mod install;
#[cfg(windows)]
mod install_windows;
pub mod manifest;
#[cfg(windows)]
pub mod package;

pub use fetch::{Source, fetch_bytes, fetch_verified_manifest, resolve_source};
#[cfg(windows)]
pub use install::install_programs;
pub use install::{
    RollbackPoint, UpdateGuard, backup_path, cleanup_previous, install_binary, install_release,
    install_with_rollback, lock_updates, previous_schema, record_previous_schema, rollback,
    rollback_check, shown, version_health_check,
};
pub use manifest::*;

/// Product name written in manifests and signed messages.
pub const PRODUCT: &str = "fondationd";
/// Manifest asset name in a GitHub Release.
pub const MANIFEST_ASSET: &str = "fondationd-manifest.json";
/// Detached manifest signature asset name.
pub const MANIFEST_SIG_ASSET: &str = "fondationd-manifest.json.sig";

/// GitHub repository that publishes releases (`owner/name`), overridable at build time.
pub const DEFAULT_REPO: &str = match option_env!("FONDATION_RELEASES_REPO") {
    Some(r) => r,
    None => "QuentinCar0n/fondation",
};

/// Release signing public key built into the binary (base64, 32 bytes).
pub const EMBEDDED_PUBKEY: Option<&str> = option_env!("FONDATION_UPDATE_PUBKEY");

/// Platform key used to pick the artifact, e.g. `aarch64-macos`, `x86_64-linux`.
pub fn platform_target() -> String {
    format!("{}-{}", std::env::consts::ARCH, std::env::consts::OS)
}

/// True when this binary runs inside the Fondation macOS app bundle. The app updates itself
/// (and this helper) with Sparkle, so the daemon must not replace its own binary there.
pub fn is_embedded_in_app(exe: &std::path::Path) -> bool {
    if std::env::var("FONDATION_EMBEDDED").is_ok_and(|v| v == "1") {
        return true;
    }
    exe.to_string_lossy().contains(".app/Contents/Helpers/")
}
