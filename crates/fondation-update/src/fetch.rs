//! Locating and downloading the signed manifest of the latest GitHub Release.
//!
//! - `stable`, no token: `https://github.com/<repo>/releases/latest/download/<asset>`
//!   (GitHub redirects to the newest non-prerelease release).
//! - `beta`, or any channel with a token: the GitHub REST API lists releases; the newest one
//!   allowed by the channel that carries both manifest assets wins.
//! - `FONDATION_UPDATE_MANIFEST_URL` (or an explicit override) replaces all of this, for a
//!   mirror, a local file server or a `file://` path; the signature is read from `<url>.sig`.
//!
//! A token (`FONDATION_GITHUB_TOKEN`, then `GITHUB_TOKEN`) is needed while the repository is
//! private; assets are then downloaded through the API with `Accept: application/octet-stream`.

use std::collections::HashMap;
use std::time::Duration;

use serde::Deserialize;

use crate::manifest::{Channel, Manifest, resolve_url, verify_manifest};
use crate::{DEFAULT_REPO, MANIFEST_ASSET, MANIFEST_SIG_ASSET};

/// Where the manifest of the selected release lives.
#[derive(Debug, Clone, PartialEq)]
pub struct Source {
    pub manifest_url: String,
    pub signature_url: String,
    /// Asset name to download URL, when the release was found through the API.
    pub assets: HashMap<String, String>,
    /// Download through the GitHub API (asset URLs need `Accept: application/octet-stream`).
    pub api_download: bool,
    pub release_tag: Option<String>,
}

impl Source {
    pub fn from_manifest_url(url: &str) -> Self {
        Source {
            manifest_url: url.to_string(),
            signature_url: format!("{url}.sig"),
            assets: HashMap::new(),
            api_download: false,
            release_tag: None,
        }
    }

    /// Download URL of an artifact (asset name or URL from the manifest).
    pub fn artifact_url(&self, url: &str) -> String {
        if !url.contains("://")
            && let Some(u) = self.assets.get(url.trim_start_matches('/'))
        {
            return u.clone();
        }
        resolve_url(&self.manifest_url, url)
    }
}

pub fn token_from_env() -> Option<String> {
    ["FONDATION_GITHUB_TOKEN", "GITHUB_TOKEN"]
        .iter()
        .filter_map(|k| std::env::var(k).ok())
        .find(|v| !v.trim().is_empty())
}

fn client(timeout: Duration) -> Result<reqwest::Client, String> {
    reqwest::Client::builder()
        .timeout(timeout)
        .user_agent(concat!("fondationd-updater/", env!("CARGO_PKG_VERSION")))
        .build()
        .map_err(|e| e.to_string())
}

#[derive(Deserialize)]
struct GhAsset {
    name: String,
    url: String,
    browser_download_url: String,
}

#[derive(Deserialize)]
struct GhRelease {
    tag_name: String,
    #[serde(default)]
    draft: bool,
    #[serde(default)]
    prerelease: bool,
    #[serde(default)]
    assets: Vec<GhAsset>,
}

/// Picks the newest release the channel accepts that carries both manifest assets.
fn pick_release(releases: Vec<GhRelease>, channel: Channel, api_download: bool) -> Option<Source> {
    releases
        .into_iter()
        .filter(|r| !r.draft && (channel == Channel::Beta || !r.prerelease))
        .find_map(|r| {
            let assets: HashMap<String, String> = r
                .assets
                .into_iter()
                .map(|a| {
                    (
                        a.name,
                        if api_download {
                            a.url
                        } else {
                            a.browser_download_url
                        },
                    )
                })
                .collect();
            let manifest_url = assets.get(MANIFEST_ASSET)?.clone();
            let signature_url = assets.get(MANIFEST_SIG_ASSET)?.clone();
            Some(Source {
                manifest_url,
                signature_url,
                assets,
                api_download,
                release_tag: Some(r.tag_name),
            })
        })
}

