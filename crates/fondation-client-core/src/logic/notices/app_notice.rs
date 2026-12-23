//! Actionable notices (`AppNotice.swift`): what waits for the user outside a thread (a device that
//! wants to join the account or to connect to the machine, a remote desktop request, a bot), with
//! the short notices of the connection.

use serde::{Deserialize, Serialize};

use super::center::{NoticeInterruption, SystemNotice};
use crate::logic::approvals::verbs::ApprovalScope;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, uniffi::Enum)]
#[serde(rename_all = "camelCase")]
pub enum AppNoticeKind {
    /// A device wants to join the Fondation account.
    DeviceApproval,
    /// A device wants to connect to this machine.
    PairingRequest,
    /// A device asks to control the screen of this machine.
    RemoteDesktopConsent,
    BotApproval,
    /// The connection to a machine was lost or came back.
    Connection,
    RunFinished,
    RunFailed,
    Info,
    /// An extension waits for an OK, outside any thread.
    ExtensionApproval,
    /// An extension was stopped after repeated crashes.
    ExtensionStopped,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum AppNoticeRole {
    Destructive,
    Secondary,
    Primary,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct AppNoticeAction {
    pub id: String,
    pub title: String,
    pub role: AppNoticeRole,
}

/// Button of a system notification: this prefix and the action id.
const ACTION_PREFIX: &str = "fondation.notice.action.";
/// Group of the system notifications of actionable notices.
const GROUP: &str = "fondation.notices";

pub(super) const APPROVE: &str = "approve";
pub(super) const DENY: &str = "deny";
pub(super) const ALWAYS_ALLOW: &str = "alwaysAllow";
pub(super) const RETRY: &str = "retry";

fn action(id: &str) -> AppNoticeAction {
    use AppNoticeRole::*;
    let (title, role) = match id {
        APPROVE => ("Allow", Primary),
        DENY => ("Not now", Destructive),
        "allowOnce" => ("Allow once", Primary),
        ALWAYS_ALLOW => ("Always allow", Secondary),
        RETRY => ("Retry", Secondary),
        _ => ("Open", Secondary),
    };
    AppNoticeAction {
        id: id.into(),
        title: title.into(),
        role,
    }
}

use AppNoticeKind as K;

impl AppNoticeKind {
    pub const ALL: [K; 10] = [
        K::DeviceApproval,
        K::PairingRequest,
        K::RemoteDesktopConsent,
        K::BotApproval,
        K::Connection,
        K::RunFinished,
        K::RunFailed,
        K::Info,
        K::ExtensionApproval,
        K::ExtensionStopped,
    ];

    fn id(self) -> &'static str {
        match self {
            K::DeviceApproval => "deviceApproval",
            K::PairingRequest => "pairingRequest",
            K::RemoteDesktopConsent => "remoteDesktopConsent",
            K::BotApproval => "botApproval",
            K::Connection => "connection",
            K::RunFinished => "runFinished",
            K::RunFailed => "runFailed",
            K::Info => "info",
            K::ExtensionApproval => "extensionApproval",
            K::ExtensionStopped => "extensionStopped",
        }
    }

    /// The buttons of a notice that does not bring its own.
    pub fn standard_actions(self) -> Vec<AppNoticeAction> {
        let ids: &[&str] = match self {
            K::DeviceApproval | K::PairingRequest | K::BotApproval => &[APPROVE, DENY],
            K::ExtensionApproval => &[DENY, APPROVE],
            K::RemoteDesktopConsent => &["allowOnce", ALWAYS_ALLOW, DENY],
            K::Connection => &[RETRY],
            K::RunFinished | K::RunFailed => &["open"],
            K::Info | K::ExtensionStopped => &[],
        };
        ids.iter().map(|id| action(id)).collect()
    }
}

/// A button of a system notification. All of them need the device unlocked; `Secondary` also
/// brings the app to the front.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SystemNoticeButton {
    pub identifier: String,
    pub title: String,
    pub role: AppNoticeRole,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct AppNoticeKindInfo {
    pub kind: AppNoticeKind,
    /// SF Symbol of the Apple apps.
    pub symbol: String,
    /// In the inbox.
    pub label: String,
    /// Category of its system notification.
    pub category_id: String,
    pub actions: Vec<AppNoticeAction>,
    /// Without "Always allow": anyone can click a banner, a remote viewer included, so that one
    /// is only in the app, after the owner confirms.
    pub system_buttons: Vec<SystemNoticeButton>,
}

/// Every kind: the app registers one notification category (or channel) for each.
#[uniffi::export]
pub fn app_notice_kinds() -> Vec<AppNoticeKindInfo> {
    let info = |kind: AppNoticeKind| {
        let (symbol, label) = match kind {
            K::DeviceApproval => ("person.badge.key.fill", "New device"),
            K::PairingRequest => ("iphone.badge.play", "Connection request"),
            K::RemoteDesktopConsent => ("display", "Remote desktop"),
            K::BotApproval => ("hand.raised.fill", "Bot approval"),
            K::Connection => ("wifi.exclamationmark", "Connection"),
            K::RunFinished => ("checkmark.circle.fill", "Run finished"),
            K::RunFailed => ("xmark.octagon.fill", "Run failed"),
            K::Info => ("info.circle.fill", "Information"),
            K::ExtensionApproval => ("puzzlepiece.extension.fill", "Extension approval"),
            K::ExtensionStopped => ("exclamationmark.triangle.fill", "Extension stopped"),
        };
        let actions = kind.standard_actions();
        AppNoticeKindInfo {
            kind,
            symbol: symbol.into(),
            label: label.into(),
            category_id: category_id(kind),
            system_buttons: actions
                .iter()
                .filter(|a| a.id != ALWAYS_ALLOW)
                .map(|a| SystemNoticeButton {
                    identifier: format!("{ACTION_PREFIX}{}", a.id),
                    title: a.title.clone(),
                    role: a.role,
                })
                .collect(),
            actions,
        }
    };
    K::ALL.into_iter().map(info).collect()
}

fn category_id(kind: AppNoticeKind) -> String {
    format!("fondation.notice.{}", kind.id())
}

/// The action behind a button of a system notification; `None` for a plain click.
pub(super) fn action_of_button(identifier: &str) -> Option<&str> {
    identifier.strip_prefix(ACTION_PREFIX)
}

/// Destructive first, primary last (trailing), as in system alerts.
#[uniffi::export]
pub fn notice_actions_in_order(mut actions: Vec<AppNoticeAction>) -> Vec<AppNoticeAction> {
    actions.sort_by_key(|a| a.role as u8);
    actions
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum AppNoticeState {
    /// Waits for an answer or, without actions, is current.
    Pending,
    /// Answered here (`outcome` is the action) or elsewhere (no `outcome`).
    Resolved,
    Expired,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct AppNotice {
    /// Stable, from the source (`app_notice_id`): posting it again updates the notice.
    pub id: String,
    pub kind: AppNoticeKind,
    pub title: String,
    pub body: String,
    /// The device or machine it is about, under the title.
    pub source: Option<String>,
    pub actions: Vec<AppNoticeAction>,
    pub created_at_ms: i64,
    pub expires_at_ms: Option<i64>,
    pub state: AppNoticeState,
    /// The action that answered it here.
    pub outcome: Option<String>,
    pub resolved_at_ms: Option<i64>,
    /// Banner and system notification when it arrives; false: inbox only.
    pub alert: bool,
    /// A thread to open from the inbox.
    pub thread_id: Option<String>,
}

impl AppNotice {
    pub fn new(id: impl Into<String>, kind: K, title: impl Into<String>, now: i64) -> Self {
        AppNotice {
            id: id.into(),
            kind,
            title: title.into(),
            body: String::new(),
            source: None,
            actions: kind.standard_actions(),
            created_at_ms: now,
            expires_at_ms: None,
            state: AppNoticeState::Pending,
            outcome: None,
            resolved_at_ms: None,
            alert: true,
            thread_id: None,
        }
    }

    pub fn needs_answer(&self) -> bool {
        self.pending() && !self.actions.is_empty()
    }

    pub fn pending(&self) -> bool {
        self.state == AppNoticeState::Pending
    }

    pub(super) fn system(&self) -> SystemNotice {
        let source = self.source.as_deref().unwrap_or("");
        let parts = [source, self.body.as_str()];
        SystemNotice {
            id: self.id.clone(),
            title: self.title.clone(),
            body: parts
                .into_iter()
                .filter(|s| !s.is_empty())
                .collect::<Vec<_>>()
                .join(". "),
            group: GROUP.into(),
            category_id: category_id(self.kind),
            thread_id: self.thread_id.clone(),
            sound: true,
            interruption: if self.needs_answer() {
                NoticeInterruption::TimeSensitive
            } else {
                NoticeInterruption::Active
            },
        }
    }
}

/// A pending notice with the buttons of its kind. The app fills in the rest.
#[uniffi::export]
pub fn new_app_notice(id: String, kind: AppNoticeKind, title: String, now_ms: i64) -> AppNotice {
    AppNotice::new(id, kind, title, now_ms)
}

/// Under a notice of Recent; `None` while it waits.
#[uniffi::export]
pub fn app_notice_outcome(notice: &AppNotice) -> Option<String> {
    let word = match notice.state {
        AppNoticeState::Pending => return None,
        AppNoticeState::Expired => "Expired",
        AppNoticeState::Resolved => match notice.outcome.as_deref() {
            Some(APPROVE) => ApprovalScope::Once.outcome(),
            Some(DENY) => ApprovalScope::Decline.outcome(),
            Some("allowOnce") => "Allowed once",
            Some(ALWAYS_ALLOW) => "Always allowed",
            Some(_) => "Done",
            None if notice.kind == K::Connection => "Back online",
            None => "Answered elsewhere",
        },
    };
    Some(word.into())
}

/// What an id is made from, so a source and the surfaces agree on which notice is which.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum AppNoticeSource {
    AccountDevice,
    PairRequest,
    RemoteDesktop,
    Connection,
    Bot,
}

#[uniffi::export]
pub fn app_notice_id(source: AppNoticeSource, id: &str) -> String {
    let prefix = match source {
        AppNoticeSource::AccountDevice => "device",
        AppNoticeSource::PairRequest => "pair",
        AppNoticeSource::RemoteDesktop => "desktop",
        AppNoticeSource::Connection => "connection",
        AppNoticeSource::Bot => "bot",
    };
    format!("{prefix}:{id}")
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum PostResult {
    New,
    Updated,
    Ignored,
}

/// Pending and recent notices, and which ones show a banner.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Book {
    /// Newest first.
    pub notices: Vec<AppNotice>,
    /// Notices with a banner, oldest first: the first one shows.
    banner_ids: Vec<String>,
    recent_limit: usize,
}

impl Default for Book {
    fn default() -> Self {
        Book {
            notices: vec![],
            banner_ids: vec![],
            recent_limit: 40,
        }
    }
}

impl Book {
    pub fn notice(&self, id: &str) -> Option<&AppNotice> {
        self.notices.iter().find(|n| n.id == id)
    }

    pub fn is_pending(&self, id: &str) -> bool {
        self.notice(id).is_some_and(AppNotice::pending)
    }

    pub fn list(&self, pending: bool) -> Vec<AppNotice> {
        let of = |n: &&AppNotice| n.pending() == pending;
        self.notices.iter().filter(of).cloned().collect()
    }

    pub fn banners(&self) -> Vec<AppNotice> {
        let ids = self.banner_ids.iter();
        ids.filter_map(|id| self.notice(id)).cloned().collect()
    }

    /// A notice already answered is not brought back by a late read of its source: a new request
    /// needs a new id.
    pub fn post(&mut self, mut n: AppNotice) -> PostResult {
        if let Some(old) = self.notices.iter_mut().find(|o| o.id == n.id) {
            n.created_at_ms = old.created_at_ms;
            if !old.pending() || *old == n {
                return PostResult::Ignored;
            }
            if !n.pending() {
                self.banner_ids.retain(|id| *id != n.id);
            }
            *old = n;
            return PostResult::Updated;
        }
        if n.pending() && n.alert {
            self.banner_ids.push(n.id.clone());
        }
        self.notices.insert(0, n);
        self.prune();
        PostResult::New
    }

    /// The notice ended. False when it had already.
    pub fn resolve(
        &mut self,
        id: &str,
        state: AppNoticeState,
        outcome: Option<&str>,
        at: i64,
    ) -> bool {
        let open = |n: &AppNotice| n.id == id && n.pending();
        let Some(i) = self.notices.iter().position(open) else {
            return false;
        };
        let mut n = self.notices.remove(i);
        n.state = state;
        n.outcome = outcome.map(Into::into);
        n.resolved_at_ms = Some(at);
        self.hide_banner(id);
        // Recent stays newest first by when it ended.
        let first_recent = self.notices.iter().position(|n| !n.pending());
        self.notices
            .insert(first_recent.unwrap_or(self.notices.len()), n);
        self.prune();
        true
    }

    /// Expires what ran out of time and answers their ids.
    pub fn expire(&mut self, now: i64) -> Vec<String> {
        let over = |n: &&AppNotice| n.pending() && n.expires_at_ms.is_some_and(|t| t <= now);
        let gone: Vec<String> = self
            .notices
            .iter()
            .filter(over)
            .map(|n| n.id.clone())
            .collect();
        for id in &gone {
            self.resolve(id, AppNoticeState::Expired, None, now);
        }
        gone
    }

    pub fn next_expiry(&self) -> Option<i64> {
        let pending = self.notices.iter().filter(|n| n.pending());
        pending.filter_map(|n| n.expires_at_ms).min()
    }

    /// Closes the banner only: the notice still waits in the inbox.
    pub fn hide_banner(&mut self, id: &str) {
        self.banner_ids.retain(|b| b != id);
    }

    /// Removes one recent notice, or all of them. One that waits stays.
    pub fn remove_recent(&mut self, id: Option<&str>) {
        self.notices
            .retain(|n| n.pending() || id.is_some_and(|id| n.id != id));
    }

    fn prune(&mut self) {
        let mut left = self.recent_limit;
        self.notices.retain(|n| {
            let keep = n.pending() || left > 0;
            if !n.pending() {
                left = left.saturating_sub(1);
            }
            keep
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const T0: i64 = 1_000_000_000;

    fn notice(id: &str) -> AppNotice {
        AppNotice::new(id, K::DeviceApproval, format!("T {id}"), T0)
    }
    fn end(b: &mut Book, id: &str, outcome: Option<&str>, at: i64) -> bool {
        b.resolve(id, AppNoticeState::Resolved, outcome, at)
    }
    fn ids(list: Vec<AppNotice>) -> Vec<String> {
        list.into_iter().map(|n| n.id).collect()
    }

    #[test]
    fn new_pending_notice_shows_banner() {
        let mut b = Book::default();
        assert_eq!(b.post(notice("a")), PostResult::New);
        assert_eq!(ids(b.banners()), ["a"]);
        assert!(b.notices[0].needs_answer());
        assert_eq!(b.post(notice("a")), PostResult::Ignored);
    }

    #[test]
    fn inbox_only_notice_has_no_banner() {
        let mut b = Book::default();
        b.post(AppNotice {
            alert: false,
            ..AppNotice::new("c", K::Connection, "T", T0)
        });
        assert!(b.banners().is_empty());
        assert_eq!(b.list(true).len(), 1);
    }

    #[test]
    fn resolve_moves_to_recent_and_cannot_come_back() {
        let mut b = Book::default();
        b.post(notice("a"));
        assert!(end(&mut b, "a", Some(APPROVE), T0));
        assert!(b.list(true).is_empty() && b.banners().is_empty());
        assert_eq!(
            app_notice_outcome(&b.notices[0]).as_deref(),
            Some("Allowed")
        );
        assert_eq!(b.post(notice("a")), PostResult::Ignored);
        assert!(!end(&mut b, "a", None, T0));
    }

    #[test]
    fn update_keeps_creation_date_and_banner() {
        let mut b = Book::default();
        b.post(notice("a"));
        let n = AppNotice {
            title: "New title".into(),
            created_at_ms: T0 + 50_000,
            ..notice("a")
        };
        assert_eq!(b.post(n), PostResult::Updated);
        let n = b.notice("a").unwrap();
        assert_eq!((n.created_at_ms, n.title.as_str()), (T0, "New title"));
        assert_eq!(b.banners().len(), 1);
    }

    #[test]
    fn expiry() {
        let mut b = Book::default();
        b.post(AppNotice {
            expires_at_ms: Some(T0 + 10_000),
            ..notice("a")
        });
        b.post(notice("b"));
        assert_eq!(b.next_expiry(), Some(T0 + 10_000));
        assert!(b.expire(T0 + 5_000).is_empty());
        assert_eq!(b.expire(T0 + 11_000), ["a"]);
        assert_eq!(
            app_notice_outcome(b.notice("a").unwrap()).as_deref(),
            Some("Expired")
        );
        assert_eq!(ids(b.banners()), ["b"]);
    }

    #[test]
    fn hide_banner_keeps_pending() {
        let mut b = Book::default();
        b.post(notice("a"));
        b.hide_banner("a");
        assert!(b.banners().is_empty() && b.is_pending("a"));
    }

    #[test]
    fn recent_is_pruned() {
        let mut b = Book {
            recent_limit: 3,
            ..Default::default()
        };
        for i in 0..6 {
            b.post(notice(&i.to_string()));
            end(&mut b, &i.to_string(), None, T0 + i * 1000);
        }
        assert_eq!(ids(b.list(false)), ["5", "4", "3"]);
    }

    #[test]
    fn removes_one_recent_notice_and_keeps_pending() {
        let mut b = Book::default();
        for id in ["a", "b", "c"] {
            b.post(notice(id));
        }
        end(&mut b, "a", None, T0);
        end(&mut b, "b", None, T0);
        b.remove_recent(Some("a"));
        assert_eq!(ids(b.list(false)), ["b"]);
        b.remove_recent(Some("c"));
        b.remove_recent(None);
        assert_eq!(ids(b.notices), ["c"]);
    }

    #[test]
    fn remote_desktop_actions() {
        assert_eq!(
            app_notice_id(AppNoticeSource::RemoteDesktop, "r1"),
            "desktop:r1"
        );
        let of = |a: Vec<AppNoticeAction>| a.into_iter().map(|a| a.id).collect::<Vec<_>>();
        let actions = K::RemoteDesktopConsent.standard_actions();
        assert_eq!(of(actions.clone()), ["allowOnce", "alwaysAllow", "deny"]);
        assert_eq!(
            of(notice_actions_in_order(actions)),
            ["deny", "alwaysAllow", "allowOnce"]
        );
        let kinds = app_notice_kinds();
        let titles: Vec<&str> = kinds[2]
            .system_buttons
            .iter()
            .map(|b| b.title.as_str())
            .collect();
        assert_eq!(titles, ["Allow once", "Not now"]);
        assert_eq!(
            kinds[2].category_id,
            "fondation.notice.remoteDesktopConsent"
        );
        assert_eq!(
            kinds[2].system_buttons[1].identifier,
            "fondation.notice.action.deny"
        );
    }

    /// Written from `SystemAppNoticeDelivery.deliver`.
    #[test]
    fn system_notification_says_who_asks() {
        let n = AppNotice {
            body: "Approve only if it shows code 1.".into(),
            source: Some("iPad".into()),
            ..notice("a")
        };
        let s = n.system();
        assert_eq!(s.body, "iPad. Approve only if it shows code 1.");
        assert_eq!(
            (s.group.as_str(), s.interruption),
            ("fondation.notices", NoticeInterruption::TimeSensitive)
        );
        let done = AppNotice::new("i", K::Info, "Hi", T0).system();
        assert_eq!(
            (done.body.as_str(), done.interruption),
            ("", NoticeInterruption::Active)
        );
    }
}
