//! Test doubles: recording host, scripted helper and scripted turn engine.
#![allow(dead_code)] // consumed by the runtime tasks that follow

use std::collections::{HashMap, VecDeque};
use std::path::Path;
use std::sync::atomic::{AtomicI64, AtomicUsize, Ordering};
use std::sync::{Arc, Weak};
use std::time::Duration;

use parking_lot::Mutex;
use serde_json::{Value, json};

use crate::BotsRuntime;
use crate::approvals::{Approvals, CardAnswer};
use crate::computer::{
    CONTROL_INSPECT, CONTROL_STATUS, HelperClient, HelperError, HelperRequest, HelperResponse,
};
use crate::host::{BotEvent, BotHost, CardRequest, HomeTurn, TurnPoll};
use crate::model::{Bot, BotEngine, BotLimits, BotMode, BotPolicy, BotStatus, BotWorkspace};
use crate::paths::BotPaths;
use crate::screen::ScreenSlots;
use crate::store::BotStore;
use crate::supervisor::SupervisorConfig;
use crate::supervisor::{ActiveTurn, BotSupervisor, TurnContext, TurnEngine, TurnOutcome};

/// Records every call; turn outcomes are scripted through `set_poll`.
#[derive(Default)]
pub struct FakeHost {
    pub approvals: Arc<Approvals>,
    pub cards: Mutex<Vec<CardRequest>>,
    /// Runs inside `open_card`, before the card is recorded (tests look at the bot then).
    #[allow(clippy::type_complexity)]
    pub on_open: Mutex<Option<Box<dyn Fn(&CardRequest) + Send + Sync>>>,
    pub closed: Mutex<Vec<(String, String, CardAnswer)>>,
    pub turns: Mutex<Vec<HomeTurn>>,
    pub reports: Mutex<Vec<(String, String)>>,
    pub events: Mutex<Vec<BotEvent>>,
    pub cancelled: Mutex<Vec<String>>,
    pub archived: Mutex<Vec<String>>,
    /// `(bot id, work dir)` of every home thread created.
    pub created: Mutex<Vec<(String, std::path::PathBuf)>>,
    /// `(thread id, mode, engine)` of every `set_thread_engine`.
    pub engine_updates: Mutex<Vec<(String, BotMode, BotEngine)>>,
    polls: Mutex<HashMap<String, TurnPoll>>,
    next_thread: AtomicUsize,
}

impl FakeHost {
    pub fn new(approvals: Arc<Approvals>) -> Self {
        Self {
            approvals,
            ..Self::default()
        }
    }

    /// Simulates the user answering the card in the thread it was opened in; false when it
    /// is not a pending bot card.
    pub fn answer_card(&self, request_id: &str, approved: bool, text: Option<&str>) -> bool {
        let thread = self
            .cards
            .lock()
            .iter()
            .find(|c| c.request_id == request_id)
            .map(|c| c.thread_id.clone())
            .unwrap_or_default();
        self.answer_card_in(&thread, request_id, approved, text)
    }

    /// Simulates the user answering the card from `thread_id`.
    pub fn answer_card_in(
        &self,
        thread_id: &str,
        request_id: &str,
        approved: bool,
        text: Option<&str>,
    ) -> bool {
        self.approvals
            .resolve(thread_id, request_id, approved, text)
    }

    pub fn set_poll(&self, thread_id: &str, poll: TurnPoll) {
        self.polls.lock().insert(thread_id.to_string(), poll);
    }
}

