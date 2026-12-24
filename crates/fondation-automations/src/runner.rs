//! Watcher, tick, night runner and restart recovery (SPEC section 4).

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use parking_lot::Mutex;
use tokio::task::JoinSet;

use crate::error::{AutomationsError, AutomationsResult};
use crate::host::{
    AgentHandle, AgentPoll, Deps, FixRequest, ListedIssue, PrRequest, ProjectInfo, ProjectKind,
};
use crate::model::*;
use crate::places::{MAX_WAITING, Place, Places};
use crate::report::{self, ReportInput};
use crate::store::{AutomationStore, FoundIssue};
use crate::summary::{self, FixSummary, SummaryStatus};
use crate::window;

/// Runs `f` on the blocking pool (git, gh, provider dispatch, PDF render).
async fn blocking<T: Send + 'static>(f: impl FnOnce() -> T + Send + 'static) -> T {
    match tokio::task::spawn_blocking(f).await {
        Ok(v) => v,
        Err(e) => std::panic::resume_unwind(e.into_panic()),
    }
}

/// Stop switch of one night.
pub struct RunControl {
    pub run_id: String,
    stop: AtomicBool,
}

impl RunControl {
    fn stopped(&self) -> bool {
        self.stop.load(Ordering::SeqCst)
    }
}

#[derive(Debug, Clone, Copy, Default)]
pub struct RunOptions {
    /// Started from "Run now" (ignores `enabled`).
    pub manual: bool,
    /// Ignore the night window (tests, "Run now").
    pub ignore_window: bool,
    /// Stop after this many issues.
    pub limit: Option<usize>,
}

enum TurnEnd {
    Done(String),
    Failed(String),
    TimedOut,
    /// Nobody answered a card of the turn within the time limit of the issue.
    NoAnswer,
    Stopped,
}

pub struct AutomationsRuntime {
    pub store: AutomationStore,
    pub deps: Deps,
    active: Mutex<HashMap<String, Arc<RunControl>>>,
    places: Arc<Places>,
    last_watch_ms: Mutex<Option<i64>>,
}

/// `auto/<n>-<slug>` from the issue title (ASCII, at most five words).
pub fn branch_name(number: u64, title: &str) -> String {
    let words: Vec<String> = title
        .split(|c: char| !c.is_ascii_alphanumeric())
        .filter(|w| !w.is_empty())
        .take(5)
        .map(|w| w.to_ascii_lowercase())
        .collect();
    if words.is_empty() {
        format!("auto/{number}")
    } else {
        format!("auto/{number}-{}", words.join("-"))
    }
}

fn safe_segment(s: &str) -> String {
    s.chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' || c == '_' {
                c
            } else {
                '_'
            }
        })
        .collect()
}

impl AutomationsRuntime {
    pub fn new(store: AutomationStore, deps: Deps) -> Arc<Self> {
        Arc::new(Self {
            store,
            deps,
            active: Mutex::new(HashMap::new()),
            places: Places::new(),
            last_watch_ms: Mutex::new(None),
        })
    }

    pub fn now_ms(&self) -> i64 {
        self.deps.clock.now_ms()
    }

    pub fn is_active(&self, automation_id: &str) -> bool {
        self.active.lock().contains_key(automation_id)
    }

    pub fn active_run(&self, automation_id: &str) -> Option<String> {
        self.active
            .lock()
            .get(automation_id)
            .map(|c| c.run_id.clone())
    }

    /// Folder of one night: `<data>/automations/<id>/<run>`.
    pub fn run_dir(&self, automation_id: &str, run_id: &str) -> PathBuf {
        self.deps
            .data_root
            .join(safe_segment(automation_id))
            .join(safe_segment(run_id))
    }

    // ── Create ──

    pub fn create(
        &self,
        template: AutomationTemplate,
        name: Option<String>,
        scope: Option<Scope>,
        trigger: Option<Trigger>,
        settings: Option<Settings>,
    ) -> AutomationsResult<Automation> {
        let info = crate::templates::info(template);
        if !info.available {
            return Err(AutomationsError::Invalid(format!(
                "{} is coming soon",
                info.name
            )));
        }
        let now = self.now_ms();
        let a = Automation {
            id: new_id("aut"),
            template,
            name: name
                .map(|n| n.trim().to_string())
                .filter(|n| !n.is_empty())
                .unwrap_or_else(|| info.name.to_string()),
            enabled: true,
            scope: scope.unwrap_or_default(),
            trigger: trigger.unwrap_or_default(),
            settings: settings.unwrap_or_default(),
            created_at: now,
            updated_at: now,
        };
        validate(&a)?;
        self.store.create(&a)?;
        Ok(a)
    }

    // ── Restart recovery ──

