//! Active threads past the ones the shell carries (`FondationAPI+ActiveThreads.swift`). The shell
//! holds at most 1000 and does not say how many exist: at the cap, the rest is read from
//! `/api/shell/active` and shown after them.

use std::collections::HashSet;

use serde::de::DeserializeOwned;
use serde_json::Value;

use crate::logic::calls::DaemonCalls;
use crate::logic::swift;

/// Most active threads `/api/shell` carries.
pub const SHELL_CAP: usize = 1000;
pub const PAGE_SIZE: usize = 500;
/// Safety stop: 100 pages past the shell.
pub const MAX_PAGES: usize = 100;

/// A thread of any type, named by its id.
pub trait HasId {
    fn id(&self) -> &str;
}

impl HasId for fondation_protocol::ThreadSummary {
    fn id(&self) -> &str {
        &self.id
    }
}

/// The offset of the next page; `None` when done: an empty page, the total reached, or (no total
/// given) a short page.
pub fn next_offset(
    offset: usize,
    received: usize,
    limit: usize,
    total: Option<u64>,
) -> Option<usize> {
    if received == 0 {
        return None;
    }
    let next = offset + received;
    let more = match total {
        Some(t) => (next as u64) < t,
        None => received >= limit,
    };
    more.then_some(next)
}

/// The shell's threads, then the paged ones, each once, without those closed since.
pub fn merge<T: HasId + Clone>(shell: &[T], extras: &[T], closed: &HashSet<String>) -> Vec<T> {
    let mut seen: HashSet<&str> = shell.iter().map(HasId::id).collect();
    let mut out = shell.to_vec();
    out.extend(
        extras
            .iter()
            .filter(|t| !closed.contains(t.id()) && seen.insert(t.id()))
            .cloned(),
    );
    out
}

/// The active threads of one machine.
pub struct ActivePaging<T> {
    base: Option<Vec<T>>,
    extras: Vec<T>,
    running: bool,
    /// A shell came during a run: run once more.
    rerun: bool,
    /// Bumped when the paged threads no longer apply (another machine, a shell under the cap): a
    /// run started before changes nothing.
    generation: u64,
}

/// A run to do: read the pages from `offset`, then call `finish`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PagingRun {
    pub offset: usize,
    generation: u64,
}

/// The pages of a run. `complete`: read to the end.
#[derive(Debug, Clone)]
pub struct Pages<T> {
    pub threads: Vec<T>,
    pub complete: bool,
}

impl<T> Default for ActivePaging<T> {
    fn default() -> Self {
        ActivePaging {
            base: None,
            extras: Vec::new(),
            running: false,
            rerun: false,
            generation: 0,
        }
    }
}

impl<T: HasId + Clone> ActivePaging<T> {
    /// A shell from the machine: the list to show (the threads paged last time stay, so the list
    /// does not shrink meanwhile) and the run to start, if any. `closed`: archived and settled.
    pub fn shell_arrived(
        &mut self,
        threads: Vec<T>,
        closed: &HashSet<String>,
    ) -> (Vec<T>, Option<PagingRun>) {
        if threads.len() < SHELL_CAP {
            self.reset();
            return (threads, None);
        }
        let shown = merge(&threads, &self.extras, closed);
        self.base = Some(threads);
        (shown, self.start())
    }

    fn start(&mut self) -> Option<PagingRun> {
        if self.running {
            self.rerun = true;
            return None;
        }
        self.running = true;
        Some(PagingRun {
            offset: self.base.as_ref()?.len(),
            generation: self.generation,
        })
    }

    /// Another machine: the paged threads belong to the one that was left.
    pub fn reset(&mut self) {
        *self = ActivePaging {
            generation: self.generation + 1,
            ..Default::default()
        };
    }

    /// The end of a run: the list to show, and the next run if a shell came meanwhile. `None`:
    /// the run no longer applies.
    pub fn finish(
        &mut self,
        run: PagingRun,
        mut pages: Pages<T>,
        closed: &HashSet<String>,
    ) -> Option<(Vec<T>, Option<PagingRun>)> {
        if run.generation != self.generation {
            return None;
        }
        self.running = false;
        // A failed page keeps the threads read before; a full run replaces them.
        if !pages.complete {
            pages.threads.append(&mut self.extras);
        }
        let mut seen = HashSet::new();
        pages.threads.retain(|t| seen.insert(t.id().to_string()));
        self.extras = pages.threads;
        let shown = merge(self.base.as_deref()?, &self.extras, closed);
        let again = std::mem::take(&mut self.rerun)
            .then(|| self.start())
            .flatten();
        Some((shown, again))
    }
}

/// Reads the pages of a run.
pub async fn read_pages<T: DeserializeOwned>(calls: &dyn DaemonCalls, run: PagingRun) -> Pages<T> {
    let mut threads = Vec::new();
    let mut offset = run.offset;
    for _ in 0..MAX_PAGES {
        let path = format!("/api/shell/active?offset={offset}&limit={PAGE_SIZE}");
        let answer = calls.call("GET", path, None, 60_000).await;
        let page = (answer.status == 200)
            .then(|| page::<T>(&answer.body))
            .flatten();
        let Some((mut page, total)) = page else {
            break;
        };
        let next = next_offset(offset, page.len(), PAGE_SIZE, total);
        threads.append(&mut page);
        match next {
            Some(n) => offset = n,
            None => {
                return Pages {
                    threads,
                    complete: true,
                };
            }
        }
    }
    Pages {
        threads,
        complete: false,
    }
}

