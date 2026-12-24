//! The channel with the machine: this device says what it shares, waits for requests, asks the
//! user, reads, and answers. Runs while the app is in front; the machine then sees it online.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use futures_util::FutureExt;
use serde_json::{Value, json};
use tokio::runtime::Handle;
use tokio::sync::{Notify, oneshot};
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;

use super::catalog::{ConnectorKind, KINDS};
use super::mail::MailConnector;
use super::passwords::{self, PasswordSource, PasswordTest, VaultSecret};
use super::request::{self, ConnectorDecision, ConnectorPrompt, Request};
use super::settings::{
    self, AllSettings, ConnectorAuthorization, ConnectorAvailability, ConnectorSettings,
    ConnectorStatus,
};
use super::tools::{self, ConnectorData, ConnectorRead};
use crate::client::{FondationClient, lock};
use crate::logic::calls::{Answer, DaemonCalls};
use crate::logic::drivers::Attached;
use crate::logic::fields::Fields;
use crate::logic::state::{DeviceState, StateError};
use crate::logic::{percent, swift};

const TIMEOUT_MS: u64 = 15_000;
const POLL_TIMEOUT_MS: u64 = 40_000;
const SECRETS_EVERY: Duration = Duration::from_secs(60);
const REGISTER_EVERY: Duration = Duration::from_secs(30);

/// The part of the app: the data of the system, and what the user sees. The core calls it on
/// threads of its own.
#[uniffi::export(with_foreign)]
pub trait ConnectorApp: Send + Sync {
    /// Whether the system has this data here. Not asked for the mail, the passwords and the
    /// finances.
    fn supports(&self, kind: ConnectorKind) -> bool;
    /// What the system allows now. For health, only whether it was refused for sure: the core
    /// knows if it was asked.
    fn authorization(&self, kind: ConnectorKind) -> ConnectorAuthorization;
    /// Read this, then call `DeviceConnectors::read_done` with the same id.
    fn on_read(&self, read_id: String, read: ConnectorRead);
    /// The view changed; when `ConnectorsView::prompt` is new, ask the user.
    fn on_change(&self);
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ConnectorDevice {
    /// Shown on the machine and to the agents.
    pub name: String,
    /// `android` or `windows`.
    pub platform: String,
}

/// A connector of another device, as the machine knows it.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct RemoteConnector {
    pub kind: String,
    pub enabled: bool,
    pub status: String,
    pub scope: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct RemoteConnectorDevice {
    pub device_id: String,
    pub name: String,
    pub platform: String,
    pub online: bool,
    pub connectors: Vec<RemoteConnector>,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ConnectorRow {
    pub kind: ConnectorKind,
    pub status: ConnectorStatus,
    pub settings: ConnectorSettings,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ConnectorsView {
    /// The machine took the last registration.
    pub linked: bool,
    /// Without the mail: `mail_connector_status` gives its state.
    pub rows: Vec<ConnectorRow>,
    pub vault: Vec<VaultSecret>,
    pub vault_enabled: bool,
    pub password_sources: Vec<PasswordSource>,
    pub other_devices: Vec<RemoteConnectorDevice>,
    /// The question to show now; the next one comes after its answer.
    pub prompt: Option<ConnectorPrompt>,
}

/// One access of an agent.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ConnectorLogEntry {
    pub id: String,
    pub at_ms: i64,
    pub outcome: String,
    pub thread_id: Option<String>,
    /// "Read 3 events · 2m ago · Plan my week".
    pub line: String,
}

#[derive(Default)]
struct Inner {
    settings: AllSettings,
    linked: bool,
    vault: Vec<VaultSecret>,
    vault_enabled: bool,
    sources: Vec<PasswordSource>,
    others: Vec<RemoteConnectorDevice>,
    prompts: Vec<Request>,
    waiting: HashMap<String, oneshot::Sender<ConnectorDecision>>,
    reading: HashMap<String, oneshot::Sender<ConnectorData>>,
    reads: u64,
    secrets_at: Option<Instant>,
    registered_at: Option<Instant>,
}

struct Channel {
    state: Arc<DeviceState>,
    app: Arc<dyn ConnectorApp>,
    device: ConnectorDevice,
    device_id: String,
    inner: Mutex<Inner>,
    /// Something changed: the loop does not wait.
    kicked: Notify,
}

fn health_reason(platform: &str) -> &'static str {
    if platform == "android" {
        "Health data is not available on this device."
    } else {
        "Health data lives on the iPhone. Connect Health from Fondation on your iPhone."
    }
}

type Calls = Arc<dyn DaemonCalls>;

impl Channel {
    fn availability(&self, kind: ConnectorKind) -> ConnectorAvailability {
        let reason = match kind {
            ConnectorKind::Email | ConnectorKind::Passwords => None,
            ConnectorKind::Finances => Some("FinanceKit is only available on iPhone."),
            kind if self.app.supports(kind) => None,
            ConnectorKind::Health => Some(health_reason(&self.device.platform)),
            _ => Some("This data is not available on this device."),
        };
        match reason {
            None => ConnectorAvailability::Available,
            Some(reason) => ConnectorAvailability::Unavailable {
                reason: reason.into(),
            },
        }
    }

