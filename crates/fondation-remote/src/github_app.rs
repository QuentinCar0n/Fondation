//! Fondation's own GitHub App (`GitHubAppSignIn` and `GitHubAppAccess`,
//! packages/source-control-github/src/server).
//!
//! - Sign-in by the OAuth device flow of a GitHub App. The daemon asks GitHub for a code, the apps
//!   show and copy it, and the daemon polls GitHub itself: the sign-in finishes even when the app
//!   that started it quits (`authorization_pending`, `slow_down`, `expired_token`, `access_denied`).
//! - The user token and its refresh token live in the login Keychain (service
//!   `com.ultra.fondation.github-app`, account = host). They are never written in clear, never sent
//!   back to clients and never logged. Tokens are refreshed 5 minutes ahead of expiry.
//! - Installations of the app are read every 2 minutes; `gh` gets the app token (`GH_TOKEN`) only in
//!   repositories an installation covers, and keeps the user's own `gh` login or personal token
//!   elsewhere.
//! - Nothing is configured by default: the client id, slug and name come from
//!   `FONDATION_GITHUB_APP_*` or `<data dir>/github-app.json` (guide: docs/github-app.md).
//!
//! Test settings: `FONDATION_GITHUB_WEB_URL` / `FONDATION_GITHUB_API_URL` point the daemon at a fake
//! GitHub, `FONDATION_GITHUB_APP_MEMORY` (not empty) keeps tokens in memory instead of the Keychain and
//! `FONDATION_GITHUB_POLL_UNIT_MS` shortens GitHub's polling unit (1 s).

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use axum::extract::{Query, State};
use axum::http::{StatusCode, header};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use tokio::sync::watch;

use crate::FondationRuntime;

/// Setup guide served to the apps ("GitHub App not configured" links to it).
pub const GUIDE_MD: &str = include_str!("../../../docs/github-app.md");
pub const DEFAULT_APP_NAME: &str = "Fondation for GitHub";
pub const HOST: &str = "github.com";
pub const KEYCHAIN_SERVICE: &str = "com.ultra.fondation.github-app";
pub const REVOKE_URL: &str = "https://github.com/settings/apps/authorizations";
const REQUEST_TIMEOUT: Duration = Duration::from_secs(15);
const REFRESH_MARGIN_MS: i64 = 5 * 60 * 1000;
const COVERAGE_TTL: Duration = Duration::from_secs(120);
const COVERAGE_FAILURE_TTL: Duration = Duration::from_secs(30);
const PAGE_SIZE: usize = 100;
const MAX_PAGES: usize = 10;

fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

/// Short fingerprint of a token, so refused tokens can be remembered without keeping them.
fn fingerprint(token: &str) -> String {
    let digest = Sha256::digest(token.as_bytes());
    digest[..8].iter().map(|b| format!("{b:02x}")).collect()
}

// ── Configuration ──

/// The app the user created on github.com. Only public values: no secret, no private key.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AppConfig {
    #[serde(default)]
    pub client_id: String,
    #[serde(default)]
    pub slug: String,
    #[serde(default)]
    pub app_name: String,
}

impl AppConfig {
    fn trimmed(self) -> Self {
        Self {
            client_id: self.client_id.trim().to_string(),
            slug: self.slug.trim().trim_matches('/').to_string(),
            app_name: self.app_name.trim().to_string(),
        }
    }

    pub fn configured(&self) -> bool {
        !self.client_id.is_empty()
    }

    pub fn display_name(&self) -> String {
        if self.app_name.is_empty() {
            DEFAULT_APP_NAME.to_string()
        } else {
            self.app_name.clone()
        }
    }
}

/// Client ids are short ASCII (`Iv23li…`, `Iv1.…`); slugs are GitHub's lowercase-dash names.
pub fn validate_config(c: &AppConfig) -> Result<(), String> {
    let id_ok = c.client_id.len() <= 64
        && c.client_id
            .chars()
            .all(|ch| ch.is_ascii_alphanumeric() || ch == '.' || ch == '_' || ch == '-');
    if !id_ok {
        return Err("The client ID should look like Iv23li… (letters, digits, dots).".into());
    }
    let slug_ok = c.slug.len() <= 100
        && c.slug
            .chars()
            .all(|ch| ch.is_ascii_alphanumeric() || ch == '-' || ch == '_');
    if !slug_ok {
        return Err("The slug is the end of https://github.com/apps/<slug>.".into());
    }
    if c.app_name.chars().count() > 80 {
        return Err("The app name is at most 80 characters.".into());
    }
    Ok(())
}

/// Web and API roots of GitHub (a fake server in tests).
#[derive(Debug, Clone)]
pub struct Endpoints {
    pub web: String,
    pub api: String,
}

impl Default for Endpoints {
    fn default() -> Self {
        Self {
            web: "https://github.com".into(),
            api: "https://api.github.com".into(),
        }
    }
}

impl Endpoints {
    pub fn from_env() -> Self {
        let mut e = Self::default();
        if let Ok(v) = std::env::var("FONDATION_GITHUB_WEB_URL")
            && !v.trim().is_empty()
        {
            e.web = v.trim().trim_end_matches('/').to_string();
        }
        if let Ok(v) = std::env::var("FONDATION_GITHUB_API_URL")
            && !v.trim().is_empty()
        {
            e.api = v.trim().trim_end_matches('/').to_string();
        }
        e
    }
}

// ── Token storage ──

