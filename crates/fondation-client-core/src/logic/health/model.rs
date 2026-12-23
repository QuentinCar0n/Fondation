//! The state of the Health page and its calls (`HealthModel.swift`, `HealthClient.swift`,
//! `HealthCollector.attachPhoneCollector`, `FondationAPI+Health.swift`).
//!
//! The last state stays on the device: the page is drawn at once, with or without the machine,
//! and a machine that is away is a quiet note, never an error.

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use serde_json::{Value, json};

use super::detail::{HealthDetail, HealthDetailRange, detail};
use super::maths::{HealthRange, Snapshot, day_key};
use super::metrics::{HealthMetric, METRICS};
use super::phone::{Collected, HealthSamples, collect};
use super::sample;
use super::summary::{CHAT_PREFIX, chat_message, local_context};
use super::texts::HealthPlatform;
use super::views::{HealthPage, page, updated_note};
use crate::client::{FondationClient, lock};
use crate::logic::calls::DaemonCalls;
use crate::logic::clock::LocalClock;
use crate::logic::composer::send::{NewThread, OutgoingTurn, create_thread, send_turn};
use crate::logic::drivers::job;
use crate::logic::fields::Fields;
use crate::logic::swift;
use crate::logic::threads::bulk::no_project_id;

const PATH: &str = "/api/health-data";
const TIMEOUT_MS: u64 = 20_000;
const SYNC_TIMEOUT_MS: u64 = 60_000;
const CACHE_FILE: &str = "health-snapshot.json";
/// 13 months.
const ALL_DAYS: u32 = 400;
const SYNC_DAYS: i64 = 14;
/// The page syncs when it opens after this.
const STALE_MS: i64 = 3_600_000;

#[uniffi::export(with_foreign)]
pub trait HealthObserver: Send + Sync {
    /// Read `status` and the views again.
    fn on_change(&self);
}

/// What the page shows first.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum HealthPhase {
    /// Skeletons.
    Loading,
    /// The setup: `health_sections`, `health_texts`, then `turn_on`.
    Off,
    On,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct HealthStatus {
    pub phase: HealthPhase,
    /// "Sample data".
    pub demo: bool,
    pub syncing: bool,
    /// A question is being prepared: the others are off.
    pub asking: bool,
    /// The machine is away: "Updated 10:42 AM · Syncs with your Mac when it's back". Hides
    /// `error`.
    pub updated_note: Option<String>,
    pub error: Option<String>,
    /// The page just opened and the last sync is old: `begin_sync` now.
    pub sync_due: bool,
}

#[derive(Default)]
struct State {
    snapshot: Snapshot,
    loaded: bool,
    loading: bool,
    syncing: bool,
    asking: bool,
    unreachable: bool,
    updated_at_ms: Option<i64>,
    error: Option<String>,
}

pub(super) struct Page {
    state: Mutex<State>,
    demo: bool,
    cache: PathBuf,
    observer: Option<Arc<dyn HealthObserver>>,
}

/// Why a call failed.
#[derive(Debug, PartialEq, Eq)]
pub(super) enum Failure {
    /// Not reached, or not read.
    Away,
    Refused(String),
}

async fn ask(
    c: &dyn DaemonCalls,
    method: &'static str,
    path: String,
    body: Option<Value>,
    timeout_ms: u64,
) -> Result<String, Failure> {
    let a = c
        .call(method, path, body.map(|b| b.to_string()), timeout_ms)
        .await;
    if a.ok() {
        return Ok(a.body);
    }
    if a.status == 0 {
        return Err(Failure::Away);
    }
    let o = swift::json_object(&a.body).unwrap_or_default();
    let errors = Fields(&o).texts("errors").map(|e| e.join("\n"));
    let text = errors.or_else(|| Fields(&o).text("error"));
    Err(Failure::Refused(
        text.unwrap_or_else(|| format!("HTTP {}", a.status)),
    ))
}

async fn ask_state(
    c: &dyn DaemonCalls,
    method: &'static str,
    path: &str,
    body: Option<Value>,
) -> Result<Snapshot, Failure> {
    let text = ask(c, method, format!("{PATH}{path}"), body, TIMEOUT_MS).await?;
    Snapshot::parse(&text).ok_or(Failure::Away)
}

fn read_cache(file: &Path) -> Option<(Snapshot, i64)> {
    let text = std::fs::read_to_string(file).ok()?;
    let o = swift::json_object(&text)?;
    let f = Fields(&o);
    Some((
        Snapshot::read(f.object("snapshot")?)?,
        f.int("updatedAtMs")?,
    ))
}

