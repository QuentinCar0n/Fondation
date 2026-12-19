//! Pull request Code tab extras (T3 parity: "Diff scope" = All commits / one commit).
//!
//! `GET /api/activity/projects/{pid}/commits/{sha}/diff` returns the diff of one commit of the
//! pull request, read through the forge CLI (`gh api` with the diff media type), so it also works
//! when the commit is not in the local clone. Read only.
//!
//! `GET /api/activity/projects/{pid}/prs/{n}/comment-meta` adds what the PR detail does not carry:
//! the viewer's login, each comment's REST id (for "Edit comment") and whether it is minimized
//! (T3 "Resolved or dismissed" filter). `POST .../comments/{id}/edit` edits a comment through
//! `gh api -X PATCH`, and only with `confirmed: true`.

use std::collections::BTreeMap;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use axum::extract::{Path, State};
use axum::http::StatusCode;
use axum::routing::{get, post};
use axum::{Json, Router};
use fondation_git::parse_unified_diff;
use fondation_protocol::DiffFile;
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::FondationRuntime;

type ApiError = (StatusCode, String);

/// A commit id is 7 to 40 hexadecimal characters; anything else is refused before `gh` runs.
pub fn valid_sha(sha: &str) -> bool {
    (7..=40).contains(&sha.len()) && sha.chars().all(|c| c.is_ascii_hexdigit())
}

/// Arguments of the read-only `gh api` call for one commit's diff.
pub fn commit_diff_args(sha: &str) -> Vec<String> {
    vec![
        "api".into(),
        "-H".into(),
        "Accept: application/vnd.github.diff".into(),
        format!("repos/{{owner}}/{{repo}}/commits/{sha}"),
    ]
}

async fn api_commit_diff(
    State(rt): State<Arc<FondationRuntime>>,
    Path((pid, sha)): Path<(String, String)>,
) -> Result<Json<Vec<DiffFile>>, ApiError> {
    if !valid_sha(&sha) {
        return Err((StatusCode::BAD_REQUEST, "Not a commit id.".into()));
    }
    let root: PathBuf = rt
        .resolve_project_root(&pid)
        .filter(|p| p.is_dir())
        .ok_or_else(|| (StatusCode::NOT_FOUND, format!("unknown project: {pid}")))?;
    let gh = crate::activity::find_binary("gh").ok_or_else(|| {
        (
            StatusCode::FAILED_DEPENDENCY,
            "GitHub CLI (gh) not found on this machine".to_string(),
        )
    })?;
    let args = commit_diff_args(&sha);
    let job = tokio::task::spawn_blocking(move || fondation_git::forge::run_gh(&gh, &root, &args));
    let raw = tokio::time::timeout(Duration::from_secs(60), job)
        .await
        .map_err(|_| (StatusCode::GATEWAY_TIMEOUT, "gh timed out".to_string()))?
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .map_err(|e| (StatusCode::BAD_GATEWAY, e.to_string()))?;
    Ok(Json(parse_unified_diff(&raw)))
}

