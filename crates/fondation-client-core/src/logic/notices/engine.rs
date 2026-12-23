//! Decides which surfaces a notice reaches (`NoticeEngine`): one event alerts once, a repeat
//! counts, few system alerts per minute, nothing for the thread on screen, and quiet while the
//! user is on another device.

use super::model::{
    DismissalScope, NoticeBanner, NoticeCategory, NoticeContext, NoticeDismissal, NoticeDraft,
    NoticePreferences, NoticePriority, NoticeReason, NoticeRecord,
};

const BURST_PER_CATEGORY: usize = 3;
const BURST_OVERALL: usize = 5;
const BURST_MS: i64 = 60_000;
const BANNER_LIMIT: usize = 20;
pub(super) const HISTORY_LIMIT: usize = 200;

/// Where a notice goes. The history always has it, except when it is dropped.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Surfaces {
    pub history: bool,
    pub banner: bool,
    pub system: bool,
    pub sound: bool,
    pub haptic: bool,
    pub badge: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Decision {
    pub surfaces: Surfaces,
    pub reason: NoticeReason,
    pub record: Option<NoticeRecord>,
}

#[derive(Debug, Clone)]
pub struct Engine {
    pub history: Vec<NoticeRecord>,
    pub banners: Vec<NoticeBanner>,
    pub dismissals: Vec<NoticeDismissal>,
    history_limit: usize,
    /// Recent system alerts.
    alerts: Vec<(NoticeCategory, i64)>,
}

impl Engine {
    pub fn new(history: Vec<NoticeRecord>, dismissals: Vec<NoticeDismissal>) -> Self {
        Engine {
            history,
            banners: vec![],
            dismissals,
            history_limit: HISTORY_LIMIT,
            alerts: vec![],
        }
    }

    pub fn unread(&self) -> u32 {
        self.history.iter().filter(|r| !r.read).count() as u32
    }

    /// The most important first, then the newest.
    pub fn ordered_banners(&self) -> Vec<NoticeBanner> {
        let mut out = self.banners.clone();
        out.sort_by(|a, b| {
            let key = |x: &NoticeBanner| (x.record.priority, x.record.last_at_ms);
            key(b).cmp(&key(a))
        });
        out
    }

    pub fn is_dismissed(&self, key: &str, thread: Option<&str>, now: i64) -> bool {
        self.dismissals.iter().any(|d| {
            d.until_ms.is_none_or(|u| u > now)
                && match d.scope {
                    DismissalScope::Key => d.value == key,
                    DismissalScope::Thread => thread == Some(d.value.as_str()),
                }
        })
    }