pub trait TokenStore: Send + Sync {
    fn get(&self, account: &str) -> Result<Option<String>, String>;
    fn set(&self, account: &str, value: &str) -> Result<(), String>;
    fn delete(&self, account: &str) -> Result<(), String>;
}

#[derive(Default)]
pub struct MemoryTokenStore(Mutex<HashMap<String, String>>);

impl TokenStore for MemoryTokenStore {
    fn get(&self, account: &str) -> Result<Option<String>, String> {
        Ok(self.0.lock().get(account).cloned())
    }
    fn set(&self, account: &str, value: &str) -> Result<(), String> {
        self.0.lock().insert(account.into(), value.into());
        Ok(())
    }
    fn delete(&self, account: &str) -> Result<(), String> {
        self.0.lock().remove(account);
        Ok(())
    }
}

/// Generic password of the login Keychain, service `com.ultra.fondation.github-app`.
#[cfg(all(target_os = "macos", not(test)))]
pub struct KeychainTokenStore;

#[cfg(all(target_os = "macos", not(test)))]
impl TokenStore for KeychainTokenStore {
    fn get(&self, account: &str) -> Result<Option<String>, String> {
        match security_framework::passwords::get_generic_password(KEYCHAIN_SERVICE, account) {
            Ok(bytes) => Ok(Some(String::from_utf8_lossy(&bytes).into_owned())),
            Err(e) if e.code() == -25300 => Ok(None),
            Err(e) => Err(format!("keychain: {}", e.code())),
        }
    }
    fn set(&self, account: &str, value: &str) -> Result<(), String> {
        security_framework::passwords::set_generic_password(
            KEYCHAIN_SERVICE,
            account,
            value.as_bytes(),
        )
        .map_err(|e| format!("keychain: {}", e.code()))
    }
    fn delete(&self, account: &str) -> Result<(), String> {
        match security_framework::passwords::delete_generic_password(KEYCHAIN_SERVICE, account) {
            Ok(()) => Ok(()),
            Err(e) if e.code() == -25300 => Ok(()),
            Err(e) => Err(format!("keychain: {}", e.code())),
        }
    }
}

/// The login Keychain on macOS. Never in a unit test; `.cargo/config.toml` gives the memory store
/// to the other tests and to the daemons they start.
fn default_store() -> Box<dyn TokenStore> {
    #[cfg(all(target_os = "macos", not(test)))]
    if std::env::var_os("FONDATION_GITHUB_APP_MEMORY").is_none_or(|v| v.is_empty()) {
        return Box::new(KeychainTokenStore);
    }
    Box::new(MemoryTokenStore::default())
}

/// What the Keychain item holds. Debug never prints the tokens.
#[derive(Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AppSession {
    pub access_token: String,
    /// Unix ms; None when the app hands out tokens that do not expire.
    pub access_token_expires_at: Option<i64>,
    pub refresh_token: Option<String>,
    pub refresh_token_expires_at: Option<i64>,
    #[serde(default)]
    pub login: Option<String>,
}

impl std::fmt::Debug for AppSession {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("AppSession")
            .field("access_token", &"<redacted>")
            .field("access_token_expires_at", &self.access_token_expires_at)
            .field(
                "refresh_token",
                &self.refresh_token.as_ref().map(|_| "<redacted>"),
            )
            .field("refresh_token_expires_at", &self.refresh_token_expires_at)
            .field("login", &self.login)
            .finish()
    }
}

// ── GitHub answers ──

/// GitHub answers both token grants with HTTP 200 and puts refusals in `error`.
#[derive(Debug, Default, Deserialize)]
struct TokenResponse {
    access_token: Option<String>,
    expires_in: Option<i64>,
    refresh_token: Option<String>,
    refresh_token_expires_in: Option<i64>,
    interval: Option<u64>,
    error: Option<String>,
    error_description: Option<String>,
}

#[derive(Debug, Default, Deserialize)]
struct DeviceCodeResponse {
    device_code: Option<String>,
    user_code: Option<String>,
    verification_uri: Option<String>,
    expires_in: Option<i64>,
    interval: Option<u64>,
    error: Option<String>,
    error_description: Option<String>,
}

/// The code the user types on GitHub.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SignInPrompt {
    pub user_code: String,
    pub verification_uri: String,
    pub expires_at: i64,
}

/// `SourceControlSignInError`: `unsupported`, `failed`, `expired`, `denied`, `cancelled`,
/// `not-started`, with the sentence the apps show.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct SignInFailure {
    pub reason: String,
    pub detail: String,
}

impl SignInFailure {
    fn new(reason: &str, detail: impl Into<String>) -> Self {
        Self {
            reason: reason.into(),
            detail: detail.into(),
        }
    }
}

/// Whether the app reaches a repository.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "kebab-case")]
pub enum Reach {
    Covered,
    NotCovered,
    SignedOut,
}

/// Which credential a GitHub request uses.
#[derive(Clone, PartialEq, Eq)]
pub enum Credential {
    /// The app's user token: an installation covers the repository.
    App(String),
    /// A personal token from the environment (`GH_TOKEN`, `GITHUB_TOKEN`).
    Personal(String),
    /// The `gh` CLI's own login.
    GhCli,
    None,
}

impl std::fmt::Debug for Credential {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Credential::App(_) => "App(<redacted>)",
            Credential::Personal(_) => "Personal(<redacted>)",
            Credential::GhCli => "GhCli",
            Credential::None => "None",
        })
    }
}

#[derive(Debug, Clone, Default)]
struct Coverage {
    accounts: HashSet<String>,
    repositories: HashSet<String>,
}

type Outcome = Option<Result<(), SignInFailure>>;

