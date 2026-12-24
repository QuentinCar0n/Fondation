//! ACCOUNT: the rules of the Fondation account that need neither the service nor the device key:
//! a sign-in under way, the avatar, notices, the state of the device, the accounts of the
//! providers, the proof of presence. What talks to the service is in `crate::connect`.

mod avatar;
mod notices;
pub(crate) mod presence_proof;
mod provider_accounts;
mod sign_in;
mod status;

pub use avatar::*;
pub use notices::*;
pub use presence_proof::*;
pub use provider_accounts::*;
pub use sign_in::*;
pub use status::*;
