//! Unsent text and files of each thread (APPLOGIC-003, `ThreadDrafts.swift`): they survive a
//! change of thread and a relaunch.

use std::collections::HashSet;

use serde::{Deserialize, Serialize};

use crate::logic::composer::TurnAttachment;
use crate::logic::state::{DeviceState, StateError};
use crate::logic::swift;

const BUCKET: &str = "threadDrafts";
/// Files of the new thread draft, which has no thread yet.
pub const NEW_THREAD_DRAFT: &str = "__new_thread__";

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct ThreadDraft {
    pub text: String,
    pub attachments: Vec<TurnAttachment>,
}

impl ThreadDraft {
    fn has_content(&self) -> bool {
        !swift::trim(&self.text).is_empty() || !self.attachments.is_empty()
    }
}

/// The id of the new thread draft in the calls below.
#[uniffi::export]
pub fn new_thread_draft_id() -> String {
    NEW_THREAD_DRAFT.into()
}

/// The draft of a thread, left where it is.
#[uniffi::export]
pub fn thread_draft(state: &DeviceState, thread_id: String) -> Option<ThreadDraft> {
    serde_json::from_value(state.get(BUCKET, &thread_id)?).ok()
}

/// The user leaves a thread: keeps what its composer holds. An empty composer removes the draft.
#[uniffi::export]
pub fn save_thread_draft(
    state: &DeviceState,
    thread_id: String,
    draft: ThreadDraft,
) -> Result<(), StateError> {
    let value = draft.has_content().then(|| serde_json::json!(draft));
    state.write(BUCKET, vec![(thread_id, value)])
}

/// The user opens a thread: its draft goes back to the composer and leaves the store.
#[uniffi::export]
pub fn take_thread_draft(
    state: &DeviceState,
    thread_id: String,
) -> Result<Option<ThreadDraft>, StateError> {
    let draft = thread_draft(state, thread_id.clone());
    if draft.is_some() {
        state.delete(BUCKET, &thread_id)?;
    }
    Ok(draft)
}

/// Threads with a draft: their rows show the pencil `Unsent draft` while they are not open.
#[uniffi::export]
pub fn threads_with_draft(state: &DeviceState) -> Vec<String> {
    state
        .all(BUCKET)
        .into_iter()
        .filter(|(_, v)| {
            serde_json::from_value::<ThreadDraft>(v.clone()).is_ok_and(|d| d.has_content())
        })
        .map(|(id, _)| id)
        .collect()
}

/// Drops the drafts of threads that no longer exist. `keep`: every thread that does, and
/// `new_thread_draft_id()`.
#[uniffi::export]
pub fn prune_thread_drafts(state: &DeviceState, keep: Vec<String>) -> Result<(), StateError> {
    let keep: HashSet<String> = keep.into_iter().collect();
    let gone: Vec<_> = state
        .all(BUCKET)
        .into_keys()
        .filter(|id| !keep.contains(id))
        .map(|id| (id, None))
        .collect();
    if gone.is_empty() {
        return Ok(());
    }
    state.write(BUCKET, gone)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn draft(text: &str, files: usize) -> ThreadDraft {
        let file = TurnAttachment {
            hash_blake3: "h".into(),
            filename: "f".into(),
            mime: "m".into(),
            size_bytes: 1,
        };
        ThreadDraft {
            text: text.into(),
            attachments: vec![file; files],
        }
    }

    /// Written from `ThreadDraftStore`.
    #[test]
    fn a_draft_lives_until_it_is_taken_or_emptied() {
        let d = DeviceState::in_memory();
        let save = |id: &str, x| save_thread_draft(&d, id.into(), x).unwrap();
        save("a", draft("Hello", 0));
        save("b", draft("  ", 1));
        save("c", draft(" \n", 0));
        assert_eq!(threads_with_draft(&d), ["a", "b"]);
        assert_eq!(
            take_thread_draft(&d, "a".into()).unwrap(),
            Some(draft("Hello", 0))
        );
        assert_eq!(take_thread_draft(&d, "a".into()).unwrap(), None);
        save("b", draft("", 0));
        assert!(threads_with_draft(&d).is_empty());
    }

    #[test]
    fn drafts_of_lost_threads_go_away() {
        let d = DeviceState::in_memory();
        for id in ["a", "gone", NEW_THREAD_DRAFT] {
            save_thread_draft(&d, id.into(), draft("x", 0)).unwrap();
        }
        prune_thread_drafts(&d, vec!["a".into(), new_thread_draft_id()]).unwrap();
        assert_eq!(threads_with_draft(&d), [NEW_THREAD_DRAFT, "a"]);
    }

    #[test]
    fn drafts_survive_a_relaunch() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().to_string_lossy().to_string();
        let d = DeviceState::open(path.clone()).unwrap();
        save_thread_draft(&d, "a".into(), draft("x", 2)).unwrap();
        drop(d);
        let d = DeviceState::open(path).unwrap();
        assert_eq!(thread_draft(&d, "a".into()), Some(draft("x", 2)));
    }
}
