//! Claude accounts: one-time seed of the instances another desktop agent app already lists, and
//! the rules applied when an instance is saved.
//!
//! Each Claude account is a `claude` provider instance whose `CLAUDE_CONFIG_DIR=<folder>` argument
//! is the folder (`homePath` in imported settings). Its name, color, badge label and typography live
//! in `ProviderInstanceConfig.appearance`. The seed runs once (kv flag), so an account the user
//! deletes is not created again.

use std::path::{Path, PathBuf};

use fondation_protocol::{ProviderAppearance, ProviderInstanceConfig};
use fondation_store::FondationStore;
use serde_json::Value;

const SEED_FLAG: &str = "provider_seed.claude_accounts.v1";

fn expand(raw: &str, home: &Path) -> PathBuf {
    let raw = raw.trim().trim_end_matches('/');
    if raw == "~" || raw.is_empty() {
        return home.to_path_buf();
    }
    // `~/x`, also `~\x` on Windows.
    match fondation_platform::paths::strip_home_prefix(raw) {
        Some(rest) => home.join(rest),
        None => PathBuf::from(raw),
    }
}

/// Folder a Claude instance uses (`~/.claude` without `CLAUDE_CONFIG_DIR`).
pub fn claude_dir(cfg: &ProviderInstanceConfig, home: &Path) -> PathBuf {
    match cfg
        .args
        .iter()
        .find_map(|a| a.strip_prefix("CLAUDE_CONFIG_DIR="))
        .filter(|d| !d.trim().is_empty())
    {
        Some(d) => expand(d, home),
        None => home.join(".claude"),
    }
}

/// `claudeAgent_claude_work` gives `claude-work`, `claudeAgent_team` gives `claude-team`.
pub(crate) fn instance_id_for_source(source_id: &str) -> String {
    if source_id == "claudeAgent" {
        return "claude-default".into();
    }
    let rest = source_id
        .strip_prefix("claudeAgent")
        .unwrap_or(source_id)
        .trim_matches(|c| c == '_' || c == '-');
    let slug: String = rest
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() {
                c.to_ascii_lowercase()
            } else {
                '-'
            }
        })
        .collect();
    let slug = slug.trim_matches('-').to_string();
    if slug.is_empty() {
        "claude-account".into()
    } else if slug.starts_with("claude") {
        slug
    } else {
        format!("claude-{slug}")
    }
}

fn claude_config(
    id: String,
    label: &str,
    home_path: Option<&str>,
    accent: Option<&str>,
) -> ProviderInstanceConfig {
    let args = home_path
        .map(str::trim)
        .filter(|h| !h.is_empty() && *h != "~/.claude")
        .map(|h| vec![format!("CLAUDE_CONFIG_DIR={h}")])
        .unwrap_or_default();
    ProviderInstanceConfig {
        instance_id: id,
        label: label.to_string(),
        driver_kind: "claude".into(),
        binary_path: None,
        args,
        default_model: None,
        enabled: true,
        appearance: ProviderAppearance {
            accent_color: accent.map(String::from),
            ..Default::default()
        }
        .normalized(),
    }
}

/// Instances to create: the Claude accounts of the imported settings when present, else "Claude" on `~/.claude`
/// plus one account per extra Claude Code folder (`~/.claude-work` gives "Claude Work").
pub fn seed_candidates(
    home: &Path,
    source_settings: Option<&Value>,
) -> Vec<ProviderInstanceConfig> {
    let mut out = Vec::new();
    if let Some(instances) = source_settings
        .and_then(|s| s.get("providerInstances"))
        .and_then(Value::as_object)
    {
        let mut ids: Vec<&String> = instances.keys().collect();
        ids.sort_by_key(|k| (k.as_str() != "claudeAgent", k.to_string()));
        for id in ids {
            let inst = &instances[id];
            if inst.get("driver").and_then(Value::as_str) != Some("claudeAgent")
                || inst.get("enabled").and_then(Value::as_bool) == Some(false)
            {
                continue;
            }
            let home_path = inst
                .get("config")
                .and_then(|c| c.get("homePath"))
                .and_then(Value::as_str);
            if id != "claudeAgent" && home_path.is_none_or(|h| h.trim().is_empty()) {
                continue;
            }
            let label = inst
                .get("displayName")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("Claude");
            let accent = inst.get("accentColor").and_then(Value::as_str);
            out.push(claude_config(
                instance_id_for_source(id),
                label,
                home_path,
                accent,
            ));
        }
    }
    if out.is_empty() {
        out.push(claude_config("claude-default".into(), "Claude", None, None));
        for (suffix, label) in extra_claude_dirs(home) {
            out.push(claude_config(
                format!("claude-{suffix}"),
                &label,
                Some(&format!("~/.claude-{suffix}")),
                None,
            ));
        }
    }
    out
}

/// Most extra Claude folders the seed picks up, so a crowded home stays readable.
const MAX_EXTRA_DIRS: usize = 8;