    /// A night left `running` by a previous daemon: interrupted, its running item failed, the
    /// issue back at the front when tries remain. The next tick starts a new night if the
    /// window is still open.
    pub fn recover(&self) -> AutomationsResult<usize> {
        let now = self.now_ms();
        let runs = self.store.running_runs()?;
        for mut run in runs.iter().cloned() {
            let max_tries = self
                .store
                .get(&run.automation_id)?
                .map(|a| a.settings.max_tries)
                .unwrap_or(DEFAULT_MAX_TRIES);
            for mut item in self.store.run_items(&run.id)? {
                if !item.status.is_open() {
                    continue;
                }
                item.status = ItemStatus::Failed;
                item.ended_at = Some(now);
                item.duration_ms = item.started_at.map(|s| now - s);
                item.log.push_str("Interrupted by a daemon restart.\n");
                self.store.update_item(&item)?;
                if let Some(q) =
                    self.store
                        .queue_item(&run.automation_id, &item.project_id, item.number)?
                    && q.attempts < max_tries
                {
                    self.store
                        .requeue_front(&run.automation_id, &item.project_id, item.number)?;
                }
            }
            run.status = RunStatus::Interrupted;
            run.stop_reason = Some(StopReason::Interrupted);
            run.ended_at = Some(now);
            self.store.update_run(&run)?;
        }
        Ok(runs.len())
    }

    // ── Watcher ──

    /// Collects the open labeled issues of the automation's projects into its queue.
    pub async fn collect(&self, automation_id: &str) -> AutomationsResult<(usize, usize)> {
        let a = self.store.require(automation_id)?;
        let issues = Arc::clone(&self.deps.issues);
        let label = a.settings.label.clone();
        let scope = a.scope.clone();
        let (scanned, found) = blocking(move || {
            let mut scanned = Vec::new();
            let mut found: Vec<FoundIssue> = Vec::new();
            for p in issues
                .projects()
                .into_iter()
                .filter(|p| scope.includes(&p.id))
            {
                match issues.labeled_issues(&p, &label) {
                    Ok(list) => {
                        scanned.push(p.id.clone());
                        found.extend(list);
                    }
                    Err(e) => {
                        tracing::warn!(project = %p.id, error = %e, "automation_watch_failed")
                    }
                }
            }
            (scanned, found)
        })
        .await;
        self.store.drop_out_of_scope(&a)?;
        self.store
            .merge_found(&a.id, &scanned, &found, self.now_ms())
    }

    pub async fn collect_all(&self) {
        *self.last_watch_ms.lock() = Some(self.now_ms());
        let Ok(list) = self.store.list() else { return };
        for a in list.into_iter().filter(|a| a.enabled) {
            if let Err(e) = self.collect(&a.id).await {
                tracing::warn!(automation = %a.id, error = %e, "automation_collect_failed");
            }
        }
    }

    /// The Issues tab just fetched `list`: labeled open issues join the queues. The list is
    /// capped per project, so nothing leaves a queue from here.
    pub fn ingest_listed(&self, list: &[ListedIssue]) -> AutomationsResult<usize> {
        let mut added = 0;
        for a in self.store.list()?.into_iter().filter(|a| a.enabled) {
            let found: Vec<FoundIssue> = list
                .iter()
                .filter(|i| i.open && a.scope.includes(&i.project_id))
                .filter(|i| {
                    i.labels
                        .iter()
                        .any(|l| l.eq_ignore_ascii_case(&a.settings.label))
                })
                .map(|i| FoundIssue {
                    project_id: i.project_id.clone(),
                    project_name: i.project_name.clone(),
                    number: i.number,
                    title: i.title.clone(),
                    url: i.url.clone(),
                })
                .collect();
            if !found.is_empty() {
                added += self.store.merge_found(&a.id, &[], &found, self.now_ms())?.0;
            }
        }
        Ok(added)
    }

    /// When the last watcher pass started (`None`: never since the daemon started).
    pub fn last_watch_ms(&self) -> Option<i64> {
        *self.last_watch_ms.lock()
    }

    // ── Tick ──

    /// Called by the daemon's scheduler loop. `fixed_due(trigger, last_start_ms)` is the
    /// scheduler's own fixed-time rule; a night also starts on the first tick inside the window
    /// when none started since the window opened (daemon restarted, Mac woke up late), or when
    /// the last one emptied the queue and new issues arrived.
    pub fn tick(self: &Arc<Self>, fixed_due: &dyn Fn(&Trigger, Option<i64>) -> bool) {
        let now = self.now_ms();
        let watch_due = self
            .last_watch_ms
            .lock()
            .is_none_or(|l| now - l >= self.deps.watch_interval.as_millis() as i64);
        if watch_due {
            *self.last_watch_ms.lock() = Some(now);
            let me = Arc::clone(self);
            tokio::spawn(async move { me.collect_all().await });
        }
        let Ok(list) = self.store.list() else { return };
        for a in list {
            if self.should_start(&a, fixed_due) {
                let _ = self.start_run(&a.id, RunOptions::default());
            }
        }
    }

