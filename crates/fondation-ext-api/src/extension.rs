//! The `Extension` trait and the handle an extension gets on the host.
//!
//! The host (the daemon) implements [`HostServices`]; each extension sees it only through a
//! [`HostHandle`] scoped to its id: kv keys under `ext/{id}/`, its own data folder, and the
//! shared services of [`Slots`].

use std::future::Future;
use std::path::PathBuf;
use std::pin::Pin;
use std::sync::Arc;

use serde_json::Value;
use tokio_util::sync::CancellationToken;

use crate::{Hooks, Manifest, Slots};

/// A host answer that waits for the user.
pub type HostFuture = Pin<Box<dyn Future<Output = Result<Value, String>> + Send>>;

/// What the daemon offers every extension. Implemented once by the runtime.
pub trait HostServices: Send + Sync {
    fn kv_get(&self, key: &str) -> Result<Option<Value>, String>;
    fn kv_put(&self, key: &str, value: &Value) -> Result<(), String>;
    /// The daemon's data folder.
    fn data_dir(&self) -> PathBuf;
    /// Shared services set at assembly time (Connect info, presence...).
    fn slots(&self) -> &Slots;
    /// Adds a dynamic tool item to a thread's timeline (tier B `timeline.emit`).
    fn emit_timeline_item(&self, _thread_id: &str, _item: &Value) -> Result<(), String> {
        Err("timeline items are not supported by this host".into())
    }
    /// Asks the user to approve something, on the same card path as agent approvals (tier B
    /// `approval.request`). Returns the request id.
    fn request_approval(
        &self,
        _ext_id: &str,
        _title: &str,
        _detail: &str,
    ) -> Result<String, String> {
        Err("approvals are not supported by this host".into())
    }
    /// Asks to use a secret saved in a password manager (tier B `secret.request`).
    fn request_secret(&self, _ext_id: &str, _ask: Value) -> HostFuture {
        Box::pin(async { Err("secrets are not supported by this host".into()) })
    }
    /// Shows an app notice about an extension (`source`: `extension_tripped`...).
    fn notify(&self, _ext_id: &str, _source: &str, _message: &str) {}
}

/// An extension's view of the host.
#[derive(Clone)]
pub struct HostHandle {
    ext_id: String,
    host: Arc<dyn HostServices>,
}

impl HostHandle {
    pub fn new(ext_id: impl Into<String>, host: Arc<dyn HostServices>) -> Self {
        Self {
            ext_id: ext_id.into(),
            host,
        }
    }

    pub fn ext_id(&self) -> &str {
        &self.ext_id
    }

    /// The kv prefix of this extension (`ext/{id}/`).
    pub fn kv_prefix(&self) -> String {
        format!("ext/{}/", self.ext_id)
    }

    fn check_key(&self, key: &str) -> Result<(), String> {
        if key.starts_with(&self.kv_prefix()) && key.len() > self.kv_prefix().len() {
            Ok(())
        } else {
            Err(format!("kv key {key:?} is outside {}", self.kv_prefix()))
        }
    }

    /// Reads a kv value under `ext/{id}/`. Any other key is refused.
    pub fn kv_get(&self, key: &str) -> Result<Option<Value>, String> {
        self.check_key(key)?;
        self.host.kv_get(key)
    }

    /// Writes a kv value under `ext/{id}/`. Any other key is refused.
    pub fn kv_put(&self, key: &str, value: &Value) -> Result<(), String> {
        self.check_key(key)?;
        self.host.kv_put(key, value)
    }

    /// The extension's own folder: `<data dir>/extensions/<id>`.
    pub fn data_dir(&self) -> PathBuf {
        self.host.data_dir().join("extensions").join(&self.ext_id)
    }

    /// The daemon's data folder (bundled extensions that keep their historical files there).
    pub fn host_data_dir(&self) -> PathBuf {
        self.host.data_dir()
    }

    pub fn services(&self) -> &Slots {
        self.host.slots()
    }

    pub fn emit_timeline_item(&self, thread_id: &str, item: &Value) -> Result<(), String> {
        self.host.emit_timeline_item(thread_id, item)
    }

