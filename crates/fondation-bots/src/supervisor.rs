//! Bot supervisor: one turn at a time per bot, turn preparation, limits, global stop,
//! user takeover and recovery after a daemon restart.

use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::atomic::{AtomicBool, AtomicI64, AtomicU32, Ordering};
use std::sync::{Arc, OnceLock, Weak};
use std::time::Duration;

use parking_lot::Mutex;
use serde_json::{Value, json};
use tokio::sync::Notify;
use tokio::time::MissedTickBehavior;
use tokio_util::sync::CancellationToken;

use crate::approvals::Approvals;
use crate::channels::TurnReplyHook;
use crate::computer::{
    CONTROL_ACK_USER_EVENTS, CONTROL_NEVER_CAPTURE, CONTROL_RESET_BANNERS, CONTROL_SET_BANNER,
    CONTROL_SET_STOPPED, HelperClient, HelperRequest, HelperStatus,
};
use crate::error::BotsResult;
use crate::host::{BotEvent, BotHost, TurnPoll};
use crate::inbox::{InboxEntry, InboxOrigin, InboxState};
use crate::journal::{JournalEntry, purge_journal};
use crate::limits::{TurnClock, limit_report};
use crate::model::{
    AUTO_RESUME_IDLE_SECS, Bot, BotEngine, BotStatus, BotWorkspace, JOURNAL_SUMMARY_LEN,
};
use crate::paths::BotPaths;
use crate::store::BotStore;
use crate::vm::{GUEST_PERMISSION_TEXT, GUEST_READY_TIMEOUT_SECS, VmService};

/// Status reason once the helper failed three times in a row.
pub const HELPER_BLOCKED_REASON: &str = "Fondation Computer Helper is not responding";
const HELPER_FAILURES_TO_BLOCK: u32 = 3;
/// A failure streak blocks the bot only this long after its first failure: that failure
/// asked for a relaunch, and the helper app needs a moment to come up.
pub const HELPER_BLOCK_GRACE: Duration = Duration::from_secs(5);
/// While a bot is blocked because the helper stopped answering, the helper's `status` is
/// probed this often, turn or not; its first answer lifts those blocks.
pub const HELPER_PROBE_EVERY: Duration = Duration::from_secs(10);
const TAKEOVER_REASON: &str = "You took control";
const USER_PAUSE_REASON: &str = "Paused by you";
pub(crate) const ENGINE_MISSING: &str = "engine not available";
pub(crate) const ENGINE_PANICKED: &str = "engine panicked";
/// Shortest time between two identical not-started reports of a bot (`report_not_started`).
const NOT_STARTED_REPORT_EVERY_MS: i64 = 10 * 60 * 1000;
/// How often the turn guard checks the provider quota and the turn duration.
const GUARD_EVERY: Duration = Duration::from_secs(1);
/// How often an idle bot loop looks at its inbox without a `notify`.
const IDLE_WAKE: Duration = Duration::from_secs(1);
/// Longest wait of the bot loops for the startup status read (the helper's `status` timeout
/// is 10 s): a dead or hung helper delays the first turns, never blocks them.
pub const STARTUP_STATUS_WAIT: Duration = Duration::from_secs(11);

/// Longest wait for the reply hook at the end of a turn: the bot's next entry waits for it.
/// The hook only starts the reply (the send itself runs detached), so it returns at once.
pub const REPLY_HOOK_WAIT: Duration = Duration::from_secs(60);
/// Time an engine gets to return after its turn was cancelled.
const CANCEL_GRACE: Duration = Duration::from_secs(10);
const OVERHEAD_SAMPLES: usize = 512;

/// When a not-started report was posted, and the fingerprint of the bot's settings then.
type PostedReport = (i64, u64);

/// Hash of what the user sets on a bot (everything but its status and timestamps): a change
/// reopens its not-started reports (T13 m-a). `updated_at` alone would not do, since every
/// status change moves it.
fn settings_fingerprint(bot: &Bot) -> u64 {
    use std::hash::{Hash, Hasher};
    let settings = Bot {
        status: BotStatus::Idle,
        status_reason: None,
        created_at: 0,
        updated_at: 0,
        ..bot.clone()
    };
    let mut h = std::collections::hash_map::DefaultHasher::new();
    serde_json::to_string(&settings)
        .unwrap_or_default()
        .hash(&mut h);
    h.finish()
}

#[async_trait::async_trait]
pub trait TurnEngine: Send + Sync {
    async fn run_turn(&self, ctx: TurnContext) -> TurnOutcome;
}

/// Everything an engine needs to run one turn.
#[derive(Debug, Clone)]
pub struct TurnContext {
    pub bot: Bot,
    pub entry: InboxEntry,
    pub memory: String,
    pub journal_summary: Vec<JournalEntry>,
    pub screen_locked: bool,
    pub frontmost_app: Option<String>,
    pub cancel: CancellationToken,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TurnOutcome {
    Done {
        report: String,
    },
    Failed {
        error: String,
    },
    Interrupted,
    /// Name of the `BotLimits` field that stopped the turn.
    LimitReached(String),
}

impl TurnOutcome {
    fn kind(&self) -> &'static str {
        match self {
            Self::Done { .. } => "done",
            Self::Failed { .. } => "failed",
            Self::Interrupted => "interrupted",
            Self::LimitReached(_) => "limit_reached",
        }
    }
}

pub struct SupervisorConfig {
    /// Helper status polling while a turn runs (500 ms).
    pub poll_every: Duration,
    /// Journal purge period (6 h).
    pub purge_every: Duration,
    /// Guard held for the whole turn (the daemon passes its `caffeinate` guard,
    /// `turn_effects::KeepAwake`); none by default.
    pub keep_awake: Arc<dyn Fn() -> Option<Box<dyn Send>> + Send + Sync>,
    /// Called on each helper failure.
    pub relaunch_helper: Arc<dyn Fn() + Send + Sync>,
    /// Wall-clock milliseconds.
    pub now: Arc<dyn Fn() -> i64 + Send + Sync>,
}

impl Default for SupervisorConfig {
    fn default() -> Self {
        Self {
            poll_every: Duration::from_millis(500),
            purge_every: Duration::from_secs(6 * 3600),
            keep_awake: Arc::new(|| None),
            relaunch_helper: Arc::new(|| {}),
            now: Arc::new(wall_ms),
        }
    }
}

/// The turn a bot is running right now, shared with the computer tools.
pub struct ActiveTurn {
    pub bot_id: String,
    pub inbox_id: String,
    pub thread_id: String,
    pub cancel: CancellationToken,
    pub clock: TurnClock,
    pub actions: AtomicU32,
    /// Session grants ("Allow for the session" = this turn).
    pub grants: Mutex<HashSet<String>>,
    /// Set while the bot is paused: GUI tools answer `user_took_control`.
    pub paused: AtomicBool,
    /// Replaces the engine result when set (limit hit by a tool, stop, removal).
    pub forced_outcome: Mutex<Option<TurnOutcome>>,
    /// Approval cards this turn is waiting on: the user's own mouse and keyboard use to answer
    /// them is not a takeover.
    pub(crate) card_waits: AtomicU32,
    /// Newest real user event seen while a card was waiting (`i64::MIN`: none). Until a card
    /// answer acknowledges it, every call of the turn answers `user_took_control`.
    pub(crate) card_takeover_ms: AtomicI64,
    /// Origin of the entry the turn runs: a webhook turn is policed as Supervised at most.
    pub origin: InboxOrigin,
    /// The helper got the never-capture list during this turn (at its start, or again after
    /// a reconnect). Until then GUI tools answer `helper_unavailable`.
    pub never_capture_synced: AtomicBool,
    /// Bot name at turn start: the banner still gets hidden once the bot row is deleted.
    pub bot_name: String,
    /// A `running` or `paused` banner went out for this turn: its end must hide it.
    pub(crate) banner_shown: AtomicBool,
    /// Where the turn's computer requests go, control requests included: the bot's workspace
    /// at turn start (P4).
    pub workspace: BotWorkspace,
    /// A VM turn whose VM runs with its guest helper connected (`ensure_running`): the VM's
    /// status is polled from then on.
    pub(crate) vm_ready: AtomicBool,
}

impl ActiveTurn {
    pub fn new(bot_id: &str, inbox_id: &str, thread_id: &str) -> Self {
        Self {
            bot_id: bot_id.to_string(),
            inbox_id: inbox_id.to_string(),
            thread_id: thread_id.to_string(),
            cancel: CancellationToken::new(),
            clock: TurnClock::new(),
            actions: AtomicU32::new(0),
            grants: Mutex::default(),
            paused: AtomicBool::new(false),
            forced_outcome: Mutex::new(None),
            card_waits: AtomicU32::new(0),
            card_takeover_ms: AtomicI64::new(i64::MIN),
            origin: InboxOrigin::Local,
            never_capture_synced: AtomicBool::new(false),
            bot_name: String::new(),
            banner_shown: AtomicBool::new(false),
            workspace: BotWorkspace::Session,
            vm_ready: AtomicBool::new(false),
        }
    }

    /// The VM this turn works in, if any.
    pub fn vm_id(&self) -> Option<&str> {
        match &self.workspace {
            BotWorkspace::Vm { vm_id } => Some(vm_id),
            BotWorkspace::Session => None,
        }
    }

    /// Sets the outcome (the first one wins) and cancels the turn.
    fn force(&self, outcome: TurnOutcome) {
        {
            let mut f = self.forced_outcome.lock();
            if f.is_none() {
                *f = Some(outcome);
            }
        }
        self.cancel.cancel();
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PauseReason {
    User,
    Takeover,
}

#[derive(Debug, Clone, Copy)]
struct Pause {
    reason: PauseReason,
    since_ms: i64,
}

struct Worker {
    wake: Arc<Notify>,
    gone: CancellationToken,
}

/// The screen lease: the one turn, across all bots, whose GUI tools may drive the screen.
#[derive(Debug, Clone, PartialEq, Eq)]
struct ScreenLease {
    bot_id: String,
    inbox_id: String,
}

/// Frees the screen lease of one turn when dropped, so a turn that ends any way (outcome,
/// panic, future dropped) never keeps it.
struct ScreenRelease<'a> {
    sup: &'a BotSupervisor,
    bot_id: String,
    inbox_id: String,
}

impl<'a> ScreenRelease<'a> {
    fn new(sup: &'a BotSupervisor, bot_id: &str, inbox_id: &str) -> Self {
        Self {
            sup,
            bot_id: bot_id.to_string(),
            inbox_id: inbox_id.to_string(),
        }
    }
}

impl Drop for ScreenRelease<'_> {
    fn drop(&mut self) {
        self.sup
            .release_screen(&self.bot_id, Some(&self.inbox_id), "turn_end");
    }
}

/// The guest helper of the VM a bot works in (P4). A VM's status applies to that bot only:
/// its own boot id (a new one resyncs the guest's banners), takeover ack and idle clock.
#[derive(Debug, Clone, Default)]
struct VmLink {
    vm_id: String,
    /// Last status read from the VM (guest status, host stop state laid over it).
    status: HelperStatus,
    boot: Option<String>,
    /// The guest holds this daemon's banner state (`reset_banners`, then the turn's banner).
    synced: bool,
    /// `last_user_event_ms` acknowledged by the bot's last resume.
    takeover_ack: Option<i64>,
    /// The last status read of this VM succeeded. A VM whose status is unknown counts as
    /// locked (fail closed, as the session does before its first read).
    status_ok: bool,
}

enum Next {
    Run(Box<Bot>, InboxEntry),
    Idle,
    Gone,
}

pub struct BotSupervisor {
    me: Weak<BotSupervisor>,
    store: Arc<BotStore>,
    helper: Arc<dyn HelperClient>,
    host: Arc<dyn BotHost>,
    approvals: Arc<Approvals>,
    paths: BotPaths,
    engines: HashMap<&'static str, Arc<dyn TurnEngine>>,
    config: SupervisorConfig,
    started: AtomicBool,
    stopped: AtomicBool,
    status: Mutex<HelperStatus>,
    workers: Mutex<HashMap<String, Worker>>,
    // Lock order: `paused`, then `turns`, then `screen`, then `status` (read by `take_screen`),
    // then `status_gate`. `helper_failures`, `helper_blocked` and `helper_probe_ms` are leaves.
    turns: Mutex<HashMap<String, Arc<ActiveTurn>>>,
    /// Who drives the screen now (SPEC section 4.4): taken by the first GUI tool call of a
    /// turn, freed at turn end, pause, takeover, global stop and bot removal.
    screen: Mutex<Option<ScreenLease>>,
    paused: Mutex<HashMap<String, Pause>>,
    /// Serializes "read `ActiveTurn.paused`, then write the status" so a pause is never
    /// overwritten by `Working`.
    status_gate: Mutex<()>,
    /// Serializes banner updates; each one sends the state read at send time.
    banner_gate: tokio::sync::Mutex<()>,
    /// Serializes `set_stopped` to the helper; each one sends the state read at send time.
    stop_sync: tokio::sync::Mutex<()>,
    /// Serializes `never_capture` sends, so the last one carries the latest list.
    never_capture_sync: tokio::sync::Mutex<()>,
    /// Serializes `refresh_status` (status read, banner Stop, resync, list), so two resyncs
    /// never interleave and the second one sees the first's result.
    refresh_gate: tokio::sync::Mutex<()>,
    /// Cancelled once the first status read is done (its Stop applied) or failed: bot loops
    /// wait for it, up to `STARTUP_STATUS_WAIT`, before their first turn.
    startup_read: CancellationToken,
    /// The helper holds the current never-capture list. Cleared by any helper failure (it may
    /// have restarted without it); the next GUI call or status answer sends it again.
    never_capture_current: AtomicBool,
    /// The helper holds this daemon's banners and stop state. Cleared by any helper failure;
    /// the next status answer then resyncs it (`resync_helper`).
    helper_synced: AtomicBool,
    /// `bootId` of the last helper status: a new one is a new helper process.
    helper_boot: Mutex<Option<String>>,
    /// Status reason of a bot whose turn waits for the provider quota.
    quota_waits: Mutex<HashMap<String, String>>,
    /// When each `(bot, code)` not-started report was last posted, with the fingerprint of the
    /// bot's settings then (`report_not_started`).
    not_started_posted: Mutex<HashMap<(String, &'static str), PostedReport>>,
    /// `last_user_event_ms` acknowledged by the last resume: the same takeover does not
    /// pause the bots again.
    takeover_ack: Mutex<Option<i64>>,
    /// Per bot, `last_user_event_ms` up to which user events were the answer to a card.
    card_acks: Mutex<HashMap<String, i64>>,
    /// Per bot: failures in a row and the wall time (ms) of the first one.
    helper_failures: Mutex<HashMap<String, (u32, i64)>>,
    /// Bots blocked with `HELPER_BLOCKED_REASON`, and the wall time (ms) of the last probe of
    /// the helper for them. Empty set: no probe.
    helper_blocked: Mutex<HashSet<String>>,
    /// Bots blocked for a missing permission (`permission_missing`): the status probe runs
    /// while any exists and lifts each block once the helper reports the permission granted.
    permission_blocked: Mutex<HashSet<String>>,
    helper_probe_ms: Mutex<Option<i64>>,
    overheads_us: Mutex<VecDeque<u64>>,
    /// Told about every finished turn (`set_reply_hook`): sends the report back on the
    /// channel the entry came from.
    reply_hook: OnceLock<Arc<dyn TurnReplyHook>>,
    /// Bot team (`set_team`): told about a global stop.
    team: OnceLock<Arc<crate::team::TeamService>>,
    /// VM workspaces (P4): the helper's `vm_*` requests, for the turn preparation and the
    /// `/api/bots/vms` routes.
    vms: Arc<VmService>,
    /// Per VM bot, its VM's guest helper (a leaf lock).
    vm_links: Mutex<HashMap<String, VmLink>>,
}

fn engine_kind(engine: &BotEngine) -> &'static str {
    match engine {
        BotEngine::Provider { .. } => "provider",
        BotEngine::Native { .. } => "native",
    }
}

fn quota_reason(reset_at_ms: i64) -> String {
    use chrono::TimeZone;
    let at = chrono::Local
        .timestamp_millis_opt(reset_at_ms)
        .single()
        .map_or_else(|| "--:--".to_string(), |d| d.format("%H:%M").to_string());
    format!("Waiting for provider quota until {at}")
}

/// A TCC permission the helper reported missing (`permission_missing`, whose message is the
/// bot's `Blocked` reason: "accessibility permission missing", ...).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum MissingPermission {
    Accessibility,
    ScreenRecording,
    InputMonitoring,
    /// A VM bot's guest helper lacked one of the three at turn preparation
    /// ([`GUEST_PERMISSION_TEXT`]).
    Guest,
}

impl MissingPermission {
    /// True when the helper's status reports the permission granted. On the host, a helper
    /// that does not report Input Monitoring never lifts that block (the user's "Try again"
    /// still does). A VM's guest that does not report it counts as granting it (`vm`), as
    /// [`crate::vm::VmInfo::guest_permission_missing`] does.
    fn granted(self, st: &HelperStatus, vm: bool) -> bool {
        match self {
            Self::Accessibility => st.accessibility,
            Self::ScreenRecording => st.screen_recording,
            Self::InputMonitoring if vm => st.input_monitoring != Some(false),
            Self::InputMonitoring => st.input_monitoring.unwrap_or(false),
            Self::Guest => {
                st.accessibility && st.screen_recording && st.input_monitoring != Some(false)
            }
        }
    }
}

/// The permission a `Blocked` reason names, if it is a helper `permission_missing` message.
fn missing_permission(reason: &str) -> Option<MissingPermission> {
    if reason == GUEST_PERMISSION_TEXT {
        return Some(MissingPermission::Guest);
    }
    let r = reason.to_ascii_lowercase();
    if !r.contains("permission") {
        return None;
    }
    if r.contains("accessibility") {
        Some(MissingPermission::Accessibility)
    } else if r.contains("screen recording") {
        Some(MissingPermission::ScreenRecording)
    } else if r.contains("input monitoring") {
        Some(MissingPermission::InputMonitoring)
    } else {
        None
    }
}

fn wall_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX))
}

/// Marks the turn paused and stops its clock (once).
fn hold(turn: &ActiveTurn) {
    if !turn.paused.swap(true, Ordering::SeqCst) {
        turn.clock.pause();
    }
}

/// Clears the turn pause and restarts its clock (once).
fn release(turn: &ActiveTurn) {
    if turn.paused.swap(false, Ordering::SeqCst) {
        turn.clock.resume();
    }
}

/// Ends a turn from outside: outcome forced, token cancelled, pause cleared.
fn force_end(turn: &ActiveTurn, outcome: TurnOutcome) {
    turn.force(outcome);
    release(turn);
}

fn joined(r: Result<TurnOutcome, tokio::task::JoinError>, bot_id: &str) -> TurnOutcome {
    match r {
        Ok(o) => o,
        Err(e) if e.is_panic() => {
            tracing::error!(bot_id, "bot_engine_panicked");
            TurnOutcome::Failed {
                error: ENGINE_PANICKED.to_string(),
            }
        }
        Err(_) => TurnOutcome::Interrupted,
    }
}

/// The engine task; aborted if the supervisor stops waiting for it.
struct EngineTask(tokio::task::JoinHandle<TurnOutcome>);

impl Drop for EngineTask {
    fn drop(&mut self) {
        self.0.abort();
    }
}

impl BotSupervisor {
    pub fn new(
        store: Arc<BotStore>,
        helper: Arc<dyn HelperClient>,
        host: Arc<dyn BotHost>,
        approvals: Arc<Approvals>,
        paths: BotPaths,
        engines: HashMap<&'static str, Arc<dyn TurnEngine>>,
        config: SupervisorConfig,
    ) -> Arc<Self> {
        let stopped = store.stopped();
        let vms = Arc::new(VmService::new(helper.clone(), store.clone()));
        Arc::new_cyclic(|me| Self {
            me: me.clone(),
            store,
            helper,
            host,
            approvals,
            paths,
            engines,
            config,
            started: AtomicBool::new(false),
            stopped: AtomicBool::new(stopped),
            status: Mutex::default(),
            workers: Mutex::default(),
            turns: Mutex::default(),
            screen: Mutex::default(),
            paused: Mutex::default(),
            status_gate: Mutex::new(()),
            banner_gate: tokio::sync::Mutex::new(()),
            stop_sync: tokio::sync::Mutex::new(()),
            never_capture_sync: tokio::sync::Mutex::new(()),
            refresh_gate: tokio::sync::Mutex::new(()),
            startup_read: CancellationToken::new(),
            never_capture_current: AtomicBool::new(false),
            helper_synced: AtomicBool::new(false),
            helper_boot: Mutex::default(),
            quota_waits: Mutex::default(),
            not_started_posted: Mutex::default(),
            takeover_ack: Mutex::new(None),
            card_acks: Mutex::default(),
            helper_failures: Mutex::default(),
            helper_blocked: Mutex::default(),
            permission_blocked: Mutex::default(),
            helper_probe_ms: Mutex::default(),
            overheads_us: Mutex::default(),
            reply_hook: OnceLock::new(),
            team: OnceLock::new(),
            vms,
            vm_links: Mutex::default(),
        })
    }

    /// The VM service (P4), shared with the `/api/bots/vms` routes.
    pub fn vms(&self) -> Arc<VmService> {
        self.vms.clone()
    }

    /// Sets the hook called at the end of every turn whose entry reached a final state
    /// (`done`, `failed`, `interrupted`), after that state is stored. Set once: a second call
    /// is ignored.
    pub fn set_reply_hook(&self, hook: Arc<dyn TurnReplyHook>) {
        if self.reply_hook.set(hook).is_err() {
            tracing::warn!("bot_reply_hook_already_set");
        }
    }

    /// Sets the bot team: a `bot_send` wakes its recipient's loop here, and a global stop
    /// fails every pending `bot` entry and halts every open chain. Set once.
    pub fn set_team(&self, team: Arc<crate::team::TeamService>) {
        let me = self.me.clone();
        team.set_wake(Box::new(move |bot_id: &str| {
            if let Some(s) = me.upgrade() {
                s.notify(bot_id);
            }
        }));
        if self.team.set(team).is_err() {
            tracing::warn!("bot_team_already_set");
        }
    }

    /// Calls the reply hook for a finished entry, in its own task (a panic stays there) and
    /// for at most [`REPLY_HOOK_WAIT`].
    async fn call_reply_hook(&self, bot: &Bot, entry: InboxEntry, outcome: &TurnOutcome) {
        let Some(hook) = self.reply_hook.get().cloned() else {
            return;
        };
        let bot_id = bot.id.clone();
        let (bot, outcome) = (bot.clone(), outcome.clone());
        let mut task = tokio::spawn(async move { hook.on_turn_end(&bot, &entry, &outcome).await });
        match tokio::time::timeout(REPLY_HOOK_WAIT, &mut task).await {
            Ok(Ok(())) => {}
            Ok(Err(e)) => {
                tracing::warn!(bot_id = %bot_id, panicked = e.is_panic(), "bot_reply_hook_failed");
            }
            Err(_) => {
                task.abort();
                tracing::warn!(bot_id = %bot_id, "bot_reply_hook_timed_out");
            }
        }
    }

    /// Posts a finished turn's report in the team room (`TeamService::after_turn`), detached:
    /// it never delays the reply hook or the next turn. Its own task, for at most
    /// [`REPLY_HOOK_WAIT`].
    fn call_team_report(
        &self,
        team: Arc<crate::team::TeamService>,
        bot: &Bot,
        entry: InboxEntry,
        outcome: &TurnOutcome,
    ) {
        let bot_id = bot.id.clone();
        let (bot, outcome) = (bot.clone(), outcome.clone());
        tokio::spawn(async move {
            let mut task =
                tokio::spawn(async move { team.after_turn(&bot, &entry, &outcome).await });
            match tokio::time::timeout(REPLY_HOOK_WAIT, &mut task).await {
                Ok(Ok(())) => {}
                Ok(Err(e)) => {
                    tracing::warn!(bot_id = %bot_id, panicked = e.is_panic(), "bots_room_report_failed");
                }
                Err(_) => {
                    task.abort();
                    tracing::warn!(bot_id = %bot_id, "bots_room_report_timed_out");
                }
            }
        });
    }