    pub fn should_start(
        &self,
        a: &Automation,
        fixed_due: &dyn Fn(&Trigger, Option<i64>) -> bool,
    ) -> bool {
        if !a.enabled || self.store.stopped() || self.is_active(&a.id) {
            return false;
        }
        if self
            .store
            .queue(&a.id, true)
            .map(|q| q.is_empty())
            .unwrap_or(true)
        {
            return false;
        }
        let last = self
            .store
            .runs(&a.id, 1)
            .ok()
            .and_then(|r| r.into_iter().next());
        let Some((start, _)) = window::window_at(&a.trigger, self.deps.clock.now_local()) else {
            return false;
        };
        if fixed_due(&a.trigger, last.as_ref().map(|r| r.started_at)) {
            return true;
        }
        let start_ms = self.deps.clock.local_to_ms(start);
        match last {
            None => true,
            Some(r) if r.started_at < start_ms => true,
            Some(r) => matches!(
                r.stop_reason,
                Some(StopReason::QueueEmpty) | Some(StopReason::Interrupted)
            ),
        }
    }

    // ── Stop ──

    pub fn stop_all(&self) -> AutomationsResult<()> {
        self.store.set_stopped(true, self.now_ms())?;
        for c in self.active.lock().values() {
            c.stop.store(true, Ordering::SeqCst);
        }
        Ok(())
    }

    pub fn resume_all(&self) -> AutomationsResult<()> {
        self.store.set_stopped(false, self.now_ms())
    }

    pub fn stop(&self, automation_id: &str) {
        if let Some(c) = self.active.lock().get(automation_id) {
            c.stop.store(true, Ordering::SeqCst);
        }
    }

    // ── Night ──

    /// Starts a night in the background; its run id.
    pub fn start_run(
        self: &Arc<Self>,
        automation_id: &str,
        opts: RunOptions,
    ) -> AutomationsResult<String> {
        let (run, control) = self.begin_run(automation_id, opts)?;
        let me = Arc::clone(self);
        let id = run.id.clone();
        tokio::spawn(async move { me.drive(run, control, opts).await });
        Ok(id)
    }

    /// Runs a night to its end (tests, the sample report).
    pub async fn run_to_end(
        self: &Arc<Self>,
        automation_id: &str,
        opts: RunOptions,
    ) -> AutomationsResult<Run> {
        let (run, control) = self.begin_run(automation_id, opts)?;
        let id = run.id.clone();
        self.drive(run, control, opts).await;
        self.store
            .get_run(&id)?
            .ok_or_else(|| AutomationsError::NotFound(id))
    }

    fn begin_run(
        &self,
        automation_id: &str,
        opts: RunOptions,
    ) -> AutomationsResult<(Run, Arc<RunControl>)> {
        let a = self.store.require(automation_id)?;
        if self.store.stopped() {
            return Err(AutomationsError::Conflict(
                "Automations are stopped. Resume them first.".into(),
            ));
        }
        if !a.enabled && !opts.manual {
            return Err(AutomationsError::Conflict("This automation is off.".into()));
        }
        let mut active = self.active.lock();
        if active.contains_key(automation_id) {
            return Err(AutomationsError::Conflict(
                "A night is already running for this automation.".into(),
            ));
        }
        let run = Run {
            id: new_id("arun"),
            automation_id: automation_id.to_string(),
            started_at: self.now_ms(),
            ended_at: None,
            status: RunStatus::Running,
            stop_reason: None,
            manual: opts.manual,
            spent_usd: 0.0,
            digest_seen: false,
        };
        self.store.insert_run(&run)?;
        let control = Arc::new(RunControl {
            run_id: run.id.clone(),
            stop: AtomicBool::new(false),
        });
        active.insert(automation_id.to_string(), Arc::clone(&control));
        Ok((run, control))
    }

    /// Spend of the other nights started in the current window.
    fn spent_tonight(&self, a: &Automation, run_id: &str) -> f64 {
        let Some((start, _)) = window::window_at(&a.trigger, self.deps.clock.now_local()) else {
            return 0.0;
        };
        let start_ms = self.deps.clock.local_to_ms(start);
        self.store
            .runs(&a.id, 50)
            .unwrap_or_default()
            .into_iter()
            .filter(|r| r.id != run_id && r.started_at >= start_ms)
            .map(|r| r.spent_usd)
            .sum()
    }