    fn settings(&self, kind: ConnectorKind) -> ConnectorSettings {
        let inner = lock(&self.inner);
        inner.settings.get(&kind).cloned().unwrap_or_default()
    }

    fn status(&self, kind: ConnectorKind) -> ConnectorStatus {
        if kind == ConnectorKind::Passwords {
            return passwords_status(&lock(&self.inner));
        }
        let s = self.settings(kind);
        let availability = self.availability(kind);
        let known =
            kind != ConnectorKind::Email && availability == ConnectorAvailability::Available;
        let authorization = match kind {
            _ if !known => ConnectorAuthorization::NotDetermined,
            // The system does not say yes: having asked is all there is.
            ConnectorKind::Health => match self.app.authorization(kind) {
                ConnectorAuthorization::Denied => ConnectorAuthorization::Denied,
                _ if s.health_requested => ConnectorAuthorization::Authorized,
                _ => ConnectorAuthorization::NotDetermined,
            },
            _ => self.app.authorization(kind),
        };
        settings::status(availability, authorization, s.enabled)
    }

    fn view(&self) -> ConnectorsView {
        let rows = KINDS
            .into_iter()
            .filter(|k| *k != ConnectorKind::Email)
            .map(|kind| ConnectorRow {
                kind,
                status: self.status(kind),
                settings: self.settings(kind),
            })
            .collect();
        let inner = lock(&self.inner);
        ConnectorsView {
            linked: inner.linked,
            rows,
            vault: inner.vault.clone(),
            vault_enabled: inner.vault_enabled,
            password_sources: inner.sources.clone(),
            other_devices: inner.others.clone(),
            prompt: inner.prompts.first().map(request::prompt),
        }
    }

    fn change<T>(&self, f: impl FnOnce(&mut Inner) -> T) -> T {
        let out = f(&mut lock(&self.inner));
        self.app.on_change();
        out
    }

    /// Registers again soon.
    fn kick(&self) {
        lock(&self.inner).registered_at = None;
        self.kicked.notify_one();
    }

    fn update(&self, kind: ConnectorKind, s: ConnectorSettings) -> Result<(), StateError> {
        let all = {
            let mut inner = lock(&self.inner);
            inner.settings.insert(kind, s);
            inner.settings.clone()
        };
        settings::save(&self.state, &all)?;
        self.app.on_change();
        self.kick();
        Ok(())
    }

    fn path(&self, tail: &str) -> String {
        format!("/api/device-connectors/devices/{}{tail}", self.device_id)
    }

    fn registration(&self) -> String {
        let connectors: Vec<Value> = KINDS
            .into_iter()
            .filter(|k| *k != ConnectorKind::Passwords)
            .map(|kind| {
                let s = self.settings(kind);
                // The machine serves the mail itself: never asked to a device.
                let mail = kind == ConnectorKind::Email;
                let status = if mail {
                    "off"
                } else {
                    self.status(kind).wire()
                };
                let mut c = json!({"kind": kind.wire(), "enabled": s.enabled && !mail,
                    "status": status,
                    "precise": kind == ConnectorKind::Location && s.precise});
                if let Some(scope) = s.scope(kind) {
                    c["scope"] = scope.into();
                }
                c
            })
            .collect();
        json!({"name": self.device.name, "platform": self.device.platform,
            "connectors": connectors})
        .to_string()
    }

    async fn register(&self, c: &dyn DaemonCalls) -> bool {
        let body = Some(self.registration());
        // Marked before the call: a change during it registers again.
        lock(&self.inner).registered_at = Some(Instant::now());
        let answer = c.call("PUT", self.path(""), body, TIMEOUT_MS).await;
        let overview = swift::json_object(&answer.body).and_then(|o| {
            let f = Fields(&o);
            let devices = f.list("devices", remote_device)?;
            let vault = f.object("vault")?;
            vault.int("items")?;
            Some((devices, vault.flag("enabled")?))
        });
        self.change(|inner| {
            inner.linked = answer.status == 200;
            if !inner.linked {
                inner.registered_at = None;
            } else if let Some((devices, vault)) = overview {
                inner.others = devices;
                inner.others.retain(|d| d.device_id != self.device_id);
                inner.vault_enabled = vault;
            }
            inner.linked
        })
    }

