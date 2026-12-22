//! Provider catalog of the native engine: models, base URLs and vault key names.

use crate::model::NativeVendor;

/// Environment variable that points every vendor at one base URL (end-to-end tests). Read only
/// in test and debug builds: a release daemon never sends an API key elsewhere because of it.
#[cfg(any(test, debug_assertions))]
const BASE_URL_ENV: &str = "FONDATION_BOTS_NATIVE_BASE_URL";

impl NativeVendor {
    /// Every vendor, in the order the apps list them.
    pub const ALL: [NativeVendor; 3] = [Self::Anthropic, Self::Xai, Self::Openai];

    /// Wire name, the same as the serde form (`anthropic`, `xai`, `openai`).
    pub fn slug(self) -> &'static str {
        match self {
            Self::Anthropic => "anthropic",
            Self::Xai => "xai",
            Self::Openai => "openai",
        }
    }

    /// Name shown in the apps.
    pub fn label(self) -> &'static str {
        match self {
            Self::Anthropic => "Anthropic",
            Self::Xai => "xAI Grok",
            Self::Openai => "OpenAI",
        }
    }

    /// Model a new native bot starts with: the first of [`Self::models`].
    pub fn default_model(self) -> &'static str {
        self.models()[0]
    }

    /// Models offered for this vendor, the default first.
    pub fn models(self) -> &'static [&'static str] {
        match self {
            Self::Anthropic => &[
                "claude-opus-5-6",
                "claude-opus-5-5",
                "claude-sonnet-5-6",
                "claude-sonnet-5-5",
                "claude-haiku-5-5",
            ],
            Self::Xai => &["grok-4.7", "grok-4.3"],
            Self::Openai => &["gpt-6.2-sol", "gpt-6.3-astra", "gpt-6.1-terra"],
        }
    }

    /// Official API base URL (see [`base_url`] for the test override).
    pub fn default_base_url(self) -> &'static str {
        match self {
            Self::Anthropic => "https://api.anthropic.com",
            Self::Xai => "https://api.x.ai/v1",
            Self::Openai => "https://api.openai.com/v1",
        }
    }

    /// Fixed vault entry of the vendor's API key (a bot's `secretId` may name another one).
    pub fn vault_name(self) -> &'static str {
        match self {
            Self::Anthropic => "BOT_ANTHROPIC_API_KEY",
            Self::Xai => "BOT_XAI_API_KEY",
            Self::Openai => "BOT_OPENAI_API_KEY",
        }
    }

    /// Vendor a model id belongs to: the vendor whose catalog lists it, else by family prefix
    /// (`claude-`, `grok-`, `gpt-`). `None` for any other id (a model the user priced).
    pub fn of_model(model: &str) -> Option<Self> {
        if let Some(v) = Self::ALL.into_iter().find(|v| v.models().contains(&model)) {
            return Some(v);
        }
        [
            ("claude-", Self::Anthropic),
            ("grok-", Self::Xai),
            ("gpt-", Self::Openai),
        ]
        .into_iter()
        .find(|(prefix, _)| model.starts_with(prefix))
        .map(|(_, v)| v)
    }

    /// Inverse of [`Self::slug`], exact match.
    pub fn from_slug(s: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|v| v.slug() == s)
    }
}

/// Base URL of a vendor: `FONDATION_BOTS_NATIVE_BASE_URL` when set and non-empty in a test or
/// debug build (end-to-end tests), else the vendor's official URL. Release builds ignore it.
pub fn base_url(vendor: NativeVendor) -> String {
    base_url_with(vendor, env_override())
}

#[cfg(any(test, debug_assertions))]
fn env_override() -> Option<String> {
    std::env::var(BASE_URL_ENV).ok()
}

#[cfg(not(any(test, debug_assertions)))]
fn env_override() -> Option<String> {
    None
}

fn base_url_with(vendor: NativeVendor, overridden: Option<String>) -> String {
    match overridden.map(|u| u.trim().trim_end_matches('/').to_string()) {
        Some(u) if !u.is_empty() => u,
        _ => vendor.default_base_url().to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn models_know_their_vendor() {
        for v in NativeVendor::ALL {
            for m in v.models() {
                assert_eq!(NativeVendor::of_model(m), Some(v), "{m}");
            }
        }
        assert_eq!(
            NativeVendor::of_model("claude-next"),
            Some(NativeVendor::Anthropic)
        );
        assert_eq!(NativeVendor::of_model("grok-9"), Some(NativeVendor::Xai));
        assert_eq!(NativeVendor::of_model("gpt-7"), Some(NativeVendor::Openai));
        assert_eq!(NativeVendor::of_model("my-local-model"), None);
    }

    #[test]
    fn vendor_catalog_values() {
        assert_eq!(NativeVendor::Anthropic.default_model(), "claude-opus-5-6");
        assert_eq!(NativeVendor::Xai.default_model(), "grok-4.7");
        assert_eq!(NativeVendor::Openai.default_model(), "gpt-6.2-sol");
        assert_eq!(
            NativeVendor::Anthropic.default_base_url(),
            "https://api.anthropic.com"
        );
        assert_eq!(NativeVendor::Xai.default_base_url(), "https://api.x.ai/v1");
        assert_eq!(
            NativeVendor::Openai.default_base_url(),
            "https://api.openai.com/v1"
        );
        assert_eq!(NativeVendor::Xai.vault_name(), "BOT_XAI_API_KEY");
        assert_eq!(
            NativeVendor::Anthropic.models(),
            &[
                "claude-opus-5-6",
                "claude-opus-5-5",
                "claude-sonnet-5-6",
                "claude-sonnet-5-5",
                "claude-haiku-5-5"
            ]
        );
        assert_eq!(
            NativeVendor::from_slug("openai"),
            Some(NativeVendor::Openai)
        );
        assert_eq!(NativeVendor::from_slug("gemini"), None);
    }

    #[test]
    fn slugs_round_trip_and_match_serde() {
        for v in NativeVendor::ALL {
            assert_eq!(NativeVendor::from_slug(v.slug()), Some(v));
            assert_eq!(serde_json::to_value(v).unwrap(), v.slug());
            assert_eq!(v.default_model(), v.models()[0]);
            for m in v.models() {
                assert!(
                    fondation_usage::scan::native_model_price(m).is_some(),
                    "{m}"
                );
            }
        }
    }

    #[test]
    fn base_url_without_override_is_official() {
        if std::env::var(BASE_URL_ENV).is_err() {
            for v in NativeVendor::ALL {
                assert_eq!(base_url(v), v.default_base_url());
            }
        }
    }

    #[test]
    fn base_url_override() {
        let v = NativeVendor::Xai;
        assert_eq!(base_url_with(v, None), "https://api.x.ai/v1");
        assert_eq!(base_url_with(v, Some(" ".into())), "https://api.x.ai/v1");
        assert_eq!(
            base_url_with(v, Some("http://127.0.0.1:9/".into())),
            "http://127.0.0.1:9"
        );
    }
}
