//! Bots that run on a vendor's API with a key of the user (`NativeEngineDraft.swift`,
//! `FondationAPI+BotsNative.swift`): the draft of the engine, today's cost, and the refusals.

use serde_json::json;

use super::calls::BotApiError;
use super::model::BotEngine;
use super::wire::{Obj, list, object};
use crate::logic::error::LogicError;
use crate::logic::plan::CallPlan;
use crate::logic::swift;
use crate::request::RequestMethod;

/// A vendor the machine can call. The key itself never comes back.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct NativeVendor {
    pub vendor: String,
    pub label: String,
    pub models: Vec<String>,
    pub default_model: String,
    /// `BOT_<VENDOR>_API_KEY`: the name of the key in the vault of the machine.
    pub secret_id: String,
    pub has_key: bool,
}

/// `GET /api/bots/native/vendors`. A 404 is an older machine: no vendor.
#[uniffi::export]
pub fn native_vendors(json: String) -> Result<Vec<NativeVendor>, LogicError> {
    let read = |o: Obj| {
        Some(NativeVendor {
            vendor: o.str("vendor")?,
            label: o.str("label")?,
            models: o.strings("models")?,
            default_model: o.str("defaultModel")?,
            secret_id: o.str("secretId")?,
            has_key: o.bool("hasKey")?,
        })
    };
    list(&json, read).ok_or_else(|| LogicError::Json {
        detail: "not a list of vendors".into(),
    })
}

/// The engine being edited.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct NativeEngineDraft {
    pub vendor: String,
    pub model: String,
    pub secret_id: String,
}

/// The draft of a stored engine; for another kind of engine, the first vendor with a key, else
/// the first one. None without vendors.
#[uniffi::export]
pub fn native_engine_draft(
    engine: BotEngine,
    vendors: Vec<NativeVendor>,
) -> Option<NativeEngineDraft> {
    if engine.is_native() {
        return Some(NativeEngineDraft {
            vendor: engine.vendor.unwrap_or_default(),
            model: engine.model.unwrap_or_default(),
            secret_id: engine.secret_id.unwrap_or_default(),
        });
    }
    let v = vendors.iter().find(|v| v.has_key).or(vendors.first())?;
    Some(draft_of(v))
}

fn draft_of(v: &NativeVendor) -> NativeEngineDraft {
    NativeEngineDraft {
        vendor: v.vendor.clone(),
        model: v.default_model.clone(),
        secret_id: v.secret_id.clone(),
    }
}

/// Another vendor: its default model, and its own key. A bot never uses the key of another vendor.
#[uniffi::export]
pub fn select_native_vendor(
    draft: NativeEngineDraft,
    vendor: String,
    vendors: Vec<NativeVendor>,
) -> NativeEngineDraft {
    let chosen = vendors.iter().find(|v| v.vendor == vendor);
    match chosen.filter(|_| vendor != draft.vendor) {
        Some(v) => draft_of(v),
        None => draft,
    }
}

/// The models to choose from: those of the vendor, and the one in use when it is no longer listed.
#[uniffi::export]
pub fn native_model_options(draft: NativeEngineDraft, vendors: Vec<NativeVendor>) -> Vec<String> {
    let vendor = vendors.into_iter().find(|v| v.vendor == draft.vendor);
    let mut models = vendor.map(|v| v.models).unwrap_or_default();
    if !draft.model.is_empty() && !models.contains(&draft.model) {
        models.push(draft.model);
    }
    models
}

/// The placeholder of the field of the key. `host`: the machine that keeps it.
#[uniffi::export]
pub fn native_key_hint(has_key: bool, host: String, label: String) -> String {
    if has_key {
        format!("Saved on {host}")
    } else {
        format!("Paste your {label} key")
    }
}

/// Why a typed text is no key; none when it may be one.
#[uniffi::export]
pub fn native_key_problem(key: String) -> Option<String> {
    let key = swift::trim(&key);
    (key.contains("://") || key.starts_with("op:"))
        .then(|| "Enter an API key, not a URL or secret reference.".into())
}

/// Whether the field keeps the typed key after a failed save: only when the machine did not get
/// it. Any answer of the machine empties the field.
#[uniffi::export]
pub fn keeps_native_key(error: BotApiError) -> bool {
    error.status == 0 || (matches!(error.status, 502..=504) && error.code.is_none())
}

/// A limit under one cent stops the bot for good.
#[uniffi::export]
pub fn bot_cost_limit_warning(limit_usd: f64) -> Option<String> {
    let accepted = (limit_usd * 100.0).round() >= 1.0;
    (!accepted).then(|| {
        "A limit of $0 refuses every request: this bot cannot run. Set at least $1.".into()
    })
}