    fn apply_vault(&self, answer: &Answer) -> Option<String> {
        match passwords::parse_vault(answer) {
            Ok((enabled, secrets)) => {
                self.change(|inner| {
                    inner.vault = secrets;
                    inner.vault_enabled = enabled;
                    inner.secrets_at = Some(Instant::now());
                });
                None
            }
            Err(e) => Some(e),
        }
    }

    fn apply_sources(&self, answer: &Answer) -> Option<String> {
        match passwords::parse_sources(answer) {
            Ok(sources) => {
                self.change(|inner| inner.sources = sources);
                None
            }
            Err(e) => Some(e),
        }
    }

    async fn refresh_secrets(&self, c: &dyn DaemonCalls) {
        let get = |tail: &str| {
            let path = format!("/api/device-connectors/{tail}");
            c.call("GET", path, None, TIMEOUT_MS)
        };
        self.apply_vault(&get("vault").await);
        self.apply_sources(&get("password-sources").await);
    }

    /// Something here can be asked: a connector, or a secret to approve.
    fn has_something_to_give(&self) -> bool {
        let inner = lock(&self.inner);
        let on = |(k, s): (&ConnectorKind, &ConnectorSettings)| {
            *k != ConnectorKind::Passwords && s.enabled
        };
        inner.settings.iter().any(on)
            || (inner.vault_enabled && !inner.vault.is_empty())
            || inner
                .sources
                .iter()
                .any(|s| s.id == "onepassword" && s.enabled)
    }

    async fn idle(&self, seconds: u64) {
        tokio::select! {
            _ = self.kicked.notified() => {}
            _ = tokio::time::sleep(Duration::from_secs(seconds)) => {}
        }
    }

    async fn run(self: Arc<Self>, c: Calls) {
        loop {
            // What was kicked before is in `registered_at`, read below.
            let _ = self.kicked.notified().now_or_never();
            let due = |at: Option<Instant>, every| at.is_none_or(|at| at.elapsed() > every);
            let (secrets, register) = {
                let inner = lock(&self.inner);
                (
                    due(inner.secrets_at, SECRETS_EVERY),
                    due(inner.registered_at, REGISTER_EVERY),
                )
            };
            if secrets {
                self.refresh_secrets(c.as_ref()).await;
            }
            if register && !self.register(c.as_ref()).await {
                self.idle(5).await;
                continue;
            }
            if !self.has_something_to_give() {
                self.idle(15).await;
                continue;
            }
            let poll = c.call(
                "GET",
                self.path("/poll?wait_ms=20000"),
                None,
                POLL_TIMEOUT_MS,
            );
            // A change is registered at once, beside the request that waits.
            let answer = {
                tokio::pin!(poll);
                loop {
                    tokio::select! {
                        answer = &mut poll => break answer,
                        _ = self.kicked.notified() => {
                            self.register(c.as_ref()).await;
                        }
                    }
                }
            };
            let requests = match answer.status {
                404 => {
                    lock(&self.inner).registered_at = None;
                    continue;
                }
                200 => request::parse(&answer.body),
                _ => None,
            };
            let Some(requests) = requests else {
                self.change(|inner| inner.linked = false);
                self.idle(3).await;
                continue;
            };
            for r in requests {
                tokio::spawn(Arc::clone(&self).handle(Arc::clone(&c), r));
            }
        }
    }

    async fn respond(&self, c: &dyn DaemonCalls, id: &str, mut body: Value) {
        body["device_id"] = self.device_id.clone().into();
        let id = percent::encode(id, "-._~");
        let path = format!("/api/device-connectors/requests/{id}/respond");
        c.call("POST", path, Some(body.to_string()), TIMEOUT_MS)
            .await;
    }

    async fn handle(self: Arc<Self>, c: Calls, r: Request) {
        let mut body = json!({});
        if r.approval {
            let (tx, rx) = oneshot::channel();
            self.change(|inner| {
                inner.waiting.insert(r.id.clone(), tx);
                inner.prompts.push(r.clone());
            });
            // The channel is gone: nobody will answer.
            let decision = rx.await.unwrap_or(ConnectorDecision::Deny);
            body["decision"] = decision.wire().into();
            if decision == ConnectorDecision::Deny {
                return self.respond(c.as_ref(), &r.id, body).await;
            }
        }
        // The user only approves a secret: the machine reads its value.
        if r.kind != Some(ConnectorKind::Passwords) {
            match self.read(&r).await {
                Ok(result) => body["result"] = result,
                Err(e) => body["error"] = e.into(),
            }
        }
        self.respond(c.as_ref(), &r.id, body).await;
    }