    pub fn submit(
        &mut self,
        d: &NoticeDraft,
        p: &NoticePreferences,
        c: &NoticeContext,
        now: i64,
    ) -> Decision {
        self.dismissals
            .retain(|d| d.until_ms.is_none_or(|u| u > now));
        let index = self.history.iter().position(|r| r.key == d.key);
        let nothing = |reason, record| Decision {
            surfaces: Surfaces::default(),
            reason,
            record,
        };

        // The same event twice: two watchers, a reconnection that replays the states.
        if let Some(i) = index
            && d.occurrence.is_some()
            && self.history[i].occurrence == d.occurrence
        {
            return nothing(NoticeReason::Duplicate, Some(self.history[i].clone()));
        }
        let thread = d.thread_id.as_deref();
        if c.app_active && thread.is_some() && c.viewing_thread_id.as_deref() == thread {
            if let Some(i) = index {
                self.history[i].read = true;
            }
            return nothing(
                NoticeReason::ViewingThread,
                index.map(|i| self.history[i].clone()),
            );
        }
        let silenced = if self.is_dismissed(&d.key, thread, now) {
            Some(NoticeReason::Dismissed)
        } else if !p.allows(d.category) {
            Some(NoticeReason::Disabled)
        } else if p.mutes(d) {
            Some(NoticeReason::Muted)
        } else {
            None
        };

        // A repeat of an open or recent notice counts, without a new alert.
        if let Some(i) = index {
            let old = &self.history[i];
            let open = d.category.stays_open() && !old.resolved;
            if open || now - old.last_at_ms < d.category.coalesce_ms() {
                let mut r = self.history.remove(i);
                r.count += 1;
                r.last_at_ms = now;
                r.occurrence.clone_from(&d.occurrence);
                r.title.clone_from(&d.title);
                r.body.clone_from(&d.body);
                r.read = silenced.is_some();
                r.resolved = false;
                self.history.insert(0, r.clone());
                let banner = self.banners.iter_mut().find(|b| b.record.key == d.key);
                let surfaces = Surfaces {
                    history: true,
                    banner: banner.is_some(),
                    ..Default::default()
                };
                if let Some(b) = banner {
                    b.record = r.clone();
                    b.expires_at_ms = d.category.banner_ms().map(|t| now + t);
                }
                return Decision {
                    surfaces,
                    reason: NoticeReason::Coalesced,
                    record: Some(r),
                };
            }
        }

        let mut record = NoticeRecord {
            key: d.key.clone(),
            occurrence: d.occurrence.clone(),
            category: d.category,
            priority: d.priority.unwrap_or(d.category.default_priority()),
            title: d.title.clone(),
            body: d.body.clone(),
            thread_id: d.thread_id.clone(),
            project_id: d.project_id.clone(),
            // A new event after the window keeps the date of the first one.
            first_at_ms: index.map_or(now, |i| self.history[i].first_at_ms),
            last_at_ms: now,
            count: 1,
            read: false,
            resolved: false,
        };
        let mut surfaces = Surfaces {
            history: true,
            ..Default::default()
        };
        if let Some(reason) = silenced {
            record.read = true;
            return self.keep(record, surfaces, reason);
        }
        surfaces.badge = true;
        if c.app_active {
            if p.in_app {
                self.show_banner(&record, now);
                surfaces.banner = true;
                surfaces.haptic = record.priority >= NoticePriority::High;
            }
            return self.keep(record, surfaces, NoticeReason::Delivered);
        }
        if c.peers.iter().any(|p| p.active) {
            // The user is on another device: it shows the notice. With this very thread on its
            // screen, the user saw it.
            record.read = thread.is_some()
                && c.peers
                    .iter()
                    .any(|p| p.active && p.viewing_thread_id.as_deref() == thread);
            return self.keep(record, surfaces, NoticeReason::PeerActive);
        }
        if p.remote_categories.contains(&d.category) {
            return self.keep(record, surfaces, NoticeReason::RemotePush);
        }
        let sound = p.sound && !c.quiet;
        if !p.system && !sound {
            return self.keep(record, surfaces, NoticeReason::Delivered);
        }
        self.alerts.retain(|(_, at)| now - at < BURST_MS);
        let same = self.alerts.iter().filter(|a| a.0 == d.category).count();
        if same >= BURST_PER_CATEGORY || self.alerts.len() >= BURST_OVERALL {
            return self.keep(record, surfaces, NoticeReason::RateLimited);
        }
        self.alerts.push((d.category, now));
        surfaces.system = p.system;
        surfaces.sound = sound;
        self.keep(record, surfaces, NoticeReason::Delivered)
    }

    fn keep(&mut self, record: NoticeRecord, surfaces: Surfaces, reason: NoticeReason) -> Decision {
        self.history.retain(|r| r.key != record.key);
        self.history.insert(0, record.clone());
        self.history.truncate(self.history_limit);
        Decision {
            surfaces,
            reason,
            record: Some(record),
        }
    }

    fn show_banner(&mut self, r: &NoticeRecord, now: i64) {
        self.banners.retain(|b| b.record.key != r.key);
        self.banners.push(NoticeBanner {
            record: r.clone(),
            expires_at_ms: r.category.banner_ms().map(|t| now + t),
        });
        if self.banners.len() > BANNER_LIMIT {
            let kept: Vec<String> = self
                .ordered_banners()
                .into_iter()
                .take(BANNER_LIMIT)
                .map(|b| b.record.key)
                .collect();
            self.banners.retain(|b| kept.contains(&b.record.key));
        }
    }

