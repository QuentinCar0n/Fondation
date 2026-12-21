//! VM workspaces (P4), daemon side: the helper's `vm_*` requests (`VmService`), the
//! `/api/bots/vms` routes and the readiness wait of a VM bot's turn (`ensure_running`).
//!
//! A bot whose workspace is `{"kind":"vm","vmId":...}` sends every `fondation-computer` request
//! (control requests included) with that workspace; the host helper relays it to the guest
//! helper in the VM. The provider's shell and files stay on the host.

use std::sync::Arc;
use std::time::Duration;

use axum::extract::{Path as AxPath, State};
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::coded::Coded;
use crate::computer::{HelperClient, HelperError, HelperRequest};
use crate::error_codes as codes;
use crate::model::{Bot, BotWorkspace};
use crate::store::BotStore;

/// Longest wait, at turn preparation, for the VM to run and its guest helper to connect.
pub const GUEST_READY_TIMEOUT_SECS: u64 = 180;
/// `ensure_running` refusal (code `guest_unavailable`) when the guest helper lacks a TCC
/// permission; the supervisor blocks the bot with this reason until the VM's status reports
/// them granted.
pub const GUEST_PERMISSION_TEXT: &str =
    "The guest helper in the VM lacks Accessibility, Screen Recording or Input Monitoring.";
/// `ensure_running` refusal text when the guest helper never connected in time.
pub const GUEST_TIMEOUT_TEXT: &str = "The guest helper in the VM did not connect in time.";
/// `ensure_running` refusal (code `guest_outdated`) when the guest helper speaks an older
/// protocol: the host refuses its connection, so waiting cannot help.
pub const GUEST_OUTDATED_TEXT: &str = "The guest helper in the VM is outdated.";
/// How often `ensure_running` reads the VM's state.
const ENSURE_POLL: Duration = Duration::from_secs(1);
/// Longest VM name, in characters.
const MAX_VM_NAME_CHARS: usize = 64;
/// Longest VM id the daemon passes on (`vm_` + 32 hex in the helper).
const MAX_VM_ID_CHARS: usize = 64;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum VmState {
    Created,
    Downloading,
    Installing,
    Stopped,
    Starting,
    Running,
    Stopping,
    Failed,
}

/// The helper's `VMStatus`, plus the bot it is the workspace of (`boundBotId`, filled by the
/// daemon).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VmInfo {
    pub id: String,
    pub name: String,
    pub state: VmState,
    #[serde(default)]
    pub phase: Option<String>,
    #[serde(default)]
    pub progress: Option<f64>,
    pub cpu_count: u32,
    pub memory_bytes: u64,
    pub disk_bytes: u64,
    #[serde(default)]
    pub ipsw_build: Option<String>,
    pub installed: bool,
    pub guest_connected: bool,
    pub guest_ready: bool,
    pub guest_outdated: bool,
    #[serde(default)]
    pub accessibility: Option<bool>,
    #[serde(default)]
    pub screen_recording: Option<bool>,
    /// Nil until a guest helper that reports it connects (older guests never do).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub input_monitoring: Option<bool>,
    #[serde(default)]
    pub error: Option<String>,
    #[serde(default)]
    pub bound_bot_id: Option<String>,
}

impl VmInfo {
    /// The guest helper lacks a permission it needs (a nil one is not reported yet).
    pub fn guest_permission_missing(&self) -> bool {
        !self.guest_ready
            || self.accessibility == Some(false)
            || self.screen_recording == Some(false)
            || self.input_monitoring == Some(false)
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VmSpec {
    pub name: String,
    pub cpu_count: u32,
    pub memory_bytes: u64,
    pub disk_bytes: u64,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VmPatch {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cpu_count: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub memory_bytes: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum ImageSource {
    Latest,
    File { path: String },
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VmHost {
    pub supported: bool,
    #[serde(default)]
    pub reason: Option<String>,
    pub max_cpu: u32,
    pub max_memory_bytes: u64,
    pub default_cpu: u32,
    pub default_memory_bytes: u64,
    pub default_disk_bytes: u64,
    pub min_disk_bytes: u64,
}

#[derive(Debug)]
pub enum VmError {
    Helper(HelperError),
    /// The VM is the workspace of this bot.
    InUse(String),
    Code {
        code: String,
        message: String,
    },
}

impl VmError {
    fn code_of(code: &str, message: impl Into<String>) -> Self {
        Self::Code {
            code: code.to_string(),
            message: message.into(),
        }
    }

    /// The route code: a VM code as the helper sent it, `vm_in_use`, `bad_request` for refused
    /// arguments, `helper_unavailable` when the helper does not answer, `internal` for a reply
    /// the daemon cannot read.
    pub fn code(&self) -> &str {
        match self {
            Self::Helper(HelperError::Vm { code, .. }) => code,
            Self::Helper(HelperError::InvalidArgs(_) | HelperError::NotFound(_)) => {
                codes::BAD_REQUEST
            }
            Self::Helper(HelperError::HelperUnavailable(_)) => codes::HELPER_UNAVAILABLE,
            Self::Helper(_) => codes::INTERNAL,
            Self::InUse(_) => codes::VM_IN_USE,
            Self::Code { code, .. } => code,
        }
    }

    /// `vm_not_found` 404, `bad_request` 400, `helper_unavailable` 503, `internal` 500, every
    /// other code 409.
    pub fn http_status(&self) -> StatusCode {
        match self.code() {
            "vm_not_found" => StatusCode::NOT_FOUND,
            codes::BAD_REQUEST => StatusCode::BAD_REQUEST,
            codes::HELPER_UNAVAILABLE => StatusCode::SERVICE_UNAVAILABLE,
            codes::INTERNAL => StatusCode::INTERNAL_SERVER_ERROR,
            _ => StatusCode::CONFLICT,
        }
    }

    /// Text for people. The helper's VM texts are fixed (no path, no system text for
    /// Virtualization errors); the other helper failures get a fixed text here.
    pub fn message(&self) -> String {
        match self {
            Self::Helper(HelperError::Vm { message, .. }) => message.clone(),
            Self::Helper(HelperError::InvalidArgs(m)) => m.clone(),
            Self::Helper(HelperError::NotFound(_)) => "No such virtual machine.".into(),
            Self::Helper(HelperError::HelperUnavailable(_)) => {
                "The Fondation Computer Helper is not responding.".into()
            }
            Self::Helper(_) => "Internal error".into(),
            Self::InUse(bot_id) => format!("The virtual machine is the workspace of bot {bot_id}."),
            Self::Code { message, .. } => message.clone(),
        }
    }

    /// `ensure_running` found the guest helper without one of its permissions.
    pub fn is_guest_permission(&self) -> bool {
        matches!(self, Self::Code { code, message }
            if code == "guest_unavailable" && message == GUEST_PERMISSION_TEXT)
    }
}

impl std::fmt::Display for VmError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}: {}", self.code(), self.message())
    }
}

impl std::error::Error for VmError {}

impl IntoResponse for VmError {
    fn into_response(self) -> Response {
        let status = self.http_status();
        if status.is_server_error() {
            tracing::warn!(code = self.code(), "bot_vm_route_failed");
        }
        (status, Json(codes::body(self.code(), &self.message()))).into_response()
    }
}

/// The `workspace` of every helper request for `bot`: `{"kind":"session"}` or
/// `{"kind":"vm","vmId":"..."}`.
pub fn request_workspace(bot: &Bot) -> Value {
    serde_json::to_value(&bot.workspace).unwrap_or_else(|_| json!({ "kind": "session" }))
}

/// A VM id the daemon passes on: 1 to 64 ASCII letters, digits, `_` or `-`.
pub fn valid_vm_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= MAX_VM_ID_CHARS
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

/// The bot whose workspace is `vm_id`, if any.
fn bound_bot<'a>(bots: &'a [Bot], vm_id: &str) -> Option<&'a Bot> {
    bots.iter()
        .find(|b| matches!(&b.workspace, BotWorkspace::Vm { vm_id: v } if v == vm_id))
}

