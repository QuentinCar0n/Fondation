//! Model catalog of the agent providers.
//!
//! The daemon ships a bundled `model-manifest.json`, reads an older local copy when one exists,
//! keeps its own copy in its data dir and refreshes it at most once an hour from
//! `MANIFEST_URL`; a fetched manifest only replaces the current one when its `updatedAt` is newer.
//! Order: the bundled seed below, then the newest of the legacy local copy and our own cache,
//! then [`install`] when the daemon fetched a newer one.
//!
//! The manifest gives, per driver: the current models (`status: "current"`), display names, aliases,
//! the minimum CLI version, the default chat model, and per profile the effort levels with their
//! default, Fast mode, the context window and the `effortMap` applied before calling the CLI.

use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock};

use fondation_protocol::ModelDescriptor;
use parking_lot::RwLock;
use serde_json::Value;

/// Published copy of the bundled manifest in the Fondation repository.
pub const MANIFEST_URL: &str = "https://raw.githubusercontent.com/QuentinCar0n/Fondation/main/crates/fondation-providers/src/model-manifest.json";

/// Model manifest snapshot (`updatedAt` 2026-12-12), used until a newer copy is found.
const BUNDLED: &str = include_str!("model-manifest.json");

/// Copy of the manifest an earlier desktop install may keep under `$HOME`; read when newer.
const LEGACY_MANIFEST_COPY: &str = ".t3/userdata/model-manifest.json";

/// Effort levels Fondation sends to a CLI, lowest first.
pub const EFFORT_ORDER: [&str; 5] = ["low", "medium", "high", "xhigh", "max"];

struct State {
    manifest: Arc<Value>,
    cache_path: Option<PathBuf>,
}

fn state() -> &'static RwLock<State> {
    static S: OnceLock<RwLock<State>> = OnceLock::new();
    S.get_or_init(|| {
        let mut best = serde_json::from_str::<Value>(BUNDLED).expect("bundled model manifest");
        if let Some(home) = std::env::var_os("HOME") {
            let legacy = PathBuf::from(home).join(LEGACY_MANIFEST_COPY);
            if let Some(m) = read_manifest_file(&legacy)
                && updated_at(&m) > updated_at(&best)
            {
                best = m;
            }
        }
        RwLock::new(State {
            manifest: Arc::new(best),
            cache_path: None,
        })
    })
}

/// `updatedAt` of a manifest (RFC 3339 strings of one format compare in time order).
fn updated_at(m: &Value) -> String {
    m.get("updatedAt")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string()
}

/// A manifest file: either a `{fetchedAtMs, manifest}` wrapper or a bare manifest.
fn read_manifest_file(path: &Path) -> Option<Value> {
    let v: Value = serde_json::from_str(&std::fs::read_to_string(path).ok()?).ok()?;
    let m = v.get("manifest").cloned().unwrap_or(v);
    valid(&m).then_some(m)
}

fn valid(m: &Value) -> bool {
    m.get("version").and_then(Value::as_u64) == Some(1)
        && m.pointer("/providers/claudeAgent/models")
            .and_then(Value::as_array)
            .is_some_and(|a| !a.is_empty())
}

/// Where the daemon keeps its copy (`<data_dir>/model-manifest.json`). Reads it at once when newer.
pub fn set_cache_path(path: PathBuf) {
    let cached = read_manifest_file(&path);
    let mut s = state().write();
    if let Some(m) = cached
        && updated_at(&m) > updated_at(&s.manifest)
    {
        s.manifest = Arc::new(m);
    }
    s.cache_path = Some(path);
}

/// Installs a fetched manifest when it is valid and newer, and writes the cache. True when it changed.
pub fn install(manifest: Value) -> bool {
    let m = manifest.get("manifest").cloned().unwrap_or(manifest);
    if !valid(&m) {
        return false;
    }
    let mut s = state().write();
    if updated_at(&m) <= updated_at(&s.manifest) {
        return false;
    }
    if let Some(p) = &s.cache_path {
        if let Some(dir) = p.parent() {
            let _ = std::fs::create_dir_all(dir);
        }
        let _ = std::fs::write(p, serde_json::to_vec_pretty(&m).unwrap_or_default());
    }
    s.manifest = Arc::new(m);
    true
}

pub fn current() -> Arc<Value> {
    state().read().manifest.clone()
}

/// `updatedAt` of the manifest in use.
pub fn current_updated_at() -> String {
    updated_at(&current())
}

