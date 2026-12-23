use std::sync::Arc;
use std::time::Duration;

use serde::de::DeserializeOwned;
use serde_json::Value;

use crate::connect::relay::{BRIDGE_HEADER, Tunnel};
use crate::error::{ClientError, error_from_response};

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

pub(crate) struct HttpTransport {
    base: String,
    /// What `same_base` compares: the base URL, or the machine id of a Connect tunnel (whose
    /// loopback port changes with every tunnel).
    identity: String,
    credential: Option<Credential>,
    http: reqwest::Client,
    /// Header every request through a Connect tunnel's loopback bridge must carry.
    bridge_secret: Option<String>,
    /// Keeps a Connect tunnel alive exactly as long as the transport that serves through it.
    _tunnel: Option<Arc<Tunnel>>,
}

impl HttpTransport {
    pub fn new(base_url: &str, credential: Option<Credential>) -> Result<Self, ClientError> {
        let mut http = reqwest::Client::builder()
            .timeout(Duration::from_secs(8))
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
            base,
            credential,
            http,
            bridge_secret: None,
            _tunnel: None,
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
        let http = reqwest::Client::builder()
            .timeout(Duration::from_secs(8))
            .default_headers(headers)
            // The bridge is a loopback port: never through a system proxy, never redirected.
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .build()
            .map_err(net)?;
        Ok(Self {
            base: format!("http://127.0.0.1:{}", tunnel.port()),
            identity: identity.to_string(),
            credential: None,
            http,
            bridge_secret: Some(tunnel.secret().to_string()),
            _tunnel: Some(tunnel),
        })
    }

    pub async fn get_json<T: DeserializeOwned>(&self, path: &str) -> Result<T, ClientError> {
        self.send(self.http.get(self.url(path))).await
    }

    pub async fn post_json<T: DeserializeOwned>(
        &self,
        path: &str,
        body: &Value,
    ) -> Result<T, ClientError> {
        self.send(self.http.post(self.url(path)).json(body)).await
    }

    pub async fn put_json<T: DeserializeOwned>(
        &self,
        path: &str,
        body: &Value,
    ) -> Result<T, ClientError> {
        self.send(self.http.put(self.url(path)).json(body)).await
    }

    /// Port and secret of the loopback bridge when this transport goes through a tunnel.
    pub fn bridge(&self) -> Option<(u16, String)> {
        let tunnel = self._tunnel.as_ref()?;
        Some((tunnel.port(), tunnel.secret().to_string()))
    }

    pub fn same_base(&self, other: &HttpTransport) -> bool {
        self.identity == other.identity
    }

    /// Opens `/ws-json?stream_deltas=1` with the same credential as the HTTP calls.
    pub async fn connect_ws(&self) -> Result<WsStream, ClientError> {
        use tokio_tungstenite::tungstenite::{Error as WsError, client::IntoClientRequest};
        let url = match self.base.split_once("://") {
            Some(("https", rest)) => format!("wss://{rest}"),
            Some((_, rest)) => format!("ws://{rest}"),
            None => format!("ws://{}", self.base),
        };
        let mut req = format!("{url}/ws-json?stream_deltas=1")
            .into_client_request()
            .map_err(|e| ClientError::Network {
                detail: format!("websocket request: {e}"),
            })?;
        if let Some(c) = &self.credential {
            let value =
                format!("Bearer {}", c.token())
                    .parse()
                    .map_err(|_| ClientError::Network {
                        detail: "invalid credential".into(),
                    })?;
            req.headers_mut().insert("Authorization", value);
        }
        if let Some(secret) = &self.bridge_secret {
            let value = secret.parse().map_err(|_| ClientError::Network {
                detail: "invalid tunnel secret".into(),
            })?;
            req.headers_mut().insert(BRIDGE_HEADER, value);
        }
        match tokio::time::timeout(
            Duration::from_secs(8),
            tokio_tungstenite::connect_async(req),
        )
        .await
        {
            Err(_) => Err(ClientError::Network {
                detail: "websocket connect timed out".into(),
            }),
            Ok(Ok((ws, _))) => Ok(ws),
            Ok(Err(WsError::Http(resp))) => {
                let body = resp
                    .body()
                    .as_deref()
                    .and_then(|b| serde_json::from_slice(b).ok())
                    .unwrap_or(Value::Null);
                Err(error_from_response(resp.status().as_u16(), &body))
            }
            Ok(Err(e)) => Err(ClientError::Network {
                detail: format!("websocket: {e}"),
            }),
        }
    }

    fn url(&self, path: &str) -> String {
        format!("{}/{}", self.base, path.trim_start_matches('/'))
    }

    async fn send<T: DeserializeOwned>(
        &self,
        mut req: reqwest::RequestBuilder,
    ) -> Result<T, ClientError> {
        if let Some(c) = &self.credential {
            req = req.bearer_auth(c.token());
        }
        let resp = req.send().await.map_err(net)?;
        let status = resp.status();
        let bytes = resp.bytes().await.map_err(net)?;
        if !status.is_success() {
            let body = serde_json::from_slice(&bytes).unwrap_or(Value::Null);
            return Err(error_from_response(status.as_u16(), &body));
        }
        serde_json::from_slice(&bytes).map_err(|e| ClientError::Network {
            detail: format!("invalid response: {e}"),
        })
    }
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
fn net(e: reqwest::Error) -> ClientError {
    ClientError::Network {
        detail: e.without_url().to_string(),
    }
}
