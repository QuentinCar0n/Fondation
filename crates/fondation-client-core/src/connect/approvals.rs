//! What an approved device may do for the account with its own signature: let another device or a
//! machine in, or take its access away (`AccountStore`). The keys that are signed are read again
//! from the service, and must give the code the user compared on the two screens: a service that
//! swaps them in between gets no signature.

use std::sync::Arc;

use reqwest::Method;
use serde_json::{Value, json};

use super::account::AccountAuth;
use super::account_calls::{AccountError, PublicKeys};
use super::certs;
use super::overview::{AccountHost, host_from};
use crate::client::FondationClient;

const DEVICE_MISMATCH: &str = "This device's keys do not match. Deny it.";
const REQUEST_MISMATCH: &str = "This request's key does not match. Reject it.";
const LINK_MISMATCH: &str = "This machine's keys do not match the code. Do not link it.";
const LINK_CODE: &str = "Enter the 8-character code shown by `fondationd connect link`.";

/// Keys of a machine, only when its id and the code on screen come from them.
fn checked_host(v: &Value, code: &str, message: &str) -> Result<PublicKeys, AccountError> {
    PublicKeys::of(v)
        .filter(|k| certs::host_id(&k.sign) == v["id"].as_str().unwrap_or_default())
        .filter(|k| k.code() == code)
        .ok_or_else(|| AccountError::mismatch(message))
}

/// An id of the service in a path.
fn id_part(id: &str) -> Result<&str, AccountError> {
    let plain = |c: char| c.is_ascii_alphanumeric() || matches!(c, '_' | '-');
    if id.is_empty() || !id.chars().all(plain) {
        return Err(AccountError::Invalid {
            text: "malformed id".into(),
        });
    }
    Ok(id)
}

/// `abcd efgh` as `ABCD-EFGH`; `None` unless it has 8 letters or digits.
#[uniffi::export]
pub fn link_code_text(typed: String) -> Option<String> {
    let code: String = typed
        .to_uppercase()
        .chars()
        .filter(|c| c.is_ascii_alphanumeric())
        .collect();
    (code.len() == 8).then(|| format!("{}-{}", &code[..4], &code[4..]))
}

fn link_code(typed: &str) -> Result<String, AccountError> {
    link_code_text(typed.into()).ok_or_else(|| AccountError::Invalid {
        text: LINK_CODE.into(),
    })
}

fn find<'a>(list: &'a Value, key: &str, id: &str) -> Option<&'a Value> {
    list[key].as_array()?.iter().find(|v| v["id"] == id)
}

impl AccountAuth {
    async fn post(&self, path: String, body: Value) -> Result<(), AccountError> {
        self.ask(Method::POST, &path, Some(body)).await.map(|_| ())
    }

    async fn approve_device(&self, id: &str, code: &str) -> Result<(), AccountError> {
        let raw = self.ask(Method::GET, "v1/devices", None).await?;
        let (_, me) = self.signing_keys().await?;
        let keys = find(&raw, "devices", id)
            .and_then(PublicKeys::of)
            .filter(|k| certs::device_id(&k.sign) == id && k.code() == code)
            .ok_or_else(|| AccountError::mismatch(DEVICE_MISMATCH))?;
        let sig = me.sign(&certs::device_cert(
            id,
            &keys.noise,
            &keys.sign,
            &me.device_id(),
        ));
        let path = format!("v1/devices/{}/approve", id_part(id)?);
        self.post(path, json!({ "cert_sig": certs::b64(&sig) }))
            .await
    }

    async fn revoke_device(&self, id: &str, at_s: i64) -> Result<(), AccountError> {
        let (_, me) = self.signing_keys().await?;
        let sig = me.sign(&certs::revocation(id, &me.device_id(), at_s));
        let path = format!("v1/devices/{}/revoke", id_part(id)?);
        self.post(
            path,
            json!({ "revocation_sig": certs::b64(&sig), "at": at_s }),
        )
        .await
    }

    /// The certificate of a machine, signed by this device.
    async fn host_cert(&self, id: &str, keys: &PublicKeys) -> Result<Value, AccountError> {
        let (_, me) = self.signing_keys().await?;
        let statement = certs::host_cert(id, &keys.noise, &keys.sign, &me.device_id());
        Ok(json!({ "cert_sig": certs::b64(&me.sign(&statement)) }))
    }

