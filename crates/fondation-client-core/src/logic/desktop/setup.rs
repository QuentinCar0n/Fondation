//! Permissions of the helper on the Mac: the guided setup on the machine itself
//! (`HelperPermissionSetup.swift`) and the card of the device that waits for them
//! (`DesktopPermissionsCard.swift`). Times are Unix milliseconds.

use crate::logic::machine_words::words;
use std::sync::Mutex;

use crate::client::lock;

const STALE_MS: i64 = 6_000;
/// Without a return seen (the app stayed in front).
const STALE_FALLBACK_MS: i64 = 60_000;
const RELAUNCH_MS: i64 = 2_000;
const HELPER_TIMEOUT_MS: i64 = 15_000;

/// In the order of the setup.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum DesktopPermission {
    ScreenRecording,
    Accessibility,
}

const ALL: [DesktopPermission; 2] = [
    DesktopPermission::ScreenRecording,
    DesktopPermission::Accessibility,
];

/// Texts and names of one permission.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DesktopPermissionText {
    pub permission: DesktopPermission,
    pub title: String,
    /// For the person at another device.
    pub purpose: String,
    /// For the person at the machine.
    pub detail: String,
    pub settings_path: String,
    /// Page of System Settings.
    pub settings_url: String,
    /// What `request-permission` of the helper takes.
    pub helper_argument: String,
}

#[uniffi::export]
pub fn desktop_permission_text(permission: DesktopPermission) -> DesktopPermissionText {
    let (title, purpose, detail, pane, argument) = match permission {
        DesktopPermission::ScreenRecording => (
            "Screen Recording",
            "To show the Mac's screen",
            "Shows this Mac's screen on your iPhone and iPad.",
            "Privacy_ScreenCapture",
            "screen-recording",
        ),
        DesktopPermission::Accessibility => (
            "Accessibility",
            "To move the pointer and type",
            "Moves the pointer and types for you from your iPhone and iPad.",
            "Privacy_Accessibility",
            "accessibility",
        ),
    };
    DesktopPermissionText {
        permission,
        title: title.into(),
        purpose: words(purpose),
        detail: words(detail),
        settings_path: format!(
            "System Settings > Privacy & Security > {title} > Fondation Computer Helper"
        ),
        settings_url: format!("x-apple.systempreferences:com.apple.preference.security?{pane}"),
        helper_argument: argument.into(),
    }
}

/// The card a device shows while the Mac misses permissions. Read the status again every 2 s:
/// once nothing is missing, `DesktopStream::retry`.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DesktopPermissionsCard {
    pub title: String,
    pub text: String,
    pub rows: Vec<DesktopPermissionText>,
    pub footnote: String,
    /// When "Show on Mac" fails.
    pub failed_hint: String,
}

/// `missing`: `DesktopStatus::missing_permissions`; none while the Mac has not said.
#[uniffi::export]
pub fn desktop_permissions_card(missing: Option<Vec<DesktopPermission>>) -> DesktopPermissionsCard {
    let missing = missing.unwrap_or(ALL.to_vec());
    let count = if missing.len() == 1 {
        "one permission"
    } else {
        "two permissions"
    };
    DesktopPermissionsCard {
        title: words("Turn on access on your Mac"),
        text: format!("Fondation Computer Helper needs {count}."),
        rows: missing.into_iter().map(desktop_permission_text).collect(),
        footnote: words("Waiting for the Mac. The screen shows here once it's on."),
        failed_hint: words("Open Fondation on your Mac, then Settings > Remote desktop."),
    }
}

