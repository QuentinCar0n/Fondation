//! SEC2 on the real router: a provider variable value never comes back over HTTP and never sits
//! in clear in `kv_settings`. `.cargo/config.toml` sets `FONDATION_PROVIDER_ENV_STORE=file`, so
//! the values go to the 0600 file of the test's data directory, never to the login Keychain.

mod app_auth;

use std::sync::Arc;

use fondation_auth::{AssetStore, HostIdentity};
use fondation_providers::ProviderRegistry;
use fondation_remote::secret_providers::env_values::{self, FILE_NAME, MASK};
use fondation_remote::{FondationRuntime, build_router};
use fondation_store::FondationStore;
use serde_json::{Value, json};
use tokio::net::TcpListener;

#[tokio::test]
async fn provider_variables_are_masked_on_read_and_kept_out_of_sqlite() {
    // SAFETY: set before any thread of this test binary reads it.
    unsafe { std::env::set_var("FONDATION_PROVIDER_ENV_STORE", "file") };
    let dir = tempfile::tempdir().unwrap();
    let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(dir.path()).unwrap());
    // A row an older daemon wrote in clear, moved at startup.
    store
        .put_kv(
            "provider-env.legacy",
            &json!([{"name": "OLD_KEY", "value": "sk-legacy"}]),
            1,
        )
        .unwrap();
    env_values::migrate_clear_values(&store);
    let raw = store.get_kv("provider-env.legacy").unwrap().unwrap();
    assert!(!raw.to_string().contains("sk-legacy"), "{raw}");

    let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let rt = FondationRuntime::new(
        id,
        Arc::clone(&store),
        assets,
        Arc::new(ProviderRegistry::default()),
        port,
    );
    let app = build_router(Arc::clone(&rt));
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let base = format!("http://127.0.0.1:{port}");
    let http = app_auth::http(rt.store.data_dir());
    let url = format!("{base}/api/kv/provider-env.codex");

    // Set: the answer and every later read show that a value is set, never the value.
    let sent = json!([
        {"id": "a", "name": "OPENAI_API_KEY", "value": "sk-live-123"},
        {"id": "b", "name": "CODEX_HOME", "value": "/tmp/codex", "plain": true}
    ]);
    let r = http.put(&url).json(&sent).send().await.unwrap();
    assert_eq!(r.status(), 200);
    let put: Value = r.json().await.unwrap();
    assert_eq!(put[0]["value"], MASK);
    assert_eq!(put[0]["stored"], true);
    let read: Value = http.get(&url).send().await.unwrap().json().await.unwrap();
    assert_eq!(read[0]["value"], MASK);
    assert_eq!(read[0]["stored"], true);
    assert!(read[0].get("valueRef").is_none());
    assert_eq!(read[1]["value"], "/tmp/codex");
    assert!(!read.to_string().contains("sk-live-123"));
    let legacy: Value = http
        .get(format!("{base}/api/kv/provider-env.legacy"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(legacy[0]["value"], MASK);

    // Nothing in clear in SQLite; the value file is 0600.
    let raw = store.get_kv("provider-env.codex").unwrap().unwrap();
    assert!(!raw.to_string().contains("sk-live-123"), "{raw}");
    let file = dir.path().join(FILE_NAME);
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(&file).unwrap().permissions().mode();
        assert_eq!(mode & 0o777, 0o600);
    }
    #[cfg(windows)]
    assert!(fondation_platform::secret_file::is_private(&file).unwrap());

    // The provider launch reads the real values.
    let values = env_values::store_for(store.data_dir());
    let (env, errors) = fondation_remote::secret_providers::provider_env(
        |k| store.get_kv(k).ok().flatten(),
        "codex",
        None,
        values.as_ref(),
    )
    .await;
    assert!(errors.is_empty(), "{errors:?}");
    assert!(env.contains(&("OPENAI_API_KEY".into(), "sk-live-123".into())));
    assert!(env.contains(&("CODEX_HOME".into(), "/tmp/codex".into())));

    // The app sends back what it read: the value stays. A new value replaces it.
    let r = http.put(&url).json(&read).send().await.unwrap();
    assert_eq!(r.status(), 200);
    let (env, _) = fondation_remote::secret_providers::provider_env(
        |k| store.get_kv(k).ok().flatten(),
        "codex",
        None,
        values.as_ref(),
    )
    .await;
    assert!(env.contains(&("OPENAI_API_KEY".into(), "sk-live-123".into())));
    let replaced = json!([{"id": "a", "name": "OPENAI_API_KEY", "value": "sk-live-456"}]);
    http.put(&url).json(&replaced).send().await.unwrap();
    let (env, _) = fondation_remote::secret_providers::provider_env(
        |k| store.get_kv(k).ok().flatten(),
        "codex",
        None,
        values.as_ref(),
    )
    .await;
    assert_eq!(env, vec![("OPENAI_API_KEY".into(), "sk-live-456".into())]);

    // Deleting the row deletes its stored value.
    let r = http.delete(&url).send().await.unwrap();
    assert_eq!(r.status(), 200);
    let left = std::fs::read_to_string(&file).unwrap();
    assert!(!left.contains("sk-live-456"), "{left}");
}
