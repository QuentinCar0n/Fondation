//! The HTTP server cluster moved out of `fondation-remote` (plan task 1.7b): the request guard
//! ([`local_guard`]: API token, paired clients, Connect tunnel, request auth of the running
//! task), proof of presence ([`presence`], used by extensions, task 5.2), connection scopes,
//! long polls, fault injection, managed policy, observability, the panic guard, stream deltas,
//! WebSocket outbound queues and store reads.

pub mod connection_scopes;
pub mod faults;
pub mod local_guard;
pub mod long_poll;
pub mod managed_policy;
pub mod observability;
pub mod panic_guard;
pub mod presence;
pub mod store_reads;
pub mod store_unavailable;
pub mod stream_deltas;
pub mod ws_outbound;
