//! The generic authenticated call: any daemon route, on a direct attach or through a Connect
//! tunnel, with the errors and the revocation rule of the typed calls. The byte variant is in
//! `transfer.rs`, the account service's in `connect/account_request.rs`.

use std::sync::Arc;
use std::sync::atomic::Ordering::SeqCst;
use std::time::Duration;

use reqwest::Url;
use reqwest::header::{HeaderMap, HeaderName, HeaderValue};

use crate::client::{ConnectionState, FondationClient, lock};
use crate::error::{ClientError, error_from_bytes};
use crate::logic::calls::{Answer, CallFuture, DaemonCalls};
use crate::transport::{HttpTransport, MAX_JSON_BODY, read_capped};

/// Default time of a generic call, answer included (the Apple store's request timeout).
const DEFAULT_TIMEOUT: Duration = Duration::from_secs(15);
const MAX_TIMEOUT: Duration = Duration::from_secs(3600);

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum RequestMethod {
    Get,
    Post,
    Put,
    Patch,
    Delete,
    Head,
}

impl RequestMethod {
    fn named(name: &str) -> Option<Self> {
        Some(match name {
            "GET" => RequestMethod::Get,
            "POST" => RequestMethod::Post,
            "PUT" => RequestMethod::Put,
            "PATCH" => RequestMethod::Patch,
            "DELETE" => RequestMethod::Delete,
            "HEAD" => RequestMethod::Head,
            _ => return None,
        })
    }

    pub(crate) fn wire(self) -> reqwest::Method {
        match self {
            RequestMethod::Get => reqwest::Method::GET,
            RequestMethod::Post => reqwest::Method::POST,
            RequestMethod::Put => reqwest::Method::PUT,
            RequestMethod::Patch => reqwest::Method::PATCH,
            RequestMethod::Delete => reqwest::Method::DELETE,
            RequestMethod::Head => reqwest::Method::HEAD,
        }
    }
}

/// One `name=value` of a query. Both are encoded by the core.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct QueryItem {
    pub name: String,
    pub value: String,
}

/// A header. Names of an answer are in lower case.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct HttpHeader {
    pub name: String,
    pub value: String,
}

#[derive(Debug, Clone, Default, uniffi::Record)]
pub struct RequestOptions {
    /// Longest time for the whole call, answer included. Left out: 15 s. At most one hour.
    #[uniffi(default = None)]
    pub timeout_ms: Option<u64>,
    /// Request headers. Only those the apps use: `Accept`, `If-None-Match`,
    /// `X-Fondation-Vocabulary`, `X-Fondation-Prompt`. Any other is refused.
    #[uniffi(default = None)]
    pub headers: Option<Vec<HttpHeader>>,
    /// True: an answer outside 2xx is returned with its status and body instead of
    /// `ClientError::Server` (some refusals carry data). A 401 is always an error.
    #[uniffi(default = false)]
    pub any_status: bool,
}

/// The answer of `request`. A body is in exactly one of `body_json` (a JSON document) and
/// `body_text` (anything else); both are `None` for an empty body.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct JsonResponse {
    pub status: u16,
    pub body_json: Option<String>,
    pub body_text: Option<String>,
    /// The headers the apps read: `content-type`, `content-length`, `content-disposition`,
    /// `etag`, `last-modified`, `location`, `retry-after`, `x-request-id` and `x-fondation-*`.
    pub headers: Vec<HttpHeader>,
}

/// Request headers an app may set. The credential, the host and the headers that mark a tunnel
/// are never the app's to choose.
const REQUEST_HEADERS: [&str; 4] = [
    "accept",
    "if-none-match",
    "x-fondation-vocabulary",
    "x-fondation-prompt",
];
const ANSWER_HEADERS: [&str; 8] = [
    "content-type",
    "content-length",
    "content-disposition",
    "etag",
    "last-modified",
    "location",
    "retry-after",
    "x-request-id",
];

pub(crate) fn request_headers(list: Option<&[HttpHeader]>) -> Result<HeaderMap, ClientError> {
    let mut out = HeaderMap::new();
    for h in list.unwrap_or_default() {
        let name = h.name.to_ascii_lowercase();
        if !REQUEST_HEADERS.contains(&name.as_str()) {
            return Err(ClientError::bad_argument(
                "this request header is not allowed",
            ));
        }
        let bad = |_| ClientError::bad_argument("invalid request header");
        out.insert(
            HeaderName::from_bytes(name.as_bytes())
                .map_err(|_| ClientError::bad_argument("invalid request header"))?,
            HeaderValue::from_bytes(h.value.as_bytes()).map_err(bad)?,
        );
    }
    Ok(out)
}