/// REST id of a comment, read from its URL (`...#issuecomment-123`).
pub fn comment_rest_id(url: &str) -> Option<u64> {
    let tail = url.rsplit_once("issuecomment-")?.1;
    let digits: String = tail.chars().take_while(|c| c.is_ascii_digit()).collect();
    digits.parse().ok()
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct CommentMeta {
    pub url: String,
    pub comment_id: Option<u64>,
    pub author: String,
    pub created_at: String,
    /// Minimized on the host (resolved, outdated, duplicate...).
    pub minimized: bool,
    pub reason: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct PrCommentMeta {
    pub viewer: Option<String>,
    pub comments: Vec<CommentMeta>,
    /// Reactions on the pull request description, by T3 name (`thumbs-up`, `heart`...).
    #[serde(default)]
    pub reactions: BTreeMap<String, u64>,
}

/// T3 reaction name of a GitHub GraphQL `ReactionContent` (`THUMBS_UP` -> `thumbs-up`).
pub fn reaction_name(content: &str) -> Option<&'static str> {
    Some(match content {
        "THUMBS_UP" => "thumbs-up",
        "THUMBS_DOWN" => "thumbs-down",
        "LAUGH" => "laugh",
        "HOORAY" => "hooray",
        "CONFUSED" => "confused",
        "HEART" => "heart",
        "ROCKET" => "rocket",
        "EYES" => "eyes",
        _ => return None,
    })
}

/// Counts of `gh pr view --json reactionGroups`, without the empty groups.
fn parse_reaction_groups(v: &Value) -> BTreeMap<String, u64> {
    let mut out = BTreeMap::new();
    for g in v
        .get("reactionGroups")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
    {
        let name = g
            .get("content")
            .and_then(Value::as_str)
            .and_then(reaction_name);
        let count = g
            .pointer("/users/totalCount")
            .and_then(Value::as_u64)
            .unwrap_or(0);
        if let (Some(name), true) = (name, count > 0) {
            out.insert(name.to_string(), count);
        }
    }
    out
}

pub fn parse_comment_meta(v: &Value, viewer: Option<String>) -> PrCommentMeta {
    let comments = v
        .get("comments")
        .and_then(Value::as_array)
        .map(|a| {
            a.iter()
                .map(|c| {
                    let url = c
                        .get("url")
                        .and_then(Value::as_str)
                        .unwrap_or_default()
                        .to_string();
                    CommentMeta {
                        comment_id: comment_rest_id(&url),
                        url,
                        author: c
                            .pointer("/author/login")
                            .and_then(Value::as_str)
                            .unwrap_or_default()
                            .to_string(),
                        created_at: c
                            .get("createdAt")
                            .and_then(Value::as_str)
                            .unwrap_or_default()
                            .to_string(),
                        minimized: c
                            .get("isMinimized")
                            .and_then(Value::as_bool)
                            .unwrap_or(false),
                        reason: c
                            .get("minimizedReason")
                            .and_then(Value::as_str)
                            .map(str::to_string),
                    }
                })
                .collect()
        })
        .unwrap_or_default();
    PrCommentMeta {
        viewer,
        comments,
        reactions: parse_reaction_groups(v),
    }
}

async fn gh_blocking(
    rt: &FondationRuntime,
    pid: &str,
    args: Vec<String>,
) -> Result<String, ApiError> {
    let root: PathBuf = rt
        .resolve_project_root(pid)
        .filter(|p| p.is_dir())
        .ok_or_else(|| (StatusCode::NOT_FOUND, format!("unknown project: {pid}")))?;
    let gh = crate::activity::find_binary("gh").ok_or_else(|| {
        (
            StatusCode::FAILED_DEPENDENCY,
            "GitHub CLI (gh) not found on this machine".to_string(),
        )
    })?;
    let job = tokio::task::spawn_blocking(move || fondation_git::forge::run_gh(&gh, &root, &args));
    tokio::time::timeout(Duration::from_secs(60), job)
        .await
        .map_err(|_| (StatusCode::GATEWAY_TIMEOUT, "gh timed out".to_string()))?
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .map_err(|e| (StatusCode::BAD_GATEWAY, e.to_string()))
}

async fn api_comment_meta(
    State(rt): State<Arc<FondationRuntime>>,
    Path((pid, number)): Path<(String, u64)>,
) -> Result<Json<PrCommentMeta>, ApiError> {
    let raw = gh_blocking(
        &rt,
        &pid,
        vec![
            "pr".into(),
            "view".into(),
            number.to_string(),
            "--json".into(),
            "comments,reactionGroups".into(),
        ],
    )
    .await?;
    let v: Value =
        serde_json::from_str(&raw).map_err(|e| (StatusCode::BAD_GATEWAY, e.to_string()))?;
    let viewer = gh_blocking(&rt, &pid, vec!["api".into(), "user".into()])
        .await
        .ok()
        .and_then(|u| serde_json::from_str::<Value>(&u).ok())
        .and_then(|u| u.get("login").and_then(Value::as_str).map(str::to_string));
    Ok(Json(parse_comment_meta(&v, viewer)))
}

#[derive(Deserialize)]
struct EditBody {
    body: String,
    #[serde(default)]
    confirmed: bool,
}

/// Arguments of `gh api -X PATCH` that edits one issue / PR conversation comment.
pub fn edit_comment_args(id: u64, body: &str) -> Vec<String> {
    vec![
        "api".into(),
        "-X".into(),
        "PATCH".into(),
        format!("repos/{{owner}}/{{repo}}/issues/comments/{id}"),
        "-f".into(),
        format!("body={body}"),
    ]
}

async fn api_edit_comment(
    State(rt): State<Arc<FondationRuntime>>,
    Path((pid, id)): Path<(String, u64)>,
    Json(b): Json<EditBody>,
) -> Result<Json<Value>, ApiError> {
    if !b.confirmed {
        return Err((
            StatusCode::PRECONDITION_REQUIRED,
            "Editing a comment needs confirmed: true.".into(),
        ));
    }
    if b.body.trim().is_empty() {
        return Err((StatusCode::BAD_REQUEST, "The comment is empty.".into()));
    }
    gh_blocking(&rt, &pid, edit_comment_args(id, &b.body)).await?;
    Ok(Json(serde_json::json!({ "ok": true })))
}

/// T3 reaction ids (`thumbs-up`...) to the host's REST reaction content (`+1`...).
pub fn reaction_content(t3: &str) -> Option<&'static str> {
    Some(match t3 {
        "thumbs-up" => "+1",
        "thumbs-down" => "-1",
        "laugh" => "laugh",
        "hooray" => "hooray",
        "confused" => "confused",
        "heart" => "heart",
        "rocket" => "rocket",
        "eyes" => "eyes",
        _ => return None,
    })
}

