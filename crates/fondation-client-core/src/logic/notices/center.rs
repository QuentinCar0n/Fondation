//! The notices of the device (`NoticeCenter`): the engine, its history on disk, and what the app
//! must do after each change.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard};

use serde::de::DeserializeOwned;
use serde_json::json;

use super::engine::{Decision, Engine};
use super::model::{
    DismissalScope, NoticeBanner, NoticeCategory, NoticeContext, NoticeDismissal, NoticeDraft,
    NoticePeer, NoticePreferences, NoticePriority, NoticeReason, NoticeRecord,
};
use super::watch::{NoticeThread, stale_attention};
use crate::logic::state::DeviceState;

const HISTORY_KEY: &str = "fondation.notices.history";
const DISMISSALS_KEY: &str = "fondation.notices.dismissals";

/// How loud a system notification is.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum NoticeInterruption {
    /// Breaks through a focus mode: a request waits.
    TimeSensitive,
    Active,
    Passive,
}

/// A system notification to post. A repeat has the same id and takes the place of the first.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SystemNotice {
    pub id: String,
    pub title: String,
    pub body: String,
    /// Groups the notifications of one thread.
    pub group: String,
    /// `fondation.<category>`: its buttons and its channel.
    pub category_id: String,
    /// For a tap.
    pub thread_id: Option<String>,
    pub sound: bool,
    pub interruption: NoticeInterruption,
}

/// The vibration of a banner, on the phone.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum NoticeHaptic {
    Error,
    Warning,
}

/// What the app does after a change.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct NoticeEffects {
    /// Why a submitted notice reached what it did; `None` for the other calls.
    pub reason: Option<NoticeReason>,
    pub record: Option<NoticeRecord>,
    pub system: Option<SystemNotice>,
    /// A sound alone, when system notifications are off.
    pub play_sound: bool,
    pub haptic: Option<NoticeHaptic>,
    /// System notifications to take back.
    pub withdraw: Vec<String>,
    /// Unread notices, for the icon.
    pub badge: u32,
    /// Threads read here to tell the other devices (`POST /api/notifications/read`).
    pub tell_read: Option<String>,
    /// Call `expire` then (Unix ms), 50 ms from now at the earliest.
    pub next_expiry_ms: Option<i64>,
}

struct Inner {
    engine: Engine,
    peers: Vec<NoticePeer>,
    /// Newest notice of a thread already told to the other devices.
    told: HashMap<String, i64>,
}

/// One for the app.
#[derive(uniffi::Object)]
pub struct NoticeCenter {
    state: Arc<DeviceState>,
    inner: Mutex<Inner>,
}

/// Title and body of a system notification for a record.
fn system_notice(r: &NoticeRecord, sound: bool) -> SystemNotice {
    SystemNotice {
        id: r.key.clone(),
        title: r.title.clone(),
        body: if r.count > 1 {
            format!("{} ({} times)", r.body, r.count)
        } else {
            r.body.clone()
        },
        group: r
            .thread_id
            .clone()
            .unwrap_or_else(|| r.category.id().into()),
        category_id: format!("fondation.{}", r.category.id()),
        thread_id: r.thread_id.clone(),
        sound,
        interruption: if r.priority >= NoticePriority::High && r.category.stays_open() {
            NoticeInterruption::TimeSensitive
        } else if sound {
            NoticeInterruption::Active
        } else {
            NoticeInterruption::Passive
        },
    }
}

impl NoticeCenter {
    fn inner(&self) -> MutexGuard<'_, Inner> {
        self.inner.lock().unwrap_or_else(|p| p.into_inner())
    }

    /// Saves the history and answers what is left to do.
    fn after(&self, inner: &Inner, withdraw: Vec<String>) -> NoticeEffects {
        for (key, value) in [
            (HISTORY_KEY, json!(inner.engine.history)),
            (DISMISSALS_KEY, json!(inner.engine.dismissals)),
        ] {
            if let Err(e) = self.state.set_pref(key, value) {
                tracing::error!("notices not saved: {e}");
            }
        }
        NoticeEffects {
            reason: None,
            record: None,
            system: None,
            play_sound: false,
            haptic: None,
            withdraw,
            badge: inner.engine.unread(),
            tell_read: None,
            next_expiry_ms: inner.engine.next_expiry(),
        }
    }
}

#[uniffi::export]
impl NoticeCenter {
    /// Takes back the history of the last run.
    #[uniffi::constructor]
    pub fn new(state: Arc<DeviceState>) -> Arc<Self> {
        fn read<T: DeserializeOwned>(state: &DeviceState, key: &str) -> Vec<T> {
            state
                .pref(key)
                .and_then(|v| serde_json::from_value(v).ok())
                .unwrap_or_default()
        }
        let engine = Engine::new(read(&state, HISTORY_KEY), read(&state, DISMISSALS_KEY));
        Arc::new(NoticeCenter {
            state,
            inner: Mutex::new(Inner {
                engine,
                peers: vec![],
                told: HashMap::new(),
            }),
        })
    }

