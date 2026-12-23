//! The model picker of a computer (`ComposerControls.swift`, `ModelPickerMinimal.swift`): the models
//! of every account in one list, and the lines of the full and of the minimal picker.

use std::collections::HashSet;

use super::ProviderInfo;
use super::recents::visible_recent_models;
use super::routing::{
    claude_supports_fast_mode, effort_levels, model_picker_key, supports_thinking,
};
use crate::logic::swift;

/// Models before "Show more".
const FIRST: usize = 4;
/// Recent models a picker shows.
const RECENT: u32 = 3;
/// Models with a "NEW" badge.
const NEW: [&str; 2] = ["claude-opus-5-6", "claude-fable-5-2"];
/// For a Claude account whose daemon gives no list.
const CLAUDE: [(&str, &str); 5] = [
    ("claude-opus-5-6", "Claude Opus 5.6"),
    ("claude-opus-5-5", "Claude Opus 5.5"),
    ("claude-sonnet-5-5", "Claude Sonnet 5.5"),
    ("claude-fable-5-2", "Claude Fable 5.2"),
    ("claude-haiku-5-5", "Claude Haiku 5.5"),
];

/// A model of an account, as the pickers show it.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PickerModel {
    /// What is stored and picked: the model, or `account|model` (`model_picker_key`).
    pub key: String,
    pub model_id: String,
    pub label: String,
    /// Without "Claude ".
    pub short_label: String,
    /// "Claude" for every Claude account, else the name of the account.
    pub provider: String,
    /// The account, as the rail names it.
    pub group: String,
    /// Empty for the list that stands in without any provider.
    pub instance_id: String,
    pub supports_fast: bool,
    pub supports_thinking: bool,
    pub agents: Vec<String>,
    /// The levels to offer, never empty.
    pub efforts: Vec<String>,
    pub default_effort: Option<String>,
    pub upstream: Option<String>,
    pub is_new: bool,
}

fn group_name(p: &ProviderInfo) -> String {
    if p.driver_kind == "claude" && p.label == "Claude Code" {
        "Claude".into()
    } else {
        p.label.clone()
    }
}

/// The name of an account in the rail.
#[uniffi::export]
pub fn picker_group_name(provider: ProviderInfo) -> String {
    group_name(&provider)
}

/// Accounts that are there but not ready: grey in the rail.
#[uniffi::export]
pub fn picker_setup_groups(providers: Vec<ProviderInfo>) -> Vec<String> {
    providers
        .iter()
        .filter(|p| !p.available)
        .map(group_name)
        .collect()
}

fn claude_list(group: &str, instance: &str, providers: &[ProviderInfo]) -> Vec<PickerModel> {
    CLAUDE
        .iter()
        .map(|(id, label)| PickerModel {
            key: if instance.is_empty() {
                id.to_string()
            } else {
                model_picker_key(instance.into(), id.to_string(), providers.to_vec())
            },
            model_id: id.to_string(),
            label: label.to_string(),
            short_label: short(label),
            provider: "Claude".into(),
            group: group.into(),
            instance_id: instance.into(),
            supports_fast: claude_supports_fast_mode(id.to_string()),
            supports_thinking: true,
            agents: vec![],
            efforts: effort_levels(),
            default_effort: None,
            upstream: None,
            is_new: NEW.contains(id),
        })
        .collect()
}

fn short(label: &str) -> String {
    label.strip_prefix("Claude ").unwrap_or(label).into()
}