pub(crate) fn answer_headers(headers: &HeaderMap) -> Vec<HttpHeader> {
    headers
        .iter()
        .filter(|(n, _)| {
            ANSWER_HEADERS.contains(&n.as_str()) || n.as_str().starts_with("x-fondation-")
        })
        .map(|(n, v)| HttpHeader {
            name: n.as_str().to_string(),
            value: String::from_utf8_lossy(v.as_bytes()).into_owned(),
        })
        .collect()
}

/// `%XX` decoded once. `None` for a `%` that starts no pair of hex digits.
fn percent_decoded(s: &str) -> Option<Vec<u8>> {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            let hex = std::str::from_utf8(bytes.get(i + 1..i + 3)?).ok()?;
            if !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
                return None;
            }
            out.push(u8::from_str_radix(hex, 16).ok()?);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    Some(out)
}

/// A path stays on the service: it starts with one `/`, names no other host, has no `.` or `..`
/// segment (encoded or not), and carries neither a query nor a fragment (`query` is for that).
pub(crate) fn check_path(path: &str) -> Result<(), ClientError> {
    let bad = |why: &str| Err(ClientError::bad_argument(why));
    if !path.starts_with('/') || path.starts_with("//") {
        return bad("the path must start with one /");
    }
    if path
        .chars()
        .any(|c| c.is_control() || c.is_whitespace() || matches!(c, '\\' | '?' | '#'))
    {
        return bad("the path holds a character that must be encoded");
    }
    let Some(decoded) = percent_decoded(path) else {
        return bad("the path holds a % that encodes nothing");
    };
    if decoded
        .split(|b| matches!(b, b'/' | b'\\'))
        .any(|segment| segment == b"." || segment == b"..")
    {
        return bad("the path must not hold . or ..");
    }
    Ok(())
}

/// `base` + `path` + `query`, on the same scheme, host and port as `base`.
pub(crate) fn build_url(base: &str, path: &str, query: &[QueryItem]) -> Result<Url, ClientError> {
    check_path(path)?;
    let root = Url::parse(base).map_err(|_| ClientError::network("invalid base URL"))?;
    let mut url = Url::parse(&format!("{}{path}", base.trim_end_matches('/')))
        .map_err(|_| ClientError::bad_argument("invalid path"))?;
    if url.origin() != root.origin() || !url.username().is_empty() {
        return Err(ClientError::bad_argument("the path must stay on this host"));
    }
    if !query.is_empty() {
        url.query_pairs_mut()
            .extend_pairs(query.iter().map(|q| (&q.name, &q.value)));
    }
    Ok(url)
}

/// Checks that `text` is one JSON document. The parse error is not echoed: it may quote a value.
pub(crate) fn check_json(text: &str) -> Result<(), ClientError> {
    serde_json::from_str::<serde::de::IgnoredAny>(text)
        .map(|_| ())
        .map_err(|_| ClientError::bad_argument("the body is not a JSON document"))
}

/// A checked JSON call, ready to be sent to a base URL (again after a refused credential).
pub(crate) struct JsonCall {
    method: RequestMethod,
    path: String,
    query: Vec<QueryItem>,
    body: Option<String>,
    headers: HeaderMap,
    timeout: Duration,
    any_status: bool,
}

impl JsonCall {
    pub fn new(
        method: RequestMethod,
        path: String,
        query: Vec<QueryItem>,
        body: Option<String>,
        options: RequestOptions,
    ) -> Result<Self, ClientError> {
        check_path(&path)?;
        if let Some(b) = &body {
            check_json(b)?;
        }
        Ok(Self {
            method,
            path,
            query,
            body,
            headers: request_headers(options.headers.as_deref())?,
            timeout: options
                .timeout_ms
                .filter(|ms| *ms > 0)
                .map_or(DEFAULT_TIMEOUT, Duration::from_millis)
                .min(MAX_TIMEOUT),
            any_status: options.any_status,
        })
    }

    pub fn build(
        &self,
        http: &reqwest::Client,
        base: &str,
    ) -> Result<reqwest::RequestBuilder, ClientError> {
        let mut req = http
            .request(
                self.method.wire(),
                build_url(base, &self.path, &self.query)?,
            )
            .headers(self.headers.clone())
            .timeout(self.timeout);
        if let Some(body) = &self.body {
            req = req
                .header(reqwest::header::CONTENT_TYPE, "application/json")
                .body(body.clone());
        }
        Ok(req)
    }

