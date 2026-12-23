//! fondationd update channel (: server self-update, OutdatedServerUpdateSection.tsx and
//! SettingsEnvironmentDetailRouteScreen.tsx "Check for updates" / "Update to <v>", provider updates).
//!
//! Releases come from GitHub Releases through the `fondation-update` crate: a signed
//! `fondationd-manifest.json` (+ `.sig`), one signed artifact per platform. The daemon checks the
//! manifest signature, the artifact SHA-256 and signature against the public key built into the
//! binary, refuses downgrades, replaces its own binary atomically (health check, rollback to
//! `<exe>.previous` on failure) and restarts in place (exec, same arguments). On Windows the
//! artifact is a zip holding `fondationd.exe` and `fondationd-launcher.exe`, installed together.
//!
//! When the daemon runs inside the macOS app bundle (`Contents/Helpers/fondationd`), the app
//! updates itself and this helper with Sparkle: self-update is disabled here ("app").
//!
//! Configuration:
//! - `FONDATION_UPDATE_PUBKEY` (build time) or `packaging/update-public-key.txt`: base64 Ed25519
//!   public key. Without it every install is refused ("No update signing key is built into this daemon.").
//! - `FONDATION_UPDATE_CHANNEL` (runtime): `stable` (default) or `beta`.
//! - `FONDATION_UPDATE_MANIFEST_URL` (runtime): manifest location overriding GitHub (mirror,
//!   local server, `file://`); the signature is read from `<url>.sig`.
//! - `FONDATION_GITHUB_TOKEN` / `GITHUB_TOKEN` (runtime): needed while the repository is private.
//! - `FONDATION_PROVIDER_UPDATE_COMMAND` (runtime): shell command used for every provider update,
//!   instead of the driver default (`claude update`, `npm install -g @openai/codex@latest`).

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock};
use std::time::Duration;

use axum::extract::{Path as AxPath, State};
use axum::http::StatusCode;
use axum::routing::{get, post};
use axum::{Json, Router};
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use fondation_update::Channel as ReleaseChannel;
pub use fondation_update::{
    Artifact, EMBEDDED_PUBKEY, Manifest, ReleaseCheck, compare_versions, evaluate, install_binary,
    platform_target, resolve_url, sha256_hex, signed_message, verify_artifact,
};

use crate::FondationRuntime;

/// Version this daemon reports (descriptor, update checks).
pub const CURRENT_VERSION: &str = fondation_runtime::DAEMON_VERSION;

const DEFAULT_MANIFEST_URL: Option<&str> = option_env!("FONDATION_UPDATE_MANIFEST_URL");

/// Explicit manifest location (mirror, local server, `file://`): runtime
/// `FONDATION_UPDATE_MANIFEST_URL`, else the build-time value, else GitHub Releases (`None`).
pub fn manifest_url() -> Option<String> {
    std::env::var("FONDATION_UPDATE_MANIFEST_URL")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .or_else(|| DEFAULT_MANIFEST_URL.map(str::to_string))
}

/// Release channel followed by this daemon (`FONDATION_UPDATE_CHANNEL`, default stable).
pub fn release_channel() -> ReleaseChannel {
    std::env::var("FONDATION_UPDATE_CHANNEL")
        .ok()
        .and_then(|c| c.parse().ok())
        .unwrap_or_default()
}

