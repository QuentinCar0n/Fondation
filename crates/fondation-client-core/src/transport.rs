use std::sync::Arc;
use std::time::Duration;

use serde::de::DeserializeOwned;
use serde_json::Value;
use tokio_util::sync::CancellationToken;

use crate::connect::relay::{BRIDGE_HEADER, Tunnel};
use crate::error::{ClientError, error_from_bytes};
use crate::local::LocalDaemon;

/// Bearer credential: the daemon's API token (tests, local Windows app) or a paired client token.
#[derive(Clone)]
#[allow(dead_code)]
pub enum Credential {
    ApiToken(String),
    ClientToken(String),
}

impl Credential {
    fn token(&self) -> &str {
        match self {
            Credential::ApiToken(t) | Credential::ClientToken(t) => t,
        }
    }
}

pub(crate) type WsStream =
    tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

/// Where the next request goes. Deliberately not `Debug`: it holds the bearer.
#[derive(Clone, PartialEq, Eq)]
pub(crate) struct Endpoint {
    pub base: String,
    pub bearer: Option<String>,
}

enum Target {
    Fixed(Endpoint),
    /// The daemon of a data folder of this machine: its port and token are read when needed.
    Local(Arc<LocalDaemon>),
}

pub(crate) struct HttpTransport {
    target: Target,
    /// What `same_base` compares: the base URL, or the machine id of a Connect tunnel (whose
    /// loopback port changes with every tunnel), or the data folder of a local daemon.
    identity: String,
    http: reqwest::Client,
    /// Header every request through a Connect tunnel's loopback bridge must carry.
    bridge_secret: Option<String>,
    /// Keeps a Connect tunnel alive exactly as long as the transport that serves through it.
    _tunnel: Option<Arc<Tunnel>>,
    /// Cancelled when the client leaves this daemon: long transfers and sockets end with it.
    gone: CancellationToken,
}

/// Total time of a typed call. A generic call sets its own.
const TYPED_TIMEOUT: Duration = Duration::from_secs(8);
/// Largest answer read in memory by a typed or JSON call.
pub(crate) const MAX_JSON_BODY: usize = 64 << 20;

impl HttpTransport {
    pub fn new(base_url: &str, credential: Option<Credential>) -> Result<Self, ClientError> {
        let mut http = reqwest::Client::builder()
            .timeout(TYPED_TIMEOUT)
            // A redirect could carry the bearer token to another host.
            .redirect(reqwest::redirect::Policy::none());
        // The daemon of this machine: a proxy of the system would get the request and its token.
        if is_loopback(base_url) {
            http = http.no_proxy();
        }
        let http = http.build().map_err(net)?;
        let base = base_url.trim_end_matches('/').to_string();
        Ok(Self {
            identity: base.clone(),
            target: Target::Fixed(Endpoint {
                base,
                bearer: credential.map(|c| c.token().to_string()),
            }),
            http,
            bridge_secret: None,
            _tunnel: None,
            gone: CancellationToken::new(),
        })
    }

    /// A transport that reaches the daemon through a Connect tunnel: plain HTTP and WebSocket
    /// on the tunnel's loopback bridge, no bearer (the Noise channel and the device
    /// certificate authenticate the peer), the bridge secret on every request. `identity`
    /// names the machine, so attaching to it again is not "another daemon".
    pub fn via_tunnel(tunnel: Arc<Tunnel>, identity: &str) -> Result<Self, ClientError> {
        use reqwest::header::{HeaderMap, HeaderName, HeaderValue};
        let mut secret =
            HeaderValue::from_str(tunnel.secret()).map_err(|_| ClientError::Network {
                detail: "invalid tunnel secret".into(),
            })?;
        secret.set_sensitive(true);
        let mut headers = HeaderMap::new();
        headers.insert(HeaderName::from_static(BRIDGE_HEADER), secret);
        let http = loopback_client(TYPED_TIMEOUT, headers)?;
        Ok(Self {
            target: Target::Fixed(Endpoint {
                base: format!("http://127.0.0.1:{}", tunnel.port()),
                bearer: None,
            }),
            identity: identity.to_string(),
            http,
            bridge_secret: Some(tunnel.secret().to_string()),
            _tunnel: Some(tunnel),
            gone: CancellationToken::new(),
        })
    }

