//! The model catalog of the phone and of its sheet "Thread settings" (`MobileComposerViews.swift`,
//! `MobileModelSelects.swift`). A computer has its own picker, in `picker.rs`: it shows other
//! accounts, other names and other sections.

use std::collections::{HashMap, HashSet};

use serde::Deserialize;

use super::ProviderInfo;
use super::recents::visible_recent_models;
use super::routing::{
    claude_supports_fast_mode, effort_levels, model_picker_key, supports_thinking,
};
use crate::logic::swift;

const RECENT: u32 = 3;
const SUGGESTED: usize = 4;

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct ModelSelectChoice {
    pub id: String,
    pub label: String,
}

/// An option of a model with a list of values.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ModelSelect {
    pub id: String,
    /// "Option" without a label.
    pub title: String,
    pub choices: Vec<ModelSelectChoice>,
    pub default_choice: Option<String>,
}

/// A model an account serves, as the phone lists it.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PhoneModel {
    /// What is stored and picked: the model, or `account|model`.
    pub key: String,
    pub model_id: String,
    pub label: String,
    /// "Opus 5.6".
    pub short_label: String,
    /// "Claude" for every Claude account, else the name of the account.
    pub provider: String,
    /// Header of its section.
    pub group: String,
    pub instance_id: String,
    pub supports_fast: bool,
    pub supports_thinking: bool,
    pub agents: Vec<String>,
    pub selects: Vec<ModelSelect>,
    /// The levels to offer, never empty.
    pub efforts: Vec<String>,
    pub default_effort: Option<String>,
    pub upstream: Option<String>,
    /// The account uses a ChatGPT plan.
    pub chatgpt_sharing: bool,
    pub auth_email: Option<String>,
    /// A newer version of the same family is in the same account.
    pub legacy: bool,
    /// The model of the thread, which no account lists any more.
    pub unavailable: bool,
}

#[derive(Deserialize)]
struct WireSelect {
    id: String,
    label: Option<String>,
    #[serde(default)]
    choices: Vec<ModelSelectChoice>,
    default: Option<String>,
}

#[derive(Deserialize)]
struct WireModel {
    id: String,
    options: Option<Vec<WireSelect>>,
}

/// What `ProviderInfo` leaves out.
#[derive(Deserialize)]
struct WireProvider {
    subscription_sharing: Option<bool>,
    auth_email: Option<String>,
    #[serde(default)]
    models: Vec<WireModel>,
}

/// `claude-opus-5-6` and `Claude Opus 5.6` read "Opus 5.6".
#[uniffi::export]
pub fn phone_model_label(raw: String) -> String {
    let digits = |s: &str| s.chars().all(swift::is_number);
    let mut words: Vec<String> = Vec::new();
    for part in raw.split(['-', ' ']).filter(|p| !p.is_empty()) {
        if ["claude", "gpt"].contains(&part.to_lowercase().as_str()) {
            continue;
        }
        let number = words
            .last_mut()
            .filter(|l| digits(part) && l.chars().all(|c| swift::is_number(c) || c == '.'));
        if let Some(last) = number {
            last.push('.');
            last.push_str(part);
            continue;
        }
        let mut letters = part.chars();
        let first = letters.next().map(|c| c.to_uppercase().to_string());
        words.push(first.unwrap_or_default() + letters.as_str());
    }
    if words.is_empty() {
        raw
    } else {
        words.join(" ")
    }
}

/// Family and version of a label: "Claude Opus 5.6" gives "claude opus" and 5, 6.
fn family(label: &str) -> (String, Vec<u64>) {
    let (mut name, mut version) = (Vec::new(), Vec::new());
    for word in label.split(' ').filter(|w| !w.is_empty()) {
        let numbers: Option<Vec<u64>> = word
            .split('.')
            .filter(|p| !p.is_empty())
            .map(|p| p.parse().ok())
            .collect();
        match numbers.filter(|n| !n.is_empty()) {
            Some(n) => version.extend(n),
            None => name.push(word),
        }
    }
    (name.join(" ").to_lowercase(), version)
}

