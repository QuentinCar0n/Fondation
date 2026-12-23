//! The timeline of a thread, ready to draw. It takes the JSON of the daemon (a page, then the items
//! of the stream) and gives rows; after a change, only the rows that changed.

use std::collections::{HashMap, HashSet};
use std::hash::{DefaultHasher, Hash, Hasher};
use std::sync::{Arc, Mutex, PoisonError};

use super::agents;
use super::blocks::{self, Block, TimelineLayout, TimelineTheme, TimelineWorkStats};
use super::cards::{TimelineCard, TimelineEntry, TimelineReasoning, TimelineReply, plain_card};
use super::failure::{self, FailureContext, TimelineRetry};
use super::filter::{
    self, FailureStreaks, TimelineStreaming, TimelineToolCalls, timeline_streaming_text,
};
use super::folds::TimelineFolds;
use super::handoff::{self, TimelineProvider};
use super::item::{Item, Page, Thread, Type, next_revision};
use super::machines::{self, WorktreeSetup, worktree_setup};
use super::message::{MessageContext, user_message};
use super::minimap::{self, MinimapEntry, MinimapKind};
use super::page::{TimelineLoad, Window};
use super::plans;
use super::scroll::ScrollRow;
use super::status::{self, ThreadStatusLine};
use super::working::{WorkingIndicator, working_indicator};
use crate::logic::error::LogicError;
use crate::logic::swift_text::collapse;

/// Settings and state of the app the rows depend on.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct TimelineOptions {
    pub layout: TimelineLayout,
    pub theme: TimelineTheme,
    pub tool_calls: TimelineToolCalls,
    /// Computers only; a phone shows the text as it arrives.
    pub streaming: TimelineStreaming,
    pub working_indicator: WorkingIndicator,
    /// The simple interface mode.
    pub simple_mode: bool,
    /// The connection may write to this thread.
    pub can_operate: bool,
    pub providers: Vec<TimelineProvider>,
    /// Names of the skills of the project, for the `$name` chips of the messages.
    pub skills: Vec<String>,
}

/// One row of the timeline.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct TimelineRow {
    /// Stable: the key of the row in the list.
    pub id: String,
    pub first_ordinal: u64,
    pub last_ordinal: u64,
    /// Of its first item: the day of the row.
    pub created_at_ms: i64,
    /// Turns are missing before this row: "Load skipped turns" stands above it.
    pub gap: Option<TimelineGap>,
    pub content: TimelineRowContent,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct TimelineGap {
    /// Last ordinal before the hole, and first after it: `TimelineLoad::Skipped`.
    pub after: u64,
    pub before: u64,
}

#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
#[allow(clippy::large_enum_variant)] // made once and handed over, never kept in bulk
pub enum TimelineRowContent {
    Item {
        entry: TimelineEntry,
    },
    /// The "Worked for" fold.
    Work {
        work: TimelineWork,
    },
    /// Consecutive sub-agents of a turn (phones and tablets).
    Agents {
        entries: Vec<TimelineEntry>,
    },
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct TimelineWork {
    pub run_id: String,
    /// With `run_id`, what `TimelineFolds.set_work_open` takes.
    pub first_item_id: String,
    pub running: bool,
    pub open: bool,
    /// "Worked for 2m 3s", or a plain sentence in simple mode, or "Worked" for a bot.
    pub label: String,
    /// The label counts the time: while `running`, tick with `timeline_worked_label` from the start
    /// of the turn.
    pub shows_time: bool,
    /// The numbers beside the label show.
    pub shows_stats: bool,
    pub stats: TimelineWorkStats,
    pub duration_ms: i64,
    pub item_count: u32,
    /// The turn started sub-agents or a workflow: the "N agents" chip stands at the end of the line.
    pub has_agents: bool,
    /// "Double tap to show 3 tool calls."
    pub hint: String,
    /// The items, only when the fold is open.
    pub entries: Vec<TimelineEntry>,
}

/// The end of the thread while a turn runs.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TimelineWorkingRow {
    pub mode: TimelineWorkingMode,
    /// "Running a command" or "Last seen working"; the indicator writes its own words
    /// (`working_row_text`).
    pub label: String,
    /// After the label: the step ("· Running tests"). In the activity row: what shows once open.
    pub detail: Option<String>,
    /// Style of the indicator, never Auto.
    pub indicator: WorkingIndicator,
    pub started_at_ms: Option<i64>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum TimelineWorkingMode {
    /// The machine cannot be reached: no timer.
    LastSeen,
    /// The plain row of the simple mode.
    Activity,
    Indicator,
}

/// What changed since the last update: replace `removed` rows from `from` on by `rows`.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct TimelineUpdate {
    pub from: u32,
    pub removed: u32,
    pub rows: Vec<TimelineRow>,
    /// Rows of the whole timeline now.
    pub total: u32,
    pub working: Option<TimelineWorkingRow>,
    /// "Compacting context" and "Compacting…" at the end of the thread.
    pub compacting: bool,
    pub has_earlier: bool,
    /// For `TimelineLoad::Earlier`.
    pub first_ordinal: Option<u64>,
    pub total_items: u64,
}