fn provider<'a>(m: &'a Value, driver: &str) -> Option<&'a Value> {
    m.pointer(&format!("/providers/{driver}"))
}

fn models_of<'a>(m: &'a Value, driver: &str) -> Vec<&'a Value> {
    provider(m, driver)
        .and_then(|p| p.get("models"))
        .and_then(Value::as_array)
        .map(|a| a.iter().collect())
        .unwrap_or_default()
}

fn str_of<'a>(v: &'a Value, key: &str) -> Option<&'a str> {
    v.get(key).and_then(Value::as_str)
}

/// Default chat model of a driver (`providers.<driver>.defaults.chat`).
pub fn default_model(driver: &str) -> Option<String> {
    let m = current();
    provider(&m, driver)?
        .pointer("/defaults/chat")
        .and_then(Value::as_str)
        .map(String::from)
}

/// `"2.1.346 (Claude Code)"` -> (2, 1, 346).
pub fn parse_version(raw: &str) -> Option<(u64, u64, u64)> {
    let token = raw
        .split_whitespace()
        .find(|t| t.chars().next().is_some_and(|c| c.is_ascii_digit()))?;
    let mut it = token.split(['.', '-', '+']).map(|p| p.parse::<u64>().ok());
    Some((
        it.next()??,
        it.next().flatten().unwrap_or(0),
        it.next().flatten().unwrap_or(0),
    ))
}

fn version_ok(model: &Value, adapter: &str, cli_version: Option<&str>) -> bool {
    let Some(have) = cli_version.and_then(parse_version) else {
        return true;
    };
    let Some(min) = model
        .pointer(&format!("/adapter/{adapter}/minVersion"))
        .and_then(Value::as_str)
    else {
        return true;
    };
    parse_version(min).is_none_or(|need| have >= need)
}

fn claude_profile<'a>(m: &'a Value, model: &Value) -> Option<&'a Value> {
    let name = str_of(model, "profile")?;
    m.pointer(&format!("/providers/claudeAgent/profiles/{name}"))
}

/// Effort select of a profile: (levels Fondation sends, default level).
fn profile_efforts(profile: Option<&Value>) -> (Vec<String>, Option<String>) {
    let Some(desc) = profile
        .and_then(|p| p.pointer("/capabilities/optionDescriptors"))
        .and_then(Value::as_array)
        .and_then(|a| a.iter().find(|d| str_of(d, "id") == Some("effort")))
    else {
        return (Vec::new(), None);
    };
    let opts = desc
        .get("options")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    let levels: Vec<String> = opts
        .iter()
        .filter_map(|o| str_of(o, "id"))
        .filter(|id| EFFORT_ORDER.contains(id))
        .map(String::from)
        .collect();
    let default = opts
        .iter()
        .find(|o| o.get("isDefault").and_then(Value::as_bool) == Some(true))
        .and_then(|o| str_of(o, "id"))
        .filter(|id| EFFORT_ORDER.contains(id))
        .map(String::from);
    (levels, default)
}

fn profile_has(profile: Option<&Value>, option: &str) -> bool {
    profile
        .and_then(|p| p.pointer("/capabilities/optionDescriptors"))
        .and_then(Value::as_array)
        .is_some_and(|a| a.iter().any(|d| str_of(d, "id") == Some(option)))
}

fn profile_context(profile: Option<&Value>) -> u32 {
    let a = profile.and_then(|p| p.pointer("/adapter/claudeCode"));
    if let Some(n) = a
        .and_then(|a| a.get("fixedContextWindowTokens"))
        .and_then(Value::as_u64)
    {
        return n as u32;
    }
    // Selectable context window: the descriptor's default choice, else the largest.
    let windows = a
        .and_then(|a| a.get("contextWindowTokens"))
        .and_then(Value::as_object);
    windows
        .and_then(|w| w.values().filter_map(Value::as_u64).max())
        .unwrap_or(200_000) as u32
}

/// Current Claude models of the manifest that the installed CLI can run, in manifest order.
pub fn claude_models(cli_version: Option<&str>) -> Vec<ModelDescriptor> {
    let m = current();
    models_of(&m, "claudeAgent")
        .into_iter()
        .filter(|x| str_of(x, "status") == Some("current"))
        .filter(|x| version_ok(x, "claudeCode", cli_version))
        .filter_map(|x| {
            let id = str_of(x, "slug")?.to_string();
            let profile = claude_profile(&m, x);
            let (efforts, default_effort) = profile_efforts(profile);
            Some(ModelDescriptor {
                label: str_of(x, "name")
                    .map(String::from)
                    .unwrap_or_else(|| id.clone()),
                context_window: profile_context(profile),
                supports_reasoning: true,
                supports_fast_mode: profile_has(profile, "fastMode"),
                efforts,
                default_effort,
                id,
                ..Default::default()
            })
        })
        .collect()
}