    /// Ruling (T11): a native turn that failed before its run opened says why in the home
    /// thread (fixed text, `engine_native::not_started_report`), at most once per code and bot
    /// every [`NOT_STARTED_REPORT_EVERY_MS`]. A provider bot's failure is its thread's own.
    fn report_not_started(&self, bot: &Bot, error: &str) {
        if !matches!(bot.engine, BotEngine::Native { .. }) {
            return;
        }
        let Some((code, report)) = crate::engine_native::not_started_report(error) else {
            return;
        };
        let now = self.now_ms();
        let settings = settings_fingerprint(bot);
        {
            let mut posted = self.not_started_posted.lock();
            let key = (bot.id.clone(), code);
            if posted.get(&key).is_some_and(|(at, seen)| {
                *seen == settings && now - at < NOT_STARTED_REPORT_EVERY_MS
            }) {
                return;
            }
            posted.insert(key, (now, settings));
        }
        self.host.post_report(&bot.home_thread_id, &report);
    }

    /// Forgets the bot's not-started reports: the next failure is reported at once.
    fn forget_not_started(&self, bot_id: &str) {
        self.not_started_posted
            .lock()
            .retain(|(id, _), _| id != bot_id);
    }

    /// Wall-clock milliseconds (`SupervisorConfig::now`), the clock of the helper's
    /// `last_user_event_ms` and of the store timestamps.
    pub(crate) fn now_ms(&self) -> i64 {
        (self.config.now)()
    }

    /// Recovers interrupted turns, purges the journal, syncs the helper and starts one
    /// loop per bot plus the status poller. Calls after the first are ignored.
    pub fn start(self: &Arc<Self>) {
        if self.started.swap(true, Ordering::SeqCst) {
            return;
        }
        let now = self.now_ms();
        if let Err(e) = self.store.recover_after_restart(now) {
            tracing::warn!(error = %e, "bot_recovery_failed");
        }
        self.reset_stale_statuses();
        self.purge();
        let me = self.clone();
        tokio::spawn(async move {
            // Not synced yet: the first status answer resyncs the helper (`reset_banners`
            // drops a previous daemon's banners, then the stop state and the list). The status
            // read before that reset still carries a Stop pressed on the banner while no daemon
            // listened: `on_status` honours it.
            if let Some(st) = me.refresh_status().await {
                me.on_status(&st).await;
            }
            me.startup_read.cancel();
        });
        let me = self.clone();
        tokio::spawn(async move {
            loop {
                tokio::time::sleep(me.config.purge_every).await;
                me.purge();
            }
        });
        match self.store.list_bots() {
            Ok(bots) => {
                for b in bots {
                    self.ensure_worker(&b.id);
                }
            }
            Err(e) => tracing::warn!(error = %e, "bot_list_failed"),
        }
        let me = self.clone();
        tokio::spawn(async move { me.poll_loop().await });
        tracing::info!(stopped = self.is_stopped(), "bot_supervisor_started");
    }

    /// Wakes the bot loop (spawning it for a bot created after `start`).
    pub fn notify(&self, bot_id: &str) {
        if let Some(wake) = self.ensure_worker(bot_id) {
            wake.notify_one();
        }
    }

    pub fn active_turn(&self, bot_id: &str) -> Option<Arc<ActiveTurn>> {
        self.turns.lock().get(bot_id).cloned()
    }

    pub fn is_stopped(&self) -> bool {
        self.stopped.load(Ordering::SeqCst)
    }

    /// From the last helper status.
    pub fn screen_locked(&self) -> bool {
        self.status.lock().screen_locked
    }

    /// The screen `turn` drives is locked: the session's (last helper status), or for a VM
    /// turn its VM's (last status of that VM).
    pub fn screen_locked_for(&self, turn: &ActiveTurn) -> bool {
        match turn.vm_id() {
            Some(vm_id) => self
                .vm_links
                .lock()
                .get(&turn.bot_id)
                .is_none_or(|l| l.vm_id != vm_id || !l.status_ok || l.status.screen_locked),
            None => self.screen_locked(),
        }
    }

    /// The VM `bot_id` works in: its turn's, else the stored bot's.
    fn vm_of(&self, bot_id: &str) -> Option<String> {
        let ws = match self.active_turn(bot_id) {
            Some(t) => t.workspace.clone(),
            None => self.store.get_bot(bot_id).ok().flatten()?.workspace,
        };
        match ws {
            BotWorkspace::Vm { vm_id } => Some(vm_id),
            BotWorkspace::Session => None,
        }
    }

    /// Id of the bot whose turn holds the screen lease, if any.
    pub fn screen_holder(&self) -> Option<String> {
        self.screen.lock().as_ref().map(|l| l.bot_id.clone())
    }

    /// The screen lease for a GUI tool call of `turn`. `Err` carries the id of the other bot
    /// that holds it: the call must not run. `Ok` when the bot already holds it or took it now.
    /// A turn that cannot drive the screen anyway (over, cancelled, paused, global stop, Mac
    /// locked) gets `Ok` without taking it: the policy refuses its call.
    pub fn take_screen(&self, turn: &ActiveTurn) -> Result<(), String> {
        // A VM bot drives its VM's screen, never the user's session: no lease (P4).
        if turn.vm_id().is_some() {
            return Ok(());
        }
        let turns = self.turns.lock();
        let mut screen = self.screen.lock();
        if let Some(l) = screen.as_ref() {
            return if l.bot_id == turn.bot_id {
                Ok(())
            } else {
                Err(l.bot_id.clone())
            };
        }
        // Read under the `screen` lock: a pause, stop or turn end that frees the lease
        // after this check also frees what is taken here.
        let current = turns
            .get(&turn.bot_id)
            .is_some_and(|t| t.inbox_id == turn.inbox_id);
        if !current
            || turn.cancel.is_cancelled()
            || turn.paused.load(Ordering::SeqCst)
            || self.is_stopped()
            || self.screen_locked()
        {
            return Ok(());
        }
        *screen = Some(ScreenLease {
            bot_id: turn.bot_id.clone(),
            inbox_id: turn.inbox_id.clone(),
        });
        self.publish_holder(Some(&turn.bot_id));
        tracing::info!(bot_id = %turn.bot_id, "bot_screen_taken");
        Ok(())
    }

    /// `BotEvent::ScreenHolder`, sent under the `screen` lock so clients see the changes in
    /// the order they happened (`publish` only queues the event).
    fn publish_holder(&self, bot_id: Option<&str>) {
        self.host.publish(BotEvent::ScreenHolder {
            bot_id: bot_id.map(str::to_string),
        });
    }

    /// Frees the lease when `bot_id` holds it (and, with `inbox_id`, only for that turn).
    fn release_screen(&self, bot_id: &str, inbox_id: Option<&str>, reason: &'static str) {
        let mut screen = self.screen.lock();
        let held = screen
            .as_ref()
            .is_some_and(|l| l.bot_id == bot_id && inbox_id.is_none_or(|i| l.inbox_id == i));
        if held {
            *screen = None;
            self.publish_holder(None);
            tracing::info!(bot_id, reason, "bot_screen_released");
        }
    }

    /// Global stop: persisted, pending cards answered `Stopped`, every turn cancelled,
    /// running entries `interrupted`, bots `Stopped`. The helper is told afterwards, in a
    /// task of its own, so a helper that does not answer cannot delay the stop.
    pub async fn stop_all(&self) -> BotsResult<()> {
        let now = self.now_ms();
        // Under the `turns` lock: a turn being inserted either sees the flag or is listed.
        let turns: Vec<Arc<ActiveTurn>> = {
            let t = self.turns.lock();
            self.stopped.store(true, Ordering::SeqCst);
            t.values().cloned().collect()
        };
        // Every step runs even when a write fails; the first error is returned at the end.
        let mut result = self.store.set_stopped(true, now);
        self.approvals.stop_all();
        for t in &turns {
            force_end(t, TurnOutcome::Interrupted);
        }
        {
            let mut screen = self.screen.lock();
            if let Some(l) = screen.take() {
                self.publish_holder(None);
                tracing::info!(bot_id = %l.bot_id, reason = "stop", "bot_screen_released");
            }
        }
        // A pause the user chose outlives the stop (SPEC 4.2: it waits for the user's own
        // resume of that bot); takeover pauses end with their turns.
        let user_paused: HashSet<String> = {
            let mut p = self.paused.lock();
            p.retain(|_, pause| pause.reason == PauseReason::User);
            p.keys().cloned().collect()
        };
        match self.store.list_bots() {
            Ok(bots) => {
                for b in &bots {
                    if let Err(e) = self.store.interrupt_running(&b.id, now) {
                        tracing::warn!(bot_id = %b.id, error = %e, "bot_interrupt_failed");
                        if result.is_ok() {
                            result = Err(e);
                        }
                    }
                    // A blocked bot keeps its reason (permission, helper), a user-paused bot
                    // its pause.
                    if b.status != BotStatus::Blocked && !user_paused.contains(&b.id) {
                        self.set_status(&b.id, BotStatus::Stopped, None);
                    }
                }
            }
            Err(e) => {
                if result.is_ok() {
                    result = Err(e);
                }
            }
        }
        // Bot-to-bot chains stop with everything else (the stop-all route and the helper's
        // Stop both land here): Resume relaunches none of them.
        if let Some(team) = self.team.get()
            && let Err(e) = team.on_global_stop(now).await
        {
            tracing::warn!(error = %e, "bot_team_stop_failed");
        }
        self.host.publish(BotEvent::Stopped { stopped: true });
        if let Some(me) = self.me.upgrade() {
            tokio::spawn(async move { me.sync_helper_stopped().await });
        }
        tracing::info!(turns = turns.len(), "bots_stopped");
        result
    }

    /// Ends the global stop. Bots go back to `Idle`; interrupted entries stay interrupted.
    pub async fn resume_all(&self) -> BotsResult<()> {
        self.store.set_stopped(false, self.now_ms())?;
        self.stopped.store(false, Ordering::SeqCst);
        self.sync_helper_stopped().await;
        for b in self.store.list_bots()? {
            if b.status == BotStatus::Stopped {
                self.set_status(&b.id, BotStatus::Idle, None);
            }
        }
        self.host.publish(BotEvent::Stopped { stopped: false });
        let wakes: Vec<Arc<Notify>> = self
            .workers
            .lock()
            .values()
            .map(|w| w.wake.clone())
            .collect();
        for w in wakes {
            w.notify_one();
        }
        tracing::info!("bots_resumed");
        Ok(())
    }

    /// Pauses the bot: GUI tools of its turn answer `user_took_control` (the turn goes on
    /// for the shell) and no new entry is taken. The turn clock stops while paused.
    pub async fn pause(&self, bot_id: &str, reason: PauseReason) {
        // One lock for the check and the insert. Already paused: a user pause outranks a
        // takeover (no auto-resume, no banner Resume), and the banner loses its Resume.
        let (fresh, upgraded, turn) = {
            let mut p = self.paused.lock();
            let turn = self.turns.lock().get(bot_id).cloned();
            match p.get_mut(bot_id) {
                Some(existing) => {
                    let up = reason == PauseReason::User && existing.reason != reason;
                    if up {
                        existing.reason = reason;
                    }
                    (false, up, turn)
                }
                None => {
                    p.insert(
                        bot_id.to_string(),
                        Pause {
                            reason,
                            since_ms: self.now_ms(),
                        },
                    );
                    if let Some(t) = &turn {
                        hold(t);
                    }
                    (true, false, turn)
                }
            }
        };
        if !fresh {
            if let (true, Some(t)) = (upgraded, &turn) {
                self.sync_banner(t, false).await;
            }
            return;
        }
        let why = match reason {
            PauseReason::Takeover => "takeover",
            PauseReason::User => "pause",
        };
        self.release_screen(bot_id, None, why);
        let text = match reason {
            PauseReason::Takeover => TAKEOVER_REASON,
            PauseReason::User => USER_PAUSE_REASON,
        };
        {
            let _g = self.status_gate.lock();
            self.set_status(bot_id, BotStatus::Paused, Some(text.to_string()));
        }
        if let Some(t) = &turn {
            self.sync_banner(t, false).await;
        }
        tracing::info!(bot_id, reason = ?reason, "bot_paused");
    }

    /// Clears a pause (or a block) and the helper failure count. With a running turn the
    /// banner goes back to `running` and a quota wait keeps its reason.
    pub async fn resume(&self, bot_id: &str) {
        let turn = {
            let mut p = self.paused.lock();
            p.remove(bot_id);
            let turn = self.turns.lock().get(bot_id).cloned();
            if let Some(t) = &turn {
                release(t);
                t.card_takeover_ms.store(i64::MIN, Ordering::SeqCst);
            }
            turn
        };
        // A VM bot acknowledges its own VM's events, never the session's (P4).
        if self.vm_of(bot_id).is_some() {
            if let Some(l) = self.vm_links.lock().get_mut(bot_id) {
                l.takeover_ack = Some(l.status.last_user_event_ms.unwrap_or(0));
            }
        } else {
            *self.takeover_ack.lock() = Some(self.status.lock().last_user_event_ms.unwrap_or(0));
        }
        self.helper_failures.lock().remove(bot_id);
        // "Try again" on a blocked bot: the next helper call tells whether the block holds.
        self.helper_blocked.lock().remove(bot_id);
        self.permission_blocked.lock().remove(bot_id);
        if let Some(t) = turn {
            {
                let _g = self.status_gate.lock();
                if !t.paused.load(Ordering::SeqCst) {
                    let reason = self.quota_waits.lock().get(bot_id).cloned();
                    self.set_status(bot_id, BotStatus::Working, reason);
                }
            }
            self.sync_banner(&t, false).await;
        } else {
            let status = self.store.get_bot(bot_id).ok().flatten().map(|b| b.status);
            if matches!(status, Some(BotStatus::Paused | BotStatus::Blocked)) {
                self.set_status(bot_id, self.rest_status(), None);
            }
            self.notify(bot_id);
        }
        tracing::info!(bot_id, "bot_resumed");
    }

    /// Stops the bot loop and cancels its turn (the bot is being deleted). The helper is told
    /// to hide the bot's banner right away, in a task of its own: the turn's own `hidden`
    /// comes later, maybe after the bot row is gone.
    pub fn remove_bot(&self, bot_id: &str) {
        // `gone` is cancelled before the `turns` lock is taken: `begin_turn` checks it under
        // that lock, so a turn either sees it or is found here.
        if let Some(w) = self.workers.lock().remove(bot_id) {
            w.gone.cancel();
        }
        let turn = self.active_turn(bot_id);
        if let Some(t) = &turn {
            force_end(t, TurnOutcome::Interrupted);
        }
        self.release_screen(bot_id, None, "removed");
        self.approvals.stop_bot(bot_id);
        self.paused.lock().remove(bot_id);
        self.helper_failures.lock().remove(bot_id);
        self.helper_blocked.lock().remove(bot_id);
        self.permission_blocked.lock().remove(bot_id);
        self.card_acks.lock().remove(bot_id);
        self.vm_links.lock().remove(bot_id);
        self.forget_not_started(bot_id);
        let (name, ws) = turn.map_or_else(
            || (String::new(), BotWorkspace::Session),
            |t| (t.bot_name.clone(), t.workspace.clone()),
        );
        if let (Some(me), Ok(rt)) = (self.me.upgrade(), tokio::runtime::Handle::try_current()) {
            let id = bot_id.to_string();
            rt.spawn(async move {
                let _g = me.banner_gate.lock().await;
                me.send_hidden(&id, &name, &ws).await;
            });
        }
    }

    /// Ends the bot's running turn with `outcome` (used by tools, e.g. an action budget).
    pub fn end_turn(&self, bot_id: &str, outcome: TurnOutcome) {
        if let Some(t) = self.active_turn(bot_id) {
            force_end(&t, outcome);
        }
    }

    /// The helper did not answer: relaunch it (from the first failure on; the daemon's closure
    /// rate-limits it). Three failures in a row block the bot, once [`HELPER_BLOCK_GRACE`] has
    /// passed since the first one.
    /// Helper failures recorded for `bot_id` since its last success (each one relaunched the
    /// helper).
    #[cfg(test)]
    pub(crate) fn helper_failure_count(&self, bot_id: &str) -> u32 {
        self.helper_failures.lock().get(bot_id).map_or(0, |f| f.0)
    }

    pub fn helper_failed(&self, bot_id: &str) {
        // A relaunched or reconnected helper may not hold the list, the banners nor the stop
        // state any more.
        self.never_capture_current.store(false, Ordering::SeqCst);
        self.helper_synced.store(false, Ordering::SeqCst);
        self.vm_links_lost();
        (self.config.relaunch_helper)();
        let now = self.now_ms();
        let (n, since_ms) = {
            let mut f = self.helper_failures.lock();
            let (n, first) = f.entry(bot_id.to_string()).or_insert((0, now));
            *n = n.saturating_add(1);
            (*n, now.saturating_sub(*first))
        };
        tracing::warn!(bot_id, failures = n, since_ms, "bot_helper_failed");
        let grace_ms = i64::try_from(HELPER_BLOCK_GRACE.as_millis()).unwrap_or(i64::MAX);
        if n >= HELPER_FAILURES_TO_BLOCK && since_ms >= grace_ms {
            if self.helper_blocked.lock().insert(bot_id.to_string()) {
                // The first probe comes one period after the block.
                *self.helper_probe_ms.lock() = Some(self.now_ms());
            }
            let _g = self.status_gate.lock();
            self.set_status(
                bot_id,
                BotStatus::Blocked,
                Some(HELPER_BLOCKED_REASON.to_string()),
            );
        }
    }

    /// User events up to `at_ms` (wall clock, like `last_user_event_ms`) answered one of the
    /// bot's approval cards: they never pause it for takeover.
    pub fn ack_user_events(&self, bot_id: &str, at_ms: i64) {
        let mut acks = self.card_acks.lock();
        let ack = acks.entry(bot_id.to_string()).or_insert(at_ms);
        *ack = (*ack).max(at_ms);
    }

    /// One of the bot's approval cards was answered (allowed or refused) at `at_ms`. The
    /// clicks and keys used to answer it are not a takeover: acknowledged here, and the
    /// helper is told to clear its own takeover mark before the turn's next call. Never call
    /// it for a timeout or a stop.
    pub(crate) async fn card_answered(&self, bot_id: &str, at_ms: i64) {
        self.ack_user_events(bot_id, at_ms);
        self.control(CONTROL_ACK_USER_EVENTS, json!({})).await;
    }

    /// The user has the Mac for this turn: paused, or a real event seen during a card wait
    /// that no card answer has acknowledged yet. GUI calls answer `user_took_control`.
    pub fn user_active(&self, turn: &ActiveTurn) -> bool {
        if turn.paused.load(Ordering::SeqCst) {
            return true;
        }
        let seen = turn.card_takeover_ms.load(Ordering::SeqCst);
        seen != i64::MIN
            && self
                .card_acks
                .lock()
                .get(&turn.bot_id)
                .is_none_or(|ack| seen > *ack)
    }

    pub fn helper_ok(&self, bot_id: &str) {
        self.helper_failures.lock().remove(bot_id);
        self.recover_helper_blocked();
    }

    /// The helper answered: bots blocked because it did not go back to rest (`Working` when
    /// their turn still runs) and their inbox runs again. A block with another reason (a
    /// missing permission, a manual change) is left alone.
    fn recover_helper_blocked(&self) {
        let ids: Vec<String> = self.helper_blocked.lock().drain().collect();
        for id in ids {
            self.helper_failures.lock().remove(&id);
            // Read before `status_gate` (lock order: `turns` comes first).
            let status = if self.active_turn(&id).is_some() {
                BotStatus::Working
            } else {
                self.rest_status()
            };
            {
                let _g = self.status_gate.lock();
                let still = self.store.get_bot(&id).ok().flatten().is_some_and(|b| {
                    b.status == BotStatus::Blocked
                        && b.status_reason.as_deref() == Some(HELPER_BLOCKED_REASON)
                });
                if !still {
                    continue;
                }
                self.set_status(&id, status, None);
            }
            tracing::info!(bot_id = %id, "bot_helper_recovered");
            self.notify(&id);
        }
    }

    /// The helper's status reports granted the permission a bot is blocked for: the bot goes
    /// back to rest (`Working` when its turn still runs) and its inbox runs again. `vm_bot`
    /// None: `st` is the session's, and lifts only session bots' blocks; `Some(id)`: `st` is
    /// the status of that VM bot's VM, and lifts only its block (a guest permission block is
    /// never lifted by the session's status, N1).
    fn recover_permission_blocked(&self, st: &HelperStatus, vm_bot: Option<&str>) {
        let ids: Vec<String> = self
            .permission_blocked
            .lock()
            .iter()
            .filter(|id| vm_bot.is_none_or(|b| b == id.as_str()))
            .cloned()
            .collect();
        for id in ids {
            // Read before `status_gate` (lock order: `turns` comes first).
            let status = if self.active_turn(&id).is_some() {
                BotStatus::Working
            } else {
                self.rest_status()
            };
            {
                let _g = self.status_gate.lock();
                let bot = match self.store.get_bot(&id) {
                    Ok(Some(b)) => b,
                    Ok(None) => {
                        self.permission_blocked.lock().remove(&id);
                        continue;
                    }
                    Err(_) => continue,
                };
                if matches!(bot.workspace, BotWorkspace::Vm { .. }) != vm_bot.is_some() {
                    continue;
                }
                let perm = (bot.status == BotStatus::Blocked)
                    .then_some(bot.status_reason.as_deref())
                    .flatten()
                    .and_then(missing_permission);
                let Some(perm) = perm else {
                    // Resumed, deleted or blocked for another reason meanwhile.
                    self.permission_blocked.lock().remove(&id);
                    continue;
                };
                if !perm.granted(st, vm_bot.is_some()) {
                    continue;
                }
                self.permission_blocked.lock().remove(&id);
                self.set_status(&id, status, None);
            }
            tracing::info!(bot_id = %id, "bot_permission_recovered");
            self.notify(&id);
        }
    }

    /// True when a helper-blocked or permission-blocked bot exists and the last probe for it
    /// is `HELPER_PROBE_EVERY` old (records the probe).
    fn helper_probe_due(&self) -> bool {
        if self.helper_blocked.lock().is_empty() && self.permission_blocked.lock().is_empty() {
            return false;
        }
        let now = self.now_ms();
        let every = i64::try_from(HELPER_PROBE_EVERY.as_millis()).unwrap_or(i64::MAX);
        let mut last = self.helper_probe_ms.lock();
        if last.is_some_and(|t| now.saturating_sub(t) < every) {
            return false;
        }
        *last = Some(now);
        true
    }

    /// Writes the status and publishes `BotEvent::Updated`. A `Blocked` status whose reason is
    /// a missing permission starts the status probe that lifts it once granted.
    pub fn set_status(&self, bot_id: &str, status: BotStatus, reason: Option<String>) {
        let permission = (status == BotStatus::Blocked)
            .then_some(reason.as_deref())
            .flatten()
            .and_then(missing_permission);
        if permission.is_some() {
            if self.permission_blocked.lock().insert(bot_id.to_string()) {
                // The first probe comes one period after the block.
                *self.helper_probe_ms.lock() = Some(self.now_ms());
            }
        } else {
            self.permission_blocked.lock().remove(bot_id);
        }
        match self
            .store
            .set_status(bot_id, status, reason.as_deref(), self.now_ms())
        {
            Ok(bot) => self.host.publish(BotEvent::Updated {
                bot_id: bot.id,
                status: bot.status,
                status_reason: bot.status_reason,
            }),
            Err(e) => tracing::warn!(bot_id, error = %e, "bot_status_write_failed"),
        }
    }

    // ---- internals ----