#[derive(Deserialize)]
struct ReactBody {
    reaction: String,
    #[serde(default)]
    confirmed: bool,
}

/// "Add a reaction" on a conversation comment (`gh api -X POST .../reactions`), only with `confirmed: true`.
async fn api_react(
    State(rt): State<Arc<FondationRuntime>>,
    Path((pid, id)): Path<(String, u64)>,
    Json(b): Json<ReactBody>,
) -> Result<Json<Value>, ApiError> {
    if !b.confirmed {
        return Err((
            StatusCode::PRECONDITION_REQUIRED,
            "Reacting needs confirmed: true.".into(),
        ));
    }
    let content = reaction_content(&b.reaction)
        .ok_or((StatusCode::BAD_REQUEST, "Unknown reaction.".to_string()))?;
    let args = vec![
        "api".into(),
        "-X".into(),
        "POST".into(),
        format!("repos/{{owner}}/{{repo}}/issues/comments/{id}/reactions"),
        "-f".into(),
        format!("content={content}"),
    ];
    gh_blocking(&rt, &pid, args).await?;
    Ok(Json(serde_json::json!({ "ok": true })))
}

/// "Add a reaction" on the pull request description itself (`.../issues/{number}/reactions`),
/// only with `confirmed: true`. Never on a comment of the conversation.
pub fn pr_reaction_args(number: u64, content: &str) -> Vec<String> {
    vec![
        "api".into(),
        "-X".into(),
        "POST".into(),
        format!("repos/{{owner}}/{{repo}}/issues/{number}/reactions"),
        "-f".into(),
        format!("content={content}"),
    ]
}

async fn api_react_pr(
    State(rt): State<Arc<FondationRuntime>>,
    Path((pid, number)): Path<(String, u64)>,
    Json(b): Json<ReactBody>,
) -> Result<Json<Value>, ApiError> {
    if !b.confirmed {
        return Err((
            StatusCode::PRECONDITION_REQUIRED,
            "Reacting needs confirmed: true.".into(),
        ));
    }
    let content = reaction_content(&b.reaction)
        .ok_or((StatusCode::BAD_REQUEST, "Unknown reaction.".to_string()))?;
    gh_blocking(&rt, &pid, pr_reaction_args(number, content)).await?;
    Ok(Json(serde_json::json!({ "ok": true })))
}

// ── Review threads (T3 diff annotations: Reply, Resolve / Unresolve, Edit, Load more comments) ──

