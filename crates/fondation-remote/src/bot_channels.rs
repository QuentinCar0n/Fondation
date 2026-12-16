//! The bots' external channels (P3) in the daemon: the vault they keep Telegram tokens in, the
//! Telegram Bot API address, and the channel hub built with the bots runtime (`bots_glue`).

use std::net::IpAddr;
use std::sync::Arc;

use fondation_bots::channels::hub::{ChannelDeps, ChannelHub};
use fondation_bots::channels::telegram_api::TELEGRAM_API_URL;
use fondation_bots::channels::{InboxSink, SecretVault};
use fondation_bots::computer::HelperClient;
use fondation_store::FondationStore;

use crate::device_connectors;

/// Overrides the Bot API address (end-to-end tests against a fake server).
const TELEGRAM_API_URL_ENV: &str = "FONDATION_TELEGRAM_API_URL";
const VAULT_UNAVAILABLE: &str = "vault unavailable";

/// The device connectors vault (Keychain), seen from the channels. Without the connectors hub
/// every call fails: the routes answer 503 `vault_unavailable`.
pub struct HubVault;

impl SecretVault for HubVault {
    fn get(&self, name: &str) -> Result<Option<String>, String> {
        device_connectors::installed()
            .ok_or_else(|| VAULT_UNAVAILABLE.to_string())?
            .vault_secret(name)
    }
    fn put(&self, name: &str, value: &str, description: &str) -> Result<(), String> {
        device_connectors::installed()
            .ok_or_else(|| VAULT_UNAVAILABLE.to_string())?
            .vault_put(name, value, description)
    }
    fn delete(&self, name: &str) -> Result<(), String> {
        device_connectors::installed()
            .ok_or_else(|| VAULT_UNAVAILABLE.to_string())?
            .vault_delete(name)
            .map(|_| ())
    }
}

/// The daemon's channel hub. iMessage only on macOS.
pub fn channel_hub(
    store: Arc<FondationStore>,
    sink: Arc<dyn InboxSink>,
    helper: Arc<dyn HelperClient>,
) -> Arc<ChannelHub> {
    ChannelHub::new(ChannelDeps {
        store,
        sink,
        vault: Arc::new(HubVault),
        helper,
        telegram_api_url: telegram_api_url(),
        imessage_supported: cfg!(target_os = "macos"),
    })
}

/// `FONDATION_TELEGRAM_API_URL` when it is allowed ([`api_url_with`]), else the Bot API.
pub fn telegram_api_url() -> String {
    api_url_with(
        std::env::var(TELEGRAM_API_URL_ENV).ok(),
        cfg!(any(test, debug_assertions)),
    )
}

/// The token travels in the URL path (`/bot<token>/...`): an override is taken only in a test
/// or debug build, or when it points at this Mac (an `http`/`https` URL whose host is a
/// loopback address or `localhost`). Any other override is ignored, with a fixed warning that
/// never quotes it.
fn api_url_with(overridden: Option<String>, debug_build: bool) -> String {
    let Some(raw) = overridden
        .map(|u| u.trim().trim_end_matches('/').to_string())
        .filter(|u| !u.is_empty())
    else {
        return TELEGRAM_API_URL.to_string();
    };
    if debug_build || is_loopback_url(&raw) {
        raw
    } else {
        tracing::warn!("bots_telegram_api_url_override_ignored");
        TELEGRAM_API_URL.to_string()
    }
}

fn is_loopback_url(raw: &str) -> bool {
    let Ok(url) = reqwest::Url::parse(raw) else {
        return false;
    };
    if !matches!(url.scheme(), "http" | "https")
        || !url.username().is_empty()
        || url.password().is_some()
    {
        return false;
    }
    let Some(host) = url.host_str() else {
        return false;
    };
    host.eq_ignore_ascii_case("localhost")
        || host
            .trim_start_matches('[')
            .trim_end_matches(']')
            .parse::<IpAddr>()
            .is_ok_and(|ip| ip.is_loopback())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn override_needs_a_debug_build_or_a_loopback_host() {
        assert_eq!(api_url_with(None, false), TELEGRAM_API_URL);
        assert_eq!(api_url_with(Some("  ".into()), true), TELEGRAM_API_URL);
        for local in [
            "http://127.0.0.1:8081/",
            "http://localhost:9",
            "https://[::1]:443",
            "http://127.5.0.1",
        ] {
            assert_eq!(
                api_url_with(Some(local.into()), false),
                local.trim_end_matches('/'),
                "{local}"
            );
        }
        for remote in [
            "https://evil.example.com",
            "http://10.0.0.2:80",
            "http://localhost.evil.com",
            "http://127.0.0.1.nip.io",
            "ftp://127.0.0.1",
            "http://user@127.0.0.1",
            "http://:pw@127.0.0.1",
            "not a url",
        ] {
            assert_eq!(
                api_url_with(Some(remote.into()), false),
                TELEGRAM_API_URL,
                "{remote}"
            );
        }
        // Test and debug builds take any override (end-to-end tests).
        assert_eq!(
            api_url_with(Some("http://fake.test:1".into()), true),
            "http://fake.test:1"
        );
    }
}
