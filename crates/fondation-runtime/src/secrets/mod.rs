//! "Look in the password managers first, ask for an approval instead of the value."
//!
//! [`SecretBroker::resolve`] is the only implementation of that rule. The `request_secret` tool
//! (agents, bots, automations, scheduled tasks), the sign-in pages of the driven browser and
//! `HostHandle::request_secret` (extensions) all go through it. An entry field is shown only for
//! [`Outcome::NotFound`] and [`Outcome::TypeIt`].
//!
//! The sources come from the assembly (`fondation-remote`); this crate names none of them.
//! Contract for the apps: `docs/specs/2026-12-23-secret-approval.md`.

mod broker;
mod cards;
mod delivery;
mod files;
mod given;
mod grants;
mod matching;
mod site;
#[cfg(test)]
mod tests;
mod types;

pub use broker::{Approver, CardItem, Pick, Reply, SecretBroker, SecretCard};
pub(crate) use cards::card_place;
pub use cards::{ThreadApprover, requester_of, resolve_card, thread_ask};
pub use delivery::ExtensionSecrets;
pub(crate) use delivery::{SINGLE, deliver, stopped};
pub(crate) use files::TYPED_TTL;
pub use files::{SHORT_TTL, SecretFiles, claim_files, close_files, files};
pub use given::{given_values, note_given};
pub use grants::AlwaysGrant;
pub use matching::single_value_field;
pub use site::{Site, hosts};
pub use types::{
    Ask, Destination, FieldKind, ItemKind, Outcome, Release, Requester, SavedItem, SecretSource,
    SecretValue, SourceFailure, WantedField,
};
