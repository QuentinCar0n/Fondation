//! `/api/automations` routes (SPEC section 7). Errors are `(status, message)` text like the
//! other daemon routes; writes need the connection's `orchestration:operate` grant.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use axum::body::Body;
use axum::extract::{Path as AxumPath, Query, State};
use axum::http::{StatusCode, header};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::error::AutomationsError;
use crate::model::*;
use crate::runner::{AutomationsRuntime, RunOptions, validate};
use crate::templates::{self, TemplateInfo};
use crate::window;

type ApiError = (StatusCode, String);
type ApiResult<T> = Result<T, ApiError>;

#[derive(Clone)]
pub struct ApiState {
    pub rt: Arc<AutomationsRuntime>,
    /// The connection may change things (`orchestration:operate`).
    pub can_write: fn() -> bool,
}

pub const SCOPE_REFUSAL: &str = "This connection cannot change automations.";

fn err(e: AutomationsError) -> ApiError {
    let status = match &e {
        AutomationsError::NotFound(_) => StatusCode::NOT_FOUND,
        AutomationsError::Invalid(_) => StatusCode::BAD_REQUEST,
        AutomationsError::Conflict(_) => StatusCode::CONFLICT,
        _ => StatusCode::INTERNAL_SERVER_ERROR,
    };
    (status, e.to_string())
}

fn write_guard(s: &ApiState) -> ApiResult<()> {
    if (s.can_write)() {
        Ok(())
    } else {
        Err((StatusCode::FORBIDDEN, SCOPE_REFUSAL.into()))
    }
}

pub fn automations_router(state: ApiState) -> Router {
    Router::new()
        .route("/api/automations", get(api_list).post(api_create))
        .route("/api/automations/templates", get(api_templates))
        .route("/api/automations/stop", post(api_stop_all))
        .route("/api/automations/resume", post(api_resume_all))
        .route(
            "/api/automations/{id}",
            get(api_detail).patch(api_update).delete(api_delete),
        )
        .route("/api/automations/{id}/queue", get(api_queue))
        .route(
            "/api/automations/{id}/queue/refresh",
            post(api_queue_refresh),
        )
        .route(
            "/api/automations/{id}/queue/reorder",
            post(api_queue_reorder),
        )
        .route(
            "/api/automations/{id}/queue/{key}/remove",
            post(api_queue_remove),
        )
        .route(
            "/api/automations/{id}/queue/{key}/requeue",
            post(api_queue_requeue),
        )
        .route("/api/automations/{id}/runs", get(api_runs))
        .route("/api/automations/{id}/runs/{run}", get(api_run))
        .route("/api/automations/{id}/runs/{run}/seen", post(api_run_seen))
        .route("/api/automations/{id}/items", get(api_items))
        .route(
            "/api/automations/{id}/items/{item}/report.pdf",
            get(api_report_pdf),
        )
        .route(
            "/api/automations/{id}/items/{item}/report.html",
            get(api_report_html),
        )
        .route(
            "/api/automations/{id}/review/{item}/dismiss",
            post(api_review_dismiss),
        )
        .route(
            "/api/automations/{id}/review/{item}/retry",
            post(api_review_retry),
        )
        .route("/api/automations/{id}/run-now", post(api_run_now))
        .route("/api/automations/{id}/stop", post(api_stop_one))
        .with_state(state)
}

// ── Views ──

