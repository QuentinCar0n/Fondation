//! Front door of the daemon's HTTP and WebSocket surface (report F-2, and the `--share` part
//! of F-1).
//!
//! Three checks run before any route:
//!
//! 1. **Host allowlist (DNS rebinding).** A browser that resolves `evil.example` to 127.0.0.1
//!    still sends `Host: evil.example`. Only loopback names (`127.0.0.1`, `localhost`, `[::1]`),
//!    IP literals (no DNS, so nothing to rebind), Tailscale names (`*.ts.net`) and the names
//!    listed in `FONDATION_ALLOWED_HOSTS` are accepted. The port is not checked: the iOS relay
//!    tunnel and SSH forwards present their own local port, and a rebinding page cannot choose
//!    the host part.
//! 2. **Origin check (CSRF, cross-site WebSocket).** Native clients (URLSession, the CLI, agent
//!    MCP clients, the relay tunnel) send no `Origin`. A state-changing request (any method but
//!    GET, HEAD and OPTIONS) or a WebSocket upgrade that carries an `Origin` must be same-origin
//!    with the daemon (`Origin` authority equal to `Host`). `Origin: null` is refused. There is
//!    no CORS layer: a foreign page cannot read any answer either.
//! 3. **Bearer token (SEC1).** The token lives in `<data>/api-token` (mode 0600, created at
//!    first start, never served over HTTP). A non-local request (`--share`, `tailscale serve`,
//!    LAN) needs it for everything. A local request (loopback peer, loopback `Host`, no proxy
//!    header) needs it too, except for plain reads that a read-only client could make
//!    ([`local_read_without_token`]): every write, every WebSocket upgrade and the private reads
//!    (pairing, secrets, terminals, host files, admin surfaces) need it. Agent MCP routes
//!    (`/mcp...`) check their own per-thread tokens (`agent_tokens`). Requests that arrive
//!    through the Fondation Connect tunnel (relay or LAN direct path) are already authenticated
//!    by Noise_IK and device certificates, so they are exempt.
//!
//! `GET /api/health` stays open to every allowed host, so a probe can still tell the daemon is
//! up.
//!
//! 4. **Client tokens of paired devices** (`client_tokens`). `Authorization: Bearer fct_...`
//!    that matches a paired client admits the request from any peer, loopback included, as
//!    [`RequestAuth::Client`], narrowed to that client's scopes (`client_routes` per route,
//!    `connection_scopes` per command and frame). An unknown or revoked `fct_` token gets 401
//!    everywhere, so the client can tell it was removed. `POST /api/pair/exchange` (redeeming a
//!    pairing link) is open to every peer: the ticket in its body is the credential.

pub mod client_routes;
pub mod client_tokens;

use std::io::Read;
#[cfg(unix)]
use std::io::Write;
use std::net::{IpAddr, SocketAddr};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use axum::extract::{ConnectInfo, Request, State};
use axum::http::{HeaderMap, Method, StatusCode, header};
use axum::middleware::Next;
use axum::response::{IntoResponse, Response};
use serde_json::json;

use client_tokens::{ClientGrant, ClientTokens};

/// Peer tokens of linked machines (`fondation-remote` `peer_tokens.rs`), a credential file.
pub const PEER_TOKENS_FILE: &str = "peer-tokens.json";

/// File, in the daemon data directory, that holds the per-install API token.
pub const TOKEN_FILE: &str = "api-token";

/// Marks requests that reach the daemon through the Noise-authenticated Fondation Connect
/// tunnel (relay or LAN direct path). Only `cloud_relay`'s private tunnel listener sets it, and
/// only for a connection it opened itself or one that carries [`tunnel_secret`].
#[derive(Debug, Clone, Copy)]
pub struct TunnelPeer;

/// Header that marks the daemon's own requests to its tunnel listener (held webhooks). Its value
/// is [`tunnel_secret`], so another local process that connects to that loopback port cannot
/// pass as the tunnel.
pub const TUNNEL_SECRET_HEADER: &str = "x-fondation-tunnel-secret";

/// Random secret of this daemon process, never written anywhere and never logged.
pub fn tunnel_secret() -> &'static str {
    static SECRET: std::sync::OnceLock<String> = std::sync::OnceLock::new();
    SECRET.get_or_init(|| {
        let bytes: [u8; 32] = rand::random();
        bytes.iter().map(|b| format!("{b:02x}")).collect()
    })
}

/// True when `req` carries [`tunnel_secret`] in [`TUNNEL_SECRET_HEADER`]. The header is removed
/// either way, so no route and no log sees it.
pub fn take_tunnel_secret(req: &mut Request) -> bool {
    let ok = req
        .headers()
        .get(TUNNEL_SECRET_HEADER)
        .and_then(|v| v.to_str().ok())
        .is_some_and(|v| constant_eq(v.trim().as_bytes(), tunnel_secret().as_bytes()));
    req.headers_mut().remove(TUNNEL_SECRET_HEADER);
    ok
}

/// The paired device behind a tunnel request: its Fondation Connect id and name. Set by
/// `cloud_relay`'s tunnel listener from the mux session that opened the stream; absent for the
/// daemon's own tunnel requests (webhooks), so a route that needs it fails closed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TunnelDevice {
    pub id: String,
    pub name: String,
    /// Platform the account reports for the device (`ios`, `ipados`, `macos`...), may be empty.
    pub platform: String,
}

/// Marks every request as a tunnel request, without any check. Tests only: the daemon's tunnel
/// listener marks a connection only once it knows the connection is its own
/// (`cloud_relay::mark_tunnel_peer`).
#[cfg(any(test, feature = "test-support"))]
pub async fn mark_tunnel(mut req: Request, next: Next) -> Response {
    req.extensions_mut().insert(TunnelPeer);
    next.run(req).await
}

