//! Why the orchestrator refuses a command.

use thiserror::Error;

#[derive(Debug, Error, PartialEq, Eq)]
pub enum OrchestratorError {
    #[error("project not found: {0}")]
    ProjectNotFound(String),
    #[error("thread not found: {0}")]
    ThreadNotFound(String),
    #[error("thread is busy (state={0}); use steer or queue instead")]
    ThreadBusy(&'static str),
    #[error("cannot steer thread in state {0}")]
    CannotSteer(&'static str),
    #[error("no pending request {0} on thread")]
    PendingRequestNotFound(String),
    #[error("provider cannot rollback conversation; refusing workspace revert")]
    RollbackUnsupportedByProvider,
    #[error("empty message text without attachments")]
    EmptyTurn,
    #[error("plan item not found: {0}")]
    PlanItemNotFound(String),
    /// `ApprovePlan` on a plan already approved or sent back for revision.
    #[error("This plan was already answered.")]
    PlanAlreadyDecided(String),
    #[error("invalid ordinal {0}: the timeline can only be truncated from ordinal 2")]
    InvalidOrdinal(u64),
    #[error("unknown thread list section {0}")]
    InvalidSection(String),
    #[error("auto-settle rejected: {0}")]
    AutoSettleRejected(&'static str),
    /// [wave19] An answer carries more files than PROVIDER_SEND_TURN_MAX_ATTACHMENTS.
    #[error("Too many attachments.")]
    TooManyAttachments,
    /// `buildPendingUserInputAnswers` returned null: an answer is missing or invalid.
    #[error("invalid answer: {0}")]
    InvalidAnswer(String),
    /// Archive of a running thread: the client must interrupt it first.
    #[error("This thread is working. Interrupt it first, then try again.")]
    ThreadWorking,
    /// Delete of a chat whose sub-agents still work or wait: their results would go nowhere (#12).
    #[error("This chat has sub-agents at work. Stop them first, then try again.")]
    SubagentsWorking,
    /// A new turn, queued turn or steer on an archived thread: archived threads are read-only.
    #[error("thread_archived: This thread is archived. Unarchive it to continue.")]
    ThreadArchived,
    /// A bot's home thread lives as long as its bot: settle and archive are refused.
    #[error("A bot's home thread cannot be settled or archived. Delete the bot instead.")]
    BotHomeThread,
    /// Delete of a bot's home thread (or of its project) while the bot still uses it.
    #[error("A bot's home thread cannot be deleted. Delete the bot instead.")]
    BotHomeThreadDelete,
    /// Move to another project, a worktree or another folder: the bot runs in its own folder.
    #[error("A bot's home thread cannot be moved.")]
    BotHomeThreadMove,
    /// A bot's project holds only what the bot made: no thread moves into it.
    #[error("A thread cannot be moved into a bot's project.")]
    MoveIntoBotProject,
    /// An archived home thread means its bot was deleted: it stays archived.
    #[error("This thread belonged to a deleted bot and cannot be unarchived. Delete it instead.")]
    DeletedBotHomeThread,
    /// A `prj_bot_` project, a thread in one, or a `bot:` thread, made by anyone but the bot.
    #[error("Bot projects are reserved for their bot.")]
    BotProjectReserved,
    /// `ContinueWithAccount` on a thread that is not paused on a usage limit.
    #[error("This thread is not paused on a usage limit.")]
    NotLimited,
    /// `SendTurn` with the run id of the thread's current or last run.
    #[error("run {0} already ran on this thread")]
    RunIdReused(String),
    /// A sub-agent starting a sub-agent, or a sub-agent turned into a coordinator (#12): one
    /// level only.
    #[error("A sub-agent cannot start its own sub-agents.")]
    NestedSubagent,
    /// "Open as thread" on a chat that is not a sub-agent (#12).
    #[error("This chat is not a sub-agent.")]
    NotASubagent,
    /// A command type this build does not know: the client is newer than the daemon.
    #[error(
        "unsupported_command: this command needs a newer Fondation on the Mac. Update it, then try again."
    )]
    UnsupportedCommand,
}