/// One VM is the workspace of one bot at most: `ws` for `bot_id` is refused (`InUse`) when
/// another bot already works in that VM. A bad VM id is `bad_request`.
pub fn check_workspace_assignment(
    bots: &[Bot],
    bot_id: &str,
    ws: &BotWorkspace,
) -> Result<(), VmError> {
    let BotWorkspace::Vm { vm_id } = ws else {
        return Ok(());
    };
    if !valid_vm_id(vm_id) {
        return Err(VmError::code_of(codes::BAD_REQUEST, "Invalid VM id"));
    }
    match bound_bot(bots, vm_id) {
        Some(other) if other.id != bot_id => Err(VmError::InUse(other.id.clone())),
        _ => Ok(()),
    }
}

/// The helper's `vm_*` requests, with the bot bindings from the store.
pub struct VmService {
    helper: Arc<dyn HelperClient>,
    bots: Arc<BotStore>,
}

fn decode<T: serde::de::DeserializeOwned>(v: Value) -> Result<T, VmError> {
    serde_json::from_value(v)
        .map_err(|e| VmError::Helper(HelperError::Protocol(format!("bad VM result: {e}"))))
}

fn check_vm_id(vm_id: &str) -> Result<(), VmError> {
    if valid_vm_id(vm_id) {
        Ok(())
    } else {
        Err(VmError::code_of(codes::BAD_REQUEST, "Invalid VM id"))
    }
}

fn check_name(name: &str) -> Result<String, VmError> {
    let name = name.trim();
    if name.is_empty() || name.chars().count() > MAX_VM_NAME_CHARS || name.contains('\n') {
        return Err(VmError::code_of(
            codes::BAD_REQUEST,
            format!("The name must be 1 to {MAX_VM_NAME_CHARS} characters on one line"),
        ));
    }
    Ok(name.to_string())
}

impl VmService {
    pub fn new(helper: Arc<dyn HelperClient>, bots: Arc<BotStore>) -> Self {
        Self { helper, bots }
    }

    async fn call(&self, tool: &str, args: Value) -> Result<Value, VmError> {
        let req = HelperRequest {
            id: uuid::Uuid::new_v4().to_string(),
            token: String::new(),
            tool: tool.to_string(),
            args,
            workspace: BotWorkspace::Session,
        };
        let resp = self.helper.call(req).await.map_err(VmError::Helper)?;
        Ok(resp.result.unwrap_or_else(|| json!({})))
    }

    fn bots(&self) -> Result<Vec<Bot>, VmError> {
        self.bots.list_bots().map_err(|e| {
            tracing::warn!(error = %e, "bot_vm_bots_read_failed");
            VmError::code_of(codes::INTERNAL, "Internal error")
        })
    }

    fn bind(&self, mut info: VmInfo, bots: &[Bot]) -> VmInfo {
        info.bound_bot_id = bound_bot(bots, &info.id).map(|b| b.id.clone());
        info
    }

    fn bound(&self, info: VmInfo) -> Result<VmInfo, VmError> {
        let bots = self.bots()?;
        Ok(self.bind(info, &bots))
    }

    /// The VM's status as the helper reports it (no binding).
    async fn status(&self, vm_id: &str) -> Result<VmInfo, VmError> {
        decode(self.call("vm_status", json!({ "vmId": vm_id })).await?)
    }

    pub async fn host(&self) -> Result<VmHost, VmError> {
        decode(self.call("vm_host", json!({})).await?)
    }

    pub async fn list(&self) -> Result<Vec<VmInfo>, VmError> {
        let list: Vec<VmInfo> = decode(self.call("vm_list", json!({})).await?)?;
        let bots = self.bots()?;
        Ok(list.into_iter().map(|i| self.bind(i, &bots)).collect())
    }

    pub async fn get(&self, vm_id: &str) -> Result<VmInfo, VmError> {
        check_vm_id(vm_id)?;
        let info = self.status(vm_id).await?;
        self.bound(info)
    }

    pub async fn create(&self, spec: VmSpec) -> Result<VmInfo, VmError> {
        let spec = VmSpec {
            name: check_name(&spec.name)?,
            ..spec
        };
        let args = serde_json::to_value(&spec).unwrap_or_else(|_| json!({}));
        let info = decode(self.call("vm_create", args).await?)?;
        tracing::info!("vm_created");
        self.bound(info)
    }

    pub async fn update(&self, vm_id: &str, patch: VmPatch) -> Result<VmInfo, VmError> {
        check_vm_id(vm_id)?;
        let patch = VmPatch {
            name: patch.name.as_deref().map(check_name).transpose()?,
            ..patch
        };
        let mut args = serde_json::to_value(&patch).unwrap_or_else(|_| json!({}));
        args["vmId"] = json!(vm_id);
        let info = decode(self.call("vm_update", args).await?)?;
        self.bound(info)
    }