fn mark_legacy(models: &mut [PhoneModel]) {
    let keyed: Vec<_> = models
        .iter()
        .map(|m| {
            let (f, v) = family(&m.label);
            ((m.group.clone(), f), v)
        })
        .collect();
    let mut best: HashMap<&(String, String), &Vec<u64>> = HashMap::new();
    for (k, v) in keyed.iter().filter(|(_, v)| !v.is_empty()) {
        best.entry(k).and_modify(|b| *b = (*b).max(v)).or_insert(v);
    }
    for (m, (k, v)) in models.iter_mut().zip(&keyed) {
        m.legacy = !v.is_empty() && best.get(k).is_some_and(|b| v < *b);
    }
}

/// The models of the accounts that are ready and signed in, in the order of the machine, each
/// once. `body`: the answer of `GET /api/providers`; `None` when it cannot be read.
#[uniffi::export]
pub fn phone_models(body: String) -> Option<Vec<PhoneModel>> {
    let providers: Vec<ProviderInfo> = serde_json::from_str(&body).ok()?;
    let extras: Vec<WireProvider> = serde_json::from_str(&body).ok()?;
    let mut out: Vec<PhoneModel> = Vec::new();
    let mut seen = HashSet::new();
    let levels = effort_levels();
    let ready = |p: &ProviderInfo| p.available && p.auth_required.is_none();
    for (p, extra) in providers.iter().zip(extras).filter(|(p, _)| ready(p)) {
        let claude = p.driver_kind == "claude" || p.label.to_lowercase().contains("claude");
        let provider = if claude {
            "Claude".into()
        } else {
            p.label.clone()
        };
        let group = if claude && p.label != "Claude Code" {
            p.label.clone()
        } else {
            provider.clone()
        };
        for (m, wire) in p.models.iter().zip(extra.models) {
            debug_assert_eq!(m.id, wire.id);
            let key = model_picker_key(p.instance_id.clone(), m.id.clone(), providers.clone());
            if !seen.insert(key.clone()) {
                continue;
            }
            let own: Vec<String> = m
                .efforts
                .iter()
                .flatten()
                .filter(|e| levels.contains(e))
                .cloned()
                .collect();
            let selects = wire.options.unwrap_or_default().into_iter().map(|s| {
                let label = s.label.as_deref().map(swift::trim_spaces).unwrap_or("");
                ModelSelect {
                    title: if label.is_empty() { "Option" } else { label }.into(),
                    default_choice: s.default.or(s.choices.first().map(|c| c.id.clone())),
                    id: s.id,
                    choices: s.choices,
                }
            });
            out.push(PhoneModel {
                key,
                model_id: m.id.clone(),
                label: m.label.clone(),
                short_label: phone_model_label(m.label.clone()),
                provider: provider.clone(),
                group: group.clone(),
                instance_id: p.instance_id.clone(),
                supports_fast: m
                    .supports_fast_mode
                    .unwrap_or_else(|| claude_supports_fast_mode(m.id.clone())),
                supports_thinking: supports_thinking(Some(provider.clone())),
                agents: m.agents.clone().unwrap_or_default(),
                selects: selects.collect(),
                efforts: if own.is_empty() { levels.clone() } else { own },
                default_effort: m.default_effort.clone(),
                upstream: m.upstream.clone(),
                chatgpt_sharing: extra.subscription_sharing == Some(true),
                auth_email: extra.auth_email.clone().filter(|e| !e.is_empty()),
                legacy: false,
                unavailable: false,
            });
        }
    }
    mark_legacy(&mut out);
    Some(out)
}

/// The list with the model of the thread in front, marked, when nothing offers it any more.
#[uniffi::export]
pub fn phone_models_with(
    models: Vec<PhoneModel>,
    shown: Option<String>,
    provider_label: Option<String>,
) -> Vec<PhoneModel> {
    let missing = shown.filter(|s| !s.is_empty() && !models.iter().any(|m| m.key == *s));
    let Some(key) = missing.filter(|_| !models.is_empty()) else {
        return models;
    };
    let id = key.rsplit('|').next().unwrap_or(&key).to_string();
    let provider = provider_label.unwrap_or_else(|| "Claude".into());
    let mut out = vec![PhoneModel {
        model_id: id.clone(),
        label: id.clone(),
        short_label: phone_model_label(id),
        group: provider.clone(),
        supports_thinking: supports_thinking(Some(provider.clone())),
        provider,
        key,
        instance_id: String::new(),
        supports_fast: false,
        agents: vec![],
        selects: vec![],
        efforts: effort_levels(),
        default_effort: None,
        upstream: None,
        chatgpt_sharing: false,
        auth_email: None,
        legacy: false,
        unavailable: true,
    }];
    out.extend(models);
    out
}

