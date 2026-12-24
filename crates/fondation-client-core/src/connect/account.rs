//! Fondation Connect account: e-mail code sign-in, the device identity and certificate, the
//! machine list, push token registration, and the attach to a machine through the relay.
//! Wire shapes follow `AccountAPI.swift` and the service in `services/account`.
//!
//! Secrets live in the platform `SecureStore` only: `account_session` (tokens), `device_key`
//! (the device's private keys, never sent anywhere) and `device_cert` (the certificate the
//! account root issued to this device). None of them is ever logged.

use std::collections::HashMap;
use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, Weak};
use std::time::Duration;

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use zeroize::Zeroizing;

use super::certs::{self, ChainDevice, DeviceKeys};
use super::relay::{TokenSource, Tunnel, TunnelParams};
use crate::client::FondationClient;
use crate::error::{ClientError, error_from_response};
use crate::platform::SecureStore;
use crate::transport::HttpTransport;

pub(crate) const SESSION_KEY: &str = "account_session";
pub(crate) const DEVICE_KEY: &str = "device_key";
pub(crate) const DEVICE_CERT_KEY: &str = "device_cert";
/// Cache keys of Connect machines are `connect:<machine id>`.
pub(crate) const CONNECT_KEY_PREFIX: &str = "connect:";

/// One machine of the account, as the app lists it.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MachineView {
    pub id: String,
    pub name: String,
    pub online: bool,
}

/// Push service a token belongs to. The account service serves APNs today; FCM and WNS tokens
/// are sent with their platform and accepted once the service handles them.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum PushPlatform {
    Fcm,
    Wns,
    Apns,
}

impl PushPlatform {
    fn wire(self) -> &'static str {
        match self {
            PushPlatform::Fcm => "fcm",
            PushPlatform::Wns => "wns",
            PushPlatform::Apns => "apns",
        }
    }
}

/// The session the account service gave this device (`AccountSession` in Swift), plus where it
/// came from. Deliberately not `Debug`: it holds tokens.
#[derive(Clone, Serialize, Deserialize)]
pub(crate) struct AccountSession {
    pub service_url: String,
    pub access_token: String,
    pub refresh_token: String,
    pub expires_in: u64,
    pub account_id: String,
    pub device_id: String,
    pub device_status: String,
    #[serde(default)]
    pub approval_code: Option<String>,
    pub obtained_at_ms: i64,
}

impl AccountSession {
    /// Reads the service's session JSON (`access_token`, `refresh_token`, `expires_in`, ...).
    pub fn from_wire(service_url: &str, v: &Value, now_ms: i64) -> Result<Self, ClientError> {
        let text = |k: &str| v[k].as_str().map(str::to_string);
        let bad = || ClientError::Network {
            detail: "invalid session from the account service".into(),
        };
        Ok(Self {
            service_url: service_url.trim_end_matches('/').to_string(),
            access_token: text("access_token").ok_or_else(bad)?,
            refresh_token: text("refresh_token").ok_or_else(bad)?,
            expires_in: v["expires_in"].as_u64().unwrap_or(0),
            account_id: text("account_id").unwrap_or_default(),
            device_id: text("device_id").ok_or_else(bad)?,
            device_status: text("device_status").ok_or_else(bad)?,
            approval_code: text("approval_code"),
            obtained_at_ms: now_ms,
        })
    }

    pub fn access_expired(&self, now_ms: i64) -> bool {
        let age_s = (now_ms - self.obtained_at_ms).max(0) as u64 / 1000;
        age_s > self.expires_in.saturating_sub(60).max(30)
    }

    pub fn approved(&self) -> bool {
        self.device_status == "approved"
    }
}

fn now_ms() -> i64 {
    crate::cache::now_ms()
}

fn net(detail: &str) -> ClientError {
    ClientError::Network {
        detail: detail.to_string(),
    }
}

fn invalid_state(detail: &str) -> ClientError {
    ClientError::InvalidState {
        detail: detail.to_string(),
    }
}

fn trust(detail: &str) -> ClientError {
    ClientError::Trust {
        detail: detail.to_string(),
    }
}

/// The account service (and so the relay) is reached over https. Plain http is for a service
/// on this machine only (development and tests). Anything else is refused before a request.
pub(crate) fn require_secure_url(url: &str) -> Result<(), ClientError> {
    let parsed = reqwest::Url::parse(url).map_err(|_| net("invalid account service URL"))?;
    let local = matches!(
        parsed.host_str(),
        Some("localhost" | "127.0.0.1" | "[::1]" | "::1")
    );
    match parsed.scheme() {
        "https" => Ok(()),
        "http" if local => Ok(()),
        _ => Err(net("the account service URL must use https")),
    }
}

/// Sign-in name and platform of this device.
pub(super) fn device_label() -> (&'static str, &'static str) {
    if cfg!(target_os = "android") {
        ("Fondation for Android", "android")
    } else if cfg!(windows) {
        ("Fondation for Windows", "windows")
    } else {
        ("Fondation client", "linux")
    }
}

