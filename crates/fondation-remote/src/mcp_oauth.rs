//! OAuth 2.1 client for remote MCP servers.
//!
//! The daemon holds every sign-in: it discovers the server's authorization server
//! (RFC 9728 protected resource metadata, then RFC 8414 / OpenID metadata), registers a
//! client itself (RFC 7591) or uses the manual "Client registration" from the server config,
//! builds a PKCE (S256) authorization URL, exchanges the pasted callback address for tokens,
//! refreshes them, and revokes them on sign out.
//!
//! Tokens live in `<data_dir>/mcp-oauth.json` (mode 0600). No route returns them: the API only
//! says whether a server is signed in. Logs and spans carry server names and outcomes, never a
//! code, verifier, token, secret or callback address.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use axum::extract::State;
use axum::http::StatusCode;
use axum::routing::{get, post};
use axum::{Json, Router};
use base64::Engine;
use fondation_protocol::McpServerConfig;
use parking_lot::Mutex;
use rand::RngCore;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use crate::{FondationRuntime, now_ms};

/// Where the browser lands after approving. Nothing listens there: the user pastes the
/// address of that page back.
pub const REDIRECT_URI: &str = "http://127.0.0.1:33418/callback";
const GRANTS_FILE: &str = "mcp-oauth.json";
const PENDING_TTL_MS: i64 = 15 * 60 * 1000;
const REFRESH_MARGIN_MS: i64 = 60 * 1000;

/// A sign-in the daemon holds for one server.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Default)]
pub struct Grant {
    pub issuer: String,
    pub resource: String,
    pub token_endpoint: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub revocation_endpoint: Option<String>,
    pub client_id: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub client_secret: String,
    /// "client_secret_basic" | "client_secret_post" | "none"
    #[serde(default)]
    pub auth_method: String,
    #[serde(default)]
    pub access_token: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub refresh_token: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_at_ms: Option<i64>,
    #[serde(default)]
    pub signed_in_at_ms: i64,
}

/// A client the daemon registered itself, reused across sign-ins with the same issuer.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
struct Registration {
    client_id: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    client_secret: String,
    #[serde(default)]
    auth_method: String,
}

#[derive(Debug, Default, Serialize, Deserialize)]
struct GrantsFile {
    #[serde(default)]
    grants: HashMap<String, Grant>,
    /// Keyed by issuer.
    #[serde(default)]
    registrations: HashMap<String, Registration>,
}

#[derive(Debug, Clone)]
struct Pending {
    server: String,
    state: String,
    verifier: String,
    grant: Grant,
    created_ms: i64,
}

/// Error safe to show: never carries the callback URL, codes or tokens.
#[derive(Debug, Clone, PartialEq)]
pub struct SignInError(pub String);

impl std::fmt::Display for SignInError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

fn err(msg: impl Into<String>) -> SignInError {
    SignInError(msg.into())
}

/// Daemon-side sign-in state for every MCP server.
pub struct McpOAuth {
    path: PathBuf,
    http: reqwest::Client,
    pending: Mutex<HashMap<String, Pending>>,
    file_lock: Mutex<()>,
    /// One refresh at a time: refresh tokens rotate, so a second concurrent refresh would
    /// present a spent token and lose the sign-in. Held by everything that writes a sign-in after
    /// it waited for the server, and by `rename`: tokens never land under a name that is gone.
    refresh_lock: tokio::sync::Mutex<()>,
}

/// What the Tools page shows for one server. Never a secret.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ServerSignIn {
    pub name: String,
    /// "signed-in" | "signed-out" | "no-sign-in" | "unreachable"
    pub sign_in: String,
    /// "turned-off" | "runs-locally" | "insecure-address" | "uses-headers"
    #[serde(skip_serializing_if = "Option::is_none")]
    pub unavailable: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub signed_in_at_ms: Option<i64>,
}

/// Result of probing an MCP server with or without a bearer token.
#[derive(Debug, Clone, Copy, PartialEq)]
enum Probe {
    Accepted,
    NeedsAuth,
    Unreachable,
}

impl McpOAuth {
    pub fn new(data_dir: &Path) -> Self {
        let http = reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .timeout(Duration::from_secs(10))
            .connect_timeout(Duration::from_secs(4))
            .user_agent("fondationd")
            .build()
            .unwrap_or_default();
        Self {
            path: data_dir.join(GRANTS_FILE),
            http,
            pending: Mutex::new(HashMap::new()),
            file_lock: Mutex::new(()),
            refresh_lock: tokio::sync::Mutex::new(()),
        }
    }

    fn load(&self) -> GrantsFile {
        std::fs::read(&self.path)
            .ok()
            .and_then(|b| serde_json::from_slice(&b).ok())
            .unwrap_or_default()
    }