    pub async fn install(&self, vm_id: &str, image: ImageSource) -> Result<VmInfo, VmError> {
        check_vm_id(vm_id)?;
        let args = json!({ "vmId": vm_id, "image": image });
        let info = decode(self.call("vm_install", args).await?)?;
        tracing::info!("vm_install_started");
        self.bound(info)
    }

    pub async fn start(&self, vm_id: &str) -> Result<VmInfo, VmError> {
        check_vm_id(vm_id)?;
        let info = decode(self.call("vm_start", json!({ "vmId": vm_id })).await?)?;
        tracing::info!("vm_started");
        self.bound(info)
    }

    pub async fn stop(&self, vm_id: &str) -> Result<VmInfo, VmError> {
        check_vm_id(vm_id)?;
        let info = decode(self.call("vm_stop", json!({ "vmId": vm_id })).await?)?;
        tracing::info!("vm_stopped");
        self.bound(info)
    }

    /// Refused (`InUse`) while a bot works in the VM: nothing reaches the helper then.
    pub async fn delete(&self, vm_id: &str) -> Result<(), VmError> {
        check_vm_id(vm_id)?;
        if let Some(b) = bound_bot(&self.bots()?, vm_id) {
            return Err(VmError::InUse(b.id.clone()));
        }
        self.call("vm_delete", json!({ "vmId": vm_id })).await?;
        tracing::info!("vm_deleted");
        Ok(())
    }

    pub async fn show(&self, vm_id: &str) -> Result<(), VmError> {
        check_vm_id(vm_id)?;
        self.call("vm_show", json!({ "vmId": vm_id })).await?;
        Ok(())
    }

    /// The VM runs and its guest helper is connected with its permissions, within `timeout`.
    /// Not installed or failed: `vm_not_ready`. Stopped: started once. Then the state is read
    /// every second until it runs with a connected guest; past `timeout`, `guest_unavailable`.
    /// A guest without Accessibility, Screen Recording or Input Monitoring:
    /// `guest_unavailable` with [`GUEST_PERMISSION_TEXT`]. A guest the host refused for its
    /// protocol version (outdated, not connected): `guest_outdated` at once.
    pub async fn ensure_running(&self, vm_id: &str, timeout: Duration) -> Result<VmInfo, VmError> {
        check_vm_id(vm_id)?;
        let deadline = tokio::time::Instant::now() + timeout;
        let mut info = self.status(vm_id).await?;
        let mut started = false;
        loop {
            if !info.installed || info.state == VmState::Failed {
                return Err(VmError::code_of(
                    "vm_not_ready",
                    "The virtual machine is not installed.",
                ));
            }
            match info.state {
                VmState::Stopped if !started => {
                    started = true;
                    info = decode(self.call("vm_start", json!({ "vmId": vm_id })).await?)?;
                    tracing::info!("vm_started");
                    continue;
                }
                VmState::Running if info.guest_connected => {
                    if info.guest_permission_missing() {
                        return Err(VmError::code_of("guest_unavailable", GUEST_PERMISSION_TEXT));
                    }
                    return Ok(info);
                }
                _ if info.guest_outdated && !info.guest_connected => {
                    return Err(VmError::code_of("guest_outdated", GUEST_OUTDATED_TEXT));
                }
                _ => {}
            }
            let now = tokio::time::Instant::now();
            if now >= deadline {
                tracing::warn!(state = ?info.state, "vm_guest_wait_timed_out");
                return Err(VmError::code_of("guest_unavailable", GUEST_TIMEOUT_TEXT));
            }
            tokio::time::sleep(ENSURE_POLL.min(deadline - now)).await;
            info = self.status(vm_id).await?;
        }
    }
}

type VmResult<T> = Result<T, VmError>;

async fn host_route(State(vms): State<Arc<VmService>>) -> VmResult<Json<VmHost>> {
    vms.host().await.map(Json)
}

async fn list_route(State(vms): State<Arc<VmService>>) -> VmResult<Json<Vec<VmInfo>>> {
    vms.list().await.map(Json)
}

async fn create_route(
    State(vms): State<Arc<VmService>>,
    Coded(Json(spec)): Coded<Json<VmSpec>>,
) -> VmResult<Json<VmInfo>> {
    vms.create(spec).await.map(Json)
}

async fn get_route(
    State(vms): State<Arc<VmService>>,
    Coded(AxPath(id)): Coded<AxPath<String>>,
) -> VmResult<Json<VmInfo>> {
    vms.get(&id).await.map(Json)
}

async fn patch_route(
    State(vms): State<Arc<VmService>>,
    Coded(AxPath(id)): Coded<AxPath<String>>,
    Coded(Json(patch)): Coded<Json<VmPatch>>,
) -> VmResult<Json<VmInfo>> {
    vms.update(&id, patch).await.map(Json)
}

async fn delete_route(
    State(vms): State<Arc<VmService>>,
    Coded(AxPath(id)): Coded<AxPath<String>>,
) -> VmResult<StatusCode> {
    vms.delete(&id).await.map(|()| StatusCode::NO_CONTENT)
}

async fn install_route(
    State(vms): State<Arc<VmService>>,
    Coded(AxPath(id)): Coded<AxPath<String>>,
    Coded(Json(image)): Coded<Json<ImageSource>>,
) -> VmResult<Json<VmInfo>> {
    vms.install(&id, image).await.map(Json)
}

async fn start_route(
    State(vms): State<Arc<VmService>>,
    Coded(AxPath(id)): Coded<AxPath<String>>,
) -> VmResult<Json<VmInfo>> {
    vms.start(&id).await.map(Json)
}

async fn stop_route(
    State(vms): State<Arc<VmService>>,
    Coded(AxPath(id)): Coded<AxPath<String>>,
) -> VmResult<Json<VmInfo>> {
    vms.stop(&id).await.map(Json)
}

async fn show_route(
    State(vms): State<Arc<VmService>>,
    Coded(AxPath(id)): Coded<AxPath<String>>,
) -> VmResult<StatusCode> {
    vms.show(&id).await.map(|()| StatusCode::NO_CONTENT)
}

