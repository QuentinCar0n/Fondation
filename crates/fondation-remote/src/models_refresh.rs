//! Model catalog refresh (T3 ThreadSettingsSheet pull to refresh, `serverEnvironment.refreshProviders`).
//!
//! - `POST /api/providers/refresh`: probes every provider instance again and returns the statuses,
//!   as `GET /api/providers`. The sheet alerts "Could not refresh models" with the error on failure.

use std::sync::Arc;

use axum::extract::State;
use axum::routing::post;
use axum::{Json, Router};
use fondation_protocol::ProviderInstanceStatus;

use crate::FondationRuntime;

async fn api_refresh(State(rt): State<Arc<FondationRuntime>>) -> Json<Vec<ProviderInstanceStatus>> {
    Json(rt.providers.list_statuses().await)
}

pub fn models_refresh_router() -> Router<Arc<FondationRuntime>> {
    Router::new().route("/api/providers/refresh", post(api_refresh))
}
