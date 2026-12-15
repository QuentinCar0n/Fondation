//! GitHub App sign-in against a fake GitHub (no real call, no real app): device code, waiting
//! (`authorization_pending`, `slow_down`), success, expiry, refusal, cancel, refresh, installation
//! coverage and the HTTP routes the apps use.

use std::collections::VecDeque;
use std::sync::Arc;
use std::time::Duration;

use axum::extract::{Form, State};
use axum::routing::{get, post};
use axum::{Json, Router};
use fondation_remote::github_app::{
    AppConfig, AppSession, Credential, Endpoints, GitHubApp, MemoryTokenStore, Reach, TokenStore,
};
use parking_lot::Mutex;
use serde_json::{Value, json};
use std::collections::HashMap;

#[derive(Default)]
struct Fake {
    /// Answers of `POST /login/oauth/access_token` for the device grant, in order (last repeats).
    device_answers: Mutex<VecDeque<Value>>,
    refresh_answer: Mutex<Option<Value>>,
    polls: Mutex<Vec<std::time::Instant>>,
    forms: Mutex<Vec<HashMap<String, String>>>,
}

async fn device_code(
    State(f): State<Arc<Fake>>,
    Form(form): Form<HashMap<String, String>>,
) -> Json<Value> {
    f.forms.lock().push(form.clone());
    if form.get("client_id").map(String::as_str) != Some("Iv23test") {
        return Json(
            json!({ "error": "unauthorized_client", "error_description": "Unknown client." }),
        );
    }
    Json(json!({
        "device_code": "dev-123",
        "user_code": "ABCD-1234",
        "verification_uri": "https://github.com/login/device",
        "expires_in": 900,
        "interval": 1
    }))
}

async fn access_token(
    State(f): State<Arc<Fake>>,
    Form(form): Form<HashMap<String, String>>,
) -> Json<Value> {
    f.forms.lock().push(form.clone());
    if form.get("grant_type").map(String::as_str) == Some("refresh_token") {
        return Json(
            f.refresh_answer
                .lock()
                .clone()
                .unwrap_or(json!({ "error": "bad_refresh_token" })),
        );
    }
    f.polls.lock().push(std::time::Instant::now());
    let mut q = f.device_answers.lock();
    let answer = if q.len() > 1 {
        q.pop_front().unwrap()
    } else {
        q.front().cloned().unwrap()
    };
    Json(answer)
}

async fn user() -> Json<Value> {
    Json(json!({ "login": "octo" }))
}

async fn installations() -> Json<Value> {
    Json(json!({ "installations": [
        { "id": 1, "repository_selection": "all", "account": { "login": "AcmeOrg" } },
        { "id": 2, "repository_selection": "selected", "account": { "login": "octo" } }
    ] }))
}

async fn installation_repos() -> Json<Value> {
    Json(json!({ "repositories": [ { "full_name": "octo/Covered" } ] }))
}

async fn fake_github() -> (String, Arc<Fake>) {
    let fake = Arc::new(Fake::default());
    let app = Router::new()
        .route("/login/device/code", post(device_code))
        .route("/login/oauth/access_token", post(access_token))
        .route("/user", get(user))
        .route("/user/installations", get(installations))
        .route(
            "/user/installations/2/repositories",
            get(installation_repos),
        )
        .with_state(Arc::clone(&fake));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    (url, fake)
}

/// Shared store so a test can look inside what the "Keychain" holds.
struct SharedStore(Arc<MemoryTokenStore>);
impl TokenStore for SharedStore {
    fn get(&self, a: &str) -> Result<Option<String>, String> {
        self.0.get(a)
    }
    fn set(&self, a: &str, v: &str) -> Result<(), String> {
        self.0.set(a, v)
    }
    fn delete(&self, a: &str) -> Result<(), String> {
        self.0.delete(a)
    }
}

fn app(url: &str, store: Arc<MemoryTokenStore>, client_id: &str) -> Arc<GitHubApp> {
    Arc::new(GitHubApp::new(
        None,
        AppConfig {
            client_id: client_id.into(),
            slug: "fondation-test".into(),
            app_name: "Fondation Test".into(),
        },
        Endpoints {
            web: url.into(),
            api: url.into(),
        },
        Box::new(SharedStore(store)),
        Duration::from_millis(20),
    ))
}