fn page<T: DeserializeOwned>(body: &str) -> Option<(Vec<T>, Option<u64>)> {
    let mut o = swift::json_object(body)?;
    let threads = serde_json::from_value(o.remove("threads")?).ok()?;
    match o.get("total") {
        None | Some(Value::Null) => Some((threads, None)),
        Some(t) => Some((threads, Some(t.as_u64()?))),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::logic::calls::testing::Script;
    use serde::Deserialize;
    use serde_json::json;

    #[derive(Debug, Clone, PartialEq, Deserialize)]
    struct T {
        id: String,
    }
    impl HasId for T {
        fn id(&self) -> &str {
            &self.id
        }
    }
    fn ts(range: std::ops::Range<usize>) -> Vec<T> {
        range
            .map(|i| T {
                id: format!("t{i}"),
            })
            .collect()
    }
    fn named(ids: &[&str]) -> Vec<T> {
        ids.iter().map(|i| T { id: i.to_string() }).collect()
    }
    fn body(range: std::ops::Range<usize>, total: usize) -> String {
        let threads: Vec<_> = range.map(|i| json!({"id": format!("t{i}")})).collect();
        json!({"threads": threads, "total": total}).to_string()
    }
    fn none() -> HashSet<String> {
        HashSet::new()
    }

    #[test]
    fn decodes_the_active_route() {
        let (p, total) = page::<T>(&body(0..2, 1002)).unwrap();
        assert_eq!((p.len(), total), (2, Some(1002)));
        let (p, total) = page::<T>(r#"{"threads":[]}"#).unwrap();
        assert_eq!((p.len(), total), (0, None));
        assert!(page::<T>("{}").is_none());
    }

    #[test]
    fn merge_appends_after_the_shell_once_each() {
        let m = merge(&named(&["a", "b"]), &named(&["b", "c", "c", "d"]), &none());
        assert_eq!(m, named(&["a", "b", "c", "d"]));
    }

    #[test]
    fn merge_drops_closed_threads() {
        let closed = HashSet::from(["x".to_string()]);
        let m = merge(&named(&["a"]), &named(&["x", "y"]), &closed);
        assert_eq!(m, named(&["a", "y"]));
    }

    #[test]
    fn paging_stops_at_the_total_an_empty_page_or_a_short_page() {
        assert_eq!(next_offset(1000, 500, 500, Some(2000)), Some(1500));
        assert_eq!(next_offset(1500, 500, 500, Some(2000)), None);
        assert_eq!(next_offset(1000, 0, 500, Some(5000)), None);
        assert_eq!(next_offset(1000, 500, 500, None), Some(1500));
        assert_eq!(next_offset(1000, 20, 500, None), None);
    }

    #[test]
    fn only_a_shell_at_the_cap_pages() {
        let mut p = ActivePaging::default();
        assert!(p.shell_arrived(ts(0..999), &none()).1.is_none());
        assert!(p.shell_arrived(ts(0..1000), &none()).1.is_some());
    }

    #[tokio::test]
    async fn a_shell_at_the_cap_pages_the_rest_into_the_active_list() {
        let mut p = ActivePaging::default();
        let (_, run) = p.shell_arrived(ts(0..1000), &none());
        let calls = Script::new([
            (
                "GET /api/shell/active?offset=1000&limit=500",
                200,
                body(1000..1500, 1700),
            ),
            (
                "GET /api/shell/active?offset=1500&limit=500",
                200,
                body(1500..1700, 1700),
            ),
        ]);
        let pages = read_pages(&calls, run.unwrap()).await;
        calls.done();
        let (shown, again) = p.finish(run.unwrap(), pages, &none()).unwrap();
        assert_eq!((shown, again), (ts(0..1700), None));
        // The next shell keeps them while its own run reads them again.
        let (shown, run) = p.shell_arrived(ts(0..1000), &none());
        assert_eq!(shown.len(), 1700);
        // A shell during a run asks for one more run at its end.
        assert_eq!(p.shell_arrived(ts(0..1000), &none()).1, None);
        let pages = Pages {
            threads: ts(1000..1700),
            complete: true,
        };
        assert!(p.finish(run.unwrap(), pages, &none()).unwrap().1.is_some());
    }

    #[tokio::test]
    async fn a_failed_page_keeps_threads_read_before() {
        let mut p = ActivePaging::default();
        let (_, run) = p.shell_arrived(ts(0..1000), &none());
        let all = Pages {
            threads: ts(1000..1600),
            complete: true,
        };
        p.finish(run.unwrap(), all, &none()).unwrap();
        let (_, run) = p.shell_arrived(ts(0..1000), &none());
        let calls = Script::new([
            (
                "GET /api/shell/active?offset=1000&limit=500",
                200,
                body(1000..1500, 1600),
            ),
            (
                "GET /api/shell/active?offset=1500&limit=500",
                500,
                String::new(),
            ),
        ]);
        let pages = read_pages(&calls, run.unwrap()).await;
        assert!(!pages.complete);
        assert_eq!(
            p.finish(run.unwrap(), pages, &none()).unwrap().0.len(),
            1600
        );
    }

    #[test]
    fn another_machine_forgets_the_paged_threads() {
        let mut p = ActivePaging::default();
        let (_, run) = p.shell_arrived(ts(0..1000), &none());
        p.reset();
        let pages = Pages {
            threads: ts(1000..1200),
            complete: true,
        };
        assert!(p.finish(run.unwrap(), pages, &none()).is_none());
        assert_eq!(p.shell_arrived(ts(0..1000), &none()).0.len(), 1000);
    }
}
