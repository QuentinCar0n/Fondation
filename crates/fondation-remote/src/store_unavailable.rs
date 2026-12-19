//! The daemon whose database cannot open (audit C1).
//!
//! `fondationd up` used to `expect("open sqlite store")`: a database it could not open (a damaged
//! file, a full disk, a migration that failed) panicked at every start and launchd restarted it in
//! a loop, so the apps only ever saw "cannot connect". The daemon now stays up and answers every
//! request with `503 {"error": "store_unavailable", "message": ...}` so the apps can show why.

use std::net::SocketAddr;

use axum::Router;
use axum::http::StatusCode;
use axum::response::IntoResponse;
use serde_json::json;

/// Error code every request receives while the store is unavailable.
pub const STORE_UNAVAILABLE_CODE: &str = "store_unavailable";

/// Router answering every path with the reason the store could not open.
pub fn router(reason: String) -> Router {
    Router::new().fallback(move || {
        let reason = reason.clone();
        async move {
            (
                StatusCode::SERVICE_UNAVAILABLE,
                axum::Json(json!({
                    "error": STORE_UNAVAILABLE_CODE,
                    "message": format!("Fondation could not open its database: {reason}"),
                })),
            )
                .into_response()
        }
    })
}

/// Serves [`router`] on `addr` until the listener fails.
pub async fn serve(addr: SocketAddr, reason: String) -> std::io::Result<()> {
    let listener = tokio::net::TcpListener::bind(addr).await?;
    tracing::warn!(%addr, "store_unavailable_serving");
    axum::serve(listener, router(reason)).await
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::body::{Body, to_bytes};
    use axum::http::Request;
    use tower::ServiceExt;

    #[tokio::test]
    async fn every_path_reports_the_store_error() {
        for path in ["/api/health", "/api/shell", "/ws"] {
            let res = router("disk I/O error".into())
                .oneshot(Request::get(path).body(Body::empty()).unwrap())
                .await
                .unwrap();
            assert_eq!(res.status(), StatusCode::SERVICE_UNAVAILABLE);
            let body = to_bytes(res.into_body(), usize::MAX).await.unwrap();
            let v: serde_json::Value = serde_json::from_slice(&body).unwrap();
            assert_eq!(v["error"], STORE_UNAVAILABLE_CODE);
            assert!(v["message"].as_str().unwrap().contains("disk I/O error"));
        }
    }
}