/// Runs the route as if the guard had let the request in with the API token (tests of routes
/// that need it).
#[cfg(any(test, feature = "test-support"))]
pub async fn assume_token(req: Request, next: Next) -> Response {
    REQUEST_AUTH.scope(RequestAuth::Token, next.run(req)).await
}

/// A request builder that carries the API token of `data_dir`, as the Mac app sends it (tests
/// of routes behind the guard).
#[cfg(any(test, feature = "test-support"))]
pub fn app_request(data_dir: &Path) -> axum::http::request::Builder {
    let token = ensure_token(data_dir).expect("api token");
    axum::http::Request::builder().header(header::AUTHORIZATION, format!("Bearer {token}"))
}

/// How the guard let the request in progress through, for checks further down the stack (the
/// bots routes and commands that need the API token even on loopback, `bots_glue`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RequestAuth {
    /// Through the Noise-authenticated Fondation Connect tunnel.
    Tunnel,
    /// With the API token (`Authorization: Bearer`).
    Token,
    /// Without the token: a local request (or the open `GET /api/health`).
    NoToken,
    /// With the token of a paired client (`fct_...`): narrowed to its scopes.
    Client(Arc<ClientGrant>),
}

impl RequestAuth {
    /// Counts as holding the API token for the checks that need it (bots): the token itself,
    /// the tunnel, and a paired client with full access.
    pub fn counts_as_token(&self) -> bool {
        match self {
            RequestAuth::Tunnel | RequestAuth::Token => true,
            RequestAuth::Client(g) => g.is_full(),
            RequestAuth::NoToken => false,
        }
    }
}

tokio::task_local! {
    static REQUEST_AUTH: RequestAuth;
}

/// `RequestAuth` of the HTTP request this task serves, set by [`enforce`] around the route.
/// `None` outside an HTTP request (scheduler, supervisor, provider events, QUIC, tests that call
/// the runtime directly), and in tasks a handler spawns.
pub fn current_request_auth() -> Option<RequestAuth> {
    REQUEST_AUTH.try_with(|a| a.clone()).ok()
}

/// The grant of the paired client behind the request in progress, if any.
pub fn current_client() -> Option<Arc<ClientGrant>> {
    match current_request_auth() {
        Some(RequestAuth::Client(g)) => Some(g),
        _ => None,
    }
}

/// Wraps a WebSocket handler so the socket's task keeps the upgrade request's `RequestAuth`:
/// `ws.on_upgrade(local_guard::keep_auth(move |socket| ...))`. The socket runs in its own task,
/// where the task-local would otherwise be gone (a client's scopes would widen to the listener's).
pub fn keep_auth<A, F, Fut>(
    f: F,
) -> impl FnOnce(A) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send>> + Send + 'static
where
    A: 'static,
    F: FnOnce(A) -> Fut + Send + 'static,
    Fut: std::future::Future<Output = ()> + Send + 'static,
{
    let auth = current_request_auth();
    move |a| {
        let fut = f(a);
        match auth {
            Some(auth) => Box::pin(REQUEST_AUTH.scope(auth, fut)),
            None => Box::pin(fut),
        }
    }
}

/// Configuration of the guard: the API token and the extra host names allowed.
#[derive(Debug, Clone, Default)]
pub struct Guard {
    /// `None` when the token file could not be read or created: non-local requests then fail
    /// closed.
    token: Option<String>,
    extra_hosts: Vec<String>,
    /// Paired clients (`fct_` tokens). `None`: every `fct_` token is refused.
    clients: Option<Arc<ClientTokens>>,
}

impl std::fmt::Debug for ClientTokens {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("ClientTokens")
    }
}

/// Why a request was refused.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Rejection {
    Host,
    Origin,
    Token,
    /// A local request without the token, on a route that needs it (SEC1).
    LocalToken,
    /// A client token (`fct_`) this daemon does not know: never issued, or revoked.
    ClientToken,
}

impl Rejection {
    fn response(self) -> Response {
        let (status, msg) = match self {
            Rejection::Host => (
                StatusCode::FORBIDDEN,
                "Host not allowed. Connect to 127.0.0.1 or localhost.",
            ),
            Rejection::Origin => (
                StatusCode::FORBIDDEN,
                "Cross-origin requests to the Fondation daemon are not allowed.",
            ),
            Rejection::Token => (
                StatusCode::UNAUTHORIZED,
                "This Fondation daemon needs its API token (Authorization: Bearer) for connections that are not local.",
            ),
            Rejection::LocalToken => (
                StatusCode::UNAUTHORIZED,
                concat!(
                    "This Fondation daemon needs its API token (Authorization: Bearer) for this request, even from this ",
                    fondation_platform::host_word!(),
                    ". It is in api-token in the daemon's data directory."
                ),
            ),
            Rejection::ClientToken => (
                StatusCode::UNAUTHORIZED,
                concat!(
                    "This device was removed from the ",
                    fondation_platform::host_word!(),
                    ". Pair it again."
                ),
            ),
        };
        let body = match self {
            Rejection::ClientToken => json!({ "error": msg, "code": "client_revoked" }),
            // Same code as the bots routes' own refusal (`fondation_bots::error_codes`).
            Rejection::LocalToken => json!({ "error": msg, "code": "local_token_required" }),
            _ => json!({ "error": msg }),
        };
        let mut resp = (status, axum::Json(body)).into_response();
        let challenge = match self {
            Rejection::Token | Rejection::LocalToken => Some("Bearer"),
            Rejection::ClientToken => Some("Bearer error=\"invalid_token\""),
            _ => None,
        };
        if let Some(c) = challenge {
            resp.headers_mut().insert(
                header::WWW_AUTHENTICATE,
                header::HeaderValue::from_static(c),
            );
        }
        resp
    }