/// Everything account related that is shared between calls and the tunnel.
pub(crate) struct AccountAuth {
    store: Arc<dyn SecureStore>,
    http: reqwest::Client,
    /// Serializes key creation and token refresh: a refresh token may be used once.
    lock: tokio::sync::Mutex<()>,
    /// For the work that must end once started, see `whole`.
    me: Weak<Self>,
}

impl AccountAuth {
    pub fn new(store: Arc<dyn SecureStore>) -> Arc<Self> {
        let http = reqwest::Client::builder()
            .timeout(Duration::from_secs(20))
            // A redirect could carry the bearer token to another host.
            .redirect(reqwest::redirect::Policy::none())
            .build()
            .unwrap_or_default();
        Arc::new_cyclic(|me| Self {
            store,
            http,
            lock: tokio::sync::Mutex::new(()),
            me: me.clone(),
        })
    }

    /// Runs `work` to its end even when the caller goes away. A refresh token is worth one
    /// exchange: a call dropped between the exchange and the save would keep the used one, and
    /// the service ends the session at its second use. `work` takes the lock
    /// itself, so the next call waits for it.
    async fn whole<T, F>(
        &self,
        work: impl FnOnce(Arc<Self>) -> F + Send + 'static,
    ) -> Result<T, ClientError>
    where
        T: Send + 'static,
        F: Future<Output = Result<T, ClientError>> + Send + 'static,
    {
        let me = self.me.upgrade().ok_or(ClientError::Cancelled)?;
        // It fails when the runtime stops: the app is closing.
        let done = tokio::spawn(async move { work(me).await }).await;
        done.unwrap_or(Err(ClientError::Cancelled))
    }

    pub(super) fn session(&self) -> Option<AccountSession> {
        serde_json::from_str(&self.store.get(SESSION_KEY.into())?).ok()
    }

    /// `SecureStore::set` reports nothing: read the value back, so a store that drops writes
    /// is an error here and not a silent loss.
    fn set_checked(&self, key: &str, value: String) -> Result<(), ClientError> {
        self.store.set(key.into(), value.clone());
        if self.store.get(key.into()).as_deref() == Some(value.as_str()) {
            Ok(())
        } else {
            Err(invalid_state("the secure store did not keep the value"))
        }
    }

    fn save(&self, s: &AccountSession) -> Result<(), ClientError> {
        let json = serde_json::to_string(s).map_err(|_| net("session not serializable"))?;
        self.set_checked(SESSION_KEY, json)
    }

    fn cert_json(&self) -> serde_json::Map<String, Value> {
        self.store
            .get(DEVICE_CERT_KEY.into())
            .and_then(|v| serde_json::from_str::<Value>(&v).ok())
            .and_then(|v| v.as_object().cloned())
            .unwrap_or_default()
    }

    fn save_cert_json(&self, m: serde_json::Map<String, Value>) -> Result<(), ClientError> {
        self.set_checked(DEVICE_CERT_KEY, Value::Object(m).to_string())
    }

    /// Checks the root named by `GET /v1/devices` against the one pinned for this account, and
    /// pins it the first time. A different root is `RootChanged`: nothing is trusted. A pin that
    /// belongs to another account is never overwritten here (sign-in replaces it); that is an
    /// error. Read-modify-write of the pin: the caller holds `self.lock`.
    fn check_root_locked(&self, account_id: &str, devices: &Value) -> Result<(), ClientError> {
        let (root_id, root_sign) =
            root_of(devices).ok_or_else(|| trust("the account root does not verify"))?;
        let root_sign = certs::b64(&root_sign);
        let mut m = self.cert_json();
        if let Some(other) = m.get("account_id").and_then(Value::as_str)
            && other != account_id
        {
            return Err(invalid_state(
                "the pinned account root belongs to another account",
            ));
        }
        let pinned = (m.get("account_id").and_then(Value::as_str) == Some(account_id))
            .then(|| {
                (
                    m.get("root_device_id")
                        .and_then(Value::as_str)
                        .map(str::to_string),
                    m.get("root_sign_pub")
                        .and_then(Value::as_str)
                        .map(str::to_string),
                )
            })
            .and_then(|(a, b)| Some((a?, b?)));
        match pinned {
            Some((id, sign)) if id == root_id && sign == root_sign => Ok(()),
            Some(_) => Err(ClientError::RootChanged),
            None => {
                m.insert("account_id".into(), json!(account_id));
                m.insert("root_device_id".into(), json!(root_id));
                m.insert("root_sign_pub".into(), json!(root_sign));
                self.save_cert_json(m)
            }
        }
    }

