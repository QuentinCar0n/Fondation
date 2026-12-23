//! HTTP API of the accounts: list, create, update, delete, sign in.
//!
//! - `GET /api/accounts[?check=1]`: Main per default instance, then the accounts made here, then
//!   `external` instances (their own folder, made outside Fondation).
//! - `POST /api/accounts {provider, label, color?, shared?}`: folder, links, MCP copy, instance.
//! - `PATCH /api/accounts/{id} {label?, color?, shared?, confirm_reshare?}`.
//! - `DELETE /api/accounts/{id}`, `POST /api/accounts/{id}/login`.
//!
//! The main folders are never moved or rewritten: the only write there creates a missing shared
//! item. Credentials are never read, linked or copied; sign-in state is read from the identity
//! file (`.claude.json` `oauthAccount`) or the existence of `auth.json`.

use std::path::{Path as FsPath, PathBuf};
use std::sync::Arc;

use axum::extract::{Path, Query, State};
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use axum::routing::{get, patch, post};
use axum::{Json, Router};
use fondation_protocol::{AccountKind, ProviderAppearance, ProviderInstanceConfig, SharedItem};
use fondation_store::AccountRow;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use super::limit_policy::LimitBook;
use super::mcp_copy;
use super::paths::AccountPaths;
use super::sharing::{self, Problem, ReshareError};
use crate::FondationRuntime;

/// Colors of new accounts: the first one no account of the provider uses.
pub const PALETTE: [&str; 8] = [
    "#3b82f6", "#22c55e", "#f59e0b", "#ef4444", "#a855f7", "#14b8a6", "#ec4899", "#64748b",
];
/// KV rows.
pub(crate) const LIMIT_BOOK_KEY: &str = "accounts.limit_book.v1";
const MAIN_KEY: &str = "accounts.main.v1";

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct UsageView {
    pub id: String,
    pub label: String,
    pub used_percent: f64,
    pub window_minutes: Option<u64>,
    pub resets_at_ms: Option<i64>,
}

/// One element of `GET /api/accounts`.
#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct AccountView {
    pub id: String,
    pub provider: String,
    pub label: String,
    pub color: Option<String>,
    pub kind: AccountKind,
    pub config_dir: String,
    pub shared: Vec<SharedItem>,
    pub instance_id: String,
    pub created_at_ms: i64,
    pub last_used_at_ms: Option<i64>,
    pub signed_in: bool,
    pub plan: Option<String>,
    pub limited_until_ms: Option<i64>,
    pub usage: Vec<UsageView>,
    pub same_account_as: Option<String>,
    pub problems: Vec<Problem>,
}

type ApiErr = (StatusCode, Json<Value>);

fn err(code: StatusCode, message: &str) -> ApiErr {
    (code, Json(json!({ "error": message })))
}

fn internal(e: impl std::fmt::Display) -> ApiErr {
    err(StatusCode::INTERNAL_SERVER_ERROR, &e.to_string())
}

pub(crate) fn paths(rt: &FondationRuntime) -> AccountPaths {
    AccountPaths::from_env(rt.store.data_dir())
}

/// The bench daemon: the replay provider and no real default instance.
fn replay_only(rt: &FondationRuntime) -> bool {
    rt.providers.get("replay").is_some()
        && rt.providers.get("claude-default").is_none()
        && rt.providers.get("codex-default").is_none()
}

/// `(account id, instance id, provider)` of each Main account.
fn mains(rt: &FondationRuntime) -> Vec<(&'static str, &'static str, &'static str)> {
    let mut out = Vec::new();
    for (id, instance, provider) in [
        ("main-claude", "claude-default", "claude"),
        ("main-codex", "codex-default", "codex"),
    ] {
        if rt.providers.get(instance).is_some() {
            out.push((id, instance, provider));
        }
    }
    if replay_only(rt) {
        out.push(("main-replay", "replay", "replay"));
    }
    out
}

/// The `.claude.json` beside a Claude-layout folder: `~/.claude.json` for the main Claude
/// folder, `<dir>/.claude.json` for an account (and for the bench's replay main).
fn claude_json(paths: &AccountPaths, provider: &str, dir: &FsPath, main: bool) -> PathBuf {
    if main && provider == "claude" {
        paths.main_claude_json()
    } else {
        dir.join(".claude.json")
    }
}

