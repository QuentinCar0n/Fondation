//! The heaviest store reads of the HTTP routes and WebSocket frames, run on the blocking pool
//! (audit PERF1): a large shell or a page of a long thread no longer holds a tokio worker while
//! SQLite reads and decodes it. The reads themselves use the store's read connections, so they
//! never wait for a write either.

use std::sync::Arc;

use fondation_protocol::{ShellSnapshot, TimelinePage};
use fondation_store::StoreError;

use crate::FondationRuntime;

/// [`fondation_store::FondationStore::get_shell_snapshot`] off the async runtime.
pub(crate) async fn shell(rt: &Arc<FondationRuntime>) -> Result<ShellSnapshot, String> {
    let rt = Arc::clone(rt);
    blocking(move || rt.store.get_shell_snapshot(rt.descriptor())).await
}

/// [`fondation_store::FondationStore::get_thread_page`] off the async runtime.
pub(crate) async fn thread_page(
    rt: &Arc<FondationRuntime>,
    thread_id: String,
    before_ordinal: Option<u64>,
    limit: u32,
) -> Result<TimelinePage, String> {
    let rt = Arc::clone(rt);
    blocking(move || rt.store.get_thread_page(&thread_id, before_ordinal, limit)).await
}

/// Errors keep the store's text, as the handlers answered before.
async fn blocking<T: Send + 'static>(
    read: impl FnOnce() -> Result<T, StoreError> + Send + 'static,
) -> Result<T, String> {
    match tokio::task::spawn_blocking(read).await {
        Ok(result) => result.map_err(|e| e.to_string()),
        Err(e) => Err(format!("store read failed: {e}")),
    }
}
