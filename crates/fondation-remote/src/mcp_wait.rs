//! The answer of an MCP tool that waits for the person.
//!
//! Claude Code gives up on a tool call whose HTTP answer does not start within 60 seconds, and on
//! one that reports nothing for 5 minutes (both seen with 2.1.348). A client that reads event
//! streams gets its stream at once, the progress it asked for while the person decides, then the
//! answer. Any other client gets plain JSON at the end.

use std::convert::Infallible;
use std::future::Future;
use std::time::Duration;

use axum::Json;
use axum::http::{HeaderMap, header};
use axum::response::sse::{Event, Sse};
use axum::response::{IntoResponse, Response};
use serde_json::{Value, json};

const EVERY: Duration = Duration::from_secs(15);

fn message(v: &Value) -> Event {
    Event::default().event("message").data(v.to_string())
}

/// Answers the JSON-RPC request `call` with what `answer` gives. When the client goes away,
/// `answer` is dropped.
pub(crate) async fn reply_when_ready(
    headers: &HeaderMap,
    call: &Value,
    answer: impl Future<Output = Value> + Send + 'static,
) -> Response {
    let streams = headers
        .get_all(header::ACCEPT)
        .iter()
        .filter_map(|v| v.to_str().ok())
        .any(|v| v.contains("text/event-stream"));
    if !streams {
        return Json(answer.await).into_response();
    }
    let token = call.pointer("/params/_meta/progressToken").cloned();
    let start = (Some(Box::pin(answer)), 0u32);
    let events = futures_util::stream::unfold(start, move |(mut answer, waited)| {
        let token = token.clone();
        async move {
            let event = tokio::select! {
                biased;
                v = answer.as_mut()? => {
                    answer = None;
                    message(&v)
                }
                () = tokio::time::sleep(EVERY) => match token {
                    Some(token) => message(&json!({
                        "jsonrpc": "2.0",
                        "method": "notifications/progress",
                        "params": { "progressToken": token, "progress": waited + 1 },
                    })),
                    None => Event::default().comment("waiting"),
                },
            };
            Some((Ok::<_, Infallible>(event), (answer, waited + 1)))
        }
    });
    Sse::new(events).into_response()
}

#[cfg(test)]
mod tests {
    use axum::http::HeaderValue;

    use super::*;

    async fn read(accept: &'static str, call: Value) -> (String, String) {
        let headers = HeaderMap::from_iter([(header::ACCEPT, HeaderValue::from_static(accept))]);
        let slow = async {
            tokio::time::sleep(Duration::from_secs(40)).await;
            json!({ "id": 1, "result": "a\nb" })
        };
        let response = reply_when_ready(&headers, &call, slow).await;
        let kind = response.headers()[header::CONTENT_TYPE].to_str().unwrap();
        let kind = kind.to_string();
        let body = axum::body::to_bytes(response.into_body(), 1 << 20).await;
        (kind, String::from_utf8(body.unwrap().to_vec()).unwrap())
    }

    const BOTH: &str = "application/json, text/event-stream";
    const ANSWER: &str = "event: message\ndata: {\"id\":1,\"result\":\"a\\nb\"}\n\n";

    #[tokio::test(start_paused = true)]
    async fn a_stream_reports_progress_until_the_answer() {
        let call = json!({ "params": { "_meta": { "progressToken": 3 } } });
        let (kind, body) = read(BOTH, call).await;
        assert_eq!(kind, "text/event-stream");
        let events: Vec<_> = body.split_inclusive("\n\n").collect();
        assert_eq!(events.len(), 3, "{body}");
        for (event, n) in events.iter().zip([1, 2]) {
            let data = event.trim_end().strip_prefix("event: message\ndata: ");
            let v: Value = serde_json::from_str(data.unwrap()).unwrap();
            assert_eq!(v["method"], "notifications/progress");
            assert_eq!(v["params"], json!({ "progressToken": 3, "progress": n }));
        }
        assert_eq!(events[2], ANSWER);
    }

    #[tokio::test(start_paused = true)]
    async fn a_client_that_wants_no_progress_gets_comments() {
        let (_, body) = read(BOTH, json!({})).await;
        assert_eq!(body, format!(": waiting\n\n: waiting\n\n{ANSWER}"));
    }

    #[tokio::test(start_paused = true)]
    async fn a_client_without_streams_gets_json() {
        let (kind, body) = read("application/json", json!({})).await;
        assert_eq!(kind, "application/json");
        assert_eq!(body, r#"{"id":1,"result":"a\nb"}"#);
    }
}