/// Extra Claude Code folders in the home: `~/.claude-<name>` that holds a `.claude.json`, the file
/// Claude Code writes in its config folder. Other tools' `~/.claude-*` folders have none and are
/// skipped. Returns the lowercase name and its label (`~/.claude-work` gives `work`, "Claude Work"),
/// sorted by name.
fn extra_claude_dirs(home: &Path) -> Vec<(String, String)> {
    let Ok(entries) = std::fs::read_dir(home) else {
        return Vec::new();
    };
    let mut out: Vec<(String, String)> = entries
        .filter_map(Result::ok)
        .filter_map(|e| {
            let name = e.file_name().into_string().ok()?;
            let suffix = name.strip_prefix(".claude-")?;
            let valid = !suffix.is_empty()
                && suffix.len() <= 48
                && suffix
                    .chars()
                    .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-' || c == '_')
                && suffix != "default";
            if !valid || !e.path().join(".claude.json").is_file() {
                return None;
            }
            Some((suffix.to_string(), format!("Claude {}", label_for(suffix))))
        })
        .collect();
    out.sort();
    out.truncate(MAX_EXTRA_DIRS);
    out
}

/// `work` gives "Work", `team-b` gives "Team B".
fn label_for(suffix: &str) -> String {
    suffix
        .split(['-', '_'])
        .filter(|w| !w.is_empty())
        .map(|w| {
            let mut c = w.chars();
            c.next()
                .map(|f| f.to_ascii_uppercase().to_string() + c.as_str())
                .unwrap_or_default()
        })
        .collect::<Vec<_>>()
        .join(" ")
}

/// Creates the missing Claude accounts once. An account already saved under the same id or on
/// the same folder is left alone. Returns the instances created.
pub fn seed_claude_accounts(store: &FondationStore, home: &Path, now_ms: i64) -> Vec<String> {
    if !matches!(store.get_kv(SEED_FLAG), Ok(None)) {
        return Vec::new();
    }
    let source = crate::settings_import::read_legacy_settings(home);
    let existing = store.list_provider_configs().unwrap_or_default();
    let mut created = Vec::new();
    for cand in seed_candidates(home, source.as_ref()) {
        let dir = claude_dir(&cand, home);
        let taken = existing.iter().any(|c| {
            c.instance_id == cand.instance_id
                || (c.driver_kind == "claude" && claude_dir(c, home) == dir)
        });
        if taken {
            continue;
        }
        if store.upsert_provider_config(&cand, now_ms).is_ok() {
            created.push(cand.instance_id.clone());
        }
    }
    let _ = store.put_kv(
        SEED_FLAG,
        &serde_json::json!({ "created": created }),
        now_ms,
    );
    created
}

/// Rules applied to an instance before it is saved: trimmed name, valid color, badge and
/// typography, and a clean `CLAUDE_CONFIG_DIR` argument for Claude accounts.
pub fn sanitize_config(mut cfg: ProviderInstanceConfig) -> Result<ProviderInstanceConfig, String> {
    cfg.instance_id = cfg.instance_id.trim().to_string();
    if cfg.instance_id.is_empty()
        || cfg.instance_id.len() > 64
        || !cfg
            .instance_id
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
    {
        return Err("instance_id: letters, digits, '-' or '_' (64 max)".into());
    }
    cfg.label = cfg.label.trim().chars().take(64).collect();
    cfg.appearance = cfg.appearance.normalized();
    if cfg.driver_kind == "claude" {
        let mut dir: Option<String> = None;
        cfg.args
            .retain(|a| match a.strip_prefix("CLAUDE_CONFIG_DIR=") {
                Some(d) => {
                    let d = d.trim().trim_end_matches('/');
                    if !d.is_empty() && d != "~/.claude" && d != "~" {
                        dir = Some(d.to_string());
                    }
                    false
                }
                None => true,
            });
        if let Some(d) = dir {
            cfg.args.insert(0, format!("CLAUDE_CONFIG_DIR={d}"));
        }
    }
    Ok(cfg)
}

