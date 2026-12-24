//! The MCP servers of the settings (Tools page): list, save, rename, remove.
//!
//! A server is two records under its name: its configuration, with the secrets the daemon keeps,
//! in the store, and its sign-in in `mcp-oauth.json` (`mcp_oauth.rs`).

use std::sync::Arc;

use axum::Json;
use axum::extract::{Path as AxumPath, State};
use axum::http::StatusCode;
use fondation_protocol::McpServerConfig;
use fondation_store::{McpRename, StoreError};
use serde_json::{Value, json};

use crate::{FondationRuntime, mcp_oauth, now_ms};

type ApiError = (StatusCode, String);

fn internal(e: impl std::fmt::Display) -> ApiError {
    (StatusCode::INTERNAL_SERVER_ERROR, e.to_string())
}

pub(crate) async fn api_list(
    State(rt): State<Arc<FondationRuntime>>,
) -> Result<Json<Vec<McpServerConfig>>, ApiError> {
    rt.store
        .list_mcp_servers()
        .map(|v| Json(v.iter().map(McpServerConfig::redacted).collect()))
        .map_err(internal)
}

/// Fills in the secrets the app sent back empty. A secret belongs to the address it was made for:
/// when the server moves, a kept header is left out and the person enters it again. Environment
/// variables go to a program on this machine, so they stay when its command changes.
fn keep_secrets(cfg: &mut McpServerConfig, stored: &McpServerConfig) {
    let mut kept = stored.clone();
    let same_address = stored.transport == cfg.transport
        && (cfg.transport != "http"
            || mcp_oauth::same_address(&stored.command_or_url, &cfg.command_or_url));
    if !same_address {
        for name in &stored.secret_keys {
            let left_here = kept.headers.remove(name).is_some_and(|v| !v.is_empty());
            if left_here && cfg.headers.get(name).is_some_and(String::is_empty) {
                cfg.headers.remove(name);
                cfg.secret_keys.retain(|k| k != name);
            }
        }
    }
    if let (Some(old), Some(new)) = (kept.oauth.as_mut(), cfg.oauth.as_ref()) {
        // A client belongs to its issuer. Without one, the server's address names the issuer.
        let set = |v: &Option<String>| v.as_deref().map(str::trim).unwrap_or_default().to_string();
        let same_issuer = set(&old.issuer) == set(&new.issuer)
            && set(&old.token_endpoint) == set(&new.token_endpoint)
            && (same_address || !set(&new.issuer).is_empty());
        if !same_issuer {
            old.client_secret.clear();
        }
    }
    cfg.keep_secrets_from(&kept);
}

/// Adds the server, or replaces the one with its name. A secret sent back empty is kept.
pub(crate) async fn save(
    rt: &FondationRuntime,
    mut cfg: McpServerConfig,
) -> Result<Value, StoreError> {
    let servers = rt.store.list_mcp_servers()?;
    let oauth = mcp_oauth::shared(rt.store.data_dir());
    match servers.iter().find(|s| s.name == cfg.name) {
        Some(stored) => keep_secrets(&mut cfg, stored),
        // A sign-in without a server is left over: a new server must not get its tokens.
        None => {
            if oauth.grant(&cfg.name).is_some() {
                oauth.forget(&cfg.name);
            }
        }
    }
    rt.store.upsert_mcp_server(&cfg, now_ms())?;
    oauth.drop_sign_in(&cfg.name, Some(&cfg)).await;
    Ok(json!({ "saved": cfg.name }))
}

pub(crate) async fn api_save(
    State(rt): State<Arc<FondationRuntime>>,
    Json(cfg): Json<McpServerConfig>,
) -> Result<Json<Value>, ApiError> {
    save(&rt, cfg).await.map(Json).map_err(internal)
}

pub(crate) async fn api_delete(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(name): AxumPath<String>,
) -> Result<Json<Value>, ApiError> {
    mcp_oauth::shared(rt.store.data_dir())
        .sign_out(&name)
        .await
        .ok();
    rt.store.delete_mcp_server(&name).map_err(internal)?;
    Ok(Json(json!({ "deleted": name })))
}

/// `PUT /api/mcp-servers/{name}`: the body takes the place of the server `name`. With another
/// name in the body the server is renamed, and keeps its secrets and its sign-in. An app that
/// does not know this route saves the new name with `api_save`, which leaves the old server.
pub(crate) async fn api_replace(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(from): AxumPath<String>,
    Json(mut cfg): Json<McpServerConfig>,
) -> Result<Json<Value>, (StatusCode, Json<Value>)> {
    let refuse = |code: StatusCode, detail: String| {
        let body = json!({ "server": from, "detail": detail });
        (code, Json(body))
    };
    let failed = |error: &dyn std::fmt::Display| {
        tracing::error!(server = %from, error = %error, "mcp_server_rename_failed");
        let detail = format!("Couldn't save {from}. Nothing changed.");
        refuse(StatusCode::INTERNAL_SERVER_ERROR, detail)
    };
    if cfg.name.trim().is_empty() {
        return Err(refuse(
            StatusCode::BAD_REQUEST,
            "Give the server a name.".into(),
        ));
    }
    let gone = || {
        let detail = format!("{from} is no longer configured.");
        refuse(StatusCode::NOT_FOUND, detail)
    };
    let servers = rt.store.list_mcp_servers().map_err(|e| failed(&e))?;
    let Some(stored) = servers.iter().find(|s| s.name == from) else {
        return Err(gone());
    };
    if cfg.name == from {
        return save(&rt, cfg).await.map(Json).map_err(|e| failed(&e));
    }
    keep_secrets(&mut cfg, stored);
    let to = cfg.name.clone();
    let oauth = mcp_oauth::shared(rt.store.data_dir());
    let renamed = oauth
        .rename(&from, &cfg, || {
            match rt.store.rename_mcp_server(&from, &cfg, now_ms()) {
                Ok(McpRename::Done) => Ok(()),
                Ok(McpRename::Unknown) => Err(gone()),
                Ok(McpRename::Taken) => Err(refuse(
                    StatusCode::CONFLICT,
                    "Fondation already has a server with this name.".into(),
                )),
                Err(e) => Err(failed(&e)),
            }
        })
        .await;
    match renamed {
        Ok(done) => done?,
        Err(e) => return Err(failed(&e)),
    }
    // What did not move belongs to an address the server left.
    oauth.drop_sign_in(&from, None).await;
    tracing::info!(server = %to, from = %from, "mcp_server_renamed");
    Ok(Json(json!({ "saved": to })))
}
