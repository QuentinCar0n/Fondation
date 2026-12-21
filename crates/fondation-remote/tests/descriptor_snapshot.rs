//! Plan task 1.7a: `FondationRuntime::descriptor()` keeps its exact output when the runtime
//! moves to `fondation-runtime`. The fixture was recorded before the move. Fields that depend
//! on the machine or the run (ids, host names, RSS, Tailscale address, routes) are replaced by
//! placeholders; every other value and every key must match.

use std::sync::Arc;

use fondation_auth::{AssetStore, HostIdentity};
use fondation_providers::ProviderRegistry;
use fondation_remote::{FondationRuntime, build_router};
use fondation_store::FondationStore;
use serde_json::Value;

fn normalized(mut v: Value) -> Value {
    for key in [
        "environment_id",
        "name",
        "hostname",
        "os",
        "arch",
        "idle_rss_kb",
        "tailscale_ip",
        "routes",
        "daemon_version",
    ] {
        if v.get(key).is_some() {
            v[key] = Value::String(format!("<{key}>"));
        }
    }
    v
}

#[tokio::test]
async fn descriptor_json_is_unchanged() {
    let dir = tempfile::tempdir().unwrap();
    let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(&dir.path().join("db")).unwrap());
    let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
    let rt = FondationRuntime::new(
        id,
        store,
        assets,
        Arc::new(ProviderRegistry::default()),
        4242,
    );
    // The router registers the bundled extensions, as the daemon does before serving.
    let _app = build_router(Arc::clone(&rt));
    let raw = serde_json::to_value(rt.descriptor()).unwrap();
    assert_eq!(raw["routes"][0], "ws://127.0.0.1:4242/ws");
    assert_eq!(raw["routes"][1], "ws://127.0.0.1:4242/ws-json");
    assert_eq!(
        raw["daemon_version"],
        fondation_remote::self_update::CURRENT_VERSION
    );
    let got = normalized(raw);
    let path = concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/tests/fixtures/descriptor.json"
    );
    if std::env::var("FONDATION_RECORD_FIXTURES").is_ok_and(|v| v == "1") {
        std::fs::write(path, serde_json::to_string_pretty(&got).unwrap() + "\n").unwrap();
    }
    #[allow(unused_mut)]
    let mut want: Value = serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
    // The fixture is the macOS descriptor. Elsewhere the Mac-only features are not announced,
    // and Windows does not build Jumpspace (remote control of a Mac).
    #[cfg(not(target_os = "macos"))]
    {
        let caps = want["capabilities"].as_array_mut().unwrap();
        caps.retain(|c| !fondation_runtime::UNIX_ONLY_FEATURES.contains(&c.as_str().unwrap()));
    }
    #[cfg(not(unix))]
    {
        let exts = want["extensions"].as_array_mut().unwrap();
        exts.retain(|e| e["id"] != "dev.fondation.jumpspace");
    }
    assert_eq!(got, want);
}