fn signed_in(paths: &AccountPaths, provider: &str, dir: &FsPath, main: bool) -> bool {
    match provider {
        "codex" => dir.join("auth.json").exists(),
        "claude" => std::fs::read_to_string(claude_json(paths, provider, dir, main))
            .ok()
            .and_then(|t| serde_json::from_str::<Value>(&t).ok())
            .is_some_and(|v| v.get("oauthAccount").is_some_and(|a| !a.is_null())),
        _ => true,
    }
}

fn main_overrides(rt: &FondationRuntime) -> serde_json::Map<String, Value> {
    rt.store
        .get_kv(MAIN_KEY)
        .ok()
        .flatten()
        .and_then(|v| v.as_object().cloned())
        .unwrap_or_default()
}

pub(crate) fn limit_book(rt: &FondationRuntime) -> LimitBook {
    rt.store
        .get_kv(LIMIT_BOOK_KEY)
        .ok()
        .flatten()
        .and_then(|v| serde_json::from_value(v).ok())
        .unwrap_or_default()
}

/// `CLAUDE_CONFIG_DIR` / `CODEX_HOME` of an external instance.
fn external_dir(cfg: &ProviderInstanceConfig) -> Option<PathBuf> {
    match cfg.driver_kind.as_str() {
        "claude" => fondation_providers::claude_config_dir_from_args(&cfg.args),
        "codex" => fondation_providers::codex_home_from_args(&cfg.args),
        _ => None,
    }
}

pub(crate) fn base_view(
    id: &str,
    provider: &str,
    label: String,
    kind: AccountKind,
    dir: &FsPath,
    instance_id: &str,
) -> AccountView {
    AccountView {
        id: id.into(),
        provider: provider.into(),
        label,
        color: None,
        kind,
        config_dir: dir.display().to_string(),
        shared: Vec::new(),
        instance_id: instance_id.into(),
        created_at_ms: 0,
        last_used_at_ms: None,
        signed_in: false,
        plan: None,
        limited_until_ms: None,
        usage: Vec::new(),
        same_account_as: None,
        problems: Vec::new(),
    }
}

/// Every account, with sign-in state, cached usage and limits. `check` repairs the links of
/// the accounts made here and reports what it kept.
pub(crate) fn list_views(rt: &FondationRuntime, check: bool) -> Vec<AccountView> {
    let paths = paths(rt);
    let configs = rt.store.list_provider_configs().unwrap_or_default();
    let rows = rt.store.list_accounts().unwrap_or_default();
    let overrides = main_overrides(rt);
    let mut out = Vec::new();
    for (id, instance, provider) in mains(rt) {
        let dir = paths.main_dir(provider);
        let o = overrides.get(id);
        let label = o
            .and_then(|o| o["label"].as_str())
            .unwrap_or("Main")
            .to_string();
        let mut v = base_view(id, provider, label, AccountKind::Main, &dir, instance);
        v.color = o.and_then(|o| o["color"].as_str()).map(String::from);
        v.shared = SharedItem::ALL.to_vec();
        v.signed_in = signed_in(&paths, provider, &dir, true);
        out.push(v);
    }
    for row in &rows {
        let dir = PathBuf::from(&row.config_dir);
        let mut v = base_view(
            &row.id,
            &row.provider,
            row.label.clone(),
            AccountKind::Managed,
            &dir,
            &row.instance_id,
        );
        v.color = row.color.clone();
        v.shared = row.shared.clone();
        v.created_at_ms = row.created_at_ms;
        v.last_used_at_ms = row.last_used_at_ms;
        v.signed_in = signed_in(&paths, &row.provider, &dir, false);
        if check && paths.is_managed_dir(&dir) {
            let main = paths.main_dir(&row.provider);
            match sharing::health_check(&main, &dir, &row.provider, &row.shared) {
                Ok(problems) => {
                    v.problems = problems
                        .into_iter()
                        .filter(|p| p.issue == "real_file_kept")
                        .collect();
                }
                Err(e) => tracing::warn!(account_id = %row.id, error = %e, "account_check_failed"),
            }
        }
        out.push(v);
    }
    for cfg in configs.iter().filter(|c| c.enabled) {
        let Some(dir) = external_dir(cfg) else {
            continue;
        };
        if out.iter().any(|v| v.instance_id == cfg.instance_id) {
            continue;
        }
        let label = Some(cfg.label.trim())
            .filter(|l| !l.is_empty())
            .unwrap_or(&cfg.instance_id)
            .to_string();
        let mut v = base_view(
            &cfg.instance_id,
            &cfg.driver_kind,
            label,
            AccountKind::External,
            &dir,
            &cfg.instance_id,
        );
        v.color = cfg.appearance.accent_color.clone();
        v.signed_in = signed_in(&paths, &cfg.driver_kind, &dir, false);
        out.push(v);
    }
    let now = crate::now_ms();
    let book = limit_book(rt);
    let pools = crate::usage_limits::cached_pools();
    for v in &mut out {
        v.limited_until_ms = book.limited_until(&v.instance_id, now);
        let pool = pools.iter().find(|p| {
            p.instance_id.as_deref() == Some(v.instance_id.as_str()) || p.key == v.instance_id
        });
        if let Some(acc) = pool.and_then(|p| p.accounts.first()) {
            v.plan = acc.plan.clone();
            v.usage = acc
                .windows
                .iter()
                .map(|w| UsageView {
                    id: w.id.clone(),
                    label: w.label.clone(),
                    used_percent: w.used_percent,
                    window_minutes: w.window_minutes,
                    resets_at_ms: w.resets_at_ms,
                })
                .collect();
        }
        v.same_account_as = pool.and_then(|p| p.same_account_as.clone());
    }
    out
}