/// Only the user of the device may read it.
fn write_cache(file: &Path, text: &str) {
    use std::io::Write;
    let part = file.with_extension("part");
    let _ = std::fs::remove_file(&part);
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    let done = options
        .open(&part)
        .and_then(|mut f| f.write_all(text.as_bytes()))
        .and_then(|()| std::fs::rename(&part, file));
    if let Err(e) = done {
        tracing::warn!("health state not kept: {}", e.kind());
    }
}

fn now_ms() -> i64 {
    chrono::Utc::now().timestamp_millis()
}

impl Page {
    pub(super) fn new(
        folder: &Path,
        demo: Option<LocalClock>,
        observer: Option<Arc<dyn HealthObserver>>,
    ) -> Self {
        let cache = folder.join(CACHE_FILE);
        let mut state = State::default();
        if let Some(clock) = demo {
            state.snapshot = sample::snapshot(clock);
            state.loaded = true;
        } else if let Some((snapshot, at)) = read_cache(&cache) {
            state.snapshot = snapshot;
            state.updated_at_ms = Some(at);
            state.loaded = true;
        }
        Page {
            state: Mutex::new(state),
            demo: demo.is_some(),
            cache,
            observer,
        }
    }

    pub(super) fn read<T>(&self, f: impl FnOnce(&Snapshot) -> T) -> T {
        f(&lock(&self.state).snapshot)
    }

    #[cfg(test)]
    pub(super) fn is_away(&self) -> bool {
        lock(&self.state).unreachable
    }

    #[cfg(test)]
    pub(super) fn error(&self) -> Option<String> {
        lock(&self.state).error.clone()
    }

    fn change<T>(&self, f: impl FnOnce(&mut State) -> T) -> T {
        let out = f(&mut lock(&self.state));
        if let Some(o) = &self.observer {
            o.on_change();
        }
        out
    }

    /// Changes the state and keeps it on the device, as updated now.
    fn keep(&self, f: impl FnOnce(&mut State)) {
        self.change(|s| {
            f(s);
            if !self.demo {
                let now = now_ms();
                s.updated_at_ms = Some(now);
                let text = json!({"snapshot": s.snapshot.json(), "updatedAtMs": now}).to_string();
                // Under the lock: the last state is the last written.
                write_cache(&self.cache, &text);
            }
        });
    }

    fn take(&self, snapshot: Snapshot) {
        self.keep(|s| {
            s.snapshot = snapshot;
            s.loaded = true;
            s.error = None;
            s.unreachable = false;
        });
    }

    pub(super) async fn load(&self, c: &dyn DaemonCalls) {
        if self.demo {
            return;
        }
        self.change(|s| s.loading = !s.loaded);
        match ask_state(c, "GET", "", None).await {
            Ok(snapshot) => self.take(snapshot),
            Err(_) => self.change(|s| {
                s.unreachable = true;
                s.loaded = true;
                s.error = None;
            }),
        }
        self.change(|s| s.loading = false);
    }

    /// The machine learns what it missed with the next sync.
    async fn apply(
        &self,
        c: &dyn DaemonCalls,
        method: &'static str,
        path: &str,
        body: Option<Value>,
    ) {
        match ask_state(c, method, path, body).await {
            Ok(snapshot) => self.take(snapshot),
            Err(_) => self.keep(|s| s.unreachable = true),
        }
    }

    pub(super) async fn turn_on(&self, c: &dyn DaemonCalls, allowed: Vec<HealthMetric>) {
        self.change(|s| {
            // On here first: the page works on the device alone.
            s.snapshot.enabled = true;
            for m in METRICS {
                s.snapshot.category(m).allowed = allowed.contains(&m);
            }
        });
        if self.demo {
            return;
        }
        let access: serde_json::Map<_, _> = METRICS
            .into_iter()
            .map(|m| (m.wire().into(), allowed.contains(&m).into()))
            .collect();
        let body = json!({"enabled": true, "access": access});
        self.apply(c, "PUT", "/settings", Some(body)).await;
    }

    pub(super) async fn turn_off(&self, c: &dyn DaemonCalls) {
        if self.demo {
            return self.change(|s| s.snapshot.enabled = false);
        }
        let body = json!({"enabled": false});
        self.apply(c, "PUT", "/settings", Some(body)).await;
    }

    pub(super) async fn set_access(&self, c: &dyn DaemonCalls, m: HealthMetric, allowed: bool) {
        self.change(|s| s.snapshot.category(m).allowed = allowed);
        if !self.demo {
            let body = json!({"access": {m.wire(): allowed}});
            self.apply(c, "PUT", "/settings", Some(body)).await;
        }
    }

