//! The registry of hosted extensions: enabled state, start and stop, gated routes.
//!
//! Enabled state is the core setting `ext/{id}/enabled` (row `core:ext/{id}/enabled`, out of
//! reach of `/api/kv`). A missing row means `manifest.default_enabled`. Managed policy can
//! force an extension on or off; the user then cannot toggle it.

use std::convert::Infallible;
use std::sync::Arc;

use axum::Json;
use axum::Router;
use axum::extract::{OriginalUri, Request};
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use fondation_ext_api::{Extension, Hooks, HostHandle, HostServices};
use fondation_protocol::{ApprovalDecision, ExtensionDescriptor};
use fondation_store::FondationStore;
use parking_lot::{Mutex, RwLock, RwLockReadGuard};
use serde::Serialize;
use serde_json::{Value, json};
use thiserror::Error;
use tokio_util::sync::CancellationToken;
use tower::ServiceExt;

use super::approvals::ExtensionApprovals;
use super::host_handle::now_epoch_ms;

/// What managed policy says about one extension.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Policy {
    Allowed,
    ForcedOn,
    ForcedOff,
}

/// Who asks for a toggle. `Owner`: a request with the API token, on the Mac. `Remote`: the
/// Connect tunnel, a paired client or a caller without the token. A remote caller can turn
/// any extension off, but cannot turn on one that records the screen or controls input.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Caller {
    Owner,
    Remote,
}

#[derive(Debug, Error, PartialEq, Eq)]
pub enum RegistryError {
    #[error("extension {0} is already registered")]
    Duplicate(String),
    #[error("unknown extension {0}")]
    Unknown(String),
    #[error("extension {0} needs a newer core")]
    UnsupportedCore(String),
    #[error("bundled extension {0} must not be removable")]
    BundledRemovable(String),
    #[error("managed policy decides whether {0} is on")]
    Policy(String),
    #[error("{0} can only be turned on from the Mac")]
    MacOnly(String),
    #[error("store: {0}")]
    Store(String),
}

/// One row of `GET /api/extensions`.
#[derive(Debug, Clone, Serialize)]
pub struct ExtensionEntry {
    pub id: String,
    pub name: String,
    pub version: String,
    pub summary: String,
    pub tier: fondation_ext_api::Tier,
    pub builtin: bool,
    pub removable: bool,
    pub enabled: bool,
    pub can_toggle: bool,
    pub policy: Policy,
    pub permissions: fondation_ext_api::Permissions,
    pub contributes: fondation_ext_api::Contributions,
    pub state: &'static str,
}

struct Slot {
    ext: Arc<dyn Extension>,
    host: HostHandle,
    builtin: bool,
    router: Option<Router>,
    /// `Some` while the extension runs; cancelled when it is disabled.
    running: Mutex<Option<CancellationToken>>,
}

impl Slot {
    fn id(&self) -> &str {
        &self.ext.manifest().id
    }

    fn is_running(&self) -> bool {
        self.running.lock().is_some()
    }
}

type PolicyFn = dyn Fn(&str) -> Policy + Send + Sync;
type CallerFn = dyn Fn() -> Caller + Send + Sync;

/// Every extension the daemon hosts, in registration order.
pub struct ExtensionRegistry {
    store: Arc<FondationStore>,
    host: Arc<dyn HostServices>,
    core: semver::Version,
    slots: RwLock<Vec<Arc<Slot>>>,
    hooks: RwLock<Hooks>,
    policy: RwLock<Arc<PolicyFn>>,
    caller: RwLock<Arc<CallerFn>>,
    root: CancellationToken,
    approvals: RwLock<Arc<ExtensionApprovals>>,
}

fn enabled_key(id: &str) -> String {
    format!("ext/{id}/enabled")
}

impl ExtensionRegistry {
    pub fn new(store: Arc<FondationStore>, host: Arc<dyn HostServices>) -> Self {
        Self {
            store,
            host,
            core: semver::Version::parse(env!("CARGO_PKG_VERSION"))
                .unwrap_or_else(|_| semver::Version::new(0, 0, 0)),
            slots: RwLock::new(Vec::new()),
            hooks: RwLock::new(Hooks::default()),
            policy: RwLock::new(Arc::new(|_| Policy::Allowed)),
            caller: RwLock::new(Arc::new(|| Caller::Remote)),
            root: CancellationToken::new(),
            approvals: RwLock::new(Arc::new(ExtensionApprovals::new(None))),
        }
    }

    /// The host's shared services (`HostHandle::services`), to register typed services in.
    pub fn host_services(&self) -> &fondation_ext_api::Slots {
        self.host.slots()
    }

    /// The approvals the host records (give the same value to the host's [`StoreHost`]).
    pub fn set_approvals(&self, approvals: Arc<ExtensionApprovals>) {
        *self.approvals.write() = approvals;
    }