    /// Takes away the banners whose time ended.
    pub fn expire(&mut self, now: i64) -> Vec<String> {
        let (gone, left): (Vec<_>, Vec<_>) = std::mem::take(&mut self.banners)
            .into_iter()
            .partition(|b| b.expires_at_ms.is_some_and(|t| t <= now));
        self.banners = left;
        gone.into_iter().map(|b| b.record.key).collect()
    }

    pub fn next_expiry(&self) -> Option<i64> {
        self.banners.iter().filter_map(|b| b.expires_at_ms).min()
    }

    fn drop_banner(&mut self, key: &str) -> bool {
        let before = self.banners.len();
        self.banners.retain(|b| b.record.key != key);
        self.banners.len() != before
    }

    fn record(&mut self, key: &str) -> Option<&mut NoticeRecord> {
        self.history.iter_mut().find(|r| r.key == key)
    }

    /// The condition cleared. `true` when something changed.
    pub fn resolve(&mut self, key: &str) -> bool {
        let changed = self
            .record(key)
            .is_some_and(|r| !std::mem::replace(&mut r.resolved, true));
        self.drop_banner(key) || changed
    }

    pub fn dismiss_banner(&mut self, key: &str, dismissal: Option<NoticeDismissal>) {
        self.drop_banner(key);
        if let Some(r) = self.record(key) {
            r.read = true;
        }
        if let Some(d) = dismissal {
            self.remove_dismissal(d.scope, &d.value);
            self.dismissals.push(d);
        }
    }

    pub fn remove_dismissal(&mut self, scope: DismissalScope, value: &str) {
        self.dismissals
            .retain(|d| !(d.scope == scope && d.value == value));
    }

    /// The user read a thread, here or at `at` on another device: a notice newer than that read
    /// stays. Answers the keys that changed, to withdraw their system notifications.
    pub fn mark_thread_read(&mut self, thread: &str, at: Option<i64>) -> Vec<String> {
        let covers = |r: &NoticeRecord| {
            r.thread_id.as_deref() == Some(thread) && at.is_none_or(|at| r.last_at_ms <= at)
        };
        let mut keys = Vec::new();
        for r in self.history.iter_mut().filter(|r| covers(r) && !r.read) {
            r.read = true;
            keys.push(r.key.clone());
        }
        self.banners.retain(|b| {
            let gone = covers(&b.record);
            if gone && !keys.contains(&b.record.key) {
                keys.push(b.record.key.clone());
            }
            !gone
        });
        keys
    }

    pub fn set_read(&mut self, key: &str, read: bool) {
        if let Some(r) = self.record(key) {
            r.read = read;
            if read {
                self.drop_banner(key);
            }
        }
    }

    pub fn mark_all_read(&mut self) -> Vec<String> {
        self.banners.clear();
        self.history
            .iter_mut()
            .filter_map(|r| (!std::mem::replace(&mut r.read, true)).then(|| r.key.clone()))
            .collect()
    }

    pub fn remove(&mut self, key: &str) {
        self.history.retain(|r| r.key != key);
        self.drop_banner(key);
    }

    pub fn clear_history(&mut self) -> Vec<String> {
        self.banners.clear();
        self.history.drain(..).map(|r| r.key).collect()
    }
}

#[cfg(test)]
pub(super) mod tests {
    use super::super::model::{NoticePeer, NoticeSetting};
    use super::*;

    const T0: i64 = 1_000_000_000;
    const S: i64 = 1000;

