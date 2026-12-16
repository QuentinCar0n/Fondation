//! iMessage channel: the daemon never reads `chat.db` itself. The Computer Helper, which holds
//! Full Disk Access, answers `imessage_poll` with the rows after a ROWID cursor and sends
//! replies through Messages with `imessage_send`.
//!
//! Only 1:1 iMessage chats (never SMS, never a group) with a listed sender reach the inbox, and
//! a handle belongs to one bot: routing is by sender. Messages from the user's own Apple ID are
//! skipped (they include the bot's replies). An unknown sender or a group is only counted:
//! these are the user's ordinary messages, so neither the handle nor the text is kept. A row
//! older than 24 hours when read is skipped (plan decision 4, the window Telegram keeps).
//!
//! The cursor is written before the inbox push (at most once: a crash in between loses a
//! message but never replays an order that drives the Mac). The first poll of a fresh channel
//! puts the cursor on `MAX(ROWID)`; a store that cannot be read is an error, never a fresh
//! channel. Status texts and logs are fixed: never a handle or a message text.

use std::collections::HashMap;
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use parking_lot::{Mutex, RwLock};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

use super::config::{ChannelState, normalize_handle};
use super::{
    Channel, ChannelError, ChannelHealth, ChannelKind, ChannelStatus, InboxSink, MAX_CHUNK_UTF16,
    MAX_CHUNKS, channel_body, split_message,
};
use crate::computer::{HelperClient, HelperError, HelperRequest, IMESSAGE_POLL, IMESSAGE_SEND};
use crate::inbox::InboxSource;
use crate::model::BotWorkspace;

/// A row older than this when read is skipped (plan decision 4).
pub const STALE_AFTER_MS: i64 = 24 * 3600 * 1000;
/// Rows asked per `imessage_poll`.
pub const POLL_LIMIT: i64 = 200;
/// The only service answered: never SMS (or RCS), whose replies would leave through the
/// carrier.
pub const IMESSAGE_SERVICE: &str = "iMessage";

/// `permission_missing` / `full_disk_access` from the helper.
pub const FULL_DISK_ACCESS_TEXT: &str = "Full Disk Access is off for FondationComputerHelper.";
/// `permission_missing` / `automation_messages` from the helper.
pub const AUTOMATION_TEXT: &str = "Fondation is not allowed to control Messages.";
/// `permission_missing` / `daemon_only`: the helper did not recognise this daemon as the
/// Fondation daemon (socket peer check), or any other permission it names.
pub const DAEMON_REFUSED_TEXT: &str = "Fondation Computer Helper refused this daemon.";
/// The helper is not running, refused the token, or timed out.
pub const HELPER_UNAVAILABLE_TEXT: &str = "Fondation Computer Helper is not running.";
/// `helper_unavailable` / `chat_db_unreadable: ...`: the helper opened nothing readable.
pub const CHAT_DB_UNREADABLE_TEXT: &str = "The Messages history could not be read.";
/// `helper_unavailable` / `messages_failed: ...`: osascript failed or timed out.
pub const MESSAGES_FAILED_TEXT: &str = "Messages could not send the reply.";
/// Any other helper failure (bad arguments, unreadable reply...).
pub const HELPER_ERROR_TEXT: &str = "Fondation Computer Helper returned an error.";
/// `imessage_send` refused while the global stop is on.
pub const STOPPED_TEXT: &str = "The reply was not sent: Fondation is stopped.";
/// The cursor could not be written to the store.
pub const CURSOR_SAVE_TEXT: &str = super::telegram::CURSOR_SAVE_TEXT;
/// The cursor could not be read from the store.
pub const CURSOR_READ_TEXT: &str = super::telegram::CURSOR_READ_TEXT;
/// `last_error` after an accepted message could not be written to the inbox; the channel
/// stays `Connected`.
pub const PUSH_FAILED_TEXT: &str = super::telegram::PUSH_FAILED_TEXT;
const BAD_HANDLE_TEXT: &str = "This conversation is not an iMessage address.";