/// Saves a provider instance (`POST /api/providers`, and the accounts API): a new one goes to
/// the top of the list, an enabled one is registered at once. Answers the saved instance id.
pub(crate) async fn save_provider_config(
    rt: &crate::FondationRuntime,
    cfg: ProviderInstanceConfig,
) -> Result<String, (axum::http::StatusCode, String)> {
    use axum::http::StatusCode;
    let cfg = sanitize_config(cfg).map_err(|e| (StatusCode::BAD_REQUEST, e))?;
    let is_new = rt
        .store
        .list_provider_configs()
        .map(|l| !l.iter().any(|c| c.instance_id == cfg.instance_id))
        .unwrap_or(false);
    if is_new {
        // A provider just added goes to the top of the list (and of the model picker).
        let mut shown = rt.providers.list_statuses().await;
        crate::provider_order::apply(&rt.store, &mut shown);
        let current: Vec<String> = shown.into_iter().map(|p| p.instance_id).collect();
        crate::provider_order::put_first(&rt.store, &cfg.instance_id, &current, crate::now_ms());
    }
    rt.store
        .upsert_provider_config(&cfg, crate::now_ms())
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    if cfg.enabled {
        rt.providers.register_from_config(&cfg);
    } else {
        rt.providers.remove(&cfg.instance_id);
    }
    Ok(cfg.instance_id)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(windows)]
    #[test]
    fn claude_config_dir_takes_a_windows_home_prefix() {
        let home = Path::new(r"C:\Users\Jean");
        assert_eq!(expand(r"~\.claude-work", home), home.join(".claude-work"));
    }
    use serde_json::json;

    #[test]
    fn source_claude_accounts_become_instances() {
        let home = PathBuf::from("/nonexistent-home");
        let source = json!({"providerInstances": {
            "claudeAgent": {"driver": "claudeAgent", "displayName": "Claude"},
            "claudeAgent_claude_work": {"driver": "claudeAgent", "displayName": "Claude Work",
                "accentColor": "#05980c", "enabled": true, "config": {"homePath": "~/.claude-work"}},
            "codex": {"driver": "codex"},
            "claudeAgent_off": {"driver": "claudeAgent", "enabled": false, "config": {"homePath": "~/.x"}}
        }});
        let c = seed_candidates(&home, Some(&source));
        assert_eq!(c.len(), 2);
        assert_eq!(c[0].instance_id, "claude-default");
        assert_eq!(c[0].label, "Claude");
        assert!(c[0].args.is_empty());
        assert_eq!(c[0].appearance.accent_color, None);
        assert_eq!(c[1].instance_id, "claude-work");
        assert_eq!(c[1].label, "Claude Work");
        assert_eq!(
            c[1].args,
            vec!["CLAUDE_CONFIG_DIR=~/.claude-work".to_string()]
        );
        assert_eq!(c[1].appearance.accent_color.as_deref(), Some("#05980c"));
    }

    #[test]
    fn seed_runs_once_and_skips_taken_folders() {
        let dir = std::env::temp_dir().join(format!("fondation-seed-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(dir.join("home/.claude-work")).unwrap();
        std::fs::write(dir.join("home/.claude-work/.claude.json"), "{}").unwrap();
        let store = FondationStore::open(&dir.join("data")).unwrap();
        // Already an account on ~/.claude-work under another id.
        let mine = claude_config("claude-mine".into(), "Mine", Some("~/.claude-work/"), None);
        store.upsert_provider_config(&mine, 1).unwrap();
        let created = seed_claude_accounts(&store, &dir.join("home"), 2);
        assert_eq!(created, vec!["claude-default".to_string()]);
        store.delete_provider_config("claude-default").unwrap();
        assert!(seed_claude_accounts(&store, &dir.join("home"), 3).is_empty());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn extra_claude_code_folders_are_detected_by_their_config_file() {
        let dir = std::env::temp_dir().join(format!("fondation-extra-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        for (name, claude_code) in [
            (".claude-personal", true),
            (".claude-team-b", true),
            (".claude-some-tool", false),
            (".claude-Upper", true),
            (".claude-default", true),
        ] {
            std::fs::create_dir_all(dir.join(name)).unwrap();
            if claude_code {
                std::fs::write(dir.join(name).join(".claude.json"), "{}").unwrap();
            }
        }
        let c = seed_candidates(&dir, None);
        let got: Vec<(&str, &str, Vec<String>)> = c
            .iter()
            .map(|c| (c.instance_id.as_str(), c.label.as_str(), c.args.clone()))
            .collect();
        assert_eq!(
            got,
            vec![
                ("claude-default", "Claude", vec![]),
                (
                    "claude-personal",
                    "Claude Personal",
                    vec!["CLAUDE_CONFIG_DIR=~/.claude-personal".to_string()]
                ),
                (
                    "claude-team-b",
                    "Claude Team B",
                    vec!["CLAUDE_CONFIG_DIR=~/.claude-team-b".to_string()]
                ),
            ]
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn sanitize_keeps_one_config_dir() {
        let mut cfg = claude_config("claude-pro".into(), "  Pro  ", None, None);
        cfg.args = vec![
            "--x".into(),
            "CLAUDE_CONFIG_DIR=~/.claude-pro/".into(),
            "CLAUDE_CONFIG_DIR=".into(),
        ];
        cfg.appearance.accent_color = Some("nope".into());
        cfg.appearance.font_weight = Some("Bold".into());
        let s = sanitize_config(cfg).unwrap();
        assert_eq!(s.label, "Pro");
        assert_eq!(
            s.args,
            vec![
                "CLAUDE_CONFIG_DIR=~/.claude-pro".to_string(),
                "--x".to_string()
            ]
        );
        assert_eq!(s.appearance.accent_color, None);
        assert_eq!(s.appearance.font_weight.as_deref(), Some("bold"));
        assert!(sanitize_config(claude_config("bad id".into(), "x", None, None)).is_err());
    }
}