    fn engine() -> Engine {
        Engine::new(vec![], vec![])
    }
    fn prefs() -> NoticePreferences {
        NoticePreferences::default()
    }
    fn away() -> NoticeContext {
        NoticeContext::default()
    }
    fn here() -> NoticeContext {
        NoticeContext {
            app_active: true,
            ..Default::default()
        }
    }
    fn draft(
        key: &str,
        occurrence: Option<&str>,
        category: NoticeCategory,
        thread: &str,
    ) -> NoticeDraft {
        NoticeDraft {
            occurrence: occurrence.map(Into::into),
            thread_id: Some(thread.into()),
            ..NoticeDraft::new(key, category, "Fix login")
        }
    }
    fn finished(thread: &str, run: &str) -> NoticeDraft {
        draft(
            &format!("finished:{thread}"),
            Some(&format!("idle:{run}")),
            NoticeCategory::TurnFinished,
            thread,
        )
    }
    fn failed(run: &str) -> NoticeDraft {
        draft("failed:t1", Some(run), NoticeCategory::Failed, "t1")
    }
    fn peer(active: bool, viewing: Option<&str>) -> NoticeContext {
        NoticeContext {
            peers: vec![NoticePeer {
                device_id: "mac".into(),
                platform: "macos".into(),
                active,
                viewing_thread_id: viewing.map(Into::into),
            }],
            ..Default::default()
        }
    }

    #[test]
    fn background_delivers_system_and_sound() {
        let mut e = engine();
        let d = e.submit(&finished("t1", "r1"), &prefs(), &away(), T0);
        assert_eq!(d.reason, NoticeReason::Delivered);
        let s = d.surfaces;
        assert!(s.system && s.sound && s.history && s.badge && !s.banner);
        assert_eq!(e.unread(), 1);
    }

    #[test]
    fn foreground_shows_banner_not_system() {
        let mut e = engine();
        let s = e
            .submit(&finished("t1", "r1"), &prefs(), &here(), T0)
            .surfaces;
        assert!(s.banner && !s.system && !s.haptic);
        assert_eq!(e.ordered_banners().len(), 1);
        assert!(
            e.submit(&failed("r"), &prefs(), &here(), T0)
                .surfaces
                .haptic
        );
    }

    #[test]
    fn same_event_twice_is_dropped() {
        let mut e = engine();
        e.submit(&finished("t1", "r1"), &prefs(), &away(), T0);
        let d = e.submit(&finished("t1", "r1"), &prefs(), &away(), T0 + S);
        assert_eq!(
            (d.reason, d.surfaces),
            (NoticeReason::Duplicate, Surfaces::default())
        );
        assert_eq!((e.history.len(), e.history[0].count), (1, 1));
    }

    #[test]
    fn repeated_failures_coalesce_with_count() {
        let mut e = engine();
        assert!(
            e.submit(&failed("r1"), &prefs(), &away(), T0)
                .surfaces
                .system
        );
        for (run, at) in [("r2", 30), ("r3", 60)] {
            let d = e.submit(&failed(run), &prefs(), &away(), T0 + at * S);
            assert_eq!(d.reason, NoticeReason::Coalesced);
            assert!(!d.surfaces.system);
        }
        assert_eq!((e.history.len(), e.history[0].count), (1, 3));
        assert_eq!(
            super::super::model::notice_display_title(&e.history[0]),
            "Fix login (3)"
        );
    }

    #[test]
    fn repeat_after_window_alerts_again() {
        let mut e = engine();
        e.submit(&failed("r1"), &prefs(), &away(), T0);
        let d = e.submit(&failed("r2"), &prefs(), &away(), T0 + 11 * 60 * S);
        assert!(d.reason == NoticeReason::Delivered && d.surfaces.system);
        assert_eq!((e.history.len(), e.history[0].first_at_ms), (1, T0));
    }

    #[test]
    fn open_approval_coalesces_until_resolved() {
        let mut e = engine();
        let ask = |n: &str| draft("attention:t1", Some(n), NoticeCategory::Approval, "t1");
        e.submit(&ask("a"), &prefs(), &here(), T0);
        let again = e.submit(&ask("b"), &prefs(), &here(), T0 + 3600 * S);
        assert_eq!(again.reason, NoticeReason::Coalesced);
        assert_eq!(e.ordered_banners()[0].record.count, 2);
        assert!(e.resolve("attention:t1"));
        assert!(e.ordered_banners().is_empty());
        let next = e.submit(&ask("c"), &prefs(), &here(), T0 + 3700 * S);
        assert!(next.reason == NoticeReason::Delivered && next.surfaces.banner);
    }

