//! Bots: persistent agents with a home thread, a memory file and a journal.

pub mod error;
pub mod model;
pub mod paths;
pub mod templates;

pub use error::{BotsError, BotsResult};
pub use model::*;
pub use paths::{BotPaths, computer_dir, socket_path, token_path, valid_bot_id};
pub use templates::{BotTemplate, TemplateDefaults, template_defaults};
