//! Proactive routes (SPEC 13.6), merged into `bots_router`.

use axum::Json;
use axum::Router;
use axum::body::Bytes;
use axum::extract::{DefaultBodyLimit, Path as AxPath, State};
use axum::http::{HeaderMap, StatusCode, header};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use serde::Deserialize;
use serde_json::{Value, json};

use super::loops::{self, LoopAction, LoopError};
use super::suggestions::{self, SuggestionStatus};
use super::{ProactiveSettings, ProactiveState, save_settings, save_state, settings, state};
use crate::BotsRuntime;
use crate::api::{
    ApiResult, MEMORY_MAX_BYTES, api_err, bad, internal, load_bot, memory_etag, not_found,
    read_memory, write_bot_file,
};
use crate::coded::Coded;

/// Serialises "read MEMORY.md, compare, write" of the accept route (one daemon writes).
static MEMORY_WRITE: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

fn now(rt: &BotsRuntime) -> i64 {
    rt.supervisor.now_ms()
}

async fn get_settings(
    State(rt): State<BotsRuntime>,
    Coded(AxPath(id)): Coded<AxPath<String>>,
) -> ApiResult<Json<ProactiveSettings>> {
    load_bot(&rt, &id)?;
    Ok(Json(settings(&rt.store, &id)))
}

/// Replaces the settings. Turning proactive on restarts the heartbeat count.
async fn put_settings(
    State(rt): State<BotsRuntime>,
    Coded(AxPath(id)): Coded<AxPath<String>>,
    Coded(Json(mut s)): Coded<Json<ProactiveSettings>>,
) -> ApiResult<Json<ProactiveSettings>> {
    load_bot(&rt, &id)?;
    s.validate().map_err(bad)?;
    let before = settings(&rt.store, &id);
    let t = now(&rt);
    save_settings(&rt.store, &id, &s, t).map_err(|e| internal("bot_proactive_save_failed", e))?;
    if s.enabled && !before.enabled {
        let st = ProactiveState {
            last_heartbeat_at: Some(t),
            ..state(&rt.store, &id)
        };
        save_state(&rt.store, &id, &st, t);
    }
    tracing::info!(bot_id = %id, enabled = s.enabled, "bot_proactive_settings_saved");
    Ok(Json(s))
}

async fn get_today(
    State(rt): State<BotsRuntime>,
    Coded(AxPath(id)): Coded<AxPath<String>>,
) -> ApiResult<Json<super::today::TodayFeed>> {
    let bot = load_bot(&rt, &id)?;
    let t = now(&rt);
    let feed = tokio::task::spawn_blocking(move || super::today::feed(&rt, &bot, t))
        .await
        .map_err(|e| internal("bot_proactive_today_failed", e))?;
    Ok(Json(feed))
}