    /// A stored value that cannot be decoded (a damaged one, or a format of an older build)
    /// is replaced by a new identity only while this install has no account session: a device
    /// that is signed in would lose its identity, so there it is an error that says what to do.
    pub(super) fn device_keys_locked(&self) -> Result<Arc<DeviceKeys>, ClientError> {
        match self.store.get(DEVICE_KEY.into()) {
            Some(v) => match DeviceKeys::from_store(&v) {
                Some(k) => Ok(Arc::new(k)),
                None if self.session().is_some() || !self.cert_json().is_empty() => {
                    Err(invalid_state(
                        "the stored device identity cannot be read: sign out and sign in again",
                    ))
                }
                None => self.generate_keys(),
            },
            None => self.generate_keys(),
        }
    }

    fn generate_keys(&self) -> Result<Arc<DeviceKeys>, ClientError> {
        let keys = DeviceKeys::generate()?;
        // Moved out of the wiping wrapper, not copied; read back to prove it was kept.
        let mut value = keys.to_store();
        self.store
            .set(DEVICE_KEY.into(), std::mem::take(&mut *value));
        let kept = self
            .store
            .get(DEVICE_KEY.into())
            .map(Zeroizing::new)
            .and_then(|v| DeviceKeys::from_store(&v));
        if kept.is_none_or(|k| k.device_id() != keys.device_id()) {
            return Err(invalid_state(
                "the secure store did not keep the device identity",
            ));
        }
        Ok(Arc::new(keys))
    }

    /// Forgets the account on this install: the session and the pinned root with the device
    /// certificate. The device key stays: it is this device's identity, so signing in again
    /// (to the same or another account) presents the same device instead of creating one more.
    /// Best effort at the service too (the session's tokens stop working there).
    pub async fn sign_out(&self) {
        let _g = self.lock.lock().await;
        if let Some(s) = self.session() {
            let _ = tokio::time::timeout(
                Duration::from_secs(5),
                self.call(
                    &s.service_url,
                    reqwest::Method::POST,
                    "v1/auth/logout",
                    Some(&s.access_token),
                    None,
                ),
            )
            .await;
        }
        self.store.remove(SESSION_KEY.into());
        self.store.remove(DEVICE_CERT_KEY.into());
    }

    /// One request to the account service. Error bodies map like the daemon's.
    async fn call(
        &self,
        service_url: &str,
        method: reqwest::Method,
        path: &str,
        token: Option<&str>,
        body: Option<&Value>,
    ) -> Result<Value, ClientError> {
        require_secure_url(service_url)?;
        let url = format!("{}/{}", service_url.trim_end_matches('/'), path);
        let mut req = self.http.request(method, url);
        if let Some(t) = token {
            req = req.bearer_auth(t);
        }
        if let Some(b) = body {
            req = req.json(b);
        }
        let resp = req.send().await.map_err(|e| ClientError::Network {
            detail: e.without_url().to_string(),
        })?;
        let status = resp.status();
        let bytes = resp.bytes().await.map_err(|e| ClientError::Network {
            detail: e.without_url().to_string(),
        })?;
        let parsed: Value = serde_json::from_slice(&bytes).unwrap_or(Value::Null);
        if !status.is_success() {
            return Err(account_error(status.as_u16(), &parsed));
        }
        Ok(parsed)
    }

    pub async fn request_code(&self, service_url: &str, email: &str) -> Result<(), ClientError> {
        let email = email.trim().to_lowercase();
        self.call(
            service_url,
            reqwest::Method::POST,
            "v1/auth/email/start",
            None,
            Some(&json!({ "email": email })),
        )
        .await
        .map(|_| ())
    }

    pub async fn sign_in_with_code(
        &self,
        service_url: &str,
        email: &str,
        code: &str,
        device_name: Option<String>,
    ) -> Result<(), ClientError> {
        require_secure_url(service_url)?;
        let _g = self.lock.lock().await;
        let keys = self.device_keys_locked()?;
        let email = email.trim().to_lowercase();
        let credential = format!("{email}:{}", code.replace(' ', "").trim());
        let (label, platform) = device_label();
        let name: String = device_name
            .as_deref()
            .map(str::trim)
            .filter(|n| !n.is_empty())
            .unwrap_or(label)
            .chars()
            .take(80)
            .collect();
        let body = json!({
            "email": email,
            "code": code.trim(),
            "device": keys.sign_in_payload(&credential, &name, platform),
        });
        let v = self
            .call(
                service_url,
                reqwest::Method::POST,
                "v1/auth/email/verify",
                None,
                Some(&body),
            )
            .await?;
        let session = AccountSession::from_wire(service_url, &v, now_ms())?;
        self.keep_session_locked(&session).await?;
        tracing::info!(approved = session.approved(), "account sign-in done");
        Ok(())
    }