/// Lines and answers around the composer.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TimelineStatus {
    /// The state of the thread, for a screen reader and a list.
    pub line: Option<ThreadStatusLine>,
    /// The line above the composer; none when the page says it already.
    pub strip: Option<ThreadStatusLine>,
    /// None: the usual placeholder of the composer.
    pub placeholder: Option<String>,
    /// The question that takes the place of the composer on a phone.
    pub answer_item_id: Option<String>,
    /// The open approval of the page.
    pub approval_item_id: Option<String>,
}

mod feed;
mod lookup;
pub(crate) use feed::{FeedItem, FeedThread};

#[derive(Default)]
struct State {
    options: TimelineOptions,
    thread: Thread,
    window: Window,
    /// What is here comes from the offline copy.
    from_cache: bool,
    connected: bool,
    children: HashMap<String, Thread>,
    setup: Option<WorktreeSetup>,
    /// Changes when every row may change.
    revision: u64,
    /// Rows of the last build and what they needed to know.
    blocks: Vec<Block>,
    context: Context,
    /// Version of the folds the last build saw.
    folds_version: u64,
    dirty: Dirty,
    /// Keys of the rows the app has.
    shown: Vec<u64>,
    fed: feed::Fed,
}

/// What changed since the last build.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
enum Dirty {
    #[default]
    All,
    /// Only the text of this streaming reply: the rows stay where they are.
    Text(String),
    Nothing,
}

/// A thread on screen.
#[derive(uniffi::Object)]
pub struct TimelineModel {
    folds: Arc<TimelineFolds>,
    state: Mutex<State>,
}

#[uniffi::export]
impl TimelineModel {
    #[uniffi::constructor]
    pub fn new(options: TimelineOptions, folds: Arc<TimelineFolds>) -> Self {
        Self {
            folds,
            state: Mutex::new(State {
                options,
                connected: true,
                ..Default::default()
            }),
        }
    }

    pub fn set_options(&self, options: TimelineOptions) {
        self.with(|s| {
            if s.options != options {
                s.options = options;
                s.touch_all();
            }
        });
    }

    /// The machine can be reached or not.
    pub fn set_connected(&self, connected: bool) {
        self.with(|s| s.connected = connected);
    }

    /// An answer of `GET /api/threads/<id>`, for the part `load` asked. `from_cache`: the offline
    /// copy of the recent page. A page of another thread starts over. Returns the number of items
    /// this version cannot read, which are left out.
    pub fn load(
        &self,
        page_json: String,
        load: TimelineLoad,
        from_cache: bool,
    ) -> Result<u32, LogicError> {
        let page = Page::read(&page_json).map_err(LogicError::json)?;
        Ok(self.with(|s| s.load(page, load, from_cache)))
    }

    /// The `ThreadSummary` of the thread changed. Another thread is ignored.
    pub fn set_thread(&self, thread_json: String) -> Result<(), LogicError> {
        let thread: Thread = serde_json::from_str(&thread_json).map_err(LogicError::json)?;
        self.with(|s| {
            if s.thread.id.is_empty() || s.thread.id == thread.id {
                s.put_thread(thread);
            }
        });
        Ok(())
    }

    /// The threads of the sub-agents, a JSON array of `ThreadSummary`.
    pub fn set_child_threads(&self, threads_json: String) -> Result<(), LogicError> {
        let list: Vec<Thread> = serde_json::from_str(&threads_json).map_err(LogicError::json)?;
        let children = list.into_iter().map(|t| (t.id.clone(), t)).collect();
        self.with(|s| {
            if s.children != children {
                s.children = children;
                s.touch_all();
            }
        });
        Ok(())
    }

    /// The answer of `GET /api/threads/<id>/worktree-setup`, or none.
    pub fn set_worktree_setup(&self, json: Option<String>) {
        let setup = json.and_then(worktree_setup);
        self.with(|s| {
            if s.setup != setup {
                s.setup = setup;
                s.touch_all();
            }
        });
    }

