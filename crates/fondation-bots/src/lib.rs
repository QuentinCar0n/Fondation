//! Bots: persistent agents with a home thread, a memory file and a journal.

pub mod api;
pub mod approvals;
pub mod channels;
pub mod coded;
pub mod computer;
pub mod engine_native;
pub mod engine_provider;
pub mod error;
pub mod error_codes;
pub mod guard;
pub mod helper_launcher;
pub mod host;
pub mod inbox;
pub mod journal;
pub mod limits;
pub mod local_data;
pub mod mcp_tokens;
pub mod model;
pub mod paths;
pub mod policy;
pub mod proactive;
pub mod screen;
pub mod secrets;
pub mod store;
pub mod store_tables;
pub mod store_team;
pub mod supervisor;
pub mod team;
pub mod templates;
#[cfg(test)]
pub(crate) mod test_support;
pub mod vm;

pub use api::bots_router;
pub use approvals::{Approvals, BOT_REQUEST_PREFIX, CardAnswer};
pub use engine_provider::{ProviderEngine, SECURITY_NOTE, system_notes};
pub use error::{BotsError, BotsResult};
pub use host::{BotEvent, BotHost, CardRequest, HomeTurn, TurnPoll};
pub use inbox::*;
pub use journal::*;
pub use limits::*;
pub use mcp_tokens::McpTokens;
pub use model::*;
pub use paths::{BotPaths, computer_dir, socket_path, token_path, valid_bot_id};
pub use policy::*;
pub use screen::ScreenSlots;
pub use store::*;
pub use store_tables::{BotTables, EXT_ID};
pub use store_team::{BotChainLink, BotTeamTables};
pub use supervisor::{
    ActiveTurn, BotSupervisor, HELPER_BLOCKED_REASON, PauseReason, SupervisorConfig, TurnContext,
    TurnEngine, TurnOutcome,
};
pub use templates::{BotTemplate, TemplateDefaults, template_defaults};

use std::collections::HashMap;
use std::sync::Arc;

use computer::HelperClient;

/// Everything the bot routes and the `fondation-computer` server need, cloned per request.
#[derive(Clone)]
pub struct BotsRuntime {
    pub store: Arc<BotStore>,
    pub helper: Arc<dyn HelperClient>,
    pub supervisor: Arc<BotSupervisor>,
    pub engines: HashMap<&'static str, Arc<dyn TurnEngine>>,
    pub host: Arc<dyn BotHost>,
    pub paths: BotPaths,
    /// Per-home-thread bearer tokens of `/mcp/computer/{thread_id}`.
    pub mcp_tokens: Arc<McpTokens>,
    pub approvals: Arc<Approvals>,
    pub screens: Arc<ScreenSlots>,
    /// The daemon's one cost ledger, shared with the native engine (amounts not yet written
    /// count too): today's spend of each native bot.
    pub ledger: Arc<engine_native::cost::CostLedger>,
    /// Every channel of every bot (P3): settings, polls and replies. Also the supervisor's
    /// reply hook.
    pub channels: Arc<channels::hub::ChannelHub>,
    /// Bot team (P4): `bot_list`, `bot_send` and the chain guard. Also set on the
    /// supervisor (`set_team`), which wakes recipients and fails bot entries on a global stop.
    pub team: Arc<team::TeamService>,
}