/// The macOS app owns updates of its embedded daemon (Sparkle).
pub fn managed_by_app() -> bool {
    std::env::current_exe()
        .map(|exe| fondation_update::is_embedded_in_app(&exe))
        .unwrap_or(false)
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UpdateState {
    /// idle | running | failed
    pub status: String,
    /// downloading | installing | resuming
    #[serde(skip_serializing_if = "Option::is_none")]
    pub stage: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub from_version: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub target_version: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProviderUpdateState {
    /// queued | running | succeeded | failed | unchanged
    pub status: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
}

#[derive(Default)]
struct Channel {
    state: UpdateState,
    last_check: Option<ReleaseCheck>,
    providers: HashMap<String, ProviderUpdateState>,
}

fn channel() -> &'static Mutex<Channel> {
    static C: OnceLock<Mutex<Channel>> = OnceLock::new();
    C.get_or_init(|| {
        Mutex::new(Channel {
            state: UpdateState {
                status: "idle".into(),
                ..Default::default()
            },
            ..Default::default()
        })
    })
}

// ---------------------------------------------------------------------------------------------
// Pure helpers (tested)
// ---------------------------------------------------------------------------------------------

/// Classifies a provider update command's result.
pub fn provider_outcome(success: bool, output: &str) -> ProviderUpdateState {
    let lower = output.to_ascii_lowercase();
    let last = output
        .lines()
        .rev()
        .find(|l| !l.trim().is_empty())
        .map(|l| l.trim().chars().take(200).collect());
    if !success {
        return ProviderUpdateState {
            status: "failed".into(),
            message: last,
        };
    }
    if lower.contains("up to date")
        || lower.contains("up-to-date")
        || lower.contains("already")
        || lower.contains("unchanged")
    {
        return ProviderUpdateState {
            status: "unchanged".into(),
            message: None,
        };
    }
    ProviderUpdateState {
        status: "succeeded".into(),
        message: None,
    }
}

/// Windows: the variable holding the provider binary's path for its update command.
const PROVIDER_BIN_VAR: &str = "FONDATION_PROVIDER_BIN";

/// The process running a provider update `command`. Windows: with the binary's path in
/// [`PROVIDER_BIN_VAR`].
fn provider_update_process(command: &str, id: &str, binary: Option<&str>) -> std::process::Command {
    let mut cmd = fondation_platform::shell::script_command_or("/bin/sh", &["-c"], command);
    cmd.env("FONDATION_PROVIDER_ID", id);
    #[cfg(windows)]
    if let Some(b) = binary {
        cmd.env(PROVIDER_BIN_VAR, b);
    }
    #[cfg(not(windows))]
    let _ = binary;
    cmd
}

/// Command used to update one provider (`None` when the driver cannot be updated from Fondation).
pub fn provider_update_command(
    driver_kind: &str,
    binary: Option<&str>,
    override_cmd: Option<&str>,
) -> Option<String> {
    if let Some(cmd) = override_cmd.filter(|c| !c.trim().is_empty()) {
        return Some(cmd.to_string());
    }
    match driver_kind {
        // Windows runs it in PowerShell: the path comes in `FONDATION_PROVIDER_BIN` (never
        // quoted into the script), and npm is `npm.cmd` (PowerShell would pick `npm.ps1`, which
        // script policies often block).
        "claude" if cfg!(windows) => Some(match binary {
            Some(_) => format!("& $env:{PROVIDER_BIN_VAR} update"),
            None => "claude update".into(),
        }),
        "claude" => Some(format!("{} update", binary.unwrap_or("claude"))),
        "codex" if cfg!(windows) => Some("npm.cmd install -g @openai/codex@latest".into()),
        "codex" => Some("npm install -g @openai/codex@latest".into()),
        _ => None,
    }
}

// ---------------------------------------------------------------------------------------------
// ---------------------------------------------------------------------------------------------
// Network and process side
// ---------------------------------------------------------------------------------------------

async fn fetch_manifest() -> Result<(Manifest, fondation_update::Source), String> {
    let key = EMBEDDED_PUBKEY.ok_or("No update signing key is built into this daemon.")?;
    let token = fondation_update::fetch::token_from_env();
    let source = fondation_update::resolve_source(
        release_channel(),
        manifest_url().as_deref(),
        token.as_deref(),
    )
    .await?;
    let manifest =
        fondation_update::fetch_verified_manifest(&source, key, token.as_deref()).await?;
    Ok((manifest, source))
}

pub async fn check() -> Result<ReleaseCheck, String> {
    let (manifest, _) = fetch_manifest().await?;
    let result = evaluate(&manifest, CURRENT_VERSION, &platform_target());
    channel().lock().last_check = Some(result.clone());
    Ok(result)
}

fn set_stage(stage: &str, target: &str) {
    channel().lock().state = UpdateState {
        status: "running".into(),
        stage: Some(stage.into()),
        from_version: Some(CURRENT_VERSION.into()),
        target_version: Some(target.into()),
        message: None,
    };
}

/// The identity of this daemon's program file when it started ([`remember_own_binary`]).
static OWN_BINARY: std::sync::OnceLock<Option<fondation_platform::fs_identity::FileId>> =
    std::sync::OnceLock::new();

/// Keeps the identity of this daemon's program file, at the start of `fondationd up` (Windows):
/// a `fondationd update` from the command line can replace that file while the daemon runs,
/// and the daemon must then not update again over it.
pub fn remember_own_binary() {
    OWN_BINARY.get_or_init(|| {
        std::env::current_exe()
            .ok()
            .and_then(|exe| fondation_platform::fs_identity::file_id(&exe, true).ok())
    });
}

/// True when the file at `exe` is no longer the one this daemon started from.
/// A file that cannot be read now (an update between its two renames) is not called replaced.
fn binary_replaced(started_from: &fondation_platform::fs_identity::FileId, exe: &Path) -> bool {
    fondation_platform::fs_identity::file_id(exe, true).is_ok_and(|now| now != *started_from)
}

/// The identity [`remember_own_binary`] kept, if any.
fn own_binary() -> Option<&'static fondation_platform::fs_identity::FileId> {
    OWN_BINARY.get().and_then(Option::as_ref)
}

/// A newer program already installed under this running daemon: it needs a restart, not
/// another update (which would keep the new program as `.previous`).
fn refuse_if_replaced(
    exe: &Path,
    started_from: Option<&fondation_platform::fs_identity::FileId>,
) -> Result<(), String> {
    match started_from {
        Some(id) if binary_replaced(id, exe) => Err(format!(
            "A newer fondationd is already installed at {}; restart the daemon to use it.",
            fondation_update::shown(exe)
        )),
        _ => Ok(()),
    }
}

async fn run_update(target_version: String) -> Result<(), String> {
    if managed_by_app() {
        return Err(
            "The Fondation app updates this daemon. Use Check for Updates in the app.".into(),
        );
    }
    let exe = std::env::current_exe().map_err(|e| e.to_string())?;
    refuse_if_replaced(&exe, own_binary())?;
    let key = EMBEDDED_PUBKEY.ok_or("No update signing key is built into this daemon.")?;
    set_stage("downloading", &target_version);
    let token = fondation_update::fetch::token_from_env();
    let (manifest, source) = fetch_manifest().await?;
    if manifest.version != target_version {
        return Err(format!("Version {target_version} is no longer offered."));
    }
    fondation_update::ensure_upgrade(CURRENT_VERSION, &manifest.version)?;
    let target = platform_target();
    let artifact = manifest
        .artifacts
        .iter()
        .find(|a| a.target == target)
        .ok_or("No update is published for this platform.")?;
    let bytes = fondation_update::fetch_bytes(
        &source.artifact_url(&artifact.url),
        token.as_deref(),
        source.api_download,
        Duration::from_secs(600),
    )
    .await
    .map_err(|_| "Could not download the update.".to_string())?;
    set_stage("installing", &target_version);
    verify_artifact(&bytes, &manifest.version, artifact, key)?;
    let version = manifest.version.clone();
    let install = |exe: &Path, bytes: &[u8]| {
        fondation_update::install_release(
            exe,
            bytes,
            fondation_store::migrations::SCHEMA_VERSION,
            CURRENT_VERSION,
            &|p| fondation_update::version_health_check(p, &version),
        )
    };
    finish_update(
        &std::env::current_exe,
        own_binary(),
        &bytes,
        &target_version,
        &install,
        &restart_on_new_binary,
    )
    .await
}

