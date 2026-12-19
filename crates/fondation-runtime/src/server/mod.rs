//! The HTTP server cluster moving out of `fondation-remote` (plan task 1.7b). For now: the
//! request guard ([`local_guard`]: API token, paired clients, Connect tunnel, request auth of
//! the running task) and proof of presence ([`presence`]), which extensions use (task 5.2).

pub mod local_guard;
pub mod presence;