const REVIEW_THREADS_QUERY: &str = "query($owner:String!,$name:String!,$number:Int!,$comments:Int!){repository(owner:$owner,name:$name){pullRequest(number:$number){reviewThreads(first:100){nodes{id isResolved isOutdated path line originalLine diffSide comments(first:$comments){totalCount nodes{id databaseId author{login} body createdAt url}}}}}}}";

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ReviewComment {
    pub id: String,
    pub database_id: Option<u64>,
    pub author: String,
    pub body: String,
    pub created_at: String,
    pub url: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ReviewThread {
    pub id: String,
    pub resolved: bool,
    pub outdated: bool,
    pub path: String,
    pub line: Option<u64>,
    pub side: String,
    pub total_comments: u64,
    pub comments: Vec<ReviewComment>,
}

/// Read-only `gh api graphql` call listing the pull request's review threads.
pub fn review_threads_args(number: u64, comments: u64) -> Vec<String> {
    vec![
        "api".into(),
        "graphql".into(),
        "-F".into(),
        "owner={owner}".into(),
        "-F".into(),
        "name={repo}".into(),
        "-F".into(),
        format!("number={number}"),
        "-F".into(),
        format!("comments={comments}"),
        "-f".into(),
        format!("query={REVIEW_THREADS_QUERY}"),
    ]
}

pub fn parse_review_threads(v: &Value) -> Vec<ReviewThread> {
    let nodes = v
        .pointer("/data/repository/pullRequest/reviewThreads/nodes")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    nodes
        .iter()
        .map(|t| {
            let s = |k: &str| {
                t.get(k)
                    .and_then(Value::as_str)
                    .unwrap_or_default()
                    .to_string()
            };
            let comments: Vec<ReviewComment> = t
                .pointer("/comments/nodes")
                .and_then(Value::as_array)
                .map(|a| {
                    a.iter()
                        .map(|c| {
                            let cs = |k: &str| {
                                c.get(k)
                                    .and_then(Value::as_str)
                                    .unwrap_or_default()
                                    .to_string()
                            };
                            ReviewComment {
                                id: cs("id"),
                                database_id: c.get("databaseId").and_then(Value::as_u64),
                                author: c
                                    .pointer("/author/login")
                                    .and_then(Value::as_str)
                                    .unwrap_or("ghost")
                                    .to_string(),
                                body: cs("body"),
                                created_at: cs("createdAt"),
                                url: cs("url"),
                            }
                        })
                        .collect()
                })
                .unwrap_or_default();
            ReviewThread {
                id: s("id"),
                resolved: t
                    .get("isResolved")
                    .and_then(Value::as_bool)
                    .unwrap_or(false),
                outdated: t
                    .get("isOutdated")
                    .and_then(Value::as_bool)
                    .unwrap_or(false),
                path: s("path"),
                line: t
                    .get("line")
                    .and_then(Value::as_u64)
                    .or_else(|| t.get("originalLine").and_then(Value::as_u64)),
                side: s("diffSide"),
                total_comments: t
                    .pointer("/comments/totalCount")
                    .and_then(Value::as_u64)
                    .unwrap_or(comments.len() as u64),
                comments,
            }
        })
        .collect()
}

#[derive(Deserialize)]
struct ThreadsQuery {
    #[serde(default)]
    comments: Option<u64>,
}

async fn api_review_threads(
    State(rt): State<Arc<FondationRuntime>>,
    Path((pid, number)): Path<(String, u64)>,
    axum::extract::Query(q): axum::extract::Query<ThreadsQuery>,
) -> Result<Json<Vec<ReviewThread>>, ApiError> {
    let n = q.comments.unwrap_or(20).clamp(1, 100);
    let raw = gh_blocking(&rt, &pid, review_threads_args(number, n)).await?;
    let v: Value =
        serde_json::from_str(&raw).map_err(|e| (StatusCode::BAD_GATEWAY, e.to_string()))?;
    Ok(Json(parse_review_threads(&v)))
}

/// A GraphQL node id (`PRRT_kwDO...`): letters, digits, `_`, `-`, `=`.
pub fn valid_node_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 128
        && id
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '-' | '='))
}

/// `gh api graphql` mutation for one thread action: reply, resolve or unresolve.
pub fn thread_action_args(thread: &str, action: &str, body: &str) -> Option<Vec<String>> {
    let mutation = match action {
        "reply" => {
            "mutation($id:ID!,$body:String!){addPullRequestReviewThreadReply(input:{pullRequestReviewThreadId:$id,body:$body}){comment{id}}}"
        }
        "resolve" => {
            "mutation($id:ID!){resolveReviewThread(input:{threadId:$id}){thread{isResolved}}}"
        }
        "unresolve" => {
            "mutation($id:ID!){unresolveReviewThread(input:{threadId:$id}){thread{isResolved}}}"
        }
        _ => return None,
    };
    let mut a: Vec<String> = vec![
        "api".into(),
        "graphql".into(),
        "-f".into(),
        format!("id={thread}"),
    ];
    if action == "reply" {
        a.push("-f".into());
        a.push(format!("body={body}"));
    }
    a.push("-f".into());
    a.push(format!("query={mutation}"));
    Some(a)
}