/// What installs a verified artifact next to `exe`, and the rollback point it leaves
/// ([`fondation_update::install_release`]).
type Installer<'a> =
    dyn Fn(&Path, &[u8]) -> Result<fondation_update::RollbackPoint, String> + Sync + 'a;

/// Installs a verified artifact (`bytes`) with `install`, then restarts with `restart`. Under
/// the update lock it first checks again that the program is still the one this daemon started
/// from (`started_from`): a `fondationd update` from the command line may have replaced it
/// during the download. The end of [`run_update`], with its installer and restart passed in
/// (tests).
///
/// `program` reads the path of this daemon's program, here and not before the download: off
/// Windows nothing remembers the program it started from, but Linux names one replaced meanwhile
/// `... (deleted)`, and the install then fails instead of putting this version over the one just
/// installed.
async fn finish_update(
    program: &(dyn Fn() -> std::io::Result<PathBuf> + Sync),
    started_from: Option<&fondation_platform::fs_identity::FileId>,
    bytes: &[u8],
    target_version: &str,
    install: &Installer<'_>,
    restart: &(dyn Fn() + Sync),
) -> Result<(), String> {
    let exe = &program().map_err(|e| e.to_string())?;
    {
        // One update at a time in this folder (Windows), from the first temporary file to the
        // schema record.
        let _lock = fondation_update::lock_updates(exe)?;
        // Again under the lock: the download may have taken minutes.
        refuse_if_replaced(exe, started_from)?;
        if let Some(warning) = install(exe, bytes)?.warning() {
            tracing::warn!(warning = %warning, "self_update_rollback_point_incomplete");
        }
        // REL2: `fondationd update --rollback` restores the database copy of this schema
        // (Windows records it with the new `.previous`, in `install_release`).
        #[cfg(not(windows))]
        if let Err(e) = fondation_update::record_previous_schema(
            exe,
            fondation_store::migrations::SCHEMA_VERSION,
        ) {
            tracing::warn!(error = %e, "self_update_previous_schema_not_recorded");
        }
    }
    set_stage("resuming", target_version);
    tracing::info!(target_version = %target_version, "self_update_installed");
    tokio::time::sleep(Duration::from_millis(600)).await;
    // The new binary passed its health check (`install_release`).
    restart();
    Ok(())
}

/// Restarts through the clean shutdown once the new binary is installed: running turns drain or
/// are kept for resume, providers stop, then `fondationd` re-executes the new binary in place.
/// Windows: under its launcher the daemon exits with `EXIT_RESTART_REQUESTED` and the launcher
/// starts the new `fondationd.exe` at once; unsupervised it starts the new binary in a new
/// process. A new launcher takes over at the next logon.
pub fn restart_on_new_binary() {
    crate::host_app::restart_cleanly_in_place();
}

async fn run_provider_update(
    rt: Arc<FondationRuntime>,
    instance_id: String,
    command: String,
    binary: Option<String>,
) {
    tokio::time::sleep(Duration::from_millis(1200)).await;
    channel().lock().providers.insert(
        instance_id.clone(),
        ProviderUpdateState {
            status: "running".into(),
            message: None,
        },
    );
    let id = instance_id.clone();
    let out = tokio::task::spawn_blocking(move || {
        provider_update_process(&command, &id, binary.as_deref()).output()
    })
    .await;
    let state = match out {
        Ok(Ok(o)) => {
            let text = format!(
                "{}\n{}",
                String::from_utf8_lossy(&o.stdout),
                String::from_utf8_lossy(&o.stderr)
            );
            provider_outcome(o.status.success(), &text)
        }
        _ => ProviderUpdateState {
            status: "failed".into(),
            message: Some("Could not run the update command.".into()),
        },
    };
    tracing::info!(instance_id = %instance_id, status = %state.status, "provider_update_finished");
    channel().lock().providers.insert(instance_id, state);
    let _ = rt.providers.list_statuses().await;
}

// ---------------------------------------------------------------------------------------------
// HTTP
// ---------------------------------------------------------------------------------------------

type ApiErr = (StatusCode, Json<Value>);

fn err(code: StatusCode, message: impl Into<String>) -> ApiErr {
    (code, Json(json!({ "error": message.into() })))
}

async fn api_status(State(rt): State<Arc<FondationRuntime>>) -> Json<Value> {
    let override_cmd = std::env::var("FONDATION_PROVIDER_UPDATE_COMMAND").ok();
    let configs = rt.store.list_provider_configs().unwrap_or_default();
    let updatable: Vec<String> = rt
        .providers
        .list_statuses()
        .await
        .into_iter()
        .filter(|s| {
            let binary = configs
                .iter()
                .find(|c| c.instance_id == s.instance_id)
                .and_then(|c| c.binary_path.clone());
            s.available
                && provider_update_command(
                    &s.driver_kind,
                    binary.as_deref(),
                    override_cmd.as_deref(),
                )
                .is_some()
        })
        .map(|s| s.instance_id)
        .collect();
    let c = channel().lock();
    Json(json!({
        "updatableProviders": updatable,
        "serverVersion": CURRENT_VERSION,
        "target": platform_target(),
        "channelConfigured": true,
        "channel": release_channel(),
        "manifestOverride": manifest_url(),
        "signingKeyConfigured": EMBEDDED_PUBKEY.is_some(),
        "serverSelfUpdate": if managed_by_app() { Some("app") } else if EMBEDDED_PUBKEY.is_some() { Some("self") } else { None },
        "state": c.state,
        "release": c.last_check,
        "providers": c.providers,
    }))
}