    /// Newest first.
    pub fn history(&self) -> Vec<NoticeRecord> {
        self.inner().engine.history.clone()
    }

    /// In display order: the first one shows, the others are `+N more`.
    pub fn banners(&self) -> Vec<NoticeBanner> {
        self.inner().engine.ordered_banners()
    }

    pub fn unread_count(&self) -> u32 {
        self.inner().engine.unread()
    }

    /// Thread approvals and questions still open: they count on the bell too.
    pub fn open_requests(&self) -> Vec<NoticeRecord> {
        let open = |r: &&NoticeRecord| r.category.stays_open() && !r.resolved;
        self.inner()
            .engine
            .history
            .iter()
            .filter(open)
            .cloned()
            .collect()
    }

    /// Routes a notice. `banner` false: the caller shows it itself. The peers of `context` are
    /// the ones of `set_peers`.
    pub fn submit(
        &self,
        draft: NoticeDraft,
        mut preferences: NoticePreferences,
        mut context: NoticeContext,
        banner: bool,
        now_ms: i64,
    ) -> NoticeEffects {
        preferences.in_app &= banner;
        let mut inner = self.inner();
        context.peers.clone_from(&inner.peers);
        let Decision {
            surfaces,
            reason,
            record,
        } = inner.engine.submit(&draft, &preferences, &context, now_ms);
        let mut out = self.after(&inner, vec![]);
        out.reason = Some(reason);
        if let Some(r) = &record {
            out.system = surfaces.system.then(|| system_notice(r, surfaces.sound));
            out.play_sound = surfaces.sound && !surfaces.system;
            out.haptic = surfaces.haptic.then_some(match r.category {
                NoticeCategory::Failed | NoticeCategory::Error => NoticeHaptic::Error,
                _ => NoticeHaptic::Warning,
            });
        }
        out.record = record;
        out
    }

    /// The conditions behind these notices cleared.
    pub fn resolve(&self, keys: Vec<String>) -> NoticeEffects {
        let mut inner = self.inner();
        let gone = keys
            .into_iter()
            .filter(|k| inner.engine.resolve(k))
            .collect();
        self.after(&inner, gone)
    }

    /// Clears the open requests whose thread no longer waits. Call it with each thread list
    /// loaded: a request answered elsewhere, or while the app was closed, leaves the bell.
    pub fn reconcile_requests(&self, threads: Vec<NoticeThread>) -> NoticeEffects {
        let stale = stale_attention(&self.inner().engine.history, &threads);
        self.resolve(stale)
    }

    /// Closes a banner. A dismissal keeps its key or thread silent until it ends.
    pub fn dismiss_banner(&self, key: String, dismissal: Option<NoticeDismissal>) -> NoticeEffects {
        let mut inner = self.inner();
        inner.engine.dismiss_banner(&key, dismissal);
        self.after(&inner, vec![])
    }

    pub fn remove_dismissal(&self, scope: DismissalScope, value: String) -> NoticeEffects {
        let mut inner = self.inner();
        inner.engine.remove_dismissal(scope, &value);
        self.after(&inner, vec![])
    }

    pub fn is_thread_dismissed(&self, thread_id: String, now_ms: i64) -> bool {
        self.inner()
            .engine
            .is_dismissed("", Some(&thread_id), now_ms)
    }

    /// The user has a thread on screen. Its reading is told once per newer notice, however often
    /// this is called.
    pub fn thread_read_here(&self, thread_id: String) -> NoticeEffects {
        let mut inner = self.inner();
        let newest = inner
            .engine
            .history
            .iter()
            .filter(|r| r.thread_id.as_deref() == Some(&thread_id))
            .map(|r| r.last_at_ms)
            .max();
        let keys = inner.engine.mark_thread_read(&thread_id, None);
        let tell = newest.filter(|n| inner.told.get(&thread_id).is_none_or(|t| n > t));
        if let Some(n) = tell {
            inner.told.insert(thread_id.clone(), n);
        }
        let mut out = self.after(&inner, keys);
        out.tell_read = tell.map(|_| thread_id);
        out
    }

    /// Another device read a thread at `at_ms`, in the clock of this one.
    pub fn thread_read_elsewhere(&self, thread_id: String, at_ms: i64) -> NoticeEffects {
        let mut inner = self.inner();
        let keys = inner.engine.mark_thread_read(&thread_id, Some(at_ms));
        self.after(&inner, keys)
    }

    pub fn set_read(&self, key: String, read: bool) -> NoticeEffects {
        let mut inner = self.inner();
        inner.engine.set_read(&key, read);
        self.after(&inner, if read { vec![key] } else { vec![] })
    }