    async fn drive(self: &Arc<Self>, mut run: Run, control: Arc<RunControl>, opts: RunOptions) {
        let _awake = self.deps.hooks.keep_awake();
        let aid = run.automation_id.clone();
        if let Err(e) = self.collect(&aid).await {
            tracing::warn!(automation = %aid, error = %e, "automation_collect_failed");
        }
        let baseline = self
            .store
            .get(&aid)
            .ok()
            .flatten()
            .map(|a| self.spent_tonight(&a, &run.id))
            .unwrap_or(0.0);
        let mut processed = 0usize;
        // The issues of this night that are not ended: one at work, and those that wait for the
        // user.
        let mut open: JoinSet<RunItem> = JoinSet::new();
        let mut taken: HashSet<String> = HashSet::new();
        let reason = loop {
            while let Some(ended) = open.try_join_next() {
                self.count(&mut run, &mut taken, ended);
            }
            let next = self.next_issue(&run, &control, opts, baseline, processed, &taken);
            let (a, q) = match next {
                Ok(next) => next,
                Err(reason) => match open.join_next().await {
                    Some(ended) => {
                        self.count(&mut run, &mut taken, ended);
                        continue;
                    }
                    None => break reason,
                },
            };
            if open.len() > MAX_WAITING {
                if let Some(ended) = open.join_next().await {
                    self.count(&mut run, &mut taken, ended);
                }
                continue;
            }
            let Some(place) = self.places.try_start() else {
                tokio::select! {
                    _ = self.places.free() => {}
                    Some(ended) = open.join_next() => self.count(&mut run, &mut taken, ended),
                }
                continue;
            };
            processed += 1;
            taken.insert(q.key());
            let (me, night, control) = (Arc::clone(self), run.clone(), Arc::clone(&control));
            open.spawn(async move { me.process_issue(&a, &night, &q, &control, place).await });
        };
        run.status = RunStatus::Done;
        run.stop_reason = Some(reason);
        run.ended_at = Some(self.now_ms());
        let _ = self.store.update_run(&run);
        self.active.lock().remove(&aid);
        let digest = self.digest(&run);
        if digest.fixed + digest.failed + digest.blocked > 0 {
            self.deps.hooks.notify(&digest);
        }
        tracing::info!(automation = %aid, run = %run.id, reason = reason.as_str(), "automation_night_done");
    }

    /// The next issue to work on, or why the night starts no other one.
    fn next_issue(
        &self,
        run: &Run,
        control: &RunControl,
        opts: RunOptions,
        spent_before: f64,
        processed: usize,
        taken: &HashSet<String>,
    ) -> Result<(Automation, QueueItem), StopReason> {
        let a = self.store.get(&run.automation_id).ok().flatten();
        let a = a.ok_or(StopReason::Disabled)?;
        if control.stopped() || self.store.stopped() {
            return Err(StopReason::Stopped);
        }
        if !a.enabled && !opts.manual {
            return Err(StopReason::Disabled);
        }
        if !opts.ignore_window && !window::in_window(&a.trigger, self.deps.clock.now_local()) {
            return Err(StopReason::WindowEnd);
        }
        if !window::budget_allows(spent_before + run.spent_usd, a.settings.budget_usd) {
            return Err(StopReason::Budget);
        }
        if opts.limit.is_some_and(|l| processed >= l) {
            return Err(StopReason::Limit);
        }
        let queue = self.store.queue(&a.id, true).unwrap_or_default();
        match queue.into_iter().find(|q| !taken.contains(&q.key())) {
            Some(q) => Ok((a, q)),
            None => Err(StopReason::QueueEmpty),
        }
    }

    /// Adds an ended issue to its night.
    fn count(
        &self,
        run: &mut Run,
        taken: &mut HashSet<String>,
        ended: Result<RunItem, tokio::task::JoinError>,
    ) {
        match ended {
            Ok(item) => {
                run.spent_usd += item.cost_usd;
                taken.remove(&item.key());
                let _ = self.store.update_run(run);
            }
            // Still taken: the night does not start it again.
            Err(e) => tracing::error!(error = %e, "automation_item_ended_badly"),
        }
    }

    pub fn digest(&self, run: &Run) -> Digest {
        let items = self.store.run_items(&run.id).unwrap_or_default();
        let count = |s: ItemStatus| items.iter().filter(|i| i.status == s).count() as u32;
        Digest {
            run_id: run.id.clone(),
            automation_id: run.automation_id.clone(),
            automation_name: self
                .store
                .get(&run.automation_id)
                .ok()
                .flatten()
                .map(|a| a.name)
                .unwrap_or_default(),
            fixed: count(ItemStatus::Fixed),
            failed: count(ItemStatus::Failed),
            blocked: count(ItemStatus::Blocked),
            skipped: count(ItemStatus::Skipped),
            spent_usd: run.spent_usd,
            stop_reason: run.stop_reason,
        }
    }

    async fn wait_turn(
        &self,
        item: &mut RunItem,
        place: &mut Place,
        h: &AgentHandle,
        deadline_ms: i64,
        control: &RunControl,
    ) -> TurnEnd {
        loop {
            if control.stopped() || self.store.stopped() {
                let agent = Arc::clone(&self.deps.agent);
                let h = h.clone();
                blocking(move || agent.cancel(&h)).await;
                return TurnEnd::Stopped;
            }
            if self.now_ms() >= deadline_ms {
                let agent = Arc::clone(&self.deps.agent);
                let h = h.clone();
                blocking(move || agent.cancel(&h)).await;
                return if item.status == ItemStatus::Waiting {
                    TurnEnd::NoAnswer
                } else {
                    TurnEnd::TimedOut
                };
            }
            let agent = Arc::clone(&self.deps.agent);
            let hh = h.clone();
            let poll = blocking(move || agent.poll(&hh)).await;
            self.show_waiting(item, place, poll == AgentPoll::Waiting);
            match poll {
                AgentPoll::Running | AgentPoll::Waiting => {
                    tokio::time::sleep(self.deps.poll_interval).await
                }
                AgentPoll::Done(m) => return TurnEnd::Done(m),
                AgentPoll::Failed(e) => return TurnEnd::Failed(e),
            }
        }
    }