    #[test]
    fn viewing_thread_never_notifies() {
        let mut e = engine();
        let mut c = here();
        c.viewing_thread_id = Some("t1".into());
        let d = e.submit(&finished("t1", "r1"), &prefs(), &c, T0);
        assert_eq!(
            (d.reason, d.surfaces),
            (NoticeReason::ViewingThread, Surfaces::default())
        );
        assert!(e.history.is_empty());
        // In the background the thread is not on screen.
        c.app_active = false;
        assert!(
            e.submit(&finished("t1", "r1"), &prefs(), &c, T0)
                .surfaces
                .system
        );
    }

    #[test]
    fn another_active_device_keeps_this_one_quiet() {
        let mut e = engine();
        let d = e.submit(&finished("t1", "r1"), &prefs(), &peer(true, None), T0);
        assert_eq!(d.reason, NoticeReason::PeerActive);
        assert!(!d.surfaces.system && !d.surfaces.sound && d.surfaces.history);
        assert_eq!(e.unread(), 1);
        let mut e = engine();
        e.submit(&finished("t1", "r1"), &prefs(), &peer(true, Some("t1")), T0);
        assert_eq!(e.unread(), 0);
        let mut e = engine();
        assert!(
            e.submit(&finished("t1", "r1"), &prefs(), &peer(false, None), T0)
                .surfaces
                .system
        );
    }

    #[test]
    fn disabled_category_stays_in_history_read() {
        let mut e = engine();
        let p = NoticePreferences {
            disabled: vec![NoticeSetting::TurnFinished],
            ..prefs()
        };
        let d = e.submit(&finished("t1", "r1"), &p, &away(), T0);
        assert_eq!(d.reason, NoticeReason::Disabled);
        assert_eq!(
            d.surfaces,
            Surfaces {
                history: true,
                ..Default::default()
            }
        );
        assert_eq!(e.unread(), 0);
    }

    #[test]
    fn muted_thread_and_project() {
        let mut d = finished("t1", "r1");
        d.project_id = Some("p1".into());
        for p in [
            NoticePreferences {
                muted_threads: vec!["t1".into()],
                ..prefs()
            },
            NoticePreferences {
                muted_projects: vec!["p1".into()],
                ..prefs()
            },
        ] {
            assert_eq!(
                engine().submit(&d, &p, &away(), T0).reason,
                NoticeReason::Muted
            );
        }
    }

    #[test]
    fn sound_and_system_are_apart() {
        let go = |system, sound, quiet| {
            let p = NoticePreferences {
                system,
                sound,
                ..prefs()
            };
            let c = NoticeContext { quiet, ..away() };
            let s = engine().submit(&finished("t1", "r1"), &p, &c, T0).surfaces;
            (s.system, s.sound)
        };
        assert_eq!(go(true, false, false), (true, false));
        assert_eq!(go(true, true, true), (true, false));
        assert_eq!(go(false, true, false), (false, true));
        assert_eq!(go(false, true, true), (false, false));
    }

    #[test]
    fn rate_limit_per_category() {
        let mut e = engine();
        let mut send = |t: String, at| e.submit(&finished(&t, "r"), &prefs(), &away(), at).reason;
        let reasons: Vec<_> = (0..5).map(|i| send(format!("t{i}"), T0 + i * S)).collect();
        use NoticeReason::{Delivered, RateLimited};
        assert_eq!(
            reasons,
            [Delivered, Delivered, Delivered, RateLimited, RateLimited]
        );
        assert_eq!(send("t9".into(), T0 + 120 * S), Delivered);
        assert_eq!(e.unread(), 6);
    }