async fn api_check() -> Result<Json<ReleaseCheck>, ApiErr> {
    check()
        .await
        .map(Json)
        .map_err(|m| err(StatusCode::BAD_GATEWAY, m))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct UpdateBody {
    target_version: String,
}

async fn api_update(Json(body): Json<UpdateBody>) -> Result<(StatusCode, Json<Value>), ApiErr> {
    if EMBEDDED_PUBKEY.is_none() {
        return Err(err(
            StatusCode::PRECONDITION_FAILED,
            "No update signing key is built into this daemon.",
        ));
    }
    if managed_by_app() {
        return Err(err(
            StatusCode::PRECONDITION_FAILED,
            "The Fondation app updates this daemon. Use Check for Updates in the app.",
        ));
    }
    {
        let mut c = channel().lock();
        if c.state.status == "running" {
            return Err(err(StatusCode::CONFLICT, "An update is already running."));
        }
        c.state = UpdateState {
            status: "running".into(),
            stage: Some("downloading".into()),
            from_version: Some(CURRENT_VERSION.into()),
            target_version: Some(body.target_version.clone()),
            message: None,
        };
    }
    let target = body.target_version.clone();
    tokio::spawn(async move {
        if let Err(message) = run_update(target.clone()).await {
            tracing::warn!(target_version = %target, error = %message, "self_update_failed");
            let mut c = channel().lock();
            let stage = c.state.stage.clone();
            c.state = UpdateState {
                status: "failed".into(),
                stage,
                from_version: Some(CURRENT_VERSION.into()),
                target_version: Some(target),
                message: Some(message),
            };
        }
    });
    Ok((
        StatusCode::ACCEPTED,
        Json(json!({ "targetVersion": body.target_version, "fromVersion": CURRENT_VERSION })),
    ))
}

async fn api_provider_update(
    State(rt): State<Arc<FondationRuntime>>,
    AxPath(instance_id): AxPath<String>,
) -> Result<(StatusCode, Json<Value>), ApiErr> {
    let configs = rt
        .store
        .list_provider_configs()
        .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let statuses = rt.providers.list_statuses().await;
    let driver = configs
        .iter()
        .find(|c| c.instance_id == instance_id)
        .map(|c| (c.driver_kind.clone(), c.binary_path.clone()))
        .or_else(|| {
            statuses
                .iter()
                .find(|s| s.instance_id == instance_id)
                .map(|s| (s.driver_kind.clone(), None))
        })
        .ok_or_else(|| err(StatusCode::NOT_FOUND, "Unknown provider."))?;
    let override_cmd = std::env::var("FONDATION_PROVIDER_UPDATE_COMMAND").ok();
    let Some(command) =
        provider_update_command(&driver.0, driver.1.as_deref(), override_cmd.as_deref())
    else {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "Update this provider on the environment's machine.",
        ));
    };
    {
        let mut c = channel().lock();
        if c.providers
            .get(&instance_id)
            .is_some_and(|s| s.status == "queued" || s.status == "running")
        {
            return Err(err(StatusCode::CONFLICT, "An update is already running."));
        }
        c.providers.insert(
            instance_id.clone(),
            ProviderUpdateState {
                status: "queued".into(),
                message: None,
            },
        );
    }
    tokio::spawn(run_provider_update(
        Arc::clone(&rt),
        instance_id.clone(),
        command,
        driver.1.clone(),
    ));
    Ok((
        StatusCode::ACCEPTED,
        Json(json!({ "instanceId": instance_id, "status": "queued" })),
    ))
}

// ---------------------------------------------------------------------------------------------
// Managed policy and source control app sign-in
// ---------------------------------------------------------------------------------------------

/// Policy file an administrator places on the machine.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ManagedPolicy {
    pub organization: String,
    /// Help page of the organization.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub support_url: Option<String>,
    #[serde(default)]
    pub locked_settings: Vec<String>,
    /// What the daemon enforces; a missing key means no limit.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub limits: Option<Value>,
}

pub fn managed_policy_path() -> PathBuf {
    std::env::var("FONDATION_MANAGED_POLICY")
        .map(PathBuf::from)
        .unwrap_or_else(|_| {
            PathBuf::from("/Library/Application Support/Fondation/managed-policy.json")
        })
}

/// The policy at `path` as clients see it (decoding and checks live in `managed_policy`).
pub fn load_managed_policy(path: &Path) -> Option<ManagedPolicy> {
    let state = crate::managed_policy::load_file(path);
    let p = state.policy()?;
    let summary = p.summary();
    Some(ManagedPolicy {
        organization: p.organization.clone(),
        support_url: p.support_url.clone(),
        locked_settings: p.locked_settings(),
        limits: summary.get("limits").cloned(),
    })
}

/// `RuntimeMode` literal of a managed policy (`limits.maxRuntimeMode`).
fn policy_runtime_mode(raw: &str) -> Option<fondation_protocol::RuntimeMode> {
    use fondation_protocol::RuntimeMode as M;
    match raw.trim() {
        "approval-required" | "supervised" => Some(M::Supervised),
        "auto-accept-edits" => Some(M::AutoAcceptEdits),
        "auto" => Some(M::Auto),
        "full-access" => Some(M::FullAccess),
        _ => None,
    }
}