/// The models of the accounts that are ready, in the order of the daemon, each once.
#[uniffi::export]
pub fn picker_models(providers: Vec<ProviderInfo>) -> Vec<PickerModel> {
    let ready = || providers.iter().filter(|p| p.available);
    let claudes = || ready().filter(|p| p.driver_kind == "claude");
    let mut all = Vec::new();
    if claudes().next().is_none() {
        all.extend(claude_list("Claude", "", &providers));
    }
    for c in claudes().filter(|c| c.models.is_empty()) {
        all.extend(claude_list(&group_name(c), &c.instance_id, &providers));
    }
    let levels = effort_levels();
    for p in ready() {
        let provider = if p.driver_kind == "claude" {
            "Claude".to_string()
        } else {
            p.label.clone()
        };
        all.extend(p.models.iter().map(|m| {
            let key = model_picker_key(p.instance_id.clone(), m.id.clone(), providers.clone());
            let own: Vec<String> = m
                .efforts
                .iter()
                .flatten()
                .filter(|e| levels.contains(e))
                .cloned()
                .collect();
            PickerModel {
                is_new: NEW.contains(&key.as_str()),
                key,
                model_id: m.id.clone(),
                label: m.label.clone(),
                short_label: short(&m.label),
                provider: provider.clone(),
                group: group_name(p),
                instance_id: p.instance_id.clone(),
                supports_fast: m.supports_fast_mode.unwrap_or(false),
                supports_thinking: supports_thinking(Some(provider.clone())),
                agents: m.agents.clone().unwrap_or_default(),
                efforts: if own.is_empty() { levels.clone() } else { own },
                default_effort: m.default_effort.clone(),
                upstream: m.upstream.clone(),
            }
        }));
    }
    let mut seen = HashSet::new();
    all.retain(|m| seen.insert(m.key.clone()));
    all
}

/// The effort to keep on a model: the current one when it has it, else its own default, else the
/// nearest lower one.
#[uniffi::export]
pub fn effort_for_model(current: String, model: PickerModel) -> String {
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

/// One step up or down in all the levels, not past the ends.
#[uniffi::export]
pub fn step_effort(current: String, by: i32) -> String {
    let order = effort_levels();
    let at = order.iter().position(|e| *e == current).unwrap_or(1) as i32;
    order[(at + by).clamp(0, order.len() as i32 - 1) as usize].clone()
}

#[uniffi::export]
pub fn effort_title(effort: String) -> String {
    match effort.as_str() {
        "low" => "Low",
        "medium" => "Medium",
        "high" => "High",
        "xhigh" => "Extra High",
        "max" => "Max",
        _ => return effort,
    }
    .into()
}

/// In the small segments: L, M, H, XH, Max.
#[uniffi::export]
pub fn effort_short_title(effort: String) -> String {
    match effort.as_str() {
        "low" => "L",
        "medium" => "M",
        "high" => "H",
        "xhigh" => "XH",
        "max" => "Max",
        _ => return effort,
    }
    .into()
}

/// The stored favorites, ids with commas.
#[uniffi::export]
pub fn favorite_models(stored: String) -> Vec<String> {
    stored
        .split(',')
        .filter(|s| !s.is_empty())
        .map(String::from)
        .collect()
}

/// What to store once this model is starred, or not any more.
#[uniffi::export]
pub fn toggle_favorite_model(stored: String, key: String) -> String {
    let mut list = favorite_models(stored);
    match list.iter().position(|k| *k == key) {
        Some(i) => {
            list.remove(i);
        }
        None => list.push(key),
    }
    list.join(",")
}

/// Models under one header.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PickerSection {
    /// Empty: no header.
    pub title: String,
    pub keys: Vec<String>,
}

/// The column of models. The rows in order are those of the sections.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PickerList {
    pub sections: Vec<PickerSection>,
    /// The rows name the provider behind a model: no header does.
    pub shows_upstream: bool,
    /// How many are behind "Show more" (or shown by it); 0: no such button.
    pub more: u32,
}

