//! Assembly: the bundled extensions this daemon registers with the extension host
//! (`FondationRuntime::extensions`). Each is on by default and never removable.

use std::sync::Arc;

use fondation_automations::extension::AutomationsExtension;
use fondation_ext_api::Extension;
use fondation_runtime::RegistryError;

use crate::{FondationRuntime, automations_glue};

/// The bundled extensions, built on this runtime's seams.
pub fn bundled(rt: &Arc<FondationRuntime>) -> Vec<Arc<dyn Extension>> {
    vec![AutomationsExtension::new(automations_glue::install(rt))]
}

/// Registers every bundled extension once. A second router built on the same runtime finds
/// them already registered.
pub(crate) fn register_bundled(rt: &Arc<FondationRuntime>) {
    for ext in bundled(rt) {
        match rt.extensions.register_bundled(ext) {
            Ok(()) | Err(RegistryError::Duplicate(_)) => {}
            Err(e) => tracing::error!(error = %e, "bundled_extension_refused"),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{AssetStore, FondationStore, HostIdentity, ProviderRegistry, build_router};
    use axum::Router;
    use axum::http::StatusCode;
    use fondation_automations::extension::ID;
    use serde_json::Value;
    use tower::ServiceExt;

    fn runtime(dir: &std::path::Path) -> Arc<FondationRuntime> {
        let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
        FondationRuntime::new(id, store, assets, Arc::new(ProviderRegistry::default()), 0)
    }

    async fn call(
        rt: &FondationRuntime,
        app: &Router,
        method: &str,
        uri: &str,
        body: Option<&str>,
    ) -> (StatusCode, Value) {
        let mut b = crate::local_guard::app_request(rt.store.data_dir())
            .method(method)
            .uri(uri);
        if body.is_some() {
            b = b.header("content-type", "application/json");
        }
        let req = b
            .body(axum::body::Body::from(body.unwrap_or("").to_string()))
            .unwrap();
        let resp = app.clone().oneshot(req).await.unwrap();
        let status = resp.status();
        let bytes = axum::body::to_bytes(resp.into_body(), 1 << 20)
            .await
            .unwrap();
        (
            status,
            serde_json::from_slice(&bytes).unwrap_or(Value::Null),
        )
    }

    #[tokio::test]
    async fn automations_routes_identical_through_extension() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        let app = build_router(Arc::clone(&rt));
        let (s, _) = call(
            &rt,
            &app,
            "POST",
            "/api/automations",
            Some(r#"{"template":"nightly_issue_fixer"}"#),
        )
        .await;
        assert_eq!(s, StatusCode::CREATED);
        let (s, legacy) = call(&rt, &app, "GET", "/api/automations", None).await;
        assert_eq!(s, StatusCode::OK);
        let (s, ext) = call(&rt, &app, "GET", &format!("/ext/{ID}"), None).await;
        assert_eq!(s, StatusCode::OK);
        assert_eq!(legacy, ext);
        assert_eq!(legacy["automations"].as_array().unwrap().len(), 1);
        let (s, t) = call(&rt, &app, "GET", "/api/automations/templates", None).await;
        assert_eq!(s, StatusCode::OK, "{t}");
    }

    #[tokio::test]
    async fn disabled_automations_stop_scheduler() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        let app = build_router(Arc::clone(&rt));
        let art = automations_glue::runtime(&rt).unwrap();
        rt.extensions.set_enabled(ID, false).unwrap();
        automations_glue::on_scheduler_tick(&rt);
        assert_eq!(art.last_watch_ms(), None, "no pass while disabled");
        let (s, v) = call(&rt, &app, "GET", "/api/automations", None).await;
        assert_eq!(s, StatusCode::NOT_FOUND);
        assert_eq!(v["error"], "extension_disabled");
        rt.extensions.set_enabled(ID, true).unwrap();
        automations_glue::on_scheduler_tick(&rt);
        assert!(art.last_watch_ms().is_some(), "passes resume after enable");
        let (s, _) = call(&rt, &app, "GET", "/api/automations", None).await;
        assert_eq!(s, StatusCode::OK);
    }

    #[tokio::test]
    async fn fresh_data_dir_has_bundled_extensions_enabled_by_default() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        let app = build_router(Arc::clone(&rt));
        let (s, v) = call(&rt, &app, "GET", "/api/extensions", None).await;
        assert_eq!(s, StatusCode::OK);
        let list = v["extensions"].as_array().unwrap();
        let a = list.iter().find(|e| e["id"] == ID).unwrap();
        assert_eq!(a["enabled"], true);
        assert_eq!(a["builtin"], true);
        assert_eq!(a["removable"], false);
        assert_eq!(a["policy"], "allowed");
        assert!(
            rt.descriptor()
                .extensions
                .iter()
                .any(|d| d.id == ID && d.enabled && d.builtin)
        );
    }

    #[tokio::test]
    async fn user_disable_survives_daemon_upgrade() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        let app = build_router(Arc::clone(&rt));
        let (s, v) = call(
            &rt,
            &app,
            "PUT",
            &format!("/api/extensions/{ID}"),
            Some(r#"{"enabled":false}"#),
        )
        .await;
        assert_eq!(s, StatusCode::OK, "{v}");
        assert_eq!(v["enabled"], false);
        // A new binary with the same bundled list reads the same store: still off.
        let host = Arc::new(fondation_runtime::StoreHost::new(Arc::clone(&rt.store)));
        let next = fondation_runtime::ExtensionRegistry::new(Arc::clone(&rt.store), host);
        for ext in bundled(&rt) {
            next.register_bundled(ext).unwrap();
        }
        assert!(!next.is_enabled(ID));
        assert!(!next.list(fondation_runtime::Caller::Owner)[0].enabled);
    }
}