impl BotHost for FakeHost {
    fn create_home_thread(&self, bot: &Bot, work_dir: &Path) -> Result<String, String> {
        self.created
            .lock()
            .push((bot.id.clone(), work_dir.to_path_buf()));
        Ok(format!(
            "thread_{}",
            self.next_thread.fetch_add(1, Ordering::SeqCst)
        ))
    }
    fn set_thread_engine(
        &self,
        thread_id: &str,
        mode: BotMode,
        engine: &BotEngine,
    ) -> Result<(), String> {
        self.engine_updates
            .lock()
            .push((thread_id.to_string(), mode, engine.clone()));
        Ok(())
    }
    fn archive_thread(&self, thread_id: &str) -> Result<(), String> {
        self.archived.lock().push(thread_id.to_string());
        Ok(())
    }
    fn start_home_turn(&self, turn: HomeTurn) -> Result<(), String> {
        // A new turn starts Running. A test scripts its outcome with `set_poll` AFTER the
        // start; a state set before the start is overwritten.
        self.polls
            .lock()
            .insert(turn.thread_id.clone(), TurnPoll::Running);
        self.turns.lock().push(turn);
        Ok(())
    }
    fn poll_turn(&self, thread_id: &str, _run_id: &str) -> TurnPoll {
        self.polls
            .lock()
            .get(thread_id)
            .cloned()
            .unwrap_or(TurnPoll::Running)
    }
    fn current_run_id(&self, thread_id: &str) -> Option<String> {
        self.turns
            .lock()
            .iter()
            .rev()
            .find(|t| t.thread_id == thread_id)
            .map(|t| t.run_id.clone())
    }
    fn cancel_turn(&self, thread_id: &str) {
        self.cancelled.lock().push(thread_id.to_string());
        self.polls
            .lock()
            .insert(thread_id.to_string(), TurnPoll::Cancelled);
    }
    fn post_report(&self, thread_id: &str, text: &str) {
        self.reports
            .lock()
            .push((thread_id.to_string(), text.to_string()));
    }
    fn open_card(&self, card: &CardRequest) -> Result<(), String> {
        if let Some(hook) = self.on_open.lock().as_ref() {
            hook(card);
        }
        self.cards.lock().push(card.clone());
        Ok(())
    }
    fn close_card(&self, thread_id: &str, request_id: &str, answer: CardAnswer) {
        self.closed
            .lock()
            .push((thread_id.to_string(), request_id.to_string(), answer));
    }
    fn publish(&self, ev: BotEvent) {
        self.events.lock().push(ev);
    }
}

/// Scripted helper: queued replies per tool, call log, editable status payload.
pub struct FakeHelper {
    replies: Mutex<HashMap<String, VecDeque<Result<HelperResponse, HelperError>>>>,
    calls: Mutex<Vec<HelperRequest>>,
    status: Mutex<Value>,
    /// Per VM id, the `status` of that VM workspace (P4); a VM without one answers the
    /// session's.
    vm_status: Mutex<HashMap<String, Value>>,
    last_inspect: Mutex<Option<Result<HelperResponse, HelperError>>>,
}

impl Default for FakeHelper {
    fn default() -> Self {
        Self {
            replies: Mutex::default(),
            calls: Mutex::default(),
            status: Mutex::new(json!({})),
            vm_status: Mutex::default(),
            last_inspect: Mutex::default(),
        }
    }
}

impl FakeHelper {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn push_reply(&self, tool: &str, reply: Result<HelperResponse, HelperError>) {
        self.replies
            .lock()
            .entry(tool.to_string())
            .or_default()
            .push_back(reply);
    }

    pub fn set_status(&self, status: Value) {
        *self.status.lock() = status;
    }

    /// The `status` answered for the VM workspace `vm_id`.
    pub fn set_vm_status(&self, vm_id: &str, status: Value) {
        self.vm_status.lock().insert(vm_id.to_string(), status);
    }

    /// Every call's tool, in order.
    pub fn tools(&self) -> Vec<String> {
        self.calls.lock().iter().map(|r| r.tool.clone()).collect()
    }

    pub fn call_count(&self) -> usize {
        self.calls.lock().len()
    }

    pub fn calls_for(&self, tool: &str) -> Vec<HelperRequest> {
        self.calls
            .lock()
            .iter()
            .filter(|r| r.tool == tool)
            .cloned()
            .collect()
    }

