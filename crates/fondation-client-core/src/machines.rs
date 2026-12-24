//! The machines this device is paired with. Each one gave its own token; one of them is the
//! current one, which `attach` and the next launch use. The list lives in the secure store with
//! the tokens, since a token is of no use without the place it is for.

use std::sync::Arc;

use serde::{Deserialize, Serialize};

use crate::client::{FondationClient, normalize};
use crate::error::{ClientError, error_from_bytes};
use crate::pairing::{CURRENT_ENDPOINT_KEY, CURRENT_ENV_KEY, token_key};
use crate::platform::SecureStore;
use crate::request::{JsonCall, JsonResponse, QueryItem, RequestMethod, RequestOptions};
use crate::transport::{Credential, HttpTransport};

const PAIRED_KEY: &str = "paired_machines";

/// A machine paired through a link.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct PairedMachine {
    pub environment_id: String,
    /// `http://192.0.2.7:7433`
    pub endpoint: String,
}

fn same_place(a: &str, b: &str) -> bool {
    normalize(a) == normalize(b)
}

/// With the current machine of an install made before there was a list.
fn paired(store: &dyn SecureStore) -> Vec<PairedMachine> {
    let mut list: Vec<PairedMachine> = store
        .get(PAIRED_KEY.into())
        .and_then(|v| serde_json::from_str(&v).ok())
        .unwrap_or_default();
    if let (Some(environment_id), Some(endpoint)) = (
        store.get(CURRENT_ENV_KEY.into()),
        store.get(CURRENT_ENDPOINT_KEY.into()),
    ) && list.iter().all(|m| m.environment_id != environment_id)
    {
        list.push(PairedMachine {
            environment_id,
            endpoint,
        });
    }
    list
}

fn save(store: &dyn SecureStore, list: &[PairedMachine]) {
    if list.is_empty() {
        store.remove(PAIRED_KEY.into());
    } else if let Ok(json) = serde_json::to_string(list) {
        store.set(PAIRED_KEY.into(), json);
    }
}

/// Keeps a machine just paired. Another machine that was at this place is gone: its token goes.
pub(crate) fn remember(store: &dyn SecureStore, machine: PairedMachine) {
    let mut list = paired(store);
    list.retain(|m| {
        let replaced = m.environment_id != machine.environment_id
            && same_place(&m.endpoint, &machine.endpoint);
        if replaced {
            store.remove(token_key(&m.environment_id));
        }
        !replaced && m.environment_id != machine.environment_id
    });
    list.push(machine);
    save(store, &list);
}

/// The machine is no longer paired: its token goes.
pub(crate) fn forget(store: &dyn SecureStore, environment_id: &str) {
    let mut list = paired(store);
    list.retain(|m| m.environment_id != environment_id);
    save(store, &list);
    store.remove(token_key(environment_id));
    if store.get(CURRENT_ENV_KEY.into()).as_deref() == Some(environment_id) {
        store.remove(CURRENT_ENV_KEY.into());
        store.remove(CURRENT_ENDPOINT_KEY.into());
    }
}

/// What a machine says at its address, without any token.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct MachineHealth {
    /// `None`: no answer.
    pub status: Option<u16>,
    /// Of the fondationd that runs there.
    pub version: Option<String>,
    /// Which machine it says it is.
    pub environment_id: Option<String>,
    /// Why there is no good answer, for the diagnosis.
    pub error: Option<String>,
}

async fn health(address: &str) -> Result<MachineHealth, reqwest::Error> {
    let http = reqwest::Client::builder()
        .timeout(std::time::Duration::from_secs(4))
        .build()?;
    let url = format!("{}/api/health", normalize(address));
    let answer = http.get(url).send().await?;
    let status = answer.status().as_u16();
    let body: serde_json::Value = answer.json().await.unwrap_or_default();
    Ok(MachineHealth {
        status: Some(status),
        version: body["daemon_version"].as_str().map(Into::into),
        environment_id: body["environment_id"].as_str().map(Into::into),
        error: (status != 200).then(|| format!("HTTP {status}")),
    })
}

#[uniffi::export]
impl FondationClient {
    /// `GET /api/health` of any address, 4 s at most. The address is not in the error.
    pub async fn machine_health(&self, address: String) -> MachineHealth {
        self.run(async move {
            Ok(health(&address).await.unwrap_or_else(|e| MachineHealth {
                error: Some(if e.is_timeout() {
                    "timed out".into()
                } else {
                    e.without_url().to_string()
                }),
                ..Default::default()
            }))
        })
        .await
        .unwrap_or_default()
    }

