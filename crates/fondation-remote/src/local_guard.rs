//! The request guard lives in `fondation-runtime` (`server::local_guard`). This module keeps
//! its paths (`crate::local_guard::*`) and adds the pairing routes, which need the runtime.

pub use fondation_runtime::server::local_guard::*;

pub mod client_pairing;
