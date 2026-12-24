//! The models of an instance in the settings (`SettingsProviderModels.swift`,
//! `SettingsProviderEditors.swift`): the list, the custom ones, and what is kept of each under
//! `provider-model-meta.<instance>`.

use std::collections::{BTreeMap, HashMap};

use serde::{Deserialize, Serialize};

use super::super::models::picker::effort_title;
use super::super::usage::capitalized;
use crate::logic::models::small::model_route_subtitle;
use crate::logic::models::{ModelInfo, provider_list};
use crate::logic::swift;

/// Longest name of a custom model, as the machine takes it.
const MAX_SLUG: usize = 256;

fn new_id() -> String {
    uuid::Uuid::new_v4().to_string()
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
#[serde(default)]
pub struct ModelOptionChoice {
    pub id: String,
    pub value: String,
    pub label: String,
}

/// An option the composer offers for a model.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
#[serde(rename_all = "camelCase", default)]
pub struct ModelOption {
    pub id: String,
    /// Made from the label when it is saved.
    pub key: String,
    pub label: String,
    /// `select` (a list) or `boolean` (a switch).
    #[serde(rename = "type")]
    pub kind: String,
    pub choices: Vec<ModelOptionChoice>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub default_choice: Option<String>,
}

impl Default for ModelOption {
    fn default() -> Self {
        ModelOption {
            id: new_id(),
            key: String::new(),
            label: String::new(),
            kind: "select".into(),
            choices: vec![],
            default_choice: None,
        }
    }
}

/// What the user changed of a model.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
#[serde(default)]
pub struct ModelMeta {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    pub hidden: bool,
    pub options: Vec<ModelOption>,
}

#[uniffi::export]
pub fn provider_meta_key(instance_id: &str) -> String {
    format!("provider-model-meta.{instance_id}")
}

#[uniffi::export]
pub fn provider_models_key(instance_id: &str) -> String {
    format!("provider-models.{instance_id}")
}

/// By the id of the model; nothing when the value is absent or cannot be read.
#[uniffi::export]
pub fn provider_model_meta(json: Option<String>) -> HashMap<String, ModelMeta> {
    serde_json::from_str(&json.unwrap_or_default()).unwrap_or_default()
}

/// The value to write; a model with nothing changed is left out.
#[uniffi::export]
pub fn provider_model_meta_json(meta: HashMap<String, ModelMeta>) -> String {
    let changed = |(_, m): &(String, ModelMeta)| *m != ModelMeta::default();
    let kept: BTreeMap<_, _> = meta.into_iter().filter(changed).collect();
    serde_json::to_string(&kept).unwrap_or_default()
}

/// The custom models, from their value of the machine.
#[uniffi::export]
pub fn provider_custom_models(json: Option<String>) -> Vec<String> {
    serde_json::from_str(&json.unwrap_or_default()).unwrap_or_default()
}

/// The value to write.
#[uniffi::export]
pub fn provider_custom_models_json(models: Vec<String>) -> String {
    let models = models.iter().map(|m| swift::trim_spaces(m));
    let models: Vec<&str> = models.filter(|m| !m.is_empty()).collect();
    serde_json::to_string(&models).unwrap_or_default()
}

/// Why a model cannot be added; none: it can, without the spaces around it.
#[uniffi::export]
pub fn custom_model_problem(
    slug: &str,
    built_in: Vec<String>,
    existing: Vec<String>,
) -> Option<String> {
    let s = swift::trim(slug);
    let known = |list: &[String]| list.iter().any(|m| m == s);
    Some(match () {
        () if s.is_empty() => "Enter a model slug.".into(),
        () if swift::count(s) > MAX_SLUG => {
            format!("Model slugs must be {MAX_SLUG} characters or less.")
        }
        () if known(&built_in) => "That model is already built in.".into(),
        () if known(&existing) => "That model is already in the list.".into(),
        () => return None,
    })
}

// ---- The list ----

#[derive(Debug, Deserialize)]
struct SelectChoice {
    id: String,
    label: String,
}

#[derive(Debug, Deserialize)]
struct Select {
    id: String,
    label: Option<String>,
    choices: Vec<SelectChoice>,
    default: Option<String>,
}

/// The fields of a model that only the settings read.
#[derive(Debug, Deserialize)]
struct Listed {
    id: String,
    #[serde(default)]
    context_window: u64,
    #[serde(default)]
    supports_reasoning: bool,
    #[serde(default)]
    options: Vec<Select>,
}

#[derive(Debug, Deserialize)]
struct Instance {
    instance_id: String,
    binary: Option<String>,
    models: Vec<Listed>,
}

/// A model of the provider.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SettingsModel {
    pub id: String,
    pub label: String,
    /// "claude-opus-5-5 · 200k context · reasoning".
    pub detail: String,
    /// What "Copy from…" copies.
    pub options: Vec<ModelOption>,
}

/// What the page of an instance adds to its `ProviderInfo`.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SettingsProvider {
    pub instance_id: String,
    /// The program looked for, or its path once found.
    pub binary: Option<String>,
    /// Without the custom ones.
    pub models: Vec<SettingsModel>,
}