/// Wait between two polls that worked.
const POLL_INTERVAL: Duration = Duration::from_secs(2);
/// First wait after a failed poll; doubles up to `MAX_BACKOFF`.
const FIRST_BACKOFF: Duration = Duration::from_secs(2);
const MAX_BACKOFF: Duration = Duration::from_secs(30);

fn yes() -> bool {
    true
}

/// One `chat.db` row as the helper sends it. A nil field comes as `null`; an older helper
/// left it out: every optional field has a default, so both read as `None`. A row that lacks
/// `isGroup` or `isFromMe` counts as a group or as the user's own (fail closed, never
/// answered); one without `dateMs` is stale.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IMessageRow {
    pub rowid: i64,
    #[serde(default)]
    pub guid: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub handle: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub chat_guid: Option<String>,
    #[serde(default = "yes")]
    pub is_group: bool,
    #[serde(default = "yes")]
    pub is_from_me: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub service: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    #[serde(default)]
    pub date_ms: i64,
}

/// Answer of `imessage_poll`: `max_rowid` covers every row read, skipped ones included
/// (reactions, system rows), so the cursor moves past them.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IMessagePoll {
    pub max_rowid: i64,
    #[serde(default)]
    pub rows: Vec<IMessageRow>,
}

/// Fate of one row.
#[derive(Debug, PartialEq)]
pub enum RowVerdict {
    Deliver {
        bot_id: String,
        handle: String,
        text: String,
    },
    /// Sent from this Mac's Apple ID (the bot's replies among them). Not counted.
    FromMe,
    /// Not on a listed handle. Counted, nothing kept.
    Unknown,
    /// A group chat, even from a listed handle: the reply would go to the whole group.
    /// Counted, nothing kept.
    Group,
    /// Older than [`STALE_AFTER_MS`] when read. Not counted.
    Stale,
    /// A listed sender's message without text (photo, sticker...). Counted as unsupported.
    NotText,
    /// SMS or another service. Not counted.
    NotIMessage,
}

/// Decides a row's fate, in this order: from me, not iMessage, unknown handle, group, stale,
/// no text. `routes` maps a normalised handle to the bot that owns it.
pub fn classify(row: &IMessageRow, now_ms: i64, routes: &HashMap<String, String>) -> RowVerdict {
    if row.is_from_me {
        return RowVerdict::FromMe;
    }
    if row.service.as_deref() != Some(IMESSAGE_SERVICE) {
        return RowVerdict::NotIMessage;
    }
    let Some(handle) = row.handle.as_deref().and_then(|h| normalize_handle(h).ok()) else {
        return RowVerdict::Unknown;
    };
    let Some(bot_id) = routes.get(&handle) else {
        return RowVerdict::Unknown;
    };
    if row.is_group {
        return RowVerdict::Group;
    }
    if now_ms.saturating_sub(row.date_ms) > STALE_AFTER_MS {
        return RowVerdict::Stale;
    }
    match row.text.as_deref() {
        Some(text) if !text.trim().is_empty() => RowVerdict::Deliver {
            bot_id: bot_id.clone(),
            handle,
            text: text.to_string(),
        },
        _ => RowVerdict::NotText,
    }
}

fn request(tool: &str, args: Value) -> HelperRequest {
    HelperRequest {
        id: uuid::Uuid::new_v4().to_string(),
        token: String::new(),
        tool: tool.to_string(),
        args,
        workspace: BotWorkspace::Session,
    }
}

/// Fixed text per helper error; the helper's own message only picks between the two
/// permissions, it is never shown.
fn helper_error(e: &HelperError) -> ChannelError {
    match e {
        HelperError::PermissionMissing(m) => ChannelError::PermissionMissing(
            match m.as_str() {
                "full_disk_access" => FULL_DISK_ACCESS_TEXT,
                "automation_messages" => AUTOMATION_TEXT,
                _ => DAEMON_REFUSED_TEXT,
            }
            .into(),
        ),
        HelperError::HelperUnavailable(m) if m.starts_with("chat_db_unreadable") => {
            ChannelError::Remote(CHAT_DB_UNREADABLE_TEXT.into())
        }
        HelperError::HelperUnavailable(m) if m.starts_with("messages_failed") => {
            ChannelError::Remote(MESSAGES_FAILED_TEXT.into())
        }
        HelperError::HelperUnavailable(_) => ChannelError::HelperUnavailable,
        HelperError::Stopped => ChannelError::Remote(STOPPED_TEXT.into()),
        _ => ChannelError::Remote(HELPER_ERROR_TEXT.into()),
    }
}

