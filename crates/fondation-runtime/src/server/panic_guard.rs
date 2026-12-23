//! A panic in one request or background task must never take the daemon down.
//!
//! The release profile keeps `panic = "unwind"`, so tokio already turns a panicking task into a
//! `JoinError` and the other tasks keep running. This module adds the two missing pieces:
//!
//! - [`install_hook`] logs every panic once, through `tracing`, so its location reaches
//!   Settings > Diagnostics and not only stderr. The previous hook still runs after it.
//! - [`catch_panics`] is the outermost HTTP middleware: a handler that panics answers
//!   `500 Internal Server Error` instead of cutting the connection, and the client retries or
//!   shows an error.
//! - [`store`] keeps an anonymised record of each panic on disk (bounded) for the apps'
//!   "Export diagnostics" and opt-in crash reports.

pub mod store;
#[cfg(any(windows, test))]
pub mod windows_forms;

use std::any::Any;
use std::panic::AssertUnwindSafe;

use axum::extract::Request;
use axum::http::StatusCode;
use axum::middleware::Next;
use axum::response::{IntoResponse, Response};
use futures_util::FutureExt;

/// The text of a panic payload (`panic!("...")` gives a `&str` or a `String`).
pub fn payload_message(payload: &(dyn Any + Send)) -> &str {
    if let Some(s) = payload.downcast_ref::<&str>() {
        s
    } else if let Some(s) = payload.downcast_ref::<String>() {
        s.as_str()
    } else {
        "non-string panic payload"
    }
}

/// Logs each panic once as a `panic` error event, then runs the hook that was installed before.
pub fn install_hook() {
    let previous = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |info| {
        let location = info
            .location()
            .map(|l| format!("{}:{}", l.file(), l.line()))
            .unwrap_or_default();
        let thread = std::thread::current();
        // Location and thread only: the payload can quote user data, and the previous hook
        // prints it to stderr (the daemon log) anyway.
        tracing::error!(
            kind = "panic",
            "panic at {location} on thread {}",
            thread.name().unwrap_or("unnamed")
        );
        // Redacted on disk (store::redact): location, thread, and the payload without its
        // quoted values. Written only once `store::set_data_dir` ran.
        store::record(
            &location,
            thread.name().unwrap_or("unnamed"),
            payload_message(info.payload()),
        );
        previous(info);
    }));
}

/// Turns a panic inside a handler (or an inner middleware) into a plain 500. The hook has logged
/// it already, so nothing is logged here.
pub async fn catch_panics(req: Request, next: Next) -> Response {
    match AssertUnwindSafe(next.run(req)).catch_unwind().await {
        Ok(response) => response,
        Err(_) => (StatusCode::INTERNAL_SERVER_ERROR, "internal error").into_response(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::Router;
    use axum::body::Body;
    use axum::routing::get;
    use tower::ServiceExt;

    #[test]
    fn payload_message_reads_str_and_string() {
        let a: Box<dyn Any + Send> = Box::new("boom");
        let b: Box<dyn Any + Send> = Box::new(String::from("bang"));
        let c: Box<dyn Any + Send> = Box::new(7u8);
        assert_eq!(payload_message(a.as_ref()), "boom");
        assert_eq!(payload_message(b.as_ref()), "bang");
        assert_eq!(payload_message(c.as_ref()), "non-string panic payload");
    }

    #[tokio::test]
    async fn a_panicking_handler_answers_500_and_the_router_keeps_serving() {
        async fn boom() -> &'static str {
            panic!("handler bug")
        }
        let app = Router::new()
            .route("/boom", get(boom))
            .route("/ok", get(|| async { "ok" }))
            .layer(axum::middleware::from_fn(catch_panics));
        let res = app
            .clone()
            .oneshot(Request::get("/boom").body(Body::empty()).unwrap())
            .await
            .unwrap();
        assert_eq!(res.status(), StatusCode::INTERNAL_SERVER_ERROR);
        let res = app
            .oneshot(Request::get("/ok").body(Body::empty()).unwrap())
            .await
            .unwrap();
        assert_eq!(res.status(), StatusCode::OK);
    }
}
