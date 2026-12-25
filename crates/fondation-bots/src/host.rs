//! The seam between bots and the rest of the daemon (threads, turns, cards, events).

use std::path::Path;
use std::pin::Pin;

use serde_json::Value;

use crate::approvals::CardAnswer;
use crate::inbox::InboxOrigin;
use crate::journal::JournalEntry;
use crate::model::{Bot, BotEngine, BotMode, BotStatus};

/// One turn to run in a bot home thread.
#[derive(Debug, Clone, PartialEq)]
pub struct HomeTurn {
    pub thread_id: String,
    pub run_id: String,
    pub text: String,
    pub sender: Option<fondation_protocol::QueuedSender>,
    pub system_notes: Vec<String>,
    /// Mode the provider runs this turn with: the bot's mode, Supervised at most for a webhook
    /// entry (`policy::effective_mode`). Sent on every turn, so a local turn restores the
    /// bot's mode after a webhook one.
    pub mode: BotMode,
}

/// State of a home-thread turn as seen by the scheduler.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TurnPoll {
    Running,
    WaitingQuota { reset_at_ms: i64 },
    Done { report: Option<String> },
    Failed { code: String },
    Cancelled,
}

/// Approval card shown to the user for a sensitive action.
#[derive(Debug, Clone, PartialEq)]
pub struct CardRequest {
    pub bot_id: String,
    pub bot_name: String,
    pub thread_id: String,
    pub request_id: String,
    pub title: String,
    pub detail: String,
    pub preview_path: Option<String>,
    pub preview_target: Option<[f64; 4]>,
}

/// Event pushed to clients.
#[derive(Debug, Clone, PartialEq)]
pub enum BotEvent {
    Updated {
        bot_id: String,
        status: BotStatus,
        status_reason: Option<String>,
    },
    Journal {
        bot_id: String,
        entry: JournalEntry,
    },
    Stopped {
        stopped: bool,
    },
    /// The screen lease moved: the bot that drives the screen now, or none.
    ScreenHolder {
        bot_id: Option<String>,
    },
    /// The bot was deleted: clients drop it.
    Deleted {
        bot_id: String,
    },
}

/// Synchronous host operations implemented by the daemon (and by `FakeHost` in tests).
pub trait BotHost: Send + Sync {
    fn create_home_thread(&self, bot: &Bot, work_dir: &Path) -> Result<String, String>;
    fn set_thread_engine(
        &self,
        thread_id: &str,
        mode: BotMode,
        engine: &BotEngine,
    ) -> Result<(), String>;
    fn archive_thread(&self, thread_id: &str) -> Result<(), String>;
    fn start_home_turn(&self, turn: HomeTurn) -> Result<(), String>;
    /// [`Self::start_home_turn`] with the origin of the inbox entry the turn runs. The daemon
    /// keys the turn's MCP servers on it (a webhook turn gets only `fondation-computer`);
    /// `start_home_turn` alone is a local turn.
    fn start_home_turn_from(&self, turn: HomeTurn, origin: InboxOrigin) -> Result<(), String> {
        let _ = origin;
        self.start_home_turn(turn)
    }
    fn poll_turn(&self, thread_id: &str, run_id: &str) -> TurnPoll;
    fn current_run_id(&self, thread_id: &str) -> Option<String>;
    fn cancel_turn(&self, thread_id: &str);
    fn post_report(&self, thread_id: &str, text: &str);
    fn open_card(&self, card: &CardRequest) -> Result<(), String>;
    fn close_card(&self, thread_id: &str, request_id: &str, answer: CardAnswer);
    fn publish(&self, ev: BotEvent);
    /// An `html_*` tool or `media_send` in a home thread: the tool's JSON answer, `Err` for an
    /// error. The default (a host without a timeline) refuses.
    fn show(&self, _thread_id: &str, tool: &str, _args: Value) -> ShowFuture {
        let text = format!("{tool}: not available");
        Box::pin(std::future::ready(Err(text)))
    }
    /// `request_secret` in a home thread: waits for the person, answers with paths of files,
    /// never with a value. The default (a host without password managers) refuses.
    fn request_secret(&self, _thread_id: &str, _args: Value) -> ShowFuture {
        Box::pin(std::future::ready(Err(
            "request_secret: not available".into()
        )))
    }
}

/// The answer of a tool the daemon runs for a bot: its text, `Err` for an error.
pub type ShowFuture = Pin<Box<dyn Future<Output = Result<String, String>> + Send>>;
