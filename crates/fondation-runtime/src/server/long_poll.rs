//! Long polling for the small lists the apps watch: daemon browser tabs (`GET /api/preview`),
//! device approval requests (`GET /api/pair/requests`) and browser interventions
//! (`GET /api/preview-stream/interventions`).
//!
//! The apps used to poll these every 1.5 to 4 s, about 75 requests a minute from an idle window,
//! each one a JSON decode and a write to the URL cache on disk. T3 pushes the same data over its
//! WebSocket and does no work at rest. Here a client sends the `ETag` of the list it holds in
//! `If-None-Match` and `?wait=<seconds>`: the daemon answers at once when the list differs, else
//! holds the request and checks again in memory every 200 ms, answering as soon as it changes or
//! with `304 Not Modified` at the deadline (at most 30 s). An idle window now makes about 2
//! requests a minute per list, and a change still reaches it within 200 ms.
//!
//! Without `wait` the route behaves as before (one `200` with the list), plus the `ETag`, so an
//! older app keeps working. Every answer is `Cache-Control: no-store`.
//!
//! [`no_store_by_default`] gives every other API answer `Cache-Control: no-store` unless the
//! route set its own: the apps' URL cache wrote each polled JSON answer to disk for nothing (the
//! data is live and the daemon is one hop away).

use std::hash::{DefaultHasher, Hash, Hasher};
use std::time::Duration;

use axum::extract::Request;
use axum::http::{HeaderMap, HeaderValue, StatusCode, header};
use axum::middleware::Next;
use axum::response::{IntoResponse, Response};
use serde::{Deserialize, Serialize};
use tokio::time::Instant;

/// Longest a request is held, so a client's timeout and proxies stay well clear.
pub const MAX_WAIT: Duration = Duration::from_secs(30);
/// How often a held request looks at the list again.
const RECHECK: Duration = Duration::from_millis(200);

#[derive(Debug, Default, Deserialize)]
pub struct WaitQuery {
    /// Seconds to hold the request while the list matches `If-None-Match`.
    #[serde(default)]
    pub wait: Option<u64>,
}

/// Answers with the list `snapshot` returns, its `ETag` hashed from the serialized list.
pub async fn respond<T: Serialize>(
    headers: &HeaderMap,
    query: &WaitQuery,
    mut snapshot: impl FnMut() -> T,
) -> Response {
    run(headers, query, move || {
        let body = serde_json::to_vec(&snapshot()).unwrap_or_default();
        (hash(&body), body)
    })
    .await
}

/// Like [`respond`], with the `ETag` hashed from `key` instead of the list, for a list that
/// carries a value that changes on every read (a countdown) without being a change.
pub async fn respond_keyed<K: Hash, T: Serialize>(
    headers: &HeaderMap,
    query: &WaitQuery,
    mut snapshot: impl FnMut() -> (K, T),
) -> Response {
    run(headers, query, move || {
        let (key, list) = snapshot();
        (hash(&key), serde_json::to_vec(&list).unwrap_or_default())
    })
    .await
}

async fn run(
    headers: &HeaderMap,
    query: &WaitQuery,
    mut snapshot: impl FnMut() -> (u64, Vec<u8>),
) -> Response {
    let known = headers
        .get(header::IF_NONE_MATCH)
        .and_then(|v| v.to_str().ok())
        .map(str::to_owned);
    let deadline = Instant::now() + wait_of(query);
    loop {
        let (key, body) = snapshot();
        let tag = etag(key);
        if known.as_deref() != Some(tag.as_str()) {
            return reply(StatusCode::OK, &tag, body);
        }
        let now = Instant::now();
        if now >= deadline {
            return reply(StatusCode::NOT_MODIFIED, &tag, Vec::new());
        }
        tokio::time::sleep(RECHECK.min(deadline - now)).await;
    }
}

/// Router layer: `Cache-Control: no-store` on answers that carry no cache policy of their own.
pub async fn no_store_by_default(req: Request, next: Next) -> Response {
    let mut res = next.run(req).await;
    res.headers_mut()
        .entry(header::CACHE_CONTROL)
        .or_insert(HeaderValue::from_static("no-store"));
    res
}

fn wait_of(query: &WaitQuery) -> Duration {
    Duration::from_secs(query.wait.unwrap_or(0)).min(MAX_WAIT)
}