    pub(super) async fn delete_data(&self, c: &dyn DaemonCalls) {
        if self.demo {
            return self.change(|s| {
                let s = &mut s.snapshot;
                s.categories.values_mut().for_each(|c| c.days.clear());
                s.reads.clear();
                s.last_sync_ms = 0;
            });
        }
        self.apply(c, "DELETE", "/data", None).await;
    }

    pub(super) fn begin_sync(&self) -> Option<u32> {
        if self.demo {
            return None;
        }
        self.change(|s| {
            if std::mem::replace(&mut s.syncing, true) {
                return None;
            }
            Some(if s.snapshot.last_sync_ms == 0 || s.unreachable {
                ALL_DAYS
            } else {
                SYNC_DAYS as u32
            })
        })
    }

    pub(super) async fn sync(
        &self,
        c: &dyn DaemonCalls,
        device: String,
        days: Collected,
        today: i64,
    ) {
        let (first, unreachable) = {
            let s = lock(&self.state);
            (s.snapshot.last_sync_ms == 0, s.unreachable)
        };
        if first || unreachable {
            let mine = days.clone();
            // The page shows the days of the phone at once.
            self.keep(|s| {
                for (m, days) in mine {
                    s.snapshot.category(m).days = days;
                }
                s.loaded = true;
            });
        }
        let from = day_key(today - SYNC_DAYS + 1);
        let sent: serde_json::Map<String, Value> = days
            .into_iter()
            .map(|(m, days)| {
                let recent: Vec<_> = days
                    .iter()
                    .filter(|d| first || d.date >= from)
                    .map(super::maths::Day::json)
                    .collect();
                (m.wire().to_string(), recent)
            })
            .filter(|(_, days)| !days.is_empty())
            .map(|(m, days)| (m, days.into()))
            .collect();
        let body = json!({"device": device, "days": sent});
        let path = format!("{PATH}/sync");
        let done = ask(c, "POST", path, Some(body), SYNC_TIMEOUT_MS).await;
        self.change(|s| {
            s.unreachable = done.is_err();
            s.error = None;
        });
        self.load(c).await;
        self.change(|s| s.syncing = false);
    }

    pub(super) async fn context(
        &self,
        c: &dyn DaemonCalls,
        range: HealthRange,
        metric: Option<HealthMetric>,
        today: i64,
    ) -> Option<String> {
        if self.demo {
            let s = lock(&self.state);
            return Some(local_context(&s.snapshot, range, metric, today));
        }
        let mut path = format!("{PATH}/context?range={}", range.wire());
        if let Some(m) = metric {
            path += &format!("&category={}", m.wire());
        }
        match ask(c, "GET", path, None, TIMEOUT_MS).await {
            Ok(body) => {
                let o = swift::json_object(&body).unwrap_or_default();
                Some(Fields(&o).text("text").unwrap_or_default())
            }
            Err(e) => {
                let text = match e {
                    Failure::Away => "The machine did not answer.".into(),
                    Failure::Refused(text) => text,
                };
                self.change(|s| s.error = Some(text));
                None
            }
        }
    }

    pub(super) async fn start_chat(
        &self,
        c: &dyn DaemonCalls,
        q: HealthQuestion,
        today: i64,
    ) -> Option<String> {
        if self.change(|s| std::mem::replace(&mut s.asking, true)) {
            return None;
        }
        let started = async {
            let context = self.context(c, q.range, q.metric, today).await?;
            let message = chat_message(&q.prompt, &context);
            start_chat(c, format!("{CHAT_PREFIX}{}", q.title), message).await
        }
        .await;
        self.change(|s| s.asking = false);
        started
    }
}

/// A thread without a project whose first message has the summary.
async fn start_chat(c: &dyn DaemonCalls, title: String, message: String) -> Option<String> {
    let path = "/api/shell/no-project".to_string();
    let a = c.call("POST", path, Some("{}".into()), TIMEOUT_MS).await;
    let new = NewThread {
        project_id: no_project_id(a.status, a.body)?,
        title,
        provider: None,
        model: None,
        runtime_mode: None,
        interaction_mode: None,
        use_worktree: false,
        base_branch: None,
        is_side_chat: false,
        parent_thread_id: None,
        thread_id: None,
        idempotency_key: None,
    };
    let made = create_thread(c, new).await;
    if made.failure.is_some() {
        return None;
    }
    let turn = OutgoingTurn {
        thread_id: made.thread_id.clone(),
        text: message,
        ..Default::default()
    };
    send_turn(c, turn, None).await;
    Some(made.thread_id)
}