    fn save(&self, f: &GrantsFile) -> std::io::Result<()> {
        let bytes = serde_json::to_vec(f)?;
        let tmp = self.path.with_extension("json.tmp");
        std::fs::write(&tmp, bytes)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(&tmp, std::fs::Permissions::from_mode(0o600));
        }
        std::fs::rename(&tmp, &self.path)
    }

    fn update<R>(&self, f: impl FnOnce(&mut GrantsFile) -> R) -> R {
        let _g = self.file_lock.lock();
        let mut file = self.load();
        let r = f(&mut file);
        if let Err(e) = self.save(&file) {
            tracing::error!(error = %e, "mcp_oauth_not_saved");
        }
        r
    }

    /// `update` that says when the file cannot be read or written; nothing changed then.
    fn try_update<R>(&self, f: impl FnOnce(&mut GrantsFile) -> R) -> std::io::Result<R> {
        let _g = self.file_lock.lock();
        let mut file = match std::fs::read(&self.path) {
            Ok(bytes) => serde_json::from_slice(&bytes)?,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => GrantsFile::default(),
            Err(e) => return Err(e),
        };
        let r = f(&mut file);
        self.save(&file)?;
        Ok(r)
    }

    pub fn grant(&self, server: &str) -> Option<Grant> {
        let _g = self.file_lock.lock();
        self.load().grants.get(server).cloned()
    }

    /// Drops a sign-in without calling the server (used when a config is removed offline).
    pub fn forget(&self, server: &str) {
        self.update(|f| f.grants.remove(server));
    }

    /// Renames the server `from` to `cfg`, whose configuration `save` renames. Its sign-in, and one
    /// that waits for its code, move too when they belong to the address of `cfg`. The sign-in is
    /// under both names while `save` runs, so a failure or a crash leaves the old server whole;
    /// what a crash leaves under a name without a server is dropped when a server takes that name.
    /// There is no `await` after the lock: a client that goes away does not stop it halfway.
    pub(crate) async fn rename<E>(
        &self,
        from: &str,
        cfg: &McpServerConfig,
        save: impl FnOnce() -> Result<(), E>,
    ) -> std::io::Result<Result<(), E>> {
        let _one = self.refresh_lock.lock().await;
        let to = cfg.name.as_str();
        let grant = self.grant(from).filter(|g| belongs(g, cfg));
        let known = self.grant(to);
        let put = |grant: Option<Grant>| {
            self.try_update(|f| match grant {
                Some(g) => f.grants.insert(to.to_string(), g),
                None => f.grants.remove(to),
            })
        };
        let copied = grant.is_some() || known.is_some();
        if copied {
            put(grant.clone())?;
        }
        if let Err(e) = save() {
            if copied && let Err(e) = put(known) {
                tracing::error!(server = to, error = %e, "mcp_oauth_not_saved");
            }
            return Ok(Err(e));
        }
        if grant.is_some() {
            self.forget(from);
        }
        let mut pending = self.pending.lock();
        if let Some(mut p) = pending.remove(from)
            && belongs(&p.grant, cfg)
        {
            p.server = to.to_string();
            pending.insert(to.to_string(), p);
        }
        Ok(Ok(()))
    }

    /// Step 1: the page to approve the sign-in on.
    pub async fn start(&self, cfg: &McpServerConfig) -> Result<String, SignInError> {
        let name = cfg.name.as_str();
        if cfg.transport != "http" {
            return Err(err(format!(
                "{name} runs on this machine and doesn't use a sign-in."
            )));
        }
        let resource = cfg.command_or_url.trim().to_string();
        let url =
            reqwest::Url::parse(&resource).map_err(|_| err(format!("{name} has no valid URL.")))?;
        if !secure_enough(&url) {
            return Err(err(format!(
                "Plain HTTP to another machine; Fondation won't send {name} a sign-in."
            )));
        }
        let manual = cfg
            .oauth
            .as_ref()
            .filter(|o| !o.client_id.trim().is_empty());

        // Protected resource metadata names the authorization server and the scopes.
        let prm = self.protected_resource_metadata(&url).await;
        let mut issuer = prm
            .as_ref()
            .and_then(|m| {
                m["authorization_servers"]
                    .as_array()?
                    .first()?
                    .as_str()
                    .map(String::from)
            })
            .unwrap_or_else(|| origin(&url));
        if let Some(i) = manual
            .and_then(|o| o.issuer.clone())
            .filter(|i| !i.trim().is_empty())
        {
            issuer = i.trim().to_string();
        }
        let issuer = issuer.trim_end_matches('/').to_string();
        let scope = prm
            .as_ref()
            .and_then(|m| m["scopes_supported"].as_array())
            .map(|a| {
                a.iter()
                    .filter_map(|v| v.as_str())
                    .collect::<Vec<_>>()
                    .join(" ")
            })
            .filter(|s| !s.is_empty());

        let meta = self
            .authorization_server_metadata(&issuer)
            .await
            .ok_or_else(|| err(format!("Couldn't find how to sign in to {name}.")))?;
        let auth_ep = meta["authorization_endpoint"]
            .as_str()
            .unwrap_or_default()
            .to_string();
        let mut token_ep = meta["token_endpoint"]
            .as_str()
            .unwrap_or_default()
            .to_string();
        if let Some(t) = manual
            .and_then(|o| o.token_endpoint.clone())
            .filter(|t| !t.trim().is_empty())
        {
            token_ep = t.trim().to_string();
        }
        for ep in [&auth_ep, &token_ep] {
            let ok = reqwest::Url::parse(ep)
                .map(|u| secure_enough(&u))
                .unwrap_or(false);
            if !ok {
                return Err(err(format!("Couldn't find how to sign in to {name}.")));
            }
        }
        if let Some(methods) = meta["code_challenge_methods_supported"].as_array()
            && !methods.iter().any(|m| m.as_str() == Some("S256"))
        {
            return Err(err(format!(
                "{name} doesn't support a secure sign-in (PKCE)."
            )));
        }
        let revocation = meta["revocation_endpoint"].as_str().map(String::from);
        let methods: Vec<String> = meta["token_endpoint_auth_methods_supported"]
            .as_array()
            .map(|a| {
                a.iter()
                    .filter_map(|v| v.as_str().map(String::from))
                    .collect()
            })
            .unwrap_or_default();

        let (client_id, client_secret, auth_method) = if let Some(o) = manual {
            // A client secret goes only to the issuer's origin or the exact token endpoint set here.
            let secret_ok = same_origin(&token_ep, &issuer)
                || o.token_endpoint.as_deref().map(str::trim) == Some(token_ep.as_str());
            let secret = if secret_ok {
                o.client_secret.clone()
            } else {
                String::new()
            };
            let method = if secret.is_empty() {
                "none"
            } else if methods.iter().any(|m| m == "client_secret_basic") || methods.is_empty() {
                "client_secret_basic"
            } else {
                "client_secret_post"
            };
            (o.client_id.trim().to_string(), secret, method.to_string())
        } else {
            let reg = self.registration(name, &issuer, &meta).await?;
            (reg.client_id, reg.client_secret, reg.auth_method)
        };

        let verifier = random_token(48);
        let challenge = pkce_challenge(&verifier);
        let state = random_token(16);
        let mut auth_url = reqwest::Url::parse(&auth_ep)
            .map_err(|_| err(format!("Couldn't find how to sign in to {name}.")))?;
        {
            let mut q = auth_url.query_pairs_mut();
            q.append_pair("response_type", "code")
                .append_pair("client_id", &client_id)
                .append_pair("redirect_uri", REDIRECT_URI)
                .append_pair("state", &state)
                .append_pair("code_challenge", &challenge)
                .append_pair("code_challenge_method", "S256")
                .append_pair("resource", &resource);
            if let Some(s) = &scope {
                q.append_pair("scope", s);
            }
        }
        let grant = Grant {
            issuer,
            resource,
            token_endpoint: token_ep,
            revocation_endpoint: revocation,
            client_id,
            client_secret,
            auth_method,
            ..Default::default()
        };
        let now = now_ms();
        let mut pending = self.pending.lock();
        pending.retain(|_, p| now - p.created_ms < PENDING_TTL_MS);
        pending.insert(
            name.to_string(),
            Pending {
                server: name.to_string(),
                state,
                verifier,
                grant,
                created_ms: now,
            },
        );
        tracing::info!(server = name, "mcp_oauth_sign_in_started");
        Ok(auth_url.to_string())
    }

    /// Step 2: the pasted address carries the code; exchange it and keep the tokens.
    pub async fn complete(&self, server: &str, callback_url: &str) -> Result<i64, SignInError> {
        let cb = reqwest::Url::parse(callback_url.trim()).map_err(|_| {
            err("This address has no sign-in code. Paste the full address of the page.")
        })?;
        let q: HashMap<String, String> = cb.query_pairs().into_owned().collect();
        let _one = self.refresh_lock.lock().await;
        let pending = self
            .pending
            .lock()
            .get(server)
            .cloned()
            .ok_or_else(|| err(format!("No sign-in to {server} is waiting. Start again.")))?;
        if now_ms() - pending.created_ms >= PENDING_TTL_MS {
            self.pending.lock().remove(server);
            return Err(err("This sign-in took too long. Start again."));
        }
        if let Some(st) = q.get("state")
            && st != &pending.state
        {
            return Err(err("This address belongs to another sign-in. Start again."));
        }
        if q.contains_key("error") {
            self.pending.lock().remove(server);
            return Err(err(format!("{server} didn't allow the sign-in.")));
        }
        let code = q.get("code").filter(|c| !c.is_empty()).ok_or_else(|| {
            err("This address has no sign-in code. Paste the full address of the page.")
        })?;
        let mut grant = pending.grant.clone();
        let form = vec![
            ("grant_type", "authorization_code".to_string()),
            ("code", code.clone()),
            ("redirect_uri", REDIRECT_URI.to_string()),
            ("code_verifier", pending.verifier.clone()),
            ("resource", grant.resource.clone()),
        ];
        let tokens = self
            .token_request(&grant, form)
            .await
            .map_err(|_| err(format!("{server} didn't accept the sign-in. Try again.")))?;
        apply_tokens(&mut grant, &tokens)
            .ok_or_else(|| err(format!("{server} didn't accept the sign-in. Try again.")))?;
        let now = now_ms();
        grant.signed_in_at_ms = now;
        self.pending.lock().remove(&pending.server);
        self.update(|f| f.grants.insert(server.to_string(), grant));
        tracing::info!(server, "mcp_oauth_signed_in");
        Ok(now)
    }

    /// A valid access token, refreshed first when it expires within a minute.
    pub async fn access_token(&self, server: &str) -> Option<String> {
        let grant = self.grant(server)?;
        let expiring = grant
            .expires_at_ms
            .is_some_and(|t| now_ms() + REFRESH_MARGIN_MS >= t);
        if !expiring {
            return Some(grant.access_token);
        }
        self.refresh(server).await.ok()
    }

    /// Uses the refresh token. On a refused refresh the sign-in is dropped.
    pub async fn refresh(&self, server: &str) -> Result<String, SignInError> {
        let before = self.grant(server).map(|g| g.access_token);
        let _one = self.refresh_lock.lock().await;
        let mut grant = self
            .grant(server)
            .ok_or_else(|| err(format!("{server} isn't signed in.")))?;
        if before.as_deref() != Some(grant.access_token.as_str()) {
            // Another caller refreshed while this one waited.
            return Ok(grant.access_token);
        }
        let Some(rt) = grant.refresh_token.clone() else {
            return Err(err(format!("{server} needs a new sign-in.")));
        };
        let form = vec![
            ("grant_type", "refresh_token".to_string()),
            ("refresh_token", rt),
            ("resource", grant.resource.clone()),
        ];
        match self.token_request(&grant, form).await {
            Ok(tokens) if apply_tokens(&mut grant, &tokens).is_some() => {
                let token = grant.access_token.clone();
                self.update(|f| f.grants.insert(server.to_string(), grant));
                tracing::info!(server, "mcp_oauth_token_refreshed");
                Ok(token)
            }
            Ok(_) | Err(TokenError::Refused) => {
                self.forget(server);
                tracing::warn!(server, "mcp_oauth_refresh_refused");
                Err(err(format!("{server} needs a new sign-in.")))
            }
            Err(TokenError::Unreachable) => Err(err(format!(
                "Couldn't reach {server} to renew its sign-in."
            ))),
        }
    }

    /// Revokes the tokens when the server allows it, then forgets them.
    pub async fn sign_out(&self, server: &str) -> Result<(), SignInError> {
        let _one = self.refresh_lock.lock().await;
        let Some(grant) = self.grant(server) else {
            return Ok(());
        };
        self.revoke(&grant).await;
        self.forget(server);
        tracing::info!(server, "mcp_oauth_signed_out");
        Ok(())
    }

    /// Drops the sign-in of `server`, and one that waits for its code, unless it belongs to the
    /// address of `cfg`. Forgotten at once; the old address hears of it in the background, since
    /// it may no longer answer.
    pub(crate) async fn drop_sign_in(
        self: &Arc<Self>,
        server: &str,
        cfg: Option<&McpServerConfig>,
    ) {
        let stays = |g: &Grant| cfg.is_some_and(|c| belongs(g, c));
        let left = self.grant(server).is_some_and(|g| !stays(&g));
        let waits = |p: &HashMap<String, Pending>| p.get(server).is_some_and(|p| !stays(&p.grant));
        if !left && !waits(&self.pending.lock()) {
            return;
        }
        let _one = self.refresh_lock.lock().await;
        let mut pending = self.pending.lock();
        if waits(&pending) {
            pending.remove(server);
        }
        drop(pending);
        let Some(grant) = self.grant(server).filter(|g| !stays(g)) else {
            return;
        };
        self.forget(server);
        tracing::info!(server, "mcp_oauth_signed_out");
        let oauth = Arc::clone(self);
        tokio::spawn(async move { oauth.revoke(&grant).await });
    }

    async fn revoke(&self, grant: &Grant) {
        if let Some(ep) = grant.revocation_endpoint.clone() {
            let mut hints: Vec<(&str, String)> = Vec::new();
            if let Some(rt) = &grant.refresh_token {
                hints.push(("refresh_token", rt.clone()));
            }
            hints.push(("access_token", grant.access_token.clone()));
            for (hint, token) in hints {
                let mut form = vec![("token", token), ("token_type_hint", hint.to_string())];
                let mut req = self.http.post(&ep);
                req = add_client_auth(req, grant, &mut form);
                let _ = req.form(&form).send().await;
            }
        }
    }

    /// Sign-in state of one configured server ("Check again").
    pub async fn status(&self, cfg: &McpServerConfig) -> ServerSignIn {
        let grant = self.grant(&cfg.name).filter(|g| belongs(g, cfg));
        let mut out = ServerSignIn {
            name: cfg.name.clone(),
            sign_in: "no-sign-in".into(),
            unavailable: None,
            signed_in_at_ms: grant.as_ref().map(|g| g.signed_in_at_ms),
        };
        if cfg.transport != "http" {
            out.unavailable = Some("runs-locally".into());
            return out;
        }
        let Ok(url) = reqwest::Url::parse(cfg.command_or_url.trim()) else {
            out.sign_in = "unreachable".into();
            return out;
        };
        if !cfg.enabled {
            out.unavailable = Some("turned-off".into());
        } else if !secure_enough(&url) {
            out.unavailable = Some("insecure-address".into());
        }
        if out.unavailable.is_some() {
            out.sign_in = if grant.is_some() {
                "signed-in"
            } else {
                "no-sign-in"
            }
            .into();
            return out;
        }
        if cfg
            .headers
            .keys()
            .any(|k| k.eq_ignore_ascii_case("authorization"))
            && grant.is_none()
        {
            out.unavailable = Some("uses-headers".into());
            return out;
        }
        if grant.is_some() {
            let token = self.access_token(&cfg.name).await;
            let mut probe = match &token {
                Some(t) => self.probe(&url, Some(t)).await,
                None => Probe::NeedsAuth,
            };
            if probe == Probe::NeedsAuth && token.is_some() {
                // A token the server stopped accepting: try one refresh.
                if let Ok(t) = self.refresh(&cfg.name).await {
                    probe = self.probe(&url, Some(&t)).await;
                }
            }
            out.signed_in_at_ms = self.grant(&cfg.name).map(|g| g.signed_in_at_ms);
            out.sign_in = match probe {
                Probe::Accepted => "signed-in",
                Probe::NeedsAuth => "signed-out",
                Probe::Unreachable => "unreachable",
            }
            .into();
            return out;
        }
        out.sign_in = match self.probe(&url, None).await {
            Probe::Accepted => "no-sign-in",
            Probe::NeedsAuth => "signed-out",
            Probe::Unreachable => "unreachable",
        }
        .into();
        out
    }

    /// Sends an MCP `initialize` and looks only at the status code.
    async fn probe(&self, url: &reqwest::Url, token: Option<&str>) -> Probe {
        let body = json!({
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": {
                "protocolVersion": "2025-06-18",
                "capabilities": {},
                "clientInfo": {"name": "fondationd", "version": env!("CARGO_PKG_VERSION")}
            }
        });
        let mut req = self
            .http
            .post(url.clone())
            .header("Accept", "application/json, text/event-stream")
            .header("MCP-Protocol-Version", "2025-06-18")
            .json(&body);
        if let Some(t) = token {
            req = req.bearer_auth(t);
        }
        match req.send().await {
            Ok(r) if r.status() == reqwest::StatusCode::UNAUTHORIZED => Probe::NeedsAuth,
            Ok(r) if r.status() == reqwest::StatusCode::FORBIDDEN && token.is_some() => {
                Probe::NeedsAuth
            }
            Ok(_) => Probe::Accepted,
            Err(_) => Probe::Unreachable,
        }
    }

    async fn get_json(&self, url: &str) -> Option<Value> {
        let r = self
            .http
            .get(url)
            .header("Accept", "application/json")
            .send()
            .await
            .ok()?;
        if !r.status().is_success() {
            return None;
        }
        r.json::<Value>().await.ok().filter(|v| v.is_object())
    }

    /// RFC 9728: the `resource_metadata` hint of a 401, then the well-known paths.
    async fn protected_resource_metadata(&self, url: &reqwest::Url) -> Option<Value> {
        let mut candidates = Vec::new();
        if let Ok(r) = self
            .http
            .post(url.clone())
            .header("Accept", "application/json, text/event-stream")
            .json(&json!({"jsonrpc": "2.0", "id": 0, "method": "ping"}))
            .send()
            .await
            && let Some(h) = r
                .headers()
                .get("www-authenticate")
                .and_then(|v| v.to_str().ok())
            && let Some(u) = auth_param(h, "resource_metadata")
        {
            candidates.push(u);
        }
        let o = origin(url);
        let path = url.path().trim_end_matches('/');
        if !path.is_empty() {
            candidates.push(format!("{o}/.well-known/oauth-protected-resource{path}"));
        }
        candidates.push(format!("{o}/.well-known/oauth-protected-resource"));
        for c in candidates {
            let ok = reqwest::Url::parse(&c)
                .map(|u| secure_enough(&u))
                .unwrap_or(false);
            if !ok {
                continue;
            }
            if let Some(v) = self.get_json(&c).await {
                return Some(v);
            }
        }
        None
    }

    /// RFC 8414, then OpenID Connect discovery, both with path insertion.
    async fn authorization_server_metadata(&self, issuer: &str) -> Option<Value> {
        let u = reqwest::Url::parse(issuer).ok()?;
        if !secure_enough(&u) {
            return None;
        }
        let o = origin(&u);
        let path = u.path().trim_end_matches('/');
        let candidates = if path.is_empty() {
            vec![
                format!("{o}/.well-known/oauth-authorization-server"),
                format!("{o}/.well-known/openid-configuration"),
            ]
        } else {
            vec![
                format!("{o}/.well-known/oauth-authorization-server{path}"),
                format!("{o}/.well-known/openid-configuration{path}"),
                format!("{o}{path}/.well-known/openid-configuration"),
            ]
        };
        for c in candidates {
            if let Some(v) = self.get_json(&c).await
                && v["authorization_endpoint"].is_string()
                && v["token_endpoint"].is_string()
            {
                return Some(v);
            }
        }
        None
    }

    /// RFC 7591 dynamic client registration, cached per issuer.
    async fn registration(
        &self,
        name: &str,
        issuer: &str,
        meta: &Value,
    ) -> Result<Registration, SignInError> {
        if let Some(r) = self.load().registrations.get(issuer).cloned() {
            return Ok(r);
        }
        let Some(ep) = meta["registration_endpoint"].as_str() else {
            return Err(err(format!(
                "{name} doesn't let Fondation register itself. Set Client registration to Manual."
            )));
        };
        let ok = reqwest::Url::parse(ep)
            .map(|u| secure_enough(&u))
            .unwrap_or(false);
        if !ok {
            return Err(err(format!("{name} refused to register this app.")));
        }
        let body = json!({
            "client_name": "Fondation",
            "redirect_uris": [REDIRECT_URI],
            "grant_types": ["authorization_code", "refresh_token"],
            "response_types": ["code"],
            "token_endpoint_auth_method": "none",
        });
        let resp = self
            .http
            .post(ep)
            .json(&body)
            .send()
            .await
            .map_err(|_| err(format!("{name} refused to register this app.")))?;
        if !resp.status().is_success() {
            return Err(err(format!("{name} refused to register this app.")));
        }
        let v: Value = resp
            .json()
            .await
            .map_err(|_| err(format!("{name} refused to register this app.")))?;
        let client_id = v["client_id"]
            .as_str()
            .filter(|s| !s.is_empty())
            .ok_or_else(|| err(format!("{name} refused to register this app.")))?
            .to_string();
        let client_secret = v["client_secret"].as_str().unwrap_or_default().to_string();
        let auth_method = v["token_endpoint_auth_method"]
            .as_str()
            .map(String::from)
            .unwrap_or_else(|| {
                if client_secret.is_empty() {
                    "none".into()
                } else {
                    "client_secret_basic".into()
                }
            });
        let reg = Registration {
            client_id,
            client_secret,
            auth_method,
        };
        let issuer = issuer.to_string();
        let saved = reg.clone();
        self.update(move |f| f.registrations.insert(issuer, saved));
        tracing::info!(server = name, "mcp_oauth_client_registered");
        Ok(reg)
    }

    async fn token_request(
        &self,
        grant: &Grant,
        mut form: Vec<(&str, String)>,
    ) -> Result<Value, TokenError> {
        let mut req = self
            .http
            .post(&grant.token_endpoint)
            .header("Accept", "application/json");
        req = add_client_auth(req, grant, &mut form);
        let resp = req
            .form(&form)
            .send()
            .await
            .map_err(|_| TokenError::Unreachable)?;
        if !resp.status().is_success() {
            return Err(TokenError::Refused);
        }
        resp.json::<Value>().await.map_err(|_| TokenError::Refused)
    }
}