    /// An item of the stream (`turn_item_upserted`), whole. False: another thread, or older than
    /// what is here.
    pub fn upsert(&self, item_json: String) -> Result<bool, LogicError> {
        let item = Item::read(&item_json).map_err(LogicError::json)?;
        Ok(self.with(|s| {
            let ours = item.thread_id == s.thread.id && s.window.upsert(item);
            if ours {
                s.dirty = Dirty::All;
            }
            ours
        }))
    }

    /// Text added to a streaming reply (`stream_append`), at `offset` bytes. False: it does not
    /// continue the text here, the item must be asked again.
    pub fn append_text(
        &self,
        item_id: String,
        offset: u64,
        text: String,
        updated_at_ms: i64,
    ) -> bool {
        self.with(|s| s.append(&item_id, offset, &text, updated_at_ms))
    }

    /// "Edit from here" went through: the message at `ordinal` and what follows leave now.
    pub fn truncate(&self, ordinal: u64, removed_items: u64) {
        self.with(|s| {
            s.window.truncate(ordinal, removed_items);
            s.dirty = Dirty::All;
        });
    }

    /// The rows that changed since the last update; the first one gives them all.
    pub fn update(&self) -> TimelineUpdate {
        self.with(|s| s.update(&self.folds))
    }

    /// Every row, for a view that starts over.
    pub fn rows(&self) -> TimelineUpdate {
        self.with(|s| {
            s.shown.clear();
            s.dirty = Dirty::All;
            let all = s.update(&self.folds);
            TimelineUpdate { removed: 0, ..all }
        })
    }

    /// `away_from_end`: the reader does not see the last row.
    pub fn status(&self, read_only: bool, away_from_end: bool) -> TimelineStatus {
        self.with(|s| {
            let (thread, items) = (&s.thread, &s.window.items);
            TimelineStatus {
                line: status::line(thread, items, read_only).map(|l| l.when_connected(s.connected)),
                strip: status::strip(thread, items, read_only, away_from_end),
                placeholder: status::placeholder(thread).map(Into::into),
                answer_item_id: status::answer_card(thread, items).map(|i| i.id.clone()),
                approval_item_id: status::open_approval(items).map(|i| i.id.clone()),
            }
        })
    }

    /// The JSON of an item, for the cards of the approvals and what the rows do not carry.
    pub fn item_json(&self, item_id: String) -> Option<String> {
        self.with(|s| {
            let item = s.window.items.iter().rfind(|i| i.id == item_id)?;
            let mut json: serde_json::Value = serde_json::from_str(&item.raw).ok()?;
            if let Some(text) = &item.kind.text {
                json["kind"]["text"] = text.clone().into();
                json["updated_at_ms"] = item.updated_at_ms.into();
            }
            Some(json.to_string())
        })
    }

    /// The ticks of the minimap, one per row of the last update.
    pub fn minimap(&self) -> Vec<MinimapEntry> {
        self.with(|s| s.minimap())
    }

    /// Rows and items of the last update, for `scroll_restore_plan`.
    pub fn scroll_rows(&self) -> Vec<ScrollRow> {
        self.with(|s| {
            let row = |b: &Block| ScrollRow {
                id: b.id(),
                item_ids: b.items().iter().map(|i| i.id.clone()).collect(),
            };
            s.blocks.iter().map(row).collect()
        })
    }

    /// The setup of the worktree: what the daemon said, else read from the thread.
    pub fn worktree_setup(&self, setup_script: Option<String>) -> Option<WorktreeSetup> {
        self.with(|s| {
            let derived = || machines::derived_setup(&s.thread, setup_script.as_deref());
            s.setup.clone().or_else(derived)
        })
    }

    /// "Retry" of "Run interrupted": the last message again, when the worktree setup failed.
    pub fn retry_after_setup(&self) -> Option<TimelineRetry> {
        self.with(|s| {
            let failed = s.setup.as_ref().is_some_and(|w| w.phase == "failed");
            let mut messages = s.window.items.iter().rev();
            let last = messages.find(|i| i.is(Type::UserMessage))?;
            let text = last.kind.text.clone().filter(|_| failed)?;
            Some(TimelineRetry {
                resumes: false,
                text,
                attachments: last.kind.attachments.clone().unwrap_or_default(),
                help: String::new(),
            })
        })
    }
}

impl TimelineModel {
    /// The thread and its loaded items, for the rules of other areas.
    pub(crate) fn loaded(&self) -> (Thread, Vec<Arc<Item>>) {
        self.with(|s| (s.thread.clone(), s.window.items.clone()))
    }

    fn with<T>(&self, f: impl FnOnce(&mut State) -> T) -> T {
        f(&mut self.state.lock().unwrap_or_else(PoisonError::into_inner))
    }
}

