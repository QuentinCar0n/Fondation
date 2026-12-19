//! The thread lifecycle moving out of `fondation-remote` (plan task 1.7c), leaf modules first:
//! the initial branch of a new thread ([`branch`]) and the feed ordinals of turn items
//! ([`item_ordinal`]).

pub mod branch;
pub mod item_ordinal;
