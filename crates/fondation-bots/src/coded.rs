//! [`Coded`] wraps an axum extractor so its rejection (bad JSON, wrong field type, missing
//! content type, bad path or query, body over the limit) is a bots error JSON
//! `{"error", "code"}` like every other refusal of the bots routes, never axum's plain text,
//! and with a fixed text that never quotes the body.

use axum::Json;
use axum::extract::{FromRequest, FromRequestParts, Request};
use axum::http::StatusCode;
use axum::http::request::Parts;
use axum::response::{IntoResponse, Response};

use crate::error_codes as codes;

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
        match E::from_request_parts(parts, state).await {
            Ok(e) => Ok(Coded(e)),
            Err(rejection) => Err(coded(rejection.into_response().status())),
        }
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
        match E::from_request(req, state).await {
            Ok(e) => Ok(Coded(e)),
            Err(rejection) => Err(coded(rejection.into_response().status())),
        }
    }
}

/// The rejection as a bots error JSON: a fixed text for axum's status, the code of that status.
/// axum's own text is dropped: a serde error quotes the body (Ruling T14).
fn coded(rejected: StatusCode) -> Response {
    let (code, status) = codes::generic(rejected.as_u16());
    let status = StatusCode::from_u16(status).unwrap_or(StatusCode::BAD_REQUEST);
    (status, Json(codes::body(code, rejection_text(rejected)))).into_response()
}

/// What the client is told, by axum's rejection status.
fn rejection_text(status: StatusCode) -> &'static str {
    match status {
        StatusCode::PAYLOAD_TOO_LARGE => "The body is too large",
        StatusCode::UNSUPPORTED_MEDIA_TYPE => {
            "The body must be JSON (Content-Type: application/json)"
        }
        StatusCode::UNPROCESSABLE_ENTITY => "The body has a missing or invalid field",
        s if s.is_server_error() => "Internal error",
        _ => "The request could not be read",
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_rejection_gets_a_fixed_text() {
        for s in [400u16, 404, 405, 413, 415, 422, 500, 503] {
            let status = StatusCode::from_u16(s).unwrap();
            assert!(!rejection_text(status).is_empty(), "{s}");
        }
        assert_eq!(
            rejection_text(StatusCode::PAYLOAD_TOO_LARGE),
            "The body is too large"
        );
    }
}