    async fn read(&self, r: &Request) -> Result<Value, String> {
        let off = || format!("This connector is off on {}.", self.device.name);
        let kind = r.kind.ok_or_else(off)?;
        if self.status(kind) != ConnectorStatus::Connected {
            return Err(off());
        }
        // The switch of one connector does not open another one.
        if tools::kind_of(&r.tool).is_some_and(|k| k != kind) {
            return Err(off());
        }
        self.run_tool(&r.tool, &r.args, &self.settings(kind)).await
    }

    async fn run_tool(
        &self,
        tool: &str,
        args: &serde_json::Map<String, Value>,
        s: &ConnectorSettings,
    ) -> Result<Value, String> {
        let now = chrono::Utc::now().timestamp_millis();
        let read = tools::plan(tool, args, s, now, &chrono::Local)?;
        let (tx, rx) = oneshot::channel();
        let id = {
            let mut inner = lock(&self.inner);
            inner.reads += 1;
            let id = inner.reads.to_string();
            inner.reading.insert(id.clone(), tx);
            id
        };
        self.app.on_read(id, read.clone());
        let data = rx.await.map_err(|_| "The read was stopped.".to_string())?;
        tools::result(&read, data, s, &chrono::Local)
    }
}

fn passwords_status(inner: &Inner) -> ConnectorStatus {
    let external: Vec<_> = inner
        .sources
        .iter()
        .filter(|s| s.id != "vault" && s.enabled)
        .collect();
    let vault_on = inner.vault_enabled && !inner.vault.is_empty();
    if !vault_on && external.is_empty() {
        return if inner.vault.is_empty() {
            ConnectorStatus::SetUp
        } else {
            ConnectorStatus::Off
        };
    }
    let vault = if vault_on {
        inner.vault.len() as u32
    } else {
        0
    };
    let items = external.iter().filter(|s| s.is_connected());
    match vault + items.filter_map(|s| s.items).sum::<u32>() {
        0 => ConnectorStatus::Connected,
        count => ConnectorStatus::Items { count },
    }
}

fn remote_device(f: Fields) -> Option<RemoteConnectorDevice> {
    Some(RemoteConnectorDevice {
        device_id: f.text("device_id")?,
        name: f.text("name")?,
        platform: f.text("platform")?,
        online: f.flag("online")?,
        connectors: f.list("connectors", |f| {
            Some(RemoteConnector {
                kind: f.text("kind")?,
                enabled: f.flag("enabled")?,
                status: f.text("status")?,
                scope: f.text("scope"),
            })
        })?,
    })
}

fn log_entry(f: Fields, now_ms: i64) -> Option<ConnectorLogEntry> {
    let at_ms = f.int("at_ms")?;
    let mut parts = vec![f.text("summary")?, connector_ago(at_ms, now_ms)];
    parts.extend(f.text("thread_title").filter(|t| !t.is_empty()));
    Some(ConnectorLogEntry {
        id: f.text("id")?,
        at_ms,
        outcome: f.text("outcome")?,
        thread_id: f.text("thread_id"),
        line: parts.join(" · "),
    })
}

/// "just now", "2m ago", "3h ago", "1d ago".
#[uniffi::export]
pub fn connector_ago(at_ms: i64, now_ms: i64) -> String {
    match ((now_ms - at_ms) / 1000).max(0) {
        0..60 => "just now".into(),
        s @ 60..3600 => format!("{}m ago", s / 60),
        s @ 3600..86_400 => format!("{}h ago", s / 3600),
        s => format!("{}d ago", s / 86_400),
    }
}

/// One for the app. `start` when the app comes in front and each time the client is attached to
/// another machine; `stop` when a phone leaves the screen (a computer keeps it while it runs).
#[derive(uniffi::Object)]
pub struct DeviceConnectors {
    client: Arc<FondationClient>,
    channel: Arc<Channel>,
    running: Mutex<Option<CancellationToken>>,
}

impl DeviceConnectors {
    async fn call(
        &self,
        method: &'static str,
        tail: String,
        body: Option<Value>,
        timeout_ms: u64,
    ) -> Answer {
        let calls = Attached::new(&self.client);
        let path = format!("/api/device-connectors/{tail}");
        let body = body.map(|b| b.to_string());
        let ask = async move { Ok(calls.call(method, path, body, timeout_ms).await) };
        self.client.run(ask).await.unwrap_or_default()
    }

