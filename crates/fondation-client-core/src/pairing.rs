//! Pairing links, pending device approval and revocation.

use std::sync::Arc;

use fondation_auth::PairingPayload;
use serde_json::{Value, json};

use crate::client::{FondationClient, lock};
use crate::error::ClientError;
use crate::transport::{Credential, HttpTransport};

/// SecureStore keys.
pub(crate) const CURRENT_ENDPOINT_KEY: &str = "current_endpoint";
pub(crate) const CURRENT_ENV_KEY: &str = "current_env";

pub(crate) fn token_key(env: &str) -> String {
    format!("client_token:{env}")
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum PairOutcome {
    Paired {
        client_id: String,
    },
    PendingApproval {
        request_id: String,
        verification_code: String,
    },
}

/// A pairing waiting for the Mac's approval. The one-time secret stays in memory only.
/// Only one pending pairing is supported: a new `pair` replaces it.
pub(crate) struct PendingPairing {
    payload: PairingPayload,
    request_id: String,
}

fn net(detail: &str) -> ClientError {
    ClientError::Network {
        detail: detail.into(),
    }
}

#[uniffi::export]
impl FondationClient {
    // The link's endpoint is trusted as given (plain http over tailscale, by design).
    /// Redeems a `fondation://pair?...#secret=...` link.
    pub async fn pair(&self, link: String) -> Result<PairOutcome, ClientError> {
        let payload = PairingPayload::parse_uri(link.trim()).map_err(|_| ClientError::Server {
            code: 400,
            detail: "invalid pairing link".into(),
        })?;
        self.exchange(payload, None).await
    }

    /// Pairs with an address and a code typed by hand: the code is the one-time secret of a
    /// link, or the whole link. `address`: `192.0.2.7:7433` or a full URL.
    pub async fn pair_with_code(
        &self,
        address: String,
        code: String,
    ) -> Result<PairOutcome, ClientError> {
        let code = code.trim();
        if code.starts_with("fondation://pair?") {
            return self.pair(code.into()).await;
        }
        let invalid = || ClientError::Server {
            code: 400,
            detail: "Enter an address such as 192.168.1.100:7433.".into(),
        };
        let endpoint = typed_address(address).ok_or_else(invalid)?;
        let payload = PairingPayload {
            environment_id: String::new(),
            endpoint,
            host_pubkey_b64: String::new(),
            secret: code.into(),
        };
        self.exchange(payload, None).await
    }

    /// Polls a pairing that answered `PendingApproval`.
    pub async fn resume_pairing(&self, request_id: String) -> Result<PairOutcome, ClientError> {
        let payload = match lock(&self.pending_pairing).as_ref() {
            Some(p) if p.request_id == request_id => p.payload.clone(),
            _ => {
                return Err(ClientError::InvalidState {
                    detail: "no pending pairing for this request".into(),
                });
            }
        };
        self.exchange(payload, Some(request_id)).await
    }
}

/// `http://host:port` from what the user typed; an address without a scheme is plain http.
/// `None`: not an address.
#[uniffi::export]
pub fn typed_address(text: String) -> Option<String> {
    let t = text.trim();
    let full = if t.contains("://") {
        t.to_string()
    } else {
        format!("http://{t}")
    };
    let url = reqwest::Url::parse(&full).ok()?;
    if !matches!(url.scheme(), "http" | "https") || url.host_str()?.is_empty() {
        return None;
    }
    Some(crate::client::normalize(&full))
}

impl FondationClient {
    async fn exchange(
        &self,
        mut payload: PairingPayload,
        request_id: Option<String>,
    ) -> Result<PairOutcome, ClientError> {
        let transport = HttpTransport::new(&payload.endpoint, None)?;
        let mut body = json!({ "secret": payload.secret });
        if let Some(id) = &request_id {
            body["request_id"] = json!(id);
        }
        let resp: Result<Value, ClientError> = self
            .run(async move { transport.post_json("/api/pair/exchange", &body).await })
            .await;
        let resp = match resp {
            Ok(v) => v,
            Err(e) => {
                // A refusal (4xx, revoked) ends this pairing (denied, expired, bad link); a
                // network blip or a 5xx keeps it, so `resume_pairing` can retry.
                let transient = matches!(e, ClientError::Network { .. })
                    || matches!(e, ClientError::Server { code, .. } if code >= 500);
                if !transient {
                    *lock(&self.pending_pairing) = None;
                }
                return Err(e);
            }
        };
        if let Some(token) = resp.get("token").and_then(Value::as_str) {
            let Some(client_id) = resp.get("client_id").and_then(Value::as_str) else {
                return Err(net("unexpected pairing response"));
            };
            let client_id = client_id.to_string();
            if payload.environment_id.is_empty() {
                payload.environment_id = self.environment_of(&payload.endpoint, token).await;
            }
            let store = &self.platform.secure_store;
            // The other machines stay paired: this one joins them and becomes the current one.
            crate::machines::remember(
                &**store,
                crate::machines::PairedMachine {
                    environment_id: payload.environment_id.clone(),
                    endpoint: payload.endpoint.clone(),
                },
            );
            store.set(token_key(&payload.environment_id), token.to_string());
            store.set(CURRENT_ENDPOINT_KEY.into(), payload.endpoint.clone());
            store.set(CURRENT_ENV_KEY.into(), payload.environment_id.clone());
            let t = HttpTransport::new(
                &payload.endpoint,
                Some(Credential::ClientToken(token.to_string())),
            )?;
            *lock(&self.pending_pairing) = None;
            // Installed like any attach: the old stream stops, the cache identity moves to
            // the environment, and nothing of the previous daemon stays shown. A shell that
            // cannot be loaded now does not undo the pairing: `start()` retries.
            let key = payload.environment_id.clone();
            let wanted = vec![
                key.clone(),
                payload.endpoint.trim_end_matches('/').to_string(),
            ];
            if let Err(e) = self.attach_transport(Arc::new(t), key, wanted, None).await {
                tracing::warn!("paired, shell not loaded yet: {e}");
            }
            tracing::info!("paired");
            return Ok(PairOutcome::Paired { client_id });
        }
        let field = |k: &str| resp.get(k).and_then(Value::as_str).map(str::to_string);
        match (field("request_id"), field("verification_code")) {
            (Some(request_id), Some(verification_code)) => {
                *lock(&self.pending_pairing) = Some(PendingPairing {
                    payload,
                    request_id: request_id.clone(),
                });
                Ok(PairOutcome::PendingApproval {
                    request_id,
                    verification_code,
                })
            }
            _ => Err(net("unexpected pairing response")),
        }
    }

    /// The id of the machine a code was typed for: the link that names it was not there. Its
    /// address stands for it when it cannot be read, the token is spent by now.
    async fn environment_of(&self, endpoint: &str, token: &str) -> String {
        let read = async {
            let credential = Some(Credential::ClientToken(token.to_string()));
            let t = HttpTransport::new(endpoint, credential)?;
            self.run(async move { t.get_json::<Value>("/api/shell").await })
                .await
        };
        read.await
            .ok()
            .and_then(|v| {
                Some(
                    v.get("environment")?
                        .get("environment_id")?
                        .as_str()?
                        .to_string(),
                )
            })
            .filter(|id| !id.is_empty())
            .unwrap_or_else(|| crate::client::normalize(endpoint))
    }
}