#[derive(Deserialize)]
struct ListQuery {
    #[serde(default)]
    check: Option<String>,
}

async fn api_list(
    State(rt): State<Arc<FondationRuntime>>,
    Query(q): Query<ListQuery>,
) -> Json<Vec<AccountView>> {
    let check = q.check.as_deref().is_some_and(|c| c == "1" || c == "true");
    Json(list_views(&rt, check))
}

#[derive(Deserialize)]
struct CreateBody {
    provider: String,
    label: String,
    #[serde(default)]
    color: Option<String>,
    #[serde(default)]
    shared: Option<Vec<SharedItem>>,
}

fn clean_label(raw: &str) -> Result<String, ApiErr> {
    let label = raw.trim();
    let n = label.chars().count();
    if n == 0 || n > 64 {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "The name must have 1 to 64 characters.",
        ));
    }
    Ok(label.to_string())
}

fn clean_color(raw: Option<&str>) -> Result<Option<String>, ApiErr> {
    let Some(c) = raw.map(str::trim).filter(|c| !c.is_empty()) else {
        return Ok(None);
    };
    let ok = c.len() == 7 && c.starts_with('#') && c[1..].chars().all(|ch| ch.is_ascii_hexdigit());
    if !ok {
        return Err(err(StatusCode::BAD_REQUEST, "The color must be #rrggbb."));
    }
    Ok(Some(c.to_ascii_lowercase()))
}

/// First palette color no account of `provider` uses.
fn next_color(rows: &[AccountRow], provider: &str) -> String {
    PALETTE
        .iter()
        .find(|c| {
            !rows
                .iter()
                .any(|r| r.provider == provider && r.color.as_deref() == Some(**c))
        })
        .unwrap_or(&PALETTE[0])
        .to_string()
}