    /// The daemon of a data folder of this machine, on loopback only.
    pub fn local(daemon: Arc<LocalDaemon>) -> Result<Self, ClientError> {
        Ok(Self {
            identity: daemon.identity(),
            target: Target::Local(daemon),
            http: loopback_client(TYPED_TIMEOUT, Default::default())?,
            bridge_secret: None,
            _tunnel: None,
            gone: CancellationToken::new(),
        })
    }

    pub async fn get_json<T: DeserializeOwned>(&self, path: &str) -> Result<T, ClientError> {
        self.send(|http, base| http.get(join(base, path))).await
    }

    pub async fn post_json<T: DeserializeOwned>(
        &self,
        path: &str,
        body: &Value,
    ) -> Result<T, ClientError> {
        self.send(|http, base| http.post(join(base, path)).json(body))
            .await
    }

    pub async fn put_json<T: DeserializeOwned>(
        &self,
        path: &str,
        body: &Value,
    ) -> Result<T, ClientError> {
        self.send(|http, base| http.put(join(base, path)).json(body))
            .await
    }

    /// Port and secret of the loopback bridge when this transport goes through a tunnel.
    pub fn bridge(&self) -> Option<(u16, String)> {
        let tunnel = self._tunnel.as_ref()?;
        Some((tunnel.port(), tunnel.secret().to_string()))
    }

    pub fn same_base(&self, other: &HttpTransport) -> bool {
        self.identity == other.identity
    }

    pub fn is_local(&self) -> bool {
        matches!(self.target, Target::Local(_))
    }

    /// Cancelled when the client leaves this daemon (see `leave`).
    pub fn gone(&self) -> CancellationToken {
        self.gone.clone()
    }

    /// The client moved to another daemon, or closed this tunnel.
    pub fn leave(&self) {
        self.gone.cancel();
    }

    /// `again`: the last answer says that what is known is out of date (a local daemon that
    /// restarted), read it again.
    async fn endpoint(&self, again: bool) -> Result<Endpoint, ClientError> {
        match &self.target {
            Target::Fixed(e) => Ok(e.clone()),
            Target::Local(d) => d.endpoint(again).await,
        }
    }

    /// Sends the request `make` builds for a base URL, with the credential. A local daemon that
    /// refused the connection or the token is looked up again, and the request sent once more
    /// when its port or token changed: neither refusal ran anything.
    pub async fn execute<F>(&self, make: F) -> Result<reqwest::Response, ClientError>
    where
        F: Fn(&reqwest::Client, &str) -> Result<reqwest::RequestBuilder, ClientError>,
    {
        let mut at = self.endpoint(false).await?;
        let mut retried = false;
        loop {
            let mut req = make(&self.http, &at.base)?;
            if let Some(bearer) = &at.bearer {
                req = req.bearer_auth(bearer);
            }
            let sent = req.send().await;
            let refused = match &sent {
                Err(e) => e.is_connect(),
                Ok(r) => r.status() == reqwest::StatusCode::UNAUTHORIZED,
            };
            if refused && !retried && self.is_local() {
                retried = true;
                if let Ok(next) = self.endpoint(true).await
                    && next != at
                {
                    at = next;
                    continue;
                }
            }
            return sent.map_err(net);
        }
    }

    /// Opens the event stream, `/ws-json?stream_deltas=1`.
    pub async fn connect_ws(&self) -> Result<WsStream, ClientError> {
        self.open_ws("/ws-json?stream_deltas=1", None).await
    }

    /// Opens a WebSocket at `path_and_query` with the same credential as the HTTP calls.
    /// `max_message`: largest message accepted, in bytes (default: the library's).
    pub async fn open_ws(
        &self,
        path_and_query: &str,
        max_message: Option<usize>,
    ) -> Result<WsStream, ClientError> {
        let mut at = self.endpoint(false).await?;
        let mut retried = false;
        loop {
            let opened = self.upgrade(&at, path_and_query, max_message).await;
            let refused = matches!(&opened, Err(WsFail::Connect(_)))
                || matches!(&opened, Err(WsFail::Answer(ClientError::Unauthorized)));
            if refused && !retried && self.is_local() {
                retried = true;
                if let Ok(next) = self.endpoint(true).await
                    && next != at
                {
                    at = next;
                    continue;
                }
            }
            return opened.map_err(|e| match e {
                WsFail::Connect(e) | WsFail::Answer(e) => e,
            });
        }
    }

