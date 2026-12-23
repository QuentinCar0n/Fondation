//! Which Codex accounts the limits report reads: the default one, every enabled Codex
//! instance with its own `CODEX_HOME` (accounts made in Fondation), then the profiles of
//! `~/.fondation/codex-accounts.json` not already listed.

use std::path::{Path, PathBuf};

use fondation_protocol::ProviderInstanceConfig;
use fondation_providers::codex_home_from_args;
use serde::Deserialize;

#[derive(Debug, Clone, Deserialize)]
struct CodexProfile {
    key: String,
    #[serde(default)]
    label: Option<String>,
    codex_home: PathBuf,
}

/// Other Codex profiles (one `CODEX_HOME` per ChatGPT account) listed in
/// `~/.fondation/codex-accounts.json`: `[{ "key": "codex-work", "label": "Work", "codex_home": "/path" }]`.
/// `(key, label, codex_home)` of each profile.
pub(crate) fn read_codex_profiles(home: &Path) -> Vec<(String, String, PathBuf)> {
    std::fs::read_to_string(home.join(".fondation").join("codex-accounts.json"))
        .ok()
        .and_then(|t| serde_json::from_str::<Vec<CodexProfile>>(&t).ok())
        .unwrap_or_default()
        .into_iter()
        .map(|p| {
            let label = p.label.unwrap_or_else(|| p.key.clone());
            (p.key, label, p.codex_home)
        })
        .collect()
}

/// `(key, label, codex_home)` of each Codex card. An instance's card is keyed by its instance
/// id, so its appearance and its account row find it.
pub(crate) fn codex_targets(
    configs: &[ProviderInstanceConfig],
    profiles: Vec<(String, String, PathBuf)>,
) -> Vec<(String, String, Option<PathBuf>)> {
    let mut out: Vec<(String, String, Option<PathBuf>)> =
        vec![("codex".into(), "Codex".into(), None)];
    for cfg in configs
        .iter()
        .filter(|c| c.enabled && c.driver_kind == "codex")
    {
        let Some(dir) = codex_home_from_args(&cfg.args) else {
            continue;
        };
        if out.iter().any(|(k, ..)| *k == cfg.instance_id) {
            continue;
        }
        let label = Some(cfg.label.trim())
            .filter(|l| !l.is_empty())
            .unwrap_or(&cfg.instance_id)
            .to_string();
        out.push((cfg.instance_id.clone(), label, Some(dir)));
    }
    for (key, label, dir) in profiles {
        let listed = out
            .iter()
            .any(|(k, _, d)| *k == key || d.as_deref() == Some(dir.as_path()));
        if !listed {
            out.push((key, label, Some(dir)));
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Codex installed by npm (`codex.cmd` on Windows) answers, also after a line that is not
    /// UTF-8.
    #[tokio::test]
    async fn an_npm_installed_codex_reports_its_limits() {
        use fondation_providers::agent_process::test_support::{Launcher, install_script_fake_as};
        let dir = tempfile::tempdir().unwrap();
        let bin = dir.path().join("codex");
        std::fs::write(
            &bin,
            r#"#!/usr/bin/env python3
import json, sys
assert sys.argv[1:] == ["app-server"]
sys.stdout.buffer.write(b"d\xe9marrage\n"); sys.stdout.flush()
for line in sys.stdin:
    m = json.loads(line)
    if "id" in m:
        r = {"account": {"type": "chatgpt"}} if m["method"] == "account/read" else {"ok": m["method"]}
        print(json.dumps({"id": m["id"], "result": r})); sys.stdout.flush()
"#,
        )
        .unwrap();
        install_script_fake_as(&bin, Launcher::NpmShim);
        let bin = fondation_providers::resolve_binary(&bin.display().to_string()).expect("found");
        let (_, limits) = crate::usage_limits::codex_session(&bin, None)
            .await
            .unwrap();
        assert_eq!(limits.unwrap()["ok"], "account/rateLimits/read");
    }

    fn codex_cfg(id: &str, label: &str, home: Option<&str>) -> ProviderInstanceConfig {
        ProviderInstanceConfig {
            instance_id: id.into(),
            label: label.into(),
            driver_kind: "codex".into(),
            binary_path: None,
            args: home
                .map(|h| vec![format!("CODEX_HOME={h}")])
                .unwrap_or_default(),
            default_model: None,
            enabled: true,
            appearance: Default::default(),
        }
    }

    #[test]
    fn codex_instances_with_a_home_get_their_own_card_once() {
        let cfgs = vec![
            codex_cfg("acc_w", "Work", Some("/x/acc_w")),
            codex_cfg("codex-default", "Codex", None),
        ];
        let t = codex_targets(
            &cfgs,
            vec![("codex-work".into(), "W".into(), "/x/acc_w".into())],
        );
        assert_eq!(
            t.iter().map(|x| x.0.as_str()).collect::<Vec<_>>(),
            vec!["codex", "acc_w"]
        );
        assert_eq!(t[1].1, "Work");
        assert_eq!(t[1].2.as_deref(), Some(Path::new("/x/acc_w")));
    }

    #[test]
    fn other_profiles_stay_listed() {
        let t = codex_targets(&[], vec![("codex-p".into(), "P".into(), "/p".into())]);
        assert_eq!(
            t.iter().map(|x| x.0.as_str()).collect::<Vec<_>>(),
            vec!["codex", "codex-p"]
        );
    }
}