/// What the user set in the sheet.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct ModelSheetInput {
    pub selected: Option<String>,
    pub query: String,
    /// One account, or all of them.
    pub group: Option<String>,
    pub favorites_only: bool,
    pub show_legacy: bool,
    pub manage_hidden: bool,
    pub favorites: Vec<String>,
    pub hidden: Vec<String>,
    pub recents: Vec<String>,
    /// The simple interface, or the setting "Model picker: Minimal".
    pub minimal: bool,
    /// "More models" is open.
    pub show_all: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ModelSheetSection {
    pub group: String,
    pub keys: Vec<String>,
}

/// The rows of the sheet, by key.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ModelSheet {
    /// Minimal, nothing typed: the first section, then the button "More models".
    pub suggested: Option<Vec<String>>,
    pub favorites: Vec<String>,
    pub recents: Vec<String>,
    pub sections: Vec<ModelSheetSection>,
    /// In place of the rows.
    pub empty: Option<String>,
    /// The accounts of the filter.
    pub groups: Vec<String>,
    /// "Show legacy models" is offered.
    pub has_legacy: bool,
}

#[uniffi::export]
pub fn phone_model_sheet(models: Vec<PhoneModel>, input: ModelSheetInput) -> ModelSheet {
    let q = swift::trim(&input.query).to_lowercase();
    let unfiltered = !input.favorites_only && input.group.is_none() && q.is_empty();
    let selected = input
        .selected
        .clone()
        .or(models.first().map(|m| m.key.clone()));
    let starred = |m: &PhoneModel| input.favorites.contains(&m.key);
    let is_hidden = |m: &PhoneModel| input.hidden.contains(&m.key);
    let is_selected = |m: &PhoneModel| Some(&m.key) == selected.as_ref();
    let mut groups: Vec<String> = Vec::new();
    for m in &models {
        if !groups.contains(&m.group) {
            groups.push(m.group.clone());
        }
    }
    let (mut favorites, mut recents) = (vec![], vec![]);
    if unfiltered {
        let starred = models.iter().filter(|m| starred(m));
        favorites = starred.map(|m| m.key.clone()).collect::<Vec<_>>();
        let offered = models.iter().map(|m| m.key.clone()).collect();
        let excluded = [input.favorites.clone(), input.hidden.clone()].concat();
        recents = visible_recent_models(input.recents.clone(), offered, excluded, RECENT);
    }
    let suggested = (input.minimal && unfiltered).then(|| {
        let mut out: Vec<String> = Vec::new();
        let picked = models.iter().find(|m| is_selected(m));
        let known = picked.map(|m| m.key.clone()).into_iter();
        for k in known.chain(favorites.clone()).chain(recents.clone()) {
            if !out.contains(&k) {
                out.push(k);
            }
        }
        if out.len() < 2 {
            let group = picked.or(models.first()).map(|m| &m.group);
            for m in models
                .iter()
                .filter(|m| Some(&m.group) == group && !is_hidden(m))
            {
                if out.len() < SUGGESTED && !out.contains(&m.key) {
                    out.push(m.key.clone());
                }
            }
        }
        out
    });
    let visible = |m: &&PhoneModel, group: &String| {
        let hit = |t: &str| t.to_lowercase().contains(&q);
        m.group == *group
            && (q.is_empty() || hit(&m.label) || hit(group))
            && (input.manage_hidden || !is_hidden(m) || is_selected(m))
            && (!input.favorites_only || starred(m))
            && (input.manage_hidden
                || input.show_legacy
                || !m.legacy
                || is_selected(m)
                || starred(m))
    };
    let sections: Vec<ModelSheetSection> = groups
        .iter()
        .filter(|g| input.group.as_ref().is_none_or(|f| f == *g))
        .map(|g| ModelSheetSection {
            group: g.clone(),
            keys: models
                .iter()
                .filter(|m| visible(m, g))
                .map(|m| m.key.clone())
                .collect(),
        })
        .filter(|s| !s.keys.is_empty())
        .collect();
    let nothing = favorites.is_empty() && sections.is_empty() && suggested.is_none();
    let empty = nothing.then(|| {
        if input.favorites_only && input.group.is_none() && q.is_empty() {
            "No favorite models"
        } else if !unfiltered {
            "No matching models"
        } else {
            "No available models"
        }
        .to_string()
    });
    let folded = suggested.is_some() && !input.show_all;
    ModelSheet {
        favorites: if input.minimal { vec![] } else { favorites },
        recents: if input.minimal { vec![] } else { recents },
        sections: if folded { vec![] } else { sections },
        suggested,
        empty,
        groups,
        has_legacy: models.iter().any(|m| m.legacy),
    }
}

