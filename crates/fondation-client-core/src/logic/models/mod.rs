//! MODELS: providers, their models, and which one a message goes to. Only the rules are here;
//! the plain wire types stay with the calls that read them.

pub mod brand;
pub mod phone;
pub mod picker;
pub mod recents;
pub mod references;
pub mod routing;
pub mod small;
pub mod wire;

use serde::Deserialize;

/// A provider instance of `GET /api/providers`: what the rules read. An unknown field is
/// ignored; a missing required one fails the whole list, as in Swift.
#[derive(Debug, Clone, PartialEq, Deserialize, uniffi::Record)]
pub struct ProviderInfo {
    pub instance_id: String,
    pub label: String,
    pub driver_kind: String,
    pub available: bool,
    pub version: Option<String>,
    pub default_model: Option<String>,
    pub models: Vec<ModelInfo>,
    /// `credentials` or `external` while the provider cannot list models.
    pub auth_required: Option<String>,
    /// Product behind an ACP instance (`opencode`, `gemini`...).
    pub brand: Option<String>,
    /// `agent`, `default`, `signin` or `unresponsive`; `None` for the built-in list.
    pub model_source: Option<String>,
    /// Unix seconds.
    pub models_refreshed_at: Option<f64>,
    pub capabilities: Option<ProviderCapabilities>,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct ProviderCapabilities {
    /// The agent takes Fondation's tools: needed for coordinator mode.
    pub can_inject_mcp: Option<bool>,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct ModelInfo {
    pub id: String,
    pub label: String,
    /// Provider behind a routed model.
    pub upstream: Option<String>,
    pub supports_fast_mode: Option<bool>,
    pub agents: Option<Vec<String>>,
    /// Reasoning levels of the model; none: every level.
    #[uniffi(default = None)]
    pub efforts: Option<Vec<String>>,
    #[uniffi(default = None)]
    pub default_effort: Option<String>,
}

/// `None`: the list cannot be read, keep the last one.
#[uniffi::export]
pub fn provider_list(body: String) -> Option<Vec<ProviderInfo>> {
    serde_json::from_str(&body).ok()
}
