//! Computer use: the helper client (wire protocol, transports) and the `fondation-computer`
//! MCP server (tool specs, transport).

pub mod client;
pub mod gateway;
pub mod mcp;
pub mod protocol;
pub mod tools;

#[cfg(unix)]
pub use client::SocketHelperClient;
pub use client::{
    HelperClient, ProcessHelperClient, helper_client_from, helper_client_from_env,
    helper_client_with, inspect, inspect_in, status, status_in,
};
pub use protocol::*;
pub use tools::{AX_FIRST_RULE, ToolSpec, computer_tool_specs};
