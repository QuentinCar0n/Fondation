//! Approvals extensions ask for (tier B `approval.request`) and the notices they raise.
//!
//! An extension runs outside any thread, so its approvals are not timeline cards: each one is
//! pushed live to the apps as a `DomainEvent::ExtensionNotice` (source `approval_request`,
//! sequence 0), listed by `GET /api/extensions/approvals`, and answered with
//! `POST /api/extensions/{id}/approvals/{request_id}` `{"approved": bool}`. The answer goes to
//! the extension (`Extension::on_approval`) and a notice `approval_resolved` lets the other
//! devices withdraw theirs. Kept in RAM: a daemon restart drops pending approvals.
//!
//! The use of a saved secret for an extension ([`crate::secrets`]) takes the same path with a
//! `secapr_...` id. Its answer may carry `decision` (`approve_once`, `approve_session`,
//! `approve_always`, `deny`) and goes to the secret request, not to the extension.

use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};

use fondation_protocol::{ApprovalDecision, DomainEvent};
use parking_lot::Mutex;
use serde::Serialize;
use tokio::sync::{broadcast, oneshot};

use crate::sys::now_ms;

/// Pending approvals kept at once; the oldest goes first beyond it.
const MAX_PENDING: usize = 64;

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct PendingApproval {
    pub request_id: String,
    pub extension_id: String,
    pub title: String,
    pub detail: String,
    pub created_at_ms: i64,
}

/// Pending extension approvals and the live channel their notices go out on.
pub struct ExtensionApprovals {
    live: Option<broadcast::Sender<(u64, DomainEvent)>>,
    pending: Mutex<Vec<PendingApproval>>,
    /// Secret requests waiting for their answer, by request id.
    waiting: Mutex<HashMap<String, oneshot::Sender<ApprovalDecision>>>,
    next: AtomicU64,
}

impl ExtensionApprovals {
    /// `live`: the runtime's event bus. `None` (tests) keeps the notices to the log.
    pub fn new(live: Option<broadcast::Sender<(u64, DomainEvent)>>) -> Self {
        Self {
            live,
            pending: Mutex::new(Vec::new()),
            waiting: Mutex::new(HashMap::new()),
            next: AtomicU64::new(1),
        }
    }

    fn push_live(&self, ev: DomainEvent) {
        if let Some(tx) = &self.live {
            // No subscriber (no app connected) is not an error.
            let _ = tx.send((0, ev));
        }
    }

    /// Pushes an app notice about `ext_id` (`extension_tripped`...).
    pub fn notify(&self, ext_id: &str, source: &str, message: &str) {
        tracing::info!(extension = %ext_id, source, "extension_notice");
        self.push_live(DomainEvent::ExtensionNotice {
            extension_id: ext_id.into(),
            source: source.into(),
            message: message.into(),
            request_id: None,
            detail: None,
        });
    }

    /// Records an approval and tells the apps. Returns its request id.
    pub fn request(&self, ext_id: &str, title: &str, detail: &str) -> String {
        let request_id = format!("extreq_{}", self.next.fetch_add(1, Ordering::SeqCst));
        self.open(ext_id, &request_id, title, detail);
        request_id
    }

    /// Asks with a given id and hands the answer to the caller instead of the extension.
    pub(crate) fn ask(
        &self,
        ext_id: &str,
        request_id: &str,
        title: &str,
        detail: &str,
    ) -> oneshot::Receiver<ApprovalDecision> {
        let (tx, rx) = oneshot::channel();
        self.waiting.lock().insert(request_id.to_string(), tx);
        self.open(ext_id, request_id, title, detail);
        rx
    }

    /// Nobody answered [`Self::ask`] in time.
    pub(crate) fn withdraw(&self, ext_id: &str, request_id: &str) {
        self.waiting.lock().remove(request_id);
        self.resolve(ext_id, request_id, false);
    }

    /// Hands `decision` to the secret request that waits for it. False when none does.
    pub(crate) fn answer_waiting(&self, request_id: &str, decision: ApprovalDecision) -> bool {
        match self.waiting.lock().remove(request_id) {
            Some(tx) => {
                let _ = tx.send(decision);
                true
            }
            None => false,
        }
    }

    fn open(&self, ext_id: &str, request_id: &str, title: &str, detail: &str) {
        {
            let mut p = self.pending.lock();
            if p.len() >= MAX_PENDING {
                let dropped = p.remove(0);
                self.waiting.lock().remove(&dropped.request_id);
            }
            p.push(PendingApproval {
                request_id: request_id.into(),
                extension_id: ext_id.into(),
                title: title.into(),
                detail: detail.into(),
                created_at_ms: now_ms(),
            });
        }
        tracing::info!(extension = %ext_id, request_id = %request_id, "extension_approval_requested");
        self.push_live(DomainEvent::ExtensionNotice {
            extension_id: ext_id.into(),
            source: "approval_request".into(),
            message: title.into(),
            request_id: Some(request_id.into()),
            detail: Some(detail.into()),
        });
    }

    pub fn pending(&self) -> Vec<PendingApproval> {
        self.pending.lock().clone()
    }

    /// Removes a pending approval of `ext_id`. `None` when there is none with this id.
    pub fn resolve(
        &self,
        ext_id: &str,
        request_id: &str,
        approved: bool,
    ) -> Option<PendingApproval> {
        let found = {
            let mut p = self.pending.lock();
            let i = p
                .iter()
                .position(|a| a.request_id == request_id && a.extension_id == ext_id)?;
            p.remove(i)
        };
        tracing::info!(extension = %ext_id, request_id, approved, "extension_approval_resolved");
        self.push_live(DomainEvent::ExtensionNotice {
            extension_id: ext_id.into(),
            source: "approval_resolved".into(),
            message: if approved { "approved" } else { "denied" }.into(),
            request_id: Some(request_id.into()),
            detail: None,
        });
        Some(found)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn request_goes_live_and_resolve_withdraws_it() {
        let (tx, mut rx) = broadcast::channel(8);
        let a = ExtensionApprovals::new(Some(tx));
        let id = a.request("dev.x", "Ping?", "once");
        let (seq, ev) = rx.try_recv().unwrap();
        assert_eq!(seq, 0);
        let v = serde_json::to_value(&ev).unwrap();
        assert_eq!(v["type"], "extension.notice");
        assert_eq!(v["source"], "approval_request");
        assert_eq!(v["request_id"], id.as_str());
        assert_eq!(a.pending().len(), 1);
        assert!(
            a.resolve("dev.other", &id, true).is_none(),
            "another extension's id"
        );
        assert_eq!(a.resolve("dev.x", &id, true).unwrap().title, "Ping?");
        assert!(a.pending().is_empty());
        let v = serde_json::to_value(rx.try_recv().unwrap().1).unwrap();
        assert_eq!(v["source"], "approval_resolved");
        assert_eq!(v["message"], "approved");
    }

    #[test]
    fn notify_pushes_a_notice() {
        let (tx, mut rx) = broadcast::channel(8);
        ExtensionApprovals::new(Some(tx)).notify("dev.x", "extension_tripped", "crashed");
        let v = serde_json::to_value(rx.try_recv().unwrap().1).unwrap();
        assert_eq!(v["source"], "extension_tripped");
        assert!(v.get("request_id").is_none());
    }
}