/// What the rows need to know of the whole page, read once per build.
#[derive(Debug, Default)]
struct Context {
    working_run: Option<String>,
    proactive: HashSet<String>,
    streaks: FailureStreaks,
    latest_reply: Option<String>,
    first_checkpoint: Option<u64>,
    last_agent_ordinal: u64,
    gaps: HashMap<String, TimelineGap>,
    /// Turns with sub-agents or a workflow.
    agent_runs: HashSet<String>,
}

/// The state and the folds, to draw rows.
struct Rows<'a> {
    state: &'a State,
    cx: &'a Context,
    folds: &'a TimelineFolds,
}

impl State {
    fn append(&mut self, item_id: &str, offset: u64, text: &str, updated_at_ms: i64) -> bool {
        let held = self.window.items.iter_mut().rfind(|i| i.id == item_id);
        let Some(item) = held else { return false };
        if item.text().len() as u64 != offset {
            return false;
        }
        let item = Arc::make_mut(item);
        item.kind
            .text
            .get_or_insert_with(String::new)
            .push_str(text);
        item.updated_at_ms = item.updated_at_ms.max(updated_at_ms);
        item.revision = next_revision();
        // Outside the working run, the reply stands beside its fold, whose duration it sets.
        let in_place = item.is_streaming() && self.thread.working_run() == Some(&item.run_id);
        self.dirty = match std::mem::replace(&mut self.dirty, Dirty::All) {
            Dirty::Nothing if in_place => Dirty::Text(item_id.into()),
            Dirty::Text(id) if id == item_id => Dirty::Text(id),
            _ => Dirty::All,
        };
        true
    }

    fn load(&mut self, page: Page, load: TimelineLoad, from_cache: bool) -> u32 {
        let skipped = page.skipped;
        self.dirty = Dirty::All;
        if page.thread.id != self.thread.id {
            self.window = Window::default();
            self.setup = None;
            self.revision += 1;
            // Nothing here to be newer than the page.
            self.from_cache = true;
        }
        match load {
            TimelineLoad::Recent => {
                self.put_thread(page.thread.clone());
                self.window.refresh(page, self.from_cache);
                self.from_cache = from_cache;
            }
            TimelineLoad::Earlier { .. } => {
                self.put_thread(page.thread.clone());
                self.window.merge_earlier(page);
            }
            TimelineLoad::Around { .. } | TimelineLoad::Skipped { .. } => {
                if self.thread.id.is_empty() {
                    self.put_thread(page.thread.clone());
                }
                self.window.merge_window(page);
            }
        }
        skipped
    }

    fn put_thread(&mut self, thread: Thread) {
        if self.thread == thread {
            return;
        }
        // Every row reads the run, the account or the model.
        let same = |a: &Thread, b: &Thread| {
            a.working_run() == b.working_run()
                && a.run_state.is_working() == b.run_state.is_working()
                && a.provider_instance_id == b.provider_instance_id
                && a.model_id == b.model_id
                && a.project_id == b.project_id
        };
        if !same(&self.thread, &thread) {
            self.revision += 1;
        }
        self.thread = thread;
        self.dirty = Dirty::All;
    }

    /// Every row may change.
    fn touch_all(&mut self) {
        self.revision += 1;
        self.dirty = Dirty::All;
    }

    /// Simple mode with the Auto indicator: a plain activity row, and no running fold.
    fn uses_activity_row(&self) -> bool {
        self.options.simple_mode && self.options.working_indicator == WorkingIndicator::Auto
    }

    fn update(&mut self, folds: &TimelineFolds) -> TimelineUpdate {
        let version = folds.version();
        let dirty = std::mem::replace(&mut self.dirty, Dirty::Nothing);
        let same_rows = self.folds_version == version;
        self.folds_version = version;
        let (from, kept, keys) = match dirty {
            Dirty::Nothing if same_rows => (self.shown.len(), 0, None),
            Dirty::Text(id) if same_rows => match self.replace_text(&id, folds) {
                Some((at, key)) => {
                    let kept = self.shown.len() - at - 1;
                    (at, kept, Some(vec![key]))
                }
                None => (self.shown.len(), 0, None),
            },
            _ => self.build(folds),
        };
        let rows = Rows {
            state: self,
            cx: &self.context,
            folds,
        };
        let removed = self.shown.len() - from - kept;
        let keys = keys.unwrap_or_default();
        let changed = &self.blocks[from..from + keys.len()];
        let update = TimelineUpdate {
            from: from as u32,
            removed: removed as u32,
            rows: changed.iter().map(|b| rows.row(b)).collect(),
            total: self.blocks.len() as u32,
            working: self.working(),
            compacting: self.thread.run_state.kind == "compacting",
            has_earlier: self.window.has_earlier,
            first_ordinal: self.window.items.first().map(|i| i.ordinal),
            total_items: self.window.total_items,
        };
        self.shown.splice(from..from + removed, keys);
        update
    }