struct Pending {
    prompt: SignInPrompt,
    tx: Arc<watch::Sender<Outcome>>,
    rx: watch::Receiver<Outcome>,
    task: tokio::task::AbortHandle,
}

/// Callers may name a repository as a URL, `host/owner/name`, `git@host:owner/name.git` or `owner/name`.
pub fn owner_and_name(repository: &str) -> String {
    let lower = repository.trim().to_lowercase();
    let trimmed = lower.trim_end_matches('/');
    let trimmed = trimmed.strip_suffix(".git").unwrap_or(trimmed);
    let parts: Vec<&str> = trimmed
        .split(['/', ':'])
        .filter(|s| !s.is_empty())
        .collect();
    let n = parts.len();
    if n < 2 {
        return parts.join("/");
    }
    format!("{}/{}", parts[n - 2], parts[n - 1])
}

// ── Service ──

pub struct GitHubApp {
    config_path: Option<PathBuf>,
    file_config: Mutex<AppConfig>,
    env_config: AppConfig,
    endpoints: Endpoints,
    store: Box<dyn TokenStore>,
    http: reqwest::Client,
    /// GitHub's polling unit (1 s; shorter in tests).
    tick: Duration,
    pending: Mutex<HashMap<String, Pending>>,
    refused: Mutex<HashSet<String>>,
    coverage: Mutex<Option<(Instant, Option<Coverage>, bool)>>,
    refresh_lock: tokio::sync::Mutex<()>,
    last_failure: Mutex<Option<SignInFailure>>,
}

impl GitHubApp {
    pub fn new(
        config_path: Option<PathBuf>,
        env_config: AppConfig,
        endpoints: Endpoints,
        store: Box<dyn TokenStore>,
        tick: Duration,
    ) -> Self {
        let file_config = config_path
            .as_deref()
            .and_then(|p| std::fs::read_to_string(p).ok())
            .and_then(|raw| serde_json::from_str::<AppConfig>(&raw).ok())
            .map(AppConfig::trimmed)
            .unwrap_or_default();
        Self {
            config_path,
            file_config: Mutex::new(file_config),
            env_config: env_config.trimmed(),
            endpoints,
            store,
            http: reqwest::Client::builder()
                .timeout(REQUEST_TIMEOUT)
                .user_agent("fondation")
                .build()
                .unwrap_or_default(),
            tick,
            pending: Mutex::new(HashMap::new()),
            refused: Mutex::new(HashSet::new()),
            coverage: Mutex::new(None),
            refresh_lock: tokio::sync::Mutex::new(()),
            last_failure: Mutex::new(None),
        }
    }

    /// The daemon's instance: config file in the data dir, Keychain, real GitHub unless overridden.
    pub fn from_env(data_dir: &Path) -> Self {
        let env = |k: &str| std::env::var(k).unwrap_or_default();
        let tick = std::env::var("FONDATION_GITHUB_POLL_UNIT_MS")
            .ok()
            .and_then(|v| v.parse::<u64>().ok())
            .map(Duration::from_millis)
            .unwrap_or(Duration::from_secs(1));
        Self::new(
            Some(data_dir.join("github-app.json")),
            AppConfig {
                client_id: env("FONDATION_GITHUB_APP_CLIENT_ID"),
                slug: env("FONDATION_GITHUB_APP_SLUG"),
                app_name: env("FONDATION_GITHUB_APP_NAME"),
            },
            Endpoints::from_env(),
            default_store(),
            tick,
        )
    }

    /// Environment values win over the file, field by field.
    pub fn config(&self) -> AppConfig {
        let file = self.file_config.lock().clone();
        let pick = |e: &str, f: &str| {
            if e.is_empty() {
                f.to_string()
            } else {
                e.to_string()
            }
        };
        AppConfig {
            client_id: pick(&self.env_config.client_id, &file.client_id),
            slug: pick(&self.env_config.slug, &file.slug),
            app_name: pick(&self.env_config.app_name, &file.app_name),
        }
    }

    pub fn save_config(&self, next: AppConfig) -> Result<AppConfig, String> {
        let next = next.trimmed();
        validate_config(&next)?;
        if let Some(path) = &self.config_path {
            if let Some(dir) = path.parent() {
                std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
            }
            let raw = serde_json::to_string_pretty(&next).map_err(|e| e.to_string())?;
            std::fs::write(path, raw).map_err(|e| e.to_string())?;
        }
        let client_changed = self.file_config.lock().client_id != next.client_id;
        *self.file_config.lock() = next;
        if client_changed {
            // A session of another app cannot be refreshed by this client id.
            *self.coverage.lock() = None;
        }
        Ok(self.config())
    }

    pub fn install_url(&self) -> Option<String> {
        let slug = self.config().slug;
        (!slug.is_empty()).then(|| format!("{}/apps/{slug}/installations/new", self.endpoints.web))
    }

    fn not_configured(&self) -> SignInFailure {
        SignInFailure::new(
            "unsupported",
            format!(
                "GitHub App not configured. This server is not set up to sign in with {}.",
                self.config().display_name()
            ),
        )
    }

    // ── Session storage ──

    pub fn load_session(&self) -> Option<AppSession> {
        let raw = self.store.get(HOST).ok().flatten()?;
        serde_json::from_str(&raw).ok()
    }

    fn save_session(&self, session: &AppSession) -> Result<(), String> {
        let raw = serde_json::to_string(session).map_err(|e| e.to_string())?;
        self.store.set(HOST, &raw)
    }