    /// Keeps the session of a sign-in, then pins the account root when the device is approved.
    /// The caller holds `self.lock`.
    pub(super) async fn keep_session_locked(
        &self,
        session: &AccountSession,
    ) -> Result<(), ClientError> {
        // The pinned root and the certificate belong to one account: another account starts
        // clean, the same one keeps its pin.
        if self.cert_json().get("account_id").and_then(Value::as_str) != Some(&session.account_id) {
            self.store.remove(DEVICE_CERT_KEY.into());
        } else {
            // Same account: the pin stays, the certificate may have been issued again.
            let mut m = self.cert_json();
            m.remove("issuer");
            m.remove("cert_sig");
            self.save_cert_json(m)?;
        }
        self.save(session)?;
        if session.approved() {
            self.sync_device_cert(session).await?;
        }
        Ok(())
    }

    /// Pins the account root and keeps the certificate the root issued to this device
    /// (`device_cert`), once approved. A service that cannot be reached is not an error here
    /// (the next refresh tries again); a changed root or a store that drops writes is.
    async fn sync_device_cert(&self, s: &AccountSession) -> Result<(), ClientError> {
        let Ok(v) = self
            .call(
                &s.service_url,
                reqwest::Method::GET,
                "v1/devices",
                Some(&s.access_token),
                None,
            )
            .await
        else {
            return Ok(());
        };
        self.check_root_locked(&s.account_id, &v)?;
        let mine = v["devices"]
            .as_array()
            .and_then(|a| a.iter().find(|d| d["id"] == s.device_id.as_str()));
        if let Some(d) = mine
            && let (Some(issuer), Some(sig)) = (d["issuer"].as_str(), d["cert_sig"].as_str())
        {
            let mut m = self.cert_json();
            m.insert("issuer".into(), json!(issuer));
            m.insert("cert_sig".into(), json!(sig));
            self.save_cert_json(m)?;
        }
        Ok(())
    }

    /// Sticky: every later call fails the same way until the user signs out.
    fn keep_root_change(&self) {
        let mut m = self.cert_json();
        m.insert("root_changed".into(), json!(true));
        // A store that drops the write must not hide the error to act on.
        if let Err(save) = self.save_cert_json(m) {
            tracing::warn!(error = %save, "could not persist the root change");
        }
    }

    /// `check_root_locked` for a device list read outside the lock.
    pub(super) async fn check_root(
        &self,
        account_id: &str,
        devices: &Value,
    ) -> Result<(), ClientError> {
        let _g = self.lock.lock().await;
        // Signed out, or in as someone else, while the list came.
        if self.session().is_none_or(|s| s.account_id != account_id) {
            return Err(ClientError::Unauthorized);
        }
        let checked = self.check_root_locked(account_id, devices);
        if matches!(checked, Err(ClientError::RootChanged)) {
            self.keep_root_change();
        }
        checked
    }

    /// Serializes with every other change of the session and of the keys.
    pub(super) async fn hold(&self) -> tokio::sync::MutexGuard<'_, ()> {
        self.lock.lock().await
    }

    /// The identity of this device, when there is one. Never makes one.
    pub(super) async fn stored_keys(&self) -> Result<Arc<DeviceKeys>, ClientError> {
        let _g = self.lock.lock().await;
        self.store
            .get(DEVICE_KEY.into())
            .and_then(|v| DeviceKeys::from_store(&v))
            .map(Arc::new)
            .ok_or_else(|| {
                invalid_state(
                    "the stored device identity cannot be read: sign out and sign in again",
                )
            })
    }

    async fn refresh_locked(&self, s: &AccountSession) -> Result<AccountSession, ClientError> {
        let v = self
            .call(
                &s.service_url,
                reqwest::Method::POST,
                "v1/auth/refresh",
                None,
                Some(&json!({ "refresh_token": s.refresh_token })),
            )
            .await;
        let v = match v {
            Ok(v) => v,
            Err(ClientError::Unauthorized) => {
                // The refresh token is dead: the stored session is no use any more.
                self.store.remove(SESSION_KEY.into());
                return Err(ClientError::Unauthorized);
            }
            Err(e) => return Err(e),
        };
        let fresh = AccountSession::from_wire(&s.service_url, &v, now_ms())?;
        self.save(&fresh)?;
        // Every refresh of an approved device checks the root again (and keeps the certificate
        // current): a service that changed the root is noticed here, also by a running tunnel.
        if fresh.approved()
            && let Err(e) = self.sync_device_cert(&fresh).await
        {
            if matches!(e, ClientError::RootChanged) {
                self.keep_root_change();
            }
            return Err(e);
        }
        Ok(fresh)
    }

    /// A session whose access token is valid now. A device that is not approved yet refreshes
    /// on every call when `need_approved`: the approval shows up in the next session.
    pub async fn valid_session(&self, need_approved: bool) -> Result<AccountSession, ClientError> {
        self.whole(move |me| async move {
            let _g = me.lock.lock().await;
            me.valid_session_locked(need_approved).await
        })
        .await
    }

    async fn valid_session_locked(
        &self,
        need_approved: bool,
    ) -> Result<AccountSession, ClientError> {
        let s = self.session().ok_or(ClientError::Unauthorized)?;
        if self
            .cert_json()
            .get("root_changed")
            .and_then(Value::as_bool)
            == Some(true)
        {
            return Err(ClientError::RootChanged);
        }
        if s.access_expired(now_ms()) || (need_approved && !s.approved()) {
            return self.refresh_locked(&s).await;
        }
        Ok(s)
    }

    /// The session to try again with after the service refused `refused`: another call may have
    /// refreshed already, else it is refreshed now.
    pub(super) async fn session_after_refusal(
        &self,
        refused: &str,
    ) -> Result<AccountSession, ClientError> {
        let refused = refused.to_string();
        self.whole(move |me| async move {
            let _g = me.lock.lock().await;
            let current = me.session().ok_or(ClientError::Unauthorized)?;
            if current.access_token != refused {
                return Ok(current);
            }
            me.refresh_locked(&current).await
        })
        .await
    }

    pub(super) fn http(&self) -> &reqwest::Client {
        &self.http
    }

    /// An authenticated call; one refresh and retry on 401.
    pub async fn authed_json(
        &self,
        method: reqwest::Method,
        path: &str,
        body: Option<Value>,
        need_approved: bool,
    ) -> Result<Value, ClientError> {
        let s = self.valid_session(need_approved).await?;
        match self
            .call(
                &s.service_url,
                method.clone(),
                path,
                Some(&s.access_token),
                body.as_ref(),
            )
            .await
        {
            Err(ClientError::Unauthorized) => {
                let account = s.account_id;
                let s = self.session_after_refusal(&s.access_token).await?;
                // Signed in as someone else meanwhile: this call was not theirs.
                if s.account_id != account {
                    return Err(ClientError::Unauthorized);
                }
                self.call(
                    &s.service_url,
                    method,
                    path,
                    Some(&s.access_token),
                    body.as_ref(),
                )
                .await
            }
            other => other,
        }
    }
}