    /// The item says that its agent waits for the user, and gives its place to the next issue.
    fn show_waiting(&self, item: &mut RunItem, place: &mut Place, waits: bool) {
        if waits == (item.status == ItemStatus::Waiting) {
            return;
        }
        place.set_working(!waits);
        if waits {
            item.status = ItemStatus::Waiting;
            self.log(item, "The agent waits for your answer in its chat.");
        } else {
            item.status = ItemStatus::Running;
            self.log(item, "The agent goes on.");
        }
    }

    fn log(&self, item: &mut RunItem, line: impl AsRef<str>) {
        item.log.push_str(line.as_ref());
        item.log.push('\n');
        let _ = self.store.update_item(item);
    }

    fn finish_item(&self, item: &mut RunItem, status: ItemStatus) {
        let now = self.now_ms();
        item.status = status;
        item.ended_at = Some(now);
        item.duration_ms = item.started_at.map(|s| now - s);
        let _ = self.store.update_item(item);
        let _ = self.store.set_queue_state(
            &item.automation_id,
            &item.project_id,
            item.number,
            QueueState::Done,
        );
    }

    /// Writes which chat works on the item, before the agent starts in it: what the first turn
    /// asks for is asked in the name of the automation.
    fn name_chat(&self, item: &mut RunItem, thread_id: &str) -> AutomationsResult<()> {
        item.thread_id = Some(thread_id.to_string());
        self.store.update_item(item).inspect_err(|e| {
            tracing::error!(error = %e, item = %item.id, "automation_item_chat_not_saved");
        })
    }