    pub fn approvals(&self) -> Arc<ExtensionApprovals> {
        Arc::clone(&self.approvals.read())
    }

    /// Answers an approval of extension `id` and hands the answer to the extension, or to the
    /// secret request that waits for it.
    pub fn resolve_approval(&self, id: &str, request_id: &str, decision: ApprovalDecision) -> bool {
        let approvals = self.approvals();
        let (approved, _) = decision.resolution();
        if approvals.resolve(id, request_id, approved).is_none() {
            return false;
        }
        if approvals.answer_waiting(request_id, decision) {
            return true;
        }
        let ext = self
            .slots
            .read()
            .iter()
            .find(|s| s.ext.manifest().id == id)
            .map(|s| Arc::clone(&s.ext));
        if let Some(ext) = ext {
            ext.on_approval(request_id, approved);
        }
        true
    }

    /// Managed policy, read on every decision. Call [`Self::reconcile`] after it changes.
    pub fn set_policy(&self, f: impl Fn(&str) -> Policy + Send + Sync + 'static) {
        *self.policy.write() = Arc::new(f);
    }

    /// Who the current HTTP request comes from. The default treats every caller as remote.
    pub fn set_caller(&self, f: impl Fn() -> Caller + Send + Sync + 'static) {
        *self.caller.write() = Arc::new(f);
    }

    pub fn current_caller(&self) -> Caller {
        let f = self.caller.read().clone();
        f()
    }