/// Writes the account's own MCP copy when the account shares MCP servers without linking the
/// file that holds them. Claude: always (`.claude.json` is never linked). Codex: only when
/// "Settings and hooks" is not shared (otherwise `config.toml` is the main one).
pub(crate) fn write_mcp_copy(
    paths: &AccountPaths,
    provider: &str,
    dir: &FsPath,
    shared: &[SharedItem],
) -> Result<bool, String> {
    if !shared.contains(&SharedItem::Mcp) {
        return Ok(false);
    }
    let read = |p: &FsPath| std::fs::read_to_string(p).ok();
    if provider == "codex" {
        if shared.contains(&SharedItem::Settings) {
            return Ok(false);
        }
        let main = paths.main_dir("codex").join("config.toml");
        let at = dir.join("config.toml");
        let text = mcp_copy::codex_mcp(read(&main).as_deref(), read(&at).as_deref())?;
        return mcp_copy::write_if_changed(&at, &text).map_err(|e| e.to_string());
    }
    let main = claude_json(paths, provider, &paths.main_dir(provider), true);
    let at = dir.join(".claude.json");
    let text = mcp_copy::claude_mcp(read(&main).as_deref(), read(&at).as_deref())?;
    mcp_copy::write_if_changed(&at, &text).map_err(|e| e.to_string())
}

/// Removes an account folder: top-level links first (never followed), then the rest. Only a
/// managed folder (`<data_dir>/accounts/acc_*`) is ever removed.
pub(crate) fn remove_account_dir(paths: &AccountPaths, dir: &FsPath) -> std::io::Result<()> {
    if !paths.is_managed_dir(dir) || std::fs::symlink_metadata(dir).is_err() {
        return Ok(());
    }
    for e in std::fs::read_dir(dir)? {
        let e = e?;
        if e.file_type()?.is_symlink() {
            // A folder link is a junction or directory symlink on Windows: not a file there.
            fondation_platform::fs_link::remove_link(&e.path())?;
        }
    }
    std::fs::remove_dir_all(dir)
}

fn instance_args(provider: &str, dir: &FsPath) -> Vec<String> {
    match provider {
        "claude" => vec![format!("CLAUDE_CONFIG_DIR={}", dir.display())],
        "codex" => vec![format!("CODEX_HOME={}", dir.display())],
        _ => Vec::new(),
    }
}

fn view_of(rt: &FondationRuntime, id: &str) -> Result<AccountView, ApiErr> {
    list_views(rt, false)
        .into_iter()
        .find(|v| v.id == id)
        .ok_or_else(|| err(StatusCode::NOT_FOUND, "Unknown account."))
}

async fn api_create(
    State(rt): State<Arc<FondationRuntime>>,
    Json(body): Json<CreateBody>,
) -> Result<Response, ApiErr> {
    let provider = body.provider.trim().to_string();
    let allowed =
        provider == "claude" || provider == "codex" || (provider == "replay" && replay_only(&rt));
    if !allowed {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "Accounts can be Claude or Codex.",
        ));
    }
    let label = clean_label(&body.label)?;
    let rows = rt.store.list_accounts().map_err(internal)?;
    let color = clean_color(body.color.as_deref())?.unwrap_or_else(|| next_color(&rows, &provider));
    let mut shared = body.shared.unwrap_or_else(|| SharedItem::ALL.to_vec());
    shared.sort();
    shared.dedup();
    let id = format!("acc_{}", uuid::Uuid::now_v7().simple());
    let paths = paths(&rt);
    let dir = paths.account_dir(&id);
    let main = paths.main_dir(&provider);

    let made = (|| -> Result<(), String> {
        std::fs::create_dir_all(paths.accounts_root()).map_err(|e| e.to_string())?;
        std::fs::create_dir(&dir).map_err(|e| e.to_string())?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700))
                .map_err(|e| e.to_string())?;
        }
        #[cfg(windows)]
        fondation_platform::secret_file::restrict(&dir).map_err(|e| e.to_string())?;
        for item in &shared {
            sharing::link_item(&main, &dir, &provider, *item).map_err(|e| e.to_string())?;
        }
        write_mcp_copy(&paths, &provider, &dir, &shared)?;
        Ok(())
    })();
    if let Err(e) = made {
        let _ = remove_account_dir(&paths, &dir);
        tracing::warn!(account_id = %id, error = %e, "account_create_failed");
        return Err(err(
            StatusCode::INTERNAL_SERVER_ERROR,
            "Could not create the account folder.",
        ));
    }
    let cfg = ProviderInstanceConfig {
        instance_id: id.clone(),
        label: label.clone(),
        driver_kind: provider.clone(),
        binary_path: None,
        args: instance_args(&provider, &dir),
        default_model: None,
        enabled: true,
        appearance: ProviderAppearance {
            accent_color: Some(color.clone()),
            ..Default::default()
        },
    };
    if let Err((code, e)) = crate::provider_accounts::save_provider_config(&rt, cfg).await {
        let _ = remove_account_dir(&paths, &dir);
        return Err(err(code, &e));
    }
    let row = AccountRow {
        id: id.clone(),
        provider: provider.clone(),
        label,
        color: Some(color),
        config_dir: dir.display().to_string(),
        shared,
        instance_id: id.clone(),
        created_at_ms: crate::now_ms(),
        last_used_at_ms: None,
    };
    if let Err(e) = rt.store.upsert_account(&row) {
        rt.providers.remove(&id);
        let _ = rt.store.delete_provider_config(&id);
        let _ = remove_account_dir(&paths, &dir);
        return Err(internal(e));
    }
    tracing::info!(account_id = %id, provider = %provider, "account_created");
    let view = view_of(&rt, &id)?;
    Ok((StatusCode::CREATED, Json(view)).into_response())
}

