//! Several Claude and Codex accounts (docs/superpowers/specs/2026-12-18-multi-accounts-design.md).
//!
//! One account is one provider instance whose args carry `CLAUDE_CONFIG_DIR=<dir>` or
//! `CODEX_HOME=<dir>`, with `<dir>` = `<data_dir>/accounts/<id>/`. Shared items of the main
//! folder are linked into it (`sharing`), MCP servers are copied one way (`mcp_copy`), and the
//! limit policy (`limit_policy`, `continue_with`) moves a limited thread to another account.

pub mod api;
pub mod continue_with;
pub mod limit_policy;
pub mod mcp_copy;
pub mod paths;
pub mod sharing;
pub mod watch;

use std::sync::Arc;

use axum::Router;

use crate::FondationRuntime;

/// `/api/accounts` and `/api/threads/{id}/continue-with`; starts the link check and the MCP
/// copy loop (`watch`) when a Tokio runtime runs.
pub fn accounts_router(rt: Arc<FondationRuntime>) -> Router<Arc<FondationRuntime>> {
    if tokio::runtime::Handle::try_current().is_ok() {
        watch::spawn(rt);
    }
    api::router().merge(continue_with::router())
}