    #[test]
    fn persistent_dismissal_by_key_and_thread() {
        let mut e = engine();
        e.submit(&failed("r1"), &prefs(), &here(), T0);
        let dismissal = |scope, value: &str, until_ms| NoticeDismissal {
            scope,
            value: value.into(),
            until_ms,
        };
        e.dismiss_banner(
            "failed:t1",
            Some(dismissal(DismissalScope::Thread, "t1", None)),
        );
        let d = e.submit(&finished("t1", "r1"), &prefs(), &away(), T0 + 5 * S);
        assert_eq!(d.reason, NoticeReason::Dismissed);
        e.remove_dismissal(DismissalScope::Thread, "t1");
        let d = e.submit(&finished("t1", "r2"), &prefs(), &away(), T0 + 120 * S);
        assert_eq!(d.reason, NoticeReason::Delivered);

        let mut e = engine();
        let hour = T0 + 3600 * S;
        e.dismiss_banner(
            "host:memory",
            Some(dismissal(DismissalScope::Key, "host:memory", Some(hour))),
        );
        let mut host = NoticeDraft::new("host:memory", NoticeCategory::HostHealth, "Low memory");
        assert_eq!(
            e.submit(&host, &prefs(), &away(), T0 + 60 * S).reason,
            NoticeReason::Dismissed
        );
        host.occurrence = Some("2".into());
        assert_eq!(
            e.submit(&host, &prefs(), &away(), T0 + 7200 * S).reason,
            NoticeReason::Delivered
        );
        assert!(e.dismissals.is_empty());
    }

    #[test]
    fn banners_expire_by_category() {
        let mut e = engine();
        e.submit(&finished("t1", "r1"), &prefs(), &here(), T0);
        e.submit(
            &draft("attention:t2", None, NoticeCategory::Approval, "t2"),
            &prefs(),
            &here(),
            T0,
        );
        assert_eq!(
            e.ordered_banners()[0].record.category,
            NoticeCategory::Approval
        );
        assert_eq!(e.next_expiry(), Some(T0 + 8 * S));
        assert_eq!(e.expire(T0 + 9 * S), ["finished:t1"]);
        assert_eq!((e.banners.len(), e.next_expiry()), (1, None));
    }

    #[test]
    fn read_on_other_device_clears_only_older_notices() {
        let mut e = engine();
        e.submit(&finished("t1", "r1"), &prefs(), &here(), T0);
        assert!(e.mark_thread_read("t1", Some(T0 - 10 * S)).is_empty());
        assert_eq!(e.unread(), 1);
        assert_eq!(e.mark_thread_read("t1", Some(T0 + 10 * S)), ["finished:t1"]);
        assert!(e.unread() == 0 && e.banners.is_empty());
    }

    #[test]
    fn history_and_banners_are_bounded() {
        let mut e = engine();
        e.history_limit = 3;
        for i in 0..25 {
            e.submit(
                &finished(&format!("t{i}"), "r"),
                &prefs(),
                &here(),
                T0 + i * S,
            );
        }
        let threads: Vec<_> = e
            .history
            .iter()
            .map(|r| r.thread_id.clone().unwrap())
            .collect();
        assert_eq!(threads, ["t24", "t23", "t22"]);
        assert_eq!(e.banners.len(), BANNER_LIMIT);
        assert_eq!(e.banners[0].record.key, "finished:t5");
    }

    #[test]
    fn remote_categories_leave_the_background_alert_to_the_push() {
        let mut e = engine();
        let p = NoticePreferences {
            remote_categories: vec![NoticeCategory::TurnFinished],
            ..prefs()
        };
        let d = e.submit(&finished("t1", "r1"), &p, &away(), T0);
        assert_eq!(d.reason, NoticeReason::RemotePush);
        assert!(!d.surfaces.system && !d.surfaces.sound && d.surfaces.badge);
        let pr = draft("pr:repo#1", Some("ci"), NoticeCategory::PullRequest, "x");
        assert!(e.submit(&pr, &p, &away(), T0).surfaces.system);
        assert!(
            engine()
                .submit(&finished("t2", "r2"), &p, &here(), T0)
                .surfaces
                .banner
        );
    }
}