    fn rest_status(&self) -> BotStatus {
        if self.is_stopped() {
            BotStatus::Stopped
        } else {
            BotStatus::Idle
        }
    }

    /// `Working` (with `reason`) unless the turn is paused or the bot is blocked.
    fn set_working(&self, turn: &ActiveTurn, reason: Option<String>) {
        let _g = self.status_gate.lock();
        if turn.paused.load(Ordering::SeqCst) {
            return;
        }
        let blocked = self
            .store
            .get_bot(&turn.bot_id)
            .ok()
            .flatten()
            .is_some_and(|b| b.status == BotStatus::Blocked);
        if !blocked {
            self.set_status(&turn.bot_id, BotStatus::Working, reason);
        }
    }

    /// After a restart no turn runs: `Working` and `WaitingApproval` are stale. A pause the
    /// user chose stays (SPEC 4.2), and so does a takeover pause of a bot that never resumes
    /// on its own (`auto_resume` off); any other `Paused` is stale.
    fn reset_stale_statuses(&self) {
        let Ok(bots) = self.store.list_bots() else {
            return;
        };
        let rest = self.rest_status();
        let now = self.now_ms();
        for b in bots {
            if b.status == BotStatus::Blocked {
                if b.status_reason.as_deref() == Some(HELPER_BLOCKED_REASON) {
                    self.helper_blocked.lock().insert(b.id.clone());
                }
                if b.status_reason
                    .as_deref()
                    .and_then(missing_permission)
                    .is_some()
                {
                    self.permission_blocked.lock().insert(b.id.clone());
                }
            }
            let kept_pause = match (b.status, b.status_reason.as_deref()) {
                (BotStatus::Paused, Some(USER_PAUSE_REASON)) => Some(PauseReason::User),
                (BotStatus::Paused, Some(TAKEOVER_REASON)) if !b.policy.auto_resume => {
                    Some(PauseReason::Takeover)
                }
                _ => None,
            };
            if let Some(reason) = kept_pause {
                self.paused.lock().insert(
                    b.id.clone(),
                    Pause {
                        reason,
                        since_ms: now,
                    },
                );
                continue;
            }
            let stale = match b.status {
                BotStatus::Working | BotStatus::WaitingApproval | BotStatus::Paused => true,
                BotStatus::Idle | BotStatus::Stopped => b.status != rest,
                BotStatus::Blocked => false,
            };
            if stale {
                self.set_status(&b.id, rest, None);
            }
        }
    }

    fn purge(&self) {
        let days = self.store.journal_retention_days();
        if let Err(e) = purge_journal(&self.store, days, self.now_ms()) {
            tracing::warn!(error = %e, "bot_journal_purge_failed");
        }
    }

    /// One control request for the session; true when the helper took it.
    async fn control(&self, tool: &str, args: Value) -> bool {
        self.control_in(&BotWorkspace::Session, tool, args).await
    }

    /// One control request for `workspace` (a VM's goes to its guest helper); true when the
    /// helper took it.
    async fn control_in(&self, workspace: &BotWorkspace, tool: &str, args: Value) -> bool {
        let req = HelperRequest {
            id: uuid::Uuid::new_v4().to_string(),
            token: String::new(),
            tool: tool.to_string(),
            args,
            workspace: workspace.clone(),
        };
        match self.helper.call(req).await {
            Ok(_) => true,
            Err(e) => {
                tracing::debug!(tool, code = e.code(), "bot_helper_control_failed");
                false
            }
        }
    }

    /// Sends the never-capture list, read fresh from `bots.never_capture`. True when the
    /// helper took it; false marks the list as not delivered.
    pub async fn sync_never_capture(&self) -> bool {
        let _g = self.never_capture_sync.lock().await;
        let req = HelperRequest {
            id: uuid::Uuid::new_v4().to_string(),
            token: String::new(),
            tool: CONTROL_NEVER_CAPTURE.to_string(),
            args: json!({ "bundleIds": self.store.never_capture() }),
            workspace: BotWorkspace::Session,
        };
        let ok = match self.helper.call(req).await {
            Ok(_) => true,
            Err(e) => {
                tracing::warn!(code = e.code(), "bot_never_capture_send_failed");
                false
            }
        };
        self.never_capture_current.store(ok, Ordering::SeqCst);
        ok
    }

    /// Before a GUI tool: true when the helper holds the list this turn sent (or sent again
    /// after a helper failure). Otherwise sends it now; on failure the tool must not run, so
    /// nothing is captured with a stale list.
    pub async fn never_capture_ready(&self, turn: &ActiveTurn) -> bool {
        if turn.never_capture_synced.load(Ordering::SeqCst)
            && self.never_capture_current.load(Ordering::SeqCst)
        {
            return true;
        }
        let ok = self.sync_never_capture().await;
        turn.never_capture_synced.store(ok, Ordering::SeqCst);
        ok
    }

    /// Sends the current stop state; the last call always carries the latest state. True
    /// when the helper took it.
    async fn sync_helper_stopped(&self) -> bool {
        let _g = self.stop_sync.lock().await;
        let stopped = self.is_stopped();
        self.control(CONTROL_SET_STOPPED, json!({ "stopped": stopped }))
            .await
    }

    /// Gives the helper this daemon's whole state: `reset_banners` (banners of an older daemon
    /// or helper, takeover mark, pending Resume and Stop), then `set_stopped`, then one banner
    /// per turn that runs (`running`, or `paused` with `resumable`). Sent at start, and after a
    /// helper reconnect, relaunch (`bootId`) or a stop state the helper lost. True when the
    /// helper took every request.
    async fn resync_helper(&self) -> bool {
        let _g = self.banner_gate.lock().await;
        let mut ok = self.control(CONTROL_RESET_BANNERS, json!({})).await;
        ok &= self.sync_helper_stopped().await;
        // A VM turn's banner lives in its VM's guest (`resync_vm`).
        let turns: Vec<Arc<ActiveTurn>> = self
            .turns
            .lock()
            .values()
            .filter(|t| t.vm_id().is_none())
            .cloned()
            .collect();
        for t in &turns {
            ok &= self.send_banner(t).await;
        }
        tracing::info!(ok, turns = turns.len(), "bot_helper_resynced");
        ok
    }

    /// Banner for `turn`: `hidden` when it ends, else `paused` or `running` as read at send
    /// time. Skipped once the turn is no longer the bot's active turn (it was hidden).
    async fn sync_banner(&self, turn: &Arc<ActiveTurn>, ending: bool) {
        let _g = self.banner_gate.lock().await;
        if ending {
            self.send_hidden(&turn.bot_id, &turn.bot_name, &turn.workspace)
                .await;
        } else {
            self.send_banner(turn).await;
        }
    }

    /// `paused` or `running` for `turn`, under `banner_gate`. Nothing for a turn that is no
    /// longer the bot's active turn or was cancelled (it ends and hides its banner). True when
    /// nothing had to go or the helper took it.
    async fn send_banner(&self, turn: &Arc<ActiveTurn>) -> bool {
        let current = self
            .turns
            .lock()
            .get(&turn.bot_id)
            .is_some_and(|t| Arc::ptr_eq(t, turn));
        if !current || turn.cancel.is_cancelled() {
            return true;
        }
        let mut resumable = false;
        let state = if turn.paused.load(Ordering::SeqCst) {
            // Resume on the banner lifts only the daemon's takeover pause (`on_status`).
            resumable = self
                .paused
                .lock()
                .get(&turn.bot_id)
                .is_some_and(|p| p.reason == PauseReason::Takeover);
            "paused"
        } else {
            "running"
        };
        // The name as stored now (a rename shows); the turn's own once the row is gone.
        let name = match self.store.get_bot(&turn.bot_id) {
            Ok(Some(b)) => b.name,
            _ => turn.bot_name.clone(),
        };
        // Before the send: a turn end that races it still sends `hidden` afterwards.
        turn.banner_shown.store(true, Ordering::SeqCst);
        // A VM turn's banner goes to its guest, which only arms its takeover detection with it
        // and shows no banner (P4).
        self.control_in(
            &turn.workspace,
            CONTROL_SET_BANNER,
            json!({
                "botId": turn.bot_id,
                "botName": name,
                "state": state,
                "resumable": resumable,
            }),
        )
        .await
    }

    /// `hidden` for `bot_id`, under `banner_gate`. Needs no bot row: the helper keys banners on
    /// the bot id, so a deleted bot's banner is hidden too.
    async fn send_hidden(&self, bot_id: &str, bot_name: &str, workspace: &BotWorkspace) -> bool {
        self.control_in(
            workspace,
            CONTROL_SET_BANNER,
            json!({
                "botId": bot_id,
                "botName": bot_name,
                "state": "hidden",
                "resumable": false,
            }),
        )
        .await
    }

    /// Reads the helper's status and resyncs it when needed. A Stop pressed on the banner
    /// (`stop_requested`) is honoured here, before any resync: `reset_banners` and
    /// `set_stopped` clear it on the helper, whichever path (startup, `prepare`, the poller)
    /// read it first.
    async fn refresh_status(&self) -> Option<HelperStatus> {
        let _g = self.refresh_gate.lock().await;
        match crate::computer::status(self.helper.as_ref()).await {
            Ok(s) => {
                *self.status.lock() = s.clone();
                if s.stop_requested && !self.is_stopped() {
                    tracing::info!("bots_stop_requested_by_helper");
                    if let Err(e) = self.stop_all().await {
                        tracing::warn!(error = %e, "bots_stop_failed");
                    }
                }
                // The first read is in and its Stop applied: bot loops may start turns (a
                // resync that hangs below does not hold them).
                self.startup_read.cancel();
                let rebooted = {
                    let mut boot = self.helper_boot.lock();
                    let changed = s.boot_id.is_some() && *boot != s.boot_id;
                    let seen_before = boot.is_some();
                    if changed {
                        *boot = s.boot_id.clone();
                    }
                    changed && seen_before
                };
                if rebooted {
                    // A new helper process: no banner, no stop state, maybe no list.
                    tracing::info!("bot_helper_rebooted");
                    self.helper_synced.store(false, Ordering::SeqCst);
                    self.never_capture_current.store(false, Ordering::SeqCst);
                    self.vm_links_lost();
                }
                // The helper answers again (reconnected, relaunched, or it lost the stop
                // state): give it the banners and the stop state, then the list. The status
                // read above is the one acted upon: it predates the reset.
                let lost_stop = s.stopped != self.is_stopped();
                if !self.helper_synced.load(Ordering::SeqCst) || lost_stop {
                    let synced = self.resync_helper().await;
                    self.helper_synced.store(synced, Ordering::SeqCst);
                }
                if !self.never_capture_current.load(Ordering::SeqCst) {
                    self.sync_never_capture().await;
                }
                Some(s)
            }
            Err(e) => {
                tracing::debug!(code = e.code(), "bot_helper_status_failed");
                self.never_capture_current.store(false, Ordering::SeqCst);
                self.helper_synced.store(false, Ordering::SeqCst);
                self.startup_read.cancel();
                None
            }
        }
    }

    fn ensure_worker(&self, bot_id: &str) -> Option<Arc<Notify>> {
        let mut workers = self.workers.lock();
        if let Some(w) = workers.get(bot_id) {
            return Some(w.wake.clone());
        }
        if !self.started.load(Ordering::SeqCst) {
            return None;
        }
        let me = self.me.upgrade()?;
        let wake = Arc::new(Notify::new());
        let gone = CancellationToken::new();
        workers.insert(
            bot_id.to_string(),
            Worker {
                wake: wake.clone(),
                gone: gone.clone(),
            },
        );
        let id = bot_id.to_string();
        let w = wake.clone();
        tokio::spawn(async move { me.bot_loop(id, w, gone).await });
        Some(wake)
    }

    async fn bot_loop(self: Arc<Self>, bot_id: String, wake: Arc<Notify>, gone: CancellationToken) {
        // The startup status read first: a Stop pressed on the banner while no daemon listened
        // applies before a relaunched entry starts.
        tokio::select! {
            () = gone.cancelled() => return,
            () = self.startup_read.cancelled() => {}
            () = tokio::time::sleep(STARTUP_STATUS_WAIT) => {
                tracing::warn!(bot_id = %bot_id, "bot_startup_status_wait_timed_out");
            }
        }
        loop {
            while !gone.is_cancelled() {
                match self.take_next(&bot_id) {
                    Next::Run(bot, entry) => self.run_one(*bot, entry, Some(&gone)).await,
                    Next::Idle => break,
                    Next::Gone => {
                        self.workers.lock().remove(&bot_id);
                        return;
                    }
                }
            }
            tokio::select! {
                () = gone.cancelled() => return,
                () = wake.notified() => {}
                () = tokio::time::sleep(IDLE_WAKE) => {}
            }
        }
    }

    fn take_next(&self, bot_id: &str) -> Next {
        if self.is_stopped() || self.paused.lock().contains_key(bot_id) {
            return Next::Idle;
        }
        let bot = match self.store.get_bot(bot_id) {
            Ok(Some(b)) => b,
            Ok(None) => return Next::Gone,
            Err(e) => {
                tracing::warn!(bot_id, error = %e, "bot_read_failed");
                return Next::Idle;
            }
        };
        if matches!(bot.status, BotStatus::Paused | BotStatus::Blocked) {
            return Next::Idle;
        }
        let entry = match self.store.next_pending(bot_id) {
            Ok(Some(e)) => e,
            Ok(None) => return Next::Idle,
            Err(e) => {
                tracing::warn!(bot_id, error = %e, "bot_inbox_read_failed");
                return Next::Idle;
            }
        };
        self.claim(bot, &entry)
    }

    /// Moves the read entry to `running`. The turn gets the entry as stored at that moment: a
    /// scheduled run merged into it after `next_pending` read it is part of the turn.
    fn claim(&self, bot: Bot, peeked: &InboxEntry) -> Next {
        match self.store.mark_running(&peeked.id, self.now_ms()) {
            Ok(entry) => Next::Run(Box::new(bot), entry),
            Err(e) => {
                tracing::warn!(bot_id = %bot.id, error = %e, "bot_inbox_take_failed");
                Next::Idle
            }
        }
    }

    /// Registers the turn. A pause or a global stop that landed since the take applies
    /// to it right away, and so does the removal of the bot (`gone`, checked under the
    /// `turns` lock: `remove_bot` cancels it before it looks for the turn).
    fn begin_turn(
        &self,
        bot: &Bot,
        entry: &InboxEntry,
        gone: Option<&CancellationToken>,
    ) -> Arc<ActiveTurn> {
        let turn = Arc::new(ActiveTurn {
            origin: entry.origin,
            bot_name: bot.name.clone(),
            workspace: bot.workspace.clone(),
            ..ActiveTurn::new(&bot.id, &entry.id, &bot.home_thread_id)
        });
        let ended = {
            let p = self.paused.lock();
            let mut turns = self.turns.lock();
            turns.insert(bot.id.clone(), turn.clone());
            if p.contains_key(&bot.id) {
                hold(&turn);
            }
            self.is_stopped() || gone.is_some_and(CancellationToken::is_cancelled)
        };
        if ended {
            force_end(&turn, TurnOutcome::Interrupted);
        }
        turn
    }

    /// Runs one taken entry. `gone` is the bot loop's removal token (none when a test calls it
    /// directly).
    async fn run_one(&self, bot: Bot, entry: InboxEntry, gone: Option<&CancellationToken>) {
        let taken = std::time::Instant::now();
        let turn = self.begin_turn(&bot, &entry, gone);
        let screen = ScreenRelease::new(self, &bot.id, &turn.inbox_id);
        let started = !turn.cancel.is_cancelled();
        // False until the engine is handed the turn: an entry whose engine never ran was not
        // worked on, so it goes back to `pending` rather than `interrupted`.
        let mut launched = false;
        let mut awake = None;
        let mut before_engine = Duration::ZERO;
        // The entry as the turn got it, for the reply hook and the team room (only when set).
        let mut finished_entry: Option<InboxEntry> = None;
        let outcome = if started {
            awake = (self.config.keep_awake)();
            self.set_working(&turn, None);
            if self.reply_hook.get().is_some() || self.team.get().is_some() {
                finished_entry = Some(entry.clone());
            }
            // A VM bot's VM runs and its guest answers before anything else (P4).
            let vm_failure = match &bot.workspace {
                BotWorkspace::Vm { vm_id } => self.prepare_vm(&bot, vm_id, &turn).await.err(),
                BotWorkspace::Session => None,
            };
            if let Some(outcome) = vm_failure {
                before_engine = taken.elapsed();
                // A VM that did not come up fails the entry (no retry loop on a VM that cannot
                // start); a cancel during the wait puts it back to `pending`, like any turn
                // stopped before its engine.
                launched = outcome != TurnOutcome::Interrupted;
                outcome
            } else {
                let ctx = self.prepare(&bot, entry, turn.cancel.clone()).await;
                // Fresh list before the first tool call (a failure is retried by that call).
                let synced = self.sync_never_capture().await;
                turn.never_capture_synced.store(synced, Ordering::SeqCst);
                self.sync_banner(&turn, false).await;
                let engine = self.engines.get(engine_kind(&bot.engine)).cloned();
                before_engine = taken.elapsed();
                if turn.cancel.is_cancelled() {
                    // Stopped or removed while preparing (the helper calls above can take
                    // seconds): the provider turn never starts.
                    tracing::info!(bot_id = %bot.id, "bot_turn_cancelled_before_start");
                    TurnOutcome::Interrupted
                } else {
                    tracing::info!(bot_id = %bot.id, "bot_turn_started");
                    launched = true;
                    match engine {
                        Some(engine) => self.guarded(engine, ctx, &turn, &bot).await,
                        None => TurnOutcome::Failed {
                            error: ENGINE_MISSING.to_string(),
                        },
                    }
                }
            }
        } else {
            // Forced before it started (global stop): nothing to hold, show or run.
            TurnOutcome::Interrupted
        };

        let ended = std::time::Instant::now();
        let outcome = turn.forced_outcome.lock().take().unwrap_or(outcome);
        let state = match &outcome {
            _ if !launched => InboxState::Pending,
            TurnOutcome::Done { .. } => {
                self.forget_not_started(&bot.id);
                InboxState::Done
            }
            TurnOutcome::Failed { error } => {
                self.report_not_started(&bot, error);
                InboxState::Failed
            }
            TurnOutcome::Interrupted => InboxState::Interrupted,
            TurnOutcome::LimitReached(which) => {
                self.host
                    .post_report(&bot.home_thread_id, &limit_report(which, &bot.limits));
                InboxState::Done
            }
        };
        // The entry is final (or queued again) before the turn leaves `turns`: a stop from now
        // on finds no running entry to interrupt.
        let finished_now = self.now_ms();
        let written = if launched {
            self.store.finish_inbox(&turn.inbox_id, state, finished_now)
        } else {
            self.store.requeue_unstarted(&turn.inbox_id)
        };
        let final_written = launched && written.is_ok();
        if let Err(e) = written {
            tracing::warn!(bot_id = %bot.id, error = %e, "bot_inbox_finish_failed");
        }
        {
            let mut turns = self.turns.lock();
            if turns.get(&bot.id).is_some_and(|t| Arc::ptr_eq(t, &turn)) {
                turns.remove(&bot.id);
            }
        }
        // Once the turn is out of `turns`: no call of it can take the lease again.
        drop(screen);
        self.quota_waits.lock().remove(&bot.id);
        if started || turn.banner_shown.load(Ordering::SeqCst) {
            self.sync_banner(&turn, true).await;
        }
        drop(awake);
        self.settle_status(&bot.id);
        let overhead = before_engine + ended.elapsed();
        self.record_overhead(overhead);
        tracing::debug!(
            bot_id = %bot.id,
            supervisor_overhead_ms = overhead.as_millis() as u64,
            "bot_turn_overhead"
        );
        tracing::info!(
            bot_id = %bot.id,
            outcome = outcome.kind(),
            duration_ms = turn.clock.active_elapsed().as_millis() as u64,
            "bot_turn_finished"
        );
        // Only an entry that reached a final state: one queued again gets its reply later.
        if final_written && let Some(mut entry) = finished_entry {
            entry.state = state;
            entry.finished_at = Some(finished_now);
            if let Some(team) = self.team.get().cloned() {
                self.call_team_report(team, &bot, entry.clone(), &outcome);
            }
            self.call_reply_hook(&bot, entry, &outcome).await;
        }
    }