#[tokio::test]
async fn pending_then_slow_down_then_success_stores_the_session() {
    let (url, fake) = fake_github().await;
    *fake.device_answers.lock() = VecDeque::from(vec![
        json!({ "error": "authorization_pending" }),
        json!({ "error": "slow_down", "interval": 3 }),
        json!({ "error": "authorization_pending" }),
        json!({
            "access_token": "ghu_user", "expires_in": 28800,
            "refresh_token": "ghr_refresh", "refresh_token_expires_in": 15897600,
            "token_type": "bearer"
        }),
    ]);
    let store = Arc::new(MemoryTokenStore::default());
    let gh = app(&url, Arc::clone(&store), "Iv23test");
    let prompt = gh.start().await.unwrap();
    assert_eq!(prompt.user_code, "ABCD-1234");
    assert_eq!(prompt.verification_uri, "https://github.com/login/device");
    assert_eq!(gh.status()["pending"]["userCode"], "ABCD-1234");
    assert_eq!(
        gh.wait(Duration::from_millis(5)).await.unwrap(),
        None,
        "still pending"
    );
    gh.wait(Duration::from_secs(5))
        .await
        .unwrap()
        .expect("signed in");

    // slow_down raised the interval from 1 to 3 units: the gap after it is about 3 ticks.
    let polls = fake.polls.lock().clone();
    assert_eq!(polls.len(), 4);
    let gap_before = polls[1] - polls[0];
    let gap_after = polls[2] - polls[1];
    assert!(
        gap_after >= Duration::from_millis(55) && gap_after > gap_before,
        "{gap_before:?} {gap_after:?}"
    );

    let saved: AppSession =
        serde_json::from_str(&store.get("github.com").unwrap().unwrap()).unwrap();
    assert_eq!(saved.access_token, "ghu_user");
    assert_eq!(saved.refresh_token.as_deref(), Some("ghr_refresh"));
    assert_eq!(saved.login.as_deref(), Some("octo"));
    let s = gh.status();
    assert_eq!(s["signedIn"], true);
    assert_eq!(s["login"], "octo");
    assert!(s["pending"].is_null());
    assert!(
        !s.to_string().contains("ghu_user") && !s.to_string().contains("ghr_refresh"),
        "status leaks a token"
    );
    assert_eq!(gh.token().await.unwrap().as_deref(), Some("ghu_user"));
}

#[tokio::test]
async fn expired_and_denied_codes_end_the_sign_in() {
    let (url, fake) = fake_github().await;
    *fake.device_answers.lock() = VecDeque::from(vec![json!({ "error": "expired_token" })]);
    let gh = app(&url, Arc::new(MemoryTokenStore::default()), "Iv23test");
    gh.start().await.unwrap();
    let err = gh.wait(Duration::from_secs(5)).await.unwrap_err();
    assert_eq!(err.reason, "expired");
    assert_eq!(err.detail, "The sign-in code expired. Start again.");
    assert_eq!(gh.status()["lastFailure"]["reason"], "expired");

    *fake.device_answers.lock() = VecDeque::from(vec![json!({ "error": "access_denied" })]);
    gh.start().await.unwrap();
    let err = gh.wait(Duration::from_secs(5)).await.unwrap_err();
    assert_eq!(err.reason, "denied");
    assert_eq!(err.detail, "The sign-in was cancelled on GitHub.");
    assert_eq!(gh.status()["signedIn"], false);
}

#[tokio::test]
async fn cancel_and_newer_sign_in() {
    let (url, fake) = fake_github().await;
    *fake.device_answers.lock() = VecDeque::from(vec![json!({ "error": "authorization_pending" })]);
    let gh = app(&url, Arc::new(MemoryTokenStore::default()), "Iv23test");
    gh.start().await.unwrap();
    gh.cancel();
    let err = gh.wait(Duration::from_secs(1)).await.unwrap_err();
    assert_eq!(err.reason, "not-started");

    // A newer sign-in replaces the pending one.
    gh.start().await.unwrap();
    let first = gh.status()["pending"]["userCode"].clone();
    gh.start().await.unwrap();
    assert_eq!(gh.status()["pending"]["userCode"], first);
    gh.cancel();
}

#[tokio::test]
async fn unconfigured_or_refused_client_is_explicit() {
    let (url, _fake) = fake_github().await;
    let gh = app(&url, Arc::new(MemoryTokenStore::default()), "");
    let err = gh.start().await.unwrap_err();
    assert_eq!(err.reason, "unsupported");
    assert!(
        err.detail.starts_with("GitHub App not configured"),
        "{}",
        err.detail
    );

    let gh = app(&url, Arc::new(MemoryTokenStore::default()), "Iv23other");
    let err = gh.start().await.unwrap_err();
    assert_eq!(err.reason, "failed");
    assert_eq!(err.detail, "Unknown client.");
}