    pub fn mark_all_read(&self) -> NoticeEffects {
        let mut inner = self.inner();
        let keys = inner.engine.mark_all_read();
        self.after(&inner, keys)
    }

    pub fn remove(&self, key: String) -> NoticeEffects {
        let mut inner = self.inner();
        inner.engine.remove(&key);
        self.after(&inner, vec![key])
    }

    pub fn clear_history(&self) -> NoticeEffects {
        let mut inner = self.inner();
        let keys = inner.engine.clear_history();
        self.after(&inner, keys)
    }

    /// Takes away the banners whose time ended.
    pub fn expire(&self, now_ms: i64) -> NoticeEffects {
        let mut inner = self.inner();
        inner.engine.expire(now_ms);
        self.after(&inner, vec![])
    }

    pub fn set_peers(&self, peers: Vec<NoticePeer>) {
        self.inner().peers = peers;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn draft(key: &str, category: NoticeCategory, thread: &str) -> NoticeDraft {
        NoticeDraft {
            occurrence: Some("1".into()),
            thread_id: Some(thread.into()),
            ..NoticeDraft::new(key, category, "T")
        }
    }
    fn submit(c: &NoticeCenter, d: NoticeDraft, now: i64) -> NoticeEffects {
        c.submit(
            d,
            NoticePreferences::default(),
            NoticeContext::default(),
            true,
            now,
        )
    }

    #[test]
    fn delivers_withdraws_and_persists() {
        let d = DeviceState::in_memory();
        let c = NoticeCenter::new(d.clone());
        let e = submit(
            &c,
            draft("finished:t1", NoticeCategory::TurnFinished, "t1"),
            1000,
        );
        let s = e.system.unwrap();
        assert_eq!(
            (s.id.as_str(), s.category_id.as_str(), s.group.as_str()),
            ("finished:t1", "fondation.turnFinished", "t1")
        );
        assert_eq!((s.interruption, e.badge), (NoticeInterruption::Active, 1));
        let first = c.thread_read_here("t1".into());
        assert_eq!(first.withdraw, ["finished:t1"]);
        assert_eq!((first.tell_read.as_deref(), first.badge), (Some("t1"), 0));
        // Told once, not on every call.
        let again = c.thread_read_here("t1".into());
        assert_eq!((again.tell_read, again.withdraw.len()), (None, 0));
        let c = NoticeCenter::new(d);
        assert_eq!(c.history()[0].key, "finished:t1");
        assert!(c.history()[0].read);
    }

    #[test]
    fn remote_read_withdraws() {
        let c = NoticeCenter::new(DeviceState::in_memory());
        let e = submit(
            &c,
            draft("attention:t2", NoticeCategory::Approval, "t2"),
            1000,
        );
        assert_eq!(
            e.system.unwrap().interruption,
            NoticeInterruption::TimeSensitive
        );
        assert_eq!(c.open_requests().len(), 1);
        assert_eq!(
            c.thread_read_elsewhere("t2".into(), 6000).withdraw,
            ["attention:t2"]
        );
        assert_eq!(c.unread_count(), 0);
        assert_eq!(c.reconcile_requests(vec![]).withdraw, ["attention:t2"]);
        assert!(c.open_requests().is_empty());
    }

    /// Written from `NoticeCenter.submit` and `SystemNoticeDeliverer`.
    #[test]
    fn banners_sound_and_haptics() {
        let c = NoticeCenter::new(DeviceState::in_memory());
        let here = NoticeContext {
            app_active: true,
            ..Default::default()
        };
        let go = |key: &str, category, banner| {
            c.submit(
                draft(key, category, "t"),
                NoticePreferences::default(),
                here.clone(),
                banner,
                1000,
            )
        };
        let e = go("a", NoticeCategory::Failed, true);
        assert_eq!(
            (e.haptic, e.next_expiry_ms),
            (Some(NoticeHaptic::Error), Some(21_000))
        );
        assert_eq!(
            go("b", NoticeCategory::Approval, true).haptic,
            Some(NoticeHaptic::Warning)
        );
        assert_eq!(go("c", NoticeCategory::Failed, false).haptic, None);
        assert_eq!(c.banners().len(), 2);
        let p = NoticePreferences {
            system: false,
            ..Default::default()
        };
        let d = draft("d", NoticeCategory::TurnFinished, "t9");
        let e = c.submit(d, p, NoticeContext::default(), true, 1000);
        assert!(e.play_sound && e.system.is_none());
        let mut r = c.history()[0].clone();
        r.body = "Failed".into();
        r.count = 3;
        assert_eq!(system_notice(&r, false).body, "Failed (3 times)");
        assert_eq!(
            system_notice(&r, false).interruption,
            NoticeInterruption::Passive
        );
    }
}