enum TokenError {
    Refused,
    Unreachable,
}

fn add_client_auth(
    req: reqwest::RequestBuilder,
    grant: &Grant,
    form: &mut Vec<(&str, String)>,
) -> reqwest::RequestBuilder {
    if grant.client_secret.is_empty() || grant.auth_method == "none" {
        form.push(("client_id", grant.client_id.clone()));
        return req;
    }
    if grant.auth_method == "client_secret_post" {
        form.push(("client_id", grant.client_id.clone()));
        form.push(("client_secret", grant.client_secret.clone()));
        return req;
    }
    req.basic_auth(
        form_encode(&grant.client_id),
        Some(form_encode(&grant.client_secret)),
    )
}

/// RFC 6749 2.3.1: client id and secret are form-encoded before Basic auth.
fn form_encode(s: &str) -> String {
    reqwest::Url::parse_with_params("x:", &[("v", s)])
        .ok()
        .and_then(|u| u.query().map(|q| q.trim_start_matches("v=").to_string()))
        .unwrap_or_else(|| s.to_string())
}

fn apply_tokens(grant: &mut Grant, v: &Value) -> Option<()> {
    let access = v["access_token"].as_str().filter(|s| !s.is_empty())?;
    if let Some(t) = v["token_type"].as_str()
        && !t.eq_ignore_ascii_case("bearer")
    {
        return None;
    }
    grant.access_token = access.to_string();
    if let Some(r) = v["refresh_token"].as_str().filter(|s| !s.is_empty()) {
        grant.refresh_token = Some(r.to_string());
    }
    grant.expires_at_ms = v["expires_in"].as_i64().map(|s| now_ms() + s * 1000);
    Some(())
}