/// The accounts folded when the sheet opens: all but Claude, Codex, Antigravity and the one of the
/// chosen model.
#[uniffi::export]
pub fn phone_folded_groups(models: Vec<PhoneModel>, selected: Option<String>) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    for m in &models {
        let name = m.group.to_lowercase();
        let first = ["claude", "codex", "antigravity"];
        let open = first.iter().any(|p| name.contains(p))
            || models
                .iter()
                .any(|o| o.group == m.group && Some(&o.key) == selected.as_ref());
        if !open && !out.contains(&m.group) {
            out.push(m.group.clone());
        }
    }
    out
}

/// The effort to keep on a model: the current one when it has it, else its own default, else the
/// nearest lower one.
#[uniffi::export]
pub fn phone_effort_for(current: String, model: PhoneModel) -> String {
    let has = |e: &String| model.efforts.contains(e);
    if has(&current) {
        return current;
    }
    if let Some(d) = model.default_effort.clone().filter(|d| has(d)) {
        return d;
    }
    let order = effort_levels();
    let rank = order.iter().position(|e| *e == current).unwrap_or(1);
    let lower = order[..rank].iter().rev().find(|e| has(e)).cloned();
    lower.or(model.efforts.first().cloned()).unwrap_or(current)
}

/// The value of each option of a model: the stored one while it is offered, else its default.
/// `stored`: the setting `fondation.mobile.modelSelects`.
#[uniffi::export]
pub fn phone_select_values(selects: Vec<ModelSelect>, stored: String) -> HashMap<String, String> {
    let stored: HashMap<String, String> = serde_json::from_str(&stored).unwrap_or_default();
    let value = |s: &ModelSelect| {
        let kept = stored
            .get(&s.id)
            .filter(|v| s.choices.iter().any(|c| c.id == **v));
        kept.cloned().or(s.default_choice.clone())
    };
    selects
        .iter()
        .filter_map(|s| Some((s.id.clone(), value(s)?)))
        .collect()
}

/// What to store once a value is picked.
#[uniffi::export]
pub fn phone_store_select(stored: String, id: String, choice: String) -> String {
    let mut all: std::collections::BTreeMap<String, String> =
        serde_json::from_str(&stored).unwrap_or_default();
    all.insert(id, choice);
    serde_json::to_string(&all).unwrap_or(stored)
}

/// "ultrathink" in the text of a message to Claude sets the reasoning: the option is locked.
#[uniffi::export]
pub fn reasoning_from_prompt(text: String, provider: Option<String>) -> bool {
    provider.is_some_and(|p| p.to_lowercase().contains("claude"))
        && text.to_lowercase().contains("ultrathink")
}

/// The account of a thread is gone, not ready, or no longer lists its model. An empty list (not
/// loaded) says nothing.
#[uniffi::export]
pub fn thread_model_unavailable(
    providers: Vec<ProviderInfo>,
    instance: String,
    model: Option<String>,
) -> bool {
    if providers.is_empty() {
        return false;
    }
    let Some(p) = providers.iter().find(|p| p.instance_id == instance) else {
        return true;
    };
    let gone = |m: &String| !m.is_empty() && !p.models.iter().any(|x| x.id == *m);
    !p.available || (!p.models.is_empty() && model.as_ref().is_some_and(gone))
}

#[cfg(test)]
mod tests {
    use super::*;

