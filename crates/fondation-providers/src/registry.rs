//! Provider registry: the configured instances, their adapters and status.

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::Arc;

use fondation_protocol::{ProviderAppearance, ProviderInstanceConfig, ProviderInstanceStatus};
use parking_lot::RwLock;

use super::*;

/// Curated ACP Registry entries (matching T3 Code's built-in ACP ecosystem).
pub fn default_acp_registry() -> Vec<ProviderInstanceConfig> {
    vec![
        ProviderInstanceConfig {
            instance_id: "opencode-acp".into(),
            label: "OpenCode (ACP)".into(),
            driver_kind: "acp".into(),
            binary_path: Some("opencode".into()),
            args: vec!["acp".into()],
            default_model: None,
            enabled: true,
            appearance: Default::default(),
        },
        ProviderInstanceConfig {
            instance_id: "gemini-acp".into(),
            label: "Gemini CLI (ACP)".into(),
            driver_kind: "acp".into(),
            binary_path: Some("gemini".into()),
            args: vec!["--acp".into()],
            default_model: None,
            enabled: true,
            appearance: Default::default(),
        },
        ProviderInstanceConfig {
            instance_id: "kiro-acp".into(),
            label: "Kiro (ACP)".into(),
            driver_kind: "acp".into(),
            binary_path: Some("kiro-cli".into()),
            args: vec!["acp".into()],
            default_model: None,
            enabled: false,
            appearance: Default::default(),
        },
    ]
}

/// Dynamic registry routing strictly by `ProviderInstanceId` (never by driver kind).
#[derive(Default)]
pub struct ProviderRegistry {
    instances: RwLock<HashMap<String, Arc<dyn ProviderAdapter>>>,
    /// Saved display of each configured instance: label, color, badge, typography, config folder.
    display: RwLock<HashMap<String, InstanceDisplay>>,
}

#[derive(Debug, Clone, Default)]
pub(crate) struct InstanceDisplay {
    label: Option<String>,
    appearance: ProviderAppearance,
    config_dir: Option<String>,
    /// Driver kind of the saved config (`opencode` for a T3 native OpenCode instance, which
    /// Fondation runs over ACP like `opencode-acp`).
    config_driver: Option<String>,
}

impl ProviderRegistry {
    pub fn register(&self, adapter: Arc<dyn ProviderAdapter>) {
        self.instances
            .write()
            .insert(adapter.instance_id().to_string(), adapter);
    }

    pub fn register_from_config(&self, cfg: &ProviderInstanceConfig) {
        let key = if cfg.driver_kind == "codex" {
            "CODEX_HOME="
        } else {
            "CLAUDE_CONFIG_DIR="
        };
        let config_dir = cfg
            .args
            .iter()
            .find_map(|a| a.strip_prefix(key))
            .map(|d| d.trim().to_string())
            .filter(|d| !d.is_empty());
        self.display.write().insert(
            cfg.instance_id.clone(),
            InstanceDisplay {
                label: Some(cfg.label.trim().to_string()).filter(|l| !l.is_empty()),
                appearance: cfg.appearance.normalized(),
                config_dir: match cfg.driver_kind.as_str() {
                    "claude" => config_dir.or_else(|| Some("~/.claude".into())),
                    "codex" => config_dir.or_else(|| Some("~/.codex".into())),
                    _ => None,
                },
                config_driver: Some(cfg.driver_kind.clone()),
            },
        );
        let adapter: Arc<dyn ProviderAdapter> = match cfg.driver_kind.as_str() {
            "claude" => {
                let mut a = ClaudeCliAdapter::new(
                    cfg.instance_id.clone(),
                    cfg.binary_path.as_ref().map(PathBuf::from),
                )
                .with_config_dir_from_args(&cfg.args);
                if !cfg.label.trim().is_empty() {
                    a.label = cfg.label.trim().to_string();
                }
                if cfg.default_model.is_some() {
                    a.default_model = cfg.default_model.clone();
                }
                Arc::new(a)
            }
            "codex" => Arc::new(
                CodexAppServerAdapter::new(
                    cfg.instance_id.clone(),
                    cfg.binary_path.as_ref().map(PathBuf::from),
                )
                .with_home_from_args(&cfg.args),
            ),
            "replay" => Arc::new(ReplayAdapter::new(cfg.instance_id.clone())),
            "replay-alt" => Arc::new(ReplayAdapter::new_alt(cfg.instance_id.clone())),
            kind => {
                // A config without a binary runs its driver's CLI (`opencode acp`), never a
                // binary called `acp`.
                // Driver "acp" : the registry entry of the same id (`opencode-acp` runs `opencode acp`),
                // so a config saved without its binary (display name edited) keeps working.
                let defaults = acp_defaults(kind).or_else(|| {
                    acp_defaults(cfg.instance_id.split('-').next().unwrap_or_default())
                });
                let binary = cfg
                    .binary_path
                    .clone()
                    .map(|b| b.trim().to_string())
                    .filter(|b| !b.is_empty())
                    .or_else(|| defaults.map(|(b, _)| b.to_string()))
                    .unwrap_or_else(|| kind.to_string());
                let mut args = cfg.args.clone();
                if cfg
                    .binary_path
                    .as_deref()
                    .is_none_or(|b| b.trim().is_empty())
                    && let Some((_, default_args)) = defaults
                    && !args.iter().any(|a| default_args.contains(&a.as_str()))
                {
                    args.extend(default_args.iter().map(|a| a.to_string()));
                }
                Arc::new(AcpStdioAdapter::new(
                    cfg.instance_id.clone(),
                    cfg.label.clone(),
                    binary,
                    args,
                ))
            }
        };
        self.register(adapter);
    }