/// `https`, or plain `http` only to this machine.
pub fn secure_enough(u: &reqwest::Url) -> bool {
    match u.scheme() {
        "https" => true,
        "http" => matches!(
            u.host_str(),
            Some("127.0.0.1" | "localhost" | "[::1]" | "::1")
        ),
        _ => false,
    }
}

fn origin(u: &reqwest::Url) -> String {
    u.origin().ascii_serialization()
}

/// A sign-in belongs to the address it was made for, whatever the server is called.
fn belongs(grant: &Grant, cfg: &McpServerConfig) -> bool {
    cfg.transport == "http" && same_address(&grant.resource, &cfg.command_or_url)
}

/// The same scheme, host and port: another path is still the same server.
pub(crate) fn same_address(a: &str, b: &str) -> bool {
    a.trim() == b.trim() || same_origin(a.trim(), b.trim())
}

fn same_origin(a: &str, b: &str) -> bool {
    match (reqwest::Url::parse(a), reqwest::Url::parse(b)) {
        (Ok(a), Ok(b)) => a.origin() == b.origin(),
        _ => false,
    }
}

/// Reads `name="value"` from a `WWW-Authenticate` header.
fn auth_param(header: &str, name: &str) -> Option<String> {
    let idx = header.find(&format!("{name}="))?;
    let rest = &header[idx + name.len() + 1..];
    let v = if let Some(r) = rest.strip_prefix('"') {
        r.split('"').next()?
    } else {
        rest.split([',', ' ']).next()?
    };
    Some(v.to_string())
}

