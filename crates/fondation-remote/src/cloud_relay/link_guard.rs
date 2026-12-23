//! Who may link this Mac to an account (`POST /api/cloud/link`, `POST /api/cloud/request`).

use axum::http::StatusCode;

use crate::local_guard::{RequestAuth, current_request_auth};

/// Linking decides which account reaches this Mac: only the Mac app, with the API token. A
/// local process without it (or a phone through the tunnel) could otherwise point the daemon at
/// an account it controls.
pub(crate) fn check_link_caller() -> Result<(), (StatusCode, String)> {
    match current_request_auth() {
        Some(RequestAuth::Token) | None => {}
        Some(RequestAuth::Tunnel | RequestAuth::Client(_)) => {
            return Err((
                StatusCode::FORBIDDEN,
                concat!(
                    "Link this ",
                    fondation_platform::host_word!(),
                    " from the ",
                    fondation_platform::host_word!(),
                    " itself."
                )
                .into(),
            ));
        }
        Some(RequestAuth::NoToken) => {
            return Err((
                StatusCode::UNAUTHORIZED,
                "Linking needs the Fondation API token (Authorization: Bearer).".into(),
            ));
        }
    }
    Ok(())
}

/// The account service holds the host token and the device list: https only, except a service
/// on this machine (development and tests).
pub(super) fn check_account_url(url: &str) -> Result<(), (StatusCode, String)> {
    let parsed = reqwest::Url::parse(url)
        .map_err(|_| (StatusCode::BAD_REQUEST, "Invalid account URL.".into()))?;
    let local = matches!(
        parsed.host_str(),
        Some("localhost" | "127.0.0.1" | "[::1]" | "::1")
    );
    match parsed.scheme() {
        "https" => Ok(()),
        "http" if local => Ok(()),
        _ => Err((
            StatusCode::BAD_REQUEST,
            "The account URL must use https.".into(),
        )),
    }
}