    fn as_str(self) -> &'static str {
        match self {
            Rejection::Host => "host",
            Rejection::Origin => "origin",
            Rejection::Token => "token",
            Rejection::LocalToken => "local_token",
            Rejection::ClientToken => "client_token",
        }
    }
}

/// What the guard needs to know about one request.
pub struct RequestFacts<'a> {
    pub method: &'a Method,
    pub path: &'a str,
    pub headers: &'a HeaderMap,
    /// TCP peer, when the listener records it (`serve_http` does).
    pub peer: Option<SocketAddr>,
    /// Arrived through the Noise-authenticated tunnel.
    pub tunnel: bool,
}

impl Guard {
    /// Reads (or creates) `<data_dir>/api-token` and `FONDATION_ALLOWED_HOSTS`.
    pub fn for_data_dir(data_dir: &Path) -> Self {
        let token = match ensure_token(data_dir) {
            Ok(t) => Some(t),
            Err(e) => {
                tracing::warn!(error = %e, "api_token_unavailable");
                None
            }
        };
        let extra_hosts = std::env::var("FONDATION_ALLOWED_HOSTS")
            .map(|v| parse_host_list(&v))
            .unwrap_or_default();
        Self {
            token,
            extra_hosts,
            clients: Some(client_tokens::for_data_dir(data_dir)),
        }
    }

    pub fn new(token: Option<String>, extra_hosts: Vec<String>) -> Self {
        Self {
            token,
            extra_hosts: extra_hosts
                .into_iter()
                .map(|h| normalize_name(&h))
                .collect(),
            clients: None,
        }
    }

    /// Admits the client tokens of `clients`.
    pub fn with_clients(mut self, clients: Arc<ClientTokens>) -> Self {
        self.clients = Some(clients);
        self
    }

    /// Decides one request. `Ok(())` lets it through.
    pub fn check(&self, r: &RequestFacts<'_>) -> Result<(), Rejection> {
        self.admit(r).map(|_| ())
    }

    /// Decides one request and says how it got in.
    pub fn admit(&self, r: &RequestFacts<'_>) -> Result<RequestAuth, Rejection> {
        let host = header_str(r.headers, header::HOST);
        // HTTP/1.1 clients and every browser send Host. A request without it is in-process or
        // HTTP/1.0 tooling, never a browser.
        let host_name = match host {
            Some(h) => {
                let name = host_name(h).ok_or(Rejection::Host)?;
                if !self.host_allowed(&name) {
                    return Err(Rejection::Host);
                }
                Some(name)
            }
            None => None,
        };

        let upgrade = is_websocket_upgrade(r.headers);
        let unsafe_method = !matches!(*r.method, Method::GET | Method::HEAD | Method::OPTIONS);
        if (unsafe_method || upgrade)
            && let Some(origin) = header_str(r.headers, header::ORIGIN)
            && !same_origin(origin, host)
        {
            return Err(Rejection::Origin);
        }

        // Redeeming a pairing link: the ticket in the body is the credential, and a stale client
        // token the device still sends must not stop it from pairing again.
        if *r.method == Method::POST && r.path == client_routes::EXCHANGE_PATH {
            return Ok(if r.tunnel {
                RequestAuth::Tunnel
            } else {
                RequestAuth::NoToken
            });
        }
        if let Some(sent) = bearer(r.headers)
            && sent.starts_with(client_tokens::TOKEN_PREFIX)
        {
            return match self.clients.as_ref().and_then(|c| c.verify(sent)) {
                Some(grant) => Ok(RequestAuth::Client(Arc::new(grant))),
                None => Err(Rejection::ClientToken),
            };
        }
        let token = self.token_matches(r.headers);
        if r.tunnel {
            return Ok(RequestAuth::Tunnel);
        }
        if token {
            return Ok(RequestAuth::Token);
        }
        if matches!(*r.method, Method::GET | Method::HEAD) && r.path == "/api/health" {
            return Ok(RequestAuth::NoToken);
        }
        if self.is_local(r, host_name.as_deref()) {
            return if local_read_without_token(r.method, r.path, upgrade) {
                Ok(RequestAuth::NoToken)
            } else {
                Err(Rejection::LocalToken)
            };
        }
        Err(Rejection::Token)
    }

    /// True when the request carries this daemon's API token (`Authorization: Bearer`).
    pub fn token_matches(&self, headers: &HeaderMap) -> bool {
        match (&self.token, bearer(headers)) {
            (Some(want), Some(got)) => constant_eq(want.as_bytes(), got.as_bytes()),
            _ => false,
        }
    }

    /// How a request that passed [`Guard::check`] was let in.
    pub fn auth_of(&self, r: &RequestFacts<'_>) -> RequestAuth {
        self.admit(r).unwrap_or(RequestAuth::NoToken)
    }

    fn host_allowed(&self, name: &str) -> bool {
        is_loopback_name(name)
            || name.parse::<IpAddr>().is_ok()
            || name.ends_with(".ts.net")
            || self.extra_hosts.iter().any(|h| h == name)
    }

    /// Loopback peer (or none recorded), loopback Host (or none) and no proxy header.
    fn is_local(&self, r: &RequestFacts<'_>, host_name: Option<&str>) -> bool {
        let peer_local = r.peer.is_none_or(|p| ip_is_loopback(p.ip()));
        let host_local = host_name.is_none_or(is_loopback_name);
        let proxied = ["forwarded", "x-forwarded-for", "tailscale-user-login"]
            .iter()
            .any(|h| r.headers.contains_key(*h));
        peer_local && host_local && !proxied
    }
}

