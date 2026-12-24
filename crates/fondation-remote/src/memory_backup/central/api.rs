//! HTTP API of the central memory (Memory page on Mac, iPhone and iPad):
//!
//! - `GET /api/memories` (filters `scope`, `status`, `kind`, `history`, `hidden`, `closed`,
//!   `q`, `limit`), `POST /api/memories` (the user's write), `DELETE /api/memories?scope=`
//!   (forget a scope)
//! - `PATCH`, `DELETE /api/memories/{id}`, `POST /api/memories/{id}/approve|reject` (a closed
//!   memory that is approved comes back), `GET /api/memories/{id}/history`
//! - `GET /api/memories/search` (hybrid recall), `GET /api/memories/export`
//! - `GET`, `PUT /api/memories/config`, `POST /api/memories/model/download`
//! - `POST /api/memories/import` (`apply: false` previews what is new)

use std::collections::HashMap;
use std::sync::Arc;

use axum::extract::{Path, Query, State};
use axum::http::StatusCode;
use axum::routing::{get, post};
use axum::{Json, Router};
use fondation_memory::{
    Kind, ListFilter, Memory, MemoryError, MemoryPatch, NewMemory, Scope, Status,
};
use serde::Deserialize;
use serde_json::{Value, json};

use super::{Central, CentralConfig, shared};
use crate::FondationRuntime;

type ApiResult = Result<Json<Value>, (StatusCode, Json<Value>)>;

fn err(code: StatusCode, msg: impl Into<String>) -> (StatusCode, Json<Value>) {
    (code, Json(json!({ "error": msg.into() })))
}

fn mem_err(e: MemoryError) -> (StatusCode, Json<Value>) {
    match e {
        MemoryError::NotFound => err(StatusCode::NOT_FOUND, e.to_string()),
        MemoryError::Invalid(m) => err(StatusCode::BAD_REQUEST, m),
        MemoryError::Sql(m) => err(StatusCode::INTERNAL_SERVER_ERROR, m),
    }
}

#[derive(Clone)]
struct Ctx {
    rt: Arc<FondationRuntime>,
}

impl Ctx {
    fn central(&self) -> Result<Arc<Central>, (StatusCode, Json<Value>)> {
        shared(&self.rt).ok_or_else(|| {
            err(
                StatusCode::SERVICE_UNAVAILABLE,
                "The memory store could not open.",
            )
        })
    }
}

/// Runs a store call off the async threads.
async fn blocking<T: Send + 'static>(
    f: impl FnOnce() -> Result<T, (StatusCode, Json<Value>)> + Send + 'static,
) -> Result<T, (StatusCode, Json<Value>)> {
    tokio::task::spawn_blocking(f)
        .await
        .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
}

/// Project names by id, so the page can label `project:<id>` scopes.
fn project_names(rt: &FondationRuntime) -> HashMap<String, String> {
    rt.store
        .load_orchestrator_state()
        .map(|st| {
            st.projects
                .values()
                .map(|p| (p.id.clone(), p.name.clone()))
                .collect()
        })
        .unwrap_or_default()
}