/// What `attach_via_connect` needs to open a tunnel, all read under one hold of the lock.
pub(crate) struct AttachPlan {
    pub service_url: String,
    pub account_id: String,
    pub host_noise_pub: [u8; 32],
    pub keys: Arc<DeviceKeys>,
}

impl AccountAuth {
    /// Machine list, device list, root pin check and host certificate check for `host_id`, as one
    /// step under the account lock: a sign-in as another account cannot slip in between the
    /// session being read and the pin being checked or written.
    pub async fn prepare_attach(&self, host_id: &str) -> Result<AttachPlan, ClientError> {
        let host_id = host_id.to_string();
        self.whole(move |me| async move { me.plan_attach(&host_id).await })
            .await
    }

    async fn plan_attach(&self, host_id: &str) -> Result<AttachPlan, ClientError> {
        let _g = self.lock.lock().await;
        let mut refreshed = false;
        let (s, hosts, devices) = loop {
            let s = self.valid_session_locked(true).await?;
            let get = |path: &'static str| {
                self.call(
                    &s.service_url,
                    reqwest::Method::GET,
                    path,
                    Some(&s.access_token),
                    None,
                )
            };
            match (get("v1/hosts").await, get("v1/devices").await) {
                (Ok(h), Ok(d)) => break (s, h, d),
                (Err(ClientError::Unauthorized), _) | (_, Err(ClientError::Unauthorized))
                    if !refreshed =>
                {
                    refreshed = true;
                    self.refresh_locked(&s).await?;
                }
                (Err(e), _) | (_, Err(e)) => return Err(e),
            }
        };
        let host = hosts["hosts"]
            .as_array()
            .and_then(|a| a.iter().find(|h| h["id"] == host_id))
            .ok_or(ClientError::Server {
                code: 404,
                detail: "unknown machine".into(),
            })?;
        self.check_root_locked(&s.account_id, &devices)?;
        let root = devices["root_device_id"].as_str().unwrap_or_default();
        let host_noise_pub = verified_host_noise(host, &devices, root)
            .ok_or_else(|| trust("the machine's certificate does not chain to the account root"))?;
        let keys = self.device_keys_locked()?;
        Ok(AttachPlan {
            service_url: s.service_url,
            account_id: s.account_id,
            host_noise_pub,
            keys,
        })
    }
}

/// The tokens of one tunnel: those of the account and the service it was opened for. After a
/// sign-in elsewhere the old service must not receive the new token.
struct TunnelTokens {
    auth: Arc<AccountAuth>,
    service_url: String,
    account_id: String,
}

impl TokenSource for TunnelTokens {
    fn token(&self) -> Pin<Box<dyn Future<Output = Result<String, ClientError>> + Send + '_>> {
        Box::pin(async move {
            let s = self.auth.valid_session(true).await?;
            if s.service_url != self.service_url || s.account_id != self.account_id {
                return Err(ClientError::Unauthorized);
            }
            Ok(s.access_token)
        })
    }
}

