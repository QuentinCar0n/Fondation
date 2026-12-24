//! Provider and model of a message (`ComposerSendTarget.swift`, `MobileComposerSend.swift`,
//! `TurnModelOptionsPayload.swift`). In a thread the message keeps the thread's provider; only a
//! model the user picked for that thread, from another available provider, hands it over.

use std::collections::HashMap;

use serde_json::{Map, Value};

use super::ProviderInfo;

/// Where a message goes. `model` `None`: the thread's own.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SendTarget {
    pub provider: String,
    pub model: Option<String>,
}

const SEPARATOR: char = '|';

/// `claude-work|claude-opus-5-5` gives the account and the model; a bare id gives the model.
fn split(key: &str) -> (Option<&str>, &str) {
    match key.split_once(SEPARATOR) {
        Some((i, m)) if !i.is_empty() && !m.is_empty() => (Some(i), m),
        _ => (None, key),
    }
}

/// The machine lists providers and this one is not there. An empty list (not loaded) says
/// nothing.
pub(crate) fn is_missing(instance: &str, providers: &[ProviderInfo]) -> bool {
    !providers.is_empty() && !providers.iter().any(|p| p.instance_id == instance)
}

/// The available provider that serves a picker key: the account it names, else the first one
/// that lists the model (main accounts first), else the family of its prefix.
pub(crate) fn provider_of<'a>(key: &str, providers: &'a [ProviderInfo]) -> Option<&'a str> {
    let available = || providers.iter().filter(|p| p.available);
    let main = |p: &&ProviderInfo| p.instance_id.ends_with("-default");
    let live = || {
        available()
            .filter(main)
            .chain(available().filter(move |p| !main(p)))
    };
    let (instance, model) = split(key);
    let found = match instance {
        Some(i) => live().find(|p| p.instance_id == i),
        None => live()
            .find(|p| p.models.iter().any(|m| m.id == model))
            .or_else(|| {
                let kind = if model.starts_with("claude-") {
                    "claude"
                } else if model.starts_with("gpt-") {
                    "codex"
                } else {
                    return None;
                };
                live().find(|p| p.driver_kind == kind)
            }),
    };
    found.map(|p| p.instance_id.as_str())
}

/// The picker's key for a model of an instance: the bare id when that instance already serves
/// it, else `instance|model`.
#[uniffi::export]
pub fn model_picker_key(instance: String, model: String, providers: Vec<ProviderInfo>) -> String {
    picker_key(&instance, &model, &providers)
}

fn picker_key(instance: &str, model: &str, providers: &[ProviderInfo]) -> String {
    let bare = split(model).1;
    if provider_of(bare, providers) == Some(instance) {
        bare.into()
    } else {
        format!("{instance}{SEPARATOR}{bare}")
    }
}

/// `ComposerSendTarget.resolve`. `thread_provider`: `None` for a draft. `picked_model`: what the
/// picker shows. `picked_explicitly`: the user chose it for this thread.
#[uniffi::export]
pub fn resolve_send_target(
    thread_provider: Option<String>,
    picked_model: Option<String>,
    picked_explicitly: bool,
    providers: Vec<ProviderInfo>,
    draft_provider: String,
) -> SendTarget {
    resolve(
        thread_provider.as_deref(),
        picked_model.as_deref(),
        picked_explicitly,
        &providers,
        &draft_provider,
    )
}

fn resolve(
    thread_provider: Option<&str>,
    picked_model: Option<&str>,
    picked_explicitly: bool,
    providers: &[ProviderInfo],
    draft_provider: &str,
) -> SendTarget {
    let key = picked_model.filter(|k| !k.is_empty() && *k != "Default");
    let model = key.map(|k| split(k).1.to_string());
    let picked = key.and_then(|k| provider_of(k, providers));
    let target = |provider: &str, model: Option<String>| SendTarget {
        provider: provider.into(),
        model,
    };
    match thread_provider {
        None => target(picked.unwrap_or(draft_provider), model),
        // A removed account: the message follows the picker, never the missing instance.
        Some(t) if is_missing(t, providers) => match picked {
            Some(p) => target(p, model),
            None => target(draft_provider, None),
        },
        Some(t) => match picked.filter(|_| picked_explicitly) {
            Some(p) => target(p, model),
            // Not chosen here, or served by nobody: nothing changes.
            None => target(t, None),
        },
    }
}