pub fn random_token(bytes: usize) -> String {
    let mut b = vec![0u8; bytes];
    rand::rngs::OsRng.fill_bytes(&mut b);
    base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(b)
}

pub fn pkce_challenge(verifier: &str) -> String {
    base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(Sha256::digest(verifier.as_bytes()))
}

// ── HTTP routes ──

#[derive(Clone)]
struct OAuthState {
    rt: Arc<FondationRuntime>,
    oauth: Arc<McpOAuth>,
}

#[derive(Deserialize)]
struct ServerInput {
    server: String,
}

#[derive(Deserialize)]
struct CompleteInput {
    server: String,
    callback_url: String,
}

type ApiResult = Result<Json<Value>, (StatusCode, Json<Value>)>;

fn api_err(code: StatusCode, server: &str, detail: impl Into<String>) -> (StatusCode, Json<Value>) {
    (
        code,
        Json(json!({ "server": server, "detail": detail.into() })),
    )
}

fn config(rt: &FondationRuntime, name: &str) -> Option<McpServerConfig> {
    rt.store
        .list_mcp_servers()
        .ok()?
        .into_iter()
        .find(|s| s.name == name)
}

/// One shared sign-in holder per data directory, so every router built for it agrees.
pub fn shared(data_dir: &Path) -> Arc<McpOAuth> {
    static ALL: std::sync::OnceLock<Mutex<HashMap<PathBuf, Arc<McpOAuth>>>> =
        std::sync::OnceLock::new();
    let map = ALL.get_or_init(|| Mutex::new(HashMap::new()));
    map.lock()
        .entry(data_dir.to_path_buf())
        .or_insert_with(|| Arc::new(McpOAuth::new(data_dir)))
        .clone()
}

