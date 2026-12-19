//! Telegram channel: an outgoing long poll per bot (`getUpdates`, never a webhook), the sender
//! allow list, and replies split to Telegram's limits.
//!
//! Only private chats with a listed, human sender reach the inbox, and only text the sender
//! wrote: a forwarded message or one sent through an inline bot is someone else's text and is
//! never pushed. Everything else is counted and dropped without an answer. The offset is
//! written before the inbox push (at most once: a crash in between loses a message but never
//! replays an order that drives the Mac). The first poll of a fresh channel skips the backlog
//! (`offset = -1`); a store that cannot be read is an error, never a fresh channel.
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
use crate::error_codes::status as status_codes;
use crate::inbox::InboxSource;

/// Status text of a 409: a webhook on the token, or another poller on the same token. No
/// automatic `deleteWebhook`: the token may serve elsewhere.
pub const CONFLICT_TEXT: &str = "A webhook is set on this token, or another app polls it.";
/// Offset could not be written to the store (`TgError::Local`).
pub const CURSOR_SAVE_TEXT: &str = "Could not save the channel position.";
/// Offset could not be read from the store (`TgError::Local`).
pub const CURSOR_READ_TEXT: &str = "Could not read the channel position.";
/// `last_error` after an accepted message could not be written to the inbox; the channel
/// stays `Connected`.
pub const PUSH_FAILED_TEXT: &str = "A message could not be saved.";
const UNAUTHORIZED_TEXT: &str = "Telegram refused this token.";
const RATE_LIMITED_TEXT: &str = "Telegram asked Fondation to slow down.";
const API_TEXT: &str = "Telegram returned an error.";
const NETWORK_TEXT: &str = "Telegram could not be reached.";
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
        TgError::Local(text) => text,
    }
}

/// Stable status code of an error (`error_codes::status`): a refused token has its own.
pub fn status_code(e: &TgError) -> &'static str {
    match e {
        TgError::Unauthorized => status_codes::TOKEN_REFUSED,
        _ => status_codes::CHANNEL_FAILED,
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
        TgError::Local(_) => "local_store",
    }
}

fn now_ms() -> i64 {
    chrono::Utc::now().timestamp_millis()
}

/// Sends replies to the private chat a message came from.
pub struct TelegramChannel {
    /// For the logs only.
    bot_id: String,
    api: Arc<TelegramApi>,
}

impl TelegramChannel {
    pub fn new(bot_id: impl Into<String>, api: Arc<TelegramApi>) -> Self {
        Self {
            bot_id: bot_id.into(),
            api,
        }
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
                tracing::info!(
                    bot_id = %self.bot_id,
                    attempt,
                    retry_after_secs,
                    "bots_telegram_send_rate_limited"
                );
                tokio::time::sleep(Duration::from_secs(retry_after_secs)).await;
                attempt += 1;
                continue;
            }
            tracing::warn!(
                bot_id = %self.bot_id,
                error = error_kind(&e),
                attempt,
                "bots_telegram_send_failed"
            );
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
        let chat_id: i64 = conversation_ref.trim().parse().map_err(|_| {
            tracing::warn!(bot_id = %self.bot_id, "bots_telegram_send_bad_conversation");
            ChannelError::Config(BAD_CHAT_TEXT.into())
        })?;
        if chat_id <= 0 {
            tracing::warn!(bot_id = %self.bot_id, "bots_telegram_send_to_group_refused");
            return Err(ChannelError::NotAllowed);
        }
        let chunks = split_message(text, MAX_CHUNK_UTF16, MAX_CHUNKS);
        for (i, chunk) in chunks.iter().enumerate() {
            if i > 0 {
                tokio::time::sleep(CHUNK_GAP).await;
            }
            self.send_chunk(chat_id, chunk).await?;
        }
        tracing::debug!(bot_id = %self.bot_id, chunks = chunks.len(), "bots_telegram_reply_sent");
        Ok(())
    }
}