/// `GET /api/bots/vms/host`; `GET`, `POST /api/bots/vms`; `GET`, `PATCH`, `DELETE`
/// `/api/bots/vms/{vm_id}` (DELETE: 204); `POST /api/bots/vms/{vm_id}/install` (body an
/// `ImageSource`), `start`, `stop`, `show` (204). Errors are the bots error JSON
/// `{"error": "<text>", "code": "<code>"}`.
pub fn vm_router(vms: Arc<VmService>) -> Router {
    Router::new()
        .route("/api/bots/vms/host", get(host_route))
        .route("/api/bots/vms", get(list_route).post(create_route))
        .route(
            "/api/bots/vms/{vm_id}",
            get(get_route).patch(patch_route).delete(delete_route),
        )
        .route("/api/bots/vms/{vm_id}/install", post(install_route))
        .route("/api/bots/vms/{vm_id}/start", post(start_route))
        .route("/api/bots/vms/{vm_id}/stop", post(stop_route))
        .route("/api/bots/vms/{vm_id}/show", post(show_route))
        .with_state(vms)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::computer::HelperResponse;
    use crate::inbox::{InboxOrigin, InboxSource, NewInboxEntry};
    use crate::model::{BotMode, BotStatus};
    use crate::test_support::{FakeHelper, FakeStep, TEST_MCP_TOKEN, runtime, test_bot};
    use axum::body::Body;
    use axum::http::{Request, header};
    use parking_lot::Mutex;
    use std::collections::{HashMap, VecDeque};
    use tower::ServiceExt;

    /// Records `serde_json::to_value(&req)` of every request and answers scripted results per
    /// tool. The last reply of a tool repeats once its queue is down to one.
    #[derive(Default)]
    struct FakeHelperClient {
        sent: Mutex<Vec<Value>>,
        replies: Mutex<HashMap<String, VecDeque<Result<Value, HelperError>>>>,
    }

    impl FakeHelperClient {
        fn reply(&self, tool: &str, r: Result<Value, HelperError>) {
            self.replies
                .lock()
                .entry(tool.to_string())
                .or_default()
                .push_back(r);
        }

        fn sent(&self, tool: &str) -> Vec<Value> {
            self.sent
                .lock()
                .iter()
                .filter(|r| r["tool"] == tool)
                .cloned()
                .collect()
        }
    }

    #[async_trait::async_trait]
    impl HelperClient for FakeHelperClient {
        async fn call(
            &self,
            req: HelperRequest,
        ) -> Result<crate::computer::HelperResponse, HelperError> {
            self.sent.lock().push(serde_json::to_value(&req).unwrap());
            let mut replies = self.replies.lock();
            let q = replies.entry(req.tool.clone()).or_default();
            let r = if q.len() > 1 {
                q.pop_front()
            } else {
                q.front().cloned()
            };
            r.unwrap_or_else(|| Ok(json!({})))
                .map(|v| FakeHelper::ok_response(&req.id, v))
        }
    }

    fn status(state: &str, edit: impl FnOnce(&mut Value)) -> Value {
        let mut v = json!({
            "id": "vm_1", "name": "Work VM", "state": state, "cpuCount": 4,
            "memoryBytes": 8_589_934_592u64, "diskBytes": 85_899_345_920u64, "installed": true,
            "guestConnected": false, "guestReady": false, "guestOutdated": false,
        });
        edit(&mut v);
        v
    }

    fn ready(v: &mut Value) {
        v["guestConnected"] = json!(true);
        v["guestReady"] = json!(true);
        v["accessibility"] = json!(true);
        v["screenRecording"] = json!(true);
        v["inputMonitoring"] = json!(true);
    }

    fn bot_session() -> Bot {
        test_bot("bot_a", "thread_a")
    }

    fn bot_vm(vm_id: &str) -> Bot {
        let mut b = test_bot("bot_b", "thread_b");
        b.workspace = BotWorkspace::Vm {
            vm_id: vm_id.into(),
        };
        b
    }

    fn service() -> (
        tempfile::TempDir,
        Arc<FakeHelperClient>,
        VmService,
        Arc<BotStore>,
    ) {
        let dir = tempfile::tempdir().unwrap();
        let fs = Arc::new(fondation_store::FondationStore::open(dir.path()).unwrap());
        let store = Arc::new(BotStore::new(fs));
        let helper = Arc::new(FakeHelperClient::default());
        let svc = VmService::new(helper.clone(), store.clone());
        (dir, helper, svc, store)
    }

    #[test]
    fn workspace_json_shapes() {
        assert_eq!(request_workspace(&bot_session()), json!({"kind":"session"}));
        assert_eq!(
            request_workspace(&bot_vm("vm_1")),
            json!({"kind":"vm","vmId":"vm_1"})
        );
        assert_eq!(
            serde_json::to_value(BotWorkspace::Vm {
                vm_id: "vm_1".into()
            })
            .unwrap(),
            json!({"kind":"vm","vmId":"vm_1"})
        );
    }

    #[test]
    fn vm_info_reads_the_helper_status() {
        let mut v = status("running", ready);
        let info: VmInfo = serde_json::from_value(v.clone()).unwrap();
        assert_eq!(info.state, VmState::Running);
        assert_eq!(info.input_monitoring, Some(true));
        assert_eq!(info.bound_bot_id, None);
        assert!(!info.guest_permission_missing());
        // An older guest does not report Input Monitoring: the key stays out.
        v.as_object_mut().unwrap().remove("inputMonitoring");
        let old: VmInfo = serde_json::from_value(v).unwrap();
        assert_eq!(old.input_monitoring, None);
        assert!(!old.guest_permission_missing());
        assert!(
            serde_json::to_value(&old)
                .unwrap()
                .get("inputMonitoring")
                .is_none()
        );
        let denied: VmInfo = serde_json::from_value(status("running", |v| {
            ready(v);
            v["inputMonitoring"] = json!(false);
        }))
        .unwrap();
        assert!(denied.guest_permission_missing());
    }

    #[test]
    fn assignment_refuses_vm_bound_to_other_bot() {
        let bots = vec![bot_session(), bot_vm("vm_1")];
        let vm1 = BotWorkspace::Vm {
            vm_id: "vm_1".into(),
        };
        let e = check_workspace_assignment(&bots, "bot_a", &vm1).unwrap_err();
        assert!(matches!(&e, VmError::InUse(b) if b == "bot_b"), "{e:?}");
        assert_eq!(
            (e.code(), e.http_status()),
            ("vm_in_use", StatusCode::CONFLICT)
        );
        assert!(check_workspace_assignment(&bots, "bot_b", &vm1).is_ok());
        assert!(check_workspace_assignment(&bots, "bot_a", &BotWorkspace::Session).is_ok());
        let bad = BotWorkspace::Vm {
            vm_id: "a/b".into(),
        };
        let e = check_workspace_assignment(&bots, "bot_a", &bad).unwrap_err();
        assert_eq!(e.code(), "bad_request");
    }

    #[test]
    fn error_codes_and_statuses_are_contract_pairs() {
        let helper = |code: &str| {
            VmError::Helper(HelperError::from_body_for(
                "vm_start",
                &crate::computer::HelperErrorBody {
                    code: code.into(),
                    message: "fixed".into(),
                },
            ))
        };
        let mut all: Vec<VmError> = crate::computer::VM_ERROR_CODES
            .iter()
            .map(|c| helper(if *c == "vm_failed" { "error" } else { c }))
            .collect();
        all.push(VmError::code_of("guest_outdated", GUEST_OUTDATED_TEXT));
        all.push(helper("invalid_args"));
        all.push(helper("not_found"));
        all.push(VmError::Helper(HelperError::HelperUnavailable("x".into())));
        all.push(VmError::Helper(HelperError::Protocol("x".into())));
        all.push(VmError::InUse("bot_b".into()));
        all.push(VmError::code_of("guest_unavailable", GUEST_TIMEOUT_TEXT));
        for e in &all {
            assert!(
                codes::is_contract(e.code(), e.http_status().as_u16()),
                "{} {}",
                e.code(),
                e.http_status()
            );
        }
        assert_eq!(helper("vm_not_found").http_status(), StatusCode::NOT_FOUND);
        assert_eq!(helper("invalid_args").code(), "bad_request");
        // The helper's text of a failed helper call is never shown.
        let down = VmError::Helper(HelperError::HelperUnavailable("/private/x".into()));
        assert_eq!(down.http_status(), StatusCode::SERVICE_UNAVAILABLE);
        assert!(!down.message().contains("/private"));
    }

    #[tokio::test]
    async fn create_forwards_spec() {
        let (_d, helper, svc, _store) = service();
        helper.reply(
            "vm_create",
            Ok(status("created", |v| v["installed"] = json!(false))),
        );
        let info = svc
            .create(VmSpec {
                name: " Work VM ".into(),
                cpu_count: 4,
                memory_bytes: 8_589_934_592,
                disk_bytes: 85_899_345_920,
            })
            .await
            .unwrap();
        assert_eq!(info.state, VmState::Created);
        let sent = helper.sent("vm_create");
        assert_eq!(sent.len(), 1);
        assert_eq!(
            sent[0]["args"],
            json!({"name": "Work VM", "cpuCount": 4, "memoryBytes": 8_589_934_592u64, "diskBytes": 85_899_345_920u64})
        );
        assert_eq!(sent[0]["workspace"], json!({"kind": "session"}));
        // `update` sends only the fields it got, with the VM id.
        helper.reply("vm_update", Ok(status("stopped", |_| {})));
        svc.update(
            "vm_1",
            VmPatch {
                cpu_count: Some(6),
                ..VmPatch::default()
            },
        )
        .await
        .unwrap();
        assert_eq!(
            helper.sent("vm_update")[0]["args"],
            json!({"vmId": "vm_1", "cpuCount": 6})
        );
        helper.reply(
            "vm_install",
            Ok(status("downloading", |v| v["installed"] = json!(false))),
        );
        svc.install("vm_1", ImageSource::Latest).await.unwrap();
        assert_eq!(
            helper.sent("vm_install")[0]["args"],
            json!({"vmId": "vm_1", "image": {"kind": "latest"}})
        );
    }

    #[tokio::test]
    async fn list_and_get_name_the_bound_bot() {
        let (_d, helper, svc, store) = service();
        store.create_bot(&bot_vm("vm_1")).unwrap();
        helper.reply(
            "vm_list",
            Ok(json!([
                status("stopped", |_| {}),
                status("stopped", |v| v["id"] = json!("vm_2"))
            ])),
        );
        let list = svc.list().await.unwrap();
        assert_eq!(list[0].bound_bot_id.as_deref(), Some("bot_b"));
        assert_eq!(list[1].bound_bot_id, None);
        helper.reply("vm_status", Ok(status("stopped", |_| {})));
        assert_eq!(
            svc.get("vm_1").await.unwrap().bound_bot_id.as_deref(),
            Some("bot_b")
        );
    }

    #[tokio::test]
    async fn delete_refuses_bound_vm() {
        let (_d, helper, svc, store) = service();
        store.create_bot(&bot_vm("vm_1")).unwrap();
        let e = svc.delete("vm_1").await.unwrap_err();
        assert_eq!(e.code(), "vm_in_use");
        assert!(helper.sent("vm_delete").is_empty());
        svc.delete("vm_2").await.unwrap();
        assert_eq!(helper.sent("vm_delete")[0]["args"], json!({"vmId": "vm_2"}));
    }

    #[tokio::test(start_paused = true)]
    async fn ensure_running_starts_and_waits_for_guest() {
        let (_d, helper, svc, _store) = service();
        helper.reply("vm_status", Ok(status("stopped", |_| {})));
        helper.reply("vm_status", Ok(status("starting", |_| {})));
        helper.reply("vm_status", Ok(status("running", |_| {})));
        helper.reply("vm_status", Ok(status("running", ready)));
        helper.reply("vm_start", Ok(status("starting", |_| {})));
        let info = svc
            .ensure_running("vm_1", Duration::from_secs(GUEST_READY_TIMEOUT_SECS))
            .await
            .unwrap();
        assert!(info.guest_connected && info.guest_ready);
        assert_eq!(helper.sent("vm_start").len(), 1);
        assert_eq!(helper.sent("vm_status").len(), 4);
    }

    #[tokio::test(start_paused = true)]
    async fn ensure_running_times_out() {
        let (_d, helper, svc, _store) = service();
        helper.reply("vm_status", Ok(status("running", |_| {})));
        let started = tokio::time::Instant::now();
        let e = svc
            .ensure_running("vm_1", Duration::from_secs(GUEST_READY_TIMEOUT_SECS))
            .await
            .unwrap_err();
        assert_eq!(e.code(), "guest_unavailable");
        assert!(!e.is_guest_permission());
        assert!(started.elapsed() >= Duration::from_secs(GUEST_READY_TIMEOUT_SECS));
        assert!(helper.sent("vm_start").is_empty());
    }

    #[tokio::test]
    async fn ensure_running_refuses_uninstalled() {
        let (_d, helper, svc, _store) = service();
        helper.reply(
            "vm_status",
            Ok(status("created", |v| v["installed"] = json!(false))),
        );
        let e = svc
            .ensure_running("vm_1", Duration::from_secs(1))
            .await
            .unwrap_err();
        assert_eq!(e.code(), "vm_not_ready");
        assert!(helper.sent("vm_start").is_empty());
        let (_d, helper, svc, _store) = service();
        helper.reply("vm_status", Ok(status("failed", |_| {})));
        let e = svc
            .ensure_running("vm_1", Duration::from_secs(1))
            .await
            .unwrap_err();
        assert_eq!(e.code(), "vm_not_ready");
    }

    #[tokio::test(start_paused = true)]
    async fn ensure_running_fails_fast_on_an_outdated_guest() {
        let (_d, helper, svc, _store) = service();
        helper.reply(
            "vm_status",
            Ok(status("running", |v| v["guestOutdated"] = json!(true))),
        );
        let started = tokio::time::Instant::now();
        let e = svc
            .ensure_running("vm_1", Duration::from_secs(GUEST_READY_TIMEOUT_SECS))
            .await
            .unwrap_err();
        assert_eq!(e.code(), "guest_outdated");
        assert_eq!(e.http_status(), StatusCode::CONFLICT);
        assert!(started.elapsed() < Duration::from_secs(1));
        assert_eq!(helper.sent("vm_status").len(), 1);
    }

    #[tokio::test]
    async fn ensure_running_blocks_on_guest_permissions() {
        for missing in ["accessibility", "screenRecording", "inputMonitoring"] {
            let (_d, helper, svc, _store) = service();
            helper.reply(
                "vm_status",
                Ok(status("running", |v| {
                    ready(v);
                    v[missing] = json!(false);
                })),
            );
            let e = svc
                .ensure_running("vm_1", Duration::from_secs(1))
                .await
                .unwrap_err();
            assert_eq!(e.code(), "guest_unavailable", "{missing}");
            assert!(e.is_guest_permission(), "{missing}");
            assert_eq!(e.message(), GUEST_PERMISSION_TEXT);
        }
    }

    #[tokio::test]
    async fn ensure_running_passes_helper_errors_on() {
        let (_d, helper, svc, _store) = service();
        helper.reply("vm_status", Ok(status("stopped", |_| {})));
        helper.reply(
            "vm_start",
            Err(HelperError::Vm {
                code: "vm_limit",
                message: "Two virtual machines are already running on this Mac.".into(),
            }),
        );
        let e = svc
            .ensure_running("vm_1", Duration::from_secs(1))
            .await
            .unwrap_err();
        assert_eq!(e.code(), "vm_limit");
    }

    async fn route(
        app: Router,
        method: &str,
        uri: &str,
        body: Option<Value>,
    ) -> (StatusCode, Value) {
        let mut req = Request::builder().method(method).uri(uri);
        let body = match body {
            Some(b) => {
                req = req.header(header::CONTENT_TYPE, "application/json");
                Body::from(b.to_string())
            }
            None => Body::empty(),
        };
        let resp = app.oneshot(req.body(body).unwrap()).await.unwrap();
        let status = resp.status();
        let bytes = axum::body::to_bytes(resp.into_body(), usize::MAX)
            .await
            .unwrap();
        (
            status,
            serde_json::from_slice(&bytes).unwrap_or(Value::Null),
        )
    }

    #[tokio::test]
    async fn vm_routes_answer() {
        let (_d, helper, svc, store) = service();
        store.create_bot(&bot_vm("vm_1")).unwrap();
        let host = json!({
            "supported": true, "reason": null, "maxCpu": 8, "maxMemoryBytes": 17_179_869_184u64,
            "defaultCpu": 4, "defaultMemoryBytes": 8_589_934_592u64,
            "defaultDiskBytes": 85_899_345_920u64, "minDiskBytes": 68_719_476_736u64,
        });
        helper.reply("vm_host", Ok(host.clone()));
        let app = vm_router(Arc::new(svc));
        let (s, v) = route(app.clone(), "GET", "/api/bots/vms/host", None).await;
        assert_eq!(s, StatusCode::OK);
        assert_eq!(v, host);
        let (s, v) = route(app.clone(), "DELETE", "/api/bots/vms/vm_1", None).await;
        assert_eq!(s, StatusCode::CONFLICT);
        assert_eq!(v["code"], "vm_in_use");
        assert!(v["error"].is_string());
        assert!(helper.sent("vm_delete").is_empty());
        let (s, _) = route(app.clone(), "DELETE", "/api/bots/vms/vm_2", None).await;
        assert_eq!(s, StatusCode::NO_CONTENT);
        helper.reply(
            "vm_start",
            Err(HelperError::Vm {
                code: "vm_not_found",
                message: "No such virtual machine.".into(),
            }),
        );
        let (s, v) = route(app.clone(), "POST", "/api/bots/vms/vm_9/start", None).await;
        assert_eq!(s, StatusCode::NOT_FOUND);
        assert_eq!(
            v,
            json!({"error": "No such virtual machine.", "code": "vm_not_found"})
        );
        // A body the extractor refuses is a coded bad request that never quotes it.
        let (s, v) = route(
            app.clone(),
            "POST",
            "/api/bots/vms",
            Some(json!({"name": "secret-name"})),
        )
        .await;
        assert_eq!(s, StatusCode::BAD_REQUEST);
        assert_eq!(v["code"], "bad_request");
        assert!(!v.to_string().contains("secret-name"));
        helper.reply(
            "vm_install",
            Ok(status("downloading", |v| v["installed"] = json!(false))),
        );
        let (s, v) = route(
            app.clone(),
            "POST",
            "/api/bots/vms/vm_2/install",
            Some(json!({"kind": "file", "path": "/tmp/x.ipsw"})),
        )
        .await;
        assert_eq!(s, StatusCode::OK, "{v}");
        assert_eq!(
            helper.sent("vm_install")[0]["args"]["image"],
            json!({"kind": "file", "path": "/tmp/x.ipsw"})
        );
        helper.reply(
            "vm_status",
            Err(HelperError::HelperUnavailable("timed out".into())),
        );
        let (s, v) = route(app, "GET", "/api/bots/vms/vm_2", None).await;
        assert_eq!(s, StatusCode::SERVICE_UNAVAILABLE);
        assert_eq!(v["code"], "helper_unavailable");
    }

    /// The VM routes are part of `bots_router`, next to `/api/bots/{id}`.
    #[tokio::test]
    async fn bots_router_serves_the_vm_routes() {
        let dir = tempfile::tempdir().unwrap();
        let t = runtime(dir.path());
        t.rt.store.create_bot(&bot_vm("vm_1")).unwrap();
        let app = crate::api::bots_router(t.rt.clone());
        let (s, v) = route(app.clone(), "DELETE", "/api/bots/vms/vm_1", None).await;
        assert_eq!(
            (s, v["code"].as_str()),
            (StatusCode::CONFLICT, Some("vm_in_use"))
        );
        let (s, v) = route(app, "GET", "/api/bots/bot_b", None).await;
        assert_eq!(s, StatusCode::OK);
        assert_eq!(v["bot"]["workspace"], json!({"kind": "vm", "vmId": "vm_1"}));
    }

    fn capture_reply() -> HelperResponse {
        use base64::Engine;
        let b64 = base64::engine::general_purpose::STANDARD;
        HelperResponse {
            screenshot_jpeg_b64: Some(b64.encode(b"full")),
            thumb_jpeg_b64: Some(b64.encode(b"thumb")),
            ..FakeHelper::ok_response("", json!({"width": 1280, "height": 800}))
        }
    }

    async fn mcp_call(
        t: &crate::test_support::TestRuntime,
        thread: &str,
        name: &str,
    ) -> (StatusCode, Value) {
        mcp_call_with(t, thread, name, json!({})).await
    }

    async fn mcp_call_with(
        t: &crate::test_support::TestRuntime,
        thread: &str,
        name: &str,
        args: Value,
    ) -> (StatusCode, Value) {
        let body = json!({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":name,"arguments":args}});
        let req = Request::post(format!("/mcp/computer/{thread}"))
            .header(header::CONTENT_TYPE, "application/json")
            .header(header::AUTHORIZATION, format!("Bearer {TEST_MCP_TOKEN}"))
            .body(Body::from(body.to_string()))
            .unwrap();
        let resp = crate::computer::mcp::mcp_routes()
            .with_state(t.rt.clone())
            .oneshot(req)
            .await
            .unwrap();
        let status = resp.status();
        let bytes = axum::body::to_bytes(resp.into_body(), usize::MAX)
            .await
            .unwrap();
        (
            status,
            serde_json::from_slice(&bytes).unwrap_or(Value::Null),
        )
    }

    async fn run_turn_of(
        t: &crate::test_support::TestRuntime,
        bot_id: &str,
    ) -> (Arc<crate::supervisor::ActiveTurn>, Arc<tokio::sync::Notify>) {
        let gate = Arc::new(tokio::sync::Notify::new());
        t.engine.script(vec![FakeStep::Gate(gate.clone())]);
        t.rt.store
            .push_inbox(
                NewInboxEntry {
                    bot_id: bot_id.into(),
                    source: InboxSource::App,
                    source_ref: None,
                    coalesce_key: None,
                    body: "work".into(),
                    origin: InboxOrigin::Local,
                },
                1,
            )
            .unwrap();
        t.rt.supervisor.start();
        t.rt.supervisor.notify(bot_id);
        let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
        loop {
            if let Some(turn) = t.rt.supervisor.active_turn(bot_id)
                && t.engine.contexts.lock().iter().any(|c| c.bot.id == bot_id)
            {
                return (turn, gate);
            }
            assert!(tokio::time::Instant::now() < deadline, "no turn started");
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    }

    /// End to end on the P1 runtime: a VM bot's tool call goes to its VM, a session bot's to
    /// the session, and no banner of the VM turn reaches the host.
    #[tokio::test]
    #[cfg_attr(
        windows,
        ignore = "computer use is Mac only: on Windows the MCP route answers unsupported_on_platform"
    )]
    async fn vm_bot_tool_call_is_routed_to_vm() {
        let dir = tempfile::tempdir().unwrap();
        let t = runtime(dir.path());
        t.rt.store.create_bot(&bot_session()).unwrap();
        t.rt.store.create_bot(&bot_vm("vm_1")).unwrap();
        for th in ["thread_a", "thread_b"] {
            t.rt.mcp_tokens.preset(th, TEST_MCP_TOKEN);
        }
        let vm_ws = BotWorkspace::Vm {
            vm_id: "vm_1".into(),
        };
        let mut running = status("running", ready);
        running["id"] = json!("vm_1");
        t.helper
            .push_reply("vm_status", Ok(FakeHelper::ok_response("", running)));
        t.helper.push_reply("screenshot", Ok(capture_reply()));
        let (turn, gate) = run_turn_of(&t, "bot_b").await;
        assert_eq!(turn.workspace, vm_ws);
        let (s, v) = mcp_call(&t, "thread_b", "screenshot").await;
        assert_eq!(s, StatusCode::OK, "{v}");
        let shots = t.helper.calls_for("screenshot");
        assert_eq!(shots.len(), 1);
        assert_eq!(
            serde_json::to_value(&shots[0].workspace).unwrap(),
            json!({"kind": "vm", "vmId": "vm_1"})
        );
        gate.notify_one();
        let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
        while t.rt.supervisor.active_turn("bot_b").is_some() {
            assert!(tokio::time::Instant::now() < deadline, "turn did not end");
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        let banners = t.helper.calls_for("set_banner");
        assert!(!banners.is_empty());
        assert!(
            banners.iter().all(|b| b.workspace == vm_ws),
            "no set_banner for the host during the VM bot's turn"
        );
        // The session bot's calls stay in the session.
        t.helper.push_reply("screenshot", Ok(capture_reply()));
        let (turn, gate) = run_turn_of(&t, "bot_a").await;
        assert_eq!(turn.workspace, BotWorkspace::Session);
        let (s, v) = mcp_call(&t, "thread_a", "screenshot").await;
        assert_eq!(s, StatusCode::OK, "{v}");
        let shots = t.helper.calls_for("screenshot");
        assert_eq!(shots.len(), 2);
        assert_eq!(shots[1].workspace, BotWorkspace::Session);
        gate.notify_one();
    }

    const TEXTEDIT: &str = "com.apple.TextEdit";

    /// The VM bot in Full Access (a `click` runs without a card), its VM running with a ready
    /// guest, and `inspect` answering a TextEdit button.
    fn vm_auto_rig(t: &crate::test_support::TestRuntime) {
        let mut b = bot_vm("vm_1");
        b.mode = BotMode::FullAccess;
        t.rt.store.create_bot(&b).unwrap();
        t.rt.mcp_tokens.preset("thread_b", TEST_MCP_TOKEN);
        let mut running = status("running", ready);
        running["id"] = json!("vm_1");
        t.helper
            .push_reply("vm_status", Ok(FakeHelper::ok_response("", running)));
        t.helper.push_reply(
            "inspect",
            Ok(FakeHelper::ok_response(
                "",
                json!({
                    "frontmostApp": TEXTEDIT, "elementApp": TEXTEDIT,
                    "elementRole": "AXButton", "focusKnown": true,
                }),
            )),
        );
    }

    fn vm_json(r: &HelperRequest) -> Value {
        serde_json::to_value(&r.workspace).unwrap()
    }

    /// Review I2: a guest that goes silent in a VM turn while the host helper still answers
    /// its own `status` is `guest_unavailable`, never a host helper failure: no relaunch, no
    /// resync of the host, no "not responding" block after three. M4: `click` and its
    /// `inspect` go to the VM.
    #[tokio::test]
    #[cfg_attr(
        windows,
        ignore = "computer use is Mac only: on Windows the MCP route answers unsupported_on_platform"
    )]
    async fn silent_guest_is_not_a_host_helper_failure() {
        let dir = tempfile::tempdir().unwrap();
        let t = runtime(dir.path());
        vm_auto_rig(&t);
        let (turn, gate) = run_turn_of(&t, "bot_b").await;
        let vm = json!({"kind": "vm", "vmId": "vm_1"});
        for i in 0..4 {
            t.helper.push_reply(
                "click",
                Err(HelperError::HelperUnavailable("timed out".into())),
            );
            let (s, v) =
                mcp_call_with(&t, "thread_b", "click", json!({"x": 10 + i, "y": 20})).await;
            assert_eq!(s, StatusCode::OK, "{v}");
            let text = v.to_string();
            assert!(text.contains("guest_unavailable"), "{text}");
            assert!(!text.contains("helper_unavailable"), "{text}");
            // Past the block grace, so a host failure would block at the third.
            t.clock_skew_ms.fetch_add(
                i64::try_from(crate::supervisor::HELPER_BLOCK_GRACE.as_millis()).unwrap() + 1,
                std::sync::atomic::Ordering::SeqCst,
            );
        }
        assert_eq!(t.rt.supervisor.helper_failure_count("bot_b"), 0);
        let b = t.rt.store.get_bot("bot_b").unwrap().unwrap();
        assert_ne!(b.status, BotStatus::Blocked, "{:?}", b.status_reason);
        assert_ne!(
            b.status_reason.as_deref(),
            Some(crate::supervisor::HELPER_BLOCKED_REASON)
        );
        // M4: the click and the inspect before it went to the VM.
        let clicks = t.helper.calls_for("click");
        assert_eq!(clicks.len(), 4);
        assert!(clicks.iter().all(|c| vm_json(c) == vm));
        let inspects = t.helper.calls_for("inspect");
        assert!(!inspects.is_empty());
        assert!(inspects.iter().all(|c| vm_json(c) == vm));
        // The host was probed in the session, never in the VM.
        assert!(
            t.helper
                .calls_for("status")
                .iter()
                .any(|c| c.workspace == BotWorkspace::Session)
        );
        assert_eq!(
            turn.workspace,
            BotWorkspace::Vm {
                vm_id: "vm_1".into()
            }
        );
        gate.notify_one();
    }

    /// Review I2, the other side: when the host helper does not answer its `status` either,
    /// the failure is the host's (counted, so relaunched).
    #[tokio::test]
    #[cfg_attr(
        windows,
        ignore = "computer use is Mac only: on Windows the MCP route answers unsupported_on_platform"
    )]
    async fn silent_host_in_a_vm_turn_is_a_helper_failure() {
        let dir = tempfile::tempdir().unwrap();
        let t = runtime(dir.path());
        vm_auto_rig(&t);
        let (_turn, gate) = run_turn_of(&t, "bot_b").await;
        t.helper.push_reply(
            "click",
            Err(HelperError::HelperUnavailable("timed out".into())),
        );
        t.helper
            .push_reply("status", Err(HelperError::HelperUnavailable("down".into())));
        let (s, v) = mcp_call_with(&t, "thread_b", "click", json!({"x": 1, "y": 2})).await;
        assert_eq!(s, StatusCode::OK, "{v}");
        assert!(v.to_string().contains("helper_unavailable"), "{v}");
        assert_eq!(t.rt.supervisor.helper_failure_count("bot_b"), 1);
        gate.notify_one();
    }

    /// Review M4: a PATCH of the bot's workspace during its VM turn changes the next turn
    /// only: the running turn keeps its VM.
    #[tokio::test]
    #[cfg_attr(
        windows,
        ignore = "computer use is Mac only: on Windows the MCP route answers unsupported_on_platform"
    )]
    async fn patch_during_a_vm_turn_keeps_the_turn_in_its_vm() {
        let dir = tempfile::tempdir().unwrap();
        let t = runtime(dir.path());
        vm_auto_rig(&t);
        let (turn, gate) = run_turn_of(&t, "bot_b").await;
        let req = Request::patch("/api/bots/bot_b")
            .header(header::CONTENT_TYPE, "application/json")
            .body(Body::from(
                json!({"workspace": {"kind": "session"}}).to_string(),
            ))
            .unwrap();
        let resp = crate::api::bots_router(t.rt.clone())
            .oneshot(req)
            .await
            .unwrap();
        assert_eq!(resp.status(), StatusCode::OK);
        let stored = t.rt.store.get_bot("bot_b").unwrap().unwrap();
        assert_eq!(stored.workspace, BotWorkspace::Session);
        assert_eq!(
            turn.workspace,
            BotWorkspace::Vm {
                vm_id: "vm_1".into()
            }
        );
        t.helper.push_reply("screenshot", Ok(capture_reply()));
        let (s, v) = mcp_call(&t, "thread_b", "screenshot").await;
        assert_eq!(s, StatusCode::OK, "{v}");
        let (s, v) = mcp_call_with(&t, "thread_b", "click", json!({"x": 1, "y": 2})).await;
        assert_eq!(s, StatusCode::OK, "{v}");
        let vm = json!({"kind": "vm", "vmId": "vm_1"});
        assert_eq!(vm_json(&t.helper.calls_for("screenshot")[0]), vm);
        assert_eq!(vm_json(&t.helper.calls_for("click")[0]), vm);
        gate.notify_one();
    }
}