    async fn forget_grants(&self, kind: ConnectorKind) {
        let tail = format!("grants?kind={}", kind.wire());
        self.call("DELETE", tail, None, TIMEOUT_MS).await;
    }

    async fn refresh_sources(&self) {
        let answer = self
            .call("GET", "password-sources".into(), None, TIMEOUT_MS)
            .await;
        self.channel.apply_sources(&answer);
    }
}

#[uniffi::export]
impl DeviceConnectors {
    #[uniffi::constructor]
    pub fn new(
        client: Arc<FondationClient>,
        state: Arc<DeviceState>,
        device: ConnectorDevice,
        app: Arc<dyn ConnectorApp>,
    ) -> Result<Self, StateError> {
        Ok(DeviceConnectors {
            client,
            channel: Channel::new(state, device, app)?,
            running: Mutex::new(None),
        })
    }

    pub fn view(&self) -> ConnectorsView {
        self.channel.view()
    }

    pub fn start(&self) {
        let mut running = lock(&self.running);
        if let Some(old) = running.take() {
            old.cancel();
        }
        let Some(rt) = self.client.runtime.as_ref() else {
            return;
        };
        let token = CancellationToken::new();
        // What this machine asks is answered to it, never to the next one.
        let calls: Calls = Arc::new(Attached::new(&self.client));
        Channel::start(&self.channel, rt.handle(), calls, token.clone());
        *running = Some(token);
    }

    /// The machine then says this device cannot be reached.
    pub fn stop(&self) {
        if let Some(token) = lock(&self.running).take() {
            token.cancel();
            self.channel.change(|inner| inner.linked = false);
        }
    }

    pub fn update(
        &self,
        kind: ConnectorKind,
        settings: ConnectorSettings,
    ) -> Result<(), StateError> {
        self.channel.update(kind, settings)
    }

    /// The system was asked for its data ("Connect"): `granted` turns the connector on.
    pub fn access_answered(&self, kind: ConnectorKind, granted: bool) -> Result<(), StateError> {
        let mut s = self.channel.settings(kind);
        s.health_requested |= kind == ConnectorKind::Health;
        s.enabled |= granted;
        self.channel.update(kind, s)
    }

    /// The permission of a connector changed in the system.
    pub fn authorization_changed(&self) {
        self.channel.app.on_change();
        self.channel.kick();
    }

    /// "Disconnect": the threads allowed for good are forgotten too.
    pub async fn disconnect(&self, kind: ConnectorKind) -> Result<(), StateError> {
        let mut s = self.channel.settings(kind);
        s.enabled = false;
        self.channel.update(kind, s)?;
        self.forget_grants(kind).await;
        Ok(())
    }

    /// The answer to `ConnectorsView::prompt`.
    pub fn answer_prompt(&self, request_id: String, decision: ConnectorDecision) {
        self.channel.answer(&request_id, decision);
    }

    /// What was read for `ConnectorApp::on_read`.
    pub fn read_done(&self, read_id: String, data: ConnectorData) {
        self.channel.read_done(&read_id, data);
    }

    /// "Test": what an agent would get.
    pub async fn test_preview(&self, kind: ConnectorKind) -> String {
        if kind == ConnectorKind::Passwords {
            let vault = lock(&self.channel.inner).vault.clone();
            let secrets: Vec<_> = vault
                .iter()
                .map(|s| json!({"name": s.name, "description": s.description}))
                .collect();
            return pretty(&json!({"count": secrets.len(), "secrets": secrets}));
        }
        let Some(tool) = kind.tools().first().copied() else {
            return "No agent tool for this connector yet.".into();
        };
        let channel = Arc::clone(&self.channel);
        let work = async move {
            let s = channel.settings(kind);
            Ok(channel.run_tool(tool, &serde_json::Map::new(), &s).await)
        };
        match self.client.run(work).await {
            Ok(Ok(v)) => pretty(&v),
            Ok(Err(e)) => format!("Error: {e}"),
            Err(e) => format!("Error: {e}"),
        }
    }

    /// The last 20 accesses, the newest first.
    pub async fn access_log(&self, kind: ConnectorKind) -> Vec<ConnectorLogEntry> {
        let tail = format!("log?kind={}&limit=20", kind.wire());
        let answer = self.call("GET", tail, None, TIMEOUT_MS).await;
        let now = chrono::Utc::now().timestamp_millis();
        swift::json_object(&answer.body)
            .filter(|_| answer.status == 200)
            .and_then(|o| Fields(&o).list("entries", |f| log_entry(f, now)))
            .unwrap_or_default()
    }

