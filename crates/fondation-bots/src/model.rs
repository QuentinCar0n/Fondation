use crate::templates::BotTemplate;
use fondation_protocol::RuntimeMode;
use serde::{Deserialize, Serialize};

pub const DEFAULT_APPROVAL_TIMEOUT_SECS: u64 = 1800;
pub const AUTO_RESUME_IDLE_SECS: u64 = 120;
pub const DEFAULT_MAX_TURN_SECS: u64 = 1800;
pub const DEFAULT_MAX_ACTIONS_PER_TURN: u32 = 300;
pub const DEFAULT_MAX_COST_USD_PER_DAY: f64 = 5.0;
pub const MEMORY_CONDENSE_BYTES: usize = 32 * 1024;
pub const JOURNAL_SUMMARY_LEN: usize = 20;
pub const DEFAULT_JOURNAL_RETENTION_DAYS: u32 = 14;
pub const SCREENSHOT_WIDTH: u32 = 1280;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BotMode {
    Supervised,
    Auto,
    FullAccess,
}

impl BotMode {
    pub fn runtime_mode(self) -> RuntimeMode {
        match self {
            BotMode::Supervised => RuntimeMode::Supervised,
            BotMode::Auto => RuntimeMode::Auto,
            BotMode::FullAccess => RuntimeMode::FullAccess,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum NativeVendor {
    Anthropic,
    Xai,
    Openai,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum BotEngine {
    #[serde(rename_all = "camelCase")]
    Provider {
        provider_instance_id: String,
        model: String,
    },
    #[serde(rename_all = "camelCase")]
    Native {
        vendor: NativeVendor,
        model: String,
        secret_id: String,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum BotWorkspace {
    Session,
    #[serde(rename_all = "camelCase")]
    Vm {
        vm_id: String,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct BotPolicy {
    pub allowed_apps: Vec<String>,
    pub allowed_folders: Vec<String>,
    pub approval_timeout_secs: u64,
    pub auto_resume: bool,
}

impl Default for BotPolicy {
    fn default() -> Self {
        Self {
            allowed_apps: Vec::new(),
            allowed_folders: Vec::new(),
            approval_timeout_secs: DEFAULT_APPROVAL_TIMEOUT_SECS,
            auto_resume: true,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct BotLimits {
    pub max_turn_secs: u64,
    pub max_actions_per_turn: u32,
    pub max_cost_usd_per_day: f64,
}

impl Default for BotLimits {
    fn default() -> Self {
        Self {
            max_turn_secs: DEFAULT_MAX_TURN_SECS,
            max_actions_per_turn: DEFAULT_MAX_ACTIONS_PER_TURN,
            max_cost_usd_per_day: DEFAULT_MAX_COST_USD_PER_DAY,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BotStatus {
    Idle,
    Working,
    WaitingApproval,
    Paused,
    Blocked,
    Stopped,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Bot {
    pub id: String,
    pub name: String,
    pub avatar: String,
    pub persona: String,
    pub engine: BotEngine,
    pub mode: BotMode,
    pub workspace: BotWorkspace,
    pub policy: BotPolicy,
    pub limits: BotLimits,
    pub home_thread_id: String,
    pub status: BotStatus,
    pub status_reason: Option<String>,
    pub created_at: i64,
    pub updated_at: i64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NewBot {
    pub name: String,
    pub avatar: String,
    pub persona: Option<String>,
    pub engine: BotEngine,
    pub mode: Option<BotMode>,
    pub policy: Option<BotPolicy>,
    pub limits: Option<BotLimits>,
    pub template: BotTemplate,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BotPatch {
    pub name: Option<String>,
    pub avatar: Option<String>,
    pub persona: Option<String>,
    pub engine: Option<BotEngine>,
    pub mode: Option<BotMode>,
    pub workspace: Option<BotWorkspace>,
    pub policy: Option<BotPolicy>,
    pub limits: Option<BotLimits>,
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn engine_json_matches_spec_shape() {
        let p = BotEngine::Provider {
            provider_instance_id: "claude".into(),
            model: "opus".into(),
        };
        assert_eq!(
            serde_json::to_value(&p).unwrap(),
            json!({"kind":"provider","providerInstanceId":"claude","model":"opus"})
        );
        let n = BotEngine::Native {
            vendor: NativeVendor::Anthropic,
            model: "m".into(),
            secret_id: "s".into(),
        };
        assert_eq!(
            serde_json::to_value(&n).unwrap(),
            json!({"kind":"native","vendor":"anthropic","model":"m","secretId":"s"})
        );
    }
    #[test]
    fn workspace_json_shapes() {
        assert_eq!(
            serde_json::to_value(BotWorkspace::Session).unwrap(),
            json!({"kind":"session"})
        );
        assert_eq!(
            serde_json::to_value(BotWorkspace::Vm { vm_id: "v".into() }).unwrap(),
            json!({"kind":"vm","vmId":"v"})
        );
    }
    #[test]
    fn policy_and_limits_defaults() {
        let p: BotPolicy = serde_json::from_str("{}").unwrap();
        assert_eq!((p.approval_timeout_secs, p.auto_resume), (1800, true));
        let l: BotLimits = serde_json::from_str("{}").unwrap();
        assert_eq!(
            (
                l.max_turn_secs,
                l.max_actions_per_turn,
                l.max_cost_usd_per_day
            ),
            (1800, 300, 5.0)
        );
    }
    #[test]
    fn mode_maps_to_runtime_mode() {
        assert_eq!(BotMode::Supervised.runtime_mode(), RuntimeMode::Supervised);
        assert_eq!(BotMode::Auto.runtime_mode(), RuntimeMode::Auto);
        assert_eq!(BotMode::FullAccess.runtime_mode(), RuntimeMode::FullAccess);
    }
}
