//! [`Coded`] wraps an axum extractor so its rejection (bad JSON, wrong field type, missing
//! content type, bad path or query, body over the limit) is a bots error JSON
//! `{"error", "code"}` like every other refusal of the bots routes, never axum's plain text.

use axum::Json;
use axum::extract::{FromRequest, FromRequestParts, Request};
use axum::http::StatusCode;
use axum::http::request::Parts;
use axum::response::{IntoResponse, Response};

use crate::error_codes as codes;

/// Longest rejection text kept from axum; the rest is cut.
const MAX_TEXT_BYTES: usize = 1024;

/// An extractor whose rejection carries a contract code (see [`codes::generic`]).
pub struct Coded<E>(pub E);

impl<S, E> FromRequestParts<S> for Coded<E>
where
    S: Send + Sync,
    E: FromRequestParts<S>,
    E::Rejection: IntoResponse,
{
    type Rejection = Response;

    async fn from_request_parts(parts: &mut Parts, state: &S) -> Result<Self, Response> {
        // The rejection becomes a response before the await: it need not be `Send`.
        let rejected = match E::from_request_parts(parts, state).await {
            Ok(e) => return Ok(Coded(e)),
            Err(rejection) => rejection.into_response(),
        };
        Err(coded(rejected).await)
    }
}

impl<S, E> FromRequest<S> for Coded<E>
where
    S: Send + Sync,
    E: FromRequest<S>,
    E::Rejection: IntoResponse,
{
    type Rejection = Response;

    async fn from_request(req: Request, state: &S) -> Result<Self, Response> {
        // The rejection becomes a response before the await: it need not be `Send`.
        let rejected = match E::from_request(req, state).await {
            Ok(e) => return Ok(Coded(e)),
            Err(rejection) => rejection.into_response(),
        };
        Err(coded(rejected).await)
    }
}

/// The rejection as a bots error JSON: axum's text (cut), the code of its status.
async fn coded(resp: Response) -> Response {
    let (code, status) = codes::generic(resp.status().as_u16());
    let text = axum::body::to_bytes(resp.into_body(), 64 * 1024)
        .await
        .ok()
        .map(|b| String::from_utf8_lossy(&b).trim().to_string())
        .filter(|t| !t.is_empty())
        .map(|t| cut(t, MAX_TEXT_BYTES))
        .unwrap_or_else(|| "Bad request".to_string());
    let status = StatusCode::from_u16(status).unwrap_or(StatusCode::BAD_REQUEST);
    (status, Json(codes::body(code, &text))).into_response()
}

fn cut(mut s: String, max: usize) -> String {
    if s.len() > max {
        let mut end = max;
        while !s.is_char_boundary(end) {
            end -= 1;
        }
        s.truncate(end);
    }
    s
}

#[cfg(test)]
mod tests {
    use super::cut;

    #[test]
    fn cut_keeps_char_boundaries() {
        assert_eq!(cut("abc".into(), 5), "abc");
        assert_eq!(cut("ab\u{e9}".into(), 3), "ab");
    }
}