/// Account service errors: `{"error":{"code":..,"message":..}}` (or the same fields flat).
pub(crate) fn account_error(status: u16, body: &Value) -> ClientError {
    let inner = body.get("error").filter(|e| e.is_object()).unwrap_or(body);
    if status == 401 {
        return ClientError::Unauthorized;
    }
    let message = inner["message"].as_str().unwrap_or_default();
    if message.is_empty() {
        return error_from_response(status, body);
    }
    ClientError::Server {
        code: status,
        detail: message.to_string(),
    }
}

/// Hosts of the account listing (`GET /v1/hosts`).
pub(crate) fn machines_from(v: &Value) -> Vec<MachineView> {
    v["hosts"]
        .as_array()
        .map(|a| {
            a.iter()
                .filter_map(|h| {
                    Some(MachineView {
                        id: h["id"].as_str()?.to_string(),
                        name: h["name"].as_str().unwrap_or_default().to_string(),
                        online: h["online"].as_bool().unwrap_or(false),
                    })
                })
                .collect()
        })
        .unwrap_or_default()
}

/// The root device of a `GET /v1/devices` answer, if its own certificate (self-signed) checks
/// out: its id and signing key.
pub(crate) fn root_of(devices: &Value) -> Option<(String, Vec<u8>)> {
    let root_id = devices["root_device_id"].as_str()?;
    let d = devices["devices"]
        .as_array()?
        .iter()
        .find(|d| d["id"] == root_id && d["status"] == "approved")?;
    let noise = certs::unb64(d["noise_pub"].as_str()?)?;
    let sign = certs::unb64(d["sign_pub"].as_str()?)?;
    let sig = certs::unb64(d["cert_sig"].as_str()?)?;
    let ok = certs::device_id(&sign) == root_id
        && d["issuer"] == root_id
        && certs::verify(
            &sign,
            &certs::device_cert(root_id, &noise, &sign, root_id),
            &sig,
        );
    ok.then(|| (root_id.to_string(), sign))
}

/// Checks that the machine's certificate chains back to the account root and returns its
/// Noise public key. `devices` is the `GET /v1/devices` answer.
pub(crate) fn verified_host_noise(
    host: &Value,
    devices: &Value,
    root_device_id: &str,
) -> Option<[u8; 32]> {
    let noise = certs::unb64(host["noise_pub"].as_str()?)?;
    let sign = certs::unb64(host["sign_pub"].as_str()?)?;
    let issuer = host["issuer"].as_str()?;
    let sig = certs::unb64(host["cert_sig"].as_str()?)?;
    let id = host["id"].as_str()?;
    if certs::host_id(&sign) != id {
        return None;
    }
    let mut chain: HashMap<String, ChainDevice> = HashMap::new();
    for d in devices["devices"].as_array()? {
        if d["status"] != "approved" {
            continue;
        }
        let entry = (|| {
            Some(ChainDevice {
                id: d["id"].as_str()?.to_string(),
                noise: certs::unb64(d["noise_pub"].as_str()?)?,
                sign: certs::unb64(d["sign_pub"].as_str()?)?,
                issuer: d["issuer"].as_str()?.to_string(),
                cert_sig: certs::unb64(d["cert_sig"].as_str()?)?,
            })
        })();
        if let Some(e) = entry {
            chain.insert(e.id.clone(), e);
        }
    }
    chain.get(root_device_id)?;
    let issuer_dev = chain.get(issuer)?;
    if !certs::verify(
        &issuer_dev.sign,
        &certs::host_cert(id, &noise, &sign, issuer),
        &sig,
    ) || !certs::verify_chain(&chain, issuer, root_device_id)
    {
        return None;
    }
    <[u8; 32]>::try_from(noise.as_slice()).ok()
}

#[uniffi::export]
impl FondationClient {
    /// Asks the account service to e-mail a sign-in code to `email`. Not in the plan's
    /// interface list, but the app cannot call `account_sign_in_with_code` without it.
    pub async fn account_request_code(
        &self,
        service_url: String,
        email: String,
    ) -> Result<(), ClientError> {
        let auth = Arc::clone(&self.account);
        self.run(async move { auth.request_code(&service_url, &email).await })
            .await
    }

    /// Signs this device in with the code e-mailed to `email`. A root change noticed earlier
    /// (`root_changed` in the stored certificate) persists until `account_sign_out`: signing in
    /// to the same account again does not clear it. The first device of an account
    /// becomes its root; any later one stays pending until an approved device approves it.
    /// `device_name` is how the account lists this device (default: a label for the OS).
    pub async fn account_sign_in_with_code(
        &self,
        service_url: String,
        email: String,
        code: String,
        device_name: Option<String>,
    ) -> Result<(), ClientError> {
        let auth = Arc::clone(&self.account);
        self.run(async move {
            auth.sign_in_with_code(&service_url, &email, &code, device_name)
                .await
        })
        .await
    }

    /// This device's id in the signed-in account (what a machine names in a push request), or
    /// `None` without an account session. Reads the secure store only.
    pub fn account_device_id(&self) -> Option<String> {
        self.account.session().map(|s| s.device_id)
    }