#[derive(Debug, Serialize)]
pub struct AutomationSummary {
    #[serde(flatten)]
    pub automation: Automation,
    pub glyph: &'static str,
    pub tint: [&'static str; 2],
    pub queued: usize,
    pub needs_review: usize,
    /// Next window start (epoch ms), the current one's while inside it.
    pub next_run_at: Option<i64>,
    pub window_open: bool,
    pub running: bool,
    pub active_run_id: Option<String>,
    pub last_run: Option<Run>,
    /// Latest finished night not yet acknowledged, with something to review (notification).
    pub unseen_digest: Option<Digest>,
}

#[derive(Debug, Serialize, Default)]
pub struct Stats {
    pub fixed_this_week: u32,
    /// 0..1 over the last 30 days, `None` before any finished item.
    pub success_rate: Option<f64>,
    pub avg_minutes: Option<f64>,
    pub cost_last_night: Option<f64>,
}

#[derive(Debug, Serialize)]
pub struct ProjectChoice {
    pub id: String,
    pub name: String,
    pub repo: Option<String>,
}

fn summary(rt: &AutomationsRuntime, a: Automation) -> AutomationSummary {
    let info = templates::info(a.template);
    let queued = rt.store.queue(&a.id, true).map(|q| q.len()).unwrap_or(0);
    let needs_review = rt.store.needs_review(&a.id).map(|r| r.len()).unwrap_or(0);
    let now = rt.deps.clock.now_local();
    let next_run_at = window::next_start(&a.trigger, now).map(|t| rt.deps.clock.local_to_ms(t));
    let runs = rt.store.runs(&a.id, 5).unwrap_or_default();
    let last_run = runs.first().cloned();
    let unseen_digest = runs
        .iter()
        .find(|r| r.status != RunStatus::Running)
        .filter(|r| !r.digest_seen)
        .map(|r| rt.digest(r))
        .filter(|d| d.fixed + d.failed + d.blocked > 0);
    AutomationSummary {
        glyph: info.glyph,
        tint: info.tint,
        queued,
        needs_review,
        next_run_at,
        window_open: window::in_window(&a.trigger, now),
        running: rt.is_active(&a.id),
        active_run_id: rt.active_run(&a.id),
        last_run,
        unseen_digest,
        automation: a,
    }
}

fn stats(rt: &AutomationsRuntime, id: &str) -> Stats {
    let now = rt.now_ms();
    let items = rt.store.items(id, 1000).unwrap_or_default();
    let week = now - 7 * 86_400_000;
    let month = now - 30 * 86_400_000;
    let fixed_this_week = items
        .iter()
        .filter(|i| i.status == ItemStatus::Fixed && i.ended_at.unwrap_or(0) >= week)
        .count() as u32;
    let finished: Vec<&RunItem> = items
        .iter()
        .filter(|i| i.status.needs_review() && i.ended_at.unwrap_or(0) >= month)
        .collect();
    let success_rate = (!finished.is_empty()).then(|| {
        finished
            .iter()
            .filter(|i| i.status == ItemStatus::Fixed)
            .count() as f64
            / finished.len() as f64
    });
    let durations: Vec<i64> = finished.iter().filter_map(|i| i.duration_ms).collect();
    let avg_minutes = (!durations.is_empty())
        .then(|| durations.iter().sum::<i64>() as f64 / durations.len() as f64 / 60_000.0);
    let cost_last_night = rt
        .store
        .runs(id, 10)
        .unwrap_or_default()
        .into_iter()
        .find(|r| r.status != RunStatus::Running)
        .map(|r| r.spent_usd);
    Stats {
        fixed_this_week,
        success_rate,
        avg_minutes,
        cost_last_night,
    }
}

async fn projects(rt: &AutomationsRuntime) -> Vec<ProjectChoice> {
    let issues = Arc::clone(&rt.deps.issues);
    tokio::task::spawn_blocking(move || {
        issues
            .projects()
            .into_iter()
            .map(|p| ProjectChoice {
                id: p.id,
                name: p.name,
                repo: p.repo,
            })
            .collect()
    })
    .await
    .unwrap_or_default()
}

// ── Handlers ──

async fn api_templates() -> Json<Vec<TemplateInfo>> {
    Json(templates::gallery())
}

async fn api_list(State(s): State<ApiState>) -> ApiResult<Json<Value>> {
    let list: Vec<AutomationSummary> =
        s.rt.store
            .list()
            .map_err(err)?
            .into_iter()
            .map(|a| summary(&s.rt, a))
            .collect();
    Ok(Json(
        json!({ "automations": list, "stopped": s.rt.store.stopped() }),
    ))
}

#[derive(Debug, Deserialize)]
pub struct CreateBody {
    pub template: String,
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default)]
    pub scope: Option<Scope>,
    #[serde(default)]
    pub trigger: Option<Value>,
    #[serde(default)]
    pub settings: Option<Value>,
}

fn overlay<T: Serialize + serde::de::DeserializeOwned>(
    base: &T,
    patch: Option<&Value>,
) -> ApiResult<T> {
    let Some(patch) = patch else {
        return serde_json::to_value(base)
            .and_then(serde_json::from_value)
            .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()));
    };
    let mut v = serde_json::to_value(base)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let (Some(obj), Some(p)) = (v.as_object_mut(), patch.as_object()) else {
        return Err((StatusCode::BAD_REQUEST, "expected a JSON object".into()));
    };
    for (k, val) in p {
        obj.insert(k.clone(), val.clone());
    }
    serde_json::from_value(v).map_err(|e| (StatusCode::BAD_REQUEST, e.to_string()))
}