#[derive(Deserialize)]
struct ThreadActionBody {
    action: String,
    #[serde(default)]
    body: String,
    #[serde(default)]
    confirmed: bool,
}

async fn api_thread_action(
    State(rt): State<Arc<FondationRuntime>>,
    Path((pid, thread)): Path<(String, String)>,
    Json(b): Json<ThreadActionBody>,
) -> Result<Json<Value>, ApiError> {
    if !b.confirmed {
        return Err((
            StatusCode::PRECONDITION_REQUIRED,
            "This action needs confirmed: true.".into(),
        ));
    }
    if !valid_node_id(&thread) {
        return Err((StatusCode::BAD_REQUEST, "Not a review thread id.".into()));
    }
    if b.action == "reply" && b.body.trim().is_empty() {
        return Err((StatusCode::BAD_REQUEST, "The reply is empty.".into()));
    }
    let args = thread_action_args(&thread, &b.action, &b.body)
        .ok_or((StatusCode::BAD_REQUEST, "Unknown action.".to_string()))?;
    gh_blocking(&rt, &pid, args).await?;
    Ok(Json(serde_json::json!({ "ok": true })))
}

/// Edit one diff (review) comment through `gh api -X PATCH .../pulls/comments/{id}`.
pub fn edit_review_comment_args(id: u64, body: &str) -> Vec<String> {
    vec![
        "api".into(),
        "-X".into(),
        "PATCH".into(),
        format!("repos/{{owner}}/{{repo}}/pulls/comments/{id}"),
        "-f".into(),
        format!("body={body}"),
    ]
}

async fn api_edit_review_comment(
    State(rt): State<Arc<FondationRuntime>>,
    Path((pid, id)): Path<(String, u64)>,
    Json(b): Json<EditBody>,
) -> Result<Json<Value>, ApiError> {
    if !b.confirmed {
        return Err((
            StatusCode::PRECONDITION_REQUIRED,
            "Editing a comment needs confirmed: true.".into(),
        ));
    }
    if b.body.trim().is_empty() {
        return Err((StatusCode::BAD_REQUEST, "The comment is empty.".into()));
    }
    gh_blocking(&rt, &pid, edit_review_comment_args(id, &b.body)).await?;
    Ok(Json(serde_json::json!({ "ok": true })))
}