    /// Writes `next` only while the stored session is still the one a refresh started from, so a
    /// sign-out or a newer sign-in during the request is not undone.
    fn replace_session(&self, from: &AppSession, next: Option<&AppSession>) -> bool {
        match self.load_session() {
            Some(cur) if cur.access_token == from.access_token => {}
            _ => return false,
        }
        let res = match next {
            Some(s) => self.save_session(s),
            None => self.store.delete(HOST),
        };
        res.is_ok()
    }

    pub fn sign_out(&self) -> Result<(), String> {
        *self.coverage.lock() = None;
        self.refused.lock().clear();
        self.store.delete(HOST)
    }

    pub fn signed_in(&self) -> bool {
        self.config().configured() && self.load_session().is_some()
    }

    // ── HTTP ──

    async fn post_form<T: for<'de> Deserialize<'de>>(
        &self,
        path: &str,
        form: &[(&str, &str)],
    ) -> Result<T, String> {
        let resp = self
            .http
            .post(format!("{}{path}", self.endpoints.web))
            .header(header::ACCEPT, "application/json")
            .form(form)
            .send()
            .await
            .map_err(|e| e.without_url().to_string())?;
        if !resp.status().is_success() {
            return Err(format!("HTTP {}", resp.status().as_u16()));
        }
        resp.json::<T>()
            .await
            .map_err(|e| e.without_url().to_string())
    }

    async fn api_get(&self, token: &str, path: &str) -> Result<Value, String> {
        let resp = self
            .http
            .get(format!("{}/{path}", self.endpoints.api))
            .header(header::ACCEPT, "application/vnd.github+json")
            .header("X-GitHub-Api-Version", "2022-11-28")
            .bearer_auth(token)
            .send()
            .await
            .map_err(|e| e.without_url().to_string())?;
        let status = resp.status();
        if status == reqwest::StatusCode::UNAUTHORIZED {
            self.refused.lock().insert(fingerprint(token));
        }
        if !status.is_success() {
            return Err(format!("HTTP {}", status.as_u16()));
        }
        resp.json::<Value>()
            .await
            .map_err(|e| e.without_url().to_string())
    }

    fn session_from(&self, now: i64, r: &TokenResponse, access: String) -> AppSession {
        let unit = self.tick.as_millis() as i64;
        AppSession {
            access_token: access,
            access_token_expires_at: r.expires_in.map(|s| now + s * unit),
            refresh_token: r.refresh_token.clone(),
            refresh_token_expires_at: r.refresh_token_expires_in.map(|s| now + s * unit),
            login: None,
        }
    }

    // ── Device flow ──

    /// Asks GitHub for a device code and polls for the token in a daemon task.
    pub async fn start(self: &Arc<Self>) -> Result<SignInPrompt, SignInFailure> {
        let cfg = self.config();
        if !cfg.configured() {
            return Err(self.not_configured());
        }
        let code: DeviceCodeResponse = self
            .post_form(
                "/login/device/code",
                &[("client_id", cfg.client_id.as_str())],
            )
            .await
            .map_err(|_| {
                SignInFailure::new(
                    "failed",
                    "The server could not reach GitHub to start the sign-in.",
                )
            })?;
        let (Some(device_code), Some(user_code), Some(verification_uri), Some(expires_in)) = (
            code.device_code,
            code.user_code,
            code.verification_uri,
            code.expires_in,
        ) else {
            return Err(SignInFailure::new(
                "failed",
                code.error_description.unwrap_or_else(|| {
                    format!(
                        "GitHub would not start the sign-in ({}).",
                        code.error.as_deref().unwrap_or("no reason given")
                    )
                }),
            ));
        };
        let expires_at = now_ms() + expires_in * self.tick.as_millis() as i64;
        let prompt = SignInPrompt {
            user_code,
            verification_uri,
            expires_at,
        };
        let (tx, rx) = watch::channel::<Outcome>(None);
        let tx = Arc::new(tx);
        let me = Arc::clone(self);
        let tx2 = Arc::clone(&tx);
        let client_id = cfg.client_id.clone();
        let interval = code.interval.unwrap_or(5);
        *self.last_failure.lock() = None;
        let task = tokio::spawn(async move {
            let res = me
                .poll(&client_id, &device_code, expires_at, interval)
                .await;
            match &res {
                Ok(()) => tracing::info!(host = HOST, "github_app_signed_in"),
                Err(f) => {
                    tracing::info!(host = HOST, reason = %f.reason, "github_app_sign_in_ended");
                    *me.last_failure.lock() = Some(f.clone());
                }
            }
            let _ = tx2.send(Some(res));
        })
        .abort_handle();
        let previous = self.pending.lock().insert(
            HOST.to_string(),
            Pending {
                prompt: prompt.clone(),
                tx,
                rx,
                task,
            },
        );
        if let Some(p) = previous {
            let _ = p.tx.send(Some(Err(SignInFailure::new(
                "failed",
                "A newer sign-in replaced this one.",
            ))));
            p.task.abort();
        }
        Ok(prompt)
    }