/// "Ask about this", or a suggestion (`HealthPrompt`).
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct HealthQuestion {
    /// "Sleep check-in", or the title of the category.
    pub title: String,
    pub prompt: String,
    pub range: HealthRange,
    /// None: every category agents may read.
    pub metric: Option<HealthMetric>,
}

/// One for the app: the chats, the page and the sync share it.
#[derive(uniffi::Object)]
pub struct HealthModel {
    client: Arc<FondationClient>,
    page: Arc<Page>,
    platform: HealthPlatform,
}

#[uniffi::export]
impl HealthModel {
    /// `demo`: made-up data, no call; the app asks for it with FONDATION_HEALTH_DEMO=1.
    #[uniffi::constructor]
    pub fn new(
        client: Arc<FondationClient>,
        platform: HealthPlatform,
        demo: Option<LocalClock>,
        observer: Option<Arc<dyn HealthObserver>>,
    ) -> Self {
        let folder = PathBuf::from(&client.data_dir);
        HealthModel {
            page: Arc::new(Page::new(&folder, demo, observer)),
            client,
            platform,
        }
    }

    pub fn status(&self, clock: LocalClock) -> HealthStatus {
        let s = lock(&self.page.state);
        let last = s.snapshot.last_sync_ms;
        HealthStatus {
            phase: match (s.loaded, s.snapshot.enabled) {
                (false, _) if s.loading => HealthPhase::Loading,
                (_, false) => HealthPhase::Off,
                _ => HealthPhase::On,
            },
            demo: self.page.demo,
            syncing: s.syncing,
            asking: s.asking,
            updated_note: s.unreachable.then(|| updated_note(s.updated_at_ms, clock)),
            error: s.error.clone().filter(|_| !s.unreachable),
            sync_due: !self.page.demo
                && self.platform == HealthPlatform::Android
                && s.snapshot.enabled
                && last > 0
                && clock.now_ms - last > STALE_MS,
        }
    }

    /// Home, Records and Accounts.
    pub fn page(&self, clock: LocalClock) -> HealthPage {
        self.page.read(|s| page(s, self.platform, clock))
    }

    pub fn detail(
        &self,
        metric: HealthMetric,
        range: HealthDetailRange,
        clock: LocalClock,
    ) -> HealthDetail {
        self.page.read(|s| detail(s, metric, range, clock.today()))
    }

    /// When the page opens, on "Try again" and when the machine is back.
    pub async fn load(&self) {
        let p = Arc::clone(&self.page);
        job(&self.client, |c| async move { p.load(&c).await }).await;
    }

    /// `allowed`: what agents may read. On a phone, ask for the access to the health store and
    /// sync afterwards.
    pub async fn turn_on(&self, allowed: Vec<HealthMetric>) {
        let p = Arc::clone(&self.page);
        job(
            &self.client,
            |c| async move { p.turn_on(&c, allowed).await },
        )
        .await;
    }

    pub async fn turn_off(&self) {
        let p = Arc::clone(&self.page);
        job(&self.client, |c| async move { p.turn_off(&c).await }).await;
    }

    pub async fn set_access(&self, metric: HealthMetric, allowed: bool) {
        let p = Arc::clone(&self.page);
        job(&self.client, |c| async move {
            p.set_access(&c, metric, allowed).await;
        })
        .await;
    }

    /// Ask first, with `HealthTexts::delete_title`.
    pub async fn delete_data(&self) {
        let p = Arc::clone(&self.page);
        job(&self.client, |c| async move { p.delete_data(&c).await }).await;
    }

    /// How many days to read from the health store, today included; then `sync`, or
    /// `sync_failed`. `None`: a sync runs already, or the data is made up.
    pub fn begin_sync(&self) -> Option<u32> {
        self.page.begin_sync()
    }

    /// `device`: the name of the phone. Shows its days, sends them, then loads the state again.
    pub async fn sync(&self, device: String, samples: Vec<HealthSamples>, clock: LocalClock) {
        let p = Arc::clone(&self.page);
        job(&self.client, |c| async move {
            p.sync(&c, device, collect(samples), clock.today()).await;
        })
        .await;
    }

    /// No access, or the store is not on this phone: `error` is shown.
    pub fn sync_failed(&self, error: String) {
        self.page.change(|s| {
            s.syncing = false;
            s.error = Some(error);
        });
    }

    /// Starts a chat with the summary attached: the thread to open. `None`: a question is being
    /// prepared already, or the machine refused (`HealthStatus::error`).
    pub async fn ask(&self, question: HealthQuestion, clock: LocalClock) -> Option<String> {
        let p = Arc::clone(&self.page);
        job(&self.client, |c| async move {
            p.start_chat(&c, question, clock.today()).await
        })
        .await?
    }
}