    pub fn ok_response(id: &str, result: Value) -> HelperResponse {
        HelperResponse {
            id: id.to_string(),
            ok: true,
            result: Some(result),
            screenshot_jpeg_b64: None,
            thumb_jpeg_b64: None,
            duration_ms: Some(1),
            error: None,
        }
    }
}

#[async_trait::async_trait]
impl HelperClient for FakeHelper {
    async fn call(&self, req: HelperRequest) -> Result<HelperResponse, HelperError> {
        let id = req.id.clone();
        let tool = req.tool.clone();
        let vm = match &req.workspace {
            BotWorkspace::Vm { vm_id } => Some(vm_id.clone()),
            BotWorkspace::Session => None,
        };
        self.calls.lock().push(req);
        let mut scripted = self
            .replies
            .lock()
            .get_mut(&tool)
            .and_then(VecDeque::pop_front);
        // `inspect` runs again after an approved card: with its queue empty, the last scripted
        // reply answers again (the target did not change meanwhile).
        if tool == CONTROL_INSPECT {
            match &scripted {
                Some(r) => *self.last_inspect.lock() = Some(r.clone()),
                None => scripted = self.last_inspect.lock().clone(),
            }
        }
        if let Some(r) = scripted {
            return r.map(|mut resp| {
                resp.id = id;
                resp
            });
        }
        if tool == CONTROL_STATUS {
            let vm_status = vm.and_then(|v| self.vm_status.lock().get(&v).cloned());
            let status = vm_status.unwrap_or_else(|| self.status.lock().clone());
            return Ok(Self::ok_response(&id, status));
        }
        Ok(Self::ok_response(&id, json!({})))
    }
}

/// One step of a scripted turn. Every wait gives up with `Interrupted` on cancel.
pub enum FakeStep {
    Sleep(Duration),
    /// Sleeps without looking at the cancel token (a stuck engine).
    SleepIgnoringCancel(Duration),
    /// Panics inside the engine.
    Panic,
    /// Pauses the active turn clock (as an approval card wait does).
    PauseClock,
    ResumeClock,
    /// Waits until the test calls `notify_one` on the gate.
    Gate(Arc<tokio::sync::Notify>),
    Outcome(TurnOutcome),
}

/// Turn engine that plays one queued script per turn (empty queue: `Done { "ok" }`),
/// records every context and the highest number of turns it ran at once.
#[derive(Default)]
pub struct FakeEngine {
    scripts: Mutex<VecDeque<Vec<FakeStep>>>,
    pub contexts: Mutex<Vec<TurnContext>>,
    running: AtomicUsize,
    pub max_running: AtomicUsize,
    supervisor: Mutex<Weak<BotSupervisor>>,
}

impl FakeEngine {
    pub fn new() -> Arc<Self> {
        Arc::new(Self::default())
    }

    /// Lets clock steps reach the supervisor's `ActiveTurn`.
    pub fn attach(&self, sup: &Arc<BotSupervisor>) {
        *self.supervisor.lock() = Arc::downgrade(sup);
    }

    pub fn script(&self, steps: Vec<FakeStep>) {
        self.scripts.lock().push_back(steps);
    }

    pub fn bodies(&self) -> Vec<String> {
        self.contexts
            .lock()
            .iter()
            .map(|c| c.entry.body.clone())
            .collect()
    }

    fn turn(&self, bot_id: &str) -> Option<Arc<ActiveTurn>> {
        self.supervisor.lock().upgrade()?.active_turn(bot_id)
    }

