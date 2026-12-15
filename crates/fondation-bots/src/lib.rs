//! Bots: persistent agents with a home thread, a memory file and a journal.

pub mod computer;
pub mod error;
pub mod inbox;
pub mod journal;
pub mod limits;
pub mod model;
pub mod paths;
pub mod policy;
pub mod store;
pub mod templates;

pub use error::{BotsError, BotsResult};
pub use inbox::*;
pub use journal::*;
pub use limits::*;
pub use model::*;
pub use paths::{BotPaths, computer_dir, socket_path, token_path, valid_bot_id};
pub use policy::*;
pub use store::*;
pub use templates::{BotTemplate, TemplateDefaults, template_defaults};