    /// Groups everything again. Returns the first row that changed, how many rows at the end did
    /// not, and the keys of the rows between.
    fn build(&mut self, folds: &TimelineFolds) -> (usize, usize, Option<Vec<u64>>) {
        let mut items = self.window.items.clone();
        let run = self.thread.working_run().map(str::to_string);
        filter::hide_tool_calls(&mut items, self.options.tool_calls, run.as_deref());
        let proactive = filter::fold_proactive(&mut items);
        FailureStreaks::new(&items).hide(&mut items);
        plans::arrange(&mut items, run.as_deref());
        let hide_running = self.uses_activity_row();
        let layout = self.options.layout;
        self.blocks = blocks::build(&items, run.as_deref(), hide_running, layout);
        self.context = self.context(run, proactive);
        let rows = Rows {
            state: self,
            cx: &self.context,
            folds,
        };
        let mut keys: Vec<u64> = self.blocks.iter().map(|b| rows.key(b)).collect();
        let same = |(a, b): &(&u64, &u64)| a == b;
        let from = keys.iter().zip(&self.shown).take_while(same).count();
        let tail = keys[from..].iter().rev();
        let tail = tail.zip(self.shown[from..].iter().rev());
        let kept = tail.take_while(same).count();
        keys.truncate(keys.len() - kept);
        keys.drain(..from);
        (from, kept, Some(keys))
    }

    /// Puts the new text of a reply in its row: its place and its key. None when no row shows it.
    fn replace_text(&mut self, id: &str, folds: &TimelineFolds) -> Option<(usize, u64)> {
        let item = self.window.items.iter().rfind(|i| i.id == id)?;
        let at = (0..self.blocks.len())
            .rev()
            .find(|at| self.blocks[*at].replace(item))?;
        let rows = Rows {
            state: self,
            cx: &self.context,
            folds,
        };
        Some((at, rows.key(&self.blocks[at])))
    }

    fn context(&self, working_run: Option<String>, proactive: HashSet<String>) -> Context {
        let items = &self.window.items;
        let last_reply = items.iter().rfind(|i| i.is(Type::AssistantMessage));
        let finished =
            |i: &&Arc<Item>| !i.is_streaming() && working_run.as_ref() != Some(&i.run_id);
        let is_checkpoint = |i: &&Arc<Item>| {
            i.is(Type::Checkpoint) && !matches!(i.kind.git_ref.as_deref(), None | Some("none"))
        };
        let gaps = items.windows(2).filter(|w| w[1].ordinal > w[0].ordinal + 1);
        let gap = |w: &[Arc<Item>]| {
            let (after, before) = (w[0].ordinal, w[1].ordinal);
            (w[1].id.clone(), TimelineGap { after, before })
        };
        let agent = items.iter().rfind(|i| !i.is(Type::UserMessage));
        let agents = |i: &&Arc<Item>| i.is(Type::Subagent) || i.is(Type::WorkflowOpening);
        Context {
            agent_runs: items
                .iter()
                .filter(agents)
                .map(|i| i.run_id.clone())
                .collect(),
            proactive,
            streaks: FailureStreaks::new(items),
            latest_reply: last_reply.filter(finished).map(|i| i.id.clone()),
            first_checkpoint: items.iter().find(is_checkpoint).map(|i| i.ordinal),
            last_agent_ordinal: agent.map_or(0, |i| i.ordinal),
            gaps: gaps.map(gap).collect(),
            working_run,
        }
    }

    /// The row at the end while a turn runs: not over a reply being written, nor a compaction.
    fn working(&self) -> Option<TimelineWorkingRow> {
        let run = &self.thread.run_state;
        let items = &self.window.items;
        let last = items.last();
        let writing = last.is_some_and(|i| i.is(Type::AssistantMessage) && i.is_streaming());
        if !run.is_working() || run.kind == "compacting" || writing {
            return None;
        }
        let provider = self.thread.provider_instance_id.clone().unwrap_or_default();
        let indicator = self.options.working_indicator;
        let row = TimelineWorkingRow {
            mode: TimelineWorkingMode::LastSeen,
            label: "Last seen working".into(),
            detail: None,
            indicator: working_indicator(indicator, self.options.theme, provider),
            started_at_ms: None,
        };
        if !self.connected {
            return Some(row);
        }
        if self.uses_activity_row() {
            let work = last.filter(|i| !i.is(Type::UserMessage)).map(AsRef::as_ref);
            return Some(TimelineWorkingRow {
                mode: TimelineWorkingMode::Activity,
                label: match run.kind.as_str() {
                    "starting" => "Setting up".into(),
                    _ => status::activity_label(work),
                },
                detail: status::activity_detail(work),
                started_at_ms: run.started_at_ms,
                ..row
            });
        }
        Some(TimelineWorkingRow {
            mode: TimelineWorkingMode::Indicator,
            label: "Working".into(),
            detail: status::inline_detail(&self.thread, items),
            started_at_ms: run.started_at_ms,
            ..row
        })
    }