/// Text shown in the channel status for an error.
pub fn status_text(e: &ChannelError) -> String {
    match e {
        ChannelError::HelperUnavailable => HELPER_UNAVAILABLE_TEXT.to_string(),
        other => other.to_string(),
    }
}

fn error_kind(e: &ChannelError) -> &'static str {
    match e {
        ChannelError::Config(_) => "config",
        ChannelError::PermissionMissing(_) => "permission_missing",
        ChannelError::Remote(_) => "helper_error",
        ChannelError::HelperUnavailable => "helper_unavailable",
        ChannelError::NotAllowed => "not_allowed",
        ChannelError::Local(_) => "local_store",
    }
}

fn now_ms() -> i64 {
    chrono::Utc::now().timestamp_millis()
}

/// Sends replies to the handle a message came from, through the helper.
pub struct IMessageChannel {
    helper: Arc<dyn HelperClient>,
}

impl IMessageChannel {
    pub fn new(helper: Arc<dyn HelperClient>) -> Self {
        Self { helper }
    }
}

#[async_trait]
impl Channel for IMessageChannel {
    fn kind(&self) -> ChannelKind {
        ChannelKind::Imessage
    }

    /// `conversation_ref` is the sender's handle. The text is split into at most
    /// [`MAX_CHUNKS`] messages, one `imessage_send` each, in order. A failed chunk ends the
    /// reply and is never sent again: after a timeout Messages may still send it.
    async fn send(&self, conversation_ref: &str, text: &str) -> Result<(), ChannelError> {
        let handle = normalize_handle(conversation_ref).map_err(|_| {
            tracing::warn!("bots_imessage_send_bad_conversation");
            ChannelError::Config(BAD_HANDLE_TEXT.into())
        })?;
        let chunks = split_message(text, MAX_CHUNK_UTF16, MAX_CHUNKS);
        for (i, chunk) in chunks.iter().enumerate() {
            let req = request(IMESSAGE_SEND, json!({ "handle": handle, "text": chunk }));
            if let Err(e) = self.helper.call(req).await {
                tracing::warn!(error = e.code(), chunk = i, "bots_imessage_send_failed");
                return Err(helper_error(&e));
            }
        }
        tracing::debug!(chunks = chunks.len(), "bots_imessage_reply_sent");
        Ok(())
    }
}

/// What one `imessage_poll` brought.
enum Batch {
    /// First poll of a fresh channel: only `MAX(ROWID)`, where the cursor goes.
    First { max_rowid: i64 },
    /// Rows after `cursor`.
    Rows { cursor: i64, poll: IMessagePoll },
}

/// Result of one processed batch.
struct Processed {
    pushed: usize,
    /// Cursor reached (already stored).
    cursor: i64,
}

/// The poll of the Mac's iMessage account, shared by every bot: a row goes to the bot whose
/// list holds its handle.
pub struct IMessageRunner {
    pub helper: Arc<dyn HelperClient>,
    pub state: Arc<ChannelState>,
    pub sink: Arc<dyn InboxSink>,
    pub status: Arc<Mutex<ChannelStatus>>,
    /// Normalised handle -> bot id. Read again at each poll.
    pub routes: Arc<RwLock<HashMap<String, String>>>,
}