/// What the row of a permission shows.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum HelperSetupState {
    /// The helper has not answered yet.
    Unknown,
    Granted,
    Missing,
    /// Still off after the person turned it on: most likely the entry of another copy of the
    /// helper. Off and on again, or remove and add it back.
    Stale,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum HelperSetupSummary {
    Checking,
    /// The helper does not start or does not answer.
    HelperOff,
    Ready,
    Left {
        count: u32,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct HelperSetupView {
    pub screen_recording: HelperSetupState,
    pub accessibility: HelperSetupState,
    pub summary: HelperSetupSummary,
    /// The headline.
    pub title: String,
    /// The first permission still to set up.
    pub next: Option<DesktopPermission>,
    /// Relaunch the helper once, so that a grant made meanwhile applies.
    pub needs_relaunch: bool,
    pub has_stale: bool,
}

#[derive(Default, Clone, Copy)]
struct Row {
    granted: Option<bool>,
    asked: Option<i64>,
    returned: Option<i64>,
    relaunched: Option<i64>,
}

#[derive(Default)]
struct Setup {
    running: bool,
    off_since: Option<i64>,
    rows: [Row; 2],
}

impl Setup {
    fn state(&self, p: DesktopPermission, now: i64) -> HelperSetupState {
        use HelperSetupState::*;
        let row = self.rows[p as usize];
        let since = |at: Option<i64>, ms: i64| at.is_some_and(|at| now - at >= ms);
        match (self.running, row.granted) {
            (false, _) | (_, None) => return Unknown,
            (_, Some(true)) => return Granted,
            _ => {}
        }
        // An old process does not see a fresh Screen Recording grant: stale only after a relaunch.
        let stale = row.asked.is_some()
            && match p {
                DesktopPermission::ScreenRecording => since(row.relaunched, STALE_MS),
                DesktopPermission::Accessibility => {
                    since(row.returned, STALE_MS) || since(row.asked, STALE_FALLBACK_MS)
                }
            };
        if stale { Stale } else { Missing }
    }

    fn needs_relaunch(&self, now: i64) -> bool {
        let row = self.rows[DesktopPermission::ScreenRecording as usize];
        let (Some(asked), true, Some(false), None) =
            (row.asked, self.running, row.granted, row.relaunched)
        else {
            return false;
        };
        match row.returned {
            Some(back) => now - back >= RELAUNCH_MS,
            None => now - asked >= STALE_FALLBACK_MS / 2,
        }
    }

    fn view(&self, now: i64) -> HelperSetupView {
        let states = ALL.map(|p| self.state(p, now));
        let off =
            |s: &HelperSetupState| matches!(s, HelperSetupState::Missing | HelperSetupState::Stale);
        let left = states.iter().filter(|s| off(s)).count() as u32;
        let summary = if !self.running {
            if self
                .off_since
                .is_some_and(|at| now - at >= HELPER_TIMEOUT_MS)
            {
                HelperSetupSummary::HelperOff
            } else {
                HelperSetupSummary::Checking
            }
        } else if self.rows.iter().any(|r| r.granted.is_none()) {
            HelperSetupSummary::Checking
        } else if left == 0 {
            HelperSetupSummary::Ready
        } else {
            HelperSetupSummary::Left { count: left }
        };
        HelperSetupView {
            screen_recording: states[0],
            accessibility: states[1],
            summary,
            title: match summary {
                HelperSetupSummary::Checking => "Checking permissions…".into(),
                HelperSetupSummary::HelperOff => {
                    "Fondation Computer Helper is not responding".into()
                }
                HelperSetupSummary::Ready => "Remote desktop is ready".into(),
                HelperSetupSummary::Left { count: 1 } => "1 permission left".into(),
                HelperSetupSummary::Left { count } => format!("{count} permissions left"),
            },
            next: ALL
                .into_iter()
                .zip(&states)
                .find(|(_, s)| off(s))
                .map(|(p, _)| p),
            needs_relaunch: self.needs_relaunch(now),
            has_stale: states.contains(&HelperSetupState::Stale),
        }
    }
}

/// The guided setup of the helper's permissions. Every call gives what to show.
#[derive(Default, uniffi::Object)]
pub struct HelperPermissionSetup {
    inner: Mutex<Setup>,
}

impl HelperPermissionSetup {
    fn change(&self, now: i64, f: impl FnOnce(&mut Setup)) -> HelperSetupView {
        let mut s = lock(&self.inner);
        f(&mut s);
        s.view(now)
    }
}

#[uniffi::export]
impl HelperPermissionSetup {
    #[uniffi::constructor]
    pub fn new() -> Self {
        Self::default()
    }

    pub fn view(&self, now_ms: i64) -> HelperSetupView {
        self.change(now_ms, |_| {})
    }

    /// One answer of the helper. Not running (or no answer): its permissions are unknown.
    pub fn update(
        &self,
        running: bool,
        screen_recording: Option<bool>,
        accessibility: Option<bool>,
        now_ms: i64,
    ) -> HelperSetupView {
        self.change(now_ms, |s| {
            s.running = running;
            if !running {
                s.off_since.get_or_insert(now_ms);
                s.rows.iter_mut().for_each(|r| r.granted = None);
                return;
            }
            s.off_since = None;
            for (row, granted) in s.rows.iter_mut().zip([screen_recording, accessibility]) {
                row.granted = granted;
                if granted == Some(true) {
                    *row = Row {
                        granted,
                        ..Row::default()
                    };
                }
            }
        })
    }

    /// The page asked for `permission`.
    pub fn asked(&self, permission: DesktopPermission, now_ms: i64) -> HelperSetupView {
        self.change(now_ms, |s| {
            let row = &mut s.rows[permission as usize];
            *row = Row {
                granted: row.granted,
                asked: Some(now_ms),
                ..Row::default()
            };
        })
    }

    /// The person came back to the app.
    pub fn returned(&self, now_ms: i64) -> HelperSetupView {
        self.change(now_ms, |s| {
            for row in &mut s.rows {
                if row.asked.is_some() && row.granted != Some(true) {
                    row.returned = Some(now_ms);
                }
            }
        })
    }

    /// The page relaunched the helper for Screen Recording.
    pub fn relaunched(&self, now_ms: i64) -> HelperSetupView {
        self.change(now_ms, |s| s.rows[0].relaunched = Some(now_ms))
    }
}

#[cfg(test)]
mod tests {
    use super::DesktopPermission::*;
    use super::HelperSetupState::*;
    use super::*;

    fn at(s: f64) -> i64 {
        1_000_000_000 + (s * 1000.0) as i64
    }
    fn setup(screen: bool, accessibility: bool) -> HelperPermissionSetup {
        let s = HelperPermissionSetup::new();
        s.update(true, Some(screen), Some(accessibility), at(0.0));
        s
    }

    #[test]
    fn unknown_until_the_helper_answers() {
        let s = HelperPermissionSetup::new();
        let v = s.view(at(0.0));
        assert_eq!(v.summary, HelperSetupSummary::Checking);
        assert_eq!(v.screen_recording, Unknown);
        s.update(false, None, None, at(0.0));
        assert_eq!(s.view(at(5.0)).summary, HelperSetupSummary::Checking);
        let v = s.view(at(15.0));
        assert_eq!(v.summary, HelperSetupSummary::HelperOff);
        assert_eq!(v.title, "Fondation Computer Helper is not responding");
    }

    #[test]
    fn a_daemon_that_does_not_report_a_permission_is_still_checking() {
        let v = HelperPermissionSetup::new().update(true, Some(true), None, at(0.0));
        assert_eq!(v.summary, HelperSetupSummary::Checking);
        assert_eq!(v.accessibility, Unknown);
    }

    #[test]
    fn counts_what_is_left_then_ready() {
        let s = setup(false, false);
        let v = s.view(at(0.0));
        assert_eq!(v.summary, HelperSetupSummary::Left { count: 2 });
        assert_eq!(v.title, "2 permissions left");
        assert_eq!(v.next, Some(ScreenRecording));
        let v = s.update(true, Some(true), Some(false), at(1.0));
        assert_eq!(v.title, "1 permission left");
        assert_eq!(v.next, Some(Accessibility));
        let v = s.update(true, Some(true), Some(true), at(2.0));
        assert_eq!(v.title, "Remote desktop is ready");
        assert_eq!(v.next, None);
    }

    #[test]
    fn helper_stopping_forgets_the_permissions() {
        let v = setup(true, true).update(false, None, None, at(1.0));
        assert_eq!(v.screen_recording, Unknown);
        assert_eq!(v.summary, HelperSetupSummary::Checking);
    }

    #[test]
    fn accessibility_off_after_coming_back_is_stale() {
        let s = setup(true, false);
        s.asked(Accessibility, at(0.0));
        assert_eq!(s.view(at(3.0)).accessibility, Missing);
        s.returned(at(10.0));
        assert_eq!(s.view(at(12.0)).accessibility, Missing);
        assert_eq!(s.view(at(16.0)).accessibility, Stale);
        let v = s.view(at(20.0));
        assert!(v.has_stale);
        assert_eq!(v.summary, HelperSetupSummary::Left { count: 1 });
        let v = s.update(true, Some(true), Some(true), at(21.0));
        assert_eq!((v.accessibility, v.has_stale), (Granted, false));
        // The marks are gone too.
        let v = s.update(true, Some(true), Some(false), at(99.0));
        assert_eq!(v.accessibility, Missing);
    }

    #[test]
    fn stale_without_a_return_after_the_fallback() {
        let s = setup(true, false);
        s.asked(Accessibility, at(0.0));
        assert_eq!(s.view(at(59.0)).accessibility, Missing);
        assert_eq!(s.view(at(60.0)).accessibility, Stale);
    }

    #[test]
    fn screen_recording_relaunches_the_helper_before_calling_it_stale() {
        let s = setup(false, true);
        assert!(!s.view(at(0.0)).needs_relaunch);
        s.asked(ScreenRecording, at(0.0));
        assert!(s.view(at(30.0)).needs_relaunch, "no return seen");
        s.returned(at(10.0));
        assert!(!s.view(at(11.0)).needs_relaunch);
        assert!(s.view(at(12.0)).needs_relaunch);
        assert_eq!(s.view(at(100.0)).screen_recording, Missing);
        assert!(!s.relaunched(at(12.0)).needs_relaunch);
        let v = s.update(false, None, None, at(12.5));
        assert_eq!(v.screen_recording, Unknown);
        let v = s.update(true, Some(false), Some(true), at(14.0));
        assert_eq!(v.screen_recording, Missing);
        assert_eq!(s.view(at(18.0)).screen_recording, Stale);
    }

    #[test]
    fn screen_recording_granted_after_the_relaunch_is_ready() {
        let s = setup(false, true);
        s.asked(ScreenRecording, at(0.0));
        s.returned(at(5.0));
        s.relaunched(at(8.0));
        let v = s.update(true, Some(true), Some(true), at(10.0));
        assert_eq!(v.summary, HelperSetupSummary::Ready);
        assert!(!s.view(at(30.0)).needs_relaunch);
    }

    #[test]
    fn asking_again_resets_the_stale_clock() {
        let s = setup(true, false);
        s.asked(Accessibility, at(0.0));
        s.returned(at(1.0));
        assert_eq!(s.view(at(30.0)).accessibility, Stale);
        s.asked(Accessibility, at(30.0));
        assert_eq!(s.view(at(31.0)).accessibility, Missing);
    }

    #[test]
    fn permission_links_and_helper_kinds() {
        let t = ALL.map(desktop_permission_text);
        assert_eq!(
            t[0].settings_url,
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        );
        assert!(t[1].settings_url.ends_with("?Privacy_Accessibility"));
        assert_eq!(t[0].helper_argument, "screen-recording");
        assert_eq!(t[1].helper_argument, "accessibility");
        assert_eq!(
            t[1].settings_path,
            "System Settings > Privacy & Security > Accessibility > Fondation Computer Helper"
        );
    }

    /// Written from `DesktopPermissionsCard.swift`.
    #[test]
    fn the_card_counts_what_is_missing() {
        let one = desktop_permissions_card(Some(vec![Accessibility]));
        assert_eq!(one.text, "Fondation Computer Helper needs one permission.");
        let unknown = desktop_permissions_card(None);
        assert_eq!(unknown.rows.len(), 2);
        assert!(unknown.text.contains("two permissions"));
    }
}