    async fn poll(
        &self,
        client_id: &str,
        device_code: &str,
        expires_at: i64,
        initial_interval: u64,
    ) -> Result<(), SignInFailure> {
        let expired = || SignInFailure::new("expired", "The sign-in code expired. Start again.");
        let mut interval = initial_interval.max(1);
        loop {
            tokio::time::sleep(self.tick * interval as u32).await;
            if now_ms() >= expires_at {
                return Err(expired());
            }
            let answer: Result<TokenResponse, String> = self
                .post_form(
                    "/login/oauth/access_token",
                    &[
                        ("client_id", client_id),
                        ("device_code", device_code),
                        ("grant_type", "urn:ietf:params:oauth:grant-type:device_code"),
                    ],
                )
                .await;
            // A dropped poll is retried on the next tick; the code stays valid until it expires.
            let Ok(r) = answer else { continue };
            if let Some(access) = r.access_token.clone() {
                let mut session = self.session_from(now_ms(), &r, access);
                session.login = self
                    .api_get(&session.access_token, "user")
                    .await
                    .ok()
                    .and_then(|v| v.get("login").and_then(Value::as_str).map(String::from));
                self.save_session(&session).map_err(|_| {
                    SignInFailure::new("failed", "The server could not save the sign-in.")
                })?;
                self.refused.lock().clear();
                *self.coverage.lock() = None;
                return Ok(());
            }
            match r.error.as_deref() {
                Some("authorization_pending") => continue,
                Some("slow_down") => {
                    interval = r.interval.unwrap_or(interval + 5);
                    continue;
                }
                Some("expired_token") => return Err(expired()),
                Some("access_denied") => {
                    return Err(SignInFailure::new(
                        "denied",
                        "The sign-in was cancelled on GitHub.",
                    ));
                }
                other => {
                    return Err(SignInFailure::new(
                        "failed",
                        r.error_description.unwrap_or_else(|| {
                            format!(
                                "GitHub refused the sign-in ({}).",
                                other.unwrap_or("no reason given")
                            )
                        }),
                    ));
                }
            }
        }
    }

    pub fn pending_prompt(&self) -> Option<SignInPrompt> {
        let map = self.pending.lock();
        let p = map.get(HOST)?;
        p.rx.borrow().is_none().then(|| p.prompt.clone())
    }

    /// Waits for the sign-in `start` began. Ok(None): still pending after `timeout`.
    pub async fn wait(&self, timeout: Duration) -> Result<Option<()>, SignInFailure> {
        let rx = self.pending.lock().get(HOST).map(|p| p.rx.clone());
        let Some(mut rx) = rx else {
            return Err(SignInFailure::new(
                "not-started",
                "No sign-in is in progress. Start again.",
            ));
        };
        let done = async {
            loop {
                if let Some(res) = rx.borrow().clone() {
                    return res;
                }
                if rx.changed().await.is_err() {
                    return Err(SignInFailure::new("failed", "The sign-in stopped."));
                }
            }
        };
        match tokio::time::timeout(timeout, done).await {
            Ok(res) => res.map(Some),
            Err(_) => Ok(None),
        }
    }

    pub fn cancel(&self) {
        if let Some(p) = self.pending.lock().remove(HOST) {
            if p.rx.borrow().is_none() {
                let _ = p.tx.send(Some(Err(SignInFailure::new(
                    "cancelled",
                    "The sign-in was cancelled.",
                ))));
            }
            p.task.abort();
        }
    }

    // ── Tokens ──

    fn is_fresh(s: &AppSession, now: i64) -> bool {
        s.access_token_expires_at
            .is_none_or(|exp| now < exp - REFRESH_MARGIN_MS)
    }

    fn is_refused(&self, token: &str) -> bool {
        self.refused.lock().contains(&fingerprint(token))
    }

    /// Marks `rejected` as refused by GitHub: the next `token` refreshes.
    pub fn invalidate(&self, rejected: &str) {
        if self
            .load_session()
            .is_some_and(|s| s.access_token == rejected)
        {
            self.refused.lock().insert(fingerprint(rejected));
        }
    }

    /// The signed-in access token, refreshed when due; None when not signed in.
    pub async fn token(&self) -> Result<Option<String>, String> {
        if !self.config().configured() {
            return Ok(None);
        }
        let Some(s) = self.load_session() else {
            return Ok(None);
        };
        if Self::is_fresh(&s, now_ms()) && !self.is_refused(&s.access_token) {
            return Ok(Some(s.access_token));
        }
        let _guard = self.refresh_lock.lock().await;
        // Another request may have refreshed while this one queued.
        let Some(cur) = self.load_session() else {
            return Ok(None);
        };
        let now = now_ms();
        if Self::is_fresh(&cur, now) && !self.is_refused(&cur.access_token) {
            return Ok(Some(cur.access_token));
        }
        let usable = (!self.is_refused(&cur.access_token)
            && cur.access_token_expires_at.is_none_or(|exp| now < exp))
        .then(|| cur.access_token.clone());
        // A refresh ahead of expiry that fails leaves the still-valid token in use.
        match self.refresh(&cur).await {
            Ok(v) => Ok(v),
            Err(e) => usable.map(Some).ok_or(e),
        }
    }