    /// Tour de banc (`POST /api/bots/{id}/bench-turn`, servi seulement avec
    /// `FONDATION_BOTS_BENCH=1`) : un `ActiveTurn` sans moteur ni entrée d'inbox, ouvert pendant
    /// `dur` ou jusqu'à son annulation (stop global, suppression du bot). Le banc de latence
    /// passe ainsi par le vrai chemin de `/mcp/computer` (politique, bail d'écran, journal,
    /// helper). `Err` sous le stop global, en pause, ou quand le bot a déjà un tour.
    /// Absent d'une build release sans la feature `bench`, comme la route.
    #[cfg(any(debug_assertions, feature = "bench"))]
    pub fn open_bench_turn(
        &self,
        bot: &Bot,
        dur: Duration,
    ) -> Result<Arc<ActiveTurn>, &'static str> {
        let me = self.me.upgrade().ok_or("Supervisor is shutting down")?;
        let inbox_id = format!("bench_{}", uuid::Uuid::new_v4().simple());
        let turn = Arc::new(ActiveTurn {
            bot_name: bot.name.clone(),
            ..ActiveTurn::new(&bot.id, &inbox_id, &bot.home_thread_id)
        });
        {
            // Même ordre de verrous que `begin_turn` ; le stop global pose son drapeau sous
            // `turns`, donc ce tour le voit ou est annulé par lui.
            let p = self.paused.lock();
            let mut turns = self.turns.lock();
            if self.is_stopped() {
                return Err("Bots are stopped");
            }
            if p.contains_key(&bot.id) {
                return Err("Bot is paused");
            }
            if turns.contains_key(&bot.id) {
                return Err("Bot is already running a turn");
            }
            turns.insert(bot.id.clone(), turn.clone());
        }
        let t = turn.clone();
        tokio::spawn(async move { me.run_bench_turn(t, dur).await });
        Ok(turn)
    }

    /// Corps du tour de banc : comme `run_one` (keep-awake, statut, liste never-capture,
    /// bandeau, bail d'écran libéré à la fin) mais sans moteur ; le tour attend `dur`.
    #[cfg(any(debug_assertions, feature = "bench"))]
    async fn run_bench_turn(&self, turn: Arc<ActiveTurn>, dur: Duration) {
        let screen = ScreenRelease::new(self, &turn.bot_id, &turn.inbox_id);
        let awake = (self.config.keep_awake)();
        self.set_working(&turn, None);
        let synced = self.sync_never_capture().await;
        turn.never_capture_synced.store(synced, Ordering::SeqCst);
        self.sync_banner(&turn, false).await;
        tracing::info!(bot_id = %turn.bot_id, secs = dur.as_secs(), "bot_bench_turn_started");
        tokio::select! {
            () = tokio::time::sleep(dur) => {}
            () = turn.cancel.cancelled() => {}
        }
        // Les appels d'outil encore en vol voient un tour fini.
        turn.cancel.cancel();
        {
            let mut turns = self.turns.lock();
            if turns
                .get(&turn.bot_id)
                .is_some_and(|t| Arc::ptr_eq(t, &turn))
            {
                turns.remove(&turn.bot_id);
            }
        }
        drop(screen);
        self.sync_banner(&turn, true).await;
        drop(awake);
        self.settle_status(&turn.bot_id);
        tracing::info!(
            bot_id = %turn.bot_id,
            actions = turn.actions.load(Ordering::SeqCst),
            "bot_bench_turn_finished"
        );
    }

    /// Status after a turn: a block or a pause stays, otherwise `Idle` (`Stopped` under a
    /// global stop).
    fn settle_status(&self, bot_id: &str) {
        let current = match self.store.get_bot(bot_id) {
            Ok(Some(b)) => b.status,
            _ => return,
        };
        let keep = current == BotStatus::Blocked
            || (current == BotStatus::Paused && self.paused.lock().contains_key(bot_id));
        if !keep {
            self.set_status(bot_id, self.rest_status(), None);
        }
    }

    async fn prepare(
        &self,
        bot: &Bot,
        entry: InboxEntry,
        cancel: CancellationToken,
    ) -> TurnContext {
        let memory = std::fs::read_to_string(self.paths.memory(&bot.id)).unwrap_or_default();
        let journal_summary = self
            .store
            .journal_summary(&bot.id, JOURNAL_SUMMARY_LEN)
            .unwrap_or_else(|e| {
                tracing::warn!(bot_id = %bot.id, error = %e, "bot_journal_summary_failed");
                Vec::new()
            });
        self.refresh_status().await;
        // A VM turn sees its VM's screen: lock state and frontmost app come from the guest.
        let st = match &bot.workspace {
            // A VM whose status cannot be read counts as locked (fail closed).
            BotWorkspace::Vm { vm_id } => self
                .refresh_vm_status(&bot.id, vm_id)
                .await
                .unwrap_or_else(|| HelperStatus {
                    screen_locked: true,
                    ..HelperStatus::default()
                }),
            BotWorkspace::Session => self.status.lock().clone(),
        };
        TurnContext {
            bot: bot.clone(),
            entry,
            memory,
            journal_summary,
            screen_locked: st.screen_locked,
            frontmost_app: st.frontmost_app,
            cancel,
        }
    }

    /// Runs the engine in its own task under the turn guard: provider quota waits pause the
    /// clock, the turn is cancelled once its active time passes `max_turn_secs`, and after
    /// any cancellation the engine gets `CANCEL_GRACE` before it is aborted. A panicking
    /// engine gives `Failed`.
    async fn guarded(
        &self,
        engine: Arc<dyn TurnEngine>,
        ctx: TurnContext,
        turn: &ActiveTurn,
        bot: &Bot,
    ) -> TurnOutcome {
        let max = Duration::from_secs(bot.limits.max_turn_secs);
        let mut task = EngineTask(tokio::spawn(async move { engine.run_turn(ctx).await }));
        let mut tick = tokio::time::interval(GUARD_EVERY);
        tick.set_missed_tick_behavior(MissedTickBehavior::Delay);
        let mut quota = false;
        let out = loop {
            tokio::select! {
                biased;
                r = &mut task.0 => break joined(r, &bot.id),
                () = turn.cancel.cancelled() => break Self::grace(&mut task, &bot.id).await,
                _ = tick.tick() => {
                    quota = self.check_quota(turn, quota);
                    if turn.clock.active_elapsed() > max {
                        turn.force(TurnOutcome::LimitReached("max_turn_secs".into()));
                        break Self::grace(&mut task, &bot.id).await;
                    }
                }
            }
        };
        if quota {
            turn.clock.resume();
        }
        out
    }

    async fn grace(task: &mut EngineTask, bot_id: &str) -> TurnOutcome {
        match tokio::time::timeout(CANCEL_GRACE, &mut task.0).await {
            Ok(r) => joined(r, bot_id),
            Err(_) => {
                tracing::warn!(bot_id, "bot_engine_cancel_timeout");
                task.0.abort();
                TurnOutcome::Interrupted
            }
        }
    }

    /// One quota check; returns whether the turn is waiting for the provider quota.
    fn check_quota(&self, turn: &ActiveTurn, waiting: bool) -> bool {
        let poll = self
            .host
            .current_run_id(&turn.thread_id)
            .map(|run| self.host.poll_turn(&turn.thread_id, &run));
        match poll {
            Some(TurnPoll::WaitingQuota { reset_at_ms }) => {
                if !waiting {
                    turn.clock.pause();
                    // The wait can last hours: another bot may drive meanwhile. The next GUI
                    // call of this turn takes the lease again (or gets `screen_busy`).
                    self.release_screen(&turn.bot_id, Some(&turn.inbox_id), "quota_wait");
                    let reason = quota_reason(reset_at_ms);
                    self.quota_waits
                        .lock()
                        .insert(turn.bot_id.clone(), reason.clone());
                    self.set_working(turn, Some(reason));
                }
                true
            }
            _ => {
                if waiting {
                    turn.clock.resume();
                    self.quota_waits.lock().remove(&turn.bot_id);
                    self.set_working(turn, None);
                }
                false
            }
        }
    }

    async fn poll_loop(self: Arc<Self>) {
        let mut tick = tokio::time::interval(self.config.poll_every);
        tick.set_missed_tick_behavior(MissedTickBehavior::Delay);
        loop {
            tick.tick().await;
            let busy = !self.turns.lock().is_empty();
            let taken_over = self
                .paused
                .lock()
                .values()
                .any(|p| p.reason == PauseReason::Takeover);
            let probe = self.helper_probe_due();
            if !busy && !taken_over && !probe {
                continue;
            }
            if let Some(st) = self.refresh_status().await {
                self.recover_helper_blocked();
                self.recover_permission_blocked(&st, None);
                self.on_status(&st).await;
            }
            for (bot_id, vm_id) in self.vm_watch_list(probe) {
                match self.refresh_vm_status(&bot_id, &vm_id).await {
                    Some(st) => self.on_vm_status(&bot_id, &st).await,
                    // A VM stopped meanwhile: a takeover pause still ends once idle, timed
                    // from the pause.
                    None => self.auto_resume_if_idle(&bot_id, None).await,
                }
            }
        }
    }

    /// The VM bots whose VM status is read this tick: a running VM turn whose VM came up, a
    /// takeover-paused VM bot, and with `probe` a permission-blocked VM bot.
    fn vm_watch_list(&self, probe: bool) -> Vec<(String, String)> {
        let mut out: Vec<(String, String)> = self
            .turns
            .lock()
            .values()
            .filter(|t| t.vm_ready.load(Ordering::SeqCst))
            .filter_map(|t| Some((t.bot_id.clone(), t.vm_id()?.to_string())))
            .collect();
        let mut others: Vec<String> = self
            .paused
            .lock()
            .iter()
            .filter(|(_, p)| p.reason == PauseReason::Takeover)
            .map(|(id, _)| id.clone())
            .collect();
        if probe {
            others.extend(self.permission_blocked.lock().iter().cloned());
        }
        for id in others {
            if out.iter().any(|(b, _)| *b == id) {
                continue;
            }
            if let Some(vm_id) = self.vm_of(&id) {
                out.push((id, vm_id));
            }
        }
        out
    }

    /// The guest of `bot_id`'s VM did not answer a call: its banner state is resent at the
    /// next status read that succeeds. The host helper answered, so nothing else changes.
    pub(crate) fn vm_link_lost(&self, bot_id: &str) {
        if let Some(l) = self.vm_links.lock().get_mut(bot_id) {
            l.synced = false;
        }
    }

    /// Every VM's guest must get its banners again (the host helper failed or restarted).
    fn vm_links_lost(&self) {
        for l in self.vm_links.lock().values_mut() {
            l.synced = false;
        }
    }

    /// Reads the status of `bot_id`'s VM and keeps it for that bot only (P4). A new guest
    /// boot id, or a guest that never got this daemon's state, is resynced: `reset_banners`,
    /// then the bot's turn banner, both with the VM workspace.
    async fn refresh_vm_status(&self, bot_id: &str, vm_id: &str) -> Option<HelperStatus> {
        let ws = BotWorkspace::Vm {
            vm_id: vm_id.to_string(),
        };
        let s = match crate::computer::status_in(self.helper.as_ref(), &ws).await {
            Ok(s) => s,
            Err(e) => {
                tracing::debug!(bot_id, code = e.code(), "bot_vm_status_failed");
                if let Some(l) = self.vm_links.lock().get_mut(bot_id) {
                    l.synced = false;
                    l.status_ok = false;
                }
                return None;
            }
        };
        let resync = {
            let mut links = self.vm_links.lock();
            let l = links.entry(bot_id.to_string()).or_default();
            if l.vm_id != vm_id {
                *l = VmLink {
                    vm_id: vm_id.to_string(),
                    ..VmLink::default()
                };
            }
            l.status = s.clone();
            l.status_ok = true;
            if s.boot_id.is_some() && l.boot != s.boot_id {
                if l.boot.is_some() {
                    tracing::info!(bot_id, "bot_vm_guest_rebooted");
                }
                l.boot = s.boot_id.clone();
                l.synced = false;
            }
            !l.synced
        };
        if resync {
            let ok = self.resync_vm(bot_id, &ws).await;
            if let Some(l) = self.vm_links.lock().get_mut(bot_id)
                && l.vm_id == vm_id
            {
                l.synced = ok;
            }
        }
        Some(s)
    }

    /// The VM guest's banner state: `reset_banners`, then the bot's turn banner (`running` or
    /// `paused`). `set_stopped` is never relayed: the host's stop state covers the VM.
    async fn resync_vm(&self, bot_id: &str, ws: &BotWorkspace) -> bool {
        let _g = self.banner_gate.lock().await;
        let mut ok = self.control_in(ws, CONTROL_RESET_BANNERS, json!({})).await;
        let turn = self.active_turn(bot_id).filter(|t| t.workspace == *ws);
        if let Some(t) = &turn {
            ok &= self.send_banner(t).await;
        }
        tracing::info!(bot_id, ok, "bot_vm_guest_resynced");
        ok
    }

    /// A VM's status, applied to the bot that works in it only (P4): its takeover pauses that
    /// bot, its idle clock resumes it, its permissions lift that bot's permission block. A
    /// Stop pressed on the host banner (the helper lays the host's stop state over the VM
    /// status) stops everything, as from the session's status. A VM has no banner, so no
    /// Resume request.
    async fn on_vm_status(&self, bot_id: &str, st: &HelperStatus) {
        if st.stop_requested && !self.is_stopped() {
            if let Err(e) = self.stop_all().await {
                tracing::warn!(error = %e, "bots_stop_failed");
            }
            return;
        }
        self.recover_permission_blocked(st, Some(bot_id));
        if st.takeover {
            let ack = self
                .vm_links
                .lock()
                .get(bot_id)
                .and_then(|l| l.takeover_ack);
            let fresh = match (ack, st.last_user_event_ms) {
                (None, _) => true,
                (Some(a), Some(ev)) => ev > a,
                (Some(_), None) => false,
            };
            let turn = self.active_turn(bot_id).filter(|t| t.vm_id().is_some());
            if fresh && let Some(turn) = turn {
                self.takeover_turn(bot_id, &turn, st).await;
            }
        }
        self.auto_resume_if_idle(bot_id, st.last_user_event_ms)
            .await;
    }

    /// A fresh takeover seen by `turn`'s screen: the bot pauses, unless its events answered a
    /// card or it is paused already; during a card wait the turn's other calls are refused
    /// until a card answer acknowledges them.
    async fn takeover_turn(&self, id: &str, turn: &ActiveTurn, st: &HelperStatus) {
        // The wait is read before the acks: an answered card acks its events before its wait
        // ends, so a wait seen as ended always comes with its ack.
        let in_card = turn.card_waits.load(Ordering::SeqCst) > 0;
        let acked = match (self.card_acks.lock().get(id), st.last_user_event_ms) {
            (Some(a), Some(ev)) => ev <= *a,
            _ => false,
        };
        if acked || self.paused.lock().contains_key(id) {
            return;
        }
        if in_card {
            // The user may be answering the card with the Mac's mouse: no pause, but every
            // other call of the turn is refused until an answer acknowledges these events.
            let ev = st.last_user_event_ms.unwrap_or_else(|| self.now_ms());
            turn.card_takeover_ms.fetch_max(ev, Ordering::SeqCst);
        } else {
            self.pause(id, PauseReason::Takeover).await;
        }
    }

    /// Resumes `bot_id` when it is paused for a takeover, its `auto_resume` is on and no user
    /// event came for `AUTO_RESUME_IDLE_SECS` (`last_user_event_ms`, else since the pause).
    async fn auto_resume_if_idle(&self, bot_id: &str, last_user_event_ms: Option<i64>) {
        let Some(p) = self
            .paused
            .lock()
            .get(bot_id)
            .copied()
            .filter(|p| p.reason == PauseReason::Takeover)
        else {
            return;
        };
        let idle_ms = i64::try_from(AUTO_RESUME_IDLE_SECS * 1000).unwrap_or(i64::MAX);
        let last = last_user_event_ms.unwrap_or(p.since_ms);
        if self.now_ms().saturating_sub(last) < idle_ms {
            return;
        }
        let auto = self
            .store
            .get_bot(bot_id)
            .ok()
            .flatten()
            .is_some_and(|b| b.policy.auto_resume);
        if auto {
            self.resume(bot_id).await;
        }
    }

    /// Before a VM bot's turn: its VM runs (started if stopped, left on after the turn) and
    /// its guest helper is connected with its permissions, within
    /// [`GUEST_READY_TIMEOUT_SECS`]. `Err` is the turn's outcome: `vm_unavailable: <code>`, the
    /// bot `Blocked` when the guest lacks a permission; `Interrupted` when the turn is
    /// cancelled meanwhile. No banner shows on the host for a VM turn.
    async fn prepare_vm(
        &self,
        bot: &Bot,
        vm_id: &str,
        turn: &ActiveTurn,
    ) -> Result<(), TurnOutcome> {
        let timeout = Duration::from_secs(GUEST_READY_TIMEOUT_SECS);
        let ready = tokio::select! {
            biased;
            () = turn.cancel.cancelled() => return Err(TurnOutcome::Interrupted),
            r = self.vms.ensure_running(vm_id, timeout) => r,
        };
        match ready {
            Ok(_) => {
                turn.vm_ready.store(true, Ordering::SeqCst);
                Ok(())
            }
            Err(e) => {
                tracing::warn!(bot_id = %bot.id, code = e.code(), "bot_vm_unavailable");
                if e.is_guest_permission() {
                    let _g = self.status_gate.lock();
                    self.set_status(
                        &bot.id,
                        BotStatus::Blocked,
                        Some(GUEST_PERMISSION_TEXT.to_string()),
                    );
                }
                Err(TurnOutcome::Failed {
                    error: format!("vm_unavailable: {}", e.code()),
                })
            }
        }
    }

    async fn on_status(&self, st: &HelperStatus) {
        if st.stop_requested && !self.is_stopped() {
            if let Err(e) = self.stop_all().await {
                tracing::warn!(error = %e, "bots_stop_failed");
            }
            return;
        }
        if st.resume_requested {
            // The banner's Resume undoes the daemon's takeover pauses only: a bot can press it
            // too, and a pause the user chose waits for the user's own resume of that bot.
            let ids: Vec<String> = self
                .paused
                .lock()
                .iter()
                .filter(|(_, p)| p.reason == PauseReason::Takeover)
                .map(|(id, _)| id.clone())
                .collect();
            for id in ids {
                // A VM bot's pause comes from its VM, never from the session's banner.
                if self.vm_of(&id).is_none() {
                    self.resume(&id).await;
                }
            }
        }
        if st.takeover {
            let ack = *self.takeover_ack.lock();
            let fresh = match (ack, st.last_user_event_ms) {
                (None, _) => true,
                (Some(a), Some(ev)) => ev > a,
                (Some(_), None) => false,
            };
            if fresh {
                // The session's takeover never pauses a VM bot: its VM has its own (P4).
                let turns: Vec<(String, Arc<ActiveTurn>)> = self
                    .turns
                    .lock()
                    .iter()
                    .filter(|(_, t)| t.vm_id().is_none())
                    .map(|(id, t)| (id.clone(), t.clone()))
                    .collect();
                for (id, turn) in turns {
                    self.takeover_turn(&id, &turn, st).await;
                }
            }
        }
        let taken_over: Vec<String> = self
            .paused
            .lock()
            .iter()
            .filter(|(_, p)| p.reason == PauseReason::Takeover)
            .map(|(id, _)| id.clone())
            .collect();
        for id in taken_over {
            // A VM bot's idle clock is its VM's (`on_vm_status`).
            if self.vm_of(&id).is_none() {
                self.auto_resume_if_idle(&id, st.last_user_event_ms).await;
            }
        }
    }

    fn record_overhead(&self, d: Duration) {
        let mut o = self.overheads_us.lock();
        if o.len() == OVERHEAD_SAMPLES {
            o.pop_front();
        }
        o.push_back(u64::try_from(d.as_micros()).unwrap_or(u64::MAX));
    }

    #[cfg(test)]
    fn overhead_samples(&self) -> Vec<u64> {
        self.overheads_us.lock().iter().copied().collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::approvals::CardAnswer;
    use crate::computer::{HelperError, HelperResponse};
    use crate::host::{BotEvent, BotHost, HomeTurn, TurnPoll};
    use crate::inbox::{
        InboxEntry, InboxSource, InboxState, NewInboxEntry, PushOutcome, RESTART_NOTE,
    };
    use crate::journal::{JournalDecision, JournalEntry, JournalOutcome};
    /// Stands in for the daemon's keep-awake guard: kills its process when dropped.
    #[cfg(unix)]
    struct ChildGuard(std::process::Child);

    #[cfg(unix)]
    impl Drop for ChildGuard {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }
    use crate::limits::limit_report;
    use crate::model::{Bot, BotEngine, BotLimits, BotMode, BotPolicy, BotStatus, BotWorkspace};
    use crate::paths::BotPaths;
    use crate::store::BotStore;
    use crate::test_support::{FakeEngine, FakeHelper, FakeHost, FakeStep};
    use fondation_store::FondationStore;
    use serde_json::json;
    use std::collections::HashMap;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicI64, AtomicUsize, Ordering};
    use std::time::Duration;
    use tokio::sync::Notify;
    use tokio_util::sync::CancellationToken;

    const BOT: &str = "bot_a";
    const THREAD: &str = "thread_a";

    struct Rig {
        _dir: tempfile::TempDir,
        store: Arc<BotStore>,
        helper: Arc<FakeHelper>,
        host: Arc<FakeHost>,
        approvals: Arc<Approvals>,
        engine: Arc<FakeEngine>,
        paths: BotPaths,
        relaunches: Arc<AtomicUsize>,
        sup: Arc<BotSupervisor>,
    }

    fn test_bot() -> Bot {
        Bot {
            id: BOT.into(),
            name: "Scout".into(),
            avatar: "S".into(),
            persona: "p".into(),
            engine: BotEngine::Provider {
                provider_instance_id: "claude".into(),
                model: "m".into(),
            },
            mode: BotMode::Supervised,
            workspace: BotWorkspace::Session,
            policy: BotPolicy::default(),
            limits: BotLimits::default(),
            home_thread_id: THREAD.into(),
            status: BotStatus::Idle,
            status_reason: None,
            created_at: 1,
            updated_at: 1,
        }
    }

    /// Wall time advanced by the tokio clock, so paused-time tests can move it.
    fn tokio_clock() -> Arc<dyn Fn() -> i64 + Send + Sync> {
        let base = wall_ms();
        let start = tokio::time::Instant::now();
        Arc::new(move || base + i64::try_from(start.elapsed().as_millis()).unwrap())
    }

    fn base_config(relaunches: &Arc<AtomicUsize>) -> SupervisorConfig {
        let r = relaunches.clone();
        SupervisorConfig {
            now: tokio_clock(),
            keep_awake: Arc::new(|| None),
            relaunch_helper: Arc::new(move || {
                r.fetch_add(1, Ordering::SeqCst);
            }),
            ..SupervisorConfig::default()
        }
    }

    fn build(
        store: &Arc<BotStore>,
        helper: Arc<dyn HelperClient>,
        host: &Arc<FakeHost>,
        approvals: &Arc<Approvals>,
        paths: &BotPaths,
        engine: &Arc<FakeEngine>,
        config: SupervisorConfig,
    ) -> Arc<BotSupervisor> {
        let mut engines: HashMap<&'static str, Arc<dyn TurnEngine>> = HashMap::new();
        engines.insert("provider", engine.clone());
        // Native bots of these tests run on the same fake.
        engines.insert("native", engine.clone());
        let sup = BotSupervisor::new(
            store.clone(),
            helper,
            host.clone(),
            approvals.clone(),
            paths.clone(),
            engines,
            config,
        );
        engine.attach(&sup);
        sup
    }

    fn rig_with(edit: impl FnOnce(&mut Bot), cfg: impl FnOnce(&mut SupervisorConfig)) -> Rig {
        let dir = tempfile::tempdir().unwrap();
        let fs = Arc::new(FondationStore::open(dir.path()).unwrap());
        let store = Arc::new(BotStore::new(fs));
        let mut bot = test_bot();
        edit(&mut bot);
        store.create_bot(&bot).unwrap();
        let helper = Arc::new(FakeHelper::new());
        let approvals = Arc::new(Approvals::new());
        let host = Arc::new(FakeHost::new(approvals.clone()));
        let paths = BotPaths::new(dir.path().join("bots"));
        let engine = FakeEngine::new();
        let relaunches = Arc::new(AtomicUsize::new(0));
        let mut config = base_config(&relaunches);
        cfg(&mut config);
        let sup = build(
            &store,
            helper.clone(),
            &host,
            &approvals,
            &paths,
            &engine,
            config,
        );
        Rig {
            _dir: dir,
            store,
            helper,
            host,
            approvals,
            engine,
            paths,
            relaunches,
            sup,
        }
    }

    fn rig() -> Rig {
        rig_with(|_| {}, |_| {})
    }

    impl Rig {
        fn push(&self, body: &str) -> InboxEntry {
            self.store
                .push_inbox(
                    NewInboxEntry {
                        bot_id: BOT.into(),
                        source: InboxSource::App,
                        source_ref: None,
                        coalesce_key: None,
                        body: body.into(),
                        origin: crate::inbox::InboxOrigin::Local,
                    },
                    1,
                )
                .unwrap()
                .entry()
                .clone()
        }

        fn state(&self, id: &str) -> InboxState {
            self.store.get_inbox(id).unwrap().unwrap().state
        }

        fn bot(&self) -> Bot {
            self.store.get_bot(BOT).unwrap().unwrap()
        }

        fn banners(&self) -> Vec<String> {
            self.helper
                .calls_for("set_banner")
                .iter()
                .map(|r| r.args["state"].as_str().unwrap_or_default().to_string())
                .collect()
        }

        fn reasons(&self) -> Vec<String> {
            self.host
                .events
                .lock()
                .iter()
                .filter_map(|e| match e {
                    BotEvent::Updated { status_reason, .. } => status_reason.clone(),
                    _ => None,
                })
                .collect()
        }

        fn stopped_args(&self) -> Vec<bool> {
            self.helper
                .calls_for("set_stopped")
                .iter()
                .map(|r| r.args["stopped"].as_bool().unwrap())
                .collect()
        }
    }

    async fn wait_until(what: &str, mut f: impl FnMut() -> bool) {
        for _ in 0..1000 {
            if f() {
                return;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        panic!("timed out waiting for {what}");
    }

    fn gate() -> Arc<Notify> {
        Arc::new(Notify::new())
    }

    #[tokio::test]
    async fn one_turn_at_a_time_per_bot() {
        let r = rig();
        r.engine
            .script(vec![FakeStep::Sleep(Duration::from_millis(50))]);
        r.engine
            .script(vec![FakeStep::Sleep(Duration::from_millis(50))]);
        let a = r.push("a");
        let b = r.push("b");
        r.sup.start();
        r.sup.notify(BOT);
        wait_until("b done", || r.state(&b.id) == InboxState::Done).await;
        assert_eq!(r.state(&a.id), InboxState::Done);
        assert_eq!(r.engine.max_running.load(Ordering::SeqCst), 1);
        assert_eq!(r.engine.bodies(), ["a", "b"]);
        wait_until("idle", || r.bot().status == BotStatus::Idle).await;
        assert_eq!(r.banners().first().map(String::as_str), Some("running"));
        assert_eq!(r.banners().last().map(String::as_str), Some("hidden"));
        // The helper keys its banners on the bot id; the name is what it shows.
        for req in r.helper.calls_for("set_banner") {
            assert_eq!(req.args["botId"], BOT, "{}", req.args);
            assert_eq!(req.args["botName"], r.bot().name, "{}", req.args);
        }
    }

    /// The banner offers Resume only for a takeover pause: `resumable` is true for the daemon's
    /// own pause after `user_took_control`, false for a pause the user chose (the banner's
    /// Resume never lifts it) and for running banners.
    #[tokio::test]
    async fn banner_is_resumable_only_for_a_takeover_pause() {
        let r = rig();
        r.engine.script(vec![FakeStep::Gate(gate())]);
        r.push("x");
        r.sup.start();
        wait_until("running", || r.sup.active_turn(BOT).is_some()).await;
        let last = || {
            let calls = r.helper.calls_for("set_banner");
            let args = calls.last().unwrap().args.clone();
            (
                args["state"].as_str().unwrap().to_string(),
                args["resumable"].clone(),
            )
        };
        wait_until("running banner", || r.banners().contains(&"running".into())).await;
        assert_eq!(last(), ("running".into(), json!(false)));
        r.sup.pause(BOT, PauseReason::User).await;
        assert_eq!(last(), ("paused".into(), json!(false)));
        r.sup.resume(BOT).await;
        r.sup.pause(BOT, PauseReason::Takeover).await;
        assert_eq!(last(), ("paused".into(), json!(true)));
        // The user pausing a taken-over bot makes it a user pause: the button goes away.
        r.sup.pause(BOT, PauseReason::User).await;
        assert_eq!(last(), ("paused".into(), json!(false)));
    }

    #[tokio::test]
    async fn turn_context_has_memory_summary_and_screen_state() {
        let r = rig();
        r.paths.ensure(BOT).unwrap();
        std::fs::write(r.paths.memory(BOT), "note").unwrap();
        // Recent rows: the purge at start keeps them.
        let now = wall_ms();
        for i in 0..25 {
            r.store
                .append_journal(&JournalEntry {
                    id: format!("jrn_{i:02}"),
                    bot_id: BOT.into(),
                    inbox_id: "inb_old".into(),
                    tool: "screenshot".into(),
                    target: json!({}),
                    decision: JournalDecision::Auto,
                    outcome: JournalOutcome::Ok,
                    duration_ms: 1,
                    thumb_path: None,
                    created_at: now + i,
                })
                .unwrap();
        }
        r.helper
            .set_status(json!({"screenLocked": true, "frontmostApp": "com.apple.finder"}));
        let e = r.push("x");
        r.sup.start();
        wait_until("done", || r.state(&e.id) == InboxState::Done).await;
        let ctx = r.engine.contexts.lock()[0].clone();
        assert_eq!(ctx.memory, "note");
        assert_eq!(ctx.journal_summary.len(), 20);
        assert_eq!(ctx.journal_summary.last().unwrap().id, "jrn_24");
        assert!(ctx.screen_locked);
        assert_eq!(ctx.frontmost_app.as_deref(), Some("com.apple.finder"));
        assert_eq!(ctx.entry.id, e.id);
        assert_eq!(ctx.bot.id, BOT);
        assert!(r.sup.screen_locked());
    }

    #[tokio::test]
    async fn missing_memory_is_empty_and_missing_engine_fails() {
        let r = rig_with(
            |b| {
                b.engine = BotEngine::Native {
                    vendor: crate::model::NativeVendor::Xai,
                    model: "grok".into(),
                    secret_id: "s".into(),
                }
            },
            |_| {},
        );
        // This daemon has no native engine.
        let mut engines: HashMap<&'static str, Arc<dyn TurnEngine>> = HashMap::new();
        engines.insert("provider", r.engine.clone());
        let sup = BotSupervisor::new(
            r.store.clone(),
            r.helper.clone(),
            r.host.clone(),
            r.approvals.clone(),
            r.paths.clone(),
            engines,
            base_config(&r.relaunches),
        );
        r.engine.attach(&sup);
        let r = Rig { sup, ..r };
        let e = r.push("x");
        r.sup.start();
        wait_until("failed", || r.state(&e.id) == InboxState::Failed).await;
        assert!(r.engine.contexts.lock().is_empty());
        let reports = r.host.reports.lock().clone();
        assert_eq!(reports.len(), 1);
        assert!(
            reports[0]
                .1
                .starts_with("Turn not started: engine_not_available. "),
            "{reports:?}"
        );
    }

    #[tokio::test(start_paused = true)]
    async fn max_turn_secs_cancels_with_limit_report() {
        let r = rig_with(|b| b.limits.max_turn_secs = 1, |_| {});
        r.engine
            .script(vec![FakeStep::Sleep(Duration::from_secs(5))]);
        let e = r.push("x");
        r.sup.start();
        wait_until("done", || r.state(&e.id) == InboxState::Done).await;
        let reports = r.host.reports.lock().clone();
        let expected = limit_report("max_turn_secs", &r.bot().limits);
        assert_eq!(reports, [(THREAD.to_string(), expected.clone())]);
        assert!(expected.starts_with("Limit reached: turn duration"));
    }

    #[tokio::test(start_paused = true)]
    async fn card_and_quota_waits_do_not_count() {
        let r = rig_with(|b| b.limits.max_turn_secs = 1, |_| {});
        // A card wait pauses the clock from inside the engine.
        r.engine.script(vec![
            FakeStep::PauseClock,
            FakeStep::Sleep(Duration::from_secs(5)),
            FakeStep::ResumeClock,
        ]);
        let card = r.push("card");
        r.sup.start();
        wait_until("card turn done", || r.state(&card.id) == InboxState::Done).await;
        assert!(r.host.reports.lock().is_empty(), "no limit report");

        // A provider quota wait is seen by the supervisor through `poll_turn`.
        r.host
            .start_home_turn(HomeTurn {
                thread_id: THREAD.into(),
                run_id: "run_q".into(),
                text: String::new(),
                sender: None,
                system_notes: vec![],
                mode: crate::model::BotMode::Auto,
            })
            .unwrap();
        r.host.set_poll(
            THREAD,
            TurnPoll::WaitingQuota {
                reset_at_ms: 1_800_000_000_000,
            },
        );
        r.engine
            .script(vec![FakeStep::Sleep(Duration::from_secs(5))]);
        let quota = r.push("quota");
        r.sup.notify(BOT);
        wait_until("quota turn done", || r.state(&quota.id) == InboxState::Done).await;
        assert!(r.host.reports.lock().is_empty(), "no limit report");
        assert!(
            r.reasons()
                .iter()
                .any(|s| s.starts_with("Waiting for provider quota until ")),
            "{:?}",
            r.reasons()
        );
    }

    #[tokio::test]
    async fn stop_all_cancels_turns_and_persists() {
        let r = rig();
        r.engine.script(vec![FakeStep::Gate(gate())]);
        let a = r.push("a");
        let b = r.push("b");
        r.sup.start();
        wait_until("a running", || r.sup.active_turn(BOT).is_some()).await;
        let card = r.approvals.register(BOT, "t1", "botreq_1");
        r.sup.stop_all().await.unwrap();
        assert_eq!(r.state(&a.id), InboxState::Interrupted);
        assert!(r.store.stopped());
        assert!(r.sup.is_stopped());
        wait_until("helper told", || r.stopped_args().last() == Some(&true)).await;
        assert_eq!(
            card.wait(Duration::from_secs(1), &CancellationToken::new())
                .await,
            CardAnswer::Stopped
        );
        assert!(
            r.host
                .events
                .lock()
                .contains(&BotEvent::Stopped { stopped: true })
        );
        wait_until("turn gone", || r.sup.active_turn(BOT).is_none()).await;
        assert_eq!(r.bot().status, BotStatus::Stopped);
        assert_eq!(r.state(&a.id), InboxState::Interrupted);
        tokio::time::sleep(Duration::from_millis(200)).await;
        assert_eq!(r.state(&b.id), InboxState::Pending);

        // A new supervisor on the same store keeps the stop.
        let engine2 = FakeEngine::new();
        let sup2 = build(
            &r.store,
            r.helper.clone(),
            &r.host,
            &r.approvals,
            &r.paths,
            &engine2,
            base_config(&r.relaunches),
        );
        assert!(sup2.is_stopped());
        sup2.start();
        sup2.notify(BOT);
        tokio::time::sleep(Duration::from_millis(300)).await;
        assert_eq!(r.state(&b.id), InboxState::Pending);
        assert!(engine2.contexts.lock().is_empty());
        assert_eq!(r.stopped_args().last(), Some(&true));
    }

    #[tokio::test]
    async fn resume_all_restarts_processing() {
        let r = rig();
        let old = r.push("old");
        r.store.mark_running(&old.id, 2).unwrap();
        r.store
            .finish_inbox(&old.id, InboxState::Interrupted, 3)
            .unwrap();
        r.store.set_stopped(true, 4).unwrap();
        let a = r.push("a");
        let r = Rig {
            sup: build(
                &r.store,
                r.helper.clone(),
                &r.host,
                &r.approvals,
                &r.paths,
                &r.engine,
                base_config(&r.relaunches),
            ),
            ..r
        };
        r.sup.start();
        r.sup.notify(BOT);
        tokio::time::sleep(Duration::from_millis(200)).await;
        assert_eq!(r.state(&a.id), InboxState::Pending);
        r.sup.resume_all().await.unwrap();
        wait_until("a done", || r.state(&a.id) == InboxState::Done).await;
        assert!(!r.store.stopped());
        assert!(!r.sup.is_stopped());
        assert_eq!(r.stopped_args().last(), Some(&false));
        assert!(
            r.host
                .events
                .lock()
                .contains(&BotEvent::Stopped { stopped: false })
        );
        assert_eq!(r.state(&old.id), InboxState::Interrupted);
        assert_eq!(r.engine.bodies(), ["a"]);
        wait_until("idle", || r.bot().status == BotStatus::Idle).await;
    }

    #[tokio::test]
    async fn restart_recovers_running_entries() {
        let r = rig();
        let a = r.push("hello");
        r.store.mark_running(&a.id, 2).unwrap();
        r.sup.start();
        wait_until("recovered turn", || r.engine.contexts.lock().len() == 1).await;
        let ctx = r.engine.contexts.lock()[0].clone();
        assert!(ctx.entry.body.starts_with(RESTART_NOTE));
        assert!(ctx.entry.body.ends_with("hello"));
        assert_eq!(r.state(&a.id), InboxState::Interrupted);
        wait_until("done", || r.state(&ctx.entry.id) == InboxState::Done).await;
    }

    async fn takeover_rig(auto_resume: bool) -> (Rig, InboxEntry, i64) {
        let r = rig_with(|b| b.policy.auto_resume = auto_resume, |_| {});
        r.engine.script(vec![FakeStep::Gate(gate())]);
        let e = r.push("x");
        r.sup.start();
        wait_until("working", || r.bot().status == BotStatus::Working).await;
        let t = r.sup.now_ms();
        r.helper
            .set_status(json!({"takeover": true, "lastUserEventMs": t}));
        tokio::time::sleep(Duration::from_secs(1)).await;
        let bot = r.bot();
        assert_eq!(bot.status, BotStatus::Paused);
        assert_eq!(bot.status_reason.as_deref(), Some("You took control"));
        assert_eq!(r.banners().last().map(String::as_str), Some("paused"));
        assert!(
            r.sup
                .active_turn(BOT)
                .unwrap()
                .paused
                .load(Ordering::SeqCst)
        );
        (r, e, t)
    }

    #[tokio::test(start_paused = true)]
    async fn takeover_pauses_then_auto_resumes_after_120s() {
        let (r, e, t) = takeover_rig(true).await;
        let until =
            |ms: i64| Duration::from_millis(u64::try_from(t + ms - r.sup.now_ms()).unwrap());
        tokio::time::sleep(until(119_000)).await;
        assert_eq!(r.bot().status, BotStatus::Paused);
        tokio::time::sleep(until(120_600)).await;
        assert_eq!(r.bot().status, BotStatus::Working);
        assert_eq!(r.bot().status_reason, None);
        assert_eq!(r.banners().last().map(String::as_str), Some("running"));
        let turn = r.sup.active_turn(BOT).unwrap();
        assert!(!turn.paused.load(Ordering::SeqCst));
        // The same takeover does not pause again.
        tokio::time::sleep(Duration::from_secs(2)).await;
        assert_eq!(r.bot().status, BotStatus::Working);
        assert_eq!(r.state(&e.id), InboxState::Running);
    }

    #[tokio::test(start_paused = true)]
    async fn card_wait_and_acked_events_are_not_a_takeover() {
        let r = rig_with(|_| {}, |_| {});
        r.engine.script(vec![FakeStep::Gate(gate())]);
        r.push("x");
        r.sup.start();
        wait_until("working", || r.bot().status == BotStatus::Working).await;
        let turn = r.sup.active_turn(BOT).unwrap();
        // The user reaches for a pending card with the Mac's mouse.
        turn.card_waits.fetch_add(1, Ordering::SeqCst);
        let t = r.sup.now_ms();
        r.helper
            .set_status(json!({"takeover": true, "lastUserEventMs": t}));
        tokio::time::sleep(Duration::from_secs(2)).await;
        assert!(!turn.paused.load(Ordering::SeqCst));
        assert_eq!(r.bot().status, BotStatus::Working);
        // Not paused, but the other calls of the turn see the user at the controls.
        assert!(r.sup.user_active(&turn));
        // Answered: events up to now are acknowledged, then the wait ends.
        r.sup.ack_user_events(BOT, r.sup.now_ms());
        assert!(!r.sup.user_active(&turn));
        turn.card_waits.fetch_sub(1, Ordering::SeqCst);
        tokio::time::sleep(Duration::from_secs(2)).await;
        assert!(!turn.paused.load(Ordering::SeqCst));
        assert!(!r.sup.user_active(&turn));
        // A later real event is a takeover again.
        let later = r.sup.now_ms() + 1;
        r.helper
            .set_status(json!({"takeover": true, "lastUserEventMs": later}));
        tokio::time::sleep(Duration::from_secs(2)).await;
        assert!(turn.paused.load(Ordering::SeqCst));
        assert_eq!(r.bot().status, BotStatus::Paused);
        assert!(r.sup.user_active(&turn));
    }

    #[tokio::test(start_paused = true)]
    async fn unanswered_card_takeover_pauses_after_the_wait_and_resume_clears_it() {
        let r = rig_with(|b| b.policy.auto_resume = false, |_| {});
        r.engine.script(vec![FakeStep::Gate(gate())]);
        r.push("x");
        r.sup.start();
        wait_until("working", || r.bot().status == BotStatus::Working).await;
        let turn = r.sup.active_turn(BOT).unwrap();
        turn.card_waits.fetch_add(1, Ordering::SeqCst);
        let t = r.sup.now_ms();
        r.helper
            .set_status(json!({"takeover": true, "lastUserEventMs": t}));
        tokio::time::sleep(Duration::from_secs(2)).await;
        assert!(r.sup.user_active(&turn));
        // The card times out (no answer, no ack): the takeover becomes a pause.
        turn.card_waits.fetch_sub(1, Ordering::SeqCst);
        tokio::time::sleep(Duration::from_secs(2)).await;
        assert!(turn.paused.load(Ordering::SeqCst));
        r.helper.set_status(json!({}));
        r.sup.resume(BOT).await;
        assert!(!r.sup.user_active(&turn));
    }

    #[tokio::test(start_paused = true)]
    async fn auto_resume_off_stays_paused() {
        let (r, _e, _t) = takeover_rig(false).await;
        tokio::time::sleep(Duration::from_secs(300)).await;
        assert_eq!(r.bot().status, BotStatus::Paused);
        r.sup.resume(BOT).await;
        assert_eq!(r.bot().status, BotStatus::Working);
        assert_eq!(r.banners().last().map(String::as_str), Some("running"));
    }

    /// The banner's Resume only undoes the daemon's own takeover pauses. A pause the user chose
    /// (API or app) stays until the user resumes that bot: another bot's input on the banner
    /// must never undo it.
    #[tokio::test]
    async fn banner_resume_only_resumes_takeover_pauses() {
        let r = rig();
        let (_a, _b, _ga, _gb) = two_turns(&r).await;
        r.sup.pause(BOT, PauseReason::User).await;
        r.sup.pause(BOT_B, PauseReason::Takeover).await;
        let status = |id: &str| r.store.get_bot(id).unwrap().unwrap().status;
        assert_eq!(status(BOT), BotStatus::Paused);
        assert_eq!(status(BOT_B), BotStatus::Paused);
        r.helper.set_status(json!({"resumeRequested": true}));
        wait_until("takeover pause undone", || {
            status(BOT_B) == BotStatus::Working
        })
        .await;
        // Several polls later the user's pause still holds.
        tokio::time::sleep(r.sup.config.poll_every * 3).await;
        assert_eq!(status(BOT), BotStatus::Paused);
        assert!(
            r.sup
                .active_turn(BOT)
                .unwrap()
                .paused
                .load(Ordering::SeqCst)
        );
        r.sup.resume(BOT).await;
        assert_eq!(status(BOT), BotStatus::Working);
    }

    #[tokio::test]
    async fn stop_requested_from_banner_stops_all() {
        let r = rig();
        r.engine.script(vec![FakeStep::Gate(gate())]);
        let e = r.push("x");
        r.sup.start();
        wait_until("running", || r.sup.active_turn(BOT).is_some()).await;
        r.helper.set_status(json!({"stopRequested": true}));
        wait_until("stopped", || r.store.stopped()).await;
        wait_until("interrupted", || r.state(&e.id) == InboxState::Interrupted).await;
        wait_until("bot stopped", || {
            r.bot().status == BotStatus::Stopped && r.sup.active_turn(BOT).is_none()
        })
        .await;
    }

    #[cfg(unix)]
    fn alive(pid: u32) -> bool {
        std::process::Command::new("/bin/kill")
            .args(["-0", &pid.to_string()])
            .stderr(std::process::Stdio::null())
            .status()
            .map(|s| s.success())
            .unwrap_or(false)
    }

    // Unix only: the keep-awake stand-in is /bin/sleep.
    #[cfg(unix)]
    #[tokio::test]
    async fn turn_holds_keep_awake_for_its_duration() {
        let pids = Arc::new(parking_lot::Mutex::new(Vec::<u32>::new()));
        let p = pids.clone();
        let r = rig_with(
            |_| {},
            move |c| {
                c.keep_awake = Arc::new(move || {
                    let child = std::process::Command::new("/bin/sleep")
                        .arg("60")
                        .spawn()
                        .ok()?;
                    p.lock().push(child.id());
                    Some(Box::new(ChildGuard(child)) as Box<dyn Send>)
                })
            },
        );
        let g = gate();
        r.engine.script(vec![FakeStep::Gate(g.clone())]);
        let e = r.push("x");
        r.sup.start();
        wait_until("turn running", || r.engine.contexts.lock().len() == 1).await;
        let pid = pids.lock()[0];
        assert!(alive(pid));
        g.notify_one();
        wait_until("done", || r.state(&e.id) == InboxState::Done).await;
        wait_until("released", || !alive(pid)).await;
        assert_eq!(pids.lock().len(), 1);
    }

    /// Every failure asks for a relaunch (the daemon's closure rate-limits it), the first one
    /// included. Three failures in a row block the bot, but never before the grace that lets a
    /// relaunched helper come up.
    #[tokio::test(start_paused = true)]
    async fn helper_failures_block_only_after_a_relaunch_and_a_grace() {
        let r = rig();
        r.sup.helper_failed(BOT);
        assert_eq!(r.relaunches.load(Ordering::SeqCst), 1);
        r.sup.helper_failed(BOT);
        r.sup.helper_failed(BOT);
        r.sup.helper_failed(BOT);
        assert_ne!(r.bot().status, BotStatus::Blocked);
        tokio::time::sleep(HELPER_BLOCK_GRACE - Duration::from_millis(100)).await;
        r.sup.helper_failed(BOT);
        assert_ne!(r.bot().status, BotStatus::Blocked);
        tokio::time::sleep(Duration::from_millis(100)).await;
        r.sup.helper_failed(BOT);
        assert_eq!(r.bot().status, BotStatus::Blocked);
        // A success starts a new streak, with its own grace.
        r.sup.resume(BOT).await;
        r.sup.helper_ok(BOT);
        for _ in 0..3 {
            r.sup.helper_failed(BOT);
        }
        assert_ne!(r.bot().status, BotStatus::Blocked);
    }

    /// A bot blocked because the helper stopped answering comes back by itself: while such a
    /// bot exists, the daemon probes `status` every `HELPER_PROBE_EVERY`, even with no turn,
    /// and the first answer returns the bot to rest (with `bot.updated`) and runs its inbox.
    /// No blocked bot, no probe.
    #[tokio::test(start_paused = true)]
    async fn helper_blocked_bot_recovers_when_the_helper_answers() {
        let r = rig();
        let status_calls = || r.helper.calls_for(crate::computer::CONTROL_STATUS).len();
        r.sup.start();
        tokio::time::sleep(HELPER_PROBE_EVERY * 3).await;
        assert_eq!(
            status_calls(),
            1,
            "start reads it once; nothing blocked, nothing probed"
        );
        // Helper down: the bot is blocked.
        for _ in 0..3 {
            r.sup.helper_failed(BOT);
        }
        tokio::time::sleep(HELPER_BLOCK_GRACE).await;
        r.sup.helper_failed(BOT);
        assert_eq!(r.bot().status, BotStatus::Blocked);
        let e = r.push("x");
        r.sup.notify(BOT);
        let down = || Err(HelperError::HelperUnavailable("gone".into()));
        r.helper.push_reply(crate::computer::CONTROL_STATUS, down());
        let before = status_calls();
        tokio::time::sleep(HELPER_PROBE_EVERY + Duration::from_secs(1)).await;
        assert_eq!(status_calls(), before + 1, "one probe per period");
        assert_eq!(r.bot().status, BotStatus::Blocked, "helper still down");
        assert_eq!(r.state(&e.id), InboxState::Pending);
        // Helper back: the next probe unblocks the bot and its entry runs.
        tokio::time::sleep(HELPER_PROBE_EVERY).await;
        wait_until("entry ran", || r.state(&e.id) == InboxState::Done).await;
        wait_until("idle", || r.bot().status == BotStatus::Idle).await;
        assert!(r.host.events.lock().iter().any(|ev| matches!(
            ev,
            BotEvent::Updated { bot_id, status: BotStatus::Idle, status_reason: None }
                if bot_id == BOT
        )));
        // Nothing blocked any more: the probes stop.
        let after = status_calls();
        tokio::time::sleep(HELPER_PROBE_EVERY * 3).await;
        assert_eq!(status_calls(), after);
    }

    /// A turn start sends the list read fresh from the store; after a helper failure (it may
    /// have been relaunched), the next status answer sends it again.
    #[tokio::test]
    async fn never_capture_goes_at_turn_start_and_after_a_reconnect() {
        let r = rig();
        let lists = || {
            r.helper
                .calls_for(crate::computer::CONTROL_NEVER_CAPTURE)
                .iter()
                .map(|c| c.args["bundleIds"].clone())
                .collect::<Vec<_>>()
        };
        r.store
            .fondation()
            .put_kv(crate::store::KV_NEVER_CAPTURE, &json!(["com.example.a"]), 1)
            .unwrap();
        r.engine.script(vec![FakeStep::Gate(gate())]);
        r.push("x");
        r.sup.start();
        wait_until("running", || r.sup.active_turn(BOT).is_some()).await;
        wait_until("list at turn start", || {
            lists().contains(&json!(["com.example.a"]))
        })
        .await;
        let turn = r.sup.active_turn(BOT).unwrap();
        assert!(turn.never_capture_synced.load(Ordering::SeqCst));
        let before = lists().len();
        r.sup.helper_failed(BOT);
        wait_until("resent after reconnect", || lists().len() > before).await;
        assert_eq!(lists().last().unwrap(), &json!(["com.example.a"]));
    }

    #[tokio::test(start_paused = true)]
    async fn three_helper_failures_block_bot() {
        let r = rig();
        r.sup.helper_failed(BOT);
        r.sup.helper_failed(BOT);
        r.sup.helper_ok(BOT);
        r.sup.helper_failed(BOT);
        r.sup.helper_failed(BOT);
        assert_ne!(r.bot().status, BotStatus::Blocked);
        tokio::time::sleep(HELPER_BLOCK_GRACE).await;
        r.sup.helper_failed(BOT);
        assert_eq!(r.relaunches.load(Ordering::SeqCst), 5);
        let bot = r.bot();
        assert_eq!(bot.status, BotStatus::Blocked);
        assert_eq!(
            bot.status_reason.as_deref(),
            Some("Fondation Computer Helper is not responding")
        );
        let e = r.push("x");
        r.sup.start();
        r.sup.notify(BOT);
        tokio::time::sleep(Duration::from_millis(200)).await;
        assert_eq!(r.state(&e.id), InboxState::Pending);
    }

    #[tokio::test]
    async fn end_turn_forces_outcome() {
        let r = rig();
        r.engine.script(vec![FakeStep::Gate(gate())]);
        let e = r.push("x");
        r.sup.start();
        wait_until("running", || r.sup.active_turn(BOT).is_some()).await;
        r.sup.end_turn(
            BOT,
            TurnOutcome::LimitReached("max_actions_per_turn".into()),
        );
        wait_until("done", || r.state(&e.id) == InboxState::Done).await;
        assert_eq!(
            r.host.reports.lock()[0].1,
            limit_report("max_actions_per_turn", &r.bot().limits)
        );
    }

    fn native(bot: &mut Bot) {
        bot.engine = BotEngine::Native {
            vendor: crate::NativeVendor::Anthropic,
            model: "claude-opus-5-5".into(),
            secret_id: "BOT_ANTHROPIC_API_KEY".into(),
        };
    }

    fn failed(error: &str) -> Vec<FakeStep> {
        vec![FakeStep::Outcome(TurnOutcome::Failed {
            error: error.into(),
        })]
    }

    /// Ruling (T11): a native turn that fails before its run opens says why in the home
    /// thread, at most once per code and bot every 10 minutes (T12 m5); the entry fails each
    /// time. A failure the thread already shows posts nothing.
    #[tokio::test]
    async fn failure_before_the_run_is_reported_once_per_window() {
        let skew = Arc::new(std::sync::atomic::AtomicI64::new(0));
        let s = skew.clone();
        let r = rig_with(native, move |c| {
            c.now =
                Arc::new(move || chrono::Utc::now().timestamp_millis() + s.load(Ordering::SeqCst));
        });
        let missing = "missing_api_key: add the Anthropic API key in the bot settings";
        r.engine.script(failed(missing));
        r.engine.script(failed(missing));
        r.engine.script(failed("provider_failed"));
        r.engine.script(vec![FakeStep::Panic]);
        let entries: Vec<_> = (0..4).map(|n| r.push(&format!("e{n}"))).collect();
        r.sup.start();
        for e in &entries {
            wait_until("failed", || r.state(&e.id) == InboxState::Failed).await;
        }
        let texts = |r: &Rig| -> Vec<String> {
            r.host
                .reports
                .lock()
                .iter()
                .map(|(_, t)| t.clone())
                .collect()
        };
        assert_eq!(
            texts(&r),
            [
                "Turn not started: missing_api_key. Add the vendor's API key in the bot settings.",
                "Turn stopped: engine_panicked. The engine stopped on an internal error; try again, and see the daemon log if it repeats.",
            ]
        );
        assert!(
            r.host
                .reports
                .lock()
                .iter()
                .all(|(t, _)| *t == r.bot().home_thread_id)
        );

        // Past the window, the same failure is reported again.
        skew.store(11 * 60 * 1000, Ordering::SeqCst);
        r.engine.script(failed(missing));
        let late = r.push("late");
        r.sup.notify(BOT);
        wait_until("failed", || r.state(&late.id) == InboxState::Failed).await;
        assert_eq!(texts(&r).len(), 3);
    }

    /// T13 m-a: inside the window, a change to the bot's settings or a turn that ends well
    /// reopens the report; a status change alone does not. T13 m-b: removing the bot forgets
    /// its entries.
    #[tokio::test]
    async fn settings_change_or_success_reopens_the_report() {
        let r = rig_with(native, |_| {});
        let missing = "missing_api_key: add the Anthropic API key in the bot settings";
        let run = |r: &Rig, steps: Vec<FakeStep>, name: &str| {
            r.engine.script(steps);
            let e = r.push(name);
            r.sup.notify(BOT);
            e
        };
        let reports = |r: &Rig| r.host.reports.lock().len();
        r.sup.start();
        let e = run(&r, failed(missing), "a");
        wait_until("a", || r.state(&e.id) == InboxState::Failed).await;
        assert_eq!(reports(&r), 1);
        // A status change is not a settings change: still deduped.
        r.store
            .set_status(BOT, BotStatus::Idle, Some("x"), r.sup.now_ms() + 5)
            .unwrap();
        let e = run(&r, failed(missing), "b");
        wait_until("b", || r.state(&e.id) == InboxState::Failed).await;
        assert_eq!(reports(&r), 1);
        // The user changes the bot (its key name here): the same failure is reported again.
        let mut bot = r.bot();
        if let BotEngine::Native { secret_id, .. } = &mut bot.engine {
            *secret_id = "BOT_ANTHROPIC_API_KEY_2".into();
        }
        r.store.update_bot(&bot).unwrap();
        let e = run(&r, failed(missing), "c");
        wait_until("c", || r.state(&e.id) == InboxState::Failed).await;
        assert_eq!(reports(&r), 2);
        // A turn that ends well clears the bot's entries.
        let e = run(&r, vec![], "d");
        wait_until("d", || r.state(&e.id) == InboxState::Done).await;
        let e = run(&r, failed(missing), "e");
        wait_until("e", || r.state(&e.id) == InboxState::Failed).await;
        assert_eq!(reports(&r), 3);
        assert!(!r.sup.not_started_posted.lock().is_empty());
        r.sup.remove_bot(BOT);
        assert!(r.sup.not_started_posted.lock().is_empty());
    }

    /// T12 m2: the report is the native engine's; a provider bot's failure is its thread's.
    #[tokio::test]
    async fn provider_failure_is_never_reported() {
        let r = rig();
        r.engine.script(failed(
            "missing_api_key: add the Anthropic API key in the bot settings",
        ));
        let e = r.push("x");
        r.sup.start();
        wait_until("failed", || r.state(&e.id) == InboxState::Failed).await;
        assert!(r.host.reports.lock().is_empty());
    }

    #[tokio::test]
    async fn remove_bot_cancels_its_turn() {
        let r = rig();
        r.engine.script(vec![FakeStep::Gate(gate())]);
        let e = r.push("x");
        r.sup.start();
        wait_until("running", || r.sup.active_turn(BOT).is_some()).await;
        r.sup.remove_bot(BOT);
        wait_until("interrupted", || r.state(&e.id) == InboxState::Interrupted).await;
        wait_until("turn gone", || r.sup.active_turn(BOT).is_none()).await;
    }

    /// Wraps the fake helper: some tools never answer, one matching call can be held.
    struct HookHelper {
        inner: Arc<FakeHelper>,
        hang: parking_lot::Mutex<Vec<String>>,
        hold: parking_lot::Mutex<Option<Hold>>,
    }

    struct Hold {
        matches: Box<dyn Fn(&HelperRequest) -> bool + Send + Sync>,
        entered: Arc<Notify>,
        release: Arc<Notify>,
    }

    impl HookHelper {
        fn hang(&self, tool: &str) {
            self.hang.lock().push(tool.to_string());
        }

        /// Holds the first matching call until `release`; returns (entered, release).
        fn hold_once(
            &self,
            matches: impl Fn(&HelperRequest) -> bool + Send + Sync + 'static,
        ) -> (Arc<Notify>, Arc<Notify>) {
            let (entered, release) = (gate(), gate());
            *self.hold.lock() = Some(Hold {
                matches: Box::new(matches),
                entered: entered.clone(),
                release: release.clone(),
            });
            (entered, release)
        }
    }

    #[async_trait::async_trait]
    impl HelperClient for HookHelper {
        async fn call(&self, req: HelperRequest) -> Result<HelperResponse, HelperError> {
            if self.hang.lock().contains(&req.tool) {
                std::future::pending::<()>().await;
            }
            let held = {
                let mut h = self.hold.lock();
                if h.as_ref().is_some_and(|h| (h.matches)(&req)) {
                    h.take()
                } else {
                    None
                }
            };
            if let Some(h) = held {
                h.entered.notify_one();
                h.release.notified().await;
            }
            self.inner.call(req).await
        }
    }

    /// Rebuilds the rig's supervisor on a `HookHelper` around its fake helper.
    fn hooked(r: Rig, cfg: impl FnOnce(&mut SupervisorConfig)) -> (Rig, Arc<HookHelper>) {
        let hook = Arc::new(HookHelper {
            inner: r.helper.clone(),
            hang: parking_lot::Mutex::default(),
            hold: parking_lot::Mutex::default(),
        });
        let mut config = base_config(&r.relaunches);
        cfg(&mut config);
        let sup = build(
            &r.store,
            hook.clone(),
            &r.host,
            &r.approvals,
            &r.paths,
            &r.engine,
            config,
        );
        (Rig { sup, ..r }, hook)
    }

    fn running_copy(r: &Rig, e: &InboxEntry) -> InboxEntry {
        r.store.mark_running(&e.id, 2).unwrap();
        r.store.get_inbox(&e.id).unwrap().unwrap()
    }

    #[tokio::test]
    async fn auto_resume_uses_wall_clock() {
        let offset = Arc::new(AtomicI64::new(0));
        let o = offset.clone();
        // The helper stamps events with the wall clock.
        let wall = {
            let o = offset.clone();
            move || wall_ms() + o.load(Ordering::SeqCst)
        };
        let r = rig_with(
            |_| {},
            move |c| {
                c.now = Arc::new(move || wall_ms() + o.load(Ordering::SeqCst));
                c.poll_every = Duration::from_millis(20);
            },
        );
        r.engine.script(vec![FakeStep::Gate(gate())]);
        r.push("x");
        r.sup.start();
        wait_until("working", || r.bot().status == BotStatus::Working).await;
        let takeover = |ev: i64| json!({"takeover": true, "lastUserEventMs": ev});
        r.helper.set_status(takeover(wall()));
        wait_until("paused", || r.bot().status == BotStatus::Paused).await;
        // The Mac slept 8 hours: the wall clock jumped, the monotonic clock did not.
        offset.store(8 * 3600 * 1000, Ordering::SeqCst);
        r.helper.set_status(takeover(wall() - 60_000));
        tokio::time::sleep(Duration::from_millis(200)).await;
        assert_eq!(r.bot().status, BotStatus::Paused);
        r.helper.set_status(takeover(wall() - 180_000));
        wait_until("resumed", || r.bot().status == BotStatus::Working).await;
    }

    #[tokio::test]
    async fn pause_during_prepare_keeps_paused_banner() {
        let (r, hook) = hooked(rig(), |c| c.poll_every = Duration::from_secs(3600));
        // The second status read is `prepare`'s (the first is the startup read).
        let seen = Arc::new(AtomicUsize::new(0));
        let (entered, release) = hook
            .hold_once(move |req| req.tool == "status" && seen.fetch_add(1, Ordering::SeqCst) == 1);
        r.engine.script(vec![FakeStep::Gate(gate())]);
        r.push("x");
        r.sup.start();
        entered.notified().await;
        r.sup.pause(BOT, PauseReason::User).await;
        release.notify_one();
        wait_until("engine runs", || r.engine.contexts.lock().len() == 1).await;
        let bot = r.bot();
        assert_eq!(bot.status, BotStatus::Paused);
        assert_eq!(bot.status_reason.as_deref(), Some("Paused by you"));
        assert_eq!(r.banners().last().map(String::as_str), Some("paused"));
        assert!(
            r.sup
                .active_turn(BOT)
                .unwrap()
                .paused
                .load(Ordering::SeqCst)
        );
    }

    #[tokio::test]
    async fn user_pause_before_turn_insert_applies_to_turn() {
        let r = rig();
        r.engine.script(vec![FakeStep::Gate(gate())]);
        let e = r.push("x");
        // take_next already took the entry; the pause lands before the turn exists.
        let running = running_copy(&r, &e);
        r.sup.pause(BOT, PauseReason::User).await;
        let (sup, bot) = (r.sup.clone(), r.bot());
        tokio::spawn(async move { sup.run_one(bot, running, None).await });
        wait_until("engine runs", || r.engine.contexts.lock().len() == 1).await;
        let turn = r.sup.active_turn(BOT).unwrap();
        assert!(turn.paused.load(Ordering::SeqCst));
        assert_eq!(r.bot().status, BotStatus::Paused);
        assert!(!r.banners().contains(&"running".to_string()));
        assert_eq!(r.banners().last().map(String::as_str), Some("paused"));
    }

    #[tokio::test(start_paused = true)]
    async fn stop_all_does_not_wait_for_the_helper() {
        let (r, hook) = hooked(rig(), |_| {});
        hook.hang("set_stopped");
        r.engine.script(vec![FakeStep::Gate(gate())]);
        let e = r.push("x");
        r.sup.start();
        wait_until("running", || r.sup.active_turn(BOT).is_some()).await;
        let turn = r.sup.active_turn(BOT).unwrap();
        tokio::time::timeout(Duration::from_millis(100), r.sup.stop_all())
            .await
            .expect("stop_all returns without the helper")
            .unwrap();
        assert!(turn.cancel.is_cancelled());
        assert_eq!(r.state(&e.id), InboxState::Interrupted);
    }

    #[tokio::test]
    async fn turn_forced_before_start_skips_everything() {
        let awakes = Arc::new(AtomicUsize::new(0));
        let a = awakes.clone();
        let r = rig_with(
            |_| {},
            move |c| {
                c.keep_awake = Arc::new(move || {
                    a.fetch_add(1, Ordering::SeqCst);
                    None
                })
            },
        );
        r.sup.stop_all().await.unwrap();
        let e = r.push("x");
        let running = running_copy(&r, &e);
        r.sup.run_one(r.bot(), running, None).await;
        assert_eq!(awakes.load(Ordering::SeqCst), 0);
        assert!(r.engine.contexts.lock().is_empty());
        assert!(r.banners().is_empty());
        // Nothing of it ran: queued again for after "Resume all".
        assert_eq!(r.state(&e.id), InboxState::Pending);
        assert_eq!(r.bot().status, BotStatus::Stopped);
        assert!(r.sup.active_turn(BOT).is_none());
    }

    #[tokio::test(start_paused = true)]
    async fn stop_all_bounds_an_engine_that_ignores_cancel() {
        let r = rig();
        r.engine
            .script(vec![FakeStep::SleepIgnoringCancel(Duration::from_secs(
                1000,
            ))]);
        let a = r.push("a");
        r.sup.start();
        wait_until("running", || r.sup.active_turn(BOT).is_some()).await;
        r.sup.pause(BOT, PauseReason::Takeover).await;
        let turn = r.sup.active_turn(BOT).unwrap();
        assert!(turn.paused.load(Ordering::SeqCst));
        r.sup.stop_all().await.unwrap();
        assert!(!turn.paused.load(Ordering::SeqCst));
        tokio::time::sleep(CANCEL_GRACE + Duration::from_secs(1)).await;
        assert!(r.sup.active_turn(BOT).is_none());
        assert_eq!(r.state(&a.id), InboxState::Interrupted);
        let b = r.push("b");
        r.sup.resume_all().await.unwrap();
        wait_until("b done", || r.state(&b.id) == InboxState::Done).await;
    }

    #[tokio::test]
    async fn stop_during_turn_end_keeps_done() {
        let (r, hook) = hooked(rig(), |_| {});
        let (entered, release) =
            hook.hold_once(|req| req.tool == "set_banner" && req.args["state"] == "hidden");
        let e = r.push("x");
        r.sup.start();
        entered.notified().await;
        r.sup.stop_all().await.unwrap();
        release.notify_one();
        wait_until("bot stopped", || {
            r.bot().status == BotStatus::Stopped && r.sup.active_turn(BOT).is_none()
        })
        .await;
        assert_eq!(r.state(&e.id), InboxState::Done);
    }

    #[tokio::test]
    async fn engine_panic_fails_entry_and_loop_continues() {
        let r = rig();
        r.engine.script(vec![FakeStep::Panic]);
        let a = r.push("a");
        let b = r.push("b");
        r.sup.start();
        wait_until("b done", || r.state(&b.id) == InboxState::Done).await;
        assert_eq!(r.state(&a.id), InboxState::Failed);
    }

    #[tokio::test]
    async fn resume_with_turn_keeps_quota_reason_and_resets_failures() {
        let r = rig();
        r.host
            .start_home_turn(HomeTurn {
                thread_id: THREAD.into(),
                run_id: "run_q".into(),
                text: String::new(),
                sender: None,
                system_notes: vec![],
                mode: crate::model::BotMode::Auto,
            })
            .unwrap();
        r.host.set_poll(
            THREAD,
            TurnPoll::WaitingQuota {
                reset_at_ms: 1_800_000_000_000,
            },
        );
        r.engine.script(vec![FakeStep::Gate(gate())]);
        r.push("x");
        r.sup.start();
        let quota = |r: &Rig| {
            r.bot()
                .status_reason
                .is_some_and(|s| s.starts_with("Waiting for provider quota until "))
        };
        wait_until("quota reason", || quota(&r)).await;
        r.sup.pause(BOT, PauseReason::User).await;
        r.sup.helper_failed(BOT);
        r.sup.helper_failed(BOT);
        r.sup.resume(BOT).await;
        assert_eq!(r.bot().status, BotStatus::Working);
        assert!(quota(&r), "{:?}", r.bot().status_reason);
        r.sup.helper_failed(BOT);
        assert_ne!(r.bot().status, BotStatus::Blocked);
    }

    #[tokio::test]
    #[ignore = "benchmark, run by hand (task 25)"]
    async fn supervisor_overhead_bench() {
        let r = rig();
        let entries: Vec<InboxEntry> = (0..50).map(|i| r.push(&format!("e{i}"))).collect();
        r.sup.start();
        r.sup.notify(BOT);
        let last = entries.last().unwrap().id.clone();
        wait_until("all done", || r.state(&last) == InboxState::Done).await;
        let mut samples = r.sup.overhead_samples();
        assert_eq!(samples.len(), 50);
        samples.sort_unstable();
        let p50_us = samples[(samples.len() * 50).div_ceil(100) - 1];
        let p95_us = samples[(samples.len() * 95).div_ceil(100) - 1];
        println!("supervisor overhead p50 = {:.2} ms", p50_us as f64 / 1000.0);
        println!("supervisor overhead p95 = {:.2} ms", p95_us as f64 / 1000.0);
        assert!(p95_us < 20_000, "p95 {p95_us} us");
    }

    /// A run merged into the entry after `next_pending` read it (scheduled tasks merge pending
    /// runs) reaches the turn: the supervisor uses the entry as `mark_running` stored it.
    #[tokio::test]
    async fn merge_between_read_and_take_reaches_the_turn() {
        let r = rig();
        let push = |body: &str| {
            r.store
                .push_inbox(
                    NewInboxEntry {
                        bot_id: BOT.into(),
                        source: InboxSource::Schedule,
                        source_ref: Some("s1".into()),
                        coalesce_key: Some("schedule:s1".into()),
                        body: body.into(),
                        origin: crate::inbox::InboxOrigin::Local,
                    },
                    1,
                )
                .unwrap()
        };
        push("old");
        let peeked = r.store.next_pending(BOT).unwrap().unwrap();
        assert!(matches!(push("new"), PushOutcome::Coalesced(_)));
        let Next::Run(bot, entry) = r.sup.claim(r.bot(), &peeked) else {
            panic!("entry not taken");
        };
        assert_eq!(entry.body, "new");
        r.sup.run_one(*bot, entry, None).await;
        assert_eq!(r.engine.bodies(), ["new"]);
        assert_eq!(r.state(&peeked.id), InboxState::Done);
    }

    // ---- screen lease ----

    const BOT_B: &str = "bot_b";

    /// Adds `BOT_B` (home thread `thread_b`) and queues one entry for it.
    fn push_b(r: &Rig, body: &str) -> InboxEntry {
        if r.store.get_bot(BOT_B).unwrap().is_none() {
            let mut b = test_bot();
            b.id = BOT_B.into();
            b.name = "Bea".into();
            b.home_thread_id = "thread_b".into();
            r.store.create_bot(&b).unwrap();
        }
        r.store
            .push_inbox(
                NewInboxEntry {
                    bot_id: BOT_B.into(),
                    source: InboxSource::App,
                    source_ref: None,
                    coalesce_key: None,
                    body: body.into(),
                    origin: crate::inbox::InboxOrigin::Local,
                },
                1,
            )
            .unwrap()
            .entry()
            .clone()
    }

    /// Bot A running (held at `ga`) with the lease, bot B running (held at `gb`).
    async fn two_turns(r: &Rig) -> (Arc<ActiveTurn>, Arc<ActiveTurn>, Arc<Notify>, Arc<Notify>) {
        let (ga, gb) = (gate(), gate());
        r.engine.script(vec![FakeStep::Gate(ga.clone())]);
        r.push("a");
        r.sup.start();
        wait_until("a running", || r.sup.active_turn(BOT).is_some()).await;
        let a = r.sup.active_turn(BOT).unwrap();
        assert_eq!(r.sup.take_screen(&a), Ok(()));
        r.engine.script(vec![FakeStep::Gate(gb.clone())]);
        push_b(r, "b");
        r.sup.notify(BOT_B);
        wait_until("b running", || r.sup.active_turn(BOT_B).is_some()).await;
        let b = r.sup.active_turn(BOT_B).unwrap();
        (a, b, ga, gb)
    }

    #[tokio::test]
    async fn screen_lease_one_bot_at_a_time() {
        let r = rig();
        assert_eq!(r.sup.screen_holder(), None);
        let (a, b, ga, gb) = two_turns(&r).await;
        assert_eq!(r.sup.screen_holder().as_deref(), Some(BOT));
        // The holder is never blocked by its own calls.
        assert_eq!(r.sup.take_screen(&a), Ok(()));
        assert_eq!(r.sup.take_screen(&b), Err(BOT.to_string()));
        assert_eq!(r.sup.screen_holder().as_deref(), Some(BOT));
        // A's turn ends: the lease is free and B takes it.
        ga.notify_one();
        wait_until("a done", || r.sup.active_turn(BOT).is_none()).await;
        assert_eq!(r.sup.screen_holder(), None);
        assert_eq!(r.sup.take_screen(&b), Ok(()));
        assert_eq!(r.sup.screen_holder().as_deref(), Some(BOT_B));
        // A turn that is over never takes it back.
        assert_eq!(r.sup.take_screen(&a), Err(BOT_B.to_string()));
        gb.notify_one();
        wait_until("b done", || r.sup.active_turn(BOT_B).is_none()).await;
        assert_eq!(r.sup.screen_holder(), None);
        assert_eq!(r.sup.take_screen(&a), Ok(()));
        assert_eq!(r.sup.screen_holder(), None, "an ended turn takes nothing");
    }

    #[tokio::test]
    async fn screen_lease_released_on_pause_and_takeover() {
        let r = rig();
        let (a, b, _ga, _gb) = two_turns(&r).await;
        r.sup.pause(BOT, PauseReason::User).await;
        assert_eq!(r.sup.screen_holder(), None);
        // A paused turn does not take the lease back (its GUI calls are refused anyway).
        assert_eq!(r.sup.take_screen(&a), Ok(()));
        assert_eq!(r.sup.screen_holder(), None);
        assert_eq!(r.sup.take_screen(&b), Ok(()));
        assert_eq!(r.sup.screen_holder().as_deref(), Some(BOT_B));
        r.sup.pause(BOT_B, PauseReason::Takeover).await;
        assert_eq!(r.sup.screen_holder(), None);
        r.sup.resume(BOT).await;
        assert_eq!(r.sup.take_screen(&a), Ok(()));
        assert_eq!(r.sup.screen_holder().as_deref(), Some(BOT));
        // Another bot's pause leaves the lease alone.
        r.sup.resume(BOT_B).await;
        r.sup.pause(BOT_B, PauseReason::User).await;
        assert_eq!(r.sup.screen_holder().as_deref(), Some(BOT));
    }

    #[tokio::test]
    async fn screen_lease_released_on_global_stop() {
        let r = rig();
        let (a, b, _ga, _gb) = two_turns(&r).await;
        r.sup.stop_all().await.unwrap();
        assert_eq!(r.sup.screen_holder(), None);
        assert_eq!(r.sup.take_screen(&a), Ok(()));
        assert_eq!(r.sup.take_screen(&b), Ok(()));
        assert_eq!(
            r.sup.screen_holder(),
            None,
            "nothing is taken while stopped"
        );
    }

    #[tokio::test]
    async fn screen_lease_released_when_the_bot_is_deleted() {
        let r = rig();
        let (_a, b, _ga, _gb) = two_turns(&r).await;
        r.sup.remove_bot(BOT);
        assert_eq!(r.sup.screen_holder(), None);
        assert_eq!(r.sup.take_screen(&b), Ok(()));
        assert_eq!(r.sup.screen_holder().as_deref(), Some(BOT_B));
    }

    #[tokio::test]
    async fn screen_lease_released_when_the_engine_panics() {
        let r = rig();
        let g = gate();
        r.engine
            .script(vec![FakeStep::Gate(g.clone()), FakeStep::Panic]);
        let e = r.push("a");
        r.sup.start();
        wait_until("running", || r.sup.active_turn(BOT).is_some()).await;
        let a = r.sup.active_turn(BOT).unwrap();
        r.sup.take_screen(&a).unwrap();
        assert_eq!(r.sup.screen_holder().as_deref(), Some(BOT));
        g.notify_one();
        wait_until("failed", || r.state(&e.id) == InboxState::Failed).await;
        wait_until("lease free", || r.sup.screen_holder().is_none()).await;
    }

    /// The guard frees the lease even when the turn's own task unwinds.
    #[tokio::test]
    async fn screen_lease_guard_releases_on_panic() {
        let r = rig();
        let g = gate();
        r.engine.script(vec![FakeStep::Gate(g.clone())]);
        r.push("a");
        r.sup.start();
        wait_until("running", || r.sup.active_turn(BOT).is_some()).await;
        let a = r.sup.active_turn(BOT).unwrap();
        r.sup.take_screen(&a).unwrap();
        let sup = r.sup.clone();
        let inbox = a.inbox_id.clone();
        let crashed = tokio::spawn(async move {
            let _guard = ScreenRelease::new(&sup, BOT, &inbox);
            panic!("turn crashed");
        })
        .await;
        assert!(crashed.unwrap_err().is_panic());
        assert_eq!(r.sup.screen_holder(), None);
        g.notify_one();
    }

    #[tokio::test]
    async fn turn_keeps_the_entry_origin() {
        let r = rig();
        let g = gate();
        r.engine.script(vec![FakeStep::Gate(g.clone())]);
        r.store
            .push_inbox(
                NewInboxEntry {
                    bot_id: BOT.into(),
                    source: InboxSource::Schedule,
                    source_ref: Some("s1".into()),
                    coalesce_key: Some("schedule:s1".into()),
                    body: "hook".into(),
                    origin: crate::inbox::InboxOrigin::Webhook,
                },
                1,
            )
            .unwrap();
        r.sup.start();
        wait_until("running", || r.sup.active_turn(BOT).is_some()).await;
        assert_eq!(
            r.sup.active_turn(BOT).unwrap().origin,
            crate::inbox::InboxOrigin::Webhook
        );
        g.notify_one();
    }

    /// A turn waiting for the provider quota does nothing for hours: it frees the screen, and
    /// takes it again on its next GUI call.
    #[tokio::test]
    async fn quota_wait_frees_the_screen() {
        let r = rig();
        let g = gate();
        r.engine.script(vec![FakeStep::Gate(g.clone())]);
        r.push("a");
        r.sup.start();
        wait_until("running", || r.sup.active_turn(BOT).is_some()).await;
        let a = r.sup.active_turn(BOT).unwrap();
        r.host
            .start_home_turn(HomeTurn {
                thread_id: THREAD.into(),
                run_id: "run_q".into(),
                text: String::new(),
                sender: None,
                system_notes: vec![],
                mode: crate::model::BotMode::Auto,
            })
            .unwrap();
        r.sup.take_screen(&a).unwrap();
        r.host.set_poll(
            THREAD,
            TurnPoll::WaitingQuota {
                reset_at_ms: 1_800_000_000_000,
            },
        );
        wait_until("lease freed by the quota wait", || {
            r.sup.screen_holder().is_none()
        })
        .await;
        r.host.set_poll(THREAD, TurnPoll::Running);
        // The quota reason is set before the lease goes, and cleared when the wait ends.
        wait_until("quota wait over", || r.bot().status_reason.is_none()).await;
        assert_eq!(r.sup.take_screen(&a), Ok(()));
        assert_eq!(r.sup.screen_holder().as_deref(), Some(BOT));
        g.notify_one();
    }

    fn holder_events(r: &Rig) -> Vec<Option<String>> {
        r.host
            .events
            .lock()
            .iter()
            .filter_map(|e| match e {
                BotEvent::ScreenHolder { bot_id } => Some(bot_id.clone()),
                _ => None,
            })
            .collect()
    }

    /// Clients follow `screenHolder` live: one event per change, none when nothing changes.
    #[tokio::test]
    async fn screen_holder_changes_are_published() {
        let r = rig();
        let (a, b, ga, _gb) = two_turns(&r).await;
        assert_eq!(holder_events(&r), [Some(BOT.to_string())]);
        r.sup.take_screen(&a).unwrap();
        assert_eq!(r.sup.take_screen(&b), Err(BOT.to_string()));
        assert_eq!(holder_events(&r).len(), 1, "no change, no event");
        ga.notify_one();
        wait_until("a done", || r.sup.active_turn(BOT).is_none()).await;
        r.sup.take_screen(&b).unwrap();
        r.sup.stop_all().await.unwrap();
        assert_eq!(
            holder_events(&r),
            [Some(BOT.to_string()), None, Some(BOT_B.to_string()), None]
        );
    }

    /// While the Mac is locked, a GUI call does not take the lease: other bots then get the
    /// more useful `screen_locked` from the policy rather than `screen_busy`.
    #[tokio::test]
    async fn locked_mac_takes_no_lease() {
        let r = rig();
        let g = gate();
        r.engine.script(vec![FakeStep::Gate(g.clone())]);
        r.push("a");
        r.sup.start();
        wait_until("running", || r.sup.active_turn(BOT).is_some()).await;
        let a = r.sup.active_turn(BOT).unwrap();
        r.sup.status.lock().screen_locked = true;
        assert_eq!(r.sup.take_screen(&a), Ok(()));
        assert_eq!(r.sup.screen_holder(), None);
        r.sup.status.lock().screen_locked = false;
        assert_eq!(r.sup.take_screen(&a), Ok(()));
        assert_eq!(r.sup.screen_holder().as_deref(), Some(BOT));
        g.notify_one();
    }

    fn hidden_banners(r: &Rig) -> Vec<HelperRequest> {
        r.helper
            .calls_for("set_banner")
            .into_iter()
            .filter(|c| c.args["state"] == "hidden")
            .collect()
    }

    /// C1: a new helper process (new `bootId`) gets `reset_banners`, the stop state and the
    /// banner of the running turn again, in that order; so does a helper whose status shows
    /// it lost the stop state. Polls of the same helper resync nothing.
    #[tokio::test]
    async fn helper_relaunch_resyncs_banners_and_stop_state() {
        let r = rig();
        let resets = || r.helper.calls_for(CONTROL_RESET_BANNERS).len();
        r.helper.set_status(json!({ "bootId": "boot_1" }));
        r.engine.script(vec![FakeStep::Gate(gate())]);
        r.push("x");
        r.sup.start();
        wait_until("running banner", || {
            r.banners().iter().any(|b| b == "running")
        })
        .await;
        let tools = r.helper.tools();
        assert_eq!(
            tools.iter().take(2).map(String::as_str).collect::<Vec<_>>(),
            [crate::computer::CONTROL_STATUS, CONTROL_RESET_BANNERS],
            "start reads the status, then resets the banners before anything else"
        );
        tokio::time::sleep(Duration::from_millis(1200)).await;
        let settled = resets();
        tokio::time::sleep(Duration::from_millis(1200)).await;
        assert_eq!(resets(), settled, "same helper, nothing to resync");

        let before = r.helper.call_count();
        r.helper.set_status(json!({ "bootId": "boot_2" }));
        wait_until("resync after the relaunch", || resets() == settled + 1).await;
        wait_until("banner sent again", || {
            let tools = r.helper.tools()[before..].to_vec();
            let at = |t: &str| tools.iter().position(|x| x == t);
            matches!(
                (at(CONTROL_RESET_BANNERS), at(CONTROL_SET_STOPPED), at(CONTROL_SET_BANNER)),
                (Some(a), Some(b), Some(c)) if a < b && b < c
            )
        })
        .await;
        let banner = r.helper.calls_for(CONTROL_SET_BANNER).pop().unwrap();
        assert_eq!(banner.args["state"], "running");
        assert_eq!(banner.args["botId"], BOT);
        assert_eq!(r.stopped_args().last(), Some(&false));

        // The helper says stopped while the daemon is not: it gets the daemon's state back.
        let n = resets();
        r.helper
            .set_status(json!({ "bootId": "boot_2", "stopped": true }));
        wait_until("resync after a lost stop state", || resets() > n).await;
        r.helper.set_status(json!({ "bootId": "boot_2" }));
        assert_eq!(r.stopped_args().last(), Some(&false));
    }

    /// C1 and M3: a Stop pressed on the banner while no daemon listened (the status read at
    /// start) stops every bot, although the resync then resets the helper's requests.
    #[tokio::test]
    async fn stop_requested_before_start_is_honoured() {
        let r = rig();
        r.helper.set_status(json!({ "stopRequested": true }));
        let e = r.push("x");
        r.sup.start();
        wait_until("stopped", || r.sup.is_stopped()).await;
        r.helper.set_status(json!({ "stopped": true }));
        tokio::time::sleep(Duration::from_millis(200)).await;
        assert_eq!(r.state(&e.id), InboxState::Pending);
        assert!(r.engine.contexts.lock().is_empty());
        let tools = r.helper.tools();
        let reset = tools.iter().position(|t| t == CONTROL_RESET_BANNERS);
        assert!(reset.is_some(), "{tools:?}");
    }

    /// A-1: a Stop pressed on the banner while the daemon was down, with an entry relaunched
    /// at startup: the bot loop waits for the startup status read, which stops everything
    /// before the relaunched turn could start.
    #[tokio::test]
    async fn stop_pressed_while_down_stops_the_relaunched_turn() {
        let r = rig_with(|_| {}, |c| c.poll_every = Duration::from_secs(3600));
        r.helper.set_status(json!({ "stopRequested": true }));
        let a = r.push("a");
        r.store.mark_running(&a.id, 2).unwrap();
        r.sup.start();
        wait_until("stopped", || r.sup.is_stopped()).await;
        tokio::time::sleep(Duration::from_millis(300)).await;
        assert!(r.engine.contexts.lock().is_empty());
        let relaunched = r.store.next_pending(BOT).unwrap().unwrap();
        assert_eq!(relaunched.relaunch_of.as_deref(), Some(a.id.as_str()));
        assert_eq!(r.stopped_args().last(), Some(&true));
    }

    /// A-1: when `prepare()`'s status read is the one that resyncs the helper (it failed since
    /// the last read), a Stop it reads is honoured before the resync clears it.
    #[tokio::test]
    async fn stop_seen_first_by_prepare_is_honoured_before_the_resync() {
        let r = rig_with(|_| {}, |c| c.poll_every = Duration::from_secs(3600));
        r.sup.start();
        wait_until("startup resync", || {
            !r.helper.calls_for(CONTROL_RESET_BANNERS).is_empty()
        })
        .await;
        tokio::time::sleep(Duration::from_millis(200)).await;
        r.sup.helper_failed(BOT);
        r.helper.set_status(json!({ "stopRequested": true }));
        let before = r.helper.call_count();
        let stops_before = r.stopped_args().len();
        let e = r.push("x");
        r.sup.notify(BOT);
        wait_until("stopped", || r.sup.is_stopped()).await;
        wait_until("turn over", || r.sup.active_turn(BOT).is_none()).await;
        assert!(r.engine.contexts.lock().is_empty());
        assert_eq!(r.state(&e.id), InboxState::Pending);
        // The resync that followed gave the helper the stop, never `stopped: false`.
        let tools = r.helper.tools()[before..].to_vec();
        assert!(
            tools.iter().any(|t| t == CONTROL_RESET_BANNERS),
            "{tools:?}"
        );
        wait_until("helper told", || r.stopped_args().last() == Some(&true)).await;
        let after = r.stopped_args()[stops_before..].to_vec();
        assert!(!after.contains(&false), "{after:?}");
    }

    /// A-1: bot loops wait for the startup status read, but no longer than
    /// `STARTUP_STATUS_WAIT` when the helper does not answer.
    #[tokio::test(start_paused = true)]
    async fn bot_loops_wait_for_the_startup_status_read() {
        let (r, hook) = hooked(rig(), |c| c.poll_every = Duration::from_secs(3600));
        let (entered, release) = hook.hold_once(|req| req.tool == crate::computer::CONTROL_STATUS);
        let e = r.push("x");
        r.sup.start();
        r.sup.notify(BOT);
        entered.notified().await;
        tokio::time::sleep(STARTUP_STATUS_WAIT - Duration::from_secs(1)).await;
        assert!(
            r.sup.active_turn(BOT).is_none(),
            "waits for the startup read"
        );
        assert_eq!(r.state(&e.id), InboxState::Pending);
        tokio::time::sleep(Duration::from_secs(2)).await;
        // Past the wait the entry is taken; its own status read queues behind the held one.
        wait_until("taken", || r.sup.active_turn(BOT).is_some()).await;
        release.notify_one();
        wait_until("entry ran", || r.state(&e.id) == InboxState::Done).await;
    }

    /// A-1: two status reads that both find the helper unsynced run one resync, not two
    /// interleaved ones.
    #[tokio::test]
    async fn concurrent_refreshes_run_one_resync() {
        let (r, hook) = hooked(rig(), |c| c.poll_every = Duration::from_secs(3600));
        r.engine.script(vec![FakeStep::Gate(gate())]);
        r.push("x");
        r.sup.start();
        wait_until("running banner", || {
            r.banners().iter().any(|b| b == "running")
        })
        .await;
        tokio::time::sleep(Duration::from_millis(200)).await;
        let resets = || r.helper.calls_for(CONTROL_RESET_BANNERS).len();
        let n = resets();
        let before = r.helper.call_count();
        r.sup.helper_failed(BOT);
        let (entered, release) = hook.hold_once(|req| req.tool == CONTROL_RESET_BANNERS);
        let (a, b) = (r.sup.clone(), r.sup.clone());
        let first = tokio::spawn(async move { a.refresh_status().await });
        entered.notified().await;
        let second = tokio::spawn(async move { b.refresh_status().await });
        tokio::time::sleep(Duration::from_millis(100)).await;
        release.notify_one();
        assert!(first.await.unwrap().is_some());
        assert!(second.await.unwrap().is_some());
        assert_eq!(resets(), n + 1);
        let tools = r.helper.tools()[before..].to_vec();
        let at = |t: &str| tools.iter().position(|x| x == t);
        assert!(
            matches!(
                (at(CONTROL_RESET_BANNERS), at(CONTROL_SET_STOPPED), at(CONTROL_SET_BANNER)),
                (Some(a), Some(b), Some(c)) if a < b && b < c
            ),
            "{tools:?}"
        );
    }

    /// C1: after a helper failure (it may come back as a new process without banners), the
    /// next status answer resyncs it.
    #[tokio::test]
    async fn helper_failure_resyncs_on_the_next_answer() {
        let r = rig();
        let resets = || r.helper.calls_for(CONTROL_RESET_BANNERS).len();
        r.engine.script(vec![FakeStep::Gate(gate())]);
        r.push("x");
        r.sup.start();
        wait_until("running banner", || {
            r.banners().iter().any(|b| b == "running")
        })
        .await;
        tokio::time::sleep(Duration::from_millis(1200)).await;
        let n = resets();
        let running = r.banners().iter().filter(|b| *b == "running").count();
        r.sup.helper_failed(BOT);
        wait_until("resync", || resets() == n + 1).await;
        wait_until("running banner again", || {
            r.banners().iter().filter(|b| *b == "running").count() > running
        })
        .await;
    }

    /// I1: a bot deleted during its turn gets its banner hidden although its row is gone: once
    /// by `remove_bot`, once at the turn end, both keyed on its id.
    #[tokio::test]
    async fn deleted_bot_banner_is_hidden_without_its_row() {
        let r = rig();
        r.engine.script(vec![FakeStep::Gate(gate())]);
        r.push("x");
        r.sup.start();
        wait_until("running banner", || {
            r.banners().iter().any(|b| b == "running")
        })
        .await;
        r.sup.remove_bot(BOT);
        r.store.delete_bot(BOT).unwrap();
        wait_until("turn over", || r.sup.active_turn(BOT).is_none()).await;
        wait_until("hidden twice", || hidden_banners(&r).len() >= 2).await;
        for h in hidden_banners(&r) {
            assert_eq!(h.args["botId"], BOT, "{}", h.args);
            assert_eq!(h.args["botName"], "Scout", "{}", h.args);
        }
        assert_eq!(r.banners().last().map(String::as_str), Some("hidden"));
    }

    /// M5: a bot removed between the take and the turn start never gets a turn.
    #[tokio::test]
    async fn removed_bot_never_begins_a_turn() {
        let r = rig();
        let e = r.push("x");
        let running = running_copy(&r, &e);
        let gone = CancellationToken::new();
        gone.cancel();
        r.sup.run_one(r.bot(), running, Some(&gone)).await;
        assert!(r.engine.contexts.lock().is_empty());
        assert!(r.sup.active_turn(BOT).is_none());
        assert!(r.banners().is_empty());
        assert_eq!(r.sup.screen_holder(), None);
    }

    /// Task 8: a global stop while the turn is being prepared (a slow helper) never starts the
    /// engine; the entry goes back to `pending` and the banner shown meanwhile is hidden.
    #[tokio::test]
    async fn stop_during_prepare_never_starts_the_engine() {
        let (r, hook) = hooked(rig(), |_| {});
        let (entered, release) =
            hook.hold_once(|req| req.tool == CONTROL_SET_BANNER && req.args["state"] == "running");
        let e = r.push("x");
        r.sup.start();
        r.sup.notify(BOT);
        entered.notified().await;
        r.sup.stop_all().await.unwrap();
        release.notify_one();
        wait_until("turn over", || r.sup.active_turn(BOT).is_none()).await;
        assert!(r.engine.contexts.lock().is_empty());
        assert_eq!(r.state(&e.id), InboxState::Pending);
        wait_until("banner hidden", || {
            r.banners().last().map(String::as_str) == Some("hidden")
        })
        .await;
    }

    /// I5: a pause the user chose survives "Stop all" then "Resume all", with or without a
    /// running turn; only the user's own resume of the bot lifts it.
    #[tokio::test]
    async fn user_pause_survives_stop_all_and_resume_all() {
        let r = rig();
        r.engine.script(vec![FakeStep::Gate(gate())]);
        let a = r.push("a");
        r.sup.start();
        wait_until("a running", || r.sup.active_turn(BOT).is_some()).await;
        r.sup.pause(BOT, PauseReason::User).await;
        r.sup.stop_all().await.unwrap();
        wait_until("turn over", || r.sup.active_turn(BOT).is_none()).await;
        assert_eq!(r.state(&a.id), InboxState::Interrupted);
        assert_eq!(r.bot().status, BotStatus::Paused);
        r.sup.resume_all().await.unwrap();
        let b = r.push("b");
        r.sup.notify(BOT);
        tokio::time::sleep(Duration::from_millis(300)).await;
        let bot = r.bot();
        assert_eq!(bot.status, BotStatus::Paused);
        assert_eq!(bot.status_reason.as_deref(), Some(USER_PAUSE_REASON));
        assert_eq!(r.state(&b.id), InboxState::Pending);
        r.sup.resume(BOT).await;
        wait_until("b done", || r.state(&b.id) == InboxState::Done).await;
        wait_until("idle", || r.bot().status == BotStatus::Idle).await;
    }

    /// I5: after a daemon restart, a user pause stays, and so does a takeover pause of a bot
    /// that never resumes on its own; a takeover pause with auto-resume goes back to rest.
    #[tokio::test]
    async fn restart_keeps_user_pauses_and_sticky_takeover_pauses() {
        for (auto_resume, reason, kept) in [
            (true, USER_PAUSE_REASON, true),
            (false, TAKEOVER_REASON, true),
            (true, TAKEOVER_REASON, false),
        ] {
            let r = rig_with(|b| b.policy.auto_resume = auto_resume, |_| {});
            r.store
                .set_status(BOT, BotStatus::Paused, Some(reason), 1)
                .unwrap();
            let e = r.push("x");
            r.sup.start();
            r.sup.notify(BOT);
            if kept {
                tokio::time::sleep(Duration::from_millis(300)).await;
                let bot = r.bot();
                assert_eq!(bot.status, BotStatus::Paused, "{reason}");
                assert_eq!(bot.status_reason.as_deref(), Some(reason));
                assert_eq!(r.state(&e.id), InboxState::Pending, "{reason}");
                r.sup.resume(BOT).await;
            }
            wait_until("entry ran", || r.state(&e.id) == InboxState::Done).await;
            wait_until("idle", || r.bot().status == BotStatus::Idle).await;
        }
    }

    /// I5: a bot paused by the user mid-turn is still paused after a restart; its relaunched
    /// entry waits for the user's resume.
    #[tokio::test]
    async fn user_pause_mid_turn_survives_a_restart() {
        let r = rig();
        r.engine.script(vec![FakeStep::Gate(gate())]);
        r.push("a");
        r.sup.start();
        wait_until("a running", || r.sup.active_turn(BOT).is_some()).await;
        r.sup.pause(BOT, PauseReason::User).await;
        let engine2 = FakeEngine::new();
        let sup2 = build(
            &r.store,
            r.helper.clone(),
            &r.host,
            &r.approvals,
            &r.paths,
            &engine2,
            base_config(&r.relaunches),
        );
        sup2.start();
        sup2.notify(BOT);
        tokio::time::sleep(Duration::from_millis(300)).await;
        assert_eq!(r.bot().status, BotStatus::Paused);
        assert!(engine2.contexts.lock().is_empty());
        sup2.resume(BOT).await;
        wait_until("relaunch ran", || engine2.contexts.lock().len() == 1).await;
        assert!(
            engine2.contexts.lock()[0]
                .entry
                .body
                .starts_with(RESTART_NOTE)
        );
    }

    /// I7: a bot blocked for a missing permission is probed every `HELPER_PROBE_EVERY` and goes
    /// back to rest once the helper reports the permission granted; its entry then runs.
    #[tokio::test(start_paused = true)]
    async fn permission_block_lifts_once_the_helper_reports_it_granted() {
        let r = rig();
        let perms = |ax: bool| json!({ "accessibility": ax, "screenRecording": true, "inputMonitoring": true });
        r.helper.set_status(perms(false));
        r.sup.start();
        r.sup.set_status(
            BOT,
            BotStatus::Blocked,
            Some("accessibility permission missing".into()),
        );
        let e = r.push("x");
        r.sup.notify(BOT);
        tokio::time::sleep(HELPER_PROBE_EVERY * 2 + Duration::from_secs(1)).await;
        assert_eq!(r.bot().status, BotStatus::Blocked, "still missing");
        assert_eq!(r.state(&e.id), InboxState::Pending);
        r.helper.set_status(perms(true));
        tokio::time::sleep(HELPER_PROBE_EVERY + Duration::from_secs(1)).await;
        wait_until("entry ran", || r.state(&e.id) == InboxState::Done).await;
        wait_until("idle", || r.bot().status == BotStatus::Idle).await;

        // Input Monitoring: a helper that does not report it never lifts the block.
        r.helper
            .set_status(json!({ "accessibility": true, "screenRecording": true }));
        r.sup.set_status(
            BOT,
            BotStatus::Blocked,
            Some("input monitoring permission missing".into()),
        );
        tokio::time::sleep(HELPER_PROBE_EVERY * 2 + Duration::from_secs(1)).await;
        assert_eq!(r.bot().status, BotStatus::Blocked);
        r.helper.set_status(perms(true));
        tokio::time::sleep(HELPER_PROBE_EVERY + Duration::from_secs(1)).await;
        wait_until("idle again", || r.bot().status == BotStatus::Idle).await;
    }

    /// I7: "Try again" (`resume`) lifts a block, permission or helper, and the inbox runs.
    #[tokio::test]
    async fn resume_lifts_a_block() {
        for reason in ["input monitoring permission missing", HELPER_BLOCKED_REASON] {
            let r = rig();
            r.sup.start();
            r.sup
                .set_status(BOT, BotStatus::Blocked, Some(reason.into()));
            let e = r.push("x");
            r.sup.notify(BOT);
            tokio::time::sleep(Duration::from_millis(200)).await;
            assert_eq!(r.state(&e.id), InboxState::Pending, "{reason}");
            r.sup.resume(BOT).await;
            wait_until("entry ran", || r.state(&e.id) == InboxState::Done).await;
            wait_until("idle", || r.bot().status == BotStatus::Idle).await;
        }
    }

    /// Records every `on_turn_end` call with the entry's stored state at that moment.
    #[derive(Default)]
    struct RecordingHook {
        calls: parking_lot::Mutex<Vec<(String, InboxEntry, TurnOutcome, InboxState)>>,
        store: parking_lot::Mutex<Option<Arc<BotStore>>>,
        /// Sleeps this long inside the hook (a hook that hangs).
        hang: Option<Duration>,
    }

    #[async_trait::async_trait]
    impl crate::channels::TurnReplyHook for RecordingHook {
        async fn on_turn_end(&self, bot: &Bot, entry: &InboxEntry, outcome: &TurnOutcome) {
            let store = self.store.lock().clone().unwrap();
            let stored = store.get_inbox(&entry.id).unwrap().unwrap().state;
            self.calls
                .lock()
                .push((bot.id.clone(), entry.clone(), outcome.clone(), stored));
            if let Some(d) = self.hang {
                tokio::time::sleep(d).await;
            }
        }
    }

    fn push_from(r: &Rig, source: InboxSource, source_ref: Option<&str>, body: &str) -> InboxEntry {
        r.store
            .push_inbox(
                NewInboxEntry {
                    bot_id: BOT.into(),
                    source,
                    source_ref: source_ref.map(str::to_string),
                    coalesce_key: None,
                    body: body.into(),
                    origin: crate::inbox::InboxOrigin::Local,
                },
                1,
            )
            .unwrap()
            .entry()
            .clone()
    }

    fn hook_on(r: &Rig, hang: Option<Duration>) -> Arc<RecordingHook> {
        let hook = Arc::new(RecordingHook {
            hang,
            ..RecordingHook::default()
        });
        *hook.store.lock() = Some(r.store.clone());
        r.sup.set_reply_hook(hook.clone());
        hook
    }

    /// A team host that records room posts; every thread exists.
    #[derive(Default)]
    struct RoomHost {
        posts: parking_lot::Mutex<Vec<(String, String, String)>>,
        /// Sleeps this long before each post (a slow room).
        hang: Option<Duration>,
    }

    #[async_trait::async_trait]
    impl crate::team::TeamHost for RoomHost {
        async fn create_room_thread(&self, _title: &str) -> Result<String, String> {
            Ok("thr_room".into())
        }
        async fn thread_exists(&self, _thread_id: &str) -> bool {
            true
        }
        async fn post_to_room(
            &self,
            thread_id: &str,
            author: &Bot,
            text: &str,
        ) -> Result<(), String> {
            if let Some(d) = self.hang {
                tokio::time::sleep(d).await;
            }
            self.posts
                .lock()
                .push((thread_id.into(), author.id.clone(), text.into()));
            Ok(())
        }
        async fn post_notice(&self, _: &str, _: &str, _: &str) -> Result<(), String> {
            Ok(())
        }
    }

    /// Task 4: a member's finished turn posts its report in the room once the entry is final;
    /// an interrupted turn posts nothing.
    #[tokio::test]
    async fn finished_turn_reaches_the_team_room() {
        let r = rig();
        let host = Arc::new(RoomHost::default());
        let team = Arc::new(crate::team::TeamService::new(
            r.store.fondation().clone(),
            r.store.clone(),
            host.clone(),
        ));
        team.set_room(true, vec![BOT.into()]).await.unwrap();
        r.sup.set_team(team);
        r.engine.script(vec![FakeStep::Outcome(TurnOutcome::Done {
            report: "Saved.".into(),
        })]);
        let e = push_from(&r, InboxSource::App, None, "save it");
        r.sup.start();
        r.sup.notify(BOT);
        wait_until("room post", || !host.posts.lock().is_empty()).await;
        assert_eq!(r.state(&e.id), InboxState::Done);
        tokio::time::sleep(Duration::from_millis(200)).await;
        assert_eq!(
            *host.posts.lock(),
            [(
                "thr_room".to_string(),
                BOT.to_string(),
                "Saved.".to_string()
            )]
        );
    }

    /// Review M4: a slow room post never delays the channel reply.
    #[tokio::test]
    async fn slow_room_post_does_not_delay_the_reply() {
        let r = rig();
        let host = Arc::new(RoomHost {
            hang: Some(Duration::from_secs(30)),
            ..RoomHost::default()
        });
        let team = Arc::new(crate::team::TeamService::new(
            r.store.fondation().clone(),
            r.store.clone(),
            host.clone(),
        ));
        team.set_room(true, vec![BOT.into()]).await.unwrap();
        r.sup.set_team(team);
        let hook = hook_on(&r, None);
        r.engine.script(vec![FakeStep::Outcome(TurnOutcome::Done {
            report: "Saved.".into(),
        })]);
        push_from(&r, InboxSource::Telegram, Some("7"), "save it");
        r.sup.start();
        r.sup.notify(BOT);
        let started = std::time::Instant::now();
        wait_until("hook called", || !hook.calls.lock().is_empty()).await;
        assert!(started.elapsed() < Duration::from_secs(10));
        assert!(host.posts.lock().is_empty(), "room post still sleeping");
    }

    #[tokio::test]
    async fn reply_hook_runs_once_after_a_channel_turn() {
        let r = rig();
        let hook = hook_on(&r, None);
        r.engine.script(vec![FakeStep::Outcome(TurnOutcome::Done {
            report: "Saved.".into(),
        })]);
        let e = push_from(&r, InboxSource::Telegram, Some("7"), "save it");
        r.sup.start();
        r.sup.notify(BOT);
        wait_until("hook called", || !hook.calls.lock().is_empty()).await;
        tokio::time::sleep(Duration::from_millis(200)).await;
        let calls = hook.calls.lock().clone();
        assert_eq!(calls.len(), 1);
        let (bot_id, entry, outcome, stored) = &calls[0];
        assert_eq!(bot_id, BOT);
        assert_eq!(entry.id, e.id);
        assert_eq!(entry.source, InboxSource::Telegram);
        assert_eq!(entry.source_ref.as_deref(), Some("7"));
        assert_eq!(entry.state, InboxState::Done);
        assert_eq!(
            outcome,
            &TurnOutcome::Done {
                report: "Saved.".into()
            }
        );
        // Called once the entry is final in the store.
        assert_eq!(*stored, InboxState::Done);
    }

    /// The hook is the hub's business (it ignores app entries); the supervisor calls it for
    /// every finished turn, the native engine's included.
    #[tokio::test]
    async fn reply_hook_sees_every_final_state() {
        let r = rig_with(native, |_| {});
        let hook = hook_on(&r, None);
        r.engine.script(vec![FakeStep::Outcome(TurnOutcome::Failed {
            error: "boom".into(),
        })]);
        let a = push_from(&r, InboxSource::App, None, "a");
        r.sup.start();
        r.sup.notify(BOT);
        wait_until("hook a", || hook.calls.lock().len() == 1).await;
        let (_, entry, outcome, stored) = hook.calls.lock()[0].clone();
        assert_eq!(entry.id, a.id);
        assert_eq!(entry.state, InboxState::Failed);
        assert_eq!(stored, InboxState::Failed);
        assert!(matches!(outcome, TurnOutcome::Failed { .. }));
    }

    /// An entry taken, then stopped while the turn is prepared (before the engine got it), goes
    /// back to `pending` through `requeue_unstarted`: no reply hook call. Its later run calls
    /// the hook once.
    #[tokio::test]
    async fn reply_hook_skips_an_entry_requeued_before_its_engine_ran() {
        let (r, helper) = hooked(rig(), |_| {});
        let hook = hook_on(&r, None);
        let (entered, release) = helper
            .hold_once(|req| req.tool == CONTROL_SET_BANNER && req.args["state"] == "running");
        let e = push_from(&r, InboxSource::Telegram, Some("7"), "x");
        r.sup.start();
        r.sup.notify(BOT);
        entered.notified().await;
        // Taken: the entry is running while the turn is prepared.
        assert_eq!(r.state(&e.id), InboxState::Running);
        r.sup.stop_all().await.unwrap();
        release.notify_one();
        wait_until("turn over", || r.sup.active_turn(BOT).is_none()).await;
        assert!(r.engine.contexts.lock().is_empty());
        assert_eq!(r.state(&e.id), InboxState::Pending);
        tokio::time::sleep(Duration::from_millis(200)).await;
        assert!(hook.calls.lock().is_empty());
        r.sup.resume_all().await.unwrap();
        r.sup.notify(BOT);
        wait_until("hook after the real run", || hook.calls.lock().len() == 1).await;
        assert_eq!(hook.calls.lock()[0].1.id, e.id);
        assert_eq!(hook.calls.lock()[0].3, InboxState::Done);
    }

    /// A hook that hangs holds the bot loop at most `REPLY_HOOK_WAIT`: the next entry runs.
    #[tokio::test(start_paused = true)]
    async fn reply_hook_wait_is_bounded() {
        let r = rig();
        let hook = hook_on(&r, Some(Duration::from_secs(3600)));
        let a = push_from(&r, InboxSource::Telegram, Some("7"), "a");
        let b = push_from(&r, InboxSource::Telegram, Some("7"), "b");
        r.sup.start();
        r.sup.notify(BOT);
        wait_until("a done", || r.state(&a.id) == InboxState::Done).await;
        tokio::time::sleep(REPLY_HOOK_WAIT + Duration::from_secs(1)).await;
        wait_until("b done", || r.state(&b.id) == InboxState::Done).await;
        assert_eq!(hook.calls.lock().len(), 2);
    }

    // ---- VM workspaces (P4) ----

    fn vm_ws() -> BotWorkspace {
        BotWorkspace::Vm {
            vm_id: "vm_1".into(),
        }
    }

    /// `vm_status` of an installed, running VM whose guest is connected.
    fn vm_running(edit: impl FnOnce(&mut Value)) -> Result<HelperResponse, HelperError> {
        let mut v = json!({
            "id": "vm_1", "name": "Work VM", "state": "running", "cpuCount": 4,
            "memoryBytes": 8_589_934_592u64, "diskBytes": 85_899_345_920u64, "installed": true,
            "guestConnected": true, "guestReady": true, "guestOutdated": false,
            "accessibility": true, "screenRecording": true, "inputMonitoring": true,
        });
        edit(&mut v);
        Ok(FakeHelper::ok_response("", v))
    }

    fn calls_in(r: &Rig, tool: &str, ws: &BotWorkspace) -> Vec<HelperRequest> {
        r.helper
            .calls_for(tool)
            .into_iter()
            .filter(|c| c.workspace == *ws)
            .collect()
    }

    /// A VM bot's turn waits for its VM, then sends `status`, `reset_banners` and
    /// `set_banner` with the VM workspace only: no banner on the host. The turn sees the
    /// guest's screen state.
    #[tokio::test(start_paused = true)]
    async fn vm_turn_prepares_its_vm_and_banners_go_to_the_guest() {
        let r = rig_with(|b| b.workspace = vm_ws(), |_| {});
        r.helper.push_reply("vm_status", vm_running(|_| {}));
        r.helper.set_vm_status(
            "vm_1",
            json!({"accessibility": true, "screenRecording": true, "frontmostApp": "com.apple.Terminal", "bootId": "g1"}),
        );
        r.helper
            .set_status(json!({"frontmostApp": "com.apple.Safari", "screenLocked": true}));
        let g = gate();
        r.engine.script(vec![FakeStep::Gate(g.clone())]);
        let e = r.push("x");
        r.sup.start();
        wait_until("vm ready", || {
            r.sup
                .active_turn(BOT)
                .is_some_and(|t| t.vm_ready.load(Ordering::SeqCst))
        })
        .await;
        wait_until("engine ran", || !r.engine.contexts.lock().is_empty()).await;
        let ctx = r.engine.contexts.lock()[0].clone();
        assert_eq!(ctx.frontmost_app.as_deref(), Some("com.apple.Terminal"));
        assert!(!ctx.screen_locked, "the VM's lock state, not the host's");
        let turn = r.sup.active_turn(BOT).unwrap();
        assert!(!r.sup.screen_locked_for(&turn));
        // A VM turn takes no screen lease.
        assert_eq!(r.sup.take_screen(&turn), Ok(()));
        assert_eq!(r.sup.screen_holder(), None);
        // `vm_status` is a host request; no `vm_start` for a running VM.
        assert_eq!(
            r.helper.calls_for("vm_status")[0].args,
            json!({"vmId": "vm_1"})
        );
        assert!(r.helper.calls_for("vm_start").is_empty());
        assert!(!calls_in(&r, "status", &vm_ws()).is_empty());
        assert_eq!(calls_in(&r, "reset_banners", &vm_ws()).len(), 1);
        g.notify_one();
        wait_until("done", || r.state(&e.id) == InboxState::Done).await;
        let banners = r.helper.calls_for("set_banner");
        assert!(!banners.is_empty());
        assert!(
            banners.iter().all(|b| b.workspace == vm_ws()),
            "no host banner for a VM turn"
        );
        assert_eq!(banners.last().unwrap().args["state"], "hidden");
    }

    /// A guest without its permissions fails the entry and blocks the bot; only the VM's own
    /// status lifts the block, never the session's (N1).
    #[tokio::test(start_paused = true)]
    async fn guest_permission_block_lifts_only_from_its_vm() {
        let r = rig_with(|b| b.workspace = vm_ws(), |_| {});
        r.helper.push_reply(
            "vm_status",
            vm_running(|v| {
                v["guestReady"] = json!(false);
                v["inputMonitoring"] = json!(false);
            }),
        );
        let granted =
            json!({"accessibility": true, "screenRecording": true, "inputMonitoring": true});
        r.helper.set_status(granted.clone());
        r.helper.set_vm_status(
            "vm_1",
            json!({"accessibility": true, "screenRecording": true, "inputMonitoring": false}),
        );
        let e = r.push("x");
        r.sup.start();
        wait_until("failed", || r.state(&e.id) == InboxState::Failed).await;
        assert!(r.engine.contexts.lock().is_empty(), "the engine never ran");
        let bot = r.bot();
        assert_eq!(bot.status, BotStatus::Blocked);
        assert_eq!(bot.status_reason.as_deref(), Some(GUEST_PERMISSION_TEXT));
        assert!(
            r.helper
                .calls_for("set_banner")
                .iter()
                .all(|b| b.workspace == vm_ws())
        );
        // The session reports every permission granted: the VM bot stays blocked.
        tokio::time::sleep(HELPER_PROBE_EVERY * 3).await;
        assert_eq!(r.bot().status, BotStatus::Blocked);
        assert!(
            !calls_in(&r, "status", &vm_ws()).is_empty(),
            "the VM is probed"
        );
        // Its VM reports them granted: the block lifts.
        r.helper.set_vm_status("vm_1", granted);
        tokio::time::sleep(HELPER_PROBE_EVERY + Duration::from_secs(1)).await;
        wait_until("idle", || r.bot().status == BotStatus::Idle).await;
    }

    /// Review M2: a VM whose status read fails, or was never read, counts as locked.
    #[tokio::test(start_paused = true)]
    async fn unknown_vm_status_counts_as_locked() {
        let r = rig_with(|b| b.workspace = vm_ws(), |_| {});
        r.helper.push_reply("vm_status", vm_running(|_| {}));
        r.helper.set_vm_status(
            "vm_1",
            json!({"accessibility": true, "screenRecording": true, "bootId": "g1"}),
        );
        let g = gate();
        r.engine.script(vec![FakeStep::Gate(g.clone())]);
        let e = r.push("x");
        r.sup.start();
        wait_until("engine ran", || !r.engine.contexts.lock().is_empty()).await;
        let turn = r.sup.active_turn(BOT).unwrap();
        assert!(!r.sup.screen_locked_for(&turn));
        // The status read fails: locked until a read succeeds again.
        r.helper.push_reply(
            "status",
            Err(HelperError::HelperUnavailable("guest silent".into())),
        );
        assert!(r.sup.refresh_vm_status(BOT, "vm_1").await.is_none());
        assert!(r.sup.screen_locked_for(&turn));
        assert!(r.sup.refresh_vm_status(BOT, "vm_1").await.is_some());
        assert!(!r.sup.screen_locked_for(&turn));
        // No status of this VM at all: locked.
        r.sup.vm_links.lock().clear();
        assert!(r.sup.screen_locked_for(&turn));
        g.notify_one();
        wait_until("done", || r.state(&e.id) == InboxState::Done).await;
    }

    /// Review M3: a VM bot's Input Monitoring block lifts when its guest does not report the
    /// field (the guest counts it granted, as `ensure_running` does). The host keeps its rule
    /// that a status without the field never lifts it.
    #[tokio::test(start_paused = true)]
    async fn vm_input_monitoring_block_lifts_without_the_field() {
        let r = rig_with(|b| b.workspace = vm_ws(), |_| {});
        let no_im = json!({"accessibility": true, "screenRecording": true});
        r.helper.set_status(no_im.clone());
        r.helper
            .set_vm_status("vm_1", json!({"inputMonitoring": false}));
        r.sup.start();
        r.sup.set_status(
            BOT,
            BotStatus::Blocked,
            Some("input monitoring permission missing".into()),
        );
        tokio::time::sleep(HELPER_PROBE_EVERY * 2 + Duration::from_secs(1)).await;
        assert_eq!(r.bot().status, BotStatus::Blocked, "reported missing");
        r.helper.set_vm_status("vm_1", no_im.clone());
        tokio::time::sleep(HELPER_PROBE_EVERY + Duration::from_secs(1)).await;
        wait_until("idle", || r.bot().status == BotStatus::Idle).await;
        // The same status on the host does not lift a session bot's block.
        let host = rig();
        host.helper.set_status(no_im);
        host.sup.start();
        host.sup.set_status(
            BOT,
            BotStatus::Blocked,
            Some("input monitoring permission missing".into()),
        );
        tokio::time::sleep(HELPER_PROBE_EVERY * 2 + Duration::from_secs(1)).await;
        assert_eq!(host.bot().status, BotStatus::Blocked);
    }

    /// A VM that is not installed fails the entry once (no retry loop); the bot is not blocked.
    #[tokio::test(start_paused = true)]
    async fn uninstalled_vm_fails_the_entry() {
        let r = rig_with(|b| b.workspace = vm_ws(), |_| {});
        r.helper.push_reply(
            "vm_status",
            vm_running(|v| {
                v["state"] = json!("created");
                v["installed"] = json!(false);
            }),
        );
        let e = r.push("x");
        r.sup.start();
        wait_until("failed", || r.state(&e.id) == InboxState::Failed).await;
        wait_until("idle", || r.bot().status == BotStatus::Idle).await;
        assert!(r.engine.contexts.lock().is_empty());
        assert!(r.helper.calls_for("vm_start").is_empty());
    }

    /// The session's takeover pauses the session bot only; the VM's takeover pauses the VM
    /// bot only, and its idle clock resumes it while the session stays busy.
    #[tokio::test(start_paused = true)]
    async fn vm_status_applies_only_to_its_bot() {
        let r = rig();
        let mut b = test_bot();
        b.id = BOT_B.into();
        b.name = "Bea".into();
        b.home_thread_id = "thread_b".into();
        b.workspace = vm_ws();
        r.store.create_bot(&b).unwrap();
        r.helper.push_reply("vm_status", vm_running(|_| {}));
        r.helper.set_vm_status("vm_1", json!({"bootId": "g1"}));
        let (a, b) = {
            let (_a, _b, _ga, _gb) = two_turns(&r).await;
            (_a, _b)
        };
        wait_until("vm ready", || b.vm_ready.load(Ordering::SeqCst)).await;
        let now = r.sup.now_ms();
        r.helper
            .set_status(json!({"takeover": true, "lastUserEventMs": now}));
        tokio::time::sleep(Duration::from_secs(1)).await;
        assert!(
            a.paused.load(Ordering::SeqCst),
            "session takeover pauses the session bot"
        );
        assert!(!b.paused.load(Ordering::SeqCst), "and never the VM bot");
        // The user keeps the session busy (events in the future of the test clock).
        r.helper
            .set_status(json!({"takeover": false, "lastUserEventMs": now + 3_600_000}));
        let now = r.sup.now_ms();
        r.helper.set_vm_status(
            "vm_1",
            json!({"bootId": "g1", "takeover": true, "lastUserEventMs": now}),
        );
        tokio::time::sleep(Duration::from_secs(1)).await;
        assert!(
            b.paused.load(Ordering::SeqCst),
            "the VM's takeover pauses the VM bot"
        );
        let bot_b = r.store.get_bot(BOT_B).unwrap().unwrap();
        assert_eq!(bot_b.status, BotStatus::Paused);
        // The paused banner went to the guest.
        let last = calls_in(&r, "set_banner", &vm_ws()).pop().unwrap();
        assert_eq!(last.args["state"], "paused");
        // Idle in the VM for 120 s: the VM bot resumes, the session bot stays paused.
        tokio::time::sleep(Duration::from_secs(AUTO_RESUME_IDLE_SECS + 2)).await;
        wait_until("vm bot resumed", || !b.paused.load(Ordering::SeqCst)).await;
        assert!(a.paused.load(Ordering::SeqCst));
        // The resume acknowledged the VM's events: the same takeover does not pause it again.
        tokio::time::sleep(Duration::from_secs(2)).await;
        assert!(!b.paused.load(Ordering::SeqCst));
        // A new guest boot id resyncs the guest's banners.
        let resets = calls_in(&r, "reset_banners", &vm_ws()).len();
        r.helper.set_vm_status(
            "vm_1",
            json!({"bootId": "g2", "takeover": false, "lastUserEventMs": now}),
        );
        tokio::time::sleep(Duration::from_secs(1)).await;
        assert_eq!(calls_in(&r, "reset_banners", &vm_ws()).len(), resets + 1);
        assert_eq!(
            calls_in(&r, "set_banner", &vm_ws()).pop().unwrap().args["state"],
            "running"
        );
        // Host banners only ever named the session bot.
        for req in calls_in(&r, "set_banner", &BotWorkspace::Session) {
            assert_eq!(req.args["botId"], BOT, "{}", req.args);
        }
    }
}
