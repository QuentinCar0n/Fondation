//! Categories, settings and records of the notices (`NoticeModel.swift`).

use serde::{Deserialize, Serialize};

/// What a notice is about.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, uniffi::Enum)]
#[serde(rename_all = "camelCase")]
pub enum NoticeCategory {
    TurnFinished,
    Approval,
    Question,
    Failed,
    Error,
    PullRequest,
    HostHealth,
    Info,
}

/// One switch of the Notifications settings page.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, uniffi::Enum)]
pub enum NoticeSetting {
    TurnFinished,
    NeedsApproval,
    Errors,
    PullRequests,
    HostHealth,
}

#[derive(
    Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize, uniffi::Enum,
)]
#[serde(rename_all = "camelCase")]
pub enum NoticePriority {
    Low,
    Normal,
    High,
    Critical,
}

use NoticeCategory as C;

impl NoticeCategory {
    /// Its id: part of the notification category and of the channel.
    pub fn id(self) -> &'static str {
        match self {
            C::TurnFinished => "turnFinished",
            C::Approval => "approval",
            C::Question => "question",
            C::Failed => "failed",
            C::Error => "error",
            C::PullRequest => "pullRequest",
            C::HostHealth => "hostHealth",
            C::Info => "info",
        }
    }

    /// `None`: always allowed.
    pub fn setting(self) -> Option<NoticeSetting> {
        Some(match self {
            C::TurnFinished => NoticeSetting::TurnFinished,
            C::Approval | C::Question => NoticeSetting::NeedsApproval,
            C::Failed | C::Error => NoticeSetting::Errors,
            C::PullRequest => NoticeSetting::PullRequests,
            C::HostHealth => NoticeSetting::HostHealth,
            C::Info => return None,
        })
    }

    pub fn default_priority(self) -> NoticePriority {
        match self {
            C::Approval | C::Question | C::Failed => NoticePriority::High,
            C::Info => NoticePriority::Low,
            _ => NoticePriority::Normal,
        }
    }

    /// Open until the request is answered.
    pub fn stays_open(self) -> bool {
        matches!(self, C::Approval | C::Question)
    }

    /// A repeat inside this time joins the notice already there (ms). Requests join while open.
    pub(super) fn coalesce_ms(self) -> i64 {
        1000 * match self {
            C::TurnFinished => 60,
            C::Approval | C::Question => 0,
            C::Failed => 10 * 60,
            C::Error | C::PullRequest => 5 * 60,
            C::HostHealth => 60 * 60,
            C::Info => 30,
        }
    }

    /// How long a banner stays (ms); `None`: until it is resolved or closed.
    pub(super) fn banner_ms(self) -> Option<i64> {
        Some(
            1000 * match self {
                C::Approval | C::Question => return None,
                C::Failed => 20,
                C::Error | C::HostHealth => 12,
                C::TurnFinished | C::PullRequest => 8,
                C::Info => 4,
            },
        )
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct NoticeCategoryInfo {
    pub category: NoticeCategory,
    pub id: String,
    pub label: String,
    /// SF Symbol of the Apple apps.
    pub symbol: String,
    pub setting: Option<NoticeSetting>,
}

#[uniffi::export]
pub fn notice_category_info(category: NoticeCategory) -> NoticeCategoryInfo {
    let (label, symbol) = match category {
        C::TurnFinished => ("Turn finished", "checkmark.circle.fill"),
        C::Approval => ("Approval needed", "hand.raised.fill"),
        C::Question => ("Question", "questionmark.bubble.fill"),
        C::Failed => ("Turn failed", "xmark.octagon.fill"),
        C::Error => ("Error", "exclamationmark.circle.fill"),
        C::PullRequest => ("Pull request", "arrow.triangle.pull"),
        C::HostHealth => ("Machine health", "exclamationmark.triangle.fill"),
        C::Info => ("Information", "info.circle.fill"),
    };
    NoticeCategoryInfo {
        category,
        id: category.id().into(),
        label: label.into(),
        symbol: symbol.into(),
        setting: category.setting(),
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct NoticeSettingInfo {
    pub setting: NoticeSetting,
    /// Device setting that holds the switch (`pref.notify.turnFinished`), on by default.
    pub key: String,
    pub title: String,
    pub detail: String,
    pub symbol: String,
}

/// The switches of Settings > Notifications, in order.
#[uniffi::export]
pub fn notice_settings() -> Vec<NoticeSettingInfo> {
    use NoticeSetting as S;
    [
        (
            S::TurnFinished,
            "turnFinished",
            "Turn finished",
            "A thread finished its turn.",
            "checkmark.circle",
        ),
        (
            S::NeedsApproval,
            "needsApproval",
            "Needs approval or an answer",
            "A thread waits for an approval or for your answer.",
            "hand.raised",
        ),
        (
            S::Errors,
            "errors",
            "Errors and failed turns",
            "A turn failed, or a usage limit paused it.",
            "xmark.octagon",
        ),
        (
            S::PullRequests,
            "pullRequests",
            "Pull request and CI updates",
            "Checks failed or passed, or a review came in on your pull requests.",
            "arrow.triangle.pull",
        ),
        (
            S::HostHealth,
            "hostHealth",
            "Machine health",
            "The machine is low on memory or disk.",
            "exclamationmark.triangle",
        ),
    ]
    .into_iter()
    .map(|(setting, id, title, detail, symbol)| NoticeSettingInfo {
        setting,
        key: format!("pref.notify.{id}"),
        title: title.into(),
        detail: detail.into(),
        symbol: symbol.into(),
    })
    .collect()
}

/// What a source submits.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct NoticeDraft {
    /// One notice per key (`attention:<thread>`).
    pub key: String,
    /// The event behind it (a run id): the same key and occurrence twice is one event.
    pub occurrence: Option<String>,
    pub category: NoticeCategory,
    /// `None`: the category's own.
    pub priority: Option<NoticePriority>,
    pub title: String,
    pub body: String,
    pub thread_id: Option<String>,
    pub project_id: Option<String>,
}

impl NoticeDraft {
    pub fn new(key: impl Into<String>, category: NoticeCategory, title: impl Into<String>) -> Self {
        NoticeDraft {
            key: key.into(),
            occurrence: None,
            category,
            priority: None,
            title: title.into(),
            body: String::new(),
            thread_id: None,
            project_id: None,
        }
    }
}

/// A notice of the history and of the banners.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
#[serde(rename_all = "camelCase")]
pub struct NoticeRecord {
    pub key: String,
    pub occurrence: Option<String>,
    pub category: NoticeCategory,
    pub priority: NoticePriority,
    pub title: String,
    pub body: String,
    pub thread_id: Option<String>,
    pub project_id: Option<String>,
    pub first_at_ms: i64,
    pub last_at_ms: i64,
    /// How many times it repeated.
    pub count: u32,
    pub read: bool,
    /// The request was answered, or the thread runs again.
    pub resolved: bool,
}

/// `Fix login (3)` when the event repeated.
#[uniffi::export]
pub fn notice_display_title(record: &NoticeRecord) -> String {
    if record.count > 1 {
        format!("{} ({})", record.title, record.count)
    } else {
        record.title.clone()
    }
}

/// A banner on screen.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct NoticeBanner {
    pub record: NoticeRecord,
    /// `None`: until resolved or closed.
    pub expires_at_ms: Option<i64>,
}

/// Another device of the user, as the machine last saw it.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct NoticePeer {
    pub device_id: String,
    pub platform: String,
    pub active: bool,
    pub viewing_thread_id: Option<String>,
}