#[tokio::test]
async fn refresh_renews_or_signs_out() {
    let (url, fake) = fake_github().await;
    let store = Arc::new(MemoryTokenStore::default());
    let gh = app(&url, Arc::clone(&store), "Iv23test");
    let due = AppSession {
        access_token: "ghu_old".into(),
        access_token_expires_at: Some(0),
        refresh_token: Some("ghr_old".into()),
        refresh_token_expires_at: None,
        login: Some("octo".into()),
    };
    store
        .set("github.com", &serde_json::to_string(&due).unwrap())
        .unwrap();
    *fake.refresh_answer.lock() = Some(json!({
        "access_token": "ghu_new", "expires_in": 28800, "refresh_token": "ghr_new", "refresh_token_expires_in": 100000
    }));
    assert_eq!(gh.token().await.unwrap().as_deref(), Some("ghu_new"));
    let forms = fake.forms.lock().clone();
    let refresh = forms
        .iter()
        .find(|f| f.get("grant_type").map(String::as_str) == Some("refresh_token"))
        .unwrap();
    assert_eq!(
        refresh.get("refresh_token").map(String::as_str),
        Some("ghr_old")
    );
    let saved: AppSession =
        serde_json::from_str(&store.get("github.com").unwrap().unwrap()).unwrap();
    assert_eq!(saved.refresh_token.as_deref(), Some("ghr_new"));
    assert_eq!(saved.login.as_deref(), Some("octo"));

    // GitHub refuses the refresh token: the session is dropped.
    store
        .set("github.com", &serde_json::to_string(&due).unwrap())
        .unwrap();
    *fake.refresh_answer.lock() = Some(json!({ "error": "bad_refresh_token" }));
    assert_eq!(gh.token().await.unwrap(), None);
    assert!(store.get("github.com").unwrap().is_none());
}

#[tokio::test]
async fn installations_decide_which_credential_is_used() {
    let (url, _fake) = fake_github().await;
    let store = Arc::new(MemoryTokenStore::default());
    let gh = app(&url, Arc::clone(&store), "Iv23test");
    assert_eq!(gh.reach("acmeorg/anything").await, Reach::SignedOut);
    let s = AppSession {
        access_token: "ghu_app".into(),
        access_token_expires_at: None,
        refresh_token: None,
        refresh_token_expires_at: None,
        login: None,
    };
    store
        .set("github.com", &serde_json::to_string(&s).unwrap())
        .unwrap();
    assert_eq!(
        gh.reach("https://github.com/AcmeOrg/web.git").await,
        Reach::Covered
    );
    assert_eq!(gh.reach("octo/covered").await, Reach::Covered);
    assert_eq!(gh.reach("octo/private").await, Reach::NotCovered);
    assert_eq!(
        gh.credential_for("acmeorg/web").await,
        Credential::App("ghu_app".into())
    );
    assert_ne!(
        gh.credential_for("octo/private").await,
        Credential::App("ghu_app".into())
    );
    // The cached coverage now serves synchronous callers (`gh`).
    assert_eq!(
        gh.cached_app_token_for("acmeorg/web").as_deref(),
        Some("ghu_app")
    );
    assert_eq!(gh.cached_app_token_for("octo/private"), None);
}

#[tokio::test]
async fn http_routes_drive_the_whole_flow() {
    let (url, fake) = fake_github().await;
    *fake.device_answers.lock() = VecDeque::from(vec![
        json!({ "error": "authorization_pending" }),
        json!({ "access_token": "ghu_http", "expires_in": 28800, "refresh_token": "ghr_http" }),
    ]);
    let dir = tempfile::tempdir().unwrap();
    let gh = Arc::new(GitHubApp::new(
        Some(dir.path().join("github-app.json")),
        AppConfig::default(),
        Endpoints {
            web: url.clone(),
            api: url.clone(),
        },
        Box::new(MemoryTokenStore::default()),
        Duration::from_millis(20),
    ));
    let router = fondation_remote::github_app::router_with(Arc::clone(&gh));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
    let http = reqwest::Client::new();

    let s: Value = http
        .get(format!("{base}/api/github-app"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(s["configured"], false);
    let r = http
        .post(format!("{base}/api/github-app/sign-in"))
        .send()
        .await
        .unwrap();
    assert_eq!(r.status(), 412);
    let guide = http
        .get(format!("{base}/api/github-app/guide"))
        .send()
        .await
        .unwrap()
        .text()
        .await
        .unwrap();
    assert!(guide.contains("Enable Device Flow"));

    let r = http
        .put(format!("{base}/api/github-app/config"))
        .json(&json!({ "clientId": "Iv23test", "slug": "fondation-test", "appName": "Fondation Test" }))
        .send()
        .await
        .unwrap();
    assert_eq!(r.status(), 200);
    let s: Value = r.json().await.unwrap();
    assert_eq!(s["configured"], true);
    assert_eq!(
        s["installUrl"],
        format!("{url}/apps/fondation-test/installations/new")
    );
    assert!(dir.path().join("github-app.json").exists());

    let p: Value = http
        .post(format!("{base}/api/github-app/sign-in"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(p["userCode"], "ABCD-1234");
    let w: Value = http
        .post(format!("{base}/api/github-app/sign-in/wait"))
        .json(&json!({ "timeoutSecs": 5 }))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(w["status"], "signed-in");
    assert_eq!(w["github"]["login"], "octo");
    let r: Value = http
        .get(format!(
            "{base}/api/github-app/reach?repository=acmeorg/web"
        ))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(r["reach"], "covered");
    let s: Value = http
        .post(format!("{base}/api/github-app/sign-out"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(s["signedIn"], false);
}