    /// Reads the answer. `refusal` maps a status and a body to the error of this service.
    pub async fn read(
        &self,
        resp: reqwest::Response,
        refusal: fn(u16, &[u8]) -> ClientError,
    ) -> Result<JsonResponse, ClientError> {
        let status = resp.status().as_u16();
        let headers = answer_headers(resp.headers());
        let bytes = read_capped(resp, MAX_JSON_BODY).await?;
        if !accepted(status, self.any_status) {
            return Err(refusal(status, &bytes));
        }
        let text = String::from_utf8_lossy(&bytes).into_owned();
        let (body_json, body_text) = if text.trim().is_empty() {
            (None, None)
        } else if check_json(&text).is_ok() {
            (Some(text), None)
        } else {
            (None, Some(text))
        };
        Ok(JsonResponse {
            status,
            body_json,
            body_text,
            headers,
        })
    }
}

/// Whether an answer goes back to the app. 304 answers the `If-None-Match` the app sent.
pub(crate) fn accepted(status: u16, any_status: bool) -> bool {
    status != 401 && (any_status || (200..300).contains(&status) || status == 304)
}

#[uniffi::export]
impl FondationClient {
    /// Calls any route of the attached daemon, on a direct attach or through a Connect tunnel.
    /// `path` is the daemon's (`/api/...`): no host, no query, no `..`. `body_json`: a JSON
    /// document, sent as is.
    ///
    /// Errors are those of the typed calls: `Unauthorized`, `Revoked` (the pairing is wiped and
    /// the state changes), `ProtocolMismatch`, `Server` with the daemon's message, `Network`
    /// when no whole answer came (the daemon may have run the call), `InvalidState` when nothing
    /// is attached. A malformed argument is `Server { code: 400 }` and nothing is sent. An
    /// answer that comes after the client moved to another daemon is a `Network` error.
    pub async fn request(
        &self,
        method: RequestMethod,
        path: String,
        query: Vec<QueryItem>,
        body_json: Option<String>,
        options: RequestOptions,
    ) -> Result<JsonResponse, ClientError> {
        let call = JsonCall::new(method, path, query, body_json, options)?;
        let transport = self.attached()?;
        let t = Arc::clone(&transport);
        self.authed_on(&transport, async move {
            let resp = t.execute(|http, base| call.build(http, base)).await?;
            call.read(resp, error_from_bytes).await
        })
        .await
    }
}

/// The daemon as the ported logic (`logic::calls`) sees it: the generic call with every status
/// handed back, and status 0 when no answer came.
impl DaemonCalls for FondationClient {
    fn call<'a>(
        &'a self,
        method: &'static str,
        path: String,
        body: Option<String>,
        timeout_ms: u64,
    ) -> CallFuture<'a> {
        Box::pin(async move {
            let Some(method) = RequestMethod::named(method) else {
                return Answer::none();
            };
            let (path, query) = split_query(&path);
            let options = RequestOptions {
                timeout_ms: Some(timeout_ms),
                any_status: true,
                ..Default::default()
            };
            match self.request(method, path, query, body, options).await {
                Ok(r) => Answer::new(r.status, r.body_json.or(r.body_text).unwrap_or_default()),
                Err(ClientError::Unauthorized | ClientError::Revoked) => Answer::new(401, ""),
                Err(ClientError::Server { code, detail }) => Answer::new(code, detail),
                Err(_) => Answer::none(),
            }
        })
    }
}

/// `/path?a=b` as the path and its decoded pairs.
fn split_query(path: &str) -> (String, Vec<QueryItem>) {
    let Some((path, query)) = path.split_once('?') else {
        return (path.to_string(), Vec::new());
    };
    let pairs = Url::parse(&format!("http://daemon/?{query}"))
        .map(|u| {
            u.query_pairs()
                .map(|(name, value)| QueryItem {
                    name: name.into_owned(),
                    value: value.into_owned(),
                })
                .collect()
        })
        .unwrap_or_default();
    (path.to_string(), pairs)
}

impl FondationClient {
    /// The transport in use, or "not attached".
    pub(crate) fn attached(&self) -> Result<Arc<HttpTransport>, ClientError> {
        lock(&self.transport)
            .clone()
            .ok_or_else(|| ClientError::invalid_state("not attached"))
    }

