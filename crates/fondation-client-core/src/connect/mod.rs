// Consumed by the account relay path (plan task 10); until then only the tests use it.
#![allow(dead_code)]

//! Fondation Connect: Noise_IK channel and resumable mux frames, byte for byte what the daemon
//! (`crates/fondation-remote/src/cloud_relay.rs`, `cloud_mux.rs`) speaks.

pub(crate) mod mux;
pub(crate) mod noise;