/// Finds the manifest for `channel`. `override_url` wins (env `FONDATION_UPDATE_MANIFEST_URL`).
pub async fn resolve_source(
    channel: Channel,
    override_url: Option<&str>,
    token: Option<&str>,
) -> Result<Source, String> {
    if let Some(url) = override_url.filter(|u| !u.trim().is_empty()) {
        return Ok(Source::from_manifest_url(url.trim()));
    }
    let repo = std::env::var("FONDATION_RELEASES_REPO")
        .ok()
        .filter(|r| r.contains('/'))
        .unwrap_or_else(|| DEFAULT_REPO.to_string());
    if channel == Channel::Stable && token.is_none() {
        let base = format!("https://github.com/{repo}/releases/latest/download");
        return Ok(Source {
            manifest_url: format!("{base}/{MANIFEST_ASSET}"),
            signature_url: format!("{base}/{MANIFEST_SIG_ASSET}"),
            assets: HashMap::new(),
            api_download: false,
            release_tag: None,
        });
    }
    let api =
        std::env::var("FONDATION_GITHUB_API").unwrap_or_else(|_| "https://api.github.com".into());
    let url = format!(
        "{}/repos/{repo}/releases?per_page=30",
        api.trim_end_matches('/')
    );
    let mut req = client(Duration::from_secs(20))?
        .get(&url)
        .header("Accept", "application/vnd.github+json");
    if let Some(t) = token {
        req = req.bearer_auth(t);
    }
    let resp = req
        .send()
        .await
        .map_err(|_| "Could not reach GitHub to check for updates.".to_string())?;
    if !resp.status().is_success() {
        return Err(format!(
            "GitHub answered {} while listing releases.",
            resp.status().as_u16()
        ));
    }
    let releases: Vec<GhRelease> = resp
        .json()
        .await
        .map_err(|_| "GitHub returned an unexpected release list.".to_string())?;
    pick_release(releases, channel, token.is_some())
        .ok_or_else(|| format!("No {channel} release with a signed manifest was found."))
}

/// The `file://` URL of a local path: `file:///home/me/m.json`, on Windows
/// `file:///C:/Users/me/m.json` (forward slashes, so artifact URLs resolve next to it).
pub fn file_url(path: &std::path::Path) -> String {
    #[cfg(windows)]
    {
        format!("file:///{}", path.display().to_string().replace('\\', "/"))
    }
    #[cfg(not(windows))]
    {
        format!("file://{}", path.display())
    }
}

/// The local path of a `file://` URL. Windows: `file:///C:/x` is `C:/x`.
fn file_url_path(rest: &str) -> &str {
    #[cfg(windows)]
    {
        let b = rest.as_bytes();
        if b.len() >= 3 && b[0] == b'/' && b[1].is_ascii_alphabetic() && b[2] == b':' {
            return &rest[1..];
        }
    }
    rest
}

/// Downloads `url` (`http(s)://` or `file://`).
pub async fn fetch_bytes(
    url: &str,
    token: Option<&str>,
    api_download: bool,
    timeout: Duration,
) -> Result<Vec<u8>, String> {
    if let Some(path) = url.strip_prefix("file://").map(file_url_path) {
        return tokio::fs::read(path)
            .await
            .map_err(|e| format!("Could not read {path}: {e}"));
    }
    let mut req = client(timeout)?.get(url);
    if api_download {
        req = req.header("Accept", "application/octet-stream");
    }
    if let Some(t) = token.filter(|_| url.starts_with("https://api.github.com") || api_download) {
        req = req.bearer_auth(t);
    }
    let resp = req
        .send()
        .await
        .map_err(|e| format!("Could not download {url}: {e}"))?;
    if !resp.status().is_success() {
        return Err(format!(
            "Download failed ({}) for {url}.",
            resp.status().as_u16()
        ));
    }
    resp.bytes()
        .await
        .map(|b| b.to_vec())
        .map_err(|e| format!("Could not download {url}: {e}"))
}