/// "Claude · opus" under an engine; none when it is not whole.
#[uniffi::export]
pub fn bot_engine_summary(
    engine: BotEngine,
    providers: Vec<BotProviderName>,
    vendors: Vec<NativeVendor>,
) -> Option<String> {
    let filled = |s: Option<String>| s.filter(|s| !s.is_empty());
    let native = engine.is_native();
    let model = filled(engine.model)?;
    if native {
        let vendor = filled(engine.vendor)?;
        let label = match vendors.into_iter().find(|v| v.vendor == vendor) {
            Some(v) => v.label,
            None => match vendor.as_str() {
                "anthropic" => "Anthropic".into(),
                "xai" => "xAI".into(),
                "openai" => "OpenAI".into(),
                _ => vendor,
            },
        };
        return Some(format!("{label} · {model}"));
    }
    if engine.kind != "provider" {
        return None;
    }
    let id = filled(engine.provider_instance_id)?;
    let Some(p) = providers.into_iter().find(|p| p.instance_id == id) else {
        return Some(format!("{id} · {model}"));
    };
    let label = p.models.into_iter().find(|m| m.id == model);
    Some(format!(
        "{} · {}",
        p.label,
        label.map_or(model, |m| m.label)
    ))
}

/// A provider of the machine, as far as the summary needs it.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotProviderName {
    pub instance_id: String,
    pub label: String,
    pub models: Vec<BotModelName>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotModelName {
    pub id: String,
    pub label: String,
}

// ---- Cost ----

/// What a bot spent today. The day is the one of the machine; a bot on a provider spends 0.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct BotDayCost {
    pub day: String,
    /// None when the day could not be read.
    pub usd: Option<f64>,
    pub limit_usd: f64,
    pub input_tokens: i64,
    pub output_tokens: i64,
    pub requests: i64,
    pub error: Option<String>,
    /// "1.23 $ of 5.00 $ today". Computed by the core.
    pub line: String,
}

/// `GET /api/bots/<id>/cost`.
#[uniffi::export]
pub fn bot_day_cost(json: String) -> Option<BotDayCost> {
    object(&json, |o| {
        let usd = match o.get("usd") {
            Some(v) => Some(v.as_f64()?),
            None => None,
        };
        let limit_usd = o.number("limitUsd")?;
        Some(BotDayCost {
            day: o.str("day")?,
            line: match usd {
                Some(usd) => format!("{usd:.2} $ of {limit_usd:.2} $ today"),
                None => format!("Today's spend could not be read (limit {limit_usd:.2} $)"),
            },
            usd,
            limit_usd,
            input_tokens: o.int("inputTokens").unwrap_or(0),
            output_tokens: o.int("outputTokens").unwrap_or(0),
            requests: o.int("requests").unwrap_or(0),
            error: o.str("error"),
        })
    })
}

// ---- Refusals ----

/// A refusal of the machine the app has its own words for.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum NativeRefusal {
    InvalidSecretId,
    ModelVendorMismatch,
    UnpricedModel,
    BadKey,
    UnknownVendor,
    VaultNotReady,
    EngineUnavailable,
    LocalTokenRequired,
}

/// The field a refusal shows under.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum NativeField {
    Engine,
    Vendor,
    Model,
    Key,
}

impl NativeRefusal {
    pub(super) fn message(self) -> &'static str {
        match self {
            Self::InvalidSecretId => "Store the key under this vendor's BOT_ name.",
            Self::ModelVendorMismatch => "Pick one of the vendor's models.",
            Self::UnpricedModel => {
                "Pick a model from the list, or add its price in the usage settings."
            }
            Self::BadKey => "Paste the key as one line, without spaces.",
            Self::UnknownVendor => "This daemon does not know this vendor. Update Fondation.",
            Self::VaultNotReady => {
                "The daemon's key vault is not available right now. Try again in a moment."
            }
            Self::EngineUnavailable => "This daemon cannot run native bots yet. Update Fondation.",
            Self::LocalTokenRequired => {
                "The daemon asks for its API token for this change. Make it from the Fondation app on the Mac that runs the daemon, or through Fondation Connect."
            }
        }
    }

    fn field(self) -> Option<NativeField> {
        Some(match self {
            Self::ModelVendorMismatch | Self::UnpricedModel => NativeField::Model,
            Self::InvalidSecretId | Self::BadKey | Self::VaultNotReady => NativeField::Key,
            Self::UnknownVendor => NativeField::Vendor,
            Self::EngineUnavailable => NativeField::Engine,
            Self::LocalTokenRequired => return None,
        })
    }

    /// A code decides alone. The text is for an older machine, which sends no code.
    pub(super) fn of(status: u16, message: &str, code: Option<&str>) -> Option<Self> {
        let m = swift::trim(message);
        Some(match (code, m) {
            (Some("invalid_secret_id"), _) => Self::InvalidSecretId,
            (Some("model_vendor_mismatch"), _) => Self::ModelVendorMismatch,
            (Some("unpriced_model"), _) => Self::UnpricedModel,
            (Some("bad_key" | "bad_key_body"), _) => Self::BadKey,
            (Some("unknown_vendor"), _) => Self::UnknownVendor,
            (Some("vault_unavailable"), _) => Self::VaultNotReady,
            (Some("engine_unavailable"), _) => Self::EngineUnavailable,
            (Some("local_token_required"), _) => Self::LocalTokenRequired,
            (Some(_), _) => return None,
            (None, "The key must be one line of printable characters, without spaces")
            | (None, r#"The body must be {"key": "..."}"#) => Self::BadKey,
            (None, "Unknown vendor") if status == 404 => Self::UnknownVendor,
            (None, "The vault is not ready yet") => Self::VaultNotReady,
            (None, "Engine not available yet") => Self::EngineUnavailable,
            _ if m.starts_with("Invalid secretId") || m.starts_with("invalid_secret_id") => {
                Self::InvalidSecretId
            }
            _ if m.starts_with("model_vendor_mismatch") => Self::ModelVendorMismatch,
            _ if m.starts_with("unpriced_model") => Self::UnpricedModel,
            _ if m.starts_with("This bot action needs the Fondation API token") => {
                Self::LocalTokenRequired
            }
            _ => return None,
        })
    }
}