/// What a local request without the API token may reach (SEC1): the reads a read-only paired
/// client may make (`client_routes::need` is `Nothing`), and the agent MCP routes, which check
/// their own per-thread tokens. Never a write or a WebSocket upgrade.
pub fn local_read_without_token(method: &Method, path: &str, upgrade: bool) -> bool {
    if path == "/mcp" || path.starts_with("/mcp/") {
        return true;
    }
    !upgrade
        && matches!(*method, Method::GET | Method::HEAD | Method::OPTIONS)
        && client_routes::need(method, path) == client_routes::Need::Nothing
}

/// Axum middleware: `from_fn_with_state(Arc<Guard>, local_guard::enforce)`.
pub async fn enforce(State(guard): State<Arc<Guard>>, req: Request, next: Next) -> Response {
    let peer = req
        .extensions()
        .get::<ConnectInfo<SocketAddr>>()
        .map(|ci| ci.0);
    let facts = RequestFacts {
        method: req.method(),
        path: req.uri().path(),
        headers: req.headers(),
        peer,
        tunnel: req.extensions().get::<TunnelPeer>().is_some(),
    };
    match guard.admit(&facts) {
        Ok(auth) => {
            if let RequestAuth::Client(grant) = &auth
                && let Some(refused) = client_routes::refusal(req.method(), req.uri().path(), grant)
            {
                return refused;
            }
            REQUEST_AUTH.scope(auth, next.run(req)).await
        }
        Err(why) => {
            tracing::warn!(
                reason = why.as_str(),
                method = %req.method(),
                path = req.uri().path(),
                remote = peer.is_some_and(|p| !ip_is_loopback(p.ip())),
                "http_request_refused"
            );
            why.response()
        }
    }
}

/// Reads the token file, or creates it (32 random bytes, hex, mode 0600) on first start.
pub fn ensure_token(data_dir: &Path) -> std::io::Result<String> {
    let path = data_dir.join(TOKEN_FILE);
    if let Some(t) = read_token(&path)? {
        #[cfg(windows)]
        own_and_private(&path)?;
        #[cfg(unix)]
        tighten(&path);
        return Ok(t);
    }
    let bytes: [u8; 32] = rand::random();
    let token: String = bytes.iter().map(|b| format!("{b:02x}")).collect();
    match create_token(&path, &token) {
        Ok(()) => Ok(token),
        // Another router (the tunnel listener) created it first.
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {
            #[cfg(windows)]
            own_and_private(&path)?;
            read_token(&path)?.ok_or_else(|| std::io::Error::other("api token file is empty"))
        }
        Err(e) => Err(e),
    }
}

/// Writes the token file, which must not exist, at mode 0600.
#[cfg(unix)]
fn create_token(path: &Path, token: &str) -> std::io::Result<()> {
    use std::os::unix::fs::OpenOptionsExt;
    let mut f = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(path)?;
    f.write_all(token.as_bytes())?;
    f.sync_all()
}

/// Writes the token file, which must not exist: it appears complete and private (its ACL is in
/// the call that creates it).
#[cfg(windows)]
fn create_token(path: &Path, token: &str) -> std::io::Result<()> {
    fondation_platform::secret_file::create_private(path, token.as_bytes())
}

/// Refuses a token file another account owns (it may have written the token itself, in a data
/// folder it can write to), or one that cannot be made private.
#[cfg(windows)]
fn own_and_private(path: &Path) -> std::io::Result<()> {
    use fondation_platform::secret_file;
    let refuse = |why: String| {
        std::io::Error::new(
            std::io::ErrorKind::PermissionDenied,
            format!(
                "the API token file {} {why}. Delete it (a new one is made), and use a data folder that only you can write to",
                path.display()
            ),
        )
    };
    if let Some(owner) = secret_file::foreign_owner(path)? {
        return Err(refuse(format!("belongs to another account ({owner})")));
    }
    match secret_file::tighten(path) {
        Ok(changed) => {
            if changed {
                tracing::warn!(path = %path.display(), "api_token_was_not_private");
            }
            Ok(())
        }
        Err(e) => Err(refuse(format!(
            "may be read by other accounts and its permissions cannot be changed ({e})"
        ))),
    }
}

/// Files of `data_dir` that hold credentials agents must never read: the API token, the old
/// shared agent token, the paired clients' token hashes and the linked machines' tokens (SEC1).
pub fn credential_files(data_dir: &Path) -> Vec<PathBuf> {
    let dir = std::fs::canonicalize(data_dir).unwrap_or_else(|_| data_dir.to_path_buf());
    [
        TOKEN_FILE,
        "agent-browser.token",
        client_tokens::FILE,
        PEER_TOKENS_FILE,
    ]
    .iter()
    .map(|f| dir.join(f))
    .collect()
}

/// Path of the token file, for messages.
pub fn token_path(data_dir: &Path) -> PathBuf {
    data_dir.join(TOKEN_FILE)
}

fn read_token(path: &Path) -> std::io::Result<Option<String>> {
    let mut s = String::new();
    match std::fs::File::open(path) {
        Ok(mut f) => {
            f.read_to_string(&mut s)?;
            let t = s.trim();
            // A damaged file is refused (fail closed), never silently replaced.
            if t.len() >= 16 {
                Ok(Some(t.to_string()))
            } else if t.is_empty() {
                Err(std::io::Error::other("api token file is empty"))
            } else {
                Err(std::io::Error::other(
                    "api token is shorter than 16 characters",
                ))
            }
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e),
    }
}

#[cfg(unix)]
fn tighten(path: &Path) {
    use std::os::unix::fs::PermissionsExt;
    if let Ok(m) = std::fs::metadata(path)
        && m.permissions().mode() & 0o077 != 0
    {
        let _ = std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600));
    }
}

/// The `Authorization: Bearer` value, trimmed.
fn bearer(h: &HeaderMap) -> Option<&str> {
    header_str(h, header::AUTHORIZATION)
        .and_then(|v| v.strip_prefix("Bearer "))
        .map(str::trim)
}