    async fn upgrade(
        &self,
        at: &Endpoint,
        path_and_query: &str,
        max_message: Option<usize>,
    ) -> Result<WsStream, WsFail> {
        use tokio_tungstenite::tungstenite::{
            Error as WsError, client::IntoClientRequest, protocol::WebSocketConfig,
        };
        let answer = |detail: String| WsFail::Answer(ClientError::Network { detail });
        let url = match at.base.split_once("://") {
            Some(("https", rest)) => format!("wss://{rest}"),
            Some((_, rest)) => format!("ws://{rest}"),
            None => format!("ws://{}", at.base),
        };
        let mut req = format!("{url}{path_and_query}")
            .into_client_request()
            .map_err(|e| answer(format!("websocket request: {e}")))?;
        if let Some(bearer) = &at.bearer {
            let value = format!("Bearer {bearer}")
                .parse()
                .map_err(|_| answer("invalid credential".into()))?;
            req.headers_mut().insert("Authorization", value);
        }
        if let Some(secret) = &self.bridge_secret {
            let value = secret
                .parse()
                .map_err(|_| answer("invalid tunnel secret".into()))?;
            req.headers_mut().insert(BRIDGE_HEADER, value);
        }
        let config = max_message.map(|max| {
            WebSocketConfig::default()
                .max_message_size(Some(max))
                .max_frame_size(Some(max))
        });
        match tokio::time::timeout(
            Duration::from_secs(8),
            tokio_tungstenite::connect_async_with_config(req, config, true),
        )
        .await
        {
            Err(_) => Err(answer("websocket connect timed out".into())),
            Ok(Ok((ws, _))) => Ok(ws),
            Ok(Err(WsError::Http(resp))) => {
                let body = resp.body().as_deref().unwrap_or_default();
                Err(WsFail::Answer(error_from_bytes(
                    resp.status().as_u16(),
                    body,
                )))
            }
            Ok(Err(e @ WsError::Io(_))) => Err(WsFail::Connect(ClientError::Network {
                detail: format!("websocket: {e}"),
            })),
            Ok(Err(e)) => Err(answer(format!("websocket: {e}"))),
        }
    }

    async fn send<T, F>(&self, make: F) -> Result<T, ClientError>
    where
        T: DeserializeOwned,
        F: Fn(&reqwest::Client, &str) -> reqwest::RequestBuilder,
    {
        let resp = self.execute(|http, base| Ok(make(http, base))).await?;
        let status = resp.status();
        let bytes = read_capped(resp, MAX_JSON_BODY).await?;
        if !status.is_success() {
            return Err(error_from_bytes(status.as_u16(), &bytes));
        }
        // Never the words of serde: they quote the value, and errors go to the log.
        serde_json::from_slice(&bytes).map_err(|e| {
            let (kind, line, column) = (e.classify(), e.line(), e.column());
            ClientError::Network {
                detail: format!("invalid response: {kind:?} at line {line}, column {column}"),
            }
        })
    }
}

/// How a WebSocket did not open.
enum WsFail {
    /// No connection: the daemon saw nothing.
    Connect(ClientError),
    Answer(ClientError),
}

fn join(base: &str, path: &str) -> String {
    format!("{base}/{}", path.trim_start_matches('/'))
}

/// A client for loopback ports: never through a system proxy, never redirected.
pub(crate) fn loopback_client(
    timeout: Duration,
    headers: reqwest::header::HeaderMap,
) -> Result<reqwest::Client, ClientError> {
    reqwest::Client::builder()
        .timeout(timeout)
        .default_headers(headers)
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .build()
        .map_err(net)
}

/// The whole body, refused past `max` bytes.
pub(crate) async fn read_capped(
    mut resp: reqwest::Response,
    max: usize,
) -> Result<Vec<u8>, ClientError> {
    let mut out = Vec::new();
    while let Some(chunk) = resp.chunk().await.map_err(net)? {
        if out.len() + chunk.len() > max {
            return Err(ClientError::network("the answer is too large"));
        }
        out.extend_from_slice(&chunk);
    }
    Ok(out)
}

/// Whether `base_url` names this machine.
fn is_loopback(base_url: &str) -> bool {
    reqwest::Url::parse(base_url).is_ok_and(|u| match u.host_str() {
        Some("localhost") => true,
        Some(h) => h
            .trim_matches(|c| c == '[' || c == ']')
            .parse::<std::net::IpAddr>()
            .is_ok_and(|ip| ip.is_loopback()),
        None => false,
    })
}

/// Never includes the URL: it can carry nothing secret today, but keep error text minimal.
pub(crate) fn net(e: reqwest::Error) -> ClientError {
    ClientError::Network {
        detail: e.without_url().to_string(),
    }
}