/// Model slug for what a picker or an old thread sent: the slug itself, an alias (`opus`,
/// `opus-5.5`), or the display name (`Claude Opus 5.5`). An unknown id is returned as is (custom
/// model, or a newer CLI model the manifest does not list yet). A `[1m]` suffix is kept.
pub fn canonical_claude_model(raw: &str) -> String {
    let trimmed = raw.trim();
    let (base, suffix) = match trimmed.find('[') {
        Some(i) => (&trimmed[..i], &trimmed[i..]),
        None => (trimmed, ""),
    };
    let m = current();
    let lower = base.to_ascii_lowercase();
    for x in models_of(&m, "claudeAgent") {
        let Some(slug) = str_of(x, "slug") else {
            continue;
        };
        let aliases = x
            .get("aliases")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .filter_map(Value::as_str);
        let name = str_of(x, "name").map(str::to_ascii_lowercase);
        if slug == base
            || aliases.clone().any(|a| a.eq_ignore_ascii_case(base))
            || name.as_deref() == Some(lower.as_str())
        {
            return format!("{slug}{suffix}");
        }
    }
    trimmed.to_string()
}

/// Highest level of `supported` at or below `wanted` (the app shows only supported levels; an old
/// composer value such as `xhigh` on Opus 4.6 goes down to `high`).
pub fn clamp_effort(wanted: &str, supported: &[String]) -> Option<String> {
    if supported.iter().any(|s| s == wanted) {
        return Some(wanted.to_string());
    }
    let rank = EFFORT_ORDER.iter().position(|e| *e == wanted)?;
    EFFORT_ORDER[..rank]
        .iter()
        .rev()
        .find(|e| supported.iter().any(|s| s == *e))
        .map(|e| e.to_string())
}

/// `--effort` value for a Claude model: the profile `effortMap` first (Sonnet 4.6 `max` -> `high`;
/// a `null` target means the level is not sent), then the profile levels. Unknown model: as is.
pub fn claude_effort(model: Option<&str>, effort: &str) -> Option<String> {
    if !EFFORT_ORDER.contains(&effort) {
        return None;
    }
    let m = current();
    let Some(model) = model else {
        return Some(effort.to_string());
    };
    let slug = canonical_claude_model(model);
    let slug = slug.split('[').next().unwrap_or(&slug);
    let Some(x) = models_of(&m, "claudeAgent")
        .into_iter()
        .find(|x| str_of(x, "slug") == Some(slug))
    else {
        return Some(effort.to_string());
    };
    let profile = claude_profile(&m, x);
    if let Some(mapped) =
        profile.and_then(|p| p.pointer(&format!("/adapter/claudeCode/effortMap/{effort}")))
    {
        return mapped.as_str().map(String::from);
    }
    let (levels, _) = profile_efforts(profile);
    if levels.is_empty() {
        // Haiku 4.5: Thinking only, no effort flag.
        return None;
    }
    clamp_effort(effort, &levels)
}

/// Codex models from the manifest (status current), for when `codex debug models` is unavailable.
pub fn codex_manifest_models() -> Vec<ModelDescriptor> {
    let m = current();
    models_of(&m, "codex")
        .into_iter()
        .filter(|x| str_of(x, "status") == Some("current"))
        .filter_map(|x| {
            let id = str_of(x, "slug")?.to_string();
            Some(ModelDescriptor {
                label: str_of(x, "name")
                    .map(String::from)
                    .unwrap_or_else(|| id.clone()),
                context_window: 272_000,
                supports_reasoning: true,
                supports_fast_mode: true,
                efforts: EFFORT_ORDER.iter().map(|e| e.to_string()).collect(),
                id,
                ..Default::default()
            })
        })
        .collect()
}

/// Status (`current`, `legacy`) the manifest gives a Codex slug.
fn codex_status(slug: &str) -> Option<String> {
    let m = current();
    models_of(&m, "codex")
        .into_iter()
        .find(|x| str_of(x, "slug") == Some(slug))
        .and_then(|x| str_of(x, "status"))
        .map(String::from)
}