/// The model the picker shows in a thread: the user's choice for it, else the thread's model,
/// else the default of its provider. Outside a thread: `picked`.
#[uniffi::export]
pub fn displayed_model(
    picked: Option<String>,
    picked_explicitly: bool,
    thread_provider: Option<String>,
    thread_model: Option<String>,
    providers: Vec<ProviderInfo>,
) -> Option<String> {
    let provider = thread_provider.filter(|t| !is_missing(t, &providers));
    let Some(provider) = provider.filter(|_| !picked_explicitly || picked.is_none()) else {
        return picked;
    };
    if let Some(m) = thread_model.filter(|m| !m.is_empty()) {
        return Some(picker_key(&provider, &m, &providers));
    }
    providers
        .into_iter()
        .find(|p| p.instance_id == provider)
        .and_then(|p| p.default_model)
        .or(picked)
}

/// What the composer of the phone knows when it sends.
#[derive(Debug, Clone, Default, PartialEq, uniffi::Record)]
pub struct ComposerPick {
    /// `None` on a new thread.
    pub thread_id: Option<String>,
    pub thread_provider: Option<String>,
    pub thread_model: Option<String>,
    /// The saved preference (`fondation.mobile.model`); empty for none.
    pub preferred_model: String,
    /// Where the last pick was made: a thread id, or `draft`.
    pub picked_for: Option<String>,
    pub project_default_provider: Option<String>,
}

impl ComposerPick {
    fn picked(&self) -> Option<&str> {
        Some(self.preferred_model.as_str()).filter(|m| !m.is_empty())
    }

    fn explicit(&self) -> bool {
        self.picked_for.as_deref() == Some(self.thread_id.as_deref().unwrap_or("draft"))
    }
}

/// Provider of a new thread: the project's when available, else the first available one.
fn draft_provider<'a>(project: Option<&'a str>, providers: &'a [ProviderInfo]) -> &'a str {
    let mut live = providers
        .iter()
        .filter(|p| p.available)
        .map(|p| p.instance_id.as_str());
    let first = live.clone().next();
    project
        .filter(|p| live.any(|l| l == *p))
        .or(first)
        .or(project)
        .or(providers.first().map(|p| p.instance_id.as_str()))
        .unwrap_or("claude-default")
}

/// `MobileComposerSend.plan`: the global preference counts for a new thread only.
#[uniffi::export]
pub fn mobile_send_target(pick: ComposerPick, providers: Vec<ProviderInfo>) -> SendTarget {
    let draft = draft_provider(pick.project_default_provider.as_deref(), &providers);
    if let (Some(_), Some(provider)) = (&pick.thread_id, &pick.thread_provider) {
        return resolve(
            Some(provider),
            pick.picked(),
            pick.explicit(),
            &providers,
            draft,
        );
    }
    let mut t = resolve(None, pick.picked(), true, &providers, draft);
    // A model of an absent provider is not sent to the fallback one.
    let served = pick.picked().and_then(|k| provider_of(k, &providers));
    if served != Some(t.provider.as_str()) {
        t.model = None;
    }
    t
}

/// `MobileComposerSend.shownModel`.
#[uniffi::export]
pub fn mobile_shown_model(pick: ComposerPick, providers: Vec<ProviderInfo>) -> Option<String> {
    let picked = pick.picked().map(String::from);
    if pick.thread_id.is_none() || pick.thread_provider.is_none() {
        return picked;
    }
    let explicit = pick.explicit();
    displayed_model(
        picked,
        explicit,
        pick.thread_provider,
        pick.thread_model,
        providers,
    )
}

