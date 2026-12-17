//! Model catalog refresh (T3 ThreadSettingsSheet pull to refresh, `serverEnvironment.refreshProviders`).
//!
//! - `POST /api/providers/refresh`: lists every provider's models again past the daemon cache (ACP
//!   agents are probed with `session/new`, Codex reads `codex debug models`) and returns the
//!   statuses, as `GET /api/providers` (custom models and the user's order included). The sheet alerts "Could not refresh models" with the error on failure.

use std::sync::Arc;

use axum::extract::State;
use axum::routing::post;
use axum::{Json, Router};
use fondation_protocol::ProviderInstanceStatus;

use crate::FondationRuntime;

async fn api_refresh(State(rt): State<Arc<FondationRuntime>>) -> Json<Vec<ProviderInstanceStatus>> {
    let list = rt.providers.refresh_models().await;
    Json(crate::decorate_providers(&rt, list))
}

pub fn models_refresh_router() -> Router<Arc<FondationRuntime>> {
    Router::new().route("/api/providers/refresh", post(api_refresh))
}