impl IMessageRunner {
    /// Polls every 2 s until `cancel`. `Connecting`, then `Connected` after the first poll
    /// that works. Any failure (a missing permission, the helper away, the store) sets `Error`
    /// with a fixed text and waits 2, 4, 8... 30 s. The cursor reached is kept in memory: a
    /// store that loses it never sends the poll back to `MAX(ROWID)`. Cancelling never cuts a
    /// row between its cursor and its push.
    pub async fn run(self, cancel: CancellationToken) {
        self.set_status(ChannelHealth::Connecting, None);
        tracing::info!("bots_imessage_poll_started");
        let mut known: Option<i64> = None;
        let mut backoff = FIRST_BACKOFF;
        loop {
            let fetched = tokio::select! {
                biased;
                _ = cancel.cancelled() => break,
                r = self.fetch(known) => r,
            };
            let result = match fetched {
                Ok(batch) => self.process(batch, now_ms()).await,
                Err(e) => Err(e),
            };
            let wait = match result {
                Ok(p) => {
                    known = Some(p.cursor).max(known);
                    self.connected();
                    backoff = FIRST_BACKOFF;
                    POLL_INTERVAL
                }
                Err(e) => {
                    self.fail(&e);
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
        tracing::info!("bots_imessage_poll_stopped");
    }

    /// One `imessage_poll` and its processing, with `now_ms` as the time of reading; returns
    /// the number of entries pushed and updates the status. Without a stored cursor, puts it
    /// on `MAX(ROWID)` and pushes nothing.
    pub async fn poll_once(&self, now_ms: i64) -> Result<usize, ChannelError> {
        let result = match self.fetch(None).await {
            Ok(batch) => self.process(batch, now_ms).await,
            Err(e) => Err(e),
        };
        match &result {
            Ok(_) => self.connected(),
            Err(e) => self.fail(e),
        }
        result.map(|p| p.pushed)
    }

    /// `known` is the cursor this runner already reached: used when the stored one is missing
    /// or behind it. A store read failure is an error, never "no cursor".
    async fn fetch(&self, known: Option<i64>) -> Result<Batch, ChannelError> {
        let stored = self
            .state
            .try_imessage_cursor()
            .map_err(|_| ChannelError::Local(CURSOR_READ_TEXT.into()))?;
        match stored.max(known) {
            None => {
                let poll = self.call_poll(json!({ "afterRowid": null })).await?;
                Ok(Batch::First {
                    max_rowid: poll.max_rowid,
                })
            }
            Some(cursor) => {
                let args = json!({ "afterRowid": cursor, "limit": POLL_LIMIT });
                Ok(Batch::Rows {
                    cursor,
                    poll: self.call_poll(args).await?,
                })
            }
        }
    }

    async fn call_poll(&self, args: Value) -> Result<IMessagePoll, ChannelError> {
        let resp = self
            .helper
            .call(request(IMESSAGE_POLL, args))
            .await
            .map_err(|e| {
                tracing::warn!(error = e.code(), "bots_imessage_poll_helper_failed");
                helper_error(&e)
            })?;
        // The decoder's error may quote a value of the row: it is not logged.
        serde_json::from_value(resp.result.unwrap_or(Value::Null)).map_err(|_| {
            tracing::warn!("bots_imessage_poll_bad_result");
            ChannelError::Remote(HELPER_ERROR_TEXT.into())
        })
    }

    async fn process(&self, batch: Batch, read_ms: i64) -> Result<Processed, ChannelError> {
        let (mut reached, poll) = match batch {
            Batch::First { max_rowid } => {
                let cursor = max_rowid.max(0);
                self.save_cursor(cursor)?;
                tracing::info!("bots_imessage_cursor_initialised");
                return Ok(Processed { pushed: 0, cursor });
            }
            Batch::Rows { cursor, poll } => (cursor, poll),
        };
        let routes = self.routes.read().clone();
        let (mut pushed, mut ignored, mut unsupported, mut skipped) = (0usize, 0, 0, 0);
        for row in &poll.rows {
            if row.rowid <= reached {
                continue; // already passed: never seen twice
            }
            // The cursor first: a crash after this line loses the row, never replays it.
            self.save_cursor(row.rowid)?;
            reached = row.rowid;
            match classify(row, read_ms, &routes) {
                RowVerdict::Deliver {
                    bot_id,
                    handle,
                    text,
                } => {
                    let body = channel_body(ChannelKind::Imessage, &handle, &text);
                    let result = self
                        .sink
                        .push(&bot_id, InboxSource::Imessage, handle, body)
                        .await;
                    if result.is_ok() {
                        pushed += 1;
                        let at = now_ms();
                        {
                            let mut st = self.status.lock();
                            st.last_message_ms = Some(at);
                            if st.last_error.as_deref() == Some(PUSH_FAILED_TEXT) {
                                st.last_error = None;
                            }
                        }
                        self.state.record_imessage_message(at);
                        tracing::debug!(bot_id = %bot_id, "bots_imessage_message_pushed");
                    } else {
                        // Lost (at most once); the sink's error text is neither logged nor
                        // shown. The channel itself still works: health is left as it is.
                        tracing::warn!(bot_id = %bot_id, "bots_imessage_inbox_push_failed");
                        self.status.lock().last_error = Some(PUSH_FAILED_TEXT.into());
                    }
                }
                RowVerdict::Unknown | RowVerdict::Group => {
                    ignored += 1;
                    self.state.record_imessage_unknown();
                    let mut st = self.status.lock();
                    st.ignored_unknown = st.ignored_unknown.saturating_add(1);
                }
                RowVerdict::NotText => {
                    unsupported += 1;
                    self.state.record_unsupported(ChannelKind::Imessage, None);
                    let mut st = self.status.lock();
                    st.unsupported = st.unsupported.saturating_add(1);
                }
                RowVerdict::FromMe | RowVerdict::Stale | RowVerdict::NotIMessage => skipped += 1,
            }
        }
        // Reactions and system rows the helper passed over still move the cursor.
        if poll.max_rowid > reached {
            self.save_cursor(poll.max_rowid)?;
            reached = poll.max_rowid;
        }
        if !poll.rows.is_empty() {
            tracing::debug!(
                rows = poll.rows.len(),
                pushed,
                ignored,
                unsupported,
                skipped,
                "bots_imessage_rows"
            );
        }
        Ok(Processed {
            pushed,
            cursor: reached,
        })
    }

    fn save_cursor(&self, rowid: i64) -> Result<(), ChannelError> {
        self.state
            .set_imessage_cursor(rowid)
            .map_err(|_| ChannelError::Local(CURSOR_SAVE_TEXT.into()))
    }

    fn set_status(&self, health: ChannelHealth, error: Option<String>) {
        let mut st = self.status.lock();
        st.health = health;
        st.last_error = error;
    }

    /// `Connected`; a push failure stays shown until a later push works.
    fn connected(&self) {
        let mut st = self.status.lock();
        st.health = ChannelHealth::Connected;
        if st.last_error.as_deref() != Some(PUSH_FAILED_TEXT) {
            st.last_error = None;
        }
    }

    fn fail(&self, e: &ChannelError) {
        tracing::warn!(error = error_kind(e), "bots_imessage_poll_failed");
        self.set_status(ChannelHealth::Error, Some(status_text(e)));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn helper_errors_map_to_fixed_texts() {
        let fda = helper_error(&HelperError::PermissionMissing("full_disk_access".into()));
        assert_eq!(fda.to_string(), FULL_DISK_ACCESS_TEXT);
        let auto = helper_error(&HelperError::PermissionMissing(
            "automation_messages".into(),
        ));
        assert_eq!(auto.to_string(), AUTOMATION_TEXT);
        // The helper's peer check: never told as a missing Full Disk Access.
        let peer = helper_error(&HelperError::PermissionMissing("daemon_only".into()));
        assert_eq!(peer.to_string(), DAEMON_REFUSED_TEXT);
        let gone = helper_error(&HelperError::HelperUnavailable("timed out".into()));
        assert!(matches!(gone, ChannelError::HelperUnavailable));
        assert_eq!(status_text(&gone), HELPER_UNAVAILABLE_TEXT);
        let db = helper_error(&HelperError::HelperUnavailable(
            "chat_db_unreadable: cannot_open".into(),
        ));
        assert_eq!(db.to_string(), CHAT_DB_UNREADABLE_TEXT);
        let osa = helper_error(&HelperError::HelperUnavailable(
            "messages_failed: timeout".into(),
        ));
        assert_eq!(osa.to_string(), MESSAGES_FAILED_TEXT);
        assert_eq!(
            helper_error(&HelperError::Stopped).to_string(),
            STOPPED_TEXT
        );
        // The helper's own message never reaches the text.
        let other = helper_error(&HelperError::InvalidArgs("secret +33612345678".into()));
        assert_eq!(other.to_string(), HELPER_ERROR_TEXT);
    }
}
