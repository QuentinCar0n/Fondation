//! Telegram channel: an outgoing long poll per bot (`getUpdates`, never a webhook), the sender
//! allow list, and replies split to Telegram's limits.
//!
//! Only private chats with a listed, human sender reach the inbox; everything else is counted
//! and dropped without an answer. The offset is written before the inbox push (at most once:
//! a crash in between loses a message but never replays an order that drives the Mac). The
//! first poll of a fresh channel skips the backlog (`offset = -1`).
//!
//! Status texts and logs are fixed per error kind: never Telegram's description, the token, a
//! sender id, a first name or a message text.

use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use parking_lot::Mutex;
use tokio_util::sync::CancellationToken;

use super::config::{ChannelState, UnknownSender};
use super::telegram_api::{TelegramApi, TgError, TgMessage, TgUpdate};
use super::{
    Channel, ChannelError, ChannelHealth, ChannelKind, ChannelStatus, InboxSink, MAX_CHUNK_UTF16,
    MAX_CHUNKS, channel_body, split_message,
};
use crate::inbox::InboxSource;

/// Status text of a 409: a webhook on the token, or another poller on the same token. No
/// automatic `deleteWebhook`: the token may serve elsewhere.
pub const CONFLICT_TEXT: &str = "A webhook is set on this token, or another app polls it.";
const UNAUTHORIZED_TEXT: &str = "Telegram refused this token.";
const RATE_LIMITED_TEXT: &str = "Telegram asked Fondation to slow down.";
const API_TEXT: &str = "Telegram returned an error.";
const NETWORK_TEXT: &str = "Telegram could not be reached.";
const CURSOR_TEXT: &str = "Could not save the channel position.";
const BAD_CHAT_TEXT: &str = "This conversation is not a Telegram chat.";

/// Wait after a 409 before polling again.
const CONFLICT_WAIT: Duration = Duration::from_secs(30);
/// First wait after any other failed poll; doubles up to `MAX_BACKOFF`.
const FIRST_BACKOFF: Duration = Duration::from_secs(2);
const MAX_BACKOFF: Duration = Duration::from_secs(60);
/// Telegram FAQ: in a single chat, avoid more than one message per second.
const CHUNK_GAP: Duration = Duration::from_secs(1);
/// Tries of one `sendMessage`, the first included, when Telegram answers 429.
const SEND_ATTEMPTS: u32 = 3;
/// Longest `retry_after` a reply waits for; past it the reply fails at once.
const MAX_SEND_RETRY_AFTER_SECS: u64 = 60;

/// Fixed text of an error, for a status or a `ChannelError`.
pub fn status_text(e: &TgError) -> &'static str {
    match e {
        TgError::Unauthorized => UNAUTHORIZED_TEXT,
        TgError::Conflict(_) => CONFLICT_TEXT,
        TgError::RateLimited { .. } => RATE_LIMITED_TEXT,
        TgError::Api { .. } => API_TEXT,
        TgError::Network(_) => NETWORK_TEXT,
    }
}

/// Error kind for the logs.
fn error_kind(e: &TgError) -> &'static str {
    match e {
        TgError::Unauthorized => "unauthorized",
        TgError::Conflict(_) => "conflict",
        TgError::RateLimited { .. } => "rate_limited",
        TgError::Api { .. } => "api",
        TgError::Network(_) => "network",
    }
}

fn now_ms() -> i64 {
    chrono::Utc::now().timestamp_millis()
}

/// Sends replies to the private chat a message came from.
pub struct TelegramChannel {
    api: Arc<TelegramApi>,
}

impl TelegramChannel {
    pub fn new(api: Arc<TelegramApi>) -> Self {
        Self { api }
    }

    /// One message, retried after a 429 (waiting `retry_after`), [`SEND_ATTEMPTS`] tries at
    /// most. Any other error fails at once.
    async fn send_chunk(&self, chat_id: i64, text: &str) -> Result<(), ChannelError> {
        let mut attempt = 1;
        loop {
            let e = match self.api.send_message(chat_id, text).await {
                Ok(()) => return Ok(()),
                Err(e) => e,
            };
            if let TgError::RateLimited { retry_after_secs } = e
                && attempt < SEND_ATTEMPTS
                && retry_after_secs <= MAX_SEND_RETRY_AFTER_SECS
            {
                tracing::info!(attempt, retry_after_secs, "bots_telegram_send_rate_limited");
                tokio::time::sleep(Duration::from_secs(retry_after_secs)).await;
                attempt += 1;
                continue;
            }
            tracing::warn!(error = error_kind(&e), attempt, "bots_telegram_send_failed");
            return Err(match e {
                TgError::Unauthorized => ChannelError::Config(UNAUTHORIZED_TEXT.into()),
                other => ChannelError::Remote(status_text(&other).into()),
            });
        }
    }
}

#[async_trait]
impl Channel for TelegramChannel {
    fn kind(&self) -> ChannelKind {
        ChannelKind::Telegram
    }