    async fn process_issue(
        &self,
        a: &Automation,
        run: &Run,
        q: &QueueItem,
        control: &RunControl,
        mut place: Place,
    ) -> RunItem {
        let now = self.now_ms();
        let mut item = RunItem {
            id: new_id("aitem"),
            run_id: run.id.clone(),
            automation_id: a.id.clone(),
            project_id: q.project_id.clone(),
            project_name: q.project_name.clone(),
            number: q.number,
            title: q.title.clone(),
            url: q.url.clone(),
            status: ItemStatus::Running,
            tries: 0,
            started_at: Some(now),
            ended_at: None,
            duration_ms: None,
            cost_usd: 0.0,
            cost_source: CostSource::Estimate,
            branch: None,
            pr_url: None,
            report_path: None,
            thread_id: None,
            summary: None,
            log: String::new(),
            reviewed: false,
        };
        if let Err(e) = self.store.insert_item(&item) {
            tracing::error!(error = %e, "automation_item_insert_failed");
        }
        let issues = Arc::clone(&self.deps.issues);
        let pid = q.project_id.clone();
        let project = blocking(move || issues.projects().into_iter().find(|p| p.id == pid)).await;
        let Some(project) = project else {
            self.log(&mut item, "Skipped: the project is no longer in Fondation.");
            self.finish_item(&mut item, ItemStatus::Skipped);
            return item;
        };
        if !a.scope.includes(&project.id) {
            self.log(
                &mut item,
                "Skipped: the project left this automation's scope.",
            );
            self.finish_item(&mut item, ItemStatus::Skipped);
            return item;
        }
        let remaining = a.settings.max_tries.max(1).saturating_sub(q.attempts);
        if remaining == 0 {
            self.log(
                &mut item,
                "No try left for this issue. Requeue it to try again.",
            );
            self.finish_item(&mut item, ItemStatus::Failed);
            return item;
        }

        let issue_dir = self.run_dir(&a.id, &run.id).join(format!(
            "{}-{}",
            safe_segment(&project.id),
            q.number
        ));
        let evidence_dir = issue_dir.join("evidence");
        let summary_path = issue_dir.join("summary.json");
        let _ = std::fs::create_dir_all(&evidence_dir);
        let prompt = crate::prompt::build(&crate::prompt::PromptInput {
            project: &project,
            number: q.number,
            title: &q.title,
            url: &q.url,
            summary_path: &summary_path,
            evidence_dir: &evidence_dir,
        });
        let req = FixRequest {
            automation_id: a.id.clone(),
            thread_id: new_id("thr"),
            project: project.clone(),
            number: q.number,
            title: q.title.clone(),
            url: q.url.clone(),
            thread_title: format!("🌙 #{} {}", q.number, q.title),
            prompt,
            provider: a.settings.provider.clone(),
            model: a.settings.model.clone(),
        };

        let mut handle: Option<AgentHandle> = None;
        let mut summary: Option<FixSummary> = None;
        let mut outcome: Option<ItemStatus> = None;
        let mut last_reason = String::new();
        let mut stopped = false;
        for t in 1..=remaining {
            item.tries = t;
            self.log(&mut item, format!("Try {t} of {remaining}."));
            let _ = std::fs::remove_file(&summary_path);
            let agent = Arc::clone(&self.deps.agent);
            let started = match handle.clone() {
                None => match self.name_chat(&mut item, &req.thread_id) {
                    Ok(()) => {
                        let req = req.clone();
                        blocking(move || agent.start(&req)).await
                    }
                    Err(e) => Err(format!("its chat could not be saved: {e}")),
                },
                Some(h) => {
                    let p = crate::prompt::retry(&last_reason, &summary_path);
                    blocking(move || agent.follow_up(&h, &p)).await
                }
            };
            let h = match started {
                Ok(h) => h,
                Err(e) => {
                    if handle.is_none() {
                        item.thread_id = None;
                    }
                    last_reason = format!("could not start the agent: {e}");
                    self.log(&mut item, &last_reason);
                    break;
                }
            };
            handle = Some(h.clone());
            let deadline = self.now_ms() + a.settings.issue_timeout_minutes.max(1) as i64 * 60_000;
            let end = self
                .wait_turn(&mut item, &mut place, &h, deadline, control)
                .await;
            // A wait that nobody ended is no try of the agent.
            if !matches!(end, TurnEnd::NoAnswer) {
                let _ = self.store.add_attempts(&a.id, &project.id, q.number, 1);
            }
            match end {
                TurnEnd::NoAnswer => {
                    last_reason = format!(
                        "The agent needed your answer, and none came within {} minutes.",
                        a.settings.issue_timeout_minutes
                    );
                    self.log(&mut item, &last_reason);
                    outcome = Some(ItemStatus::Blocked);
                    break;
                }
                TurnEnd::Stopped => {
                    self.log(&mut item, "Stopped by the user.");
                    last_reason = "stopped by the user".into();
                    stopped = true;
                    outcome = Some(ItemStatus::Failed);
                    break;
                }
                TurnEnd::TimedOut => {
                    last_reason = format!(
                        "the try ran past {} minutes and was stopped",
                        a.settings.issue_timeout_minutes
                    );
                    self.log(&mut item, &last_reason);
                }
                TurnEnd::Failed(e) => {
                    last_reason = format!("the agent turn failed: {e}");
                    self.log(&mut item, &last_reason);
                }
                TurnEnd::Done(message) => {
                    let parsed = std::fs::read_to_string(&summary_path)
                        .ok()
                        .and_then(|t| summary::parse_file(&t))
                        .or_else(|| summary::parse_from_message(&message));
                    match parsed {
                        Some(s) if s.is_verified_fix() => {
                            self.log(&mut item, "The agent reports a verified fix.");
                            summary = Some(s);
                            outcome = Some(ItemStatus::Fixed);
                            break;
                        }
                        Some(s) if s.status == SummaryStatus::Blocked => {
                            last_reason = s.failure_reason();
                            self.log(&mut item, &last_reason);
                            summary = Some(s);
                            outcome = Some(ItemStatus::Blocked);
                            break;
                        }
                        Some(s) => {
                            last_reason = s.failure_reason();
                            self.log(&mut item, &last_reason);
                            summary = Some(s);
                        }
                        None => {
                            last_reason = "the agent gave no JSON summary".into();
                            self.log(&mut item, &last_reason);
                        }
                    }
                }
            }
        }
        item.summary = summary.clone();

        // Cost of the whole thread.
        if let Some(h) = handle.clone() {
            let agent = Arc::clone(&self.deps.agent);
            let usage = blocking(move || agent.usage(&h)).await;
            match usage.cost_usd {
                Some(c) => {
                    item.cost_usd = c;
                    item.cost_source = CostSource::Provider;
                }
                None => {
                    item.cost_usd = window::estimate_cost(usage.approx_tokens);
                    item.cost_source = CostSource::Estimate;
                }
            }
        }

        let mut status = outcome.unwrap_or(ItemStatus::Failed);
        let mut failure: Option<String> = match status {
            _ if stopped => Some("Stopped by the user before the fix was finished.".into()),
            ItemStatus::Fixed => None,
            ItemStatus::Blocked => Some(last_reason.clone()),
            _ => Some(format!(
                "Gave up after {} {}: {}",
                item.tries,
                if item.tries == 1 { "try" } else { "tries" },
                last_reason
            )),
        };
        let mut diff = None;
        let (mut before, mut after) = report::collect_shots(&evidence_dir);

        if status == ItemStatus::Fixed {
            let worktree = handle.as_ref().and_then(|h| self.deps.agent.worktree(h));
            match worktree {
                None => {
                    status = ItemStatus::Failed;
                    failure = Some("The fix thread has no worktree.".into());
                }
                Some(wt) => {
                    match self
                        .publish(a, &project, q, &mut item, &wt, summary.as_ref())
                        .await
                    {
                        Ok((d, shots)) => {
                            diff = Some(d);
                            (before, after) = shots;
                        }
                        Err(boxed) => {
                            let (d, e) = *boxed;
                            diff = d;
                            status = ItemStatus::Failed;
                            failure = Some(e);
                        }
                    }
                }
            }
        }
        if let Some(f) = &failure {
            self.log(&mut item, f);
        }

        // Report (every finished item gets one).
        let ended = self.now_ms();
        let shots_note = match project.kind {
            ProjectKind::Other => "this project has no UI the agent could capture.",
            ProjectKind::Apple => {
                "the agent could not run the app to capture it (no booted simulator or build)."
            }
            ProjectKind::Web => "the agent could not start the web app to capture it.",
        };
        let input = ReportInput {
            automation_name: &a.name,
            repo: project.repo.as_deref().unwrap_or(&project.name),
            number: q.number,
            title: &q.title,
            url: &q.url,
            status,
            tries: item.tries,
            duration_ms: ended - now,
            cost_usd: item.cost_usd,
            cost_source: item.cost_source,
            branch: item.branch.as_deref(),
            pr_url: item.pr_url.as_deref(),
            summary: summary.as_ref(),
            diff: diff.as_ref(),
            before: &before,
            after: &after,
            shots_note: Some(shots_note),
            failure: failure.as_deref(),
            generated_at: &self
                .deps
                .clock
                .now_local()
                .format("%-d %b %Y · %H:%M")
                .to_string(),
        };
        let html = report::html(&input);
        item.report_path = self.write_report(&issue_dir, &html, &mut item).await;
        self.finish_item(&mut item, status);
        if stopped {
            // A stop is not the issue's fault: it stays at the front of the queue.
            let _ = self.store.requeue_front(&a.id, &project.id, q.number);
        }
        item
    }

