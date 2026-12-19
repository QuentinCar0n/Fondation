//! Resume a thread paused on a usage limit with another account.

use crate::FondationRuntime;
use axum::Router;
use std::sync::Arc;

pub fn router() -> Router<Arc<FondationRuntime>> {
    Router::new()
}