    async fn refresh(&self, session: &AppSession) -> Result<Option<String>, String> {
        let now = now_ms();
        let Some(refresh_token) = session
            .refresh_token
            .clone()
            .filter(|_| session.refresh_token_expires_at.is_none_or(|exp| exp > now))
        else {
            self.replace_session(session, None);
            return Ok(None);
        };
        let client_id = self.config().client_id;
        let r: TokenResponse = self
            .post_form(
                "/login/oauth/access_token",
                &[
                    ("client_id", client_id.as_str()),
                    ("grant_type", "refresh_token"),
                    ("refresh_token", refresh_token.as_str()),
                ],
            )
            .await
            .map_err(|e| {
                format!(
                    "Could not refresh the {} sign-in for {HOST} ({e}).",
                    self.config().display_name()
                )
            })?;
        if matches!(
            r.error.as_deref(),
            Some("bad_refresh_token") | Some("incorrect_client_credentials")
        ) {
            tracing::warn!(host = HOST, error = ?r.error, "github_app_refresh_refused");
            self.replace_session(session, None);
            return Ok(None);
        }
        let Some(access) = r.access_token.clone() else {
            return Err(format!(
                "GitHub did not refresh the sign-in ({}).",
                r.error.as_deref().unwrap_or("no token")
            ));
        };
        let mut next = self.session_from(now_ms(), &r, access);
        next.login = session.login.clone();
        if self.replace_session(session, Some(&next)) {
            tracing::info!(host = HOST, "github_app_token_refreshed");
            return Ok(Some(next.access_token));
        }
        // Signed out or signed in again meanwhile: serve whatever is stored now.
        Ok(self.load_session().map(|s| s.access_token))
    }

    /// Fresh token without network, for synchronous callers (`gh`). Starts a refresh in the
    /// background when the stored token is due.
    pub fn cached_token(self: &Arc<Self>) -> Option<String> {
        if !self.config().configured() {
            return None;
        }
        let s = self.load_session()?;
        if Self::is_fresh(&s, now_ms()) && !self.is_refused(&s.access_token) {
            return Some(s.access_token);
        }
        if let Ok(handle) = tokio::runtime::Handle::try_current() {
            let me = Arc::clone(self);
            handle.spawn(async move {
                let _ = me.token().await;
            });
        }
        None
    }

    // ── Installations ──

    async fn read_coverage(&self) -> Result<Option<Coverage>, String> {
        let Some(token) = self.token().await? else {
            return Ok(None);
        };
        let mut cov = Coverage::default();
        for page in 1..=MAX_PAGES {
            let v = self
                .api_get(
                    &token,
                    &format!("user/installations?per_page={PAGE_SIZE}&page={page}"),
                )
                .await?;
            let list = v
                .get("installations")
                .and_then(Value::as_array)
                .cloned()
                .unwrap_or_default();
            for inst in &list {
                let Some(login) = inst
                    .pointer("/account/login")
                    .and_then(Value::as_str)
                    .map(str::to_lowercase)
                else {
                    continue;
                };
                if inst.get("repository_selection").and_then(Value::as_str) == Some("all") {
                    cov.accounts.insert(login);
                    continue;
                }
                let id = inst.get("id").and_then(Value::as_i64).unwrap_or_default();
                let mut rpage = 1;
                loop {
                    // Past the cap the list is cut short; count the whole account as reached.
                    if rpage > MAX_PAGES {
                        cov.accounts.insert(login.clone());
                        break;
                    }
                    let r = self
                        .api_get(
                            &token,
                            &format!(
                                "user/installations/{id}/repositories?per_page={PAGE_SIZE}&page={rpage}"
                            ),
                        )
                        .await?;
                    let repos = r
                        .get("repositories")
                        .and_then(Value::as_array)
                        .cloned()
                        .unwrap_or_default();
                    for repo in &repos {
                        if let Some(full) = repo.get("full_name").and_then(Value::as_str) {
                            cov.repositories.insert(full.to_lowercase());
                        }
                    }
                    if repos.len() < PAGE_SIZE {
                        break;
                    }
                    rpage += 1;
                }
            }
            if list.len() < PAGE_SIZE {
                break;
            }
        }
        Ok(Some(cov))
    }

    fn cached_coverage(&self) -> Option<(Option<Coverage>, bool)> {
        let guard = self.coverage.lock();
        let (at, cov, ok) = guard.as_ref()?;
        let ttl = if *ok {
            COVERAGE_TTL
        } else {
            COVERAGE_FAILURE_TTL
        };
        (at.elapsed() < ttl).then(|| (cov.clone(), *ok))
    }

    /// `Err` when GitHub could not list the installations just now.
    async fn coverage(&self) -> Result<Option<Coverage>, ()> {
        if let Some((cov, ok)) = self.cached_coverage() {
            return if ok { Ok(cov) } else { Err(()) };
        }
        let read = self.read_coverage().await;
        let ok = read.is_ok();
        let cov = read.clone().unwrap_or(None);
        // Signed out is not cached: a sign-in must be seen at once.
        if !(ok && cov.is_none()) {
            *self.coverage.lock() = Some((Instant::now(), cov.clone(), ok));
        }
        if ok { Ok(cov) } else { Err(()) }
    }

    fn reach_in(cov: &Coverage, repository: &str) -> Reach {
        let repo = owner_and_name(repository);
        let owner = repo.split('/').next().unwrap_or_default();
        if cov.accounts.contains(owner) || cov.repositories.contains(&repo) {
            Reach::Covered
        } else {
            Reach::NotCovered
        }
    }

    /// Whether an installation covers `owner/name`. A failed check answers `covered`, so a
    /// GitHub hiccup does not nag the user.
    pub async fn reach(&self, repository: &str) -> Reach {
        if !self.config().configured() {
            return Reach::SignedOut;
        }
        match self.coverage().await {
            Err(()) => Reach::Covered,
            Ok(None) => Reach::SignedOut,
            Ok(Some(cov)) => Self::reach_in(&cov, repository),
        }
    }

    /// The credential for work pinned to one repository: the app's only where an installation is
    /// confirmed to cover it, else a personal token, else `gh`'s own login.
    pub async fn credential_for(&self, repository: &str) -> Credential {
        if self.config().configured()
            && matches!(self.coverage().await, Ok(Some(ref c)) if Self::reach_in(c, repository) == Reach::Covered)
            && let Ok(Some(t)) = self.token().await
        {
            return Credential::App(t);
        }
        fallback_credential()
    }