fn hash(v: &impl Hash) -> u64 {
    // `DefaultHasher::new` uses fixed keys: the same list gives the same tag for the life of
    // the daemon, which is all an `ETag` needs here.
    let mut h = DefaultHasher::new();
    v.hash(&mut h);
    h.finish()
}

fn etag(key: u64) -> String {
    format!("\"{key:016x}\"")
}

fn reply(status: StatusCode, tag: &str, body: Vec<u8>) -> Response {
    let mut res = (status, body).into_response();
    let h = res.headers_mut();
    if let Ok(v) = HeaderValue::from_str(tag) {
        h.insert(header::ETAG, v);
    }
    h.insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    if status == StatusCode::OK {
        h.insert(
            header::CONTENT_TYPE,
            HeaderValue::from_static("application/json"),
        );
    }
    res
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicU32, Ordering};

    fn with_tag(tag: &str) -> HeaderMap {
        let mut h = HeaderMap::new();
        h.insert(header::IF_NONE_MATCH, HeaderValue::from_str(tag).unwrap());
        h
    }

    async fn body(res: Response) -> Vec<u8> {
        axum::body::to_bytes(res.into_body(), usize::MAX)
            .await
            .unwrap()
            .to_vec()
    }

    #[tokio::test]
    async fn answers_at_once_without_a_known_tag() {
        let res = respond(&HeaderMap::new(), &WaitQuery { wait: Some(30) }, || {
            vec![1, 2]
        })
        .await;
        assert_eq!(res.status(), StatusCode::OK);
        assert!(res.headers().get(header::ETAG).is_some());
        assert_eq!(res.headers()[header::CACHE_CONTROL], "no-store");
        assert_eq!(body(res).await, b"[1,2]");
    }

    #[tokio::test]
    async fn holds_until_the_deadline_when_nothing_changes() {
        let first = respond(&HeaderMap::new(), &WaitQuery::default(), || vec!["a"]).await;
        let tag = first.headers()[header::ETAG].to_str().unwrap().to_owned();
        let t0 = Instant::now();
        let res = respond(&with_tag(&tag), &WaitQuery { wait: Some(1) }, || vec!["a"]).await;
        assert_eq!(res.status(), StatusCode::NOT_MODIFIED);
        assert_eq!(res.headers()[header::ETAG].to_str().unwrap(), tag);
        assert!(t0.elapsed() >= Duration::from_secs(1));
    }

    #[tokio::test]
    async fn answers_as_soon_as_the_list_changes() {
        let first = respond(&HeaderMap::new(), &WaitQuery::default(), || vec!["a"]).await;
        let tag = first.headers()[header::ETAG].to_str().unwrap().to_owned();
        let reads = Arc::new(AtomicU32::new(0));
        let r = reads.clone();
        let t0 = Instant::now();
        let res = respond(&with_tag(&tag), &WaitQuery { wait: Some(30) }, move || {
            if r.fetch_add(1, Ordering::SeqCst) < 3 {
                vec!["a"]
            } else {
                vec!["a", "b"]
            }
        })
        .await;
        assert_eq!(res.status(), StatusCode::OK);
        assert!(t0.elapsed() < Duration::from_secs(1));
        assert_eq!(body(res).await, br#"["a","b"]"#);
    }

    #[tokio::test]
    async fn without_wait_a_matching_tag_is_answered_at_once() {
        let first = respond(&HeaderMap::new(), &WaitQuery::default(), || 7).await;
        let tag = first.headers()[header::ETAG].to_str().unwrap().to_owned();
        let res = respond(&with_tag(&tag), &WaitQuery::default(), || 7).await;
        assert_eq!(res.status(), StatusCode::NOT_MODIFIED);
    }

    #[tokio::test]
    async fn keyed_lists_ignore_values_outside_the_key() {
        let mut n = 0;
        let mut snap = move || {
            n += 1;
            ("same", vec![n])
        };
        let first = respond_keyed(&HeaderMap::new(), &WaitQuery::default(), &mut snap).await;
        let tag = first.headers()[header::ETAG].to_str().unwrap().to_owned();
        let res = respond_keyed(&with_tag(&tag), &WaitQuery { wait: Some(1) }, &mut snap).await;
        assert_eq!(res.status(), StatusCode::NOT_MODIFIED);
    }

    #[test]
    fn the_wait_is_capped() {
        assert_eq!(wait_of(&WaitQuery { wait: Some(3600) }), MAX_WAIT);
        assert_eq!(wait_of(&WaitQuery::default()), Duration::ZERO);
    }
}