    async fn play(&self, ctx: &TurnContext, steps: Vec<FakeStep>) -> TurnOutcome {
        for step in steps {
            match step {
                FakeStep::Sleep(d) => {
                    tokio::select! {
                        () = tokio::time::sleep(d) => {}
                        () = ctx.cancel.cancelled() => return TurnOutcome::Interrupted,
                    }
                }
                FakeStep::SleepIgnoringCancel(d) => tokio::time::sleep(d).await,
                FakeStep::Panic => panic!("fake engine panic"),
                FakeStep::PauseClock => {
                    if let Some(t) = self.turn(&ctx.bot.id) {
                        t.clock.pause();
                    }
                }
                FakeStep::ResumeClock => {
                    if let Some(t) = self.turn(&ctx.bot.id) {
                        t.clock.resume();
                    }
                }
                FakeStep::Gate(gate) => {
                    tokio::select! {
                        () = gate.notified() => {}
                        () = ctx.cancel.cancelled() => return TurnOutcome::Interrupted,
                    }
                }
                FakeStep::Outcome(o) => return o,
            }
        }
        TurnOutcome::Done {
            report: "ok".into(),
        }
    }
}

#[async_trait::async_trait]
impl TurnEngine for FakeEngine {
    async fn run_turn(&self, ctx: TurnContext) -> TurnOutcome {
        let now = self.running.fetch_add(1, Ordering::SeqCst) + 1;
        self.max_running.fetch_max(now, Ordering::SeqCst);
        self.contexts.lock().push(ctx.clone());
        let steps = self.scripts.lock().pop_front().unwrap_or_default();
        let out = self.play(&ctx, steps).await;
        self.running.fetch_sub(1, Ordering::SeqCst);
        out
    }
}

/// Bearer token the tests preset for their home thread's MCP route.
pub const TEST_MCP_TOKEN: &str = "test-mcp-token";

/// A `BotsRuntime` over fakes, with the fakes kept for assertions. The supervisor is not
/// started; `engine` is registered as `"provider"`.
pub struct TestRuntime {
    pub rt: BotsRuntime,
    pub helper: Arc<FakeHelper>,
    pub host: Arc<FakeHost>,
    pub engine: Arc<FakeEngine>,
    /// Milliseconds added to the supervisor's wall clock (`now`), to move time forward.
    pub clock_skew_ms: Arc<AtomicI64>,
}

/// Supervised provider bot with the given id and home thread.
pub fn test_bot(id: &str, thread_id: &str) -> Bot {
    Bot {
        id: id.into(),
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
        home_thread_id: thread_id.into(),
        status: BotStatus::Idle,
        status_reason: None,
        created_at: 1,
        updated_at: 1,
    }
}

/// A vault that holds nothing and accepts every write (the channel hub of [`runtime`]).
struct EmptyVault;

impl crate::channels::SecretVault for EmptyVault {
    fn get(&self, _name: &str) -> Result<Option<String>, String> {
        Ok(None)
    }
    fn put(&self, _name: &str, _value: &str, _description: &str) -> Result<(), String> {
        Ok(())
    }
    fn delete(&self, _name: &str) -> Result<(), String> {
        Ok(())
    }
}