/// `managedRuntimeModeDenial` (packages/contracts/src/managedPolicy.ts:192): why `mode` is
/// refused by the policy, "<org> limits threads to <mode>.", or None when it is allowed.
pub fn managed_runtime_mode_denial(
    policy: Option<&ManagedPolicy>,
    mode: fondation_protocol::RuntimeMode,
) -> Option<String> {
    use fondation_protocol::RuntimeMode as M;
    let policy = policy?;
    let ceiling = policy
        .limits
        .as_ref()
        .and_then(|l| l.get("maxRuntimeMode"))
        .and_then(|v| v.as_str())
        .and_then(policy_runtime_mode)?;
    if mode <= ceiling {
        return None;
    }
    let label = match ceiling {
        M::Supervised => "Supervised",
        M::AutoAcceptEdits => "Auto-accept edits",
        M::Auto => "Auto",
        M::FullAccess => "Full access",
    };
    Some(format!(
        "{} limits threads to {label}.",
        policy.organization
    ))
}

/// Refusal of a `SendTurn` whose runtime mode (the turn's, else the thread's) is above the
/// policy ceiling.
pub fn managed_turn_denial(
    state: &fondation_orchestrator::OrchestratorState,
    command: &fondation_protocol::OrchestrationCommand,
    policy: Option<&ManagedPolicy>,
) -> Option<String> {
    let fondation_protocol::OrchestrationCommand::SendTurn {
        thread_id,
        runtime_mode,
        ..
    } = command
    else {
        return None;
    };
    let mode = runtime_mode.or_else(|| state.threads.get(thread_id).map(|t| t.runtime_mode))?;
    managed_runtime_mode_denial(policy, mode)
}

/// Setting name of a KV key: `settings.<name>` or `settings.project.<id>.<name>`.
pub fn setting_name(kv_key: &str) -> Option<&str> {
    let rest = kv_key.strip_prefix("settings.")?;
    Some(rest.rsplit('.').next().unwrap_or(rest))
}

/// Reason a KV write is refused, when the policy locks that setting.
pub fn locked_setting_reason(kv_key: &str) -> Option<String> {
    crate::managed_policy::locked_setting_reason(kv_key)
}

/// GitHub App used for "Sign in" on the source control page (device flow, public client id only).
/// Older announcement route; the full state is `GET /api/github-app` (github_app.rs).
async fn api_app_sign_in(State(rt): State<Arc<FondationRuntime>>) -> Json<Value> {
    let cfg = crate::github_app::global(&rt).config();
    if cfg.configured() {
        Json(json!({ "github": { "appName": cfg.display_name(), "clientId": cfg.client_id } }))
    } else {
        Json(json!({}))
    }
}