const EFFORTS: [&str; 5] = ["low", "medium", "high", "xhigh", "max"];

#[uniffi::export]
pub fn effort_levels() -> Vec<String> {
    EFFORTS.iter().map(|e| e.to_string()).collect()
}

/// "Thinking" shows for Claude and Cursor models only.
#[uniffi::export]
pub fn supports_thinking(provider_name: Option<String>) -> bool {
    let p = provider_name.unwrap_or_default().to_lowercase();
    p.starts_with("claude") || p.starts_with("cursor")
}

/// Fast mode of a Claude model the machine did not describe: Opus (not 5.6) and Fable 5.2.
#[uniffi::export]
pub fn claude_supports_fast_mode(model_id: String) -> bool {
    let m = model_id.to_lowercase();
    if m.contains("opus-5-6") || m.contains("opus-5.6") {
        return false;
    }
    m.contains("opus") || m.contains("fable-5-2")
}

/// Options of a turn, as the composer keeps them and the outbox saves them.
#[derive(
    Debug, Clone, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize, uniffi::Record,
)]
#[serde(default)]
pub struct TurnOptions {
    #[uniffi(default = None)]
    pub effort: Option<String>,
    #[uniffi(default = None)]
    pub thinking: Option<bool>,
    #[uniffi(default = None)]
    pub fast_mode: Option<bool>,
    #[uniffi(default = None)]
    pub agent: Option<String>,
    /// Other choices of the model, id to value.
    #[uniffi(default = None)]
    pub selects: Option<HashMap<String, String>>,
}

impl TurnOptions {
    /// `send_turn.model_options`; `None` when there is nothing to send.
    pub fn to_json(&self) -> Option<Value> {
        let mut o = Map::new();
        if let Some(s) = self.selects.as_ref().filter(|s| !s.is_empty()) {
            let s = s.iter().map(|(k, v)| (k.clone(), v.as_str().into()));
            o.insert("selects".into(), Value::Object(s.collect()));
        }
        if let Some(e) = self.effort.as_deref().filter(|e| EFFORTS.contains(e)) {
            o.insert("reasoning_effort".into(), e.into());
        }
        if let Some(t) = self.thinking {
            o.insert("thinking".into(), t.into());
        }
        if let Some(f) = self.fast_mode {
            o.insert("fast_mode".into(), f.into());
        }
        if let Some(a) = self.agent.as_deref().filter(|a| !a.is_empty()) {
            o.insert("agent".into(), a.into());
        }
        (!o.is_empty()).then_some(Value::Object(o))
    }
}

/// The switches of the phone's composer.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ComposerSwitches {
    pub effort: String,
    pub thinking: bool,
    pub fast: bool,
    pub agent: String,
    /// Model the picker shows, and the name of its provider in the picker's list.
    pub shown_model: Option<String>,
    pub shown_model_provider: Option<String>,
    pub supports_fast: bool,
    /// Agents of the model; the first one is its default.
    pub agents: Vec<String>,
}

/// `MobileComposerSend.turnOptions` and `fastAndAgent`: only what the shown model takes.
#[uniffi::export]
pub fn mobile_turn_options(s: ComposerSwitches) -> TurnOptions {
    let guess = || {
        let claude = s
            .shown_model
            .as_deref()
            .is_some_and(|m| m.to_lowercase().starts_with("claude"));
        claude.then(|| "Claude".to_string())
    };
    let provider = s.shown_model_provider.clone().or_else(guess);
    TurnOptions {
        effort: EFFORTS.contains(&s.effort.as_str()).then_some(s.effort),
        thinking: supports_thinking(provider).then_some(s.thinking),
        fast_mode: s.supports_fast.then_some(s.fast),
        agent: if s.agents.contains(&s.agent) {
            Some(s.agent)
        } else {
            s.agents.into_iter().next()
        },
        selects: None,
    }
}

