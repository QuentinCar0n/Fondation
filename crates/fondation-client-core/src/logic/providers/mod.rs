//! PROVIDERS, the pages of the desktop settings: the instances and their commands, their variables,
//! what is kept of their models, the ACP agents, the sources of quotas and the text generators.
//! The saved configuration of an instance is in [`crate::logic::settings::providers`], its texts
//! in [`crate::logic::models::small`], the accounts in [`crate::logic::account`].

mod accounts;
mod acp;
mod adding;
mod commands;
mod env;
mod model_meta;
mod sources;

pub use accounts::*;
pub use acp::*;
pub use adding::*;
pub use commands::*;
pub use env::*;
pub use model_meta::*;
pub use sources::*;

#[cfg(test)]
mod tests;