    /// Commit, evidence, draft pull request and issue comment of a verified fix.
    #[allow(clippy::type_complexity)]
    async fn publish(
        &self,
        a: &Automation,
        project: &ProjectInfo,
        q: &QueueItem,
        item: &mut RunItem,
        worktree: &Path,
        summary: Option<&FixSummary>,
    ) -> Result<
        (
            crate::host::DiffInfo,
            (Vec<report::Shot>, Vec<report::Shot>),
        ),
        Box<(Option<crate::host::DiffInfo>, String)>,
    > {
        let ws = Arc::clone(&self.deps.workspace);
        let wt = worktree.to_path_buf();
        let base = project.default_branch.clone();
        let msg = format!(
            "Fix #{}: {}\n\nPrepared overnight by Fondation ({}).",
            q.number, q.title, a.name
        );
        let diff = blocking(move || ws.finalize(&wt, base.as_deref(), &msg))
            .await
            .map_err(|e| Box::new((None, format!("Could not commit the fix: {e}"))))?;
        if diff.files.is_empty() {
            return Err(Box::new((
                Some(diff),
                "The agent reported a fix but changed no file.".into(),
            )));
        }
        self.log(
            item,
            format!(
                "Committed {} files (+{} −{}).",
                diff.files.len(),
                diff.added,
                diff.removed
            ),
        );

        let issue_dir = worktree_evidence_dir(self, a, item, project);
        let (before, mut after) = report::collect_shots(&issue_dir);
        if after.is_empty()
            && let Some(url) = summary
                .map(|s| s.preview_url.trim().to_string())
                .filter(|u| !u.is_empty())
        {
            let ev = Arc::clone(&self.deps.evidence);
            let out = issue_dir.join("after-preview.png");
            match blocking(move || ev.capture_url(&url, &out)).await {
                Ok(()) => after = report::collect_shots(&issue_dir).1,
                Err(e) => self.log(item, format!("No preview capture: {e}")),
            }
        }

        let branch = branch_name(q.number, &q.title);
        item.branch = Some(branch.clone());
        let title = summary
            .map(|s| s.pr_title.trim().to_string())
            .filter(|t| !t.is_empty())
            .unwrap_or_else(|| format!("Fix #{}: {}", q.number, q.title));
        let body_input = ReportInput {
            automation_name: &a.name,
            repo: project.repo.as_deref().unwrap_or(&project.name),
            number: q.number,
            title: &q.title,
            url: &q.url,
            status: ItemStatus::Fixed,
            tries: item.tries,
            duration_ms: self.now_ms() - item.started_at.unwrap_or_default(),
            cost_usd: item.cost_usd,
            cost_source: item.cost_source,
            branch: Some(&branch),
            pr_url: None,
            summary,
            diff: Some(&diff),
            before: &before,
            after: &after,
            shots_note: None,
            failure: None,
            generated_at: "",
        };
        let body = report::pr_body(&body_input, "Fondation › Automations › Reports");
        let pr = PrRequest {
            project: project.clone(),
            worktree: worktree.to_path_buf(),
            head_branch: branch.clone(),
            base: project.default_branch.clone(),
            title,
            body,
            draft: a.settings.draft_pr,
        };
        let gh = Arc::clone(&self.deps.github);
        let url = blocking(move || gh.open_pull_request(&pr))
            .await
            .map_err(|e| {
                Box::new((
                    Some(diff.clone()),
                    format!("Could not open the pull request: {e}"),
                ))
            })?;
        item.pr_url = Some(url.clone());
        self.log(item, format!("Draft pull request: {url}"));

        let comment = format!(
            "🌙 Fondation prepared a fix for this issue overnight: {url} ({}).\n\n**Cause:** {}\n\n**Tests:** {}\n\nThe full report (diagram, diff, screenshots) is in Fondation › Automations › Reports. Nothing was merged.",
            if a.settings.draft_pr {
                "draft"
            } else {
                "ready for review"
            },
            summary
                .map(|s| s.cause.as_str())
                .unwrap_or("see the pull request"),
            summary
                .map(|s| format!(
                    "`{}` — {} passed, {} failed",
                    s.tests.command, s.tests.passed, s.tests.failed
                ))
                .unwrap_or_else(|| "see the pull request".into()),
        );
        let gh = Arc::clone(&self.deps.github);
        let p = project.clone();
        let n = q.number;
        if let Err(e) = blocking(move || gh.comment_issue(&p, n, &comment)).await {
            self.log(item, format!("Could not comment on the issue: {e}"));
        }
        Ok((diff, (before, after)))
    }