    /// The value goes encrypted to the machine and is not kept here. The error, or none.
    pub async fn save_secret(
        &self,
        name: String,
        value: String,
        description: String,
    ) -> Option<String> {
        let body = json!({"name": name, "value": value, "description": description});
        let answer = self
            .call("POST", "vault".into(), Some(body), TIMEOUT_MS)
            .await;
        let error = self.channel.apply_vault(&answer);
        self.channel.kick();
        error
    }

    pub async fn delete_secret(&self, name: String) -> Option<String> {
        let tail = format!("vault/{}", percent::encode(&name, "-._~!$&'()*+,=:@"));
        let answer = self.call("DELETE", tail, None, TIMEOUT_MS).await;
        self.channel.apply_vault(&answer)
    }

    /// The switch of a source. OnePass asks to pair the first time. The error, or none.
    pub async fn set_password_source(&self, id: String, on: bool) -> Option<String> {
        let body = Some(json!({"enabled": on}));
        let error = if id == "vault" {
            let answer = self
                .call("PUT", "vault/enabled".into(), body, TIMEOUT_MS)
                .await;
            self.channel.apply_vault(&answer);
            if !on {
                self.forget_grants(ConnectorKind::Passwords).await;
            }
            self.refresh_sources().await;
            None
        } else {
            let tail = format!("password-sources/{}/enabled", percent::encode(&id, "-._~"));
            let answer = self.call("PUT", tail, body, 40_000).await;
            self.channel.apply_sources(&answer)
        };
        self.channel.kick();
        error
    }

    pub async fn test_password_source(&self, id: String) -> PasswordTest {
        let tail = format!("password-sources/{}/test", percent::encode(&id, "-._~"));
        let answer = self.call("POST", tail, None, 90_000).await;
        self.refresh_sources().await;
        passwords::parse_test(&answer)
    }

    /// Runs the install on the machine, after the app asked the user. The error, or none.
    pub async fn install_password_cli(&self) -> Option<String> {
        let tail = "password-sources/onepassword/install".to_string();
        let answer = self
            .call("POST", tail, Some(json!({"confirmed": true})), TIMEOUT_MS)
            .await;
        self.channel.apply_sources(&answer)
    }

    /// The rows with the mail in its place, for the list of the settings.
    pub fn rows_with_mail(
        &self,
        mail: Option<MailConnector>,
        on_machine: bool,
    ) -> Vec<ConnectorRow> {
        let mut rows = vec![ConnectorRow {
            kind: ConnectorKind::Email,
            status: super::mail::mail_connector_status(mail, on_machine),
            settings: ConnectorSettings::default(),
        }];
        rows.extend(self.channel.view().rows);
        rows
    }
}

impl Drop for DeviceConnectors {
    fn drop(&mut self) {
        self.stop();
    }
}

impl Channel {
    fn new(
        state: Arc<DeviceState>,
        device: ConnectorDevice,
        app: Arc<dyn ConnectorApp>,
    ) -> Result<Arc<Self>, StateError> {
        Ok(Arc::new(Channel {
            inner: Mutex::new(Inner {
                settings: settings::load(&state),
                vault_enabled: true,
                ..Default::default()
            }),
            device_id: settings::device_id(&state)?,
            state,
            app,
            device,
            kicked: Notify::new(),
        }))
    }

    fn start(me: &Arc<Self>, rt: &Handle, calls: Calls, stop: CancellationToken) {
        {
            let mut inner = lock(&me.inner);
            inner.secrets_at = None;
            inner.registered_at = None;
        }
        let work = Arc::clone(me).run(calls);
        rt.spawn(async move {
            tokio::select! {
                _ = stop.cancelled() => {}
                _ = work => {}
            }
        });
    }

    fn answer(&self, id: &str, decision: ConnectorDecision) {
        let waiting = self.change(|inner| {
            inner.prompts.retain(|r| r.id != id);
            inner.waiting.remove(id)
        });
        if let Some(tx) = waiting {
            let _ = tx.send(decision);
        }
    }

    fn read_done(&self, id: &str, data: ConnectorData) {
        let reading = lock(&self.inner).reading.remove(id);
        if let Some(tx) = reading {
            let _ = tx.send(data);
        }
    }
}

fn pretty(v: &Value) -> String {
    serde_json::to_string_pretty(v).unwrap_or_default()
}

/// Written from `DeviceConnectorService`, with the test of the log line.
#[cfg(test)]
mod tests {
    use super::*;
    use crate::logic::calls::CallFuture;