#[derive(Deserialize)]
struct UpdateBody {
    #[serde(default)]
    label: Option<String>,
    #[serde(default)]
    color: Option<String>,
    #[serde(default)]
    shared: Option<Vec<SharedItem>>,
    #[serde(default)]
    confirm_reshare: bool,
}

/// Writes a new label or color into the instance config (name and color in the picker).
async fn update_instance(
    rt: &FondationRuntime,
    instance_id: &str,
    label: Option<&str>,
    color: Option<&str>,
) -> Result<(), ApiErr> {
    let configs = rt.store.list_provider_configs().map_err(internal)?;
    let Some(mut cfg) = configs.into_iter().find(|c| c.instance_id == instance_id) else {
        return Ok(());
    };
    if let Some(l) = label {
        cfg.label = l.to_string();
    }
    if let Some(c) = color {
        cfg.appearance.accent_color = Some(c.to_string());
    }
    crate::provider_accounts::save_provider_config(rt, cfg)
        .await
        .map_err(|(code, e)| err(code, &e))?;
    Ok(())
}

async fn api_update(
    State(rt): State<Arc<FondationRuntime>>,
    Path(id): Path<String>,
    Json(body): Json<UpdateBody>,
) -> Result<Json<AccountView>, ApiErr> {
    let label = body.label.as_deref().map(clean_label).transpose()?;
    let color = clean_color(body.color.as_deref())?;
    let current = view_of(&rt, &id)?;
    match current.kind {
        AccountKind::Main | AccountKind::External => {
            if body.shared.is_some() {
                return Err(err(
                    StatusCode::BAD_REQUEST,
                    "Only accounts made in Fondation share items.",
                ));
            }
            if current.kind == AccountKind::Main {
                let mut all = main_overrides(&rt);
                let entry = all.entry(id.clone()).or_insert_with(|| json!({}));
                if let Some(l) = &label {
                    entry["label"] = json!(l);
                }
                if let Some(c) = &color {
                    entry["color"] = json!(c);
                }
                rt.store
                    .put_kv(MAIN_KEY, &Value::Object(all), crate::now_ms())
                    .map_err(internal)?;
            } else {
                update_instance(
                    &rt,
                    &current.instance_id,
                    label.as_deref(),
                    color.as_deref(),
                )
                .await?;
            }
        }
        AccountKind::Managed => {
            let mut row = rt
                .store
                .get_account(&id)
                .map_err(internal)?
                .ok_or_else(|| err(StatusCode::NOT_FOUND, "Unknown account."))?;
            let paths = paths(&rt);
            let dir = PathBuf::from(&row.config_dir);
            if let Some(mut want) = body.shared.clone() {
                want.sort();
                want.dedup();
                if !paths.is_managed_dir(&dir) {
                    return Err(err(
                        StatusCode::CONFLICT,
                        "This account's folder is not managed by Fondation.",
                    ));
                }
                let added: Vec<SharedItem> = want
                    .iter()
                    .filter(|i| !row.shared.contains(i))
                    .copied()
                    .collect();
                let removed: Vec<SharedItem> = row
                    .shared
                    .iter()
                    .filter(|i| !want.contains(i))
                    .copied()
                    .collect();
                let main = paths.main_dir(&row.provider);
                let need: Vec<SharedItem> = added
                    .iter()
                    .filter(|i| sharing::owns_copy(&main, &dir, &row.provider, **i))
                    .copied()
                    .collect();
                if !need.is_empty() && !body.confirm_reshare {
                    return Err((
                        StatusCode::CONFLICT,
                        Json(json!({
                            "error": "Replace this account's copy with the shared one?",
                            "needs_confirmation": need,
                        })),
                    ));
                }
                for item in &removed {
                    sharing::unshare_item(&dir, &row.provider, *item).map_err(internal)?;
                }
                for item in &added {
                    match sharing::reshare_item(&main, &dir, &row.provider, *item, true) {
                        Ok(()) => {}
                        Err(ReshareError::Io(e)) => return Err(internal(e)),
                        Err(ReshareError::NeedsConfirmation) => {
                            return Err(err(StatusCode::CONFLICT, "Confirmation needed."));
                        }
                    }
                }
                write_mcp_copy(&paths, &row.provider, &dir, &want)
                    .map_err(|e| err(StatusCode::BAD_REQUEST, &e))?;
                row.shared = want;
            }
            if let Some(l) = &label {
                row.label = l.clone();
            }
            if let Some(c) = &color {
                row.color = Some(c.clone());
            }
            rt.store.upsert_account(&row).map_err(internal)?;
            update_instance(&rt, &row.instance_id, label.as_deref(), color.as_deref()).await?;
        }
    }
    Ok(Json(view_of(&rt, &id)?))
}

