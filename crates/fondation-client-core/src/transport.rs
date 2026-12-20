use std::time::Duration;

use serde::de::DeserializeOwned;
use serde_json::Value;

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
    credential: Option<Credential>,
    http: reqwest::Client,
}

impl HttpTransport {
    pub fn new(base_url: &str, credential: Option<Credential>) -> Result<Self, ClientError> {
        let http = reqwest::Client::builder()
            .timeout(Duration::from_secs(8))
            .build()
            .map_err(net)?;
        Ok(Self {
            base: base_url.trim_end_matches('/').to_string(),
            credential,
            http,
        })
    }

    pub async fn get_json<T: DeserializeOwned>(&self, path: &str) -> Result<T, ClientError> {
        self.send(self.http.get(self.url(path))).await
    }

    #[allow(dead_code)] // used by the dispatch calls of the next tasks
    pub async fn post_json<T: DeserializeOwned>(
        &self,
        path: &str,
        body: &Value,
    ) -> Result<T, ClientError> {
        self.send(self.http.post(self.url(path)).json(body)).await
    }

    pub fn same_base(&self, other: &HttpTransport) -> bool {
        self.base == other.base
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

/// Never includes the URL: it can carry nothing secret today, but keep error text minimal.
fn net(e: reqwest::Error) -> ClientError {
    ClientError::Network {
        detail: e.without_url().to_string(),
    }
}
