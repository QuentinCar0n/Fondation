//! Routes of the features this build does not have (the Mac-only ones on Windows): every
//! method answers `501 Not Implemented` with
//! `{"error":"unsupported_on_platform","feature":"<name>"}`, so clients show "unavailable on
//! this machine" instead of a bare 404. The feature names are the capabilities the descriptor
//! announces where the feature exists (`fondation_runtime::UNIX_ONLY_FEATURES`).

use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use axum::routing::any;
use axum::{Json, Router};
use serde_json::json;

/// Value of `error` in the 501 body.
pub const UNSUPPORTED_ERROR: &str = "unsupported_on_platform";

/// Serves `paths` (axum route syntax) with the 501 answer of `feature`, for every method.
pub fn unsupported_router(feature: &'static str, paths: &[&'static str]) -> Router {
    paths.iter().fold(Router::new(), |router, path| {
        router.route(
            path,
            any(move || async move { unsupported_response(feature) }),
        )
    })
}

/// The 501 answer of `feature`.
pub fn unsupported_response(feature: &'static str) -> Response {
    (
        StatusCode::NOT_IMPLEMENTED,
        Json(json!({ "error": UNSUPPORTED_ERROR, "feature": feature })),
    )
        .into_response()
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::body::Body;
    use axum::http::{Request, StatusCode};
    use serde_json::Value;
    use tower::ServiceExt;

    #[tokio::test]
    async fn unsupported_routes_return_501_json() {
        let app = unsupported_router("simulators", &["/api/devices", "/api/devices/{*rest}"]);
        for (method, uri) in [
            ("GET", "/api/devices"),
            ("POST", "/api/devices/sim_1/boot"),
            ("DELETE", "/api/devices/a/b/c"),
            ("PATCH", "/api/devices"),
        ] {
            let req = Request::builder()
                .method(method)
                .uri(uri)
                .body(Body::empty())
                .unwrap();
            let resp = app.clone().oneshot(req).await.unwrap();
            assert_eq!(resp.status(), StatusCode::NOT_IMPLEMENTED, "{method} {uri}");
            assert_eq!(
                resp.headers()["content-type"],
                "application/json",
                "{method} {uri}"
            );
            let bytes = axum::body::to_bytes(resp.into_body(), 1 << 16)
                .await
                .unwrap();
            let v: Value = serde_json::from_slice(&bytes).unwrap();
            assert_eq!(
                v,
                serde_json::json!({"error": "unsupported_on_platform", "feature": "simulators"}),
                "{method} {uri}"
            );
        }
        let req = Request::builder()
            .uri("/api/devicesx")
            .body(Body::empty())
            .unwrap();
        assert_eq!(
            app.oneshot(req).await.unwrap().status(),
            StatusCode::NOT_FOUND
        );
    }

    /// Windows: the daemon router answers 501 on every Unix-only feature, through the guard.
    #[cfg(windows)]
    #[tokio::test]
    async fn windows_router_answers_501_for_mac_features() {
        use crate::{AssetStore, FondationRuntime, FondationStore, HostIdentity, ProviderRegistry};
        use std::sync::Arc;
        let dir = tempfile::tempdir().unwrap();
        let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.path().join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
        let rt = FondationRuntime::new(id, store, assets, Arc::new(ProviderRegistry::default()), 0);
        let app = crate::build_router(Arc::clone(&rt));
        for (method, uri, feature) in [
            ("GET", "/api/devices", "simulators"),
            ("POST", "/api/devices/sim_1/boot", "simulators"),
            ("GET", "/api/devices/hosts", "simulators"),
            ("POST", "/mcp/agent-devices/thr_1", "simulators"),
            ("GET", "/api/desktop/status", "remote_desktop"),
            (
                "GET",
                "/ext/dev.fondation.jumpspace/status",
                "remote_desktop",
            ),
            (
                "POST",
                "/ext/dev.fondation.jumpspace/stop",
                "remote_desktop",
            ),
            ("PUT", "/api/device-connectors/apple-mail", "apple_mail"),
            ("POST", "/mcp/mail/thr_1", "apple_mail"),
            ("GET", "/api/host/app", "host_app"),
            ("POST", "/api/host/relaunch", "host_app"),
        ] {
            let req = crate::local_guard::app_request(rt.store.data_dir())
                .method(method)
                .uri(uri)
                .header("content-type", "application/json")
                .body(Body::from("{}"))
                .unwrap();
            let resp = app.clone().oneshot(req).await.unwrap();
            assert_eq!(resp.status(), StatusCode::NOT_IMPLEMENTED, "{method} {uri}");
            let bytes = axum::body::to_bytes(resp.into_body(), 1 << 16)
                .await
                .unwrap();
            let v: Value = serde_json::from_slice(&bytes).unwrap();
            assert_eq!(v["error"], UNSUPPORTED_ERROR, "{method} {uri}");
            assert_eq!(v["feature"], feature, "{method} {uri}");
        }
        // Next to them, the other routes still answer.
        let req = crate::local_guard::app_request(rt.store.data_dir())
            .uri("/api/health")
            .body(Body::empty())
            .unwrap();
        assert_eq!(app.oneshot(req).await.unwrap().status(), StatusCode::OK);
    }
}