    async fn approve_request(&self, id: &str, code: &str) -> Result<(), AccountError> {
        let raw = self.ask(Method::GET, "v1/host-requests", None).await?;
        let mismatch = || AccountError::mismatch(REQUEST_MISMATCH);
        let request = find(&raw, "requests", id).ok_or_else(mismatch)?;
        let keys = checked_host(request, code, REQUEST_MISMATCH)?;
        let body = self.host_cert(id, &keys).await?;
        self.post(format!("v1/host-requests/{}/approve", id_part(id)?), body)
            .await
    }

    async fn link(&self, code: &str) -> Result<Value, AccountError> {
        self.ask(Method::GET, &format!("v1/host-links/{code}"), None)
            .await
    }
}

#[uniffi::export]
impl FondationClient {
    /// "Allow" on a device that waits. `code`: its `approval_code` as shown to the user.
    pub async fn account_approve_device(
        &self,
        device_id: String,
        code: String,
    ) -> Result<(), AccountError> {
        let auth = Arc::clone(&self.account);
        self.run_account(async move { auth.approve_device(&device_id, &code).await })
            .await
    }

    pub async fn account_deny_device(&self, device_id: String) -> Result<(), AccountError> {
        let auth = Arc::clone(&self.account);
        self.run_account(async move {
            auth.post(
                format!("v1/devices/{}/deny", id_part(&device_id)?),
                json!({}),
            )
            .await
        })
        .await
    }

    /// "Revoke app access": the device has to be approved again before it can connect.
    pub async fn account_revoke_device(&self, device_id: String) -> Result<(), AccountError> {
        let auth = Arc::clone(&self.account);
        let at_s = crate::cache::now_ms() / 1000;
        self.run_account(async move { auth.revoke_device(&device_id, at_s).await })
            .await
    }

    /// "Add machine" on a machine that asks to join. `code`: as shown to the user.
    pub async fn account_approve_request(
        &self,
        host_id: String,
        code: String,
    ) -> Result<(), AccountError> {
        let auth = Arc::clone(&self.account);
        self.run_account(async move { auth.approve_request(&host_id, &code).await })
            .await
    }

    pub async fn account_reject_request(&self, host_id: String) -> Result<(), AccountError> {
        let auth = Arc::clone(&self.account);
        self.run_account(async move {
            let path = format!("v1/host-requests/{}/reject", id_part(&host_id)?);
            auth.post(path, json!({})).await
        })
        .await
    }

    /// The machine that shows this code after `fondationd connect link`.
    pub async fn account_find_link(&self, typed: String) -> Result<AccountHost, AccountError> {
        let auth = Arc::clone(&self.account);
        self.run_account(async move {
            let code = link_code(&typed)?;
            let v = auth.link(&code).await?;
            checked_host(&v, &code, LINK_MISMATCH)?;
            host_from(&v).ok_or_else(|| AccountError::mismatch(LINK_MISMATCH))
        })
        .await
    }

    /// Adds the machine of `account_find_link` to the account, in one of its host spaces.
    pub async fn account_link_machine(&self, code: String) -> Result<(), AccountError> {
        let auth = Arc::clone(&self.account);
        self.run_account(async move {
            let code = link_code(&code)?;
            let v = auth.link(&code).await?;
            let keys = checked_host(&v, &code, LINK_MISMATCH)?;
            let id = v["id"].as_str().unwrap_or_default();
            let body = auth.host_cert(id, &keys).await?;
            auth.post(format!("v1/host-links/{code}/approve"), body)
                .await
        })
        .await
    }

    /// "Deregister server": the machine leaves the account and gives its space back. When the app
    /// is attached to it, the caller chooses another machine.
    pub async fn account_deregister(&self, host_id: String) -> Result<(), AccountError> {
        let auth = Arc::clone(&self.account);
        self.run_account(async move {
            let path = format!("v1/hosts/{}", id_part(&host_id)?);
            auth.ask(Method::DELETE, &path, None).await.map(|_| ())
        })
        .await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn link_codes_are_normalized() {
        assert_eq!(
            link_code_text("qybe bvnm".into()).as_deref(),
            Some("QYBE-BVNM")
        );
        assert_eq!(
            link_code_text(" QYBE-BVNM ".into()).as_deref(),
            Some("QYBE-BVNM")
        );
        for bad in ["", "QYBE-BVN", "QYBE-BVNMX", "éééééééé"] {
            assert_eq!(link_code_text(bad.into()), None, "{bad}");
        }
    }

    #[test]
    fn ids_stay_in_their_place() {
        assert!(id_part("dev_630dcd2966c4336691125448").is_ok());
        for bad in ["", "../auth", "a/b", "a?b", "a%2fb"] {
            assert!(id_part(bad).is_err(), "{bad}");
        }
    }
}
