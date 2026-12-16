//! Native engine: a Rust agent loop that calls Anthropic, xAI Grok or OpenAI directly.

pub mod agent_loop;
pub mod anthropic;
pub mod client_common;
pub mod cost;
pub mod gate;
pub mod items;
pub mod local_tools;
pub mod native_policy;
pub mod openai_compat;
pub mod paths;
pub mod prompt;
pub mod redact;
pub mod tools;
pub mod vendor;
pub mod wire;

pub use vendor::base_url;
