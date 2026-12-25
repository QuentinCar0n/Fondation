//! `GET /api/extensions`, `PUT /api/extensions/{id}` and the extension approvals
//! (`GET /api/extensions/approvals`, `POST /api/extensions/{id}/approvals/{request_id}`).

use std::sync::Arc;

use axum::extract::{Path, State};
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use axum::routing::get;
use axum::{Json, Router};
use fondation_protocol::ApprovalDecision;
use serde::Deserialize;
use serde_json::json;

use super::registry::{ExtensionRegistry, RegistryError};

#[derive(Deserialize)]
struct Toggle {
    enabled: bool,
}

#[derive(Deserialize)]
struct Answer {
    #[serde(default)]
    approved: bool,
    /// Finer than `approved`, for the use of a saved secret: `approve_session`...
    #[serde(default)]
    decision: Option<ApprovalDecision>,
}

async fn approvals(State(reg): State<Arc<ExtensionRegistry>>) -> Json<serde_json::Value> {
    Json(json!({ "approvals": reg.approvals().pending() }))
}

async fn answer(
    State(reg): State<Arc<ExtensionRegistry>>,
    Path((id, request_id)): Path<(String, String)>,
    Json(body): Json<Answer>,
) -> Response {
    let decision = body
        .decision
        .unwrap_or_else(|| ApprovalDecision::from_resolution(body.approved, None));
    let (approved, _) = decision.resolution();
    if reg.resolve_approval(&id, &request_id, decision) {
        Json(json!({ "request_id": request_id, "approved": approved })).into_response()
    } else {
        (
            StatusCode::NOT_FOUND,
            Json(json!({ "error": "approval_unknown", "request_id": request_id })),
        )
            .into_response()
    }
}

async fn list(State(reg): State<Arc<ExtensionRegistry>>) -> Json<serde_json::Value> {
    let caller = reg.current_caller();
    Json(json!({ "extensions": reg.list(caller) }))
}

async fn toggle(
    State(reg): State<Arc<ExtensionRegistry>>,
    Path(id): Path<String>,
    Json(body): Json<Toggle>,
) -> Response {
    let caller = reg.current_caller();
    let (status, code) = match reg.set_enabled_as(&id, body.enabled, caller) {
        Ok(()) => {
            return match reg.entry(&id, caller) {
                Some(e) => Json(e).into_response(),
                None => StatusCode::NOT_FOUND.into_response(),
            };
        }
        Err(RegistryError::Unknown(_)) => (StatusCode::NOT_FOUND, "extension_unknown"),
        Err(RegistryError::Policy(_)) => (StatusCode::CONFLICT, "extension_policy"),
        Err(RegistryError::MacOnly(_)) => (StatusCode::FORBIDDEN, "extension_toggle_mac_only"),
        Err(e) => {
            tracing::error!(extension = %id, error = %e, "extension_toggle_failed");
            (StatusCode::INTERNAL_SERVER_ERROR, "extension_toggle_failed")
        }
    };
    (status, Json(json!({ "error": code, "extension": id }))).into_response()
}

impl ExtensionRegistry {
    /// `/api/extensions` and every extension's own routes.
    pub fn routes(self: &Arc<Self>) -> Router {
        Router::new()
            .route("/api/extensions", get(list))
            .route("/api/extensions/approvals", get(approvals))
            .route("/api/extensions/{id}", axum::routing::put(toggle))
            .route(
                "/api/extensions/{id}/approvals/{request_id}",
                axum::routing::post(answer),
            )
            .with_state(Arc::clone(self))
            .merge(self.router())
    }
}