fn options(m: &ModelInfo, listed: &Listed) -> Vec<ModelOption> {
    let choice = |value: &str, label: String| ModelOptionChoice {
        id: new_id(),
        value: value.into(),
        label,
    };
    let mut out: Vec<ModelOption> = listed
        .options
        .iter()
        .map(|o| ModelOption {
            key: o.id.clone(),
            label: o.label.clone().unwrap_or_else(|| o.id.clone()),
            choices: o
                .choices
                .iter()
                .map(|c| choice(&c.id, c.label.clone()))
                .collect(),
            default_choice: o.default.clone(),
            ..Default::default()
        })
        .collect();
    let efforts = m.efforts.as_deref().unwrap_or_default();
    if out.is_empty() && !efforts.is_empty() {
        let title = |e: &String| match effort_title(e.clone()) {
            same if same == *e => capitalized(e),
            title => title,
        };
        out.push(ModelOption {
            key: "effort".into(),
            label: "Reasoning".into(),
            choices: efforts.iter().map(|e| choice(e, title(e))).collect(),
            default_choice: m.default_effort.clone(),
            ..Default::default()
        });
    }
    if m.supports_fast_mode == Some(true) {
        out.push(ModelOption {
            key: "fastMode".into(),
            label: "Fast mode".into(),
            kind: "boolean".into(),
            ..Default::default()
        });
    }
    out
}

/// The page of an instance, from the body of `GET /api/providers`. The custom models are in the
/// list of the machine too: they are left out here.
#[uniffi::export]
pub fn settings_provider(
    providers: &str,
    instance_id: &str,
    custom: Vec<String>,
) -> Option<SettingsProvider> {
    let raw: Vec<Instance> = serde_json::from_str(providers).ok()?;
    let raw = raw.into_iter().find(|p| p.instance_id == instance_id)?;
    let info = provider_list(providers.into())?
        .into_iter()
        .find(|p| p.instance_id == instance_id)?;
    let acp = info.driver_kind == "acp";
    let models = info.models.into_iter().zip(&raw.models);
    let models = models
        .filter(|(m, _)| !custom.contains(&m.id))
        .map(|(m, listed)| {
            debug_assert_eq!(m.id, listed.id);
            let detail = if acp {
                model_route_subtitle(m.clone()).unwrap_or_else(|| m.id.clone())
            } else {
                let more = if listed.supports_reasoning {
                    " · reasoning"
                } else {
                    ""
                };
                format!("{} · {}k context{more}", m.id, listed.context_window / 1000)
            };
            SettingsModel {
                options: options(&m, listed),
                id: m.id,
                label: m.label,
                detail,
            }
        })
        .collect();
    Some(SettingsProvider {
        instance_id: raw.instance_id,
        binary: raw.binary,
        models,
    })
}

/// "Filter models": by name or id.
#[uniffi::export]
pub fn settings_model_matches(model: &SettingsModel, query: &str) -> bool {
    let q = swift::fold(query);
    q.is_empty() || swift::fold(&model.label).contains(&q) || swift::fold(&model.id).contains(&q)
}

// ---- "Edit name and options" ----

/// An empty list with one empty choice ("Custom option").
#[uniffi::export]
pub fn new_model_option() -> ModelOption {
    ModelOption {
        choices: vec![new_model_choice()],
        ..Default::default()
    }
}

#[uniffi::export]
pub fn new_model_choice() -> ModelOptionChoice {
    ModelOptionChoice {
        id: new_id(),
        ..Default::default()
    }
}

/// "Thinking levels", for an agent like Pi.
#[uniffi::export]
pub fn thinking_model_option() -> ModelOption {
    let levels = [
        ("off", "Off"),
        ("minimal", "Minimal"),
        ("low", "Low"),
        ("medium", "Medium"),
        ("high", "High"),
    ];
    ModelOption {
        key: "thinking".into(),
        label: "Thinking".into(),
        choices: levels
            .map(|(value, label)| ModelOptionChoice {
                id: new_id(),
                value: value.into(),
                label: label.into(),
            })
            .into(),
        default_choice: Some("medium".into()),
        ..Default::default()
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum ModelMetaEdit {
    Save {
        meta: ModelMeta,
    },
    /// "Option 2 needs a label."
    Refused {
        reason: String,
    },
}

/// What to keep of the sheet: choices without a value go, options get a key, a name that is the
/// id is no name.
#[uniffi::export]
pub fn edited_model_meta(slug: &str, name: &str, mut meta: ModelMeta) -> ModelMetaEdit {
    let empty = |s: &str| swift::trim_spaces(s).is_empty();
    for (i, o) in meta.options.iter_mut().enumerate() {
        o.choices.retain(|c| !empty(&c.value));
        let missing = match () {
            () if empty(&o.label) => "a label",
            () if o.kind == "select" && o.choices.is_empty() => "at least one choice",
            () => {
                if o.key.is_empty() {
                    let kept = |c: &char| swift::is_letter(*c) || swift::is_number(*c);
                    o.key = o.label.to_lowercase().chars().filter(kept).collect();
                }
                continue;
            }
        };
        return ModelMetaEdit::Refused {
            reason: format!("Option {} needs {missing}.", i + 1),
        };
    }
    let name = swift::trim_spaces(name);
    meta.name = (!name.is_empty() && name != slug).then(|| name.into());
    ModelMetaEdit::Save { meta }
}