/// The mode to send for the one the user picked: one of the four, else `supervised`. Never more
/// access than asked.
#[uniffi::export]
pub fn validated_runtime_mode(picked: String) -> String {
    match picked.as_str() {
        "supervised" | "auto_accept_edits" | "auto" | "full_access" => picked,
        _ => "supervised".into(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::logic::models::provider_list;

    const SONNET: &str = "claude-sonnet-4-6";

    /// `claude`: whether the Claude instance is available; `None` leaves it out.
    fn providers(claude: Option<bool>) -> Vec<ProviderInfo> {
        let json = format!(
            r#"[{{"instance_id":"claude-default","label":"Claude Code","driver_kind":"claude","available":{},"version":null,
              "default_model":"claude-sonnet-4-6","models":[{{"id":"claude-sonnet-4-6","label":"Sonnet","context_window":1,"supports_reasoning":true}}]}},
             {{"instance_id":"replay","label":"Replay","driver_kind":"replay","available":true,"version":null,
              "default_model":"replay-v1","models":[{{"id":"replay-v1","label":"Replay","context_window":1,"supports_reasoning":false}}]}}]"#,
            claude.unwrap_or(true)
        );
        let mut p = provider_list(json).unwrap();
        if claude.is_none() {
            p.remove(0);
        }
        p
    }
    fn both() -> Vec<ProviderInfo> {
        providers(Some(true))
    }
    fn target(provider: &str, model: Option<&str>) -> SendTarget {
        SendTarget {
            provider: provider.into(),
            model: model.map(Into::into),
        }
    }
    fn r(
        thread: Option<&str>,
        picked: Option<&str>,
        explicit: bool,
        p: &[ProviderInfo],
    ) -> SendTarget {
        resolve(thread, picked, explicit, p, "claude-default")
    }
    fn shown(
        picked: Option<&str>,
        explicit: bool,
        thread: Option<&str>,
        model: Option<&str>,
        p: Vec<ProviderInfo>,
    ) -> Option<String> {
        let s = |v: Option<&str>| v.map(String::from);
        displayed_model(s(picked), explicit, s(thread), s(model), p)
    }

    #[test]
    fn existing_thread_keeps_its_provider_without_explicit_pick() {
        assert_eq!(
            r(Some("replay"), Some("claude-opus-5-5"), false, &both()),
            target("replay", None)
        );
    }

    #[test]
    fn explicit_pick_of_another_available_provider_switches() {
        assert_eq!(
            r(Some("replay"), Some(SONNET), true, &both()),
            target("claude-default", Some(SONNET))
        );
    }

    #[test]
    fn explicit_pick_of_disabled_provider_stays_on_thread_provider() {
        assert_eq!(
            r(
                Some("replay"),
                Some("claude-opus-5-5"),
                true,
                &providers(None)
            ),
            target("replay", None)
        );
    }

    #[test]
    fn draft_uses_picked_model_provider_or_default() {
        assert_eq!(
            r(None, Some("replay-v1"), false, &both()),
            target("replay", Some("replay-v1"))
        );
        assert_eq!(
            r(None, Some("Default"), false, &both()),
            target("claude-default", None)
        );
    }

    #[test]
    fn picker_shows_thread_model_unless_user_picked_one() {
        let show = |p, e, t, m| shown(p, e, t, m, both());
        assert_eq!(
            show(None, false, Some("replay"), None).as_deref(),
            Some("replay-v1")
        );
        assert_eq!(
            show(
                Some("claude-opus-5-5"),
                false,
                Some("replay"),
                Some("replay-v1")
            )
            .as_deref(),
            Some("replay-v1")
        );
        assert_eq!(
            show(Some(SONNET), true, Some("replay"), None).as_deref(),
            Some(SONNET)
        );
        assert_eq!(
            show(Some("claude-opus-5-5"), false, None, None).as_deref(),
            Some("claude-opus-5-5")
        );
    }

    #[test]
    fn thread_on_a_missing_instance_sends_what_the_picker_shows() {
        let mut claude = both();
        claude.pop();
        let replay = Some("replay");
        assert_eq!(
            r(replay, Some(SONNET), false, &claude),
            target("claude-default", Some(SONNET))
        );
        assert_eq!(
            r(replay, None, false, &claude),
            target("claude-default", None)
        );
        assert_eq!(
            r(replay, Some("replay-v1"), false, &claude),
            target("claude-default", None)
        );
        assert_eq!(
            shown(
                Some(SONNET),
                false,
                replay,
                Some("replay-v1"),
                claude.clone()
            )
            .as_deref(),
            Some(SONNET)
        );
        assert_eq!(r(replay, None, false, &[]), target("replay", None));
        assert_eq!(
            mobile_send_target(pick(Some("t1"), "", None), claude).provider,
            "claude-default"
        );
    }

    /// `ProviderAccountsTests.qualifiedPickSendsToThatAccount`, written from `split` and `key`.
    #[test]
    fn a_second_account_has_a_qualified_key() {
        let mut p = both();
        let mut work = p[0].clone();
        work.instance_id = "claude-work".into();
        p.insert(0, work);
        assert_eq!(picker_key("claude-default", SONNET, &p), SONNET);
        let key = picker_key("claude-work", SONNET, &p);
        assert_eq!(key, "claude-work|claude-sonnet-4-6");
        assert_eq!(
            r(Some("claude-default"), Some(&key), true, &p),
            target("claude-work", Some(SONNET))
        );
        assert_eq!(provider_of("gone|claude-sonnet-4-6", &p), None);
        assert_eq!(split("|x"), (None, "|x"));
        // A model nobody lists goes to its family, main account first.
        assert_eq!(provider_of("claude-new", &p), Some("claude-default"));
        assert_eq!(provider_of("gpt-6", &p), None);
    }

    fn pick(thread: Option<&str>, preferred: &str, picked_for: Option<&str>) -> ComposerPick {
        ComposerPick {
            thread_id: thread.map(Into::into),
            thread_provider: thread.map(|_| "replay".into()),
            preferred_model: preferred.into(),
            picked_for: picked_for.map(Into::into),
            project_default_provider: Some("claude-default".into()),
            ..Default::default()
        }
    }

    #[test]
    fn global_preference_does_not_move_a_thread() {
        let t = mobile_send_target(pick(Some("thr_a"), SONNET, None), both());
        assert_eq!(t, target("replay", None));
        let t = mobile_send_target(pick(Some("thr_a"), SONNET, Some("thr_b")), both());
        assert_eq!(t.provider, "replay");
    }

    #[test]
    fn explicit_pick_for_this_thread_hands_off() {
        let p = pick(Some("thr_a"), SONNET, Some("thr_a"));
        assert_eq!(
            mobile_send_target(p.clone(), both()),
            target("claude-default", Some(SONNET))
        );
        assert_eq!(
            mobile_send_target(p, providers(Some(false))),
            target("replay", None)
        );
    }

    #[test]
    fn draft_uses_available_project_provider_not_claude_default() {
        let off = || providers(Some(false));
        assert_eq!(
            mobile_send_target(pick(None, "", None), off()),
            target("replay", None)
        );
        assert_eq!(
            mobile_send_target(pick(None, "claude-opus-5-5", None), off()),
            target("replay", None)
        );
        assert_eq!(draft_provider(None, &[]), "claude-default");
    }

    #[test]
    fn draft_follows_available_picked_model() {
        let t = mobile_send_target(pick(None, "replay-v1", Some("draft")), both());
        assert_eq!(t, target("replay", Some("replay-v1")));
    }

    #[test]
    fn picker_shows_the_thread_model() {
        let show = |p| mobile_shown_model(p, both());
        assert_eq!(
            show(pick(Some("thr_a"), SONNET, None)).as_deref(),
            Some("replay-v1")
        );
        assert_eq!(
            show(pick(Some("thr_a"), SONNET, Some("thr_a"))).as_deref(),
            Some(SONNET)
        );
        assert_eq!(show(pick(None, SONNET, None)).as_deref(), Some(SONNET));
        assert_eq!(show(pick(None, "", None)), None);
    }

    fn switches(effort: &str, model: Option<&str>, provider: Option<&str>) -> ComposerSwitches {
        ComposerSwitches {
            effort: effort.into(),
            thinking: true,
            fast: true,
            agent: "plan".into(),
            shown_model: model.map(Into::into),
            shown_model_provider: provider.map(Into::into),
            supports_fast: true,
            agents: vec!["build".into(), "plan".into()],
        }
    }

    #[test]
    fn turn_options_carry_effort_and_thinking_for_claude() {
        let mut s = switches("xhigh", Some("claude-opus-5-5"), Some("Claude"));
        s.thinking = false;
        let o = mobile_turn_options(s);
        assert_eq!(
            (o.effort.as_deref(), o.thinking),
            (Some("xhigh"), Some(false))
        );
        assert_eq!(o.to_json().unwrap()["thinking"], false);
        let o = mobile_turn_options(switches("low", Some("replay-v1"), Some("Replay")));
        assert_eq!((o.effort.as_deref(), o.thinking), (Some("low"), None));
        let o = mobile_turn_options(switches("turbo", Some("claude-x"), None));
        assert_eq!((o.effort, o.thinking), (None, Some(true)));
        assert_eq!(
            mobile_turn_options(switches("max", None, None)).thinking,
            None
        );
    }

    #[test]
    fn fast_mode_follows_the_claude_catalog() {
        for (id, fast) in [
            ("claude-opus-5-5", true),
            ("claude-fable-5-2", true),
            ("claude-opus-5-6", false),
            ("claude-work|claude-opus-5-6", false),
            ("claude-sonnet-5-5", false),
        ] {
            assert_eq!(claude_supports_fast_mode(id.into()), fast, "{id}");
        }
    }

    #[test]
    fn fast_and_agent_follow_the_model_descriptor() {
        let base = || switches("max", None, None);
        let o = mobile_turn_options(base());
        assert_eq!(
            (o.fast_mode, o.agent.as_deref()),
            (Some(true), Some("plan"))
        );
        let o = mobile_turn_options(ComposerSwitches {
            supports_fast: false,
            agent: "x".into(),
            ..base()
        });
        assert_eq!((o.fast_mode, o.agent.as_deref()), (None, Some("build")));
        let o = mobile_turn_options(ComposerSwitches {
            fast: false,
            agents: vec![],
            ..base()
        });
        assert_eq!((o.fast_mode, o.agent), (Some(false), None));
    }

    /// Written from `TurnModelOptionsPayload.json`.
    #[test]
    fn options_send_only_what_is_set() {
        assert_eq!(TurnOptions::default().to_json(), None);
        let o = TurnOptions {
            effort: Some("turbo".into()),
            agent: Some(String::new()),
            selects: Some(HashMap::new()),
            ..Default::default()
        };
        assert_eq!(o.to_json(), None);
        let o = TurnOptions {
            fast_mode: Some(false),
            selects: Some(HashMap::from([("tier".into(), "flex".into())])),
            ..Default::default()
        };
        assert_eq!(
            o.to_json().unwrap().to_string(),
            r#"{"fast_mode":false,"selects":{"tier":"flex"}}"#
        );
        assert_eq!(validated_runtime_mode("root".into()), "supervised");
        assert_eq!(validated_runtime_mode("auto".into()), "auto");
    }
}