/// The user's choices at the time of a decision.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct NoticePreferences {
    /// Switches turned off; a switch the user never touched is on.
    pub disabled: Vec<NoticeSetting>,
    pub system: bool,
    pub sound: bool,
    pub in_app: bool,
    pub muted_threads: Vec<String>,
    pub muted_projects: Vec<String>,
    /// Finer switches inside a setting (the phone splits questions from approvals).
    pub disabled_categories: Vec<NoticeCategory>,
    /// Categories a push of the machine brings while the app is in the background: they are
    /// recorded here without a second alert.
    pub remote_categories: Vec<NoticeCategory>,
}

impl Default for NoticePreferences {
    fn default() -> Self {
        NoticePreferences {
            disabled: vec![],
            system: true,
            sound: true,
            in_app: true,
            muted_threads: vec![],
            muted_projects: vec![],
            disabled_categories: vec![],
            remote_categories: vec![],
        }
    }
}

impl NoticePreferences {
    pub(super) fn allows(&self, c: NoticeCategory) -> bool {
        !self.disabled_categories.contains(&c)
            && c.setting().is_none_or(|s| !self.disabled.contains(&s))
    }

    pub(super) fn mutes(&self, d: &NoticeDraft) -> bool {
        d.thread_id
            .as_ref()
            .is_some_and(|t| self.muted_threads.contains(t))
            || d.project_id
                .as_ref()
                .is_some_and(|p| self.muted_projects.contains(p))
    }
}

/// What the device knows at the time of a decision.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct NoticeContext {
    /// The app is in front and the user is there.
    pub app_active: bool,
    pub viewing_thread_id: Option<String>,
    pub peers: Vec<NoticePeer>,
    /// Quiet hours: system notifications come without sound.
    pub quiet: bool,
}

/// Why a notice reached what it did.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum NoticeReason {
    Delivered,
    Duplicate,
    ViewingThread,
    Coalesced,
    Dismissed,
    Disabled,
    Muted,
    PeerActive,
    RateLimited,
    /// A push of the machine brings the alert.
    RemotePush,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, uniffi::Enum)]
#[serde(rename_all = "lowercase")]
pub enum DismissalScope {
    Key,
    Thread,
}

/// A key or a thread kept silent.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
#[serde(rename_all = "camelCase")]
pub struct NoticeDismissal {
    pub scope: DismissalScope,
    pub value: String,
    /// `None`: for good.
    pub until_ms: Option<i64>,
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Written from `NoticeCategory` and `NoticeSetting`.
    #[test]
    fn categories_and_switches() {
        let i = notice_category_info(C::Question);
        assert_eq!(
            (i.id.as_str(), i.label.as_str(), i.setting),
            ("question", "Question", Some(NoticeSetting::NeedsApproval))
        );
        assert_eq!(notice_category_info(C::Info).setting, None);
        assert_eq!(C::Failed.default_priority(), NoticePriority::High);
        assert!(NoticePriority::Low < NoticePriority::Normal);
        let s = notice_settings();
        assert_eq!(s.len(), 5);
        for x in &s {
            let on = crate::logic::settings::registry::setting_spec(x.key.clone()).unwrap();
            assert_eq!(
                on.default_value,
                Some(crate::logic::settings::SettingValue::bool(true))
            );
        }
    }
}