    const BODY: &str = r#"[
      {"instance_id":"claude-default","label":"Claude Code","driver_kind":"claude","available":true,"models":[
        {"id":"claude-opus-5-6","label":"Claude Opus 5.6","efforts":["medium","high"],"default_effort":"medium"},
        {"id":"claude-opus-5-5","label":"Claude Opus 5.5"},
        {"id":"claude-sonnet-5-5","label":"Claude Sonnet 5.5"}]},
      {"instance_id":"claude-work","label":"Claude Work","driver_kind":"claude","available":true,"models":[
        {"id":"claude-opus-5-5","label":"Claude Opus 5.5"}]},
      {"instance_id":"codex-default","label":"Codex","driver_kind":"codex","available":true,"subscription_sharing":true,"auth_email":"a@b.c","models":[
        {"id":"gpt-6","label":"GPT-6","options":[{"id":"speed","label":" ","choices":[{"id":"std","label":"Standard"},{"id":"max","label":"Max"}],"default":"std"}]}]},
      {"instance_id":"open","label":"OpenCode","driver_kind":"acp","available":true,"models":[
        {"id":"big-model","label":"Big Model","upstream":"Someone","agents":["build","plan"]}]},
      {"instance_id":"off","label":"Off","driver_kind":"acp","available":false,"models":[{"id":"x","label":"X"}]},
      {"instance_id":"out","label":"Signed out","driver_kind":"acp","available":true,"auth_required":"credentials","models":[{"id":"y","label":"Y"}]}]"#;

    fn models() -> Vec<PhoneModel> {
        phone_models(BODY.into()).unwrap()
    }
    fn keys(m: &[PhoneModel]) -> Vec<&str> {
        m.iter().map(|m| m.key.as_str()).collect()
    }

    #[test]
    fn only_accounts_that_are_ready_give_models() {
        let m = models();
        let all = [
            "claude-opus-5-6",
            "claude-opus-5-5",
            "claude-sonnet-5-5",
            "claude-work|claude-opus-5-5",
            "gpt-6",
            "big-model",
        ];
        assert_eq!(keys(&m), all);
        assert_eq!(
            (m[0].group.as_str(), m[3].group.as_str()),
            ("Claude", "Claude Work")
        );
        assert_eq!(m[3].provider, "Claude");
        assert!(!m[0].supports_fast && m[1].supports_fast && m[0].supports_thinking);
        assert_eq!(m[0].efforts, ["medium", "high"]);
        assert_eq!(m[1].efforts, effort_levels());
        assert!(m[4].chatgpt_sharing && m[4].selects[0].title == "Option");
        // Older than Opus 5.6 in the same account, but alone in the other one.
        assert!(m[1].legacy && !m[0].legacy && !m[3].legacy);
        assert_eq!(phone_models("{".into()), None);
    }

    #[test]
    fn short_labels() {
        let short = |s: &str| phone_model_label(s.into());
        assert_eq!(short("claude-opus-5-6"), "Opus 5.6");
        assert_eq!(short("Claude Sonnet 5.5"), "Sonnet 5.5");
        assert_eq!(short("gpt"), "gpt");
        assert_eq!(short("big-model"), "Big Model");
    }

    #[test]
    fn the_model_of_the_thread_stays_in_the_list() {
        let with = phone_models_with(models(), Some("claude-work|old-1".into()), None);
        assert!(with[0].unavailable && with[0].model_id == "old-1");
        assert_eq!(with[0].key, "claude-work|old-1");
        assert_eq!(
            phone_models_with(models(), Some("gpt-6".into()), None).len(),
            6
        );
        assert!(phone_models_with(vec![], Some("x".into()), None).is_empty());
    }

    #[test]
    fn the_full_sheet() {
        let input = ModelSheetInput {
            selected: Some("claude-opus-5-6".into()),
            favorites: vec!["gpt-6".into()],
            recents: vec!["gpt-6".into(), "big-model".into(), "gone".into()],
            ..Default::default()
        };
        let s = phone_model_sheet(models(), input.clone());
        assert_eq!(
            (s.favorites, s.recents),
            (vec!["gpt-6".to_string()], vec!["big-model".to_string()])
        );
        assert_eq!(s.sections[0].keys, ["claude-opus-5-6", "claude-sonnet-5-5"]);
        assert!(s.has_legacy && s.suggested.is_none() && s.empty.is_none());
        assert_eq!(s.groups.len(), 4);

        let legacy = ModelSheetInput {
            show_legacy: true,
            ..input.clone()
        };
        assert_eq!(
            phone_model_sheet(models(), legacy).sections[0].keys.len(),
            3
        );
        let hidden = ModelSheetInput {
            hidden: vec!["claude-sonnet-5-5".into()],
            ..input.clone()
        };
        assert_eq!(
            phone_model_sheet(models(), hidden.clone()).sections[0]
                .keys
                .len(),
            1
        );
        let managed = ModelSheetInput {
            manage_hidden: true,
            ..hidden
        };
        assert_eq!(
            phone_model_sheet(models(), managed).sections[0].keys.len(),
            3
        );
        // The name of the account finds all its models.
        let typed = ModelSheetInput {
            query: " opencode".into(),
            ..input.clone()
        };
        let s = phone_model_sheet(models(), typed);
        assert_eq!(s.sections.len(), 1);
        assert!(s.favorites.is_empty());
    }

    #[test]
    fn empty_texts() {
        let say = |i: ModelSheetInput, m| phone_model_sheet(m, i).empty;
        let starred = ModelSheetInput {
            favorites_only: true,
            ..Default::default()
        };
        assert_eq!(
            say(starred, models()).as_deref(),
            Some("No favorite models")
        );
        let typed = ModelSheetInput {
            query: "zzz".into(),
            ..Default::default()
        };
        assert_eq!(say(typed, models()).as_deref(), Some("No matching models"));
        assert_eq!(
            say(Default::default(), vec![]).as_deref(),
            Some("No available models")
        );
    }

    #[test]
    fn the_minimal_sheet_suggests_then_shows_all() {
        let mut input = ModelSheetInput {
            selected: Some("claude-opus-5-6".into()),
            minimal: true,
            ..Default::default()
        };
        let s = phone_model_sheet(models(), input.clone());
        let first = ["claude-opus-5-6", "claude-opus-5-5", "claude-sonnet-5-5"];
        assert_eq!(s.suggested.unwrap(), first);
        assert!(s.sections.is_empty());
        input.show_all = true;
        assert_eq!(phone_model_sheet(models(), input.clone()).sections.len(), 4);
        input.show_all = false;
        input.query = "gpt".into();
        let s = phone_model_sheet(models(), input);
        assert!(s.suggested.is_none() && s.sections.len() == 1);
    }

    #[test]
    fn folded_accounts() {
        assert_eq!(phone_folded_groups(models(), None), ["OpenCode"]);
        assert!(phone_folded_groups(models(), Some("big-model".into())).is_empty());
    }

    #[test]
    fn effort_and_options_follow_the_model() {
        let m = models();
        let keep = |e: &str, i: usize| phone_effort_for(e.into(), m[i].clone());
        assert_eq!(
            (keep("high", 0), keep("max", 0)),
            ("high".into(), "medium".into())
        );
        let selects = m[4].selects.clone();
        let stored = phone_store_select("oops".into(), "speed".into(), "max".into());
        assert_eq!(phone_select_values(selects.clone(), stored)["speed"], "max");
        let gone = phone_store_select(String::new(), "speed".into(), "gone".into());
        assert_eq!(phone_select_values(selects, gone)["speed"], "std");
    }

    #[test]
    fn ultrathink_and_missing_models() {
        assert!(reasoning_from_prompt(
            "Please UltraThink".into(),
            Some("Claude".into())
        ));
        assert!(!reasoning_from_prompt(
            "ultrathink".into(),
            Some("Codex".into())
        ));
        let p: Vec<ProviderInfo> = serde_json::from_str(BODY).unwrap();
        let gone = |i: &str, m: &str| thread_model_unavailable(p.clone(), i.into(), Some(m.into()));
        assert!(gone("nope", "x") && gone("off", "x") && gone("codex-default", "gpt-4"));
        assert!(!gone("codex-default", "gpt-6") && !gone("codex-default", ""));
        assert!(!thread_model_unavailable(vec![], "nope".into(), None));
    }
}
