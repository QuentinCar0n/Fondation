//! The machines this device is paired with. Each one gave its own token; one of them is the
//! current one, which `attach` and the next launch use. The list lives in the secure store with
//! the tokens, since a token is of no use without the place it is for.

use serde::{Deserialize, Serialize};

use crate::client::{FondationClient, normalize};
use crate::pairing::{CURRENT_ENDPOINT_KEY, CURRENT_ENV_KEY, token_key};
use crate::platform::SecureStore;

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

#[uniffi::export]
impl FondationClient {
    /// The machines this device can attach to without a new pairing. Reads the secure store.
    pub fn paired_machines(&self) -> Vec<PairedMachine> {
        paired(&*self.platform.secure_store)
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
    /// `false`: no machine is paired at `from`, or another one already is at `to`.
    pub fn move_paired_machine(&self, from: String, to: String) -> bool {
        let store = &*self.platform.secure_store;
        let mut list = paired(store);
        let taken = |m: &PairedMachine| same_place(&m.endpoint, &to);
        if !same_place(&from, &to) && list.iter().any(taken) {
            return false;
        }
        let Some(m) = list.iter_mut().find(|m| same_place(&m.endpoint, &from)) else {
            return false;
        };
        m.endpoint = normalize(&to);
        if store.get(CURRENT_ENV_KEY.into()).as_deref() == Some(&m.environment_id) {
            store.set(CURRENT_ENDPOINT_KEY.into(), m.endpoint.clone());
        }
        save(store, &list);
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