    pub fn remove(&self, instance_id: &str) {
        self.instances.write().remove(instance_id);
        self.display.write().remove(instance_id);
    }

    pub fn get(&self, instance_id: &str) -> Option<Arc<dyn ProviderAdapter>> {
        self.instances.read().get(instance_id).cloned()
    }

    /// Ids of the providers the apps may show; hidden adapters and merged duplicates are left out.
    pub fn list_ids(&self) -> Vec<String> {
        let map = self.instances.read();
        let mut keys: Vec<_> = map
            .iter()
            .filter(|(_, a)| !a.hidden())
            .map(|(k, _)| k.clone())
            .collect();
        keys.sort();
        let merged = self.merged_duplicates(&map);
        keys.retain(|k| !merged.contains(k));
        keys
    }

    /// Instances listed as one with another: a config with a T3 native driver kind (`opencode`,
    /// `gemini`, `kiro`) runs the same CLI over ACP as the registry instance of that product
    /// (`opencode-acp`), so the list shows the ACP one only. The merged id still routes its turns.
    fn merged_duplicates(
        &self,
        map: &HashMap<String, Arc<dyn ProviderAdapter>>,
    ) -> HashSet<String> {
        let display = self.display.read();
        let native = |id: &str| {
            display
                .get(id)
                .and_then(|d| d.config_driver.as_deref())
                .is_some_and(|k| acp_defaults(k).is_some())
        };
        let acp_brands: HashSet<String> = map
            .iter()
            .filter(|(id, a)| !a.hidden() && a.driver_kind() == "acp" && !native(id))
            .filter_map(|(_, a)| a.brand())
            .collect();
        map.iter()
            .filter(|(id, a)| native(id) && a.brand().is_some_and(|b| acp_brands.contains(&b)))
            .map(|(id, _)| id.clone())
            .collect()
    }

    /// Lists every visible provider's models again, past caches, all at once (Settings "Refresh
    /// models", app start), then returns the statuses.
    pub async fn refresh_models(&self) -> Vec<ProviderInstanceStatus> {
        let adapters: Vec<Arc<dyn ProviderAdapter>> = {
            let map = self.instances.read();
            let merged = self.merged_duplicates(&map);
            map.iter()
                .filter(|(id, a)| !a.hidden() && !merged.contains(*id))
                .map(|(_, a)| a.clone())
                .collect()
        };
        let mut set = tokio::task::JoinSet::new();
        for a in adapters {
            set.spawn(async move { a.refresh_models().await });
        }
        while set.join_next().await.is_some() {}
        self.list_statuses().await
    }

    pub async fn list_statuses(&self) -> Vec<ProviderInstanceStatus> {
        let adapters: Vec<Arc<dyn ProviderAdapter>> = {
            let map = self.instances.read();
            let merged = self.merged_duplicates(&map);
            let mut keys: Vec<_> = map
                .keys()
                .filter(|k| !merged.contains(*k))
                .cloned()
                .collect();
            keys.sort();
            keys.into_iter()
                .filter_map(|k| map.get(&k).cloned())
                .filter(|a| !a.hidden())
                .collect()
        };
        let mut out = Vec::with_capacity(adapters.len());
        for a in adapters {
            let (available, version) = a.health_check().await;
            let sharing = a.subscription_sharing();
            let source = a.model_source();
            let display = self
                .display
                .read()
                .get(a.instance_id())
                .cloned()
                .unwrap_or_else(|| InstanceDisplay {
                    config_dir: match a.driver_kind() {
                        "claude" => Some("~/.claude".to_string()),
                        "codex" => Some("~/.codex".to_string()),
                        _ => None,
                    },
                    ..Default::default()
                });
            let label = display
                .label
                .clone()
                .unwrap_or_else(|| a.label().to_string());
            let badge_text = display
                .appearance
                .badge_label
                .clone()
                .unwrap_or_else(|| fondation_protocol::provider_initials(&label));
            out.push(ProviderInstanceStatus {
                instance_id: a.instance_id().to_string(),
                label,
                driver_kind: a.driver_kind().to_string(),
                available,
                version,
                default_model: a.default_model(),
                models: a.models(),
                capabilities: a.capabilities(),
                auth_required: a.auth_required(),
                subscription_sharing: sharing.is_some(),
                auth_email: sharing.flatten(),
                appearance: display.appearance,
                badge_text: Some(badge_text),
                config_dir: display.config_dir,
                brand: a.brand(),
                binary: a.binary(),
                model_source: source.as_ref().map(|(s, _)| s.clone()),
                models_refreshed_at: source.and_then(|(_, at)| at),
            });
        }
        out
    }
}