    fn minimap(&self) -> Vec<MinimapEntry> {
        let handoff = self.window.items.iter().find(|i| i.is(Type::Handoff));
        // The account of the replies: the one before the first handoff, then the one of each.
        let mut account = handoff
            .and_then(|i| i.kind.from_provider.as_ref())
            .or(self.thread.provider_instance_id.as_ref());
        let driver = |id: &String| {
            let known = self.options.providers.iter().find(|p| p.instance_id == *id);
            known.map_or(id, |p| &p.driver_kind).clone()
        };
        let mut out = Vec::with_capacity(self.blocks.len());
        for block in &self.blocks {
            let Block::Item(i) = block else {
                out.push(work_tick(block));
                continue;
            };
            let k = &i.kind;
            if i.is(Type::Handoff) && k.to_provider.is_some() {
                account = k.to_provider.as_ref();
            }
            let kind = match k.ty {
                Type::UserMessage => MinimapKind::User,
                Type::AssistantMessage => MinimapKind::Assistant,
                Type::ApprovalRequest
                | Type::UserInputRequest
                | Type::SecretRequest
                | Type::BrowserIntervention
                | Type::FeedbackRequest
                | Type::HandoffRequest
                | Type::LinkRequest => MinimapKind::Attention,
                Type::Error => MinimapKind::Error,
                _ => MinimapKind::Other,
            };
            let text = [&k.text, &k.title, &k.message, &k.summary, &k.markdown];
            let text = text.into_iter().flatten().next().map_or("", String::as_str);
            let mut preview = match kind {
                MinimapKind::User => minimap::collapsed(text, 240),
                _ => minimap::first_line(text),
            };
            if preview.is_empty() {
                preview = type_words(i);
            }
            let mark = account.filter(|_| kind == MinimapKind::Assistant);
            out.push(minimap::entry(
                i.id.clone(),
                kind,
                preview,
                mark.map(driver),
            ));
        }
        out
    }
}