fn header_str(h: &HeaderMap, name: header::HeaderName) -> Option<&str> {
    h.get(name).and_then(|v| v.to_str().ok()).map(str::trim)
}

fn is_websocket_upgrade(h: &HeaderMap) -> bool {
    header_str(h, header::UPGRADE).is_some_and(|v| v.eq_ignore_ascii_case("websocket"))
}

/// Host name of a `Host` header value, lowercased, without port, brackets or trailing dot.
fn host_name(host: &str) -> Option<String> {
    let host = host.trim();
    if host.is_empty() {
        return None;
    }
    let name = if let Some(rest) = host.strip_prefix('[') {
        let (inside, after) = rest.split_once(']')?;
        if !(after.is_empty() || after.strip_prefix(':').is_some_and(is_port)) {
            return None;
        }
        inside
    } else {
        match host.rsplit_once(':') {
            Some((name, port)) if is_port(port) && !name.contains(':') => name,
            Some(_) => return None,
            None => host,
        }
    };
    if name.is_empty() || name.contains(['/', '@', ' ']) {
        return None;
    }
    Some(normalize_name(name))
}

fn is_port(s: &str) -> bool {
    !s.is_empty() && s.len() <= 5 && s.bytes().all(|b| b.is_ascii_digit())
}

fn normalize_name(name: &str) -> String {
    name.trim().trim_end_matches('.').to_ascii_lowercase()
}

fn is_loopback_name(name: &str) -> bool {
    matches!(name, "localhost" | "127.0.0.1" | "::1")
}

fn ip_is_loopback(ip: IpAddr) -> bool {
    ip.to_canonical().is_loopback()
}

/// True when a request comes straight from this machine or the local network: loopback, a
/// private or link-local address, no proxy header, not through the Fondation Connect tunnel.
/// Tailscale addresses (100.64.0.0/10) and every public address count as outside. Settings >
/// "Approve new devices: Outside the local network only" reads it.
pub fn from_local_network(extensions: &axum::http::Extensions, headers: &HeaderMap) -> bool {
    if extensions.get::<TunnelPeer>().is_some() {
        return false;
    }
    let proxied = ["forwarded", "x-forwarded-for", "tailscale-user-login"]
        .iter()
        .any(|h| headers.contains_key(*h));
    let Some(peer) = extensions.get::<ConnectInfo<SocketAddr>>().map(|ci| ci.0) else {
        return false;
    };
    // `tailscale serve` connects from loopback with the tailnet name as Host: only a loopback
    // name, a `.local` name or a local IP literal counts.
    let host_local = header_str(headers, header::HOST)
        .and_then(host_name)
        .is_none_or(|n| {
            is_loopback_name(&n)
                || n.ends_with(".local")
                || n.parse::<IpAddr>().is_ok_and(ip_is_local_network)
        });
    !proxied && host_local && ip_is_local_network(peer.ip())
}

fn ip_is_local_network(ip: IpAddr) -> bool {
    match ip.to_canonical() {
        IpAddr::V4(v4) => v4.is_loopback() || v4.is_private() || v4.is_link_local(),
        IpAddr::V6(v6) => {
            let first = v6.segments()[0];
            // fc00::/7 unique local, fe80::/10 link-local.
            v6.is_loopback() || (first & 0xfe00) == 0xfc00 || (first & 0xffc0) == 0xfe80
        }
    }
}

/// `Origin` is same-origin with the daemon when its authority equals the request's `Host`.
fn same_origin(origin: &str, host: Option<&str>) -> bool {
    let Some(host) = host else { return false };
    let Some(authority) = origin
        .strip_prefix("http://")
        .or_else(|| origin.strip_prefix("https://"))
    else {
        return false;
    };
    let authority = authority.trim_end_matches('/');
    !authority.is_empty() && authority.eq_ignore_ascii_case(host)
}

fn parse_host_list(v: &str) -> Vec<String> {
    v.split(',')
        .map(normalize_name)
        .filter(|s| !s.is_empty())
        .collect()
}