    /// `conversation_ref` is the decimal chat id of a private chat (a user's id, positive);
    /// a group id (negative) is refused: the reply would go to the whole group. The text is
    /// split into at most [`MAX_CHUNKS`] messages, one second apart.
    async fn send(&self, conversation_ref: &str, text: &str) -> Result<(), ChannelError> {
        let chat_id: i64 = conversation_ref
            .trim()
            .parse()
            .map_err(|_| ChannelError::Config(BAD_CHAT_TEXT.into()))?;
        if chat_id <= 0 {
            return Err(ChannelError::NotAllowed);
        }
        let chunks = split_message(text, MAX_CHUNK_UTF16, MAX_CHUNKS);
        for (i, chunk) in chunks.iter().enumerate() {
            if i > 0 {
                tokio::time::sleep(CHUNK_GAP).await;
            }
            self.send_chunk(chat_id, chunk).await?;
        }
        tracing::debug!(chunks = chunks.len(), "bots_telegram_reply_sent");
        Ok(())
    }
}

/// What one `getUpdates` brought.
enum Batch {
    /// First poll of a fresh channel (`offset = -1`): only moves the offset past them.
    Backlog(Vec<TgUpdate>),
    Updates(Vec<TgUpdate>),
}

enum PollError {
    Tg(TgError),
    /// The offset could not be written: nothing more is pushed until it can be.
    Cursor,
}

/// Fate of one update's message.
enum Verdict<'a> {
    Accept {
        chat_id: i64,
        name: &'a str,
        text: &'a str,
    },
    Unsupported,
    Unknown(Option<UnknownSender>),
}

/// Accepted only from a private chat, a human sender and a listed id. The text of a refused
/// message is not read.
fn judge<'a>(m: &'a TgMessage, allowed: &[i64]) -> Verdict<'a> {
    let private = m.chat.kind == "private";
    let Some(from) = m.from.as_ref() else {
        return Verdict::Unknown(None);
    };
    if !private {
        return Verdict::Unknown(None);
    }
    if from.is_bot || !allowed.contains(&from.id) {
        return Verdict::Unknown(Some(UnknownSender {
            id: from.id.to_string(),
            name: from.first_name.clone(),
        }));
    }
    match m.text.as_deref() {
        Some(text) => Verdict::Accept {
            chat_id: m.chat.id,
            name: &from.first_name,
            text,
        },
        None => Verdict::Unsupported,
    }
}

/// The long poll of one bot's Telegram channel.
pub struct TelegramRunner {
    pub bot_id: String,
    pub api: Arc<TelegramApi>,
    pub state: Arc<ChannelState>,
    pub sink: Arc<dyn InboxSink>,
    pub status: Arc<Mutex<ChannelStatus>>,
    /// Long poll length: 50 in production, 1 in tests.
    pub poll_timeout_secs: u32,
}

impl TelegramRunner {
    /// Polls until `cancel`. `Connecting`, then `Connected` after the first call that works.
    /// A refused token sets `Error` and ends the loop (until the channel is configured again);
    /// a 409 sets `Error` and polls again after 30 s; any other failure sets `Error` and waits
    /// 2, 4, 8... 60 s. Cancelling never cuts an update between its offset and its push.
    pub async fn run(self, cancel: CancellationToken) {
        self.set_status(ChannelHealth::Connecting, None);
        tracing::info!(bot_id = %self.bot_id, "bots_telegram_poll_started");
        let mut backoff = FIRST_BACKOFF;
        // The first call does not long-poll, so the status turns `Connected` at once.
        let mut timeout = 0;
        loop {
            let fetched = tokio::select! {
                biased;
                _ = cancel.cancelled() => break,
                r = self.fetch(timeout) => r,
            };
            let result = match fetched {
                Ok(batch) => self.process(batch).await,
                Err(e) => Err(PollError::Tg(e)),
            };
            let wait = match result {
                Ok(_) => {
                    self.set_status(ChannelHealth::Connected, None);
                    backoff = FIRST_BACKOFF;
                    timeout = self.poll_timeout_secs;
                    continue;
                }
                Err(PollError::Tg(TgError::Unauthorized)) => {
                    self.fail(&TgError::Unauthorized, UNAUTHORIZED_TEXT);
                    return;
                }
                Err(PollError::Tg(e @ TgError::Conflict(_))) => {
                    self.fail(&e, CONFLICT_TEXT);
                    CONFLICT_WAIT
                }
                Err(PollError::Tg(e)) => {
                    self.fail(&e, status_text(&e));
                    let wait = match e {
                        TgError::RateLimited { retry_after_secs } => {
                            backoff.max(Duration::from_secs(retry_after_secs))
                        }
                        _ => backoff,
                    };
                    backoff = (backoff * 2).min(MAX_BACKOFF);
                    wait.min(MAX_BACKOFF)
                }
                Err(PollError::Cursor) => {
                    tracing::warn!(bot_id = %self.bot_id, error = "cursor", "bots_telegram_poll_failed");
                    self.set_status(ChannelHealth::Error, Some(CURSOR_TEXT));
                    let wait = backoff;
                    backoff = (backoff * 2).min(MAX_BACKOFF);
                    wait
                }
            };
            tokio::select! {
                biased;
                _ = cancel.cancelled() => break,
                _ = tokio::time::sleep(wait) => {}
            }
        }
        tracing::info!(bot_id = %self.bot_id, "bots_telegram_poll_stopped");
    }

