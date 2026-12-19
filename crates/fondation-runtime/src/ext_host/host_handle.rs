//! The daemon's implementation of [`HostServices`], backed by the store.

use std::path::PathBuf;
use std::sync::Arc;

use fondation_ext_api::{HostServices, Slots};

use super::approvals::ExtensionApprovals;
use fondation_store::FondationStore;
use serde_json::Value;

fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

/// Host services of the daemon: kv in the store, the store's data folder, shared slots,
/// approvals and notices (pushed live when built [`StoreHost::with_approvals`]).
pub struct StoreHost {
    store: Arc<FondationStore>,
    slots: Slots,
    approvals: Arc<ExtensionApprovals>,
}

impl StoreHost {
    pub fn new(store: Arc<FondationStore>) -> Self {
        Self::with_approvals(store, Arc::new(ExtensionApprovals::new(None)))
    }

    pub fn with_approvals(store: Arc<FondationStore>, approvals: Arc<ExtensionApprovals>) -> Self {
        Self {
            store,
            slots: Slots::default(),
            approvals,
        }
    }
}

impl HostServices for StoreHost {
    fn kv_get(&self, key: &str) -> Result<Option<Value>, String> {
        self.store.get_kv(key).map_err(|e| e.to_string())
    }

    fn kv_put(&self, key: &str, value: &Value) -> Result<(), String> {
        self.store
            .put_kv(key, value, now_ms())
            .map_err(|e| e.to_string())
    }

    fn data_dir(&self) -> PathBuf {
        self.store.data_dir().to_path_buf()
    }

    fn slots(&self) -> &Slots {
        &self.slots
    }

    fn request_approval(&self, ext_id: &str, title: &str, detail: &str) -> Result<String, String> {
        Ok(self.approvals.request(ext_id, title, detail))
    }

    fn notify(&self, ext_id: &str, source: &str, message: &str) {
        self.approvals.notify(ext_id, source, message);
    }
}

pub(crate) fn now_epoch_ms() -> i64 {
    now_ms()
}
