//! Thread links over HTTP (T3 parity, `thread.pull-request-link.sync`): the pull requests and issues
//! linked to threads, so a client can draw the PR chip on thread rows (T3 mobile thread list) without
//! asking the forge. The MCP tools `link_pull_request` / `unlink_pull_request` write the same table.

use std::sync::Arc;

use axum::extract::{Path as AxumPath, Query, State};
use axum::http::StatusCode;
use axum::routing::{get, post};
use axum::{Json, Router};
use serde::{Deserialize, Serialize};

use crate::{FondationRuntime, now_ms};

pub fn thread_links_router() -> Router<Arc<FondationRuntime>> {
    Router::new()
        .route("/api/thread-links", get(api_list_links))
        .route(
            "/api/threads/{thread_id}/links",
            post(api_link).delete(api_unlink),
        )
        .route("/api/threads/{thread_id}/links/watch", post(api_watch))
        .route("/api/threads/{thread_id}/links/watched", get(api_watched))
        .route(
            "/api/threads/{thread_id}/links/dismissed",
            get(api_dismissed),
        )
}

fn dismiss_key(thread_id: &str) -> String {
    format!("pr_dismissed:{thread_id}")
}

/// [threads-B] Pull requests found from the thread's branch that the user dismissed (T3 "Dismiss from thread").
async fn api_dismissed(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
) -> Json<Vec<String>> {
    Json(
        rt.store
            .get_kv(&dismiss_key(&thread_id))
            .ok()
            .flatten()
            .and_then(|v| serde_json::from_value(v).ok())
            .unwrap_or_default(),
    )
}

/// [threads-B] T3 "Watch for changes" / "Stop watching" on a linked pull request (useLinkedPullRequestActions).
pub(crate) fn watch_key(thread_id: &str, url: &str) -> String {
    format!("pr_watch:{thread_id}:{url}")
}

#[derive(Debug, Deserialize)]
struct WatchBody {
    url: String,
    watching: bool,
}

async fn api_watch(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
    Json(body): Json<WatchBody>,
) -> Result<StatusCode, (StatusCode, String)> {
    let url = body.url.trim();
    if url.is_empty() {
        return Err((
            StatusCode::BAD_REQUEST,
            "A pull request URL is required.".into(),
        ));
    }
    let linked = rt
        .store
        .list_all_external_links("pr")
        .unwrap_or_default()
        .into_iter()
        .any(|(t, u)| t == thread_id && u == url);
    let ise = |e: fondation_store::StoreError| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string());
    if linked {
        let key = watch_key(&thread_id, url);
        if body.watching {
            rt.store
                .put_kv(&key, &serde_json::json!(true), now_ms())
                .map_err(ise)?;
        } else {
            rt.store.delete_kv(&key).map_err(ise)?;
        }
    } else {
        // [wave19] T3 also watches a pull request found from the thread's branch (link source "stack").
        let mut list = branch_watched(&rt, &thread_id);
        list.retain(|u| u != url);
        if body.watching {
            list.push(url.to_string());
        }
        rt.store
            .put_kv(
                &branch_watch_key(&thread_id),
                &serde_json::json!(list),
                now_ms(),
            )
            .map_err(ise)?;
    }
    Ok(StatusCode::NO_CONTENT)
}

/// [wave19] Watched pull requests of the thread's branch (not linked by hand).
pub(crate) fn branch_watch_key(thread_id: &str) -> String {
    format!("pr_watch_branch:{thread_id}")
}

pub(crate) fn branch_watched(rt: &FondationRuntime, thread_id: &str) -> Vec<String> {
    rt.store
        .get_kv(&branch_watch_key(thread_id))
        .ok()
        .flatten()
        .and_then(|v| serde_json::from_value(v).ok())
        .unwrap_or_default()
}

/// [wave19] URLs of the branch pull requests the thread watches.
async fn api_watched(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
) -> Json<Vec<String>> {
    Json(branch_watched(&rt, &thread_id))
}

