//! The last failures of the app, for a report (`FondationLog.swift`): what failed and the kind of
//! error, never what it was about.

use std::collections::VecDeque;
use std::sync::Mutex;

use serde_json::{Value, json};

use super::records::iso;
use crate::client::lock;

const KEPT: usize = 300;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ClientLogCategory {
    Network,
    Sync,
    Pairing,
    Notifications,
    Persistence,
    Diagnostics,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ClientLogEntry {
    pub at_ms: i64,
    pub category: ClientLogCategory,
    pub is_error: bool,
    /// "GET /api/threads/:id", "cache.write".
    pub operation: String,
    /// "HTTP 500", or the kind of the error ("SocketTimeoutException"). Never its message, which
    /// can quote a file or a text.
    pub detail: String,
}

impl ClientLogEntry {
    pub(crate) fn json(&self) -> Value {
        json!({"date": iso(self.at_ms), "category": format!("{:?}", self.category).to_lowercase(),
            "level": if self.is_error { "error" } else { "notice" },
            "operation": self.operation, "detail": self.detail})
    }
}

/// The last 300 entries, in memory. One for the app.
#[derive(Default, uniffi::Object)]
pub struct ClientLog {
    entries: Mutex<VecDeque<ClientLogEntry>>,
}

#[uniffi::export]
impl ClientLog {
    #[uniffi::constructor]
    pub fn new() -> Self {
        Self::default()
    }

    /// A cancellation is not a failure: do not give it.
    pub fn add(&self, entry: ClientLogEntry) {
        let mut entries = lock(&self.entries);
        if entries.len() == KEPT {
            entries.pop_front();
        }
        entries.push_back(entry);
    }

    /// A call to the machine. Kept when no answer came (`status` 0, `error_kind` says why), and for
    /// 401 and 500 or more.
    pub fn add_call(
        &self,
        method: String,
        path: String,
        status: u16,
        error_kind: Option<String>,
        now_ms: i64,
    ) {
        if status != 0 && status != 401 && status < 500 {
            return;
        }
        self.add(ClientLogEntry {
            at_ms: now_ms,
            category: ClientLogCategory::Network,
            is_error: true,
            operation: format!("{} {}", method.to_uppercase(), masked_path(&path)),
            detail: match status {
                0 => error_kind.unwrap_or("unreachable".into()),
                code => format!("HTTP {code}"),
            },
        });
    }

    /// The oldest first.
    pub fn recent(&self) -> Vec<ClientLogEntry> {
        lock(&self.entries).iter().cloned().collect()
    }
}

/// A path for a log: a part that may be an id becomes `:id`; no query.
fn masked_path(path: &str) -> String {
    let path = path.split(['?', '#']).next().unwrap_or_default();
    let mask = |part: &str| {
        let plain = |b: u8| b.is_ascii_alphabetic() || b"-_.".contains(&b);
        if part.len() <= 32 && part.bytes().all(plain) {
            part.to_string()
        } else {
            ":id".into()
        }
    };
    let parts: Vec<_> = path
        .split('/')
        .filter(|p| !p.is_empty())
        .map(mask)
        .collect();
    format!("/{}", parts.join("/"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn log_path_masks_ids() {
        assert_eq!(
            masked_path("/api/threads/3f2a9c1e-77aa-4b1e-9d1f-2b7c1a0e9f11/messages?q=secret"),
            "/api/threads/:id/messages"
        );
        assert_eq!(
            masked_path("/api/kv/diagnostics.crash-reports"),
            "/api/kv/diagnostics.crash-reports"
        );
        assert_eq!(masked_path("/api/files/123"), "/api/files/:id");
    }

    #[test]
    fn failures_land_in_the_ring_without_details() {
        let log = ClientLog::new();
        let call = |status, kind: Option<&str>| {
            let path = "/api/x".to_string();
            log.add_call("get".into(), path, status, kind.map(Into::into), 0)
        };
        for ok in [200, 304, 404, 403] {
            call(ok, None);
        }
        assert!(log.recent().is_empty());
        call(503, None);
        call(401, None);
        call(0, Some("ConnectException"));
        let details: Vec<_> = log.recent().into_iter().map(|e| e.detail).collect();
        assert_eq!(details, ["HTTP 503", "HTTP 401", "ConnectException"]);
        assert_eq!(log.recent()[0].operation, "GET /api/x");
        for _ in 0..400 {
            call(500, None);
        }
        assert_eq!(log.recent().len(), KEPT);
        assert!(log.recent().iter().all(|e| e.detail == "HTTP 500"));
    }
}
