//! HTTP API of the accounts: list, create, update, delete, sign in.

use crate::FondationRuntime;
use axum::Router;
use std::sync::Arc;

pub fn router() -> Router<Arc<FondationRuntime>> {
    Router::new()
}