pub fn mcp_oauth_router(rt: Arc<FondationRuntime>) -> Router {
    let oauth = shared(rt.store.data_dir());
    Router::new()
        .route("/api/mcp-oauth/servers", get(api_servers))
        .route("/api/mcp-oauth/check", post(api_check))
        .route("/api/mcp-oauth/sign-in/start", post(api_start))
        .route("/api/mcp-oauth/sign-in/complete", post(api_complete))
        .route("/api/mcp-oauth/sign-out", post(api_sign_out))
        .with_state(OAuthState { rt, oauth })
}

async fn api_servers(State(s): State<OAuthState>) -> Json<Value> {
    let cfgs = s.rt.store.list_mcp_servers().unwrap_or_default();
    let futs = cfgs.iter().map(|c| s.oauth.status(c));
    let servers = futures_util::future::join_all(futs).await;
    Json(json!({ "servers": servers }))
}

async fn api_check(State(s): State<OAuthState>, Json(i): Json<ServerInput>) -> ApiResult {
    let cfg = config(&s.rt, &i.server).ok_or_else(|| {
        api_err(
            StatusCode::NOT_FOUND,
            &i.server,
            format!("{} is not configured on this environment.", i.server),
        )
    })?;
    let span = tracing::info_span!("mcp_oauth.check", server = %i.server);
    let st = tracing::Instrument::instrument(s.oauth.status(&cfg), span).await;
    Ok(Json(serde_json::to_value(st).unwrap_or_default()))
}

