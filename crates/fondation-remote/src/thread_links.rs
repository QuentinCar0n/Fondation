//! Thread links over HTTP (T3 parity, `thread.pull-request-link.sync`): the pull requests and issues
//! linked to threads, so a client can draw the PR chip on thread rows (T3 mobile thread list) without
//! asking the forge. The MCP tools `link_pull_request` / `unlink_pull_request` write the same table.

use std::sync::Arc;

use axum::extract::{Path as AxumPath, Query, State};
use axum::http::StatusCode;
use axum::routing::{get, post};
use axum::{Json, Router};
use serde::{Deserialize, Serialize};

use crate::{now_ms, FondationRuntime};

pub fn thread_links_router() -> Router<Arc<FondationRuntime>> {
    Router::new()
        .route("/api/thread-links", get(api_list_links))
        .route("/api/threads/{thread_id}/links", post(api_link).delete(api_unlink))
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
    let rows = rt.store.list_all_external_links(kind).map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?;
    Ok(Json(
        rows.into_iter()
            .map(|(thread_id, url)| ThreadLink { number: link_number(&url), thread_id, kind: kind.into(), url })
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
    rt.store
        .unlink_external(&thread_id, kind, body.url.trim())
        .map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?;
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