    /// True when this device is signed in but not approved yet: `account_machines` answers
    /// `Server { code: 403 }` until an approved device of the account approves it. Reads the
    /// secure store only; the next account call refreshes the stored status.
    pub fn account_device_pending(&self) -> bool {
        self.account.session().is_some_and(|s| !s.approved())
    }

    /// The code to compare on the approving device while this device is pending, if the
    /// service gave one. Reads the secure store only.
    pub fn account_approval_code(&self) -> Option<String> {
        self.account
            .session()
            .filter(|s| !s.approved())
            .and_then(|s| s.approval_code)
    }

    /// The machines of the signed-in account.
    pub async fn account_machines(&self) -> Result<Vec<MachineView>, ClientError> {
        let auth = Arc::clone(&self.account);
        self.run(async move {
            let v = auth
                .authed_json(reqwest::Method::GET, "v1/hosts", None, true)
                .await?;
            Ok(machines_from(&v))
        })
        .await
    }

    /// Registers the push token of this install with the account service, with its platform.
    /// `sandbox` is true for an APNs development token (ignored for FCM and WNS). An empty
    /// token is refused: the service reads it as "forget my tokens".
    pub async fn register_push_token(
        &self,
        platform: PushPlatform,
        token: String,
        sandbox: bool,
    ) -> Result<(), ClientError> {
        if token.trim().is_empty() {
            return Err(ClientError::Server {
                code: 400,
                detail: "empty push token".into(),
            });
        }
        let auth = Arc::clone(&self.account);
        self.run(async move {
            auth.authed_json(
                reqwest::Method::POST,
                "v1/devices/push-token",
                Some(json!({ "token": token.trim(), "sandbox": sandbox, "platform": platform.wire() })),
                true,
            )
            .await
            .map(|_| ())
        })
        .await
    }

    /// Opens the relay tunnel to `machine_id` (an id from `account_machines`), does the Noise
    /// handshake, then serves the same HTTP and WebSocket transport as `attach` through it and
    /// loads the shell. Attaching elsewhere closes the tunnel.
    ///
    /// When the tunnel is up but the first shell load fails, the error is returned and the
    /// client stays attached through the tunnel: `start()` retries the load. A sign-out that
    /// happens while this call runs wins: the tunnel is dropped and `InvalidState` returned.
    pub async fn attach_via_connect(&self, machine_id: String) -> Result<(), ClientError> {
        // A sign-out from here on refuses the install below: its tunnel would outlive the
        // account.
        let epoch = self.account_epoch.load(std::sync::atomic::Ordering::SeqCst);
        let auth = Arc::clone(&self.account);
        let host_id = machine_id.clone();
        let tunnel = self
            .run(async move {
                let plan = auth.prepare_attach(&host_id).await?;
                let tokens: Arc<dyn TokenSource> = Arc::new(TunnelTokens {
                    auth,
                    service_url: plan.service_url.clone(),
                    account_id: plan.account_id,
                });
                Tunnel::start(TunnelParams {
                    service_url: plan.service_url,
                    host_id,
                    host_noise_pub: plan.host_noise_pub,
                    keys: plan.keys,
                    tokens,
                })
                .await
            })
            .await?;
        let identity = format!("{CONNECT_KEY_PREFIX}{machine_id}");
        let reason = tunnel.close_reason();
        // The watcher is bound to exactly this transport: if another attach replaces it, a late
        // end of this tunnel changes nothing.
        let transport = Arc::new(HttpTransport::via_tunnel(Arc::new(tunnel), &identity)?);
        self.watch_tunnel(reason, Arc::downgrade(&transport));
        self.attach_transport(transport, identity.clone(), vec![identity], Some(epoch))
            .await
    }

