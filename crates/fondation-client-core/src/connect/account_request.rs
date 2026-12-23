//! The generic calls of the account service, for the signed-in account. The core holds the
//! session: the app never sees a token, and a route that hands one out is refused here.

use std::sync::Arc;

use serde_json::Value;

use super::account::{AccountAuth, account_error, require_secure_url};
use crate::client::FondationClient;
use crate::error::ClientError;
use crate::request::{JsonCall, JsonResponse, QueryItem, RequestMethod, RequestOptions};
use crate::transfer::{ByteCall, BytesOptions, BytesResponse, RequestBody, Transfer};
use crate::transport::net;

/// Account routes the generic calls may reach. `/v1/auth/` gives out or ends sessions (the
/// typed calls do that, with the device key), `/v1/relay/` is the tunnel's.
fn check_route(path: &str) -> Result<(), ClientError> {
    let plain = path.to_ascii_lowercase();
    let closed = ["/v1/auth", "/v1/relay"]
        .iter()
        .any(|p| plain == *p || plain.starts_with(&format!("{p}/")));
    // An encoded letter must not hide the name of the group: `/v1/%61uth/refresh`.
    let group = plain
        .strip_prefix("/v1/")
        .and_then(|rest| rest.split('/').next());
    if closed || group.is_none_or(|g| g.is_empty() || g.contains('%')) {
        return Err(ClientError::bad_argument(
            "this account route has no generic call",
        ));
    }
    Ok(())
}

fn refusal(status: u16, bytes: &[u8]) -> ClientError {
    account_error(
        status,
        &serde_json::from_slice(bytes).unwrap_or(Value::Null),
    )
}

impl AccountAuth {
    /// Sends what `make` builds with the access token: refreshed before when it is out of date,
    /// and once more after a 401. The answer of a second 401 goes back as it is.
    async fn execute<F>(&self, make: F) -> Result<reqwest::Response, ClientError>
    where
        F: Fn(&reqwest::Client, &str) -> Result<reqwest::RequestBuilder, ClientError>,
    {
        let mut session = self.valid_session(true).await?;
        let account = session.account_id.clone();
        let mut retried = false;
        loop {
            require_secure_url(&session.service_url)?;
            let req = make(self.http(), &session.service_url)?.bearer_auth(&session.access_token);
            let resp = req.send().await.map_err(net)?;
            if resp.status() != reqwest::StatusCode::UNAUTHORIZED || retried {
                return Ok(resp);
            }
            retried = true;
            session = self.session_after_refusal(&session.access_token).await?;
            // Signed in as someone else meanwhile: this call was not theirs.
            if session.account_id != account {
                return Err(ClientError::Unauthorized);
            }
        }
    }
}

#[uniffi::export]
impl FondationClient {
    /// `request` for the account service, as the signed-in account: `/v1/...` routes except
    /// those under `/v1/auth/` and `/v1/relay/`. The core adds and refreshes the token.
    ///
    /// `Unauthorized`: not signed in, or the session ended (sign in again). `RootChanged`: as for
    /// the typed calls. A device that waits for approval gets the service's 403. The session of
    /// the attached daemon is not involved: this works without `attach`.
    pub async fn account_request(
        &self,
        method: RequestMethod,
        path: String,
        query: Vec<QueryItem>,
        body_json: Option<String>,
        options: RequestOptions,
    ) -> Result<JsonResponse, ClientError> {
        check_route(&path)?;
        let call = JsonCall::new(method, path, query, body_json, options)?;
        let auth = Arc::clone(&self.account);
        self.run(async move {
            let resp = auth.execute(|http, base| call.build(http, base)).await?;
            call.read(resp, refusal).await
        })
        .await
    }

    /// `request_bytes` for the account service (the account picture).
    pub async fn account_request_bytes(
        &self,
        method: RequestMethod,
        path: String,
        query: Vec<QueryItem>,
        body: Option<RequestBody>,
        options: BytesOptions,
        transfer: Option<Arc<Transfer>>,
    ) -> Result<BytesResponse, ClientError> {
        check_route(&path)?;
        let call = ByteCall::new(method, path, query, body, options, transfer)?;
        let auth = Arc::clone(&self.account);
        self.run(async move {
            call.run(auth.execute(|http, base| call.build(http, base)), refusal)
                .await
        })
        .await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn session_and_relay_routes_are_closed() {
        for ok in ["/v1/account", "/v1/devices/d1/revoke", "/v1/hosts"] {
            assert!(check_route(ok).is_ok(), "{ok}");
        }
        for bad in [
            "/v1/auth/refresh",
            "/v1/auth",
            "/v1/AUTH/logout",
            "/v1/%61uth/refresh",
            "/v1/relay/connect",
            "/healthz",
            "/v2/account",
        ] {
            assert!(check_route(bad).is_err(), "{bad}");
        }
    }
}
