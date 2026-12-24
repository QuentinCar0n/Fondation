//! The machine this app runs on joins the account in one step (`AccountStore.enrollLocalDaemon`):
//! the app reads the keys of its own daemon, signs them, and hands the daemon the account's root
//! to pin.

use crate::logic::machine_words::words;
use std::sync::Arc;

use reqwest::Method;
use serde_json::{Value, json};

use super::account::{AccountAuth, root_of};
use super::account_calls::{AccountError, PublicKeys};
use super::certs;
use crate::client::FondationClient;
use crate::logic::calls::DaemonCalls;

const TIMEOUT_MS: u64 = 60_000;

fn failed(text: &str) -> AccountError {
    AccountError::Invalid { text: text.into() }
}

/// The body of `POST v1/hosts/enroll`: what the daemon said of itself, with our signature.
fn enrollment(
    identity: Value,
    me: &str,
    sign: impl FnOnce(&[u8]) -> Vec<u8>,
) -> Result<Value, AccountError> {
    let keys = PublicKeys::of(&identity)
        .filter(|k| certs::host_id(&k.sign) == identity["host_id"].as_str().unwrap_or_default())
        .ok_or_else(|| failed(&words("This Mac's server did not answer.")))?;
    let id = certs::host_id(&keys.sign);
    let sig = sign(&certs::host_cert(&id, &keys.noise, &keys.sign, me));
    let mut body = identity;
    if let Some(o) = body.as_object_mut() {
        o.remove("host_id");
        o.remove("code");
        o.insert("cert_sig".into(), certs::b64(&sig).into());
    }
    Ok(body)
}

impl AccountAuth {
    async fn enroll(&self, daemon: &dyn DaemonCalls) -> Result<(), AccountError> {
        let not_ready = || failed("Sign in on an approved device first.");
        let (session, me) = self.signing_keys().await?;
        let devices = self.ask(Method::GET, "v1/devices", None).await?;
        // The root the daemon will trust is the one this device pinned.
        self.check_root(&session.account_id, &devices).await?;
        let (root, root_sign) = root_of(&devices).ok_or_else(not_ready)?;
        let my_id = me.device_id();
        let path = format!("/api/cloud/identity?purpose=enroll&bound={my_id}");
        let identity = daemon.call("GET", path, None, TIMEOUT_MS).await;
        let identity = serde_json::from_str(&identity.body).unwrap_or(Value::Null);
        let body = enrollment(identity, &my_id, |m| me.sign(m))?;
        let enrolled = self
            .ask(Method::POST, "v1/hosts/enroll", Some(body))
            .await?;
        let token = enrolled["host_token"]
            .as_str()
            .ok_or_else(|| failed("The machine could not be added."))?;
        let link = json!({"account_url": session.service_url, "host_token": token,
            "root_device_id": root, "root_sign_pub": certs::b64(&root_sign)});
        let path = "/api/cloud/link".to_string();
        let answer = daemon
            .call("POST", path, Some(link.to_string()), TIMEOUT_MS)
            .await;
        if answer.status == 200 {
            Ok(())
        } else {
            Err(failed(&words(
                "This Mac's server could not reach the relay.",
            )))
        }
    }
}

#[uniffi::export]
impl FondationClient {
    /// Adds the machine of the attached daemon to the account. Only on the machine itself: attach
    /// with `attach_local` first, since the daemon joins with its own API token only. Its state is
    /// at `GET /api/cloud/status`; `POST /api/cloud/enabled` and `/api/cloud/direct` with
    /// `{"enabled": bool}` turn the relay and the direct connections on and off.
    pub async fn account_enroll_this_machine(self: Arc<Self>) -> Result<(), AccountError> {
        let (auth, daemon) = (Arc::clone(&self.account), Arc::clone(&self));
        self.run_account(async move { auth.enroll(daemon.as_ref()).await })
            .await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::connect::certs::DeviceKeys;

    /// Written from `enrollLocalDaemon`.
    #[test]
    fn the_daemon_is_signed_only_when_its_keys_give_its_id() {
        let (me, host) = (
            DeviceKeys::generate().unwrap(),
            DeviceKeys::generate().unwrap(),
        );
        let id = certs::host_id(&host.sign_pub());
        let identity = |id: &str| {
            json!({"host_id": id, "code": "AAAA-BBBB", "name": "Studio", "pop_sig": "x",
                "noise_pub": certs::b64(&host.noise_pub()), "sign_pub": certs::b64(&host.sign_pub())})
        };
        let my_id = me.device_id();
        let body = enrollment(identity(&id), &my_id, |m| me.sign(m)).unwrap();
        assert!(body.get("host_id").is_none() && body.get("code").is_none());
        assert_eq!(
            (&body["name"], &body["pop_sig"]),
            (&json!("Studio"), &json!("x"))
        );
        let sig = certs::unb64(body["cert_sig"].as_str().unwrap()).unwrap();
        let statement = certs::host_cert(&id, &host.noise_pub(), &host.sign_pub(), &my_id);
        assert!(certs::verify(&me.sign_pub(), &statement, &sig));
        for bad in [identity("host_x"), Value::Null] {
            let e = enrollment(bad, &my_id, |_| panic!("signed")).unwrap_err();
            assert_eq!(e.to_string(), "This Mac's server did not answer.");
        }
    }
}
