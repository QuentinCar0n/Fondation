//! "Usage providers" and "Text generators" (`SettingsW3ProviderSources.swift`): hubs and addresses
//! the machine reads quotas from, and model APIs that write short texts.

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use super::env::ProviderSecret;
use crate::logic::plan::{CallPlan, segment};
use crate::logic::swift;
use crate::request::RequestMethod;

const SOURCES: &str = "/api/usage-limit-sources";

/// The text of a refusal: `error` or `message` of the body, else its status.
fn failure(status: u16, body: &str) -> String {
    let o = swift::json_object(body).unwrap_or_default();
    let said = swift::str_of(&o, "error").or(swift::str_of(&o, "message"));
    match (said, status) {
        (Some(text), _) => text.into(),
        (None, 0) => "Could not reach the server".into(),
        (None, s) => format!("HTTP {s}"),
    }
}

/// Scheme and host of an address.
fn address(url: &str) -> Option<(String, String)> {
    let (scheme, rest) = swift::trim_spaces(url).split_once("://")?;
    let authority = rest.split(['/', '?', '#']).next()?;
    let host = authority.rsplit('@').next()?;
    let host = match host.strip_prefix('[') {
        Some(v6) => v6.split(']').next()?,
        None => host.split(':').next()?,
    };
    Some((scheme.to_lowercase(), host.into()))
}

// ---- Usage providers ----

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct UsageSource {
    pub id: String,
    /// `http` or `cliproxy`.
    pub kind: String,
    pub label: String,
    pub url: String,
    pub enabled: bool,
}

#[uniffi::export]
pub fn usage_sources_plan() -> CallPlan {
    CallPlan::get(SOURCES)
}

/// None: keep the list on screen.
#[uniffi::export]
pub fn usage_sources(status: u16, body: &str) -> Option<Vec<UsageSource>> {
    let o = (status == 200).then(|| swift::json_object(body))??;
    let text = |s: &Value, key: &str, default: &str| s[key].as_str().unwrap_or(default).to_string();
    let list = o.get("sources").and_then(Value::as_array);
    let read = |s: &Value| UsageSource {
        id: text(s, "id", ""),
        kind: text(s, "kind", "cliproxy"),
        label: text(s, "label", ""),
        url: text(s, "url", ""),
        enabled: s["enabled"].as_bool().unwrap_or(true),
    };
    Some(list.into_iter().flatten().map(read).collect())
}

/// Asks each source that is on for its figures: slow.
#[uniffi::export]
pub fn usage_sources_read_plan() -> CallPlan {
    CallPlan::get(format!("{SOURCES}/read")).seconds(40)
}

/// The second line of a source. `read`: the body of `usage_sources_read_plan`, once it came.
#[uniffi::export]
pub fn usage_source_line(source: UsageSource, read: Option<String>, reading: bool) -> String {
    let http = source.kind == "http";
    let head = if http {
        "HTTP quota source"
    } else {
        "CLIProxyAPI hub"
    };
    if !source.enabled {
        return format!("{head} · Off");
    }
    let o = read
        .and_then(|r| swift::json_object(&r))
        .unwrap_or_default();
    let all = o.get("sources").and_then(Value::as_array);
    let own = all.into_iter().flatten().find(|s| s["id"] == *source.id);
    let Some(own) = own else {
        return match reading {
            true => format!("{head} · Reading"),
            false => head.into(),
        };
    };
    if let Some(e) = own["error"].as_str() {
        return format!("{head} · {e}");
    }
    let text = |v: &Value, key: &str| v[key].as_str().unwrap_or("").to_string();
    let list = |v: &Value, key: &str| v[key].as_array().cloned().unwrap_or_default();
    let window = |w: &Value| {
        let used = w["usedPercent"].as_f64().unwrap_or(0.0);
        format!("{} {}%", text(w, "label"), used.round() as i64)
    };
    let quota = |a: &Value| {
        let windows: Vec<_> = list(a, "windows").iter().map(window).collect();
        format!("{} {}", text(a, "label"), windows.join(", "))
    };
    let account = |a: &Value| {
        let email = a["email"].as_str().map(|e| format!(" {e}"));
        let off = if a["disabled"] == true { " (off)" } else { "" };
        format!("{}{}{off}", text(a, "provider"), email.unwrap_or_default())
    };
    let lines: Vec<String> = if http {
        list(own, "quotaAccounts").iter().map(quota).collect()
    } else {
        list(own, "accounts").iter().map(account).collect()
    };
    match lines.is_empty() {
        true => format!("{head} · No accounts"),
        false => format!("{head} · {}", lines.join(" · ")),
    }
}

/// The switch of a source.
#[uniffi::export]
pub fn usage_source_switch_plan(source: UsageSource, on: bool) -> CallPlan {
    let route = format!("{SOURCES}/{}", segment(&source.id));
    CallPlan::new(RequestMethod::Put, route)
        .body(json!({"kind": source.kind, "url": source.url, "label": source.label, "enabled": on}))
}

#[uniffi::export]
pub fn usage_source_remove_plan(id: &str) -> CallPlan {
    CallPlan::new(RequestMethod::Delete, format!("{SOURCES}/{}", segment(id)))
}