/// The full picker. `group`: the account of the rail, `None` for the favorites. `limited`: what to
/// say in place of the name of an account at its limit.
#[uniffi::export]
pub fn picker_list(
    models: Vec<PickerModel>,
    group: Option<String>,
    query: String,
    favorites: Vec<String>,
    recents: Vec<String>,
    expanded: bool,
    limited: Option<String>,
) -> PickerList {
    let section = |title: &str, keys: Vec<String>| PickerSection {
        title: title.into(),
        keys,
    };
    let list = |sections: Vec<PickerSection>, shows_upstream, more| PickerList {
        sections: sections
            .into_iter()
            .filter(|s| !s.keys.is_empty())
            .collect(),
        shows_upstream,
        more,
    };
    let q = swift::trim(&query).to_lowercase();
    if !q.is_empty() {
        let hit = |t: &str| t.to_lowercase().contains(&q);
        let keys = models
            .iter()
            .filter(|m| hit(&m.label) || hit(&m.model_id) || m.upstream.as_deref().is_some_and(hit))
            .map(|m| m.key.clone())
            .collect();
        return list(vec![section("", keys)], true, 0);
    }
    let Some(group) = group else {
        let offered: Vec<String> = models.iter().map(|m| m.key.clone()).collect();
        let starred = favorites
            .iter()
            .filter(|f| offered.contains(f))
            .cloned()
            .collect();
        let recent = visible_recent_models(recents, offered, favorites, RECENT);
        return list(
            vec![section("Favorites", starred), section("Recent", recent)],
            true,
            0,
        );
    };
    let own = || models.iter().filter(|m| m.group == group);
    let starred = |m: &PickerModel| favorites.contains(&m.key);
    let all: Vec<&PickerModel> = own()
        .filter(|m| starred(m))
        .chain(own().filter(|m| !starred(m)))
        .collect();
    let upstreams: HashSet<&str> = all.iter().filter_map(|m| m.upstream.as_deref()).collect();
    let by_upstream = upstreams.len() > 1;
    let shown = if expanded {
        all.len()
    } else {
        all.len().min(FIRST)
    };
    let mut sections: Vec<PickerSection> = Vec::new();
    let mut last: Option<(bool, Option<&str>)> = None;
    let any_starred = all.first().is_some_and(|m| starred(m));
    for m in &all[..shown] {
        let star = starred(m);
        let upstream = m.upstream.as_deref().filter(|_| by_upstream && !star);
        if last != Some((star, upstream)) {
            let title = match upstream {
                _ if star => "Favorites",
                Some(u) => u,
                None if any_starred => limited.as_deref().unwrap_or(&group),
                None => limited.as_deref().unwrap_or(""),
            };
            sections.push(section(title, vec![]));
            last = Some((star, upstream));
        }
        if let Some(s) = sections.last_mut() {
            s.keys.push(m.key.clone());
        }
    }
    list(
        sections,
        !by_upstream,
        all.len().saturating_sub(FIRST) as u32,
    )
}

/// The minimal picker: the suggestions, then every other model by account behind "More models".
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MinimalPickerList {
    /// The first one is the suggestions, or the results of a search.
    pub sections: Vec<PickerSection>,
    /// How many other models there are; 0 during a search.
    pub more: u32,
    /// Whether the rows of the first section name their account.
    pub names_accounts: bool,
}

#[uniffi::export]
pub fn minimal_picker_list(
    models: Vec<PickerModel>,
    current: Option<String>,
    query: String,
    favorites: Vec<String>,
    recents: Vec<String>,
    expanded: bool,
) -> MinimalPickerList {
    let suggested = |keys: Vec<String>| PickerSection {
        title: String::new(),
        keys,
    };
    let q = swift::trim(&query).to_lowercase();
    if !q.is_empty() {
        let hit = |t: &str| t.to_lowercase().contains(&q);
        let keys = models
            .iter()
            .filter(|m| hit(&m.label) || hit(&m.group))
            .map(|m| m.key.clone())
            .collect();
        return MinimalPickerList {
            sections: vec![suggested(keys)],
            more: 0,
            names_accounts: true,
        };
    }
    let offered: Vec<String> = models.iter().map(|m| m.key.clone()).collect();
    let mut first: Vec<String> = Vec::new();
    let recent = visible_recent_models(recents, offered.clone(), favorites.clone(), RECENT);
    for k in favorites.into_iter().chain(recent) {
        if offered.contains(&k) && !first.contains(&k) {
            first.push(k);
        }
    }
    let now = models.iter().find(|m| Some(&m.key) == current.as_ref());
    if let Some(c) = now.filter(|c| !first.contains(&c.key)) {
        first.insert(0, c.key.clone());
    }
    if first.len() < 2 {
        let group = now.or(models.first()).map(|m| m.group.clone());
        for m in models.iter().filter(|m| Some(&m.group) == group.as_ref()) {
            if first.len() < 4 && !first.contains(&m.key) {
                first.push(m.key.clone());
            }
        }
    }
    let mut groups: Vec<&str> = Vec::new();
    for m in &models {
        if !groups.contains(&m.group.as_str()) {
            groups.push(&m.group);
        }
    }
    let more = offered.iter().filter(|k| !first.contains(k)).count() as u32;
    let names_accounts = groups.len() > 1;
    let others = groups.into_iter().filter(|_| expanded).map(|g| {
        let keys = models
            .iter()
            .filter(|m| m.group == g && !first.contains(&m.key));
        PickerSection {
            title: g.into(),
            keys: keys.map(|m| m.key.clone()).collect(),
        }
    });
    let others: Vec<PickerSection> = others.filter(|s| !s.keys.is_empty()).collect();
    let mut sections = vec![suggested(first)];
    sections.extend(others);
    MinimalPickerList {
        sections,
        more,
        names_accounts,
    }
}