impl Rows<'_> {
    /// Everything a row depends on: two builds with the same key draw the same row.
    fn key(&self, block: &Block) -> u64 {
        let mut h = DefaultHasher::new();
        self.state.revision.hash(&mut h);
        let first = &block.items()[0];
        self.cx
            .gaps
            .get(first.id.as_str())
            .map(|g| (g.after, g.before))
            .hash(&mut h);
        match block {
            Block::Item(i) => {
                0_u8.hash(&mut h);
                self.item_key(i, &mut h);
            }
            Block::Work {
                items,
                duration_ms,
                running,
                ..
            } => {
                let open = self.folds.is_work_open(&first.run_id, &first.id, *running);
                let agents = self.cx.agent_runs.contains(&first.run_id);
                (1_u8, duration_ms, running, open, agents).hash(&mut h);
                for i in items {
                    self.item_key(i, &mut h);
                }
            }
            Block::Agents(items) => {
                2_u8.hash(&mut h);
                for i in items {
                    self.item_key(i, &mut h);
                }
            }
        }
        h.finish()
    }

    fn item_key(&self, i: &Item, h: &mut DefaultHasher) {
        i.revision.hash(h);
        match i.kind.ty {
            Type::UserMessage => {
                let m = self.message_context(i);
                (m.has_checkpoint, m.unread_steer, m.expanded).hash(h);
            }
            Type::AssistantMessage => {
                (self.reply_bar(i), self.cx.proactive.contains(&i.id)).hash(h);
            }
            Type::TodoList => {
                // A moved plan has the revision of the plan it copies.
                (&i.id, i.ordinal, i.created_at_ms).hash(h);
                self.folds.plan_open(plans::source_id(&i.id)).hash(h);
            }
            Type::Error => {
                let f = self.failure_context(i);
                (f.count, f.can_act, f.provider_id).hash(h);
                f.prompt.map(|p| p.revision).hash(h);
            }
            _ => {}
        }
    }

    fn message_context<'a>(&'a self, i: &Item) -> MessageContext<'a> {
        let running = self.state.thread.run_state.is_working();
        MessageContext {
            mobile: self.state.options.layout == TimelineLayout::Mobile,
            running,
            has_checkpoint: self.cx.first_checkpoint.is_some_and(|c| c < i.ordinal),
            unread_steer: running && i.is_steer() && i.ordinal > self.cx.last_agent_ordinal,
            expanded: self.folds.is_message_open(&i.id),
            skills: &self.state.options.skills,
        }
    }

    /// Whether a reply shows its actions, and keeps them in view.
    fn reply_bar(&self, i: &Item) -> (bool, bool) {
        let latest = self.cx.latest_reply.as_ref() == Some(&i.id);
        let has_text = !i.is_streaming() && !i.text().is_empty();
        let shows = match self.state.options.layout {
            TimelineLayout::Desktop => true,
            TimelineLayout::Mobile => self.cx.latest_reply.is_none() || latest,
        };
        (has_text && shows, has_text && latest)
    }

    fn failure_context<'a>(&'a self, i: &'a Item) -> FailureContext<'a> {
        let items = &self.state.window.items;
        let at = items.partition_point(|o| o.ordinal <= i.ordinal);
        let current = self.state.thread.provider_instance_id.as_deref();
        let provider_id = filter::failed_provider(i, &items[at..], current);
        let provider = provider_id.and_then(|id| {
            self.state
                .options
                .providers
                .iter()
                .find(|p| p.instance_id == id)
        });
        let prompt = items[..at]
            .iter()
            .rfind(|o| o.is(Type::UserMessage) && !o.is_steer() && o.ordinal < i.ordinal);
        FailureContext {
            provider_label: provider.map(|p| p.label.clone()),
            provider_id,
            current_provider: current,
            model_id: self.state.thread.model_id.as_deref(),
            count: self.cx.streaks.counts.get(&i.id).copied().unwrap_or(1),
            prompt: prompt.map(AsRef::as_ref),
            can_act: self.state.options.can_operate
                && !self.state.thread.run_state.is_working()
                && !status::handled_since(i, items),
        }
    }

    fn row(&self, block: &Block) -> TimelineRow {
        let (first, last) = (&block.items()[0], block.items().last());
        let entries = |items: &[Arc<Item>]| items.iter().map(|i| self.entry(i)).collect();
        TimelineRow {
            id: block.id(),
            first_ordinal: first.ordinal,
            last_ordinal: last.map_or(first.ordinal, |i| i.ordinal),
            created_at_ms: first.created_at_ms,
            gap: self.cx.gaps.get(first.id.as_str()).copied(),
            content: match block {
                Block::Item(i) => TimelineRowContent::Item {
                    entry: self.entry(i),
                },
                Block::Agents(items) => TimelineRowContent::Agents {
                    entries: entries(items),
                },
                Block::Work {
                    items,
                    duration_ms,
                    running,
                    ..
                } => {
                    let open = self.folds.is_work_open(&first.run_id, &first.id, *running);
                    let mut work = self.work(items, *duration_ms, *running, open);
                    if open {
                        work.entries = entries(items);
                    }
                    TimelineRowContent::Work { work }
                }
            },
        }
    }

    fn work(
        &self,
        items: &[Arc<Item>],
        duration_ms: i64,
        running: bool,
        open: bool,
    ) -> TimelineWork {
        let stats = blocks::stats(items);
        let is_bot = self.state.thread.project_id.starts_with("prj_bot_");
        let plain = self.state.options.simple_mode && !running && !stats.sentence.is_empty();
        let label = if plain {
            stats.sentence.clone()
        } else if is_bot {
            if running { "Working" } else { "Worked" }.into()
        } else {
            blocks::timeline_worked_label(running, duration_ms, self.state.options.theme)
        };
        let n = items.len();
        TimelineWork {
            run_id: items[0].run_id.clone(),
            first_item_id: items[0].id.clone(),
            running,
            open,
            label,
            shows_time: !plain && !is_bot,
            shows_stats: !plain,
            stats,
            duration_ms,
            item_count: n as u32,
            has_agents: self.cx.agent_runs.contains(&items[0].run_id),
            hint: format!(
                "Double tap to {} {n} tool call{}.",
                if open { "hide" } else { "show" },
                if n == 1 { "" } else { "s" }
            ),
            entries: Vec::new(),
        }
    }

    fn entry(&self, i: &Item) -> TimelineEntry {
        TimelineEntry {
            item_id: i.id.clone(),
            run_id: i.run_id.clone(),
            ordinal: i.ordinal,
            created_at_ms: i.created_at_ms,
            updated_at_ms: i.updated_at_ms,
            card: plain_card(i).unwrap_or_else(|| self.card(i)),
        }
    }

    /// The cards that depend on the rest of the thread.
    fn card(&self, i: &Item) -> TimelineCard {
        match i.kind.ty {
            Type::UserMessage => TimelineCard::User {
                message: user_message(i, &self.message_context(i)),
            },
            Type::AssistantMessage => {
                let (shows_actions, pins_actions) = self.reply_bar(i);
                let partial =
                    i.is_streaming() && self.state.options.layout == TimelineLayout::Desktop;
                let mode = if partial {
                    self.state.options.streaming
                } else {
                    TimelineStreaming::Live
                };
                TimelineCard::Assistant {
                    reply: TimelineReply {
                        text: timeline_streaming_text(mode, i.text().to_string()),
                        streaming: i.is_streaming(),
                        shows_actions,
                        pins_actions,
                        proactive: self.cx.proactive.contains(&i.id),
                    },
                }
            }
            Type::Reasoning => TimelineCard::Reasoning {
                reasoning: self.reasoning(i),
            },
            Type::TodoList => {
                let open = self.folds.plan_open(plans::source_id(&i.id));
                TimelineCard::Plan {
                    plan: plans::plan(i, self.cx.working_run.as_deref(), open),
                }
            }
            Type::Subagent => {
                let child = i.kind.child_thread_id.as_ref();
                TimelineCard::Subagent {
                    agent: agents::subagent(i, child.and_then(|id| self.state.children.get(id))),
                }
            }
            Type::Handoff => TimelineCard::Handoff {
                handoff: handoff::item_handoff(i, &self.state.options.providers),
            },
            Type::RunInterruptResult => TimelineCard::RunInterrupted {
                message: i.kind.message.clone(),
                can_retry: self
                    .state
                    .setup
                    .as_ref()
                    .is_some_and(|s| s.phase == "failed"),
            },
            Type::Error => TimelineCard::Failure {
                failure: failure::failure(i, &self.failure_context(i)),
            },
            _ => TimelineCard::Empty,
        }
    }

    fn reasoning(&self, i: &Item) -> TimelineReasoning {
        let in_progress =
            self.cx.working_run.as_ref() == Some(&i.run_id) && i.kind.duration_ms.is_none();
        let label = match (self.state.options.theme, in_progress) {
            (TimelineTheme::Codex, true) => "thinking",
            (TimelineTheme::Codex, false) => "thought",
            (_, true) => "Thinking",
            (_, false) => "Thought",
        };
        let summary = collapse(i.text());
        TimelineReasoning {
            label: label.into(),
            summary: (!summary.is_empty()).then_some(summary),
            text: i.text().into(),
            in_progress,
        }
    }
}