async fn api_start(State(s): State<OAuthState>, Json(i): Json<ServerInput>) -> ApiResult {
    let cfg = config(&s.rt, &i.server).ok_or_else(|| {
        api_err(
            StatusCode::NOT_FOUND,
            &i.server,
            format!("{} is not configured on this environment.", i.server),
        )
    })?;
    let span = tracing::info_span!("mcp_oauth.sign_in_start", server = %i.server);
    let r = tracing::Instrument::instrument(s.oauth.start(&cfg), span).await;
    match r {
        Ok(url) => Ok(Json(
            json!({ "authorization_url": url, "redirect_uri": REDIRECT_URI, "signed_in_at_ms": null }),
        )),
        Err(e) => {
            tracing::warn!(server = %i.server, "mcp_oauth_sign_in_start_failed");
            Err(api_err(StatusCode::BAD_GATEWAY, &i.server, e.0))
        }
    }
}

async fn api_complete(State(s): State<OAuthState>, Json(i): Json<CompleteInput>) -> ApiResult {
    if config(&s.rt, &i.server).is_none() {
        return Err(api_err(
            StatusCode::NOT_FOUND,
            &i.server,
            format!("{} is no longer configured.", i.server),
        ));
    }
    let span = tracing::info_span!("mcp_oauth.sign_in_complete", server = %i.server);
    let r =
        tracing::Instrument::instrument(s.oauth.complete(&i.server, &i.callback_url), span).await;
    match r {
        Ok(at) => Ok(Json(json!({ "signed_in_at_ms": at }))),
        Err(e) => Err(api_err(StatusCode::BAD_REQUEST, &i.server, e.0)),
    }
}