/// Shift+click in a draft: the models that get the message, one thread each. With one left or none
/// the list is empty and that one becomes the model.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MultiModelChoice {
    pub keys: Vec<String>,
    pub model: Option<String>,
}

#[uniffi::export]
pub fn toggle_multi_model(
    chosen: Vec<String>,
    current: Option<String>,
    key: String,
) -> MultiModelChoice {
    let mut keys = chosen;
    if keys.is_empty() {
        keys.extend(current);
    }
    match keys.iter().position(|k| *k == key) {
        Some(i) => {
            keys.remove(i);
        }
        None => keys.push(key),
    }
    if keys.len() > 1 {
        return MultiModelChoice { keys, model: None };
    }
    MultiModelChoice {
        model: keys.pop(),
        keys: vec![],
    }
}

/// "Opus 5.5, Sonnet 5.5, 2 more".
#[uniffi::export]
pub fn multi_model_label(names: Vec<String>) -> String {
    match names.len() {
        0 => "Choose models".into(),
        1 | 2 => names.join(", "),
        n => format!("{}, {} more", names[..2].join(", "), n - 2),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::logic::models::provider_list;

    fn providers() -> Vec<ProviderInfo> {
        provider_list(
            r#"[{"instance_id":"claude-default","label":"Claude Code","driver_kind":"claude","available":true,"models":[
                 {"id":"claude-opus-5-6","label":"Claude Opus 5.6","efforts":["low","high","odd"],"default_effort":"high"},
                 {"id":"claude-sonnet-5-5","label":"Claude Sonnet 5.5"}]},
                {"instance_id":"claude-work","label":"Work","driver_kind":"claude","available":true,"models":[{"id":"claude-opus-5-6","label":"Claude Opus 5.6"}]},
                {"instance_id":"oc","label":"OpenCode","driver_kind":"acp","available":true,"models":[
                 {"id":"azure/a","label":"A","upstream":"Azure"},{"id":"azure/b","label":"B","upstream":"Azure"},
                 {"id":"or/c","label":"C","upstream":"OpenRouter"},{"id":"or/d","label":"D","upstream":"OpenRouter"},{"id":"or/e","label":"E","upstream":"OpenRouter"}]},
                {"instance_id":"codex","label":"Codex","driver_kind":"codex","available":false,"models":[{"id":"gpt-x","label":"X"}]}]"#
                .into(),
        )
        .unwrap()
    }
    fn shape(l: &PickerList) -> Vec<String> {
        l.sections
            .iter()
            .map(|s| format!("{}: {}", s.title, s.keys.join(" ")))
            .collect()
    }
    fn full(group: Option<&str>, query: &str, favorites: &[&str], expanded: bool) -> PickerList {
        picker_list(
            picker_models(providers()),
            group.map(Into::into),
            query.into(),
            favorites.iter().map(|f| f.to_string()).collect(),
            vec!["claude-sonnet-5-5".into(), "gone".into(), "or/c".into()],
            expanded,
            None,
        )
    }

    #[test]
    fn accounts_share_one_list() {
        let m = picker_models(providers());
        assert_eq!(m.len(), 8);
        assert_eq!(
            (m[2].key.as_str(), m[2].group.as_str(), m[2].is_new),
            ("claude-work|claude-opus-5-6", "Work", false)
        );
        assert_eq!(m[0].efforts, ["low", "high"]);
        assert!(m[0].is_new && m[0].supports_thinking && m[0].short_label == "Opus 5.6");
        assert_eq!(picker_setup_groups(providers()), ["Codex"]);
        // No provider yet: the current Claude models stand in.
        let none = picker_models(vec![]);
        assert_eq!(none.len(), 5);
        assert!(!none[0].supports_fast && none[1].supports_fast && none[3].supports_fast);
    }

    #[test]
    fn effort_follows_the_model() {
        let m = picker_models(providers());
        let keep = |e: &str, i: usize| effort_for_model(e.into(), m[i].clone());
        assert_eq!(keep("low", 0), "low");
        assert_eq!(keep("max", 0), "high");
        let mut lower = m[0].clone();
        lower.default_effort = None;
        assert_eq!(effort_for_model("medium".into(), lower), "low");
        assert_eq!(step_effort("max".into(), 1), "max");
        assert_eq!(step_effort("medium".into(), -1), "low");
        assert_eq!(effort_title("xhigh".into()), "Extra High");
    }

    #[test]
    fn the_full_picker() {
        assert_eq!(
            shape(&full(None, "", &["or/d"], false)),
            ["Favorites: or/d", "Recent: claude-sonnet-5-5 or/c"]
        );
        assert_eq!(
            shape(&full(Some("Claude"), "", &[], false)),
            [": claude-opus-5-6 claude-sonnet-5-5"]
        );
        assert_eq!(
            shape(&full(Some("Claude"), "", &["claude-sonnet-5-5"], false)),
            ["Favorites: claude-sonnet-5-5", "Claude: claude-opus-5-6"]
        );
        let oc = full(Some("OpenCode"), "", &["or/e"], false);
        assert_eq!(
            shape(&oc),
            [
                "Favorites: or/e",
                "Azure: azure/a azure/b",
                "OpenRouter: or/c"
            ]
        );
        assert_eq!((oc.more, oc.shows_upstream), (1, false));
        assert_eq!(
            full(Some("OpenCode"), "", &[], true)
                .sections
                .last()
                .unwrap()
                .keys
                .len(),
            3
        );
        assert_eq!(
            shape(&full(Some("Claude"), " azure ", &[], false)),
            [": azure/a azure/b"]
        );
        assert!(full(None, "zzz", &[], false).sections.is_empty());
    }

    #[test]
    fn the_minimal_picker() {
        let list = |query: &str, favorites: &[&str], recents: &[&str], expanded| {
            minimal_picker_list(
                picker_models(providers()),
                Some("claude-opus-5-6".into()),
                query.into(),
                favorites.iter().map(|f| f.to_string()).collect(),
                recents.iter().map(|f| f.to_string()).collect(),
                expanded,
            )
        };
        let l = list("", &["or/c"], &["or/d"], true);
        assert_eq!(l.sections[0].keys, ["claude-opus-5-6", "or/c", "or/d"]);
        assert_eq!((l.more, l.sections.len()), (5, 4));
        let bare = list("", &[], &[], false);
        assert_eq!(
            bare.sections[0].keys,
            ["claude-opus-5-6", "claude-sonnet-5-5"]
        );
        assert_eq!(list("work", &[], &[], false).sections[0].keys.len(), 1);
    }

    #[test]
    fn several_models_at_once() {
        let a = toggle_multi_model(vec![], Some("a".into()), "b".into());
        assert_eq!((a.keys.len(), a.model), (2, None));
        let b = toggle_multi_model(a.keys, None, "a".into());
        assert_eq!((b.keys.len(), b.model.as_deref()), (0, Some("b")));
        let l = |n: &[&str]| multi_model_label(n.iter().map(|s| s.to_string()).collect());
        assert_eq!(l(&["A", "B", "C", "D"]), "A, B, 2 more");
        assert_eq!(l(&["A", "B"]), "A, B");
        assert_eq!(toggle_favorite_model("a,b".into(), "a".into()), "b");
        assert_eq!(toggle_favorite_model("".into(), "a".into()), "a");
    }
}