/// "Worked · 3 steps · cargo test".
fn work_tick(block: &Block) -> MinimapEntry {
    let items = block.items();
    let running = matches!(block, Block::Work { running: true, .. });
    let what = items
        .iter()
        .find_map(|i| i.kind.command.as_ref().or(i.kind.path.as_ref()));
    let n = items.len();
    let preview = format!(
        "{} · {n} step{}{}",
        if running { "Working" } else { "Worked" },
        if n == 1 { "" } else { "s" },
        what.map(|w| format!(" · {w}")).unwrap_or_default()
    );
    minimap::entry(block.id(), MinimapKind::Work, preview, None)
}

/// "Todo List" for `todo_list`.
fn type_words(item: &Item) -> String {
    let kind = match item.kind.ty {
        // The name is only in the JSON.
        Type::Newer => serde_json::from_str(&item.raw)
            .map(|json: serde_json::Value| json["kind"]["type"].clone())
            .unwrap_or_default(),
        ty => serde_json::to_value(ty).unwrap_or_default(),
    };
    let ty = kind.as_str().unwrap_or_default();
    let word = |w: &str| {
        let mut c = w.chars();
        let first = c.next().map(|f| f.to_uppercase().collect::<String>());
        first.unwrap_or_default() + &c.as_str().to_lowercase()
    };
    ty.split('_').map(word).collect::<Vec<_>>().join(" ")
}

/// The state of a thread that is not on screen, from its `ThreadSummary`.
#[uniffi::export]
pub fn thread_status_line(
    thread_json: String,
    read_only: bool,
    connected: bool,
) -> Result<Option<ThreadStatusLine>, LogicError> {
    let thread: Thread = serde_json::from_str(&thread_json).map_err(LogicError::json)?;
    let none: &[Arc<Item>] = &[];
    Ok(status::line(&thread, none, read_only).map(|l| l.when_connected(connected)))
}