pub fn pr_code_router(rt: Arc<FondationRuntime>) -> Router {
    Router::new()
        .route(
            "/api/activity/projects/{pid}/commits/{sha}/diff",
            get(api_commit_diff),
        )
        .route(
            "/api/activity/projects/{pid}/prs/{number}/comment-meta",
            get(api_comment_meta),
        )
        .route(
            "/api/activity/projects/{pid}/comments/{id}/edit",
            post(api_edit_comment),
        )
        .route(
            "/api/activity/projects/{pid}/comments/{id}/reactions",
            post(api_react),
        )
        .route(
            "/api/activity/projects/{pid}/prs/{number}/reactions",
            post(api_react_pr),
        )
        .route(
            "/api/activity/projects/{pid}/prs/{number}/review-threads",
            get(api_review_threads),
        )
        .route(
            "/api/activity/projects/{pid}/review-threads/{thread}/action",
            post(api_thread_action),
        )
        .route(
            "/api/activity/projects/{pid}/review-comments/{id}/edit",
            post(api_edit_review_comment),
        )
        .with_state(rt)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn commit_diff_refuses_non_sha_and_reads_only() {
        assert!(valid_sha("a1b2c3d4e5f6"));
        assert!(valid_sha(&"f".repeat(40)));
        assert!(!valid_sha("a1b2c3"));
        assert!(!valid_sha("main"));
        assert!(!valid_sha("a1b2c3d;rm"));
        let a = commit_diff_args("0f9e8d7c6b5a");
        assert_eq!(a[0], "api");
        assert!(a.iter().all(|x| x != "-X" && x != "--method"));
        assert_eq!(a[3], "repos/{owner}/{repo}/commits/0f9e8d7c6b5a");
    }

    #[test]
    fn comment_meta_reads_rest_id_and_minimized_state() {
        assert_eq!(
            comment_rest_id("https://github.com/o/r/pull/39#issuecomment-1234567"),
            Some(1234567)
        );
        assert_eq!(comment_rest_id("https://forge.local/c/1"), None);
        let v = serde_json::json!({"comments": [
            {"author": {"login": "ana"}, "url": "u#issuecomment-1001", "createdAt": "t1", "isMinimized": false},
            {"author": {"login": "dana"}, "url": "u#issuecomment-1002", "createdAt": "t2", "isMinimized": true, "minimizedReason": "RESOLVED"}
        ]});
        let m = parse_comment_meta(&v, Some("ana".into()));
        assert_eq!(m.viewer.as_deref(), Some("ana"));
        assert_eq!(m.comments[0].comment_id, Some(1001));
        assert!(!m.comments[0].minimized);
        assert!(m.comments[1].minimized);
        assert_eq!(m.comments[1].reason.as_deref(), Some("RESOLVED"));
        let e = edit_comment_args(1001, "new text");
        assert_eq!(
            e[..4],
            [
                "api",
                "-X",
                "PATCH",
                "repos/{owner}/{repo}/issues/comments/1001"
            ]
        );
        assert_eq!(e[5], "body=new text");
        assert_eq!(reaction_content("thumbs-up"), Some("+1"));
        assert_eq!(reaction_content("eyes"), Some("eyes"));
        assert_eq!(reaction_content("+1; rm"), None);
    }

    #[test]
    fn pr_description_reactions_parse_and_target_the_issue() {
        let v = serde_json::json!({"comments": [], "reactionGroups": [
            {"content": "THUMBS_UP", "users": {"totalCount": 3}},
            {"content": "HEART", "users": {"totalCount": 0}},
            {"content": "UNKNOWN", "users": {"totalCount": 2}}
        ]});
        let m = parse_comment_meta(&v, None);
        assert_eq!(m.reactions.get("thumbs-up"), Some(&3));
        assert_eq!(m.reactions.len(), 1);
        let a = pr_reaction_args(39, "+1");
        assert_eq!(
            a[..4],
            [
                "api",
                "-X",
                "POST",
                "repos/{owner}/{repo}/issues/39/reactions"
            ]
        );
        assert_eq!(a[5], "content=+1");
        assert_eq!(
            parse_comment_meta(&serde_json::json!({}), None)
                .reactions
                .len(),
            0
        );
    }
    #[test]
    fn review_threads_parse_and_actions_are_checked() {
        let a = review_threads_args(39, 20);
        assert_eq!(a[..2], ["api", "graphql"]);
        assert!(a.iter().all(|x| !x.starts_with("query=mutation")));
        let v = serde_json::json!({"data": {"repository": {"pullRequest": {"reviewThreads": {"nodes": [
            {"id": "PRRT_1", "isResolved": false, "isOutdated": false, "path": "Sources/Unlock.swift", "line": 12, "diffSide": "RIGHT",
             "comments": {"totalCount": 3, "nodes": [{"id": "PRRC_1", "databaseId": 2001, "author": {"login": "bob"}, "body": "Why?", "createdAt": "t", "url": "u"}]}},
            {"id": "PRRT_2", "isResolved": true, "path": "README.md", "line": null, "originalLine": 4, "diffSide": "LEFT",
             "comments": {"totalCount": 1, "nodes": []}}
        ]}}}}});
        let t = parse_review_threads(&v);
        assert_eq!(t.len(), 2);
        assert_eq!(t[0].total_comments, 3);
        assert_eq!(t[0].comments[0].database_id, Some(2001));
        assert!(t[1].resolved);
        assert_eq!(t[1].line, Some(4));
        assert!(valid_node_id("PRRT_kwDOAbc-12="));
        assert!(!valid_node_id("PRRT 1;rm"));
        let r = thread_action_args("PRRT_1", "reply", "ok").unwrap();
        assert!(r.contains(&"body=ok".to_string()));
        assert!(
            r.last()
                .unwrap()
                .contains("addPullRequestReviewThreadReply")
        );
        assert!(
            thread_action_args("PRRT_1", "resolve", "")
                .unwrap()
                .last()
                .unwrap()
                .contains("resolveReviewThread")
        );
        assert!(
            thread_action_args("PRRT_1", "unresolve", "")
                .unwrap()
                .last()
                .unwrap()
                .contains("unresolveReviewThread")
        );
        assert!(thread_action_args("PRRT_1", "delete", "").is_none());
        assert_eq!(
            edit_review_comment_args(2001, "x")[3],
            "repos/{owner}/{repo}/pulls/comments/2001"
        );
    }
}
