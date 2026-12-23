//! The ways to sign in, all ending in the same session (`AccountStore.finishSignIn`): the code
//! of the e-mail, the link of the e-mail, and the one-time code GitHub's page brings back.

use std::sync::Arc;

use reqwest::Method;
use serde_json::{Map, Value, json};

use super::account::{AccountAuth, AccountSession, device_label, require_secure_url};
use super::account_calls::AccountError;
use crate::client::FondationClient;
use crate::error::ClientError;

/// The sign-in methods the service offers.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct AccountProviders {
    pub email: bool,
    pub apple: bool,
    pub github: bool,
    pub passkey: bool,
}

/// What to show before the service answers, or when it does not.
#[uniffi::export]
pub fn assumed_account_providers() -> AccountProviders {
    AccountProviders {
        email: true,
        apple: true,
        github: false,
        passkey: true,
    }
}

/// How the account lists this device, 80 characters at most.
fn device_name(given: Option<&str>, label: &str) -> String {
    given
        .map(str::trim)
        .filter(|n| !n.is_empty())
        .unwrap_or(label)
        .chars()
        .take(80)
        .collect()
}

impl AccountAuth {
    /// Sends the credential with the device block signed over it, then keeps the session.
    /// `credential`: what the proof of this device is bound to.
    pub(super) async fn sign_in(
        &self,
        service_url: &str,
        path: &str,
        mut body: Map<String, Value>,
        credential: &str,
        name: Option<&str>,
    ) -> Result<(), AccountError> {
        require_secure_url(service_url)?;
        let _g = self.hold().await;
        let keys = self.device_keys_locked()?;
        let (label, platform) = device_label();
        body.insert(
            "device".into(),
            keys.sign_in_payload(credential, &device_name(name, label), platform),
        );
        let v = self
            .ask_open(service_url, Method::POST, path, Some(&Value::Object(body)))
            .await?;
        let session = AccountSession::from_wire(service_url, &v, crate::cache::now_ms())?;
        self.keep_session_locked(&session).await?;
        tracing::info!(approved = session.approved(), "account sign-in done");
        Ok(())
    }
}

#[uniffi::export]
impl FondationClient {
    /// Which sign-in buttons to show.
    pub async fn account_providers(
        &self,
        service_url: String,
    ) -> Result<AccountProviders, AccountError> {
        let auth = Arc::clone(&self.account);
        self.run_account(async move {
            let v = auth
                .ask_open(&service_url, Method::GET, "v1/auth/providers", None)
                .await?;
            let on = |k: &str| v[k].as_bool().unwrap_or(false);
            Ok(AccountProviders {
                email: on("email"),
                apple: on("apple"),
                github: on("github"),
                passkey: on("passkey"),
            })
        })
        .await
    }

    /// Signs in with the token of the link in the e-mail (`fondation://auth/email?token=`). Only
    /// for a link the app waits for: anyone can send one.
    pub async fn account_sign_in_with_link(
        &self,
        service_url: String,
        token: String,
        device_name: Option<String>,
    ) -> Result<(), AccountError> {
        let auth = Arc::clone(&self.account);
        self.run_account(async move {
            let body = Map::from_iter([("token".into(), json!(token))]);
            auth.sign_in(
                &service_url,
                "v1/auth/email/verify",
                body,
                &token,
                device_name.as_deref(),
            )
            .await
        })
        .await
    }

    /// Signs in with the one-time code of `fondation://auth/github?code=`, after the app checked
    /// that its `state` is the nonce it sent.
    pub async fn account_sign_in_with_github(
        &self,
        service_url: String,
        code: String,
        device_name: Option<String>,
    ) -> Result<(), AccountError> {
        let auth = Arc::clone(&self.account);
        self.run_account(async move {
            let body = Map::from_iter([("code".into(), json!(code))]);
            auth.sign_in(
                &service_url,
                "v1/auth/exchange",
                body,
                &code,
                device_name.as_deref(),
            )
            .await
        })
        .await
    }
}

impl FondationClient {
    /// `run` for the calls that answer `AccountError`.
    pub(super) async fn run_account<T, F>(&self, fut: F) -> Result<T, AccountError>
    where
        T: Send + 'static,
        F: std::future::Future<Output = Result<T, AccountError>> + Send + 'static,
    {
        self.run(async move { Ok::<_, ClientError>(fut.await) })
            .await?
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn device_names_are_trimmed_and_bounded() {
        assert_eq!(device_name(Some("  Pixel 9 "), "label"), "Pixel 9");
        assert_eq!(device_name(Some("  "), "label"), "label");
        assert_eq!(device_name(None, "label"), "label");
        assert_eq!(device_name(Some(&"x".repeat(200)), "label").len(), 80);
    }
}
