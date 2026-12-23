//! What the phone and tablet shell decides from the settings: sections of the navigation, the
//! screen a launch opens and the screen it remembers (`MobileLaunchRoute`,
//! `MobileScreensNavigationSections` of the iPhone app).

use super::launch::LaunchStart;
use crate::logic::state::{DeviceState, StateError};

const OPEN_ON_LAUNCH: &str = "fondation.mobile.openOnLaunch";
const KIND: &str = "fondation.mobile.lastRoute.kind";
const THREAD: &str = "fondation.mobile.lastRoute.thread";
const DRAFT_PROJECT: &str = "fondation.mobile.lastRoute.draftProject";
const LAST_PROJECT: &str = "fondation.mobile.lastProjectId";
const USE_LAST_PROJECT: &str = "fondation.mobile.useLastProject";
const RECENTS: &str = "fondation.mobile.shortcuts.recentThreads";

/// A return after this long in the background opens the same screen as a cold launch (seconds).
const RESET_AFTER: f64 = 600.0;
const MAX_RECENTS: usize = 3;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum NavigationSection {
    Chats,
    PullRequests,
    Issues,
    Usage,
}

/// The sections still shown, in their order. `hidden`: `fondation.mobile.hiddenTabs`.
#[uniffi::export]
pub fn navigation_sections(hidden: String) -> Vec<NavigationSection> {
    use NavigationSection::*;
    let hides = |name: &str| hidden.split(',').any(|h| h.trim() == name);
    [
        (Chats, hides("Chats") || hides("Threads")),
        (PullRequests, hides("PRs")),
        (Issues, hides("Issues")),
        (Usage, hides("Usage")),
    ]
    .into_iter()
    .filter_map(|(section, hidden)| (!hidden).then_some(section))
    .collect()
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct OpenOnLaunchChoice {
    pub id: String,
    pub label: String,
    pub hint: String,
}

/// The choices of "Open on launch", in the order Settings shows.
#[uniffi::export]
pub fn open_on_launch_choices() -> Vec<OpenOnLaunchChoice> {
    [
        (
            "new-chat",
            "New chat",
            "Start on a new chat, your recent chats above it.",
        ),
        (
            "chat-list",
            "Chats list",
            "Start on the list of your chats and projects.",
        ),
        ("last-chat", "Last chat", "Reopen the chat you were in."),
    ]
    .map(|(id, label, hint)| OpenOnLaunchChoice {
        id: id.into(),
        label: label.into(),
        hint: hint.into(),
    })
    .to_vec()
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum OpeningScreen {
    NewChat,
    ChatList,
    Thread { thread_id: String },
}

/// The last thread comes back whatever the setting says: after a crash or a kill, and on a cold
/// launch shortly after the app left the screen (the system took it out of memory).
#[uniffi::export]
pub fn launch_restores_last_thread(start: LaunchStart, now: f64) -> bool {
    start.unclean
        || start
            .last_clean_end
            .is_some_and(|end| (0.0..RESET_AFTER).contains(&(now - end)))
}

/// Which draft the last run ended on: `None` when it ended on something else, else its project
/// (empty for a chat without project).
#[uniffi::export]
pub fn remembered_draft_project(state: &DeviceState) -> Option<String> {
    (state.pref_str(KIND).as_deref() == Some("draft"))
        .then(|| state.pref_str(DRAFT_PROJECT).unwrap_or_default())
}

/// The screen of a cold launch. `unsent_draft`: the draft of `remembered_draft_project` still
/// holds text, which always comes back on the new chat screen.
#[uniffi::export]
pub fn opening_screen(state: &DeviceState, restoring: bool, unsent_draft: bool) -> OpeningScreen {
    let choice = state.pref_str(OPEN_ON_LAUNCH).unwrap_or_default();
    let base = if choice == "chat-list" {
        OpeningScreen::ChatList
    } else {
        OpeningScreen::NewChat
    };
    if unsent_draft || !(restoring || choice == "last-chat") {
        return base;
    }
    match state.pref_str(THREAD).filter(|t| !t.is_empty()) {
        Some(thread_id) if state.pref_str(KIND).as_deref() == Some("thread") => {
            OpeningScreen::Thread { thread_id }
        }
        _ => base,
    }
}

/// The project a new chat starts in. `None`: no project.
#[uniffi::export]
pub fn new_chat_project(state: &DeviceState) -> Option<String> {
    if !state.pref_bool(USE_LAST_PROJECT).unwrap_or(true) {
        return None;
    }
    state.pref_str(LAST_PROJECT).filter(|p| !p.is_empty())
}

/// What the Chats stack shows, for the next launch.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum ShownScreen {
    /// `project_id`: when the thread is known.
    Thread {
        thread_id: String,
        project_id: Option<String>,
    },
    /// A draft pushed over the stack.
    Draft {
        project_id: Option<String>,
    },
    /// The new chat screen at the root, with the project it shows.
    NewChat {
        project_id: Option<String>,
    },
    ChatList,
}

/// Remembers the screen. Any other page changes nothing: do not call for it.
#[uniffi::export]
pub fn remember_screen(state: &DeviceState, screen: ShownScreen) -> Result<(), StateError> {
    let set = |key: &str, value: String| state.set_pref(key, value.into());
    match screen {
        ShownScreen::Thread {
            thread_id,
            project_id,
        } => {
            set(KIND, "thread".into())?;
            set(THREAD, thread_id)?;
            match project_id {
                Some(p) => set(LAST_PROJECT, p),
                None => Ok(()),
            }
        }
        ShownScreen::Draft { project_id } => {
            let project = project_id.unwrap_or_default();
            set(KIND, "draft".into())?;
            set(DRAFT_PROJECT, project.clone())?;
            set(LAST_PROJECT, project)
        }
        ShownScreen::NewChat { project_id } => {
            if state.pref_str(KIND).as_deref() != Some("draft") {
                set(DRAFT_PROJECT, project_id.unwrap_or_default())?;
            }
            set(KIND, "draft".into())
        }
        ShownScreen::ChatList => set(KIND, "list".into()),
    }
}

/// The project picked on the new chat screen becomes the last project used.
#[uniffi::export]
pub fn remember_project(state: &DeviceState, project_id: Option<String>) -> Result<(), StateError> {
    let project = project_id.unwrap_or_default();
    state.set_pref(LAST_PROJECT, project.clone().into())?;
    if state.pref_str(KIND).as_deref() == Some("draft") {
        state.set_pref(DRAFT_PROJECT, project.into())?;
    }
    Ok(())
}

/// Whether a return after `away` seconds goes back to the opening screen. The app must not ask
/// when a link already changed the stack, on the new chat screen or on a draft.
#[uniffi::export]
pub fn return_resets_stack(state: &DeviceState, away: f64, open_thread_is_live: bool) -> bool {
    away > RESET_AFTER
        && state.pref_str(OPEN_ON_LAUNCH).as_deref() != Some("last-chat")
        && !open_thread_is_live
}

/// A thread the user opened goes first in the menu of the app icon.
#[uniffi::export]
pub fn remember_recent_thread(state: &DeviceState, thread_id: String) -> Result<(), StateError> {
    let mut ids = recent_threads(state);
    ids.retain(|id| *id != thread_id);
    ids.insert(0, thread_id);
    ids.truncate(MAX_RECENTS);
    state.set_pref(RECENTS, ids.into())
}

#[uniffi::export]
pub fn recent_threads(state: &DeviceState) -> Vec<String> {
    state
        .pref(RECENTS)
        .and_then(|v| serde_json::from_value(v).ok())
        .unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn thread(id: &str, project: Option<&str>) -> ShownScreen {
        ShownScreen::Thread {
            thread_id: id.into(),
            project_id: project.map(Into::into),
        }
    }

    #[test]
    fn hidden_sections_leave_and_threads_hides_chats() {
        use NavigationSection::*;
        let shown = |s: &str| navigation_sections(s.into());
        assert_eq!(shown(""), [Chats, PullRequests, Issues, Usage]);
        assert_eq!(shown("PRs, Usage"), [Chats, Issues]);
        assert_eq!(shown("Threads"), [PullRequests, Issues, Usage]);
        assert_eq!(shown("Chats,PRs,Issues,Usage"), []);
    }

    #[test]
    fn the_setting_picks_the_opening_screen() {
        let d = DeviceState::in_memory();
        assert_eq!(opening_screen(&d, false, false), OpeningScreen::NewChat);
        remember_screen(&d, thread("t1", Some("p1"))).unwrap();
        assert_eq!(opening_screen(&d, false, false), OpeningScreen::NewChat);
        let t1 = OpeningScreen::Thread {
            thread_id: "t1".into(),
        };
        // A crash, a kill or an eviction brings the thread back.
        assert_eq!(opening_screen(&d, true, false), t1);
        d.set_pref(OPEN_ON_LAUNCH, json!("last-chat")).unwrap();
        assert_eq!(opening_screen(&d, false, false), t1);
        d.set_pref(OPEN_ON_LAUNCH, json!("chat-list")).unwrap();
        assert_eq!(opening_screen(&d, false, false), OpeningScreen::ChatList);
        // An unsent draft wins over the thread, under the list when it is asked for.
        assert_eq!(opening_screen(&d, true, true), OpeningScreen::ChatList);
    }

    #[test]
    fn last_chat_without_a_thread_is_the_new_chat() {
        let d = DeviceState::in_memory();
        d.set_pref(OPEN_ON_LAUNCH, json!("last-chat")).unwrap();
        remember_screen(&d, thread("t1", None)).unwrap();
        remember_screen(&d, ShownScreen::ChatList).unwrap();
        assert_eq!(opening_screen(&d, false, false), OpeningScreen::NewChat);
    }

    #[test]
    fn a_quick_cold_launch_restores() {
        let start = |unclean, end| LaunchStart {
            unclean,
            place: None,
            last_clean_end: end,
        };
        assert!(launch_restores_last_thread(start(true, None), 0.0));
        assert!(launch_restores_last_thread(
            start(false, Some(100.0)),
            699.0
        ));
        assert!(!launch_restores_last_thread(
            start(false, Some(100.0)),
            700.0
        ));
        assert!(!launch_restores_last_thread(start(false, None), 700.0));
    }

    #[test]
    fn drafts_and_projects_are_remembered() {
        let d = DeviceState::in_memory();
        assert_eq!(remembered_draft_project(&d), None);
        assert_eq!(new_chat_project(&d), None);
        remember_screen(&d, thread("t1", Some("p1"))).unwrap();
        assert_eq!(new_chat_project(&d).as_deref(), Some("p1"));
        let home = |p: &str| ShownScreen::NewChat {
            project_id: Some(p.into()),
        };
        remember_screen(&d, home("p1")).unwrap();
        assert_eq!(remembered_draft_project(&d).as_deref(), Some("p1"));
        // Still on the draft: the root does not move its project, a choice does.
        remember_screen(&d, home("p2")).unwrap();
        assert_eq!(remembered_draft_project(&d).as_deref(), Some("p1"));
        remember_project(&d, None).unwrap();
        assert_eq!(remembered_draft_project(&d).as_deref(), Some(""));
        assert_eq!(new_chat_project(&d), None);
        remember_project(&d, Some("p3".into())).unwrap();
        d.set_pref(USE_LAST_PROJECT, json!(false)).unwrap();
        assert_eq!(new_chat_project(&d), None);
    }

    #[test]
    fn a_long_absence_resets_except_on_live_work() {
        let d = DeviceState::in_memory();
        assert!(!return_resets_stack(&d, 600.0, false));
        assert!(return_resets_stack(&d, 601.0, false));
        assert!(!return_resets_stack(&d, 601.0, true));
        d.set_pref(OPEN_ON_LAUNCH, json!("last-chat")).unwrap();
        assert!(!return_resets_stack(&d, 601.0, false));
    }

    #[test]
    fn three_recent_threads_newest_first() {
        let d = DeviceState::in_memory();
        for id in ["a", "b", "c", "a", "d"] {
            remember_recent_thread(&d, id.into()).unwrap();
        }
        assert_eq!(recent_threads(&d), ["d", "a", "c"]);
    }
}
