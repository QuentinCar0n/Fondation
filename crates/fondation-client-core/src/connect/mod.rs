//! Fondation Connect: Noise_IK channel and resumable mux frames, byte for byte what the daemon
//! (`crates/fondation-remote/src/cloud_relay.rs`, `cloud_mux.rs`) speaks.

pub(crate) mod account;
pub(crate) mod account_calls;
mod account_request;
mod approvals;
pub(crate) mod certs;
mod enroll;
pub(crate) mod mux;
pub(crate) mod noise;
pub(crate) mod overview;
pub(crate) mod relay;
pub(crate) mod session;
pub(crate) mod sign_in;