    /// Hooks registered by every extension, in registration order.
    pub fn hooks(&self) -> RwLockReadGuard<'_, Hooks> {
        self.hooks.read()
    }

    /// Registers hooks the assembly provides itself (not through an extension), once, before
    /// the server starts.
    pub fn add_hooks(&self, f: impl FnOnce(&mut Hooks)) {
        f(&mut self.hooks.write());
    }

    /// Registers an extension and starts it when enabled.
    pub fn register(&self, ext: Arc<dyn Extension>) -> Result<(), RegistryError> {
        self.insert(ext, false)
    }

    /// Registers an extension that ships with the daemon. It is never removable.
    pub fn register_bundled(&self, ext: Arc<dyn Extension>) -> Result<(), RegistryError> {
        if ext.manifest().removable {
            return Err(RegistryError::BundledRemovable(ext.manifest().id.clone()));
        }
        self.insert(ext, true)
    }

    fn insert(&self, ext: Arc<dyn Extension>, builtin: bool) -> Result<(), RegistryError> {
        let m = ext.manifest();
        if self.slots.read().iter().any(|s| s.id() == m.id) {
            return Err(RegistryError::Duplicate(m.id.clone()));
        }
        if !m.supports_core(&self.core) {
            return Err(RegistryError::UnsupportedCore(m.id.clone()));
        }
        let host = HostHandle::new(m.id.clone(), Arc::clone(&self.host));
        let router = ext.router(host.clone());
        ext.hooks(&host, &mut self.hooks.write());
        let slot = Arc::new(Slot {
            ext,
            host,
            builtin,
            router,
            running: Mutex::new(None),
        });
        self.slots.write().push(Arc::clone(&slot));
        self.apply(&slot);
        Ok(())
    }

    fn slot(&self, id: &str) -> Option<Arc<Slot>> {
        self.slots.read().iter().find(|s| s.id() == id).cloned()
    }

    fn policy_of(&self, id: &str) -> Policy {
        let f = self.policy.read().clone();
        f(id)
    }

    fn wanted(&self, slot: &Slot) -> bool {
        match self.policy_of(slot.id()) {
            Policy::ForcedOn => true,
            Policy::ForcedOff => false,
            Policy::Allowed => match self.store.get_core_setting(&enabled_key(slot.id())) {
                Ok(Some(Value::Bool(on))) => on,
                Ok(_) => slot.ext.manifest().default_enabled,
                Err(e) => {
                    tracing::warn!(extension = slot.id(), error = %e, "extension_enabled_read_failed");
                    slot.ext.manifest().default_enabled
                }
            },
        }
    }

    /// Starts or stops `slot` to match its wanted state.
    fn apply(&self, slot: &Slot) {
        let want = self.wanted(slot);
        let mut running = slot.running.lock();
        match (want, running.is_some()) {
            (true, false) => {
                let token = self.root.child_token();
                *running = Some(token.clone());
                drop(running);
                tracing::info!(extension = slot.id(), "extension_started");
                slot.ext.start(slot.host.clone(), token);
            }
            (false, true) => {
                if let Some(token) = running.take() {
                    token.cancel();
                }
                drop(running);
                tracing::info!(extension = slot.id(), "extension_stopped");
                slot.ext.stop();
            }
            _ => {}
        }
    }

    /// Brings every extension to its wanted state (after a policy change).
    pub fn reconcile(&self) {
        let slots = self.slots.read().clone();
        for s in &slots {
            self.apply(s);
        }
    }

    /// Whether the extension is enabled (and so running).
    pub fn is_enabled(&self, id: &str) -> bool {
        self.slot(id).is_some_and(|s| s.is_running())
    }

    /// Toggles an extension for the owner of the Mac.
    pub fn set_enabled(&self, id: &str, on: bool) -> Result<(), RegistryError> {
        self.set_enabled_as(id, on, Caller::Owner)
    }

    /// Toggles an extension for `caller`, with the policy and Mac-only rules.
    pub fn set_enabled_as(&self, id: &str, on: bool, caller: Caller) -> Result<(), RegistryError> {
        let slot = self
            .slot(id)
            .ok_or_else(|| RegistryError::Unknown(id.into()))?;
        if self.policy_of(id) != Policy::Allowed {
            return Err(RegistryError::Policy(id.into()));
        }
        if on && caller == Caller::Remote && slot.ext.manifest().permissions.sensitive() {
            return Err(RegistryError::MacOnly(id.into()));
        }
        self.store
            .put_core_setting(&enabled_key(id), &Value::Bool(on), now_epoch_ms())
            .map_err(|e| RegistryError::Store(e.to_string()))?;
        self.apply(&slot);
        Ok(())
    }

    fn entry_of(&self, slot: &Slot, caller: Caller) -> ExtensionEntry {
        let m = slot.ext.manifest();
        let enabled = slot.is_running();
        let policy = self.policy_of(&m.id);
        let can_enable = caller == Caller::Owner || !m.permissions.sensitive();
        ExtensionEntry {
            id: m.id.clone(),
            name: m.name.clone(),
            version: m.version.to_string(),
            summary: m.summary.clone(),
            tier: m.tier,
            builtin: slot.builtin,
            removable: m.removable && !slot.builtin,
            enabled,
            can_toggle: policy == Policy::Allowed && (enabled || can_enable),
            policy,
            permissions: m.permissions.clone(),
            contributes: m.contributes.clone(),
            state: slot.ext.run_state(enabled),
        }
    }

    /// One entry, as `caller` sees it.
    pub fn entry(&self, id: &str, caller: Caller) -> Option<ExtensionEntry> {
        self.slot(id).map(|s| self.entry_of(&s, caller))
    }

    /// Every extension, in registration order, as `caller` sees it.
    pub fn list(&self, caller: Caller) -> Vec<ExtensionEntry> {
        let slots = self.slots.read().clone();
        slots.iter().map(|s| self.entry_of(s, caller)).collect()
    }

    /// `EnvironmentDescriptor.extensions`.
    pub fn descriptors(&self) -> Vec<ExtensionDescriptor> {
        let slots = self.slots.read().clone();
        slots
            .iter()
            .map(|s| ExtensionDescriptor {
                id: s.id().to_string(),
                version: s.ext.manifest().version.to_string(),
                enabled: s.is_running(),
                builtin: s.builtin,
            })
            .collect()
    }

    /// Routes of every extension, mounted at `/ext/{id}` and at each legacy route. While an
    /// extension is disabled its routes answer 404 `extension_disabled`, except the path of
    /// its legacy status stub, which answers 200 with the stub body.
    pub fn router(&self) -> Router {
        let mut out = Router::new();
        let slots = self.slots.read().clone();
        for slot in slots {
            let Some(inner) = slot.router.clone() else {
                continue;
            };
            let m = slot.ext.manifest();
            let mounts = std::iter::once(format!("/ext/{}", m.id)).chain(m.legacy_routes.clone());
            for mount in mounts {
                out = out.nest_service(&mount, gate(Arc::clone(&slot), inner.clone()));
            }
        }
        out
    }

    /// Stops every running extension (daemon shutdown).
    pub fn shutdown(&self) {
        self.root.cancel();
        let slots = self.slots.read().clone();
        for s in &slots {
            if s.running.lock().take().is_some() {
                s.ext.stop();
            }
        }
    }
}

fn gate(
    slot: Arc<Slot>,
    inner: Router,
) -> impl tower::Service<
    Request,
    Response = Response,
    Error = Infallible,
    Future = impl Future<Output = Result<Response, Infallible>> + Send,
> + Clone
+ Send
+ 'static {
    tower::service_fn(move |req: Request| {
        let slot = Arc::clone(&slot);
        let inner = inner.clone();
        async move {
            if slot.is_running() {
                return inner.oneshot(req).await;
            }
            let path = req
                .extensions()
                .get::<OriginalUri>()
                .map(|u| u.0.path().to_string())
                .unwrap_or_else(|| req.uri().path().to_string());
            if let Some((stub_path, body)) = slot.ext.legacy_status_stub()
                && stub_path == path
            {
                return Ok(Json(body).into_response());
            }
            Ok((
                StatusCode::NOT_FOUND,
                Json(json!({"error": "extension_disabled", "extension": slot.id()})),
            )
                .into_response())
        }
    })
}