    #[derive(Default)]
    struct App {
        denied: bool,
        channel: Mutex<Option<Arc<Channel>>>,
    }
    impl ConnectorApp for App {
        fn supports(&self, kind: ConnectorKind) -> bool {
            kind != ConnectorKind::Health
        }
        fn authorization(&self, _: ConnectorKind) -> ConnectorAuthorization {
            if self.denied {
                ConnectorAuthorization::Denied
            } else {
                ConnectorAuthorization::Authorized
            }
        }
        fn on_read(&self, id: String, _: ConnectorRead) {
            let data = ConnectorData::Contacts { contacts: vec![] };
            let channel = lock(&self.channel).clone().unwrap();
            channel.read_done(&id, data);
        }
        fn on_change(&self) {}
    }

    /// A machine with two requests.
    #[derive(Default)]
    struct Machine {
        log: Mutex<Vec<String>>,
        polls: Mutex<u32>,
    }
    impl DaemonCalls for Machine {
        fn call<'a>(
            &'a self,
            method: &'static str,
            path: String,
            body: Option<String>,
            _: u64,
        ) -> CallFuture<'a> {
            Box::pin(async move {
                let route = path.trim_start_matches("/api/device-connectors/");
                let route = match route.split_once("/dev_") {
                    Some((a, b)) => format!("{a}/D{}", &b[32..]),
                    None => route.into(),
                };
                let line = format!("{method} {route}");
                lock(&self.log).push(format!("{line} {}", body.unwrap_or_default()));
                match line.as_str() {
                    "GET vault" => Answer::new(200, r#"{"enabled":true,"secrets":[]}"#),
                    "GET password-sources" => Answer::new(200, r#"{"sources":[]}"#),
                    "PUT devices/D" => Answer::new(
                        200,
                        r#"{"devices":[{"device_id":"dev_x","name":"Mac","platform":"macos","online":true,"connectors":[]}],"vault":{"enabled":true,"items":0}}"#,
                    ),
                    l if l.contains("/poll") => {
                        let n = {
                            let mut polls = lock(&self.polls);
                            *polls += 1;
                            *polls
                        };
                        match n {
                            1 => Answer::new(404, ""),
                            2 => Answer::new(
                                200,
                                r#"{"requests":[
                                {"id":"r1","kind":"contacts","tool":"contacts_search","approval":true,"choices":["always_thread"],"summary":"Search"},
                                {"id":"r2","kind":"calendar","tool":"calendar_events","approval":false},
                                {"id":"r3","kind":"contacts","tool":"location_current","approval":false}]}"#,
                            ),
                            _ => std::future::pending().await,
                        }
                    }
                    _ => Answer::new(200, "{}"),
                }
            })
        }
    }

    fn channel(denied: bool) -> Arc<Channel> {
        let app = Arc::new(App {
            denied,
            ..Default::default()
        });
        let device = ConnectorDevice {
            name: "Pixel".into(),
            platform: "android".into(),
        };
        let c = Channel::new(DeviceState::in_memory(), device, app.clone()).unwrap();
        *lock(&app.channel) = Some(c.clone());
        c
    }
    fn enabled() -> ConnectorSettings {
        ConnectorSettings {
            enabled: true,
            ..Default::default()
        }
    }

    #[tokio::test(start_paused = true)]
    async fn registers_asks_reads_and_answers() {
        let c = channel(false);
        c.update(ConnectorKind::Contacts, enabled()).unwrap();
        let machine = Arc::new(Machine::default());
        let stop = CancellationToken::new();
        Channel::start(&c, &Handle::current(), machine.clone(), stop.clone());
        while c.view().prompt.is_none() {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        let v = c.view();
        assert!(v.linked && v.other_devices.len() == 1);
        assert!(v.prompt.as_ref().unwrap().offers_always);
        c.answer("r1", ConnectorDecision::AlwaysThread);
        assert_eq!(c.view().prompt, None);
        // A change registers at once, beside the poll.
        tokio::time::sleep(Duration::from_millis(10)).await;
        c.update(ConnectorKind::Location, enabled()).unwrap();
        tokio::time::sleep(Duration::from_millis(10)).await;
        stop.cancel();
        let log = lock(&machine.log).clone();
        let routes: Vec<_> = log
            .iter()
            .map(|l| l.split(" {").next().unwrap().trim())
            .collect();
        assert_eq!(
            routes[..6],
            [
                "GET vault",
                "GET password-sources",
                "PUT devices/D",
                "GET devices/D/poll?wait_ms=20000",
                "PUT devices/D",
                "GET devices/D/poll?wait_ms=20000"
            ]
        );
        assert_eq!(routes.last(), Some(&"PUT devices/D"));
        let answer = |id: &str| {
            let start = format!("POST requests/{id}/respond ");
            let line = log.iter().find_map(|l| l.strip_prefix(&start)).unwrap();
            let mut v: Value = serde_json::from_str(line).unwrap();
            assert!(v["device_id"].as_str().unwrap().starts_with("dev_"));
            v.as_object_mut().unwrap().remove("device_id");
            v
        };
        assert_eq!(
            answer("r1"),
            json!({"decision": "always_thread", "result": {"count": 0, "contacts": []}})
        );
        let off = json!({"error": "This connector is off on Pixel."});
        assert_eq!(answer("r2"), off);
        assert_eq!(answer("r3"), off, "a tool of another connector");
    }

    /// The machine says when no question is needed. Silence is not a yes.
    #[test]
    fn a_request_without_the_field_asks() {
        for (field, asks) in [
            ("", true),
            (r#","approval":null"#, true),
            (r#","approval":true"#, true),
            (r#","approval":false"#, false),
        ] {
            let body = format!(
                r#"{{"requests":[{{"id":"r","kind":"contacts","tool":"contacts_search"{field}}}]}}"#
            );
            assert_eq!(request::parse(&body).unwrap()[0].approval, asks, "{field}");
        }
    }

    #[tokio::test(start_paused = true)]
    async fn a_refusal_reads_nothing() {
        let c = channel(false);
        c.update(ConnectorKind::Contacts, enabled()).unwrap();
        let machine = Arc::new(Machine::default());
        let r = request::parse(r#"{"requests":[{"id":"r","kind":"contacts","tool":"contacts_search","approval":true}]}"#).unwrap();
        let work = tokio::spawn(c.clone().handle(machine.clone(), r[0].clone()));
        tokio::time::sleep(Duration::from_millis(1)).await;
        c.answer("r", ConnectorDecision::Deny);
        work.await.unwrap();
        let log = lock(&machine.log).clone();
        assert_eq!(log.len(), 1);
        assert!(log[0].contains(r#""decision":"deny""#) && !log[0].contains("result"));
        assert_eq!(lock(&c.inner).reads, 0);
    }

    #[test]
    fn the_registration_says_what_is_shared() {
        let c = channel(true);
        let mut s = enabled();
        s.precise = true;
        c.update(ConnectorKind::Location, s).unwrap();
        let v: Value = serde_json::from_str(&c.registration()).unwrap();
        assert_eq!(v["platform"], "android");
        let of = |kind: &str| {
            let list = v["connectors"].as_array().unwrap();
            list.iter().find(|c| c["kind"] == kind).cloned()
        };
        assert_eq!(
            of("location").unwrap(),
            json!({"kind": "location", "enabled": true, "status": "denied", "precise": true, "scope": "Precise"})
        );
        assert_eq!(of("email").unwrap()["status"], "off");
        assert_eq!(of("health").unwrap()["status"], "unavailable");
        assert_eq!(of("finances").unwrap()["status"], "unavailable");
        assert_eq!(of("passwords"), None);
        assert!(c.has_something_to_give());
    }

    #[test]
    fn passwords_count_the_items_of_every_source() {
        let c = channel(false);
        let status = || c.status(ConnectorKind::Passwords);
        assert_eq!(status(), ConnectorStatus::SetUp);
        assert!(!c.has_something_to_give());
        c.apply_vault(&Answer::new(
            200,
            r#"{"enabled":false,"secrets":[{"name":"A"}]}"#,
        ));
        assert_eq!(status(), ConnectorStatus::Off);
        c.apply_vault(&Answer::new(
            200,
            r#"{"enabled":true,"secrets":[{"name":"A"}]}"#,
        ));
        assert_eq!(status(), ConnectorStatus::Items { count: 1 });
        c.apply_sources(&Answer::new(200, r#"{"sources":[
            {"id":"onepass","title":"","enabled":true,"status":"connected","status_label":"","items":4},
            {"id":"onepassword","title":"","enabled":true,"status":"locked","status_label":"","items":9}]}"#));
        assert_eq!(status(), ConnectorStatus::Items { count: 5 });
    }

    #[test]
    fn log_line_reads_like_the_spec() {
        let o = json!({"id": "l1", "at_ms": 875_000, "kind": "calendar", "thread_title": "Thread X",
            "outcome": "ok", "summary": "Read 3 events"});
        let e = log_entry(Fields::of(&o).unwrap(), 1_000_000).unwrap();
        assert_eq!(e.line, "Read 3 events · 2m ago · Thread X");
        assert_eq!(connector_ago(5, 0), "just now");
        assert_eq!(connector_ago(0, 7_200_000), "2h ago");
        assert_eq!(connector_ago(0, 172_800_000), "2d ago");
    }
}
