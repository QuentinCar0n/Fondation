//! Active threads past the ones `/api/shell` carries (`SHELL_ACTIVE_LIMIT`, 1000): the shell does
//! not say that it left some out, so when it carries exactly that many the rest is read with
//! `/api/shell/active` and appended. Rules of `FondationAPI+ActiveThreads.swift`.

use std::collections::HashSet;
use std::sync::Arc;

use fondation_protocol::ThreadSummary;
use serde::Deserialize;

use crate::client::{FondationClient, lock};
use crate::ffi_types::{ShellView, ThreadView};
use crate::transport::HttpTransport;

const SHELL_CAP: usize = 1000;
const PAGE: usize = 500;
/// Safety stop.
const MAX_PAGES: usize = 100;

#[derive(Deserialize)]
struct ActivePage {
    threads: Vec<ThreadSummary>,
    #[serde(default)]
    total: Option<u64>,
}

/// The offset of the next page; `None` when an empty page, the total or a short page ends it.
fn next_offset(offset: usize, received: usize, total: Option<u64>) -> Option<usize> {
    if received == 0 {
        return None;
    }
    let next = offset + received;
    let more = match total {
        Some(t) => (next as u64) < t,
        None => received == PAGE,
    };
    more.then_some(next)
}

/// Appends the threads that `list` does not hold yet.
fn append(list: &mut Vec<ThreadView>, more: impl IntoIterator<Item = ThreadView>) {
    let mut seen: HashSet<String> = list.iter().map(|t| t.id.clone()).collect();
    list.extend(more.into_iter().filter(|t| seen.insert(t.id.clone())));
}

impl FondationClient {
    /// A thread was closed (archived, settled, deleted), or is active again.
    pub(crate) fn note_closed(&self, thread_id: &str, closed: bool) {
        let mut ids = lock(&self.closed);
        if closed {
            ids.insert(thread_id.into());
        } else {
            ids.remove(thread_id);
        }
    }

    /// Completes `view`. A page that fails ends the run: the threads known before stay listed, so
    /// a list never loses them to a passing error. Those closed since are left out.
    pub(crate) async fn load_other_threads(
        &self,
        transport: &Arc<HttpTransport>,
        view: &mut ShellView,
    ) {
        // This list is newer than what was closed until now.
        let before = lock(&self.closed).clone();
        let whole = || lock(&self.closed).retain(|id| !before.contains(id));
        if view.active_threads.len() < SHELL_CAP {
            return whole();
        }
        let mut offset = view.active_threads.len();
        for _ in 0..MAX_PAGES {
            let path = format!("/api/shell/active?offset={offset}&limit={PAGE}");
            let t = Arc::clone(transport);
            let page: Result<ActivePage, _> =
                self.authed(async move { t.get_json(&path).await }).await;
            match page {
                Ok(p) => {
                    let received = p.threads.len();
                    append(
                        &mut view.active_threads,
                        p.threads.iter().map(ThreadView::from),
                    );
                    match next_offset(offset, received, p.total) {
                        Some(next) => offset = next,
                        None => return whole(),
                    }
                }
                Err(e) => {
                    tracing::warn!("active threads past the shell not loaded: {e}");
                    let known = self.shell().filter(|s| s.environment == view.environment);
                    let closed = lock(&self.closed).clone();
                    let known = known.into_iter().flat_map(|s| s.active_threads);
                    append(
                        &mut view.active_threads,
                        known.filter(|t| !closed.contains(&t.id)),
                    );
                    return;
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn paging_ends_at_the_total_or_at_a_short_page() {
        assert_eq!(next_offset(1000, 500, Some(1700)), Some(1500));
        assert_eq!(next_offset(1500, 200, Some(1700)), None);
        assert_eq!(next_offset(1000, 500, None), Some(1500));
        assert_eq!(next_offset(1000, 499, None), None);
        assert_eq!(next_offset(1000, 0, Some(9999)), None);
    }

    #[test]
    fn a_thread_is_listed_once() {
        let t = |id: &str| ThreadView {
            id: id.into(),
            ..Default::default()
        };
        let mut list = vec![t("a"), t("b")];
        append(&mut list, [t("b"), t("c"), t("c")]);
        let ids: Vec<_> = list.iter().map(|t| t.id.as_str()).collect();
        assert_eq!(ids, ["a", "b", "c"]);
    }
}