fn codex_manifest_name(slug: &str) -> Option<String> {
    let m = current();
    models_of(&m, "codex")
        .into_iter()
        .find(|x| str_of(x, "slug") == Some(slug))
        .and_then(|x| str_of(x, "name"))
        .map(String::from)
}

/// Models of `codex debug models` (the catalog `codex app-server` serves to `model/list`): the
/// picker ones (`visibility: "list"`), in catalog priority order, without what the manifest marks
/// `legacy`. Names come from the manifest when it knows the slug ("GPT-6.3 Astra").
pub fn parse_codex_catalog(json: &str) -> Vec<ModelDescriptor> {
    let Ok(v) = serde_json::from_str::<Value>(json) else {
        return Vec::new();
    };
    let Some(list) = v.get("models").and_then(Value::as_array) else {
        return Vec::new();
    };
    let mut rows: Vec<(i64, ModelDescriptor)> = list
        .iter()
        .filter(|x| str_of(x, "visibility").unwrap_or("list") == "list")
        .filter_map(|x| {
            let id = str_of(x, "slug")?.to_string();
            if codex_status(&id).as_deref() == Some("legacy") {
                return None;
            }
            let efforts: Vec<String> = x
                .get("supported_reasoning_levels")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter_map(|l| str_of(l, "effort"))
                .filter(|e| EFFORT_ORDER.contains(e))
                .map(String::from)
                .collect();
            let fast = x
                .get("service_tiers")
                .and_then(Value::as_array)
                .is_some_and(|a| !a.is_empty())
                || x.get("additional_speed_tiers")
                    .and_then(Value::as_array)
                    .is_some_and(|a| a.iter().any(|t| t.as_str() == Some("fast")));
            let label = codex_manifest_name(&id)
                .or_else(|| str_of(x, "display_name").map(String::from))
                .unwrap_or_else(|| id.clone());
            let priority = x
                .get("priority")
                .and_then(Value::as_i64)
                .unwrap_or(i64::MAX);
            Some((
                priority,
                ModelDescriptor {
                    label,
                    context_window: x
                        .get("context_window")
                        .and_then(Value::as_u64)
                        .unwrap_or(272_000) as u32,
                    supports_reasoning: !efforts.is_empty(),
                    supports_fast_mode: fast,
                    default_effort: str_of(x, "default_reasoning_level")
                        .filter(|e| EFFORT_ORDER.contains(e))
                        .map(String::from),
                    efforts,
                    id,
                    ..Default::default()
                },
            ))
        })
        .collect();
    rows.sort_by_key(|(p, _)| *p);
    rows.into_iter().map(|(_, d)| d).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bundled_manifest_lists_the_current_claude_models() {
        let ids: Vec<_> = claude_models(Some("2.1.346 (Claude Code)"))
            .into_iter()
            .map(|m| m.id)
            .collect();
        for want in [
            "claude-opus-5-5",
            "claude-sonnet-5-5",
            "claude-fable-5-2",
            "claude-haiku-5-5",
        ] {
            assert!(ids.contains(&want.to_string()), "{ids:?}");
        }
        assert!(
            !ids.iter().any(|i| i.contains("-4-")),
            "no 4.x model by default: {ids:?}"
        );
        assert_eq!(
            default_model("claudeAgent").as_deref(),
            Some("claude-opus-5-5")
        );
    }

    #[test]
    fn old_cli_hides_models_it_cannot_run() {
        // Fable 5.2 needs Claude Code 2.1.321.
        let ids: Vec<_> = claude_models(Some("2.1.300"))
            .into_iter()
            .map(|m| m.id)
            .collect();
        assert!(!ids.contains(&"claude-fable-5-2".to_string()), "{ids:?}");
        assert!(ids.contains(&"claude-opus-5-5".to_string()));
    }

    #[test]
    fn profiles_give_effort_defaults_and_fast_mode() {
        let all = claude_models(None);
        let get = |id: &str| all.iter().find(|m| m.id == id).unwrap().clone();
        let opus = get("claude-opus-5-5");
        assert_eq!(opus.label, "Claude Opus 5.5");
        assert!(opus.supports_fast_mode);
        assert_eq!(opus.efforts, vec!["low", "medium", "high", "xhigh", "max"]);
        assert_eq!(opus.default_effort.as_deref(), Some("medium"));
        assert_eq!(opus.context_window, 1_000_000);
        let sonnet = get("claude-sonnet-5-5");
        assert!(!sonnet.supports_fast_mode);
        assert_eq!(sonnet.default_effort.as_deref(), Some("high"));
        assert!(get("claude-fable-5-2").supports_fast_mode);
        assert!(!get("claude-haiku-5-5").supports_fast_mode);
    }

    #[test]
    fn aliases_and_display_names_become_slugs() {
        assert_eq!(canonical_claude_model("Claude Opus 5.5"), "claude-opus-5-5");
        assert_eq!(canonical_claude_model("opus"), "claude-opus-5-5");
        assert_eq!(canonical_claude_model("sonnet-5.5"), "claude-sonnet-5-5");
        assert_eq!(
            canonical_claude_model("claude-fable-5-2"),
            "claude-fable-5-2"
        );
        assert_eq!(
            canonical_claude_model("claude-opus-4.6[1m]"),
            "claude-opus-4-6[1m]"
        );
        assert_eq!(canonical_claude_model("my-custom-model"), "my-custom-model");
    }

    #[test]
    fn effort_follows_each_profile() {
        assert_eq!(
            claude_effort(Some("claude-opus-5-5"), "max").as_deref(),
            Some("max")
        );
        assert_eq!(
            claude_effort(Some("claude-sonnet-4-6"), "max").as_deref(),
            Some("high")
        );
        assert_eq!(
            claude_effort(Some("claude-opus-4-6"), "xhigh").as_deref(),
            Some("high")
        );
        assert_eq!(claude_effort(Some("claude-haiku-4-5"), "high"), None);
        assert_eq!(
            claude_effort(Some("unknown-model"), "xhigh").as_deref(),
            Some("xhigh")
        );
        assert_eq!(claude_effort(None, "bogus"), None);
    }

    #[test]
    fn codex_catalog_keeps_picker_models_and_their_efforts() {
        let json = r#"{"models":[
          {"slug":"gpt-6-luna","display_name":"GPT-6-Luna","visibility":"list","priority":8,"default_reasoning_level":"medium",
           "supported_reasoning_levels":[{"effort":"low"},{"effort":"medium"},{"effort":"high"},{"effort":"xhigh"},{"effort":"max"}],"service_tiers":[{"id":"priority"}],"context_window":272000},
          {"slug":"gpt-6.3-astra","display_name":"GPT-6.3-Astra","visibility":"list","priority":1,"default_reasoning_level":"low",
           "supported_reasoning_levels":[{"effort":"low"},{"effort":"max"},{"effort":"ultra"},{"effort":"persistent"}],"additional_speed_tiers":["fast"]},
          {"slug":"gpt-daybreak-red-latest","visibility":"hide","priority":2},
          {"slug":"gpt-5.5","display_name":"GPT-5.5","visibility":"list","priority":20}
        ]}"#;
        let ms = parse_codex_catalog(json);
        let ids: Vec<_> = ms.iter().map(|m| m.id.as_str()).collect();
        assert_eq!(
            ids,
            vec!["gpt-6.3-astra", "gpt-6-luna"],
            "hidden and legacy dropped, priority order"
        );
        assert_eq!(ms[0].label, "GPT-6.3 Astra");
        assert_eq!(ms[0].efforts, vec!["low", "max"]);
        assert_eq!(ms[0].default_effort.as_deref(), Some("low"));
        assert!(ms[0].supports_fast_mode && ms[1].supports_fast_mode);
        assert_eq!(default_model("codex").as_deref(), Some("gpt-6.3-astra"));
    }

    #[test]
    fn clamp_goes_down_to_a_supported_level() {
        let s = |v: &[&str]| v.iter().map(|x| x.to_string()).collect::<Vec<_>>();
        assert_eq!(
            clamp_effort("max", &s(&["low", "medium", "high", "xhigh"])).as_deref(),
            Some("xhigh")
        );
        assert_eq!(
            clamp_effort("medium", &s(&["low", "medium"])).as_deref(),
            Some("medium")
        );
        assert_eq!(clamp_effort("low", &s(&["high"])), None);
    }

    #[test]
    fn older_manifest_never_replaces_a_newer_one() {
        let mut old = current().as_ref().clone();
        old["updatedAt"] = Value::String("2020-01-01T00:00:00Z".into());
        assert!(!install(old));
        assert!(!install(serde_json::json!({"version": 1})));
    }

    #[test]
    fn versions_parse_from_cli_output() {
        assert_eq!(parse_version("2.1.346 (Claude Code)"), Some((2, 1, 346)));
        assert_eq!(parse_version("codex-cli 0.177.4"), Some((0, 177, 4)));
    }
}