/// True when a thread on `instance_id` is working (starting, running, waiting, compacting).
fn has_working_thread(rt: &FondationRuntime, instance_id: &str) -> Result<bool, ApiErr> {
    let state = rt.store.load_orchestrator_state().map_err(internal)?;
    Ok(state.threads.values().any(|t| {
        t.provider_instance_id == instance_id
            && fondation_orchestrator::thread_is_working(&t.run_state)
    }))
}

/// Signs the account out with its CLI. The error says why the sign-in may still be valid.
async fn run_logout(provider: &str, args: &[String]) -> Result<(), String> {
    let override_cmd = std::env::var("FONDATION_PROVIDER_SIGN_OUT_COMMAND").ok();
    let Some(crate::provider_sign_out::SignOutCommand::Run { program, args, env }) =
        crate::provider_sign_out::sign_out_command(provider, None, args, override_cmd.as_deref())
    else {
        return Ok(());
    };
    crate::provider_sign_out::run_sign_out(&program, &args, env).await
}

/// `DELETE /api/accounts/{id}`: `{ "deleted": id }`. The account goes even when its CLI could not
/// sign out (it may be uninstalled); `"warning"` then says the sign-in was not ended.
async fn api_delete(
    State(rt): State<Arc<FondationRuntime>>,
    Path(id): Path<String>,
) -> Result<Json<Value>, ApiErr> {
    let current = view_of(&rt, &id)?;
    if current.kind == AccountKind::Main {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "The main account cannot be deleted.",
        ));
    }
    if has_working_thread(&rt, &current.instance_id)? {
        return Err(err(
            StatusCode::CONFLICT,
            "Stop the running threads of this account first.",
        ));
    }
    let mut answer = json!({ "deleted": id });
    if current.kind == AccountKind::Managed {
        let paths = paths(&rt);
        let dir = PathBuf::from(&current.config_dir);
        let args = instance_args(&current.provider, &dir);
        if let Err(e) = run_logout(&current.provider, &args).await {
            tracing::warn!(account_id = %id, error = %e, "account_logout_failed");
            answer["warning"] = json!(format!(
                "The account was removed here, but it could not be signed out: {e}. Its sign-in may still be valid: end it from the provider's website."
            ));
        }
        rt.providers.remove(&current.instance_id);
        rt.store
            .delete_provider_config(&current.instance_id)
            .map_err(internal)?;
        rt.store.delete_account(&id).map_err(internal)?;
        if let Err(e) = remove_account_dir(&paths, &dir) {
            tracing::warn!(account_id = %id, error = %e, "account_folder_remove_failed");
        }
    } else {
        rt.providers.remove(&current.instance_id);
        rt.store
            .delete_provider_config(&current.instance_id)
            .map_err(internal)?;
    }
    tracing::info!(account_id = %id, "account_deleted");
    Ok(Json(answer))
}