async fn api_sign_out(State(s): State<OAuthState>, Json(i): Json<ServerInput>) -> ApiResult {
    let span = tracing::info_span!("mcp_oauth.sign_out", server = %i.server);
    tracing::Instrument::instrument(s.oauth.sign_out(&i.server), span)
        .await
        .map_err(|e| api_err(StatusCode::BAD_GATEWAY, &i.server, e.0))?;
    Ok(Json(json!({ "signed_out": i.server })))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pkce_challenge_matches_rfc7636_example() {
        // RFC 7636 appendix B.
        assert_eq!(
            pkce_challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"),
            "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
        );
        assert_eq!(random_token(48).len(), 64);
    }

    #[test]
    fn plain_http_only_to_this_machine() {
        let ok = |s: &str| secure_enough(&reqwest::Url::parse(s).unwrap());
        assert!(ok("https://mcp.example.com/mcp"));
        assert!(ok("http://127.0.0.1:9000/mcp"));
        assert!(ok("http://localhost:9000/mcp"));
        assert!(!ok("http://mcp.example.com/mcp"));
        assert!(!ok("ftp://127.0.0.1/"));
    }

    #[test]
    fn reads_resource_metadata_hint() {
        let h = r#"Bearer error="invalid_token", resource_metadata="http://127.0.0.1:1/.well-known/oauth-protected-resource/mcp""#;
        assert_eq!(
            auth_param(h, "resource_metadata").as_deref(),
            Some("http://127.0.0.1:1/.well-known/oauth-protected-resource/mcp")
        );
        assert_eq!(auth_param("Bearer realm=x", "resource_metadata"), None);
    }

    #[test]
    fn grants_file_is_private() {
        let dir = tempfile::tempdir().unwrap();
        let o = McpOAuth::new(dir.path());
        o.update(|f| {
            f.grants.insert(
                "x".into(),
                Grant {
                    access_token: "t".into(),
                    ..Default::default()
                },
            )
        });
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(dir.path().join(GRANTS_FILE))
                .unwrap()
                .permissions()
                .mode();
            assert_eq!(mode & 0o777, 0o600);
        }
        assert_eq!(o.grant("x").unwrap().access_token, "t");
        o.forget("x");
        assert!(o.grant("x").is_none());
    }
}