    /// Synchronous variant: uses only the cached coverage, refreshes it in the background.
    pub fn cached_app_token_for(self: &Arc<Self>, repository: &str) -> Option<String> {
        if !self.config().configured() || self.load_session().is_none() {
            return None;
        }
        match self.cached_coverage() {
            Some((Some(cov), true)) if Self::reach_in(&cov, repository) == Reach::Covered => {
                self.cached_token()
            }
            Some(_) => None,
            None => {
                if let Ok(handle) = tokio::runtime::Handle::try_current() {
                    let me = Arc::clone(self);
                    handle.spawn(async move {
                        let _ = me.coverage().await;
                    });
                }
                None
            }
        }
    }

    // ── Status ──

    pub fn status(&self) -> Value {
        let cfg = self.config();
        let session = if cfg.configured() {
            self.load_session()
        } else {
            None
        };
        let source = if !self.env_config.client_id.is_empty() {
            "environment"
        } else if !cfg.client_id.is_empty() {
            "file"
        } else {
            "none"
        };
        json!({
            "configured": cfg.configured(),
            "configSource": source,
            "appName": cfg.display_name(),
            "slug": cfg.slug,
            "clientId": cfg.client_id,
            "host": HOST,
            "installUrl": self.install_url(),
            "revokeUrl": REVOKE_URL,
            "verificationUri": format!("{}/login/device", self.endpoints.web),
            "guidePath": "docs/github-app.md",
            "signedIn": session.is_some(),
            "login": session.as_ref().and_then(|s| s.login.clone()),
            "accessTokenExpiresAt": session.as_ref().and_then(|s| s.access_token_expires_at),
            "pending": self.pending_prompt(),
            "lastFailure": self.last_failure.lock().clone(),
            "fallback": fallback_status(),
        })
    }
}

/// Personal token from the daemon environment, else `gh`.
pub fn fallback_credential() -> Credential {
    for k in ["GH_TOKEN", "GITHUB_TOKEN"] {
        if let Ok(v) = std::env::var(k)
            && !v.trim().is_empty()
        {
            return Credential::Personal(v.trim().to_string());
        }
    }
    if gh_path().is_some() {
        Credential::GhCli
    } else {
        Credential::None
    }
}

fn gh_path() -> Option<PathBuf> {
    let path = std::env::var("PATH").unwrap_or_default();
    std::env::split_paths(&path)
        .chain(
            ["/opt/homebrew/bin", "/usr/local/bin"]
                .iter()
                .map(PathBuf::from),
        )
        .map(|d| d.join("gh"))
        .find(|p| p.is_file())
}

fn fallback_status() -> Value {
    match fallback_credential() {
        Credential::Personal(_) => {
            json!({ "kind": "token", "detail": "Personal token (GH_TOKEN)" })
        }
        Credential::GhCli => json!({ "kind": "gh", "detail": "GitHub CLI login" }),
        _ => json!({ "kind": "none", "detail": "No GitHub credential on this server" }),
    }
}

// ── Daemon instance and `gh` hook ──

static APP: OnceLock<Arc<GitHubApp>> = OnceLock::new();

/// The daemon's GitHub App service (created on first use, data dir of the store).
pub fn global(rt: &FondationRuntime) -> Arc<GitHubApp> {
    Arc::clone(APP.get_or_init(|| {
        fondation_git::forge::set_gh_token_provider(gh_token_for_root);
        Arc::new(GitHubApp::from_env(rt.store.data_dir()))
    }))
}