async fn api_create(
    State(s): State<ApiState>,
    Json(b): Json<CreateBody>,
) -> ApiResult<(StatusCode, Json<AutomationSummary>)> {
    write_guard(&s)?;
    let template = AutomationTemplate::parse(&b.template).ok_or_else(|| {
        (
            StatusCode::BAD_REQUEST,
            format!("unknown template: {}", b.template),
        )
    })?;
    let trigger = overlay(&Trigger::default(), b.trigger.as_ref())?;
    let settings = overlay(&Settings::default(), b.settings.as_ref())?;
    let a =
        s.rt.create(template, b.name, b.scope, Some(trigger), Some(settings))
            .map_err(err)?;
    // First look at the issues right away, in the background.
    let rt = Arc::clone(&s.rt);
    let id = a.id.clone();
    tokio::spawn(async move {
        let _ = rt.collect(&id).await;
    });
    Ok((StatusCode::CREATED, Json(summary(&s.rt, a))))
}

async fn api_detail(
    State(s): State<ApiState>,
    AxumPath(id): AxumPath<String>,
) -> ApiResult<Json<Value>> {
    let a = s.rt.store.require(&id).map_err(err)?;
    let queue = s.rt.store.queue(&id, true).map_err(err)?;
    let review = s.rt.store.needs_review(&id).map_err(err)?;
    let last_run = s.rt.store.runs(&id, 1).map_err(err)?.into_iter().next();
    let last_run_items = match &last_run {
        Some(r) => s.rt.store.run_items(&r.id).map_err(err)?,
        None => vec![],
    };
    let stats = stats(&s.rt, &id);
    let projects = projects(&s.rt).await;
    Ok(Json(json!({
        "automation": summary(&s.rt, a),
        "queue": queue,
        "review": review,
        "last_run": last_run,
        "last_run_items": last_run_items,
        "stats": stats,
        "projects": projects,
        "stopped": s.rt.store.stopped(),
    })))
}

#[derive(Debug, Deserialize)]
pub struct UpdateBody {
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default)]
    pub enabled: Option<bool>,
    #[serde(default)]
    pub scope: Option<Scope>,
    #[serde(default)]
    pub trigger: Option<Value>,
    #[serde(default)]
    pub settings: Option<Value>,
}

async fn api_update(
    State(s): State<ApiState>,
    AxumPath(id): AxumPath<String>,
    Json(b): Json<UpdateBody>,
) -> ApiResult<Json<AutomationSummary>> {
    write_guard(&s)?;
    let mut a = s.rt.store.require(&id).map_err(err)?;
    if let Some(n) = b.name {
        a.name = n.trim().to_string();
    }
    if let Some(e) = b.enabled {
        a.enabled = e;
    }
    if let Some(sc) = b.scope {
        a.scope = sc;
    }
    a.trigger = overlay(&a.trigger, b.trigger.as_ref())?;
    a.settings = overlay(&a.settings, b.settings.as_ref())?;
    a.updated_at = s.rt.now_ms();
    validate(&a).map_err(err)?;
    s.rt.store.update(&a).map_err(err)?;
    if !a.enabled {
        s.rt.stop(&a.id);
    }
    s.rt.store.drop_out_of_scope(&a).map_err(err)?;
    Ok(Json(summary(&s.rt, a)))
}

async fn api_delete(
    State(s): State<ApiState>,
    AxumPath(id): AxumPath<String>,
) -> ApiResult<StatusCode> {
    write_guard(&s)?;
    s.rt.stop(&id);
    if !s.rt.store.delete(&id).map_err(err)? {
        return Err((StatusCode::NOT_FOUND, format!("unknown automation: {id}")));
    }
    let dir = s.rt.deps.data_root.join(&id);
    if dir.starts_with(&s.rt.deps.data_root) && id.starts_with("aut_") {
        let _ = std::fs::remove_dir_all(dir);
    }
    Ok(StatusCode::NO_CONTENT)
}

async fn api_queue(
    State(s): State<ApiState>,
    AxumPath(id): AxumPath<String>,
) -> ApiResult<Json<Vec<QueueItem>>> {
    s.rt.store.require(&id).map_err(err)?;
    Ok(Json(s.rt.store.queue(&id, true).map_err(err)?))
}

async fn api_queue_refresh(
    State(s): State<ApiState>,
    AxumPath(id): AxumPath<String>,
) -> ApiResult<Json<Value>> {
    write_guard(&s)?;
    let (added, dropped) = s.rt.collect(&id).await.map_err(err)?;
    Ok(Json(
        json!({ "added": added, "dropped": dropped, "queue": s.rt.store.queue(&id, true).map_err(err)? }),
    ))
}

#[derive(Debug, Deserialize)]
pub struct ReorderBody {
    pub order: Vec<String>,
}