    /// Writes `<run>/<issue>.html`, renders `<run>/<issue>.pdf`; the PDF path, else the HTML's.
    async fn write_report(
        &self,
        issue_dir: &Path,
        html: &str,
        item: &mut RunItem,
    ) -> Option<String> {
        let run_dir = issue_dir.parent()?.to_path_buf();
        let stem = issue_dir.file_name()?.to_string_lossy().to_string();
        let html_path = run_dir.join(format!("{stem}.html"));
        let pdf_path = run_dir.join(format!("{stem}.pdf"));
        if let Err(e) = std::fs::write(&html_path, html) {
            self.log(item, format!("Could not write the report: {e}"));
            return None;
        }
        if let Some(svg) = item
            .summary
            .as_ref()
            .map(|s| crate::diagram::svg(&crate::diagram::nodes(Some(s), &[])))
            .filter(|s| !s.is_empty())
        {
            let _ = std::fs::write(run_dir.join(format!("{stem}.svg")), svg);
        }
        let ev = Arc::clone(&self.deps.evidence);
        let (h, p) = (html_path.clone(), pdf_path.clone());
        match blocking(move || ev.render_pdf(&h, &p)).await {
            Ok(method) => {
                self.log(item, format!("PDF report rendered ({method})."));
                Some(pdf_path.to_string_lossy().into_owned())
            }
            Err(e) => {
                self.log(item, format!("PDF unavailable, HTML report kept: {e}"));
                Some(html_path.to_string_lossy().into_owned())
            }
        }
    }
}

fn worktree_evidence_dir(
    rt: &AutomationsRuntime,
    a: &Automation,
    item: &RunItem,
    project: &ProjectInfo,
) -> PathBuf {
    rt.run_dir(&a.id, &item.run_id)
        .join(format!("{}-{}", safe_segment(&project.id), item.number))
        .join("evidence")
}

pub fn validate(a: &Automation) -> AutomationsResult<()> {
    if a.name.trim().is_empty() {
        return Err(AutomationsError::Invalid("The name is empty.".into()));
    }
    if a.settings.label.trim().is_empty() {
        return Err(AutomationsError::Invalid("The label is empty.".into()));
    }
    if window::parse_hm(&a.trigger.time_of_day).is_none()
        || window::parse_hm(&a.trigger.end_time).is_none()
    {
        return Err(AutomationsError::Invalid(
            "Times must be HH:MM (24-hour).".into(),
        ));
    }
    if a.trigger.time_of_day.trim() == a.trigger.end_time.trim() {
        return Err(AutomationsError::Invalid(
            "The window must not start and end at the same time.".into(),
        ));
    }
    if a.trigger.weekdays.iter().any(|d| *d > 6) {
        return Err(AutomationsError::Invalid(
            "Weekdays are 0 (Sunday) to 6.".into(),
        ));
    }
    if !(0.0..=1000.0).contains(&a.settings.budget_usd) || a.settings.budget_usd.is_nan() {
        return Err(AutomationsError::Invalid(
            "The budget must be between 0 and 1000 USD.".into(),
        ));
    }
    if !(1..=5).contains(&a.settings.max_tries) {
        return Err(AutomationsError::Invalid(
            "Tries must be between 1 and 5.".into(),
        ));
    }
    if let Scope::Projects { project_ids } = &a.scope
        && project_ids.is_empty()
    {
        return Err(AutomationsError::Invalid(
            "Pick at least one project.".into(),
        ));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn branch_names_are_short_and_ascii() {
        assert_eq!(
            branch_name(212, "Usage ring shows 0% after reconnect!"),
            "auto/212-usage-ring-shows-0-after"
        );
        assert_eq!(branch_name(3, "日本語"), "auto/3");
    }
}