/// Names of the bots and titles of the chats these memories belong to or come from, by scope
/// (`agent:<id>`, `thread:<id>`).
fn names_of(rt: &Arc<FondationRuntime>, list: &[Memory]) -> HashMap<String, String> {
    let state = rt.store.load_orchestrator_state().ok();
    let title = |id: &str| Some(state.as_ref()?.threads.get(id)?.title.clone());
    let mut names = HashMap::new();
    for m in list {
        if let Some(t) = title(&m.source) {
            names.insert(Scope::Thread(m.source.clone()).key(), t);
        }
        let name = match Scope::parse(&m.scope) {
            Some(Scope::Thread(id)) => title(&id),
            Some(Scope::Agent(id)) if !names.contains_key(&m.scope) => rt
                .bots()
                .and_then(|b| b.store.get_bot(&id).ok().flatten())
                .map(|b| b.name),
            _ => None,
        };
        if let Some(n) = name {
            names.insert(m.scope.clone(), n);
        }
    }
    names
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct ListQuery {
    scope: Option<String>,
    status: Option<String>,
    kind: Option<String>,
    history: Option<bool>,
    hidden: Option<bool>,
    closed: Option<bool>,
    q: Option<String>,
    limit: Option<usize>,
}

async fn api_list(State(ctx): State<Ctx>, Query(q): Query<ListQuery>) -> ApiResult {
    let c = ctx.central()?;
    let projects = project_names(&ctx.rt);
    let filter = ListFilter {
        scope: q.scope,
        status: q.status.as_deref().and_then(Status::parse),
        kind: q.kind.as_deref().and_then(Kind::parse),
        include_history: q.history.unwrap_or(false),
        hidden: q.hidden.unwrap_or(false),
        closed: q.closed.unwrap_or(false),
        query: q.q.filter(|s| !s.trim().is_empty()),
        limit: q.limit,
    };
    let c2 = Arc::clone(&c);
    let (list, newer, counts) = blocking(move || {
        let mut list = c2.store.list(&filter).map_err(mem_err)?;
        // What an approval closes today, a memory newer than the proposal too.
        for m in list.iter_mut().filter(|m| m.status == Status::Pending) {
            let closes = c2.store.closed_by(&m.id).map_err(mem_err)?;
            m.replaces = closes.into_iter().next().map(|o| o.id);
        }
        // Close in meaning to what was typed, after the memories that hold the words.
        if let Some(q) = &filter.query
            && filter.status == Some(Status::Active)
            && !filter.include_history
            && !filter.closed
        {
            let scopes = match &filter.scope {
                Some(s) => vec![s.clone()],
                None => c2.store.scopes().map_err(mem_err)?,
            };
            let near = c2.recall(q, scopes, 10).into_iter();
            for m in near.filter(|h| h.matched != "keyword").map(|h| h.memory) {
                if list.iter().all(|x| x.id != m.id) {
                    list.push(m);
                }
            }
        }
        // What took the place of a closed one, and goes when it comes back.
        let mut newer = HashMap::new();
        for m in list.iter().filter(|m| !m.is_live()) {
            if let Some(n) = c2.store.successor(m).map_err(mem_err)? {
                newer.insert(m.id.clone(), n.text);
            }
        }
        let counts = c2.store.counts().map_err(mem_err)?;
        Ok((list, newer, counts))
    })
    .await?;
    let names = names_of(&ctx.rt, &list);
    Ok(Json(json!({
        "memories": list,
        "counts": { "active": counts.0, "pending": counts.1 },
        "projects": projects,
        "names": names,
        "newer": newer,
        "model": c.model_status(), "learning": c.learning.lock().failure,
        "config": c.config(),
    })))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct CreateBody {
    scope: String,
    #[serde(default)]
    kind: Option<String>,
    text: String,
    #[serde(default)]
    subject: Option<String>,
    #[serde(default)]
    pinned: bool,
}

async fn api_create(State(ctx): State<Ctx>, Json(b): Json<CreateBody>) -> ApiResult {
    let c = ctx.central()?;
    let kind = b
        .kind
        .as_deref()
        .and_then(Kind::parse)
        .unwrap_or(Kind::Semantic);
    let m = NewMemory::new(b.scope, kind, b.text)
        .subject(b.subject.unwrap_or_default())
        .pinned(b.pinned);
    let out = blocking(move || c.write(m).map_err(|e| err(StatusCode::BAD_REQUEST, e))).await?;
    Ok(Json(json!(out)))
}

async fn api_patch(
    State(ctx): State<Ctx>,
    Path(id): Path<String>,
    Json(p): Json<MemoryPatch>,
) -> ApiResult {
    let c = ctx.central()?;
    let m = blocking(move || {
        c.no_secret(
            p.subject.as_deref().unwrap_or(""),
            p.text.as_deref().unwrap_or(""),
        )
        .map_err(|e| err(StatusCode::BAD_REQUEST, e))?;
        let m = c.store.update(&id, &p, crate::now_ms()).map_err(mem_err)?;
        if p.text.is_some() {
            c.spawn_backfill();
        }
        Ok(m)
    })
    .await?;
    Ok(Json(json!({ "memory": m })))
}

async fn api_delete(State(ctx): State<Ctx>, Path(id): Path<String>) -> ApiResult {
    let c = ctx.central()?;
    blocking(move || c.store.delete(&id).map_err(mem_err)).await?;
    tracing::info!("memory_deleted");
    Ok(Json(json!({ "deleted": true })))
}

#[derive(Deserialize)]
struct ScopeQuery {
    scope: String,
}

async fn api_delete_scope(State(ctx): State<Ctx>, Query(q): Query<ScopeQuery>) -> ApiResult {
    let c = ctx.central()?;
    let n = blocking(move || c.store.delete_scope(&q.scope).map_err(mem_err)).await?;
    tracing::info!(memories = n, "memory_scope_forgotten");
    Ok(Json(json!({ "deleted": n })))
}

async fn api_approve(State(ctx): State<Ctx>, Path(id): Path<String>) -> ApiResult {
    let c = ctx.central()?;
    let out = blocking(move || c.store.approve(&id, crate::now_ms()).map_err(mem_err)).await?;
    Ok(Json(json!(out)))
}

async fn api_reject(State(ctx): State<Ctx>, Path(id): Path<String>) -> ApiResult {
    let c = ctx.central()?;
    let m = blocking(move || c.store.reject(&id, crate::now_ms()).map_err(mem_err)).await?;
    Ok(Json(json!({ "memory": m })))
}

async fn api_history(State(ctx): State<Ctx>, Path(id): Path<String>) -> ApiResult {
    let c = ctx.central()?;
    let list = blocking(move || c.store.history(&id).map_err(mem_err)).await?;
    Ok(Json(json!({ "memories": list })))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SearchQuery {
    q: String,
    project_id: Option<String>,
    thread_id: Option<String>,
    limit: Option<usize>,
}

async fn api_search(State(ctx): State<Ctx>, Query(q): Query<SearchQuery>) -> ApiResult {
    let c = ctx.central()?;
    let scopes = match (&q.project_id, &q.thread_id) {
        (None, None) => {
            let c2 = Arc::clone(&c);
            blocking(move || c2.store.scopes().map_err(mem_err)).await?
        }
        (p, t) => {
            fondation_memory::recall::scopes_for(p.as_deref(), None, t.as_deref().unwrap_or(""))
        }
    };
    let limit = q.limit.unwrap_or(20);
    let hits = blocking(move || Ok(c.recall(&q.q, scopes, limit))).await?;
    Ok(Json(json!({ "hits": hits })))
}

async fn api_export(State(ctx): State<Ctx>) -> ApiResult {
    let c = ctx.central()?;
    let all = blocking(move || c.store.export_all().map_err(mem_err)).await?;
    Ok(Json(json!({ "version": 1, "memories": all })))
}

async fn api_get_config(State(ctx): State<Ctx>) -> ApiResult {
    let c = ctx.central()?;
    Ok(Json(
        json!({ "config": c.config(), "model": c.model_status(), "learning": c.learning.lock().failure }),
    ))
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct ConfigPatch {
    inject: Option<bool>,
    budget_tokens: Option<usize>,
    extract: Option<bool>,
}

async fn api_put_config(State(ctx): State<Ctx>, Json(p): Json<ConfigPatch>) -> ApiResult {
    let c = ctx.central()?;
    let mut cfg: CentralConfig = c.config();
    if let Some(v) = p.inject {
        cfg.inject = v;
    }
    if let Some(v) = p.budget_tokens {
        cfg.budget_tokens = v.clamp(200, 8000);
    }
    if let Some(v) = p.extract {
        cfg.extract = v;
    }
    c.save_config(&cfg);
    Ok(Json(
        json!({ "config": cfg, "model": c.model_status(), "learning": c.learning.lock().failure }),
    ))
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct ImportBody {
    /// false: preview only.
    apply: bool,
    origins: Vec<String>,
}

async fn api_import(State(ctx): State<Ctx>, Json(b): Json<ImportBody>) -> ApiResult {
    let rt = Arc::clone(&ctx.rt);
    let report = blocking(move || {
        super::import::run(&rt, b.apply, &b.origins)
            .map_err(|e| err(StatusCode::SERVICE_UNAVAILABLE, e))
    })
    .await?;
    Ok(Json(json!(report)))
}

async fn api_download(State(ctx): State<Ctx>) -> ApiResult {
    let c = ctx.central()?;
    c.ensure_model();
    Ok(Json(
        json!({ "model": c.model_status(), "learning": c.learning.lock().failure }),
    ))
}

pub fn router(rt: Arc<FondationRuntime>) -> Router {
    Router::new()
        .route(
            "/api/memories",
            get(api_list).post(api_create).delete(api_delete_scope),
        )
        .route("/api/memories/search", get(api_search))
        .route("/api/memories/export", get(api_export))
        .route(
            "/api/memories/config",
            get(api_get_config).put(api_put_config),
        )
        .route("/api/memories/model/download", post(api_download))
        .route("/api/memories/import", post(api_import))
        .route(
            "/api/memories/{id}",
            axum::routing::patch(api_patch).delete(api_delete),
        )
        .route("/api/memories/{id}/approve", post(api_approve))
        .route("/api/memories/{id}/reject", post(api_reject))
        .route("/api/memories/{id}/history", get(api_history))
        .with_state(Ctx { rt })
}
