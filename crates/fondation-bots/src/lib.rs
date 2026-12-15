//! Bots: persistent agents with a home thread, a memory file and a journal.

pub mod approvals;
pub mod computer;
pub mod engine_provider;
pub mod error;
pub mod host;
pub mod inbox;
pub mod journal;
pub mod keep_awake;
pub mod limits;
pub mod model;
pub mod paths;
pub mod policy;
pub mod store;
pub mod supervisor;
pub mod templates;
#[cfg(test)]
pub(crate) mod test_support;

pub use approvals::{Approvals, BOT_REQUEST_PREFIX, CardAnswer};
pub use engine_provider::{ProviderEngine, SECURITY_NOTE, system_notes};
pub use error::{BotsError, BotsResult};
pub use host::{BotEvent, BotHost, CardRequest, HomeTurn, TurnPoll};
pub use inbox::*;
pub use journal::*;
pub use keep_awake::KeepAwake;
pub use limits::*;
pub use model::*;
pub use paths::{BotPaths, computer_dir, socket_path, token_path, valid_bot_id};
pub use policy::*;
pub use store::*;
pub use supervisor::{
    ActiveTurn, BotSupervisor, HELPER_BLOCKED_REASON, PauseReason, SupervisorConfig, TurnContext,
    TurnEngine, TurnOutcome,
};
pub use templates::{BotTemplate, TemplateDefaults, template_defaults};