    /// One `getUpdates` and its processing; returns the number of entries pushed. Without a
    /// stored offset, skips the backlog and pushes nothing.
    pub async fn poll_once(&self) -> Result<usize, TgError> {
        let batch = self.fetch(self.poll_timeout_secs).await?;
        self.process(batch).await.map_err(|e| match e {
            PollError::Tg(e) => e,
            PollError::Cursor => TgError::Api {
                code: 0,
                description: CURSOR_TEXT.into(),
            },
        })
    }

    async fn fetch(&self, timeout_secs: u32) -> Result<Batch, TgError> {
        match self.state.telegram_offset(&self.bot_id) {
            // "All previous updates will be forgotten": only the last one comes back.
            None => Ok(Batch::Backlog(self.api.get_updates(Some(-1), 0).await?)),
            Some(offset) => Ok(Batch::Updates(
                self.api.get_updates(Some(offset), timeout_secs).await?,
            )),
        }
    }

    async fn process(&self, batch: Batch) -> Result<usize, PollError> {
        let updates = match batch {
            Batch::Backlog(ups) => {
                // An empty queue still stores an offset (0: every future update), so the next
                // poll long-polls instead of asking for the backlog again.
                let next = ups.iter().map(|u| u.update_id + 1).max().unwrap_or(0);
                self.save_offset(next)?;
                tracing::info!(bot_id = %self.bot_id, skipped = ups.len(), "bots_telegram_backlog_skipped");
                return Ok(0);
            }
            Batch::Updates(ups) => ups,
        };
        let config = self.state.config(&self.bot_id);
        let allowed = config
            .telegram
            .map(|t| t.allowed_user_ids)
            .unwrap_or_default();
        let mut offset = self.state.telegram_offset(&self.bot_id).unwrap_or(0);
        let (mut pushed, mut ignored, mut unsupported) = (0usize, 0usize, 0usize);
        for update in &updates {
            if update.update_id < offset {
                continue; // already confirmed: never seen twice
            }
            offset = update.update_id + 1;
            // The cursor first: a crash after this line loses the message, never replays it.
            self.save_offset(offset)?;
            let Some(message) = update.message.as_ref() else {
                continue;
            };
            match judge(message, &allowed) {
                Verdict::Accept {
                    chat_id,
                    name,
                    text,
                } => {
                    let body = channel_body(ChannelKind::Telegram, name, text);
                    match self
                        .sink
                        .push(
                            &self.bot_id,
                            InboxSource::Telegram,
                            chat_id.to_string(),
                            body,
                        )
                        .await
                    {
                        Ok(()) => {
                            pushed += 1;
                            let at = now_ms();
                            self.status.lock().last_message_ms = Some(at);
                            self.state.record_telegram_message(&self.bot_id, at);
                        }
                        Err(_) => {
                            // Lost (at most once); the sink's error text is not logged.
                            tracing::warn!(bot_id = %self.bot_id, "bots_telegram_inbox_push_failed");
                        }
                    }
                }
                Verdict::Unsupported => {
                    unsupported += 1;
                    self.state
                        .record_unsupported(ChannelKind::Telegram, Some(&self.bot_id));
                    let mut st = self.status.lock();
                    st.unsupported = st.unsupported.saturating_add(1);
                }
                Verdict::Unknown(who) => {
                    ignored += 1;
                    self.state.record_telegram_unknown(&self.bot_id, who);
                    let mut st = self.status.lock();
                    st.ignored_unknown = st.ignored_unknown.saturating_add(1);
                }
            }
        }
        if !updates.is_empty() {
            tracing::debug!(
                bot_id = %self.bot_id,
                updates = updates.len(),
                pushed,
                ignored,
                unsupported,
                "bots_telegram_updates"
            );
        }
        Ok(pushed)
    }

    fn save_offset(&self, offset: i64) -> Result<(), PollError> {
        self.state
            .set_telegram_offset(&self.bot_id, offset)
            .map_err(|_| PollError::Cursor)
    }

    fn set_status(&self, health: ChannelHealth, error: Option<&str>) {
        let mut st = self.status.lock();
        st.health = health;
        st.last_error = error.map(str::to_string);
    }

    fn fail(&self, e: &TgError, text: &str) {
        tracing::warn!(bot_id = %self.bot_id, error = error_kind(e), "bots_telegram_poll_failed");
        self.set_status(ChannelHealth::Error, Some(text));
    }
}