/// How an error of the settings shows.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BotErrorView {
    pub message: String,
    pub refusal: Option<NativeRefusal>,
    /// Under this field; none: for the whole form.
    pub field: Option<NativeField>,
}

/// `native_engine`: the fields vendor, model and key show. Otherwise only the engine has one.
#[uniffi::export]
pub fn bot_error_view(error: BotApiError, native_engine: bool) -> BotErrorView {
    let refusal = NativeRefusal::of(error.status, &error.message, error.code.as_deref());
    BotErrorView {
        field: refusal
            .and_then(NativeRefusal::field)
            .filter(|f| native_engine || *f == NativeField::Engine),
        message: refusal.map_or(error.message, |r| r.message().into()),
        refusal,
    }
}

// ---- Keys ----

/// Where the daemon is, for a call that carries a key or a token.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum BotSecretPath {
    /// The daemon of this device, or a tunnel of Fondation Connect.
    Protected,
    /// An address of the local network, or any other: the secret must not leave.
    Exposed,
}

/// From the address the client is attached to. `through_connect`: a Fondation Connect tunnel.
#[uniffi::export]
pub fn bot_secret_path(endpoint: String, through_connect: bool) -> BotSecretPath {
    let (scheme, rest) = endpoint.split_once("://").unwrap_or(("", ""));
    let place = rest.split(['/', '?', '#']).next().unwrap_or("");
    let place = place.rsplit('@').next().unwrap_or(place).to_lowercase();
    let host = match place.strip_prefix('[') {
        Some(v6) => v6.split(']').next().unwrap_or(""),
        None => place.split(':').next().unwrap_or(""),
    };
    let web = scheme.eq_ignore_ascii_case("http") || scheme.eq_ignore_ascii_case("https");
    let here = web && matches!(host, "127.0.0.1" | "localhost" | "::1");
    if through_connect || here {
        BotSecretPath::Protected
    } else {
        BotSecretPath::Exposed
    }
}

/// A call that carries a secret, or why it must not be made.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum BotSecretCall {
    /// Never follow a redirection: it would send the secret on.
    Send {
        plan: CallPlan,
    },
    Refused {
        error: BotApiError,
    },
}

/// Saves the key of a vendor on the machine, or deletes it (`key` none). The key is sent once and
/// kept nowhere on the device.
#[uniffi::export]
pub fn native_key_call(vendor: String, key: Option<String>, path: BotSecretPath) -> BotSecretCall {
    let refused = |status, message: &str, code: &str| BotSecretCall::Refused {
        error: BotApiError {
            status,
            message: message.into(),
            code: Some(code.into()),
        },
    };
    if path == BotSecretPath::Exposed {
        return refused(
            403,
            "API keys are sent only to the daemon on this Mac or through Fondation Connect, never over the local network. Connect with Fondation Connect, or save the key on the Mac that runs the daemon.",
            "key_transport_refused",
        );
    }
    if !super::calls::is_path_safe(&vendor) {
        return refused(404, "Unknown vendor", "unknown_vendor");
    }
    let route = format!("/api/bots/native/keys/{vendor}");
    let plan = match key {
        None => CallPlan::new(RequestMethod::Delete, route),
        Some(key) => {
            let key = swift::trim(&key);
            if key.is_empty() {
                return refused(400, "Enter the API key.", "bad_key");
            }
            CallPlan::new(RequestMethod::Put, route).body(json!({ "key": key }))
        }
    };
    BotSecretCall::Send { plan }
}