    /// The machines this device can attach to without a new pairing. Reads the secure store.
    pub fn paired_machines(&self) -> Vec<PairedMachine> {
        paired(&*self.platform.secure_store)
    }

    /// The call of [`FondationClient::request`] on a machine this device is paired with, the
    /// attached one or not: a setting written on every computer. It changes nothing of the
    /// client: a refusal (`Unauthorized`, `Revoked`) leaves the pairing there, the next attach
    /// says it. `InvalidState`: this device is not paired at `endpoint`, nothing is sent. Not for
    /// a machine reached through Fondation Connect only.
    pub async fn request_paired_machine(
        &self,
        endpoint: String,
        method: RequestMethod,
        path: String,
        query: Vec<QueryItem>,
        body_json: Option<String>,
        options: RequestOptions,
    ) -> Result<JsonResponse, ClientError> {
        let call = JsonCall::new(method, path, query, body_json, options)?;
        let store = &*self.platform.secure_store;
        let known = paired(store)
            .into_iter()
            .find(|m| same_place(&m.endpoint, &endpoint));
        let Some((machine, token)) = known.and_then(|m| {
            let token = store.get(token_key(&m.environment_id))?;
            Some((m, token))
        }) else {
            return Err(ClientError::invalid_state("not paired with this machine"));
        };
        let credential = Some(Credential::ClientToken(token));
        let transport = HttpTransport::new(&machine.endpoint, credential)?;
        self.run(async move {
            let resp = transport
                .execute(|http, base| call.build(http, base))
                .await?;
            call.read(resp, error_from_bytes).await
        })
        .await
    }

    /// Size of the offline copies (the last lists and threads of every machine), in bytes.
    pub fn offline_copies_bytes(&self) -> u64 {
        self.cache.as_ref().map_or(0, |c| c.bytes())
    }

    /// Removes the offline copies of every machine. What is on screen stays, and is copied again
    /// as it changes.
    pub fn clear_offline_copies(&self) {
        if let Some(cache) = &self.cache {
            cache.delete_env_prefix("");
        }
    }

    /// Makes a paired machine the current one, for `attach(endpoint, null)` and the next launch.
    /// `false`: this device is not paired there, nothing changes.
    pub fn use_paired_machine(&self, endpoint: String) -> bool {
        let store = &*self.platform.secure_store;
        let list = paired(store);
        let Some(m) = list.iter().find(|m| same_place(&m.endpoint, &endpoint)) else {
            return false;
        };
        store.set(CURRENT_ENV_KEY.into(), m.environment_id.clone());
        store.set(CURRENT_ENDPOINT_KEY.into(), m.endpoint.clone());
        // The one that was current stays paired, also when it was never in the list.
        save(store, &list);
        true
    }

    /// The same machine answers at another address (`http://host:port`): its token moves with it.
    /// `false`: no machine is paired at `from`, another one is known at `to`, or what answers there
    /// is not this machine. The token never goes to an address that was not checked.
    pub async fn move_paired_machine(&self, from: String, to: String) -> bool {
        let store = Arc::clone(&self.platform.secure_store);
        let list = paired(&*store);
        let taken = |m: &PairedMachine| same_place(&m.endpoint, &to);
        if !same_place(&from, &to) && list.iter().any(taken) {
            return false;
        }
        let Some(id) = list
            .into_iter()
            .find(|m| same_place(&m.endpoint, &from))
            .map(|m| m.environment_id)
        else {
            return false;
        };
        if self
            .machine_health(to.clone())
            .await
            .environment_id
            .as_ref()
            != Some(&id)
        {
            return false;
        }
        // Read again: another pairing may have ended meanwhile.
        let mut list = paired(&*store);
        let Some(m) = list.iter_mut().find(|m| m.environment_id == id) else {
            return false;
        };
        m.endpoint = normalize(&to);
        if store.get(CURRENT_ENV_KEY.into()).as_ref() == Some(&id) {
            store.set(CURRENT_ENDPOINT_KEY.into(), m.endpoint.clone());
        }
        save(&*store, &list);
        true
    }

    /// "Remove from this device": the token and what is cached from the machine go. The machine
    /// itself still lists this device until it is revoked there.
    pub fn forget_paired_machine(&self, endpoint: String) {
        let store = &*self.platform.secure_store;
        let found = paired(store)
            .into_iter()
            .find(|m| same_place(&m.endpoint, &endpoint));
        if let Some(m) = found {
            forget(store, &m.environment_id);
            self.forget_cached(&m.environment_id, false);
            self.visits.forget(&m.environment_id);
        }
        self.forget_cached(&normalize(&endpoint), false);
    }
}