/// Downloads and verifies the manifest and its detached signature.
pub async fn fetch_verified_manifest(
    source: &Source,
    pubkey_b64: &str,
    token: Option<&str>,
) -> Result<Manifest, String> {
    let t = Duration::from_secs(20);
    let bytes = fetch_bytes(&source.manifest_url, token, source.api_download, t).await?;
    let sig = fetch_bytes(&source.signature_url, token, source.api_download, t)
        .await
        .map_err(|_| "The release has no manifest signature; refusing to trust it.".to_string())?;
    verify_manifest(&bytes, String::from_utf8_lossy(&sig).trim(), pubkey_b64)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::manifest::{public_key_b64, sign_artifact, sign_bytes};
    use ed25519_dalek::SigningKey;

    fn rel(tag: &str, prerelease: bool, with_assets: bool) -> GhRelease {
        let assets = if with_assets {
            [
                MANIFEST_ASSET,
                MANIFEST_SIG_ASSET,
                "fondationd-aarch64-macos",
            ]
            .iter()
            .map(|n| GhAsset {
                name: n.to_string(),
                url: format!("https://api.github.com/assets/{tag}/{n}"),
                browser_download_url: format!("https://github.com/dl/{tag}/{n}"),
            })
            .collect()
        } else {
            vec![]
        };
        GhRelease {
            tag_name: tag.into(),
            draft: false,
            prerelease,
            assets,
        }
    }

    #[test]
    fn channel_selects_release() {
        let list = || {
            vec![
                rel("v0.3.0-beta.1", true, true),
                rel("v0.2.1", false, false),
                rel("v0.2.0", false, true),
            ]
        };
        assert_eq!(
            pick_release(list(), Channel::Beta, false)
                .unwrap()
                .release_tag
                .as_deref(),
            Some("v0.3.0-beta.1")
        );
        let stable = pick_release(list(), Channel::Stable, false).unwrap();
        assert_eq!(stable.release_tag.as_deref(), Some("v0.2.0"));
        assert_eq!(
            stable.artifact_url("fondationd-aarch64-macos"),
            "https://github.com/dl/v0.2.0/fondationd-aarch64-macos"
        );
        let api = pick_release(list(), Channel::Stable, true).unwrap();
        assert!(
            api.manifest_url
                .starts_with("https://api.github.com/assets/")
        );
    }

    #[tokio::test]
    async fn stable_without_token_uses_latest_download() {
        let s = resolve_source(Channel::Stable, None, None).await.unwrap();
        assert!(
            s.manifest_url
                .ends_with("/releases/latest/download/fondationd-manifest.json")
        );
        assert!(s.signature_url.ends_with(".json.sig"));
        let o = resolve_source(Channel::Beta, Some("file:///x/m.json"), None)
            .await
            .unwrap();
        assert_eq!(o.signature_url, "file:///x/m.json.sig");
    }

    #[tokio::test]
    async fn file_manifest_round_trip() {
        let dir = tempfile::tempdir().unwrap();
        let sk = SigningKey::from_bytes(&[3u8; 32]);
        let m = Manifest {
            product: "fondationd".into(),
            version: "0.5.0".into(),
            channel: Some(Channel::Stable),
            minimum_version: None,
            published_at: None,
            notes_url: None,
            artifacts: vec![sign_artifact(&sk, b"x", "0.5.0", "t", "bin")],
        };
        let bytes = serde_json::to_vec(&m).unwrap();
        let path = dir.path().join(MANIFEST_ASSET);
        std::fs::write(&path, &bytes).unwrap();
        let url = file_url(&path);
        let src = Source::from_manifest_url(&url);
        // Missing signature: refused.
        assert!(
            fetch_verified_manifest(&src, &public_key_b64(&sk), None)
                .await
                .is_err()
        );
        std::fs::write(dir.path().join(MANIFEST_SIG_ASSET), sign_bytes(&sk, &bytes)).unwrap();
        let got = fetch_verified_manifest(&src, &public_key_b64(&sk), None)
            .await
            .unwrap();
        assert_eq!(got, m);
        assert_eq!(
            src.artifact_url("bin"),
            format!("{}/bin", file_url(dir.path()))
        );
    }
}