/// What one `getUpdates` brought.
enum Batch {
    /// First poll of a fresh channel (`offset = -1`): only moves the offset past them.
    Backlog(Vec<TgUpdate>),
    /// Updates from `offset` on.
    Updates { offset: i64, updates: Vec<TgUpdate> },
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

/// Accepted only from a private chat with a human sender on the list, whose chat is the
/// sender's own (`chat.id == from.id`: the reply goes to that id), and only text the sender
/// wrote. The text of a refused message is not read. A bot, or a sender outside a private
/// chat, is never listed as an unknown to allow.
fn judge<'a>(m: &'a TgMessage, allowed: &[i64]) -> Verdict<'a> {
    let Some(from) = m.from.as_ref() else {
        return Verdict::Unknown(None);
    };
    if m.chat.kind != "private" || from.is_bot || m.chat.id != from.id {
        return Verdict::Unknown(None);
    }
    if !allowed.contains(&from.id) {
        return Verdict::Unknown(Some(UnknownSender {
            id: from.id.to_string(),
            name: from.first_name.clone(),
        }));
    }
    // Forwarded or sent through an inline bot: someone else wrote it, and the bot would take
    // it for the user's own words.
    if m.is_forwarded_or_via_bot() {
        return Verdict::Unsupported;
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
    /// a 409 sets `Error` and polls again after 30 s; any other failure (a store failure
    /// included) sets `Error` and waits 2, 4, 8... 60 s. The offset reached is kept in memory:
    /// a store that loses it never sends the poll back to the backlog (`-1`). Cancelling never
    /// cuts an update between its offset and its push.
    pub async fn run(self, cancel: CancellationToken) {
        self.set_status(ChannelHealth::Connecting, None);
        tracing::info!(bot_id = %self.bot_id, "bots_telegram_poll_started");
        let mut backoff = FIRST_BACKOFF;
        let mut known: Option<i64> = None;
        // The first call does not long-poll, so the status turns `Connected` at once.
        let mut timeout = 0;
        loop {
            let fetched = tokio::select! {
                biased;
                _ = cancel.cancelled() => break,
                r = self.fetch(timeout, known) => r,
            };
            let result = match fetched {
                Ok(batch) => self.process(batch).await,
                Err(e) => Err(e),
            };
            let wait = match result {
                Ok(reached) => {
                    known = reached.offset.max(known);
                    let mut st = self.status.lock();
                    st.health = ChannelHealth::Connected;
                    if st.last_error.as_deref() != Some(PUSH_FAILED_TEXT) {
                        st.clear_error();
                    }
                    backoff = FIRST_BACKOFF;
                    timeout = self.poll_timeout_secs;
                    continue;
                }
                Err(TgError::Unauthorized) => {
                    self.fail(&TgError::Unauthorized);
                    return;
                }
                Err(e @ TgError::Conflict(_)) => {
                    self.fail(&e);
                    CONFLICT_WAIT
                }
                Err(e) => {
                    self.fail(&e);
                    let wait = match e {
                        TgError::RateLimited { retry_after_secs } => {
                            backoff.max(Duration::from_secs(retry_after_secs))
                        }
                        _ => backoff,
                    };
                    backoff = (backoff * 2).min(MAX_BACKOFF);
                    wait.min(MAX_BACKOFF)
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
    /// stored offset, skips the backlog and pushes nothing. A store failure is
    /// `TgError::Local` with a fixed text.
    pub async fn poll_once(&self) -> Result<usize, TgError> {
        let batch = self.fetch(self.poll_timeout_secs, None).await?;
        Ok(self.process(batch).await?.pushed)
    }

    /// `known` is the offset this runner already reached: used when the stored one is missing
    /// or behind it. A store read failure is an error, never "no offset".
    async fn fetch(&self, timeout_secs: u32, known: Option<i64>) -> Result<Batch, TgError> {
        let stored = self
            .state
            .try_telegram_offset(&self.bot_id)
            .map_err(|_| TgError::Local(CURSOR_READ_TEXT))?;
        match stored.max(known) {
            // "All previous updates will be forgotten": only the last one comes back.
            None => Ok(Batch::Backlog(self.api.get_updates(Some(-1), 0).await?)),
            Some(offset) => Ok(Batch::Updates {
                offset,
                updates: self.api.get_updates(Some(offset), timeout_secs).await?,
            }),
        }
    }

    async fn process(&self, batch: Batch) -> Result<Processed, TgError> {
        let (mut offset, updates) = match batch {
            Batch::Backlog(ups) => {
                // An empty queue still stores an offset (0: every future update), so the next
                // poll long-polls instead of asking for the backlog again.
                let next = ups.iter().map(|u| u.update_id + 1).max().unwrap_or(0);
                self.save_offset(next)?;
                tracing::info!(bot_id = %self.bot_id, skipped = ups.len(), "bots_telegram_backlog_skipped");
                return Ok(Processed {
                    pushed: 0,
                    offset: Some(next),
                });
            }
            Batch::Updates { offset, updates } => (offset, updates),
        };
        let config = self.state.config(&self.bot_id);
        let allowed = config
            .telegram
            .map(|t| t.allowed_user_ids)
            .unwrap_or_default();
        let (mut pushed, mut ignored, mut unsupported) = (0usize, 0usize, 0usize);
        for update in &updates {
            if update.update_id < offset {
                continue; // already confirmed: never seen twice
            }
            // The cursor first: a crash after this line loses the message, never replays it.
            self.save_offset(update.update_id + 1)?;
            offset = update.update_id + 1;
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
                    let result = self
                        .sink
                        .push(
                            &self.bot_id,
                            InboxSource::Telegram,
                            chat_id.to_string(),
                            body,
                        )
                        .await;
                    if result.is_ok() {
                        pushed += 1;
                        let at = now_ms();
                        {
                            let mut st = self.status.lock();
                            st.last_message_ms = Some(at);
                            if st.last_error.as_deref() == Some(PUSH_FAILED_TEXT) {
                                st.clear_error();
                            }
                        }
                        self.state.record_telegram_message(&self.bot_id, at);
                    } else {
                        // Lost (at most once); the sink's error text is neither logged nor
                        // shown. The channel itself still works: health is left as it is.
                        tracing::warn!(bot_id = %self.bot_id, "bots_telegram_inbox_push_failed");
                        self.status
                            .lock()
                            .set_error(PUSH_FAILED_TEXT, status_codes::CHANNEL_FAILED);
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
        Ok(Processed {
            pushed,
            offset: Some(offset),
        })
    }

    fn save_offset(&self, offset: i64) -> Result<(), TgError> {
        self.state
            .set_telegram_offset(&self.bot_id, offset)
            .map_err(|_| TgError::Local(CURSOR_SAVE_TEXT))
    }

    fn set_status(&self, health: ChannelHealth, error: Option<(&str, &str)>) {
        let mut st = self.status.lock();
        st.health = health;
        match error {
            Some((text, code)) => st.set_error(text, code),
            None => st.clear_error(),
        }
    }

    fn fail(&self, e: &TgError) {
        tracing::warn!(bot_id = %self.bot_id, error = error_kind(e), "bots_telegram_poll_failed");
        self.set_status(ChannelHealth::Error, Some((status_text(e), status_code(e))));
    }
}

/// Result of one processed batch.
struct Processed {
    pushed: usize,
    /// Offset reached (already stored).
    offset: Option<i64>,
}