async fn api_queue_reorder(
    State(s): State<ApiState>,
    AxumPath(id): AxumPath<String>,
    Json(b): Json<ReorderBody>,
) -> ApiResult<Json<Vec<QueueItem>>> {
    write_guard(&s)?;
    s.rt.store.require(&id).map_err(err)?;
    s.rt.store.reorder(&id, &b.order).map_err(err)?;
    Ok(Json(s.rt.store.queue(&id, true).map_err(err)?))
}

fn key_of(key: &str) -> ApiResult<(String, u64)> {
    parse_item_key(key).ok_or_else(|| (StatusCode::BAD_REQUEST, format!("bad queue key: {key}")))
}

async fn api_queue_remove(
    State(s): State<ApiState>,
    AxumPath((id, key)): AxumPath<(String, String)>,
) -> ApiResult<Json<Vec<QueueItem>>> {
    write_guard(&s)?;
    let (p, n) = key_of(&key)?;
    if !s
        .rt
        .store
        .set_queue_state(&id, &p, n, QueueState::Removed)
        .map_err(err)?
    {
        return Err((StatusCode::NOT_FOUND, format!("not in the queue: {key}")));
    }
    Ok(Json(s.rt.store.queue(&id, true).map_err(err)?))
}

async fn api_queue_requeue(
    State(s): State<ApiState>,
    AxumPath((id, key)): AxumPath<(String, String)>,
) -> ApiResult<Json<Vec<QueueItem>>> {
    write_guard(&s)?;
    let (p, n) = key_of(&key)?;
    if !s.rt.store.requeue(&id, &p, n).map_err(err)? {
        return Err((StatusCode::NOT_FOUND, format!("unknown issue: {key}")));
    }
    Ok(Json(s.rt.store.queue(&id, true).map_err(err)?))
}

#[derive(Debug, Deserialize)]
pub struct LimitQuery {
    #[serde(default)]
    pub limit: Option<usize>,
}

async fn api_runs(
    State(s): State<ApiState>,
    AxumPath(id): AxumPath<String>,
    Query(q): Query<LimitQuery>,
) -> ApiResult<Json<Value>> {
    s.rt.store.require(&id).map_err(err)?;
    let runs =
        s.rt.store
            .runs(&id, q.limit.unwrap_or(30).clamp(1, 200))
            .map_err(err)?;
    let out: Vec<Value> = runs
        .into_iter()
        .map(|r| {
            let d = s.rt.digest(&r);
            json!({ "run": r, "digest": d })
        })
        .collect();
    Ok(Json(json!({ "runs": out })))
}

async fn api_run(
    State(s): State<ApiState>,
    AxumPath((id, run)): AxumPath<(String, String)>,
) -> ApiResult<Json<Value>> {
    let r =
        s.rt.store
            .get_run(&run)
            .map_err(err)?
            .filter(|r| r.automation_id == id)
            .ok_or_else(|| (StatusCode::NOT_FOUND, format!("unknown run: {run}")))?;
    let items = s.rt.store.run_items(&r.id).map_err(err)?;
    let digest = s.rt.digest(&r);
    Ok(Json(json!({ "run": r, "items": items, "digest": digest })))
}

async fn api_run_seen(
    State(s): State<ApiState>,
    AxumPath((id, run)): AxumPath<(String, String)>,
) -> ApiResult<StatusCode> {
    let mut r =
        s.rt.store
            .get_run(&run)
            .map_err(err)?
            .filter(|r| r.automation_id == id)
            .ok_or_else(|| (StatusCode::NOT_FOUND, format!("unknown run: {run}")))?;
    r.digest_seen = true;
    s.rt.store.update_run(&r).map_err(err)?;
    Ok(StatusCode::NO_CONTENT)
}

async fn api_items(
    State(s): State<ApiState>,
    AxumPath(id): AxumPath<String>,
    Query(q): Query<LimitQuery>,
) -> ApiResult<Json<Vec<RunItem>>> {
    s.rt.store.require(&id).map_err(err)?;
    Ok(Json(
        s.rt.store
            .items(&id, q.limit.unwrap_or(100).clamp(1, 500))
            .map_err(err)?,
    ))
}

fn item_of(s: &ApiState, id: &str, item: &str) -> ApiResult<RunItem> {
    s.rt.store
        .get_item(item)
        .map_err(err)?
        .filter(|i| i.automation_id == id)
        .ok_or_else(|| (StatusCode::NOT_FOUND, format!("unknown item: {item}")))
}