    fn is_current(&self, transport: &Arc<HttpTransport>) -> bool {
        lock(&self.transport)
            .as_ref()
            .is_some_and(|t| Arc::ptr_eq(t, transport))
    }

    /// `authed` for a call bound to `transport`: it ends when the client leaves that daemon, and
    /// a refusal that concerns a daemon left meanwhile does not wipe the current pairing.
    pub(crate) async fn authed_on<T, F>(
        &self,
        transport: &Arc<HttpTransport>,
        fut: F,
    ) -> Result<T, ClientError>
    where
        T: Send + 'static,
        F: std::future::Future<Output = Result<T, ClientError>> + Send + 'static,
    {
        if *lock(&self.state) == ConnectionState::Incompatible {
            return Err(ClientError::ProtocolMismatch {
                got: self.protocol_got.load(SeqCst),
            });
        }
        let gone = transport.gone();
        let out = self
            .run(async move {
                tokio::select! {
                    biased;
                    _ = gone.cancelled() => Err(left()),
                    r = fut => r,
                }
            })
            .await;
        if let Err(e) = &out
            && self.is_current(transport)
        {
            self.note_error(e);
        }
        out
    }
}

pub(crate) fn left() -> ClientError {
    ClientError::network("the client left this daemon")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn q(name: &str, value: &str) -> QueryItem {
        QueryItem {
            name: name.into(),
            value: value.into(),
        }
    }

    #[test]
    fn paths_stay_on_the_host() {
        for ok in [
            "/api/shell",
            "/api/projects/p%2F1/files",
            "/api/é",
            "/api/a..b",
            "/api/...",
        ] {
            assert!(check_path(ok).is_ok(), "{ok}");
        }
        for bad in [
            "",
            "api/shell",
            "//evil.example/api",
            "http://evil.example/",
            "/api/../secret",
            "/api/%2e%2e/secret",
            "/api/.%2E/x",
            "/api/a%2f..%2fb",
            "/api/a%5c..%5cb",
            "/api/./x",
            "/api/x?y=1",
            "/api/x#y",
            "/api\\x",
            "/api/a b",
            "/api/a\r\nhost: x",
            "/api/%zz",
            "/api/%2",
            "/api/%+1",
        ] {
            assert!(check_path(bad).is_err(), "{bad}");
        }
    }

    #[test]
    fn urls_keep_the_origin_and_encode_the_query() {
        let u = build_url(
            "http://127.0.0.1:7433/",
            "/api/search",
            &[q("q", "a b&c=d+é"), q("limit", "2")],
        )
        .unwrap();
        assert_eq!(
            u.as_str(),
            "http://127.0.0.1:7433/api/search?q=a+b%26c%3Dd%2B%C3%A9&limit=2"
        );
        let plain = build_url("http://h:1", "/api/x", &[]).unwrap();
        assert_eq!(plain.as_str(), "http://h:1/api/x");
        // A path cannot turn into a user name or a port.
        let at = build_url("http://h:1", "/@evil.example/x", &[]).unwrap();
        assert_eq!(at.host_str(), Some("h"));
    }

    #[test]
    fn a_query_in_a_path_is_split_and_decoded() {
        assert_eq!(split_query("/api/x"), ("/api/x".into(), vec![]));
        let (path, query) = split_query("/api/x?q=a%20b%26&limit=2");
        assert_eq!(path, "/api/x");
        assert_eq!(query, [q("q", "a b&"), q("limit", "2")]);
    }

    #[test]
    fn only_known_request_headers_pass() {
        let h = |n: &str, v: &str| {
            vec![HttpHeader {
                name: n.into(),
                value: v.into(),
            }]
        };
        assert!(request_headers(Some(&h("If-None-Match", "\"x\""))).is_ok());
        for bad in [
            "Authorization",
            "Host",
            "x-fondation-bridge",
            "x-fondation-tunnel-secret",
            "Cookie",
        ] {
            assert!(request_headers(Some(&h(bad, "x"))).is_err(), "{bad}");
        }
        assert!(request_headers(Some(&h("Accept", "a\r\nb: c"))).is_err());
    }

    #[test]
    fn a_401_is_never_an_answer() {
        assert!(!accepted(401, true));
        assert!(accepted(409, true));
        assert!(!accepted(409, false));
        assert!(accepted(304, false));
        assert!(accepted(204, false));
    }
}