    pub fn request_approval(&self, title: &str, detail: &str) -> Result<String, String> {
        self.host.request_approval(&self.ext_id, title, detail)
    }

    /// Asks to use a secret saved in a password manager. The user approves the use (once, for
    /// this session or always); the extension gets the path of an owner-only file, never the
    /// value in an answer. `ask`: `label`, `reason`, and optionally `url`, `item`, `fields`
    /// (`name`, `label`, `secret`) and `timeoutMs`.
    ///
    /// `status` of the answer: `approved` (with `file`, or `files` by field name), `declined`,
    /// `timed_out`, `not_found`, `source_unavailable`, `use_manager`, `choose_item` or
    /// `site_mismatch`.
    pub fn request_secret(&self, ask: Value) -> HostFuture {
        self.host.request_secret(&self.ext_id, ask)
    }

    pub fn notify(&self, source: &str, message: &str) {
        self.host.notify(&self.ext_id, source, message)
    }
}

/// An extension the daemon hosts: bundled (tier A, in process) or out of process (tier B,
/// through the process adapter).
pub trait Extension: Send + Sync {
    fn manifest(&self) -> &Manifest;

    /// Routes, relative to the mount point. Mounted at `/ext/{id}` and at each of the
    /// manifest's `legacy_routes`. Answer 404 `extension_disabled` while disabled.
    fn router(&self, _host: HostHandle) -> Option<axum::Router> {
        None
    }

    /// `(full path, JSON body)` served with 200 while the extension is disabled, so an older
    /// app that polls this route hides its entry instead of showing an error.
    fn legacy_status_stub(&self) -> Option<(String, Value)> {
        None
    }

    /// Guards, session MCP providers, listeners. Called once at registration.
    fn hooks(&self, _host: &HostHandle, _hooks: &mut Hooks) {}

    /// Called when the extension becomes enabled (at registration or on toggle). `cancel` is
    /// cancelled when it is disabled.
    fn start(&self, _host: HostHandle, _cancel: CancellationToken) {}

    /// Called when the extension is disabled, after `cancel` is cancelled.
    fn stop(&self) {}

    /// The user answered an approval this extension asked for (`HostHandle::request_approval`).
    fn on_approval(&self, _request_id: &str, _approved: bool) {}

    /// `running`, `stopped` or `tripped` for `/api/extensions`. In-process extensions follow
    /// their enabled state; the process adapter reports its own.
    fn run_state(&self, enabled: bool) -> &'static str {
        if enabled { "running" } else { "stopped" }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use parking_lot::Mutex;
    use std::collections::HashMap;

    #[derive(Default)]
    struct MemHost {
        kv: Mutex<HashMap<String, Value>>,
        slots: Slots,
    }

    impl HostServices for MemHost {
        fn kv_get(&self, key: &str) -> Result<Option<Value>, String> {
            Ok(self.kv.lock().get(key).cloned())
        }
        fn kv_put(&self, key: &str, value: &Value) -> Result<(), String> {
            self.kv.lock().insert(key.into(), value.clone());
            Ok(())
        }
        fn data_dir(&self) -> PathBuf {
            PathBuf::from("/data")
        }
        fn slots(&self) -> &Slots {
            &self.slots
        }
    }

    #[test]
    fn kv_outside_prefix_is_refused() {
        let h = HostHandle::new("dev.fondation.echo", Arc::new(MemHost::default()));
        assert!(h.kv_put("core/ext/x/enabled", &Value::Bool(true)).is_err());
        assert!(h.kv_get("ext/dev.fondation.other/state").is_err());
        assert!(h.kv_get("ext/dev.fondation.echo/").is_err());
        h.kv_put("ext/dev.fondation.echo/pings", &Value::from(1))
            .unwrap();
        assert_eq!(
            h.kv_get("ext/dev.fondation.echo/pings").unwrap(),
            Some(Value::from(1))
        );
        assert_eq!(
            h.data_dir(),
            PathBuf::from("/data/extensions/dev.fondation.echo")
        );
    }
}