/// Runtime with its store in `dir` and bot folders under `dir/bots`.
pub fn runtime(dir: &Path) -> TestRuntime {
    let fs = Arc::new(fondation_store::FondationStore::open(dir).expect("open store"));
    let ledger = Arc::new(crate::engine_native::cost::CostLedger::new(fs.clone()));
    let store = Arc::new(BotStore::new(fs));
    let helper = Arc::new(FakeHelper::new());
    let approvals = Arc::new(Approvals::new());
    let host = Arc::new(FakeHost::new(approvals.clone()));
    let paths = BotPaths::new(dir.join("bots"));
    let engine = FakeEngine::new();
    let mut engines: HashMap<&'static str, Arc<dyn TurnEngine>> = HashMap::new();
    engines.insert("provider", engine.clone());
    let clock_skew_ms = Arc::new(AtomicI64::new(0));
    let skew = clock_skew_ms.clone();
    let config = SupervisorConfig {
        keep_awake: Arc::new(|| None),
        now: Arc::new(move || chrono::Utc::now().timestamp_millis() + skew.load(Ordering::SeqCst)),
        ..SupervisorConfig::default()
    };
    let supervisor = BotSupervisor::new(
        store.clone(),
        helper.clone(),
        host.clone(),
        approvals.clone(),
        paths.clone(),
        engines.clone(),
        config,
    );
    engine.attach(&supervisor);
    let channels = crate::channels::hub::ChannelHub::new(crate::channels::hub::ChannelDeps {
        store: store.fondation().clone(),
        sink: Arc::new(crate::api::RuntimeInboxSink::from_parts(
            store.clone(),
            &supervisor,
        )),
        vault: Arc::new(EmptyVault),
        helper: helper.clone(),
        // Nothing listens there: no test reaches Telegram through this runtime.
        telegram_api_url: "http://127.0.0.1:9".into(),
        imessage_supported: false,
    });
    let team = Arc::new(crate::team::TeamService::new(
        store.fondation().clone(),
        store.clone(),
        Arc::new(crate::team::DetachedTeamHost),
    ));
    supervisor.set_team(team.clone());
    TestRuntime {
        rt: BotsRuntime {
            store,
            helper: helper.clone(),
            supervisor,
            engines,
            host: host.clone(),
            paths,
            mcp_tokens: Arc::new(crate::McpTokens::new()),
            approvals,
            screens: Arc::new(ScreenSlots::new()),
            ledger,
            channels,
            team,
        },
        helper,
        host,
        engine,
        clock_skew_ms,
    }
}

/// Stands in for the daemon's keep-awake guard: kills its process when dropped.
#[cfg(unix)]
pub(crate) struct ChildGuard(pub(crate) std::process::Child);

#[cfg(unix)]
impl Drop for ChildGuard {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn fake_host_answers_pending_card() {
        let approvals = Arc::new(Approvals::new());
        let host = FakeHost::new(approvals.clone());
        host.set_poll("t", TurnPoll::Done { report: None });
        assert_eq!(host.poll_turn("t", "r"), TurnPoll::Done { report: None });
        host.start_home_turn(HomeTurn {
            thread_id: "t".into(),
            run_id: "r2".into(),
            text: String::new(),
            sender: None,
            system_notes: vec![],
            mode: crate::model::BotMode::Auto,
        })
        .unwrap();
        assert_eq!(host.poll_turn("t", "r2"), TurnPoll::Running);
        let token = tokio_util::sync::CancellationToken::new();
        let pending = approvals.register("b", "t", "botreq_x");
        let waiter = tokio::spawn(async move {
            pending
                .wait(std::time::Duration::from_secs(5), &token)
                .await
        });
        assert!(!host.answer_card_in("other", "botreq_x", true, None));
        assert!(host.answer_card_in("t", "botreq_x", true, None));
        assert_eq!(waiter.await.unwrap(), CardAnswer::Once);
    }

    #[tokio::test]
    async fn fake_helper_status_is_editable() {
        let h = FakeHelper::new();
        h.set_status(json!({"x": 1}));
        let r = HelperRequest {
            id: "r".into(),
            token: "t".into(),
            tool: CONTROL_STATUS.into(),
            args: json!({}),
            workspace: crate::model::BotWorkspace::Session,
        };
        let out = h.call(r).await.unwrap();
        assert_eq!(out.result, Some(json!({"x": 1})));
        assert_eq!(h.calls_for(CONTROL_STATUS).len(), 1);
    }

    #[tokio::test]
    async fn fake_helper_scripts_and_counts() {
        let h = FakeHelper::new();
        h.push_reply("click", Err(HelperError::Stopped));
        let req = |tool: &str| HelperRequest {
            id: "r".into(),
            token: "t".into(),
            tool: tool.into(),
            args: json!({}),
            workspace: crate::model::BotWorkspace::Session,
        };
        assert_eq!(
            h.call(req("click")).await.unwrap_err(),
            HelperError::Stopped
        );
        assert!(h.call(req("click")).await.unwrap().ok);
        assert_eq!(h.call_count(), 2);
    }
}