/// A report file of the item, only inside the automations data folder.
fn report_file(s: &ApiState, i: &RunItem, ext: &str) -> ApiResult<PathBuf> {
    let p = i
        .report_path
        .as_deref()
        .map(Path::new)
        .ok_or_else(|| (StatusCode::NOT_FOUND, "no report for this item".to_string()))?
        .with_extension(ext);
    let root =
        s.rt.deps
            .data_root
            .canonicalize()
            .unwrap_or_else(|_| s.rt.deps.data_root.clone());
    let canon = p.canonicalize().map_err(|_| {
        (
            StatusCode::NOT_FOUND,
            format!("no {ext} report for this item"),
        )
    })?;
    if !canon.starts_with(&root) {
        return Err((
            StatusCode::FORBIDDEN,
            "report outside the data folder".into(),
        ));
    }
    Ok(canon)
}

async fn serve_file(path: PathBuf, mime: &'static str, name: String) -> ApiResult<Response> {
    let bytes = tokio::fs::read(&path)
        .await
        .map_err(|e| (StatusCode::NOT_FOUND, e.to_string()))?;
    Ok((
        [
            (header::CONTENT_TYPE, mime.to_string()),
            (
                header::CONTENT_DISPOSITION,
                format!("inline; filename=\"{name}\""),
            ),
            (header::CACHE_CONTROL, "no-store".to_string()),
        ],
        Body::from(bytes),
    )
        .into_response())
}

async fn api_report_pdf(
    State(s): State<ApiState>,
    AxumPath((id, item)): AxumPath<(String, String)>,
) -> ApiResult<Response> {
    let i = item_of(&s, &id, &item)?;
    let p = report_file(&s, &i, "pdf")?;
    serve_file(p, "application/pdf", format!("fix-report-{}.pdf", i.number)).await
}

async fn api_report_html(
    State(s): State<ApiState>,
    AxumPath((id, item)): AxumPath<(String, String)>,
) -> ApiResult<Response> {
    let i = item_of(&s, &id, &item)?;
    let p = report_file(&s, &i, "html")?;
    serve_file(
        p,
        "text/html; charset=utf-8",
        format!("fix-report-{}.html", i.number),
    )
    .await
}

async fn api_review_dismiss(
    State(s): State<ApiState>,
    AxumPath((id, item)): AxumPath<(String, String)>,
) -> ApiResult<StatusCode> {
    write_guard(&s)?;
    let mut i = item_of(&s, &id, &item)?;
    i.reviewed = true;
    s.rt.store.update_item(&i).map_err(err)?;
    Ok(StatusCode::NO_CONTENT)
}

async fn api_review_retry(
    State(s): State<ApiState>,
    AxumPath((id, item)): AxumPath<(String, String)>,
) -> ApiResult<Json<Vec<QueueItem>>> {
    write_guard(&s)?;
    let mut i = item_of(&s, &id, &item)?;
    if !s
        .rt
        .store
        .requeue(&id, &i.project_id, i.number)
        .map_err(err)?
    {
        return Err((StatusCode::NOT_FOUND, "the issue is no longer known".into()));
    }
    i.reviewed = true;
    s.rt.store.update_item(&i).map_err(err)?;
    Ok(Json(s.rt.store.queue(&id, true).map_err(err)?))
}

#[derive(Debug, Deserialize, Default)]
pub struct RunNowBody {
    #[serde(default)]
    pub limit: Option<usize>,
    #[serde(default)]
    pub ignore_window: Option<bool>,
}

async fn api_run_now(
    State(s): State<ApiState>,
    AxumPath(id): AxumPath<String>,
    body: Option<Json<RunNowBody>>,
) -> ApiResult<(StatusCode, Json<Value>)> {
    write_guard(&s)?;
    let b = body.map(|Json(b)| b).unwrap_or_default();
    let run_id =
        s.rt.start_run(
            &id,
            RunOptions {
                manual: true,
                ignore_window: b.ignore_window.unwrap_or(true),
                limit: b.limit,
            },
        )
        .map_err(err)?;
    Ok((StatusCode::ACCEPTED, Json(json!({ "run_id": run_id }))))
}

async fn api_stop_one(
    State(s): State<ApiState>,
    AxumPath(id): AxumPath<String>,
) -> ApiResult<StatusCode> {
    write_guard(&s)?;
    s.rt.stop(&id);
    Ok(StatusCode::NO_CONTENT)
}

async fn api_stop_all(State(s): State<ApiState>) -> ApiResult<Json<Value>> {
    write_guard(&s)?;
    s.rt.stop_all().map_err(err)?;
    Ok(Json(json!({ "stopped": true })))
}

async fn api_resume_all(State(s): State<ApiState>) -> ApiResult<Json<Value>> {
    write_guard(&s)?;
    s.rt.resume_all().map_err(err)?;
    Ok(Json(json!({ "stopped": false })))
}
