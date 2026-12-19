//! Proof of presence lives in `fondation-runtime` (`server::presence`). This module keeps its
//! paths and builds the routes for this runtime.

use std::sync::Arc;

use axum::Router;

pub use fondation_runtime::server::presence::*;

use crate::FondationRuntime;

/// `/api/presence/*` for the runtime's data directory. Merged into both the local and the
/// Connect tunnel routers; only a tunnel device may ask for, register or answer a challenge.
pub fn presence_router(rt: Arc<FondationRuntime>) -> Router {
    presence_routes(
        shared(rt.store.data_dir()),
        crate::cloud_relay::host_id_of(&rt),
    )
}