fn constant_eq(a: &[u8], b: &[u8]) -> bool {
    a.len() == b.len() && a.iter().zip(b).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::http::HeaderValue;
    use fondation_protocol::AuthScope;

    const TOKEN: &str = "0123456789abcdef0123456789abcdef";

    fn guard() -> Guard {
        Guard::new(Some(TOKEN.into()), vec!["mac.example.lan".into()])
    }

    fn headers(pairs: &[(&str, &str)]) -> HeaderMap {
        let mut h = HeaderMap::new();
        for (k, v) in pairs {
            h.insert(
                header::HeaderName::from_bytes(k.as_bytes()).unwrap(),
                HeaderValue::from_str(v).unwrap(),
            );
        }
        h
    }

    fn check(
        method: Method,
        path: &str,
        h: &[(&str, &str)],
        peer: &str,
        tunnel: bool,
    ) -> Result<(), Rejection> {
        let headers = headers(h);
        guard().check(&RequestFacts {
            method: &method,
            path,
            headers: &headers,
            peer: Some(peer.parse().unwrap()),
            tunnel,
        })
    }

    const LO: &str = "127.0.0.1:50000";
    const LAN: &str = "192.168.1.20:50000";

    fn auth_of(h: &[(&str, &str)], peer: &str, tunnel: bool) -> RequestAuth {
        let headers = headers(h);
        guard().auth_of(&RequestFacts {
            method: &Method::POST,
            path: "/api/bots",
            headers: &headers,
            peer: Some(peer.parse().unwrap()),
            tunnel,
        })
    }

    #[test]
    fn auth_tells_token_tunnel_and_plain_local_apart() {
        let bearer = format!("Bearer {TOKEN}");
        let host = ("Host", "127.0.0.1:7433");
        assert_eq!(auth_of(&[host], LO, false), RequestAuth::NoToken);
        assert_eq!(
            auth_of(&[host, ("Authorization", &bearer)], LO, false),
            RequestAuth::Token
        );
        assert_eq!(
            auth_of(
                &[host, ("Authorization", "Bearer wrong-token-wrong-token")],
                LO,
                false
            ),
            RequestAuth::NoToken
        );
        assert_eq!(auth_of(&[host], LAN, true), RequestAuth::Tunnel);
    }

    /// `enforce` runs the route inside the request's `RequestAuth`; outside a request there is
    /// none.
    #[tokio::test]
    async fn routes_see_the_request_auth() {
        use axum::body::Body;
        use axum::extract::ConnectInfo;
        use tower::ServiceExt;
        assert_eq!(current_request_auth(), None);
        let app = axum::Router::new()
            .route(
                "/probe",
                axum::routing::get(|| async { format!("{:?}", current_request_auth()) }),
            )
            .layer(axum::middleware::from_fn_with_state(
                Arc::new(guard()),
                enforce,
            ));
        let send = |auth: Option<String>| {
            let mut req = Request::builder()
                .method("GET")
                .uri("/probe")
                .header("Host", "127.0.0.1:7433");
            if let Some(a) = auth {
                req = req.header("Authorization", a);
            }
            let mut req = req.body(Body::empty()).unwrap();
            req.extensions_mut()
                .insert(ConnectInfo(LO.parse::<SocketAddr>().unwrap()));
            app.clone().oneshot(req)
        };
        let text = |resp: Response| async move {
            let bytes = axum::body::to_bytes(resp.into_body(), 1024).await.unwrap();
            String::from_utf8(bytes.to_vec()).unwrap()
        };
        assert_eq!(text(send(None).await.unwrap()).await, "Some(NoToken)");
        assert_eq!(
            text(send(Some(format!("Bearer {TOKEN}"))).await.unwrap()).await,
            "Some(Token)"
        );
    }

    #[test]
    fn loopback_hosts_pass_without_token_for_plain_reads() {
        for host in [
            "127.0.0.1:7433",
            "localhost:7433",
            "LOCALHOST",
            "[::1]:7433",
            "localhost.:7433",
            "127.0.0.1:61234",
        ] {
            assert_eq!(
                check(Method::GET, "/api/shell", &[("host", host)], LO, false),
                Ok(()),
                "{host}"
            );
        }
    }

    #[test]
    fn rebinding_hosts_are_refused() {
        for host in [
            "evil.example:7433",
            "evil.example",
            "127.0.0.1.evil.example",
            "localhost.evil.example",
            "user@127.0.0.1",
            "127.0.0.1:abc",
            "",
        ] {
            assert_eq!(
                check(Method::GET, "/api/shell", &[("host", host)], LO, false),
                Err(Rejection::Host),
                "{host}"
            );
        }
    }

    #[test]
    fn foreign_origin_is_refused_on_state_change_and_websocket() {
        let host = ("host", "127.0.0.1:7433");
        for origin in [
            "https://evil.example",
            "http://localhost:3000",
            "null",
            "file://",
        ] {
            assert_eq!(
                check(
                    Method::POST,
                    "/api/dispatch",
                    &[host, ("origin", origin)],
                    LO,
                    false
                ),
                Err(Rejection::Origin),
                "{origin}"
            );
            assert_eq!(
                check(
                    Method::GET,
                    "/ws",
                    &[host, ("origin", origin), ("upgrade", "websocket")],
                    LO,
                    false
                ),
                Err(Rejection::Origin),
                "ws {origin}"
            );
            // Tunnel requests get the same Origin rule.
            assert_eq!(
                check(
                    Method::PUT,
                    "/api/settings",
                    &[host, ("origin", origin)],
                    LO,
                    true
                ),
                Err(Rejection::Origin),
            );
        }
    }

    #[test]
    fn same_origin_and_no_origin_pass() {
        let host = ("host", "127.0.0.1:7433");
        let auth = format!("Bearer {TOKEN}");
        let auth = ("authorization", auth.as_str());
        assert_eq!(
            check(Method::POST, "/api/dispatch", &[host, auth], LO, false),
            Ok(())
        );
        assert_eq!(
            check(
                Method::POST,
                "/api/dispatch",
                &[host, auth, ("origin", "http://127.0.0.1:7433")],
                LO,
                false
            ),
            Ok(())
        );
        assert_eq!(
            check(
                Method::GET,
                "/ws",
                &[host, auth, ("upgrade", "websocket")],
                LO,
                false
            ),
            Ok(())
        );
        // A plain GET with a foreign Origin is answered without CORS headers, so the page
        // cannot read it; it is not refused (images and links from other pages keep working).
        assert_eq!(
            check(
                Method::GET,
                "/legal",
                &[host, ("origin", "https://evil.example")],
                LO,
                false
            ),
            Ok(())
        );
    }

    #[test]
    fn non_local_peers_need_the_token() {
        let h = ("host", "192.168.1.5:7433");
        assert_eq!(
            check(Method::GET, "/api/shell", &[h], LAN, false),
            Err(Rejection::Token)
        );
        assert_eq!(
            check(
                Method::GET,
                "/api/shell",
                &[h, ("authorization", "Bearer nope")],
                LAN,
                false
            ),
            Err(Rejection::Token)
        );
        let auth = format!("Bearer {TOKEN}");
        assert_eq!(
            check(
                Method::POST,
                "/api/dispatch",
                &[h, ("authorization", &auth)],
                LAN,
                false
            ),
            Ok(())
        );
        // Health stays readable.
        assert_eq!(check(Method::GET, "/api/health", &[h], LAN, false), Ok(()));
        // Explicit share names and Tailscale names are allowed hosts, still behind the token.
        for host in ["mac.example.lan:7433", "mac.tail1234.ts.net"] {
            assert_eq!(
                check(Method::GET, "/api/shell", &[("host", host)], LAN, false),
                Err(Rejection::Token),
                "{host}"
            );
        }
    }

    #[test]
    fn proxied_loopback_requests_need_the_token() {
        // `tailscale serve` connects from loopback with the tailnet name as Host.
        assert_eq!(
            check(
                Method::GET,
                "/api/shell",
                &[("host", "mac.tail1234.ts.net")],
                LO,
                false
            ),
            Err(Rejection::Token)
        );
        assert_eq!(
            check(
                Method::GET,
                "/api/shell",
                &[
                    ("host", "127.0.0.1:7433"),
                    ("x-forwarded-for", "100.64.0.9")
                ],
                LO,
                false
            ),
            Err(Rejection::Token)
        );
    }

    #[test]
    fn client_tokens_admit_any_peer_and_unknown_ones_get_401() {
        let dir = tempfile::tempdir().unwrap();
        let clients = Arc::new(ClientTokens::load(dir.path()));
        let (token, info) = clients
            .create("phone", vec![AuthScope::OrchestrationRead])
            .unwrap();
        let g = guard().with_clients(Arc::clone(&clients));
        let admit = |h: &[(&str, &str)], peer: &str, method: Method, path: &str| {
            let headers = headers(h);
            g.admit(&RequestFacts {
                method: &method,
                path,
                headers: &headers,
                peer: Some(peer.parse().unwrap()),
                tunnel: false,
            })
        };
        let auth = format!("Bearer {token}");
        for (host, peer) in [("192.168.1.5:7433", LAN), ("127.0.0.1:7433", LO)] {
            match admit(
                &[("host", host), ("authorization", &auth)],
                peer,
                Method::GET,
                "/api/shell",
            ) {
                Ok(RequestAuth::Client(grant)) => {
                    assert_eq!(grant.id, info.id);
                    assert_eq!(grant.scopes, vec![AuthScope::OrchestrationRead]);
                }
                other => panic!("{host}: {other:?}"),
            }
        }
        // The exchange route is open to remote peers, even with a stale token.
        assert_eq!(
            admit(
                &[
                    ("host", "192.168.1.5:7433"),
                    ("authorization", "Bearer fct_old")
                ],
                LAN,
                Method::POST,
                client_routes::EXCHANGE_PATH
            ),
            Ok(RequestAuth::NoToken)
        );
        clients.revoke(&info.id).unwrap();
        for (host, peer) in [("192.168.1.5:7433", LAN), ("127.0.0.1:7433", LO)] {
            assert_eq!(
                admit(
                    &[("host", host), ("authorization", &auth)],
                    peer,
                    Method::GET,
                    "/api/shell"
                ),
                Err(Rejection::ClientToken),
                "{host}"
            );
        }
        // A guard without a client store refuses every client token.
        assert_eq!(
            check(
                Method::GET,
                "/api/shell",
                &[("host", "127.0.0.1:7433"), ("authorization", &auth)],
                LO,
                false
            ),
            Err(Rejection::ClientToken)
        );
    }

    #[test]
    fn tunnel_requests_skip_the_token() {
        // The iOS relay tunnel sends its own local port in Host.
        assert_eq!(
            check(
                Method::POST,
                "/api/dispatch",
                &[("host", "127.0.0.1:61000")],
                LO,
                true
            ),
            Ok(())
        );
    }

    #[test]
    fn missing_token_fails_closed() {
        let g = Guard::new(None, vec![]);
        let h = headers(&[("host", "192.168.1.5:7433"), ("authorization", "Bearer x")]);
        assert_eq!(
            g.check(&RequestFacts {
                method: &Method::GET,
                path: "/api/shell",
                headers: &h,
                peer: Some(LAN.parse().unwrap()),
                tunnel: false,
            }),
            Err(Rejection::Token)
        );
    }

    #[test]
    fn mapped_ipv6_loopback_is_local() {
        let headers = headers(&[("host", "localhost:7433")]);
        assert_eq!(
            guard().check(&RequestFacts {
                method: &Method::GET,
                path: "/api/shell",
                headers: &headers,
                peer: Some("[::ffff:127.0.0.1]:5000".parse().unwrap()),
                tunnel: false,
            }),
            Ok(())
        );
    }

    #[test]
    fn tunnel_secret_is_checked_and_stripped() {
        let req = |v: Option<&str>| {
            let mut b = Request::builder().uri("/api/hooks/x");
            if let Some(v) = v {
                b = b.header(TUNNEL_SECRET_HEADER, v);
            }
            b.body(axum::body::Body::empty()).unwrap()
        };
        assert_eq!(tunnel_secret().len(), 64);
        assert_eq!(tunnel_secret(), tunnel_secret());
        let mut good = req(Some(tunnel_secret()));
        assert!(take_tunnel_secret(&mut good));
        assert!(!good.headers().contains_key(TUNNEL_SECRET_HEADER));
        let mut bad = req(Some(
            "0000000000000000000000000000000000000000000000000000000000000000",
        ));
        assert!(!take_tunnel_secret(&mut bad));
        assert!(!bad.headers().contains_key(TUNNEL_SECRET_HEADER));
        assert!(!take_tunnel_secret(&mut req(None)));
    }

    /// SEC1: on loopback, writes, WebSocket upgrades and private reads need the API token.
    #[test]
    fn loopback_without_token_is_refused_for_writes_sockets_and_secrets() {
        let host = ("host", "127.0.0.1:7433");
        for (method, path, h) in [
            (Method::POST, "/api/dispatch", vec![host]),
            (Method::PUT, "/api/settings", vec![host]),
            (Method::DELETE, "/api/threads/t1", vec![host]),
            (Method::GET, "/ws", vec![host, ("upgrade", "websocket")]),
            (
                Method::GET,
                "/ws-json",
                vec![host, ("upgrade", "websocket")],
            ),
            (Method::GET, "/api/pair", vec![host]),
            (Method::GET, "/api/pair/scoped", vec![host]),
            (Method::POST, "/api/pair/scoped", vec![host]),
            (Method::GET, "/api/kv", vec![host]),
            (Method::GET, "/api/secret-providers", vec![host]),
            (Method::GET, "/api/terminals", vec![host]),
            (Method::GET, "/api/projects/p1/file", vec![host]),
        ] {
            assert_eq!(
                check(method.clone(), path, &h, LO, false),
                Err(Rejection::LocalToken),
                "{method} {path}"
            );
            // The same request with the token passes.
            let auth = format!("Bearer {TOKEN}");
            let mut with = h.clone();
            with.push(("authorization", &auth));
            assert_eq!(
                check(method.clone(), path, &with, LO, false),
                Ok(()),
                "{method} {path} with token"
            );
        }
        // A wrong token is no token.
        assert_eq!(
            check(
                Method::POST,
                "/api/dispatch",
                &[host, ("authorization", "Bearer wrong-token-wrong-token")],
                LO,
                false
            ),
            Err(Rejection::LocalToken)
        );
        // Health, plain reads, the exchange and the agent MCP routes stay reachable.
        for (method, path) in [
            (Method::GET, "/api/health"),
            (Method::HEAD, "/api/health"),
            (Method::GET, "/api/shell"),
            (Method::POST, client_routes::EXCHANGE_PATH),
            (Method::POST, "/mcp"),
            (Method::POST, "/mcp/agent-browser/thr_1"),
        ] {
            assert_eq!(
                check(method.clone(), path, &[host], LO, false),
                Ok(()),
                "{path}"
            );
        }
        // Health is open to remote peers too.
        assert_eq!(
            check(
                Method::GET,
                "/api/health",
                &[("host", "192.168.1.5:7433")],
                LAN,
                false
            ),
            Ok(())
        );
    }

    /// The refusal is a 401 with a Bearer challenge, so clients retry with the token.
    #[tokio::test]
    async fn loopback_write_without_token_gets_401_through_the_middleware() {
        use axum::body::Body;
        use tower::ServiceExt;
        let app = axum::Router::new()
            .route("/api/dispatch", axum::routing::post(|| async { "ran" }))
            .layer(axum::middleware::from_fn_with_state(
                Arc::new(guard()),
                enforce,
            ));
        let send = |auth: Option<String>| {
            let mut req = Request::builder()
                .method("POST")
                .uri("/api/dispatch")
                .header("Host", "127.0.0.1:7433");
            if let Some(a) = auth {
                req = req.header("Authorization", a);
            }
            let mut req = req.body(Body::empty()).unwrap();
            req.extensions_mut()
                .insert(ConnectInfo(LO.parse::<SocketAddr>().unwrap()));
            app.clone().oneshot(req)
        };
        let refused = send(None).await.unwrap();
        assert_eq!(refused.status(), StatusCode::UNAUTHORIZED);
        assert_eq!(refused.headers()[header::WWW_AUTHENTICATE], "Bearer");
        let ok = send(Some(format!("Bearer {TOKEN}"))).await.unwrap();
        assert_eq!(ok.status(), StatusCode::OK);
    }

    #[test]
    fn token_file_is_created_once_with_0600() {
        let dir = tempfile::tempdir().unwrap();
        let a = ensure_token(dir.path()).unwrap();
        let b = ensure_token(dir.path()).unwrap();
        assert_eq!(a, b);
        assert_eq!(a.len(), 64);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(token_path(dir.path()))
                .unwrap()
                .permissions()
                .mode();
            assert_eq!(mode & 0o777, 0o600);
        }
    }

    #[test]
    fn loose_token_file_is_tightened() {
        let dir = tempfile::tempdir().unwrap();
        let p = token_path(dir.path());
        std::fs::write(&p, "fedcba9876543210fedcba9876543210\n").unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o644)).unwrap();
        }
        assert_eq!(
            ensure_token(dir.path()).unwrap(),
            "fedcba9876543210fedcba9876543210"
        );
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(&p).unwrap().permissions().mode();
            assert_eq!(mode & 0o777, 0o600);
        }
        #[cfg(windows)]
        assert!(fondation_platform::secret_file::is_private(&p).unwrap());
    }

    /// A token another account put in a data folder it can write to is not taken: it knows it.
    #[cfg(windows)]
    #[test]
    fn a_token_file_of_another_account_is_refused_windows() {
        let dir = tempfile::tempdir().unwrap();
        let p = token_path(dir.path());
        std::fs::write(&p, "0123456789abcdef0123456789abcdef").unwrap();
        // Guests, any account that is not this one; only an administrator may give a file away.
        let out = std::process::Command::new("icacls")
            .arg(&p)
            .args(["/setowner", "*S-1-5-32-546"])
            .output()
            .unwrap();
        if !out.status.success() {
            fondation_platform::test_support::skip(
                fondation_platform::test_support::OnCi::Has,
                "this account may not give a file away",
            );
            return;
        }
        let e = ensure_token(dir.path()).unwrap_err().to_string();
        assert!(e.contains("belongs to another account"), "{e}");
        assert!(Guard::for_data_dir(dir.path()).token.is_none());
        std::fs::remove_file(&p).unwrap();
        assert_eq!(ensure_token(dir.path()).unwrap().len(), 64);
    }

    #[test]
    fn api_token_is_private() {
        let dir = tempfile::tempdir().unwrap();
        ensure_token(dir.path()).unwrap();
        assert!(fondation_platform::secret_file::is_private(&token_path(dir.path())).unwrap());
    }
}