/// Legal document served by the environment, so clients can open it in an external browser
/// .
pub const LEGAL_HTML: &str = r#"<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Fondation Legal</title>
<style>body{font:17px/1.5 -apple-system,system-ui,sans-serif;max-width:40rem;margin:2rem auto;padding:0 1rem;color:#111}
@media (prefers-color-scheme: dark){body{background:#000;color:#eee}}</style></head>
<body><h1>Legal</h1>
<p>Fondation runs on your own machines. Threads, settings and files stay in your environments. Providers receive your prompts under their own terms.</p>
<p>Fondation Connect is optional. Its relay forwards end-to-end encrypted traffic between your devices and machines; it sees identifiers, IP addresses, connection times and data volumes, but not the content. Guest links are the exception: the shared thread passes through the relay over HTTPS. The account service stores your email, display name, sign-in methods, devices and profile image, never thread content.</p>
<p>Fondation sends no analytics and no crash reports. The full policy is in Settings &gt; About &gt; Privacy policy.</p>
</body></html>"#;

async fn legal_page() -> (
    [(axum::http::header::HeaderName, &'static str); 1],
    &'static str,
) {
    (
        [(axum::http::header::CONTENT_TYPE, "text/html; charset=utf-8")],
        LEGAL_HTML,
    )
}

pub fn self_update_router(rt: Arc<FondationRuntime>) -> Router {
    Router::new()
        .route("/legal", get(legal_page))
        .route("/api/source-control/app-sign-in", get(api_app_sign_in))
        .route("/api/server/update", get(api_status).post(api_update))
        .route("/api/server/update/check", post(api_check))
        .route(
            "/api/providers/{instance_id}/update",
            post(api_provider_update),
        )
        .with_state(rt)
}
#[cfg(test)]
mod tests {
    use super::*;
    use base64::Engine;
    use ed25519_dalek::{Signer, SigningKey};
    use std::cmp::Ordering;

    fn policy(limits: serde_json::Value) -> ManagedPolicy {
        ManagedPolicy {
            organization: "Acme".into(),
            support_url: None,
            locked_settings: vec![],
            limits: Some(limits),
        }
    }

    /// Windows: the binary's path reaches PowerShell as a variable, so any quote in it (`'`,
    /// `’`) stays part of the path and nothing of it runs as code.
    #[cfg(windows)]
    #[test]
    fn provider_update_passes_the_binary_path_as_a_variable_windows() {
        let dir = tempfile::tempdir().unwrap();
        let folder = dir.path().join("O’Brien's x; Write-Output INJECTED #");
        std::fs::create_dir_all(&folder).unwrap();
        let bin = folder.join("claude.cmd");
        std::fs::write(&bin, "@echo updated %1\r\n").unwrap();
        let bin = bin.to_string_lossy().into_owned();
        let command = provider_update_command("claude", Some(&bin), None).unwrap();
        let out = provider_update_process(&command, "claude-default", Some(&bin))
            .output()
            .unwrap();
        let text = String::from_utf8_lossy(&out.stdout);
        assert!(out.status.success(), "{out:?}");
        assert_eq!(text.trim(), "updated update");
    }

    #[test]
    fn managed_policy_refuses_a_turn_above_max_runtime_mode() {
        use fondation_protocol::{InteractionMode, OrchestrationCommand, RuntimeMode};
        let p = policy(serde_json::json!({ "maxRuntimeMode": "auto-accept-edits" }));
        assert_eq!(
            managed_runtime_mode_denial(Some(&p), RuntimeMode::FullAccess).as_deref(),
            Some("Acme limits threads to Auto-accept edits.")
        );
        assert_eq!(
            managed_runtime_mode_denial(Some(&p), RuntimeMode::AutoAcceptEdits),
            None
        );
        assert_eq!(
            managed_runtime_mode_denial(Some(&p), RuntimeMode::Supervised),
            None
        );
        assert_eq!(
            managed_runtime_mode_denial(None, RuntimeMode::FullAccess),
            None
        );
        let open = policy(serde_json::json!({}));
        assert_eq!(
            managed_runtime_mode_denial(Some(&open), RuntimeMode::FullAccess),
            None
        );
        let sup = policy(serde_json::json!({ "maxRuntimeMode": "approval-required" }));
        assert_eq!(
            managed_runtime_mode_denial(Some(&sup), RuntimeMode::Auto).as_deref(),
            Some("Acme limits threads to Supervised.")
        );

        // A turn without its own mode uses the thread's mode.
        let dir = tempfile::tempdir().unwrap();
        let store = fondation_store::FondationStore::open(&dir.path().join("db")).unwrap();
        for (i, cmd) in [
            OrchestrationCommand::CreateProject {
                project_id: "p1".into(),
                name: "F".into(),
                root_path: "/tmp/f".into(),
            },
            OrchestrationCommand::CreateThread {
                thread_id: "t1".into(),
                project_id: "p1".into(),
                title: "T".into(),
                provider_instance_id: "replay".into(),
                model_id: None,
                runtime_mode: RuntimeMode::FullAccess,
                interaction_mode: InteractionMode::Default,
                use_worktree: false,
                base_branch: None,
                parent_thread_id: None,
                link_origin: None,
                is_side_chat: false,
            },
        ]
        .into_iter()
        .enumerate()
        {
            let st = store.load_orchestrator_state().unwrap();
            let d = fondation_orchestrator::decide(&st, cmd, 1).unwrap();
            store.commit_decision(&format!("k{i}"), &d, 1).unwrap();
        }
        let st = store.load_orchestrator_state().unwrap();
        let send = |mode: Option<RuntimeMode>| OrchestrationCommand::SendTurn {
            thread_id: "t1".into(),
            run_id: "r1".into(),
            text: "hi".into(),
            attachments: vec![],
            model_id: None,
            provider_instance_id: None,
            runtime_mode: mode,
            interaction_mode: None,
            model_options: None,
            sender: None,
        };
        assert_eq!(
            managed_turn_denial(&st, &send(None), Some(&p)).as_deref(),
            Some("Acme limits threads to Auto-accept edits.")
        );
        assert_eq!(
            managed_turn_denial(&st, &send(Some(RuntimeMode::Supervised)), Some(&p)),
            None
        );
        assert_eq!(managed_turn_denial(&st, &send(None), None), None);
    }

    fn key() -> (SigningKey, String) {
        let sk = SigningKey::from_bytes(&[7u8; 32]);
        let pk = base64::engine::general_purpose::STANDARD.encode(sk.verifying_key().to_bytes());
        (sk, pk)
    }

    fn artifact(sk: &SigningKey, bytes: &[u8], version: &str, target: &str) -> Artifact {
        let digest = sha256_hex(bytes);
        let sig = sk.sign(signed_message(version, target, &digest).as_bytes());
        Artifact {
            target: target.into(),
            url: "fondationd".into(),
            sha256: digest,
            signature: base64::engine::general_purpose::STANDARD.encode(sig.to_bytes()),
            size: None,
        }
    }

    #[test]
    fn versions_compare_numerically() {
        assert_eq!(compare_versions("0.10.0", "0.9.9"), Ordering::Greater);
        assert_eq!(compare_versions("v1.2", "1.2.0"), Ordering::Equal);
        assert_eq!(compare_versions("1.0.0-beta", "1.0.0"), Ordering::Less);
        assert_eq!(compare_versions("0.1.0", "0.2.0"), Ordering::Less);
    }

    #[test]
    fn evaluate_offers_newer_version_for_platform_only() {
        let (sk, _) = key();
        let m = Manifest {
            product: "fondationd".into(),
            version: "0.2.0".into(),
            minimum_version: Some("0.1.5".into()),
            channel: None,
            published_at: None,
            notes_url: None,
            artifacts: vec![artifact(&sk, b"x", "0.2.0", "aarch64-macos")],
        };
        let r = evaluate(&m, "0.1.0", "aarch64-macos");
        assert_eq!(r.target_version.as_deref(), Some("0.2.0"));
        assert!(r.required);
        assert_eq!(evaluate(&m, "0.1.0", "x86_64-linux").target_version, None);
        let same = evaluate(&m, "0.2.0", "aarch64-macos");
        assert_eq!(same.target_version, None);
        assert!(!same.required);
    }

    #[test]
    fn verify_accepts_good_artifact_and_rejects_tampering() {
        let (sk, pk) = key();
        let bytes = b"new daemon binary";
        let a = artifact(&sk, bytes, "0.2.0", "aarch64-macos");
        assert!(verify_artifact(bytes, "0.2.0", &a, &pk).is_ok());
        // Wrong bytes: checksum fails.
        assert_eq!(
            verify_artifact(b"other", "0.2.0", &a, &pk).unwrap_err(),
            "The downloaded update does not match its checksum."
        );
        // Signature replayed for another version.
        assert_eq!(
            verify_artifact(bytes, "0.3.0", &a, &pk).unwrap_err(),
            "The update signature is invalid."
        );
        // Signed by another key.
        let other = SigningKey::from_bytes(&[9u8; 32]);
        let forged = artifact(&other, bytes, "0.2.0", "aarch64-macos");
        assert_eq!(
            verify_artifact(bytes, "0.2.0", &forged, &pk).unwrap_err(),
            "The update signature is invalid."
        );
        // Garbage key.
        assert_eq!(
            verify_artifact(bytes, "0.2.0", &a, "nope").unwrap_err(),
            "The update signing key is invalid."
        );
    }

    #[test]
    fn urls_resolve_relative_to_manifest() {
        assert_eq!(
            resolve_url("http://h:1/rel/manifest.json", "fondationd-0.2.0"),
            "http://h:1/rel/fondationd-0.2.0"
        );
        assert_eq!(
            resolve_url("http://h/m.json", "https://cdn/x"),
            "https://cdn/x"
        );
    }

    #[test]
    fn install_replaces_binary_atomically() {
        let dir = tempfile::tempdir().unwrap();
        let exe = dir.path().join("fondationd");
        std::fs::write(&exe, b"old").unwrap();
        install_binary(&exe, b"new").unwrap();
        assert_eq!(std::fs::read(&exe).unwrap(), b"new");
        // The temporary file the update really writes.
        #[cfg(not(windows))]
        assert!(!exe.with_extension("update-tmp").exists());
        #[cfg(windows)]
        assert!(
            !dir.path()
                .join(fondation_platform::exe_swap::update_tmp_name("fondationd"))
                .exists()
        );
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                std::fs::metadata(&exe).unwrap().permissions().mode() & 0o777,
                0o755
            );
        }
    }

    /// Puts the shared update state back to its default when dropped, so a test that sets it
    /// (through `finish_update`) leaves it as it found it, even when it panics.
    struct ResetUpdateState;

    impl Drop for ResetUpdateState {
        fn drop(&mut self) {
            channel().lock().state = UpdateState::default();
        }
    }

    /// The end of a self-update installs the verified artifact, then restarts; a
    /// failed install never restarts. The restart is a closure, so no restart flag is set; the
    /// shared update state, set to "resuming" by the success path, is put back to its default
    /// by [`ResetUpdateState`].
    #[tokio::test]
    async fn the_end_of_a_self_update_installs_then_restarts() {
        let _reset = ResetUpdateState;
        use std::sync::atomic::{AtomicBool, Ordering};
        let dir = tempfile::tempdir().unwrap();
        let exe = dir
            .path()
            .join(format!("fondationd{}", std::env::consts::EXE_SUFFIX));
        std::fs::write(&exe, b"v1").unwrap();
        let zip = b"PK\x03\x04 fake release zip";
        let got: parking_lot::Mutex<Vec<(PathBuf, Vec<u8>)>> = parking_lot::Mutex::new(Vec::new());
        let restarted = AtomicBool::new(false);
        let install = |e: &Path, b: &[u8]| {
            assert!(!restarted.load(Ordering::SeqCst), "restart before install");
            got.lock().push((e.to_path_buf(), b.to_vec()));
            Ok(fondation_update::RollbackPoint::Complete)
        };
        let restart = || restarted.store(true, Ordering::SeqCst);
        let program = || Ok(exe.clone());
        finish_update(&program, None, zip, "9.9.9", &install, &restart)
            .await
            .unwrap();
        assert_eq!(*got.lock(), vec![(exe.clone(), zip.to_vec())]);
        assert!(restarted.load(Ordering::SeqCst));

        // The path is the one read now, after the download: Linux names a program that was
        // replaced meanwhile so.
        let deleted = dir.path().join("fondationd (deleted)");
        let err = finish_update(
            &|| Ok(deleted.clone()),
            None,
            zip,
            "9.9.9",
            &|e, _| Err(format!("asked for {}", e.display())),
            &restart,
        )
        .await
        .unwrap_err();
        assert_eq!(err, format!("asked for {}", deleted.display()));

        let restarted = AtomicBool::new(false);
        let restart = || restarted.store(true, Ordering::SeqCst);
        let err = finish_update(
            &program,
            None,
            zip,
            "9.9.9",
            &|_, _| Err("bad zip".into()),
            &restart,
        )
        .await
        .unwrap_err();
        assert_eq!(err, "bad zip");
        assert!(!restarted.load(Ordering::SeqCst));

        // Another update holds the folder (Windows): no install, no restart.
        if cfg!(windows) {
            let _held = fondation_update::lock_updates(&exe).unwrap();
            let err = finish_update(&program, None, zip, "9.9.9", &install, &restart)
                .await
                .unwrap_err();
            assert!(err.contains("Another update"), "{err}");
            assert_eq!(got.lock().len(), 1);
            assert!(!restarted.load(Ordering::SeqCst));
        }
    }

    /// A program file replaced during the download (a `fondationd update`
    /// from the command line) is seen under the lock, and the installer is never called.
    #[tokio::test]
    async fn a_program_replaced_during_the_download_is_not_updated_again() {
        let _reset = ResetUpdateState;
        use std::sync::atomic::{AtomicBool, Ordering};
        let dir = tempfile::tempdir().unwrap();
        let exe = dir
            .path()
            .join(format!("fondationd{}", std::env::consts::EXE_SUFFIX));
        std::fs::write(&exe, b"v1").unwrap();
        // The daemon started from another file than the one now at `exe`.
        let other = dir.path().join("started-from");
        std::fs::write(&other, b"v0").unwrap();
        let started_from = fondation_platform::fs_identity::file_id(&other, true).unwrap();
        let installed = AtomicBool::new(false);
        let restarted = AtomicBool::new(false);
        let install = |_: &Path, _: &[u8]| {
            installed.store(true, Ordering::SeqCst);
            Ok(fondation_update::RollbackPoint::Complete)
        };
        let restart = || restarted.store(true, Ordering::SeqCst);
        let program = || Ok(exe.clone());
        let err = finish_update(
            &program,
            Some(&started_from),
            b"zip",
            "9.9.9",
            &install,
            &restart,
        )
        .await
        .unwrap_err();
        assert!(
            err.contains("A newer fondationd is already installed"),
            "{err}"
        );
        assert!(!installed.load(Ordering::SeqCst));
        assert!(!restarted.load(Ordering::SeqCst));
        // The file it started from is still there: the update goes on.
        let same = fondation_platform::fs_identity::file_id(&exe, true).unwrap();
        finish_update(&program, Some(&same), b"zip", "9.9.9", &install, &restart)
            .await
            .unwrap();
        assert!(installed.load(Ordering::SeqCst));
    }

    /// A daemon whose program file was replaced under it (a `fondationd update` from
    /// the command line while it runs) sees it, with a real running exe.
    #[cfg(windows)]
    #[test]
    fn a_replaced_running_binary_is_seen_windows() {
        let dir = tempfile::tempdir().unwrap();
        let exe = dir.path().join("fondationd.exe");
        std::fs::copy(r"C:\Windows\System32\cmd.exe", &exe).unwrap();
        let mut running = std::process::Command::new(&exe)
            .args(["/d", "/q"])
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn()
            .unwrap();
        let id = fondation_platform::fs_identity::file_id(&exe, true).unwrap();
        assert!(!binary_replaced(&id, &exe));
        fondation_update::install_binary(&exe, b"newer").unwrap();
        assert!(binary_replaced(&id, &exe));
        drop(running.stdin.take());
        running.wait().unwrap();
    }

    #[test]
    fn provider_outcomes_and_commands() {
        assert_eq!(
            provider_outcome(true, "added 1 package").status,
            "succeeded"
        );
        assert_eq!(
            provider_outcome(true, "Claude Code is up to date (2.1.0)").status,
            "unchanged"
        );
        let f = provider_outcome(false, "npm ERR! network\nnpm ERR! timeout\n");
        assert_eq!(f.status, "failed");
        assert_eq!(f.message.as_deref(), Some("npm ERR! timeout"));
        #[cfg(not(windows))]
        assert_eq!(
            provider_update_command("claude", Some("/opt/claude"), None).as_deref(),
            Some("/opt/claude update")
        );
        #[cfg(windows)]
        assert_eq!(
            provider_update_command("claude", Some(r"C:\Users\O'Neil\claude.exe"), None).as_deref(),
            Some("& $env:FONDATION_PROVIDER_BIN update")
        );
        assert_eq!(provider_update_command("replay", None, None), None);
        assert_eq!(
            provider_update_command("replay", None, Some("echo ok")).as_deref(),
            Some("echo ok")
        );
    }

    #[test]
    fn managed_policy_locks_settings() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("policy.json");
        std::fs::write(
            &path,
            r#"{"schemaVersion":1,"organization":"Acme","lockedSettings":["agentBrowserAccess"]}"#,
        )
        .unwrap();
        let p = load_managed_policy(&path).unwrap();
        assert_eq!(p.organization, "Acme");
        assert_eq!(
            setting_name("settings.agentBrowserAccess"),
            Some("agentBrowserAccess")
        );
        assert_eq!(
            setting_name("settings.project.p1.autoPullDefault"),
            Some("autoPullDefault")
        );
        assert_eq!(setting_name("other.key"), None);
        std::fs::write(&path, r#"{"organization":"","lockedSettings":[]}"#).unwrap();
        assert!(load_managed_policy(&path).is_none());
    }

    #[test]
    fn managed_policy_support_url_and_limits() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("policy.json");
        std::fs::write(
            &path,
            r#"{"organization":" Acme ","supportUrl":" https://help.acme.test ","lockedSettings":[],"limits":{"webhookTasks":false}}"#,
        )
        .unwrap();
        let p = load_managed_policy(&path).unwrap();
        assert_eq!(p.organization, "Acme");
        assert_eq!(p.support_url.as_deref(), Some("https://help.acme.test"));
        let out = serde_json::to_value(&p).unwrap();
        assert_eq!(out["supportUrl"], "https://help.acme.test");
        assert_eq!(out["limits"]["webhookTasks"], false);
        std::fs::write(&path, r#"{"organization":"Acme","supportUrl":"  "}"#).unwrap();
        let p = load_managed_policy(&path).unwrap();
        assert!(p.support_url.is_none());
        assert!(
            serde_json::to_value(&p)
                .unwrap()
                .get("supportUrl")
                .is_none()
        );
    }

    #[test]
    fn manifest_parses_camel_case() {
        let m: Manifest = serde_json::from_str(
            r#"{"product":"fondationd","version":"0.2.0","minimumVersion":"0.1.0","artifacts":[{"target":"t","url":"u","sha256":"s","signature":"g"}]}"#,
        )
        .unwrap();
        assert_eq!(m.minimum_version.as_deref(), Some("0.1.0"));
        assert_eq!(m.artifacts[0].target, "t");
    }
}