#[derive(Debug, Deserialize)]
struct KindQuery {
    kind: Option<String>,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct ThreadLink {
    pub thread_id: String,
    pub kind: String,
    pub url: String,
    /// Trailing number of ".../pull/42" or ".../issues/7", when the URL has one.
    pub number: Option<u64>,
    /// [threads-B] Watched for changes (T3 `link.watch`).
    #[serde(default)]
    pub watching: bool,
}

#[derive(Debug, Deserialize)]
struct LinkBody {
    kind: Option<String>,
    url: String,
}

/// "https://github.com/o/r/pull/42" -> 42, "#7" -> 7, "12" -> 12.
pub fn link_number(url: &str) -> Option<u64> {
    let s = url.trim().trim_end_matches('/');
    let tail = s.rsplit(['/', '#']).next()?;
    tail.parse().ok()
}

fn normalized_kind(kind: Option<&str>) -> Result<&'static str, StatusCode> {
    match kind.unwrap_or("pr") {
        "pr" | "pull_request" => Ok("pr"),
        "issue" => Ok("issue"),
        _ => Err(StatusCode::BAD_REQUEST),
    }
}

async fn api_list_links(
    State(rt): State<Arc<FondationRuntime>>,
    Query(q): Query<KindQuery>,
) -> Result<Json<Vec<ThreadLink>>, StatusCode> {
    let kind = normalized_kind(q.kind.as_deref())?;
    let rows = rt
        .store
        .list_all_external_links(kind)
        .map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?;
    Ok(Json(
        rows.into_iter()
            .map(|(thread_id, url)| ThreadLink {
                number: link_number(&url),
                watching: rt
                    .store
                    .get_kv(&watch_key(&thread_id, &url))
                    .ok()
                    .flatten()
                    .is_some(),
                thread_id,
                kind: kind.into(),
                url,
            })
            .collect(),
    ))
}

async fn api_link(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
    Json(body): Json<LinkBody>,
) -> Result<StatusCode, StatusCode> {
    let kind = normalized_kind(body.kind.as_deref())?;
    if body.url.trim().is_empty() {
        return Err(StatusCode::BAD_REQUEST);
    }
    rt.store
        .link_external(&thread_id, kind, body.url.trim(), now_ms())
        .map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?;
    Ok(StatusCode::NO_CONTENT)
}

async fn api_unlink(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
    Json(body): Json<LinkBody>,
) -> Result<StatusCode, StatusCode> {
    let kind = normalized_kind(body.kind.as_deref())?;
    let url = body.url.trim();
    let linked = rt
        .store
        .list_all_external_links(kind)
        .unwrap_or_default()
        .into_iter()
        .any(|(t, u)| t == thread_id && u == url);
    if linked {
        rt.store
            .unlink_external(&thread_id, kind, url)
            .map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?;
        let _ = rt.store.delete_kv(&watch_key(&thread_id, url));
    } else if kind == "pr" {
        // Not linked by hand: a pull request of the thread's branch, dismissed from this thread.
        let mut list: Vec<String> = rt
            .store
            .get_kv(&dismiss_key(&thread_id))
            .ok()
            .flatten()
            .and_then(|v| serde_json::from_value(v).ok())
            .unwrap_or_default();
        if !list.iter().any(|u| u == url) {
            list.push(url.to_string());
        }
        rt.store
            .put_kv(&dismiss_key(&thread_id), &serde_json::json!(list), now_ms())
            .map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?;
    }
    Ok(StatusCode::NO_CONTENT)
}

#[cfg(test)]
mod tests {
    use super::link_number;

    #[test]
    fn link_number_reads_pr_and_issue_urls() {
        assert_eq!(link_number("https://github.com/o/r/pull/42"), Some(42));
        assert_eq!(link_number("https://github.com/o/r/issues/7/"), Some(7));
        assert_eq!(link_number("#12"), Some(12));
        assert_eq!(link_number("https://github.com/o/r"), None);
    }
}