async fn list_loops(
    State(rt): State<BotsRuntime>,
    Coded(AxPath(id)): Coded<AxPath<String>>,
) -> ApiResult<Json<Value>> {
    load_bot(&rt, &id)?;
    Ok(Json(
        json!({ "loops": loops::list(&rt.paths, &id, now(&rt)) }),
    ))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct NewLoop {
    title: String,
    #[serde(default)]
    due_at: Option<i64>,
}

async fn add_loop(
    State(rt): State<BotsRuntime>,
    Coded(AxPath(id)): Coded<AxPath<String>>,
    Coded(Json(n)): Coded<Json<NewLoop>>,
) -> ApiResult<(StatusCode, Json<loops::OpenLoop>)> {
    load_bot(&rt, &id)?;
    let l = loops::add(
        &rt.paths,
        &id,
        &n.title,
        n.due_at,
        Some("app".into()),
        now(&rt),
    )
    .map_err(bad)?;
    Ok((StatusCode::CREATED, Json(l)))
}

async fn loop_action(
    State(rt): State<BotsRuntime>,
    Coded(AxPath((id, loop_id, action))): Coded<AxPath<(String, String, String)>>,
    body: Bytes,
) -> ApiResult<Response> {
    load_bot(&rt, &id)?;
    let t = now(&rt);
    let args: Value = if body.is_empty() {
        json!({})
    } else {
        serde_json::from_slice(&body).map_err(|_| bad("Body must be JSON"))?
    };
    let action = match action.as_str() {
        "done" => LoopAction::Done,
        "reopen" => LoopAction::Reopen,
        "delete" => LoopAction::Delete,
        "snooze" => LoopAction::Snooze(match args.get("until") {
            Some(v) => loops::parse_time(v).ok_or_else(|| bad("until must be a time"))?,
            None => loops::default_snooze(t),
        }),
        _ => return Err(not_found()),
    };
    match loops::act(&rt.paths, &id, &loop_id, action, t) {
        Ok(Some(l)) => Ok(Json(l).into_response()),
        Ok(None) => Ok(StatusCode::NO_CONTENT.into_response()),
        Err(LoopError::NotFound) => Err(not_found()),
        Err(LoopError::Invalid(m)) => Err(bad(m)),
        Err(LoopError::Io(m)) => Err(internal("bot_proactive_loop_failed", m)),
    }
}

/// Appends the suggestion to MEMORY.md, only while the file still matches `If-Match` when the
/// client sends it (409 otherwise, nothing written), and marks it accepted. Answers the new
/// `ETag` of MEMORY.md.
async fn accept_suggestion(
    State(rt): State<BotsRuntime>,
    Coded(AxPath((id, sid))): Coded<AxPath<(String, String)>>,
    headers: HeaderMap,
) -> ApiResult<Response> {
    load_bot(&rt, &id)?;
    let sug = suggestions::get(&rt.paths, &id, &sid).ok_or_else(not_found)?;
    if sug.status != SuggestionStatus::Pending {
        return Err(api_err(
            StatusCode::CONFLICT,
            "This suggestion was already answered",
        ));
    }
    let _g = MEMORY_WRITE.lock().await;
    let current = read_memory(&rt, &id).await?;
    if let Some(expected) = headers.get(header::IF_MATCH) {
        let expected = expected.to_str().unwrap_or_default().trim();
        if expected != memory_etag(current.as_bytes()) {
            return Err(api_err(
                StatusCode::CONFLICT,
                "MEMORY.md changed since you opened it",
            ));
        }
    }
    let next = suggestions::appended(&current, &sug.text);
    if next.len() > MEMORY_MAX_BYTES {
        return Err(api_err(
            StatusCode::PAYLOAD_TOO_LARGE,
            "Memory is too large",
        ));
    }
    let etag = memory_etag(next.as_bytes());
    write_bot_file(&rt, &id, rt.paths.memory(&id), next.into_bytes()).await?;
    suggestions::answer(&rt.paths, &id, &sid, SuggestionStatus::Accepted, now(&rt))
        .map_err(|e| internal("bot_proactive_suggestion_failed", e))?;
    tracing::info!(bot_id = %id, "bot_memory_suggestion_accepted");
    Ok((
        [(header::ETAG, etag.clone())],
        Json(json!({ "etag": etag })),
    )
        .into_response())
}

async fn dismiss_suggestion(
    State(rt): State<BotsRuntime>,
    Coded(AxPath((id, sid))): Coded<AxPath<(String, String)>>,
) -> ApiResult<StatusCode> {
    load_bot(&rt, &id)?;
    match suggestions::answer(&rt.paths, &id, &sid, SuggestionStatus::Dismissed, now(&rt)) {
        Ok(true) => Ok(StatusCode::NO_CONTENT),
        Ok(false) => Err(not_found()),
        Err(e) => Err(internal("bot_proactive_suggestion_failed", e)),
    }
}

async fn read_user_md(rt: &BotsRuntime, id: &str) -> ApiResult<String> {
    match tokio::fs::read_to_string(super::user_md_path(&rt.paths, id)).await {
        Ok(t) => Ok(t),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(String::new()),
        Err(e) => Err(internal("bot_user_md_read_failed", e)),
    }
}

async fn get_user_md(
    State(rt): State<BotsRuntime>,
    Coded(AxPath(id)): Coded<AxPath<String>>,
) -> ApiResult<Response> {
    load_bot(&rt, &id)?;
    let text = read_user_md(&rt, &id).await?;
    Ok((
        [
            (
                header::CONTENT_TYPE,
                "text/markdown; charset=utf-8".to_string(),
            ),
            (header::ETAG, memory_etag(text.as_bytes())),
        ],
        text,
    )
        .into_response())
}

/// Writes USER.md under the rules of `PUT /memory` (If-Match, size, UTF-8).
async fn put_user_md(
    State(rt): State<BotsRuntime>,
    Coded(AxPath(id)): Coded<AxPath<String>>,
    headers: HeaderMap,
    Coded(body): Coded<Bytes>,
) -> ApiResult<StatusCode> {
    load_bot(&rt, &id)?;
    if body.len() > MEMORY_MAX_BYTES {
        return Err(api_err(
            StatusCode::PAYLOAD_TOO_LARGE,
            "USER.md is too large",
        ));
    }
    if std::str::from_utf8(&body).is_err() {
        return Err(bad("USER.md must be UTF-8 text"));
    }
    if let Some(expected) = headers.get(header::IF_MATCH) {
        let current = read_user_md(&rt, &id).await?;
        let expected = expected.to_str().unwrap_or_default().trim();
        if expected != memory_etag(current.as_bytes()) {
            return Err(api_err(
                StatusCode::CONFLICT,
                "USER.md changed since you opened it",
            ));
        }
    }
    write_bot_file(&rt, &id, super::user_md_path(&rt.paths, &id), body.to_vec()).await?;
    Ok(StatusCode::NO_CONTENT)
}

/// `GET /api/bots/local-data/status`: can the bots read Mail, the calendars and reminders on
/// this Mac (SPEC 13.9).
async fn local_data_status(State(rt): State<BotsRuntime>) -> Json<Value> {
    Json(crate::local_data::status(&rt).await)
}

/// `POST /api/bots/local-data/request-access`: shows the Calendars and Reminders prompts on the
/// Mac (once each), then the status.
async fn local_data_request_access(State(rt): State<BotsRuntime>) -> Json<Value> {
    Json(crate::local_data::request_access(&rt).await)
}

pub fn routes() -> Router<BotsRuntime> {
    Router::new()
        .route("/api/bots/local-data/status", get(local_data_status))
        .route(
            "/api/bots/local-data/request-access",
            post(local_data_request_access),
        )
        .route(
            "/api/bots/{id}/proactive",
            get(get_settings).put(put_settings),
        )
        .route("/api/bots/{id}/today", get(get_today))
        .route("/api/bots/{id}/loops", get(list_loops).post(add_loop))
        .route("/api/bots/{id}/loops/{loop_id}/{action}", post(loop_action))
        .route(
            "/api/bots/{id}/memory/suggestions/{sid}/accept",
            post(accept_suggestion),
        )
        .route(
            "/api/bots/{id}/memory/suggestions/{sid}/dismiss",
            post(dismiss_suggestion),
        )
        .route(
            "/api/bots/{id}/memory/user",
            get(get_user_md)
                .put(put_user_md)
                .layer(DefaultBodyLimit::max(MEMORY_MAX_BYTES)),
        )
}