/// `owner/name` of a checkout's `origin` when it points at github.com.
fn github_repository_of(root: &Path) -> Option<String> {
    let out = fondation_git::git_command(root)
        .args(["remote", "get-url", "origin"])
        .stdin(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .output()
        .ok()?;
    let url = String::from_utf8_lossy(&out.stdout).trim().to_lowercase();
    url.contains("github.com").then(|| owner_and_name(&url))
}

/// Token `gh` gets for a checkout: the app's, only where an installation covers the repository.
fn gh_token_for_root(root: &Path) -> Option<String> {
    let app = APP.get()?;
    if !app.config().configured() || app.load_session().is_none() {
        return None;
    }
    let repo = github_repository_of(root)?;
    app.cached_app_token_for(&repo)
}

// ── HTTP ──

fn failure_response(f: SignInFailure) -> Response {
    let status = match f.reason.as_str() {
        "unsupported" => StatusCode::PRECONDITION_FAILED,
        "not-started" => StatusCode::NOT_FOUND,
        "cancelled" | "denied" | "expired" => StatusCode::GONE,
        _ => StatusCode::BAD_GATEWAY,
    };
    (
        status,
        Json(json!({ "reason": f.reason, "detail": f.detail, "error": f.detail })),
    )
        .into_response()
}

async fn api_status(State(app): State<Arc<GitHubApp>>) -> Json<Value> {
    Json(app.status())
}

async fn api_put_config(State(app): State<Arc<GitHubApp>>, Json(cfg): Json<AppConfig>) -> Response {
    match app.save_config(cfg) {
        Ok(_) => Json(app.status()).into_response(),
        Err(e) => (StatusCode::BAD_REQUEST, Json(json!({ "error": e }))).into_response(),
    }
}

async fn api_start(State(app): State<Arc<GitHubApp>>) -> Response {
    match app.start().await {
        Ok(p) => Json(json!({
            "userCode": p.user_code,
            "verificationUri": p.verification_uri,
            "expiresAt": p.expires_at,
        }))
        .into_response(),
        Err(f) => failure_response(f),
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct WaitBody {
    timeout_secs: Option<u64>,
}

async fn api_wait(State(app): State<Arc<GitHubApp>>, body: Option<Json<WaitBody>>) -> Response {
    let secs = body
        .and_then(|b| b.0.timeout_secs)
        .unwrap_or(25)
        .clamp(1, 600);
    match app.wait(Duration::from_secs(secs)).await {
        Ok(Some(())) => {
            Json(json!({ "status": "signed-in", "github": app.status() })).into_response()
        }
        Ok(None) => {
            Json(json!({ "status": "pending", "pending": app.pending_prompt() })).into_response()
        }
        Err(f) => failure_response(f),
    }
}

async fn api_cancel(State(app): State<Arc<GitHubApp>>) -> Json<Value> {
    app.cancel();
    Json(app.status())
}

async fn api_sign_out(State(app): State<Arc<GitHubApp>>) -> Response {
    match app.sign_out() {
        Ok(()) => Json(app.status()).into_response(),
        Err(e) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({ "error": e })),
        )
            .into_response(),
    }
}

#[derive(Deserialize)]
struct ReachQuery {
    repository: String,
}

async fn api_reach(State(app): State<Arc<GitHubApp>>, Query(q): Query<ReachQuery>) -> Json<Value> {
    let reach = app.reach(&q.repository).await;
    Json(json!({ "repository": owner_and_name(&q.repository), "reach": reach }))
}

async fn api_guide() -> impl IntoResponse {
    (
        [(header::CONTENT_TYPE, "text/markdown; charset=utf-8")],
        GUIDE_MD,
    )
}

/// Router over an explicit service (tests mount a fake-GitHub instance).
pub fn router_with(app: Arc<GitHubApp>) -> Router {
    Router::new()
        .route("/api/github-app", get(api_status))
        .route("/api/github-app/config", axum::routing::put(api_put_config))
        .route("/api/github-app/sign-in", post(api_start))
        .route("/api/github-app/sign-in/wait", post(api_wait))
        .route("/api/github-app/sign-in/cancel", post(api_cancel))
        .route("/api/github-app/sign-out", post(api_sign_out))
        .route("/api/github-app/reach", get(api_reach))
        .route("/api/github-app/guide", get(api_guide))
        .with_state(app)
}

pub fn github_app_router(rt: Arc<FondationRuntime>) -> Router {
    router_with(global(&rt))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn repository_names_are_normalized() {
        assert_eq!(
            owner_and_name("https://github.com/Acme/Repo.git"),
            "acme/repo"
        );
        assert_eq!(owner_and_name("git@github.com:acme/repo.git"), "acme/repo");
        assert_eq!(owner_and_name("github.com/acme/repo/"), "acme/repo");
        assert_eq!(owner_and_name("acme/repo"), "acme/repo");
    }

    #[test]
    fn config_validation_and_env_precedence() {
        assert!(
            validate_config(&AppConfig {
                client_id: "Iv23liABC.def".into(),
                slug: "fondation-for-github".into(),
                app_name: "Fondation for GitHub".into(),
            })
            .is_ok()
        );
        assert!(
            validate_config(&AppConfig {
                client_id: "bad id".into(),
                ..Default::default()
            })
            .is_err()
        );
        assert!(
            validate_config(&AppConfig {
                slug: "a/b".into(),
                ..Default::default()
            })
            .is_err()
        );

        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("github-app.json");
        std::fs::write(
            &path,
            r#"{"clientId":"Iv1.file","slug":"file-slug","appName":"File"}"#,
        )
        .unwrap();
        let app = GitHubApp::new(
            Some(path.clone()),
            AppConfig {
                app_name: "Env Name".into(),
                ..Default::default()
            },
            Endpoints::default(),
            Box::new(MemoryTokenStore::default()),
            Duration::from_secs(1),
        );
        let c = app.config();
        assert_eq!(c.client_id, "Iv1.file");
        assert_eq!(c.app_name, "Env Name");
        assert_eq!(
            app.install_url().as_deref(),
            Some("https://github.com/apps/file-slug/installations/new")
        );
        app.save_config(AppConfig {
            client_id: " Iv23new ".into(),
            slug: "new-slug".into(),
            app_name: String::new(),
        })
        .unwrap();
        let saved: AppConfig =
            serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
        assert_eq!(saved.client_id, "Iv23new");
    }

    #[test]
    fn session_debug_never_prints_tokens() {
        let s = AppSession {
            access_token: "ghu_secret".into(),
            access_token_expires_at: Some(1),
            refresh_token: Some("ghr_secret".into()),
            refresh_token_expires_at: None,
            login: Some("octo".into()),
        };
        let d = format!("{s:?} {:?}", Credential::App("ghu_secret".into()));
        assert!(!d.contains("secret"), "{d}");
    }

    #[test]
    fn unconfigured_status_is_explicit() {
        let app = GitHubApp::new(
            None,
            AppConfig::default(),
            Endpoints::default(),
            Box::new(MemoryTokenStore::default()),
            Duration::from_secs(1),
        );
        let s = app.status();
        assert_eq!(s["configured"], false);
        assert_eq!(s["signedIn"], false);
        assert_eq!(s["appName"], DEFAULT_APP_NAME);
        assert!(s["installUrl"].is_null());
        assert!(
            app.not_configured()
                .detail
                .starts_with("GitHub App not configured")
        );
    }
}
