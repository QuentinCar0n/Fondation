//! Which thread was open, so that a launch after a crash reopens it (`LaunchSession.swift`).

use crate::logic::state::{DeviceState, StateError};

const RUNNING: &str = "fondation.launchSession.running";
const THREAD: &str = "fondation.launchSession.threadId";
const BASE: &str = "fondation.launchSession.baseURL";
const ENDED_AT: &str = "fondation.launchSession.endedAt";

/// Where the user was when the previous run ended without a clean end.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct LaunchPlace {
    pub thread_id: String,
    /// The machine the thread belongs to: never restored against another one.
    pub base_url: String,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct LaunchStart {
    /// The previous run crashed or was killed.
    pub unclean: bool,
    /// The thread to reopen, only after an unclean end.
    pub place: Option<LaunchPlace>,
    /// Last clean end (Unix seconds). A cold launch shortly after it: the system evicted the app.
    pub last_clean_end: Option<f64>,
}

/// Once per launch, before anything selects a thread. Marks this run as running.
#[uniffi::export]
pub fn launch_begin(state: &DeviceState) -> Result<LaunchStart, StateError> {
    let unclean = state.pref_bool(RUNNING).unwrap_or(false);
    state.set_pref(RUNNING, true.into())?;
    let place = (|| {
        Some(LaunchPlace {
            thread_id: state.pref_str(THREAD).filter(|t| !t.is_empty())?,
            base_url: state.pref_str(BASE)?,
        })
    })()
    .filter(|_| unclean);
    Ok(LaunchStart {
        unclean,
        place,
        last_clean_end: state.pref_f64(ENDED_AT),
    })
}

/// The app is back from the background.
#[uniffi::export]
pub fn launch_resume(state: &DeviceState) -> Result<(), StateError> {
    state.set_pref(RUNNING, true.into())
}

/// The app quits, or goes to the background on purpose, at `now` (Unix seconds).
#[uniffi::export]
pub fn launch_end_cleanly(state: &DeviceState, now: f64) -> Result<(), StateError> {
    state.set_pref(RUNNING, false.into())?;
    state.set_pref(ENDED_AT, now.into())
}

/// The thread on screen; `None` for a draft or no thread.
#[uniffi::export]
pub fn launch_remember(
    state: &DeviceState,
    thread_id: Option<String>,
    base_url: String,
) -> Result<(), StateError> {
    match thread_id.filter(|t| !t.is_empty()) {
        Some(id) => {
            state.set_pref(THREAD, id.into())?;
            state.set_pref(BASE, base_url.into())
        }
        None => state.remove_pref(THREAD),
    }
}

/// Whether `place` may be reopened: same machine, and a thread the app still knows (active
/// threads of the cached shell, or settled ones).
#[uniffi::export]
pub fn launch_can_restore(
    place: LaunchPlace,
    base_url: String,
    known_thread_ids: Vec<String>,
) -> bool {
    place.base_url == base_url && known_thread_ids.contains(&place.thread_id)
}

#[cfg(test)]
mod tests {
    use super::*;

    const URL: &str = "http://127.0.0.1:7433";

    fn begin(d: &DeviceState) -> Option<LaunchPlace> {
        launch_begin(d).unwrap().place
    }
    fn remember(d: &DeviceState, id: Option<&str>) {
        launch_remember(d, id.map(Into::into), URL.into()).unwrap();
    }

    #[test]
    fn clean_quit_does_not_restore() {
        let d = DeviceState::in_memory();
        assert_eq!(begin(&d), None);
        remember(&d, Some("t1"));
        launch_end_cleanly(&d, 12.5).unwrap();
        let next = launch_begin(&d).unwrap();
        assert_eq!((next.place, next.last_clean_end), (None, Some(12.5)));
    }

    #[test]
    fn crash_restores_the_open_thread_once() {
        let d = DeviceState::in_memory();
        begin(&d);
        remember(&d, Some("t1"));
        assert_eq!(
            begin(&d),
            Some(LaunchPlace {
                thread_id: "t1".into(),
                base_url: URL.into()
            })
        );
        launch_end_cleanly(&d, 1.0).unwrap();
        assert_eq!(begin(&d), None);
    }

    #[test]
    fn draft_on_screen_restores_nothing() {
        let d = DeviceState::in_memory();
        begin(&d);
        remember(&d, Some("t1"));
        remember(&d, None);
        assert_eq!(begin(&d), None);
    }

    #[test]
    fn background_then_resume_counts_as_running() {
        let d = DeviceState::in_memory();
        launch_begin(&d).unwrap();
        launch_end_cleanly(&d, 1.0).unwrap();
        launch_resume(&d).unwrap();
        assert!(launch_begin(&d).unwrap().unclean);
    }

    #[test]
    fn restores_only_a_known_thread_of_the_same_daemon() {
        let place = |id: &str, url: &str| LaunchPlace {
            thread_id: id.into(),
            base_url: url.into(),
        };
        let here = "http://127.0.0.1:59999".to_string();
        let known = vec!["x".to_string()];
        assert!(!launch_can_restore(
            place("x", URL),
            here.clone(),
            known.clone()
        ));
        assert!(!launch_can_restore(
            place("missing", &here),
            here.clone(),
            known.clone()
        ));
        assert!(launch_can_restore(place("x", &here), here.clone(), known));
    }
}
