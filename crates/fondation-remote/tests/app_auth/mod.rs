//! The API token, as the Mac app sends it: local writes, WebSocket upgrades and private reads
//! need it (SEC1, `local_guard.rs`). Shared by the integration tests.
#![allow(dead_code)]

use std::path::Path;

use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::handshake::client::Request;

/// The daemon's API token for `data_dir` (created on first use).
pub fn token(data_dir: &Path) -> String {
    fondation_remote::local_guard::ensure_token(data_dir).expect("api token")
}

/// `Authorization` value with the API token.
pub fn bearer(data_dir: &Path) -> String {
    format!("Bearer {}", token(data_dir))
}

/// An HTTP client that sends the API token on every request.
pub fn http(data_dir: &Path) -> reqwest::Client {
    let mut headers = reqwest::header::HeaderMap::new();
    headers.insert(
        reqwest::header::AUTHORIZATION,
        bearer(data_dir).parse().unwrap(),
    );
    reqwest::Client::builder()
        .default_headers(headers)
        .build()
        .unwrap()
}

/// A WebSocket handshake request to `url` with the API token.
pub fn ws(url: &str, data_dir: &Path) -> Request {
    let mut req = url.into_client_request().unwrap();
    req.headers_mut()
        .insert("authorization", bearer(data_dir).parse().unwrap());
    req
}