    /// Forgets the account on this device: the session, the pinned account root and the device
    /// certificate are removed (and the service is told, best effort). A Connect tunnel in use
    /// is closed. The device key is kept: it is this device's identity, so signing in again
    /// presents the same device. The cached shells and thread pages of the account's machines
    /// are deleted. Use this after `ClientError::RootChanged`, then sign in again.
    pub async fn account_sign_out(&self) -> Result<(), ClientError> {
        {
            // Under the lock `attach_transport` installs under: a tunnel installed before this
            // is dropped below, one that comes after is refused.
            let _transport = crate::client::lock(&self.transport);
            self.account_epoch
                .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        }
        self.drop_tunnel();
        // What was cached from the account's machines goes with the account.
        self.forget_cached(CONNECT_KEY_PREFIX, true);
        super::overview::forget_snapshot(std::path::Path::new(&self.data_dir));
        // The read state of its machines too: only those paired without it stay.
        let paired = crate::machines::paired(&*self.platform.secure_store);
        let paired: Vec<_> = paired.into_iter().map(|m| m.environment_id).collect();
        self.visits.keep_only(&paired);
        let auth = Arc::clone(&self.account);
        self.run(async move {
            auth.sign_out().await;
            Ok(())
        })
        .await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn session_json() -> Value {
        json!({
            "access_token": "at", "refresh_token": "rt", "expires_in": 900,
            "account_id": "acc", "device_id": "dev_x", "device_status": "pending",
            "approval_code": "AAAA-BBBB"
        })
    }

    #[test]
    fn session_parses_and_expires() {
        let s = AccountSession::from_wire("https://a.example/", &session_json(), 1_000).unwrap();
        assert_eq!(s.service_url, "https://a.example");
        assert!(!s.approved());
        assert_eq!(s.approval_code.as_deref(), Some("AAAA-BBBB"));
        // 900 s lifetime: stale after 840 s, not before.
        assert!(!s.access_expired(1_000 + 840_000));
        assert!(s.access_expired(1_000 + 841_000));
        // A clock that went back never panics.
        assert!(!s.access_expired(0));
        let mut v = session_json();
        v.as_object_mut().unwrap().remove("refresh_token");
        assert!(AccountSession::from_wire("https://a.example", &v, 0).is_err());
    }

    #[test]
    fn short_lifetimes_keep_a_30_second_floor() {
        let mut v = session_json();
        v["expires_in"] = json!(10);
        let s = AccountSession::from_wire("http://x", &v, 0).unwrap();
        assert!(!s.access_expired(30_000));
        assert!(s.access_expired(31_000));
    }

    #[test]
    fn service_errors_map() {
        assert!(matches!(
            account_error(
                401,
                &json!({"error":{"code":"auth_invalid","message":"Sign in."}})
            ),
            ClientError::Unauthorized
        ));
        assert!(matches!(
            account_error(403, &json!({"error":{"code":"device_pending","message":"Approve it."}})),
            ClientError::Server { code: 403, ref detail } if detail == "Approve it."
        ));
        assert!(matches!(
            account_error(400, &json!({"code":"bad","message":"flat"})),
            ClientError::Server { code: 400, ref detail } if detail == "flat"
        ));
        assert!(matches!(
            account_error(502, &Value::Null),
            ClientError::Server { code: 502, .. }
        ));
    }

    #[test]
    fn machines_list_parses() {
        let v = json!({"hosts":[
            {"id":"host_a","name":"Desk","online":true},
            {"id":"host_b","name":"Lab"},
            {"name":"no id"}
        ]});
        assert_eq!(
            machines_from(&v),
            vec![
                MachineView {
                    id: "host_a".into(),
                    name: "Desk".into(),
                    online: true
                },
                MachineView {
                    id: "host_b".into(),
                    name: "Lab".into(),
                    online: false
                },
            ]
        );
        assert!(machines_from(&json!({})).is_empty());
    }

    fn device_entry(k: &DeviceKeys, issuer: &DeviceKeys) -> Value {
        let id = k.device_id();
        let sig = issuer.sign(&certs::device_cert(
            &id,
            &k.noise_pub(),
            &k.sign_pub(),
            &issuer.device_id(),
        ));
        json!({
            "id": id, "status": "approved", "issuer": issuer.device_id(),
            "noise_pub": certs::b64(&k.noise_pub()), "sign_pub": certs::b64(&k.sign_pub()),
            "cert_sig": certs::b64(&sig),
        })
    }

    #[test]
    fn host_certificate_chain_is_verified() {
        let root = DeviceKeys::generate().unwrap();
        let phone = DeviceKeys::generate().unwrap();
        let host = DeviceKeys::generate().unwrap(); // stands in for the host's own keys
        let host_sign = host.sign_pub();
        let hid = certs::host_id(&host_sign);
        // The host is certified by the phone (an approved device), which the root certified.
        let sig = phone.sign(&certs::host_cert(
            &hid,
            &host.noise_pub(),
            &host_sign,
            &phone.device_id(),
        ));
        let host_json = json!({
            "id": hid, "noise_pub": certs::b64(&host.noise_pub()), "sign_pub": certs::b64(&host_sign),
            "issuer": phone.device_id(), "cert_sig": certs::b64(&sig),
        });
        let devices = json!({
            "root_device_id": root.device_id(),
            "devices": [device_entry(&root, &root), device_entry(&phone, &root)],
        });
        assert_eq!(
            verified_host_noise(&host_json, &devices, &root.device_id()),
            Some(host.noise_pub())
        );
        // A swapped Noise key (what a malicious relay would offer) breaks the certificate.
        let mut forged = host_json.clone();
        forged["noise_pub"] = json!(certs::b64(&[7u8; 32]));
        assert!(verified_host_noise(&forged, &devices, &root.device_id()).is_none());
        // A device that is not approved cannot issue.
        let mut revoked = devices.clone();
        revoked["devices"][1]["status"] = json!("revoked");
        assert!(verified_host_noise(&host_json, &revoked, &root.device_id()).is_none());
        // A wrong root id.
        assert!(verified_host_noise(&host_json, &devices, &phone.device_id()).is_none());
    }
}
