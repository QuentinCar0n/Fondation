//! Fondation Connect: Noise_IK channel and resumable mux frames, byte for byte what the daemon
//! (`crates/fondation-remote/src/cloud_relay.rs`, `cloud_mux.rs`) speaks.

pub(crate) mod account;
mod account_request;
pub(crate) mod certs;
pub(crate) mod mux;
pub(crate) mod noise;
pub(crate) mod relay;
pub(crate) mod session;