/// A source being added. `Debug` is not derived: the key must stay out of the logs.
#[derive(Clone, PartialEq, Eq, uniffi::Record)]
pub struct NewUsageSource {
    pub kind: String,
    pub url: String,
    /// Typed; the machine keeps it.
    pub key: String,
    /// Or read from a store of secrets.
    pub secret: Option<ProviderSecret>,
    pub label: String,
}

/// Whether it can be sent: an address, and a key for a hub.
#[uniffi::export]
pub fn usage_source_ready(source: &NewUsageSource) -> bool {
    let web = address(&source.url).is_some_and(|(s, _)| s == "http" || s == "https");
    web && (source.kind == "http" || !source.key.is_empty() || source.secret.is_some())
}

/// Saved with a 200; else `usage_source_failure` says why not.
#[uniffi::export]
pub fn usage_source_add_plan(source: NewUsageSource) -> CallPlan {
    let url = swift::trim_spaces(&source.url);
    let host = address(url).map(|(_, host)| host);
    let host = host.filter(|h| !h.is_empty()).unwrap_or("source".into());
    let id: String = format!("{}-{host}", source.kind)
        .chars()
        .map(|c| match swift::is_letter(c) || swift::is_number(c) {
            true => c,
            false => '-',
        })
        .take(64)
        .collect();
    let mut body = json!({"kind": source.kind, "url": url, "enabled": true});
    let label = swift::trim_spaces(&source.label);
    if !label.is_empty() {
        body["label"] = label.into();
    }
    body["managementKey"] = match source.secret {
        Some(s) => json!({"provider": s.provider, "reference": s.reference}),
        None => source.key.into(),
    };
    CallPlan::new(RequestMethod::Put, format!("{SOURCES}/{}", segment(&id))).body(body)
}

#[uniffi::export]
pub fn usage_source_failure(status: u16, body: &str) -> Option<String> {
    (status != 200).then(|| failure(status, body))
}

// ---- Text generators ----

/// The value of the machine that lists them.
#[uniffi::export]
pub fn text_generators_key() -> String {
    "textGenerators".into()
}

/// An API that writes titles and commit messages. `Debug` is not derived: it holds a key.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
#[serde(rename_all = "camelCase")]
pub struct TextGenerator {
    pub id: String,
    pub name: String,
    pub base_url: String,
    #[serde(default)]
    pub api_key: String,
    #[serde(default = "yes")]
    pub enabled: bool,
}

fn yes() -> bool {
    true
}

#[uniffi::export]
pub fn text_generators(json: Option<String>) -> Vec<TextGenerator> {
    serde_json::from_str(&json.unwrap_or_default()).unwrap_or_default()
}

#[uniffi::export]
pub fn text_generators_json(generators: Vec<TextGenerator>) -> String {
    serde_json::to_string(&generators).unwrap_or_default()
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TextGeneratorService {
    pub id: String,
    pub label: String,
    pub url: String,
}

/// "Service"; the last one has an address to type, and needs no key.
#[uniffi::export]
pub fn text_generator_services() -> Vec<TextGeneratorService> {
    [
        ("openai", "OpenAI", "https://api.openai.com/v1"),
        ("openrouter", "OpenRouter", "https://openrouter.ai/api/v1"),
        ("anthropic", "Anthropic", "https://api.anthropic.com/v1"),
        ("custom", "Custom", ""),
    ]
    .map(|(id, label, url)| TextGeneratorService {
        id: id.into(),
        label: label.into(),
        url: url.into(),
    })
    .into()
}

/// The models of an API, listed by the machine without sending it a prompt.
#[uniffi::export]
pub fn text_generator_models_plan(base_url: &str, api_key: &str) -> CallPlan {
    let body = json!({"baseUrl": base_url, "apiKey": api_key});
    CallPlan::post("/api/text-generators/models", body).seconds(30)
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum TextGeneratorModels {
    Listed { models: Vec<String> },
    Failed { message: String },
}

#[uniffi::export]
pub fn text_generator_models(status: u16, body: &str) -> TextGeneratorModels {
    let o = swift::json_object(body).unwrap_or_default();
    if status != 200 || o.get("error").is_some_and(Value::is_string) {
        return TextGeneratorModels::Failed {
            message: failure(status, body),
        };
    }
    let list = o.get("models").and_then(Value::as_array);
    let models: Option<Vec<String>> =
        list.and_then(|l| l.iter().map(|m| m.as_str().map(Into::into)).collect());
    TextGeneratorModels::Listed {
        models: models.unwrap_or_default(),
    }
}

/// The generator to add once it answered: its name is the one typed, else its service, else the
/// host of its address.
#[uniffi::export]
pub fn new_text_generator(
    service: &str,
    base_url: &str,
    api_key: &str,
    name: &str,
) -> TextGenerator {
    let typed = swift::trim_spaces(name);
    let known = text_generator_services();
    let known = known
        .into_iter()
        .find(|s| s.id == service && s.id != "custom");
    let host = || address(base_url).map(|(_, host)| host);
    TextGenerator {
        id: uuid::Uuid::new_v4().to_string(),
        name: match (typed, known) {
            ("", Some(s)) => s.label,
            ("", None) => host().unwrap_or_else(|| base_url.into()),
            (name, _) => name.into(),
        },
        base_url: base_url.into(),
        api_key: api_key.into(),
        enabled: true,
    }
}