#[cfg(any(not(windows), test))]
/// `'value'` for a shell, with `'` written as `'\''`.
pub(crate) fn shell_quote(v: &str) -> String {
    format!("'{}'", v.replace('\'', "'\\''"))
}

/// `'value'` for PowerShell, which reads the typographic quotes as `'` too: each one is doubled.
#[cfg(any(windows, test))]
pub(crate) fn powershell_quote(v: &str) -> String {
    let mut out = String::from("'");
    for c in v.chars() {
        out.push(c);
        if matches!(c, '\'' | '\u{2018}'..='\u{201B}') {
            out.push(c);
        }
    }
    out.push('\'');
    out
}

/// The CLI's name as typed in PowerShell. npm also installs `<name>.ps1`, which PowerShell takes
/// first and which the default execution policy refuses: its `.cmd` is named then.
#[cfg(windows)]
fn cli_name(name: &str) -> String {
    match fondation_providers::resolve_binary(name) {
        Some(p) if p.extension().is_some_and(|e| e.eq_ignore_ascii_case("cmd")) => {
            format!("{name}.cmd")
        }
        _ => name.to_string(),
    }
}

/// The command that signs an account in, run in a terminal of this machine: a POSIX shell, or
/// PowerShell on Windows.
pub(crate) fn login_command(view: &AccountView) -> Option<String> {
    let (env, name, args) = match view.provider.as_str() {
        "claude" => ("CLAUDE_CONFIG_DIR", "claude", "auth login"),
        "codex" => ("CODEX_HOME", "codex", "login"),
        _ => return None,
    };
    #[cfg(windows)]
    let name = cli_name(name);
    let cli = format!("{name} {args}");
    if view.kind == AccountKind::Main {
        return Some(cli);
    }
    #[cfg(windows)]
    return Some(format!(
        "$env:{env}={}; {cli}",
        powershell_quote(&view.config_dir)
    ));
    #[cfg(not(windows))]
    Some(format!("{env}={} {cli}", shell_quote(&view.config_dir)))
}

async fn api_login(
    State(rt): State<Arc<FondationRuntime>>,
    Path(id): Path<String>,
) -> Result<Json<Value>, ApiErr> {
    let view = view_of(&rt, &id)?;
    let command = login_command(&view)
        .ok_or_else(|| err(StatusCode::BAD_REQUEST, "This provider has no sign-in."))?;
    Ok(Json(json!({ "command": command })))
}

pub fn router() -> Router<Arc<FondationRuntime>> {
    Router::new()
        .route("/api/accounts", get(api_list).post(api_create))
        .route("/api/accounts/{id}", patch(api_update).delete(api_delete))
        .route("/api/accounts/{id}/login", post(api_login))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn colors_go_in_palette_order_per_provider() {
        let row = |p: &str, c: &str| AccountRow {
            id: "acc_1".into(),
            provider: p.into(),
            label: "x".into(),
            color: Some(c.into()),
            config_dir: "/d".into(),
            shared: vec![],
            instance_id: "acc_1".into(),
            created_at_ms: 0,
            last_used_at_ms: None,
        };
        assert_eq!(next_color(&[], "claude"), "#3b82f6");
        assert_eq!(next_color(&[row("claude", "#3b82f6")], "claude"), "#22c55e");
        assert_eq!(next_color(&[row("codex", "#3b82f6")], "claude"), "#3b82f6");
    }

    #[test]
    fn quoting_survives_spaces_and_quotes() {
        assert_eq!(shell_quote("/a b/c"), "'/a b/c'");
        assert_eq!(shell_quote("it's"), "'it'\\''s'");
        assert_eq!(powershell_quote(r"C:\a b"), r"'C:\a b'");
        assert_eq!(
            powershell_quote("it's l\u{2019}un"),
            "'it''s l\u{2019}\u{2019}un'"
        );
    }
}
