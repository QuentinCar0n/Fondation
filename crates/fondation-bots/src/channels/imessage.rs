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
use serde::{Deserialize, Deserializer, Serialize};
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

use super::config::{ChannelState, DeliveredGuid, normalize_handle};
use super::{
    Channel, ChannelError, ChannelHealth, ChannelKind, ChannelStatus, InboxSink, MAX_CHUNK_UTF16,
    MAX_CHUNKS, MissingPermission, channel_body, split_message, status_code,
};
use crate::computer::{HelperClient, HelperError, HelperRequest, IMESSAGE_POLL, IMESSAGE_SEND};
use crate::error_codes::status as status_codes;
use crate::inbox::InboxSource;
use crate::model::BotWorkspace;

/// A row older than this when read is skipped (plan decision 4).
pub const STALE_AFTER_MS: i64 = 24 * 3600 * 1000;
/// A row dated further than this in the future is skipped as invalid: a clock set back, or a
/// forged date, must not slip past the 24 hour window.
pub const MAX_FUTURE_MS: i64 = 5 * 60 * 1000;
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
/// `imessage_send` got no answer in time (the daemon's 60 s, or the helper's 45 s for
/// osascript): Messages may still send it, so it is never sent again.
pub const SEND_TIMEOUT_TEXT: &str =
    "The reply may have been sent: Messages did not answer in time.";
/// Status note after the cursor was moved to the end of a recreated `chat.db`: messages
/// written before it are never pushed. Shown until the next message is pushed.
pub const RESYNC_TEXT: &str =
    "The Messages history changed: Fondation now reads only new messages.";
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

/// A boolean that may come as `null`: read as `true` (fail closed, never answered).
fn bool_or_true<'de, D: Deserializer<'de>>(d: D) -> Result<bool, D::Error> {
    Ok(Option::<bool>::deserialize(d)?.unwrap_or(true))
}

/// One `chat.db` row as the helper sends it. A nil field comes as `null`; an older helper
/// left it out: every optional field has a default, so both read as `None`. A row whose
/// `isGroup` or `isFromMe` is absent or `null` counts as a group or as the user's own (fail
/// closed, never answered); one without `dateMs` is stale.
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
    #[serde(default = "yes", deserialize_with = "bool_or_true")]
    pub is_group: bool,
    #[serde(default = "yes", deserialize_with = "bool_or_true")]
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
    /// The real `MAX(ROWID)` of the base. Below the cursor: the base was recreated.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub db_max_rowid: Option<i64>,
    /// Identity of the `chat.db` file. A new value: the base was recreated.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub db_id: Option<String>,
}

/// `imessage_poll` as read off the wire: each row is decoded on its own, so one unreadable
/// row never blocks the channel.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RawPoll {
    max_rowid: i64,
    #[serde(default)]
    rows: Vec<Value>,
    #[serde(default)]
    db_max_rowid: Option<i64>,
    #[serde(default)]
    db_id: Option<String>,
}

/// One row of a [`RawPoll`].
enum Item {
    Row(IMessageRow),
    /// Could not be decoded; its ROWID when that much was readable. Never pushed.
    Unreadable(Option<i64>),
}

impl Item {
    fn from_value(v: Value) -> Self {
        let rowid = v.get("rowid").and_then(Value::as_i64);
        match serde_json::from_value(v) {
            Ok(row) => Item::Row(row),
            Err(_) => Item::Unreadable(rowid),
        }
    }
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
    /// Dated more than [`MAX_FUTURE_MS`] ahead, or without a guid. Not counted.
    Invalid,
    /// A listed sender's message without text (photo, sticker...). Counted as unsupported.
    NotText,
    /// SMS or another service. Not counted.
    NotIMessage,
}

/// Decides a row's fate, in this order: from me, not iMessage, unknown handle, group, dated
/// in the future, stale, no guid, no text. `routes` maps a normalised handle to the bot that owns it.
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
    if row.date_ms.saturating_sub(now_ms) > MAX_FUTURE_MS {
        return RowVerdict::Invalid;
    }
    if now_ms.saturating_sub(row.date_ms) > STALE_AFTER_MS {
        return RowVerdict::Stale;
    }
    if row.guid.trim().is_empty() {
        return RowVerdict::Invalid;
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

/// Fixed text per helper error; the helper's own code only picks the permission (carried in
/// the error, for the status code), it is never shown.
fn helper_error(e: &HelperError) -> ChannelError {
    match e {
        HelperError::PermissionMissing(m) => {
            ChannelError::PermissionMissing(MissingPermission::from_helper_code(m))
        }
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

/// Like [`helper_error`], but a send that timed out says the reply may have left.
fn send_error(e: &HelperError) -> ChannelError {
    match e {
        HelperError::HelperUnavailable(m)
            if m == "timed out" || m == "messages_failed: timeout" =>
        {
            ChannelError::Remote(SEND_TIMEOUT_TEXT.into())
        }
        other => helper_error(other),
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
        ChannelError::SenderTaken(_) | ChannelError::TokenTaken(_) => "taken",
        ChannelError::UnknownBot => "unknown_bot",
    }
}

/// Status texts that a working poll keeps: they are cleared by the next pushed message.
fn is_note(text: Option<&str>) -> bool {
    matches!(text, Some(PUSH_FAILED_TEXT) | Some(RESYNC_TEXT))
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
                return Err(send_error(&e));
            }
        }
        tracing::debug!(chunks = chunks.len(), "bots_imessage_reply_sent");
        Ok(())
    }
}

/// What one `imessage_poll` brought.
enum Batch {
    /// First poll of a fresh channel: only `MAX(ROWID)`, where the cursor goes.
    First {
        max_rowid: i64,
        db_id: Option<String>,
    },
    /// Rows after `cursor`.
    Rows { cursor: i64, poll: RawPoll },
}

/// Result of one processed batch.
struct Processed {
    pushed: usize,
    /// Cursor reached (already stored).
    cursor: i64,
    /// The cursor was moved back to the end of a recreated base: the runner forgets the
    /// higher cursor it kept in memory.
    rebased: bool,
}

/// Window of the delivered guids: the stale window plus the future margin, so a row is
/// remembered for as long as it could still pass [`classify`].
const DELIVERED_WINDOW_MS: i64 = STALE_AFTER_MS + MAX_FUTURE_MS;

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
    /// store that loses it never sends the poll back to `MAX(ROWID)`; only a recreated base
    /// moves it back. Cancelling never cuts a row between its cursor and its push.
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
                    known = if p.rebased {
                        Some(p.cursor)
                    } else {
                        Some(p.cursor).max(known)
                    };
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
                    db_id: poll.db_id,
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

    async fn call_poll(&self, args: Value) -> Result<RawPoll, ChannelError> {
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
        let (cursor, poll) = match batch {
            Batch::First { max_rowid, db_id } => {
                let cursor = max_rowid.max(0);
                self.save_cursor(cursor)?;
                if let Some(id) = db_id {
                    self.save_db_id(&id)?;
                }
                tracing::info!("bots_imessage_cursor_initialised");
                return Ok(Processed {
                    pushed: 0,
                    cursor,
                    rebased: false,
                });
            }
            Batch::Rows { cursor, poll } => (cursor, poll),
        };
        if let Some(rebased) = self.rebase_if_recreated(cursor, &poll)? {
            return Ok(rebased);
        }
        // Unreadable (store failure or corrupt value): nothing is pushed.
        let mut delivered = self
            .state
            .try_imessage_delivered_log()
            .map_err(|_| ChannelError::Local(CURSOR_READ_TEXT.into()))?;
        let routes = self.routes.read().clone();
        let mut reached = cursor;
        let (mut pushed, mut ignored, mut unsupported, mut skipped) = (0usize, 0, 0, 0);
        let rows = poll.rows.len();
        for item in poll.rows.into_iter().map(Item::from_value) {
            let row = match item {
                Item::Row(row) => row,
                Item::Unreadable(rowid) => {
                    // Never pushed; the cursor moves past it so it cannot block the channel.
                    if let Some(id) = rowid.filter(|&id| id > reached) {
                        self.save_cursor(id)?;
                        reached = id;
                    }
                    tracing::warn!("bots_imessage_row_unreadable");
                    unsupported += 1;
                    self.count_unsupported();
                    continue;
                }
            };
            if row.rowid <= reached {
                continue; // already passed: never seen twice
            }
            // The cursor first: a crash after this line loses the row, never replays it.
            self.save_cursor(row.rowid)?;
            reached = row.rowid;
            match classify(&row, read_ms, &routes) {
                RowVerdict::Deliver {
                    bot_id,
                    handle,
                    text,
                } => {
                    // The same message under a new ROWID (a base filled again by iCloud), or
                    // one dated at or before the guids evicted past the cap.
                    if delivered.may_be_delivered(&row.guid, row.date_ms) {
                        tracing::info!(bot_id = %bot_id, "bots_imessage_duplicate_skipped");
                        skipped += 1;
                        continue;
                    }
                    delivered.guids.push(DeliveredGuid {
                        guid: row.guid.clone(),
                        at_ms: now_ms(),
                        date_ms: Some(row.date_ms),
                    });
                    // Remembered before the push, like the cursor.
                    delivered = self
                        .state
                        .set_imessage_delivered_log(&delivered, now_ms(), DELIVERED_WINDOW_MS)
                        .map_err(|_| ChannelError::Local(CURSOR_SAVE_TEXT.into()))?;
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
                            if is_note(st.last_error.as_deref()) {
                                st.clear_error();
                            }
                        }
                        self.state.record_imessage_message(at);
                        tracing::debug!(bot_id = %bot_id, "bots_imessage_message_pushed");
                    } else {
                        // Lost (at most once); the sink's error text is neither logged nor
                        // shown. The channel itself still works: health is left as it is.
                        tracing::warn!(bot_id = %bot_id, "bots_imessage_inbox_push_failed");
                        self.status
                            .lock()
                            .set_error(PUSH_FAILED_TEXT, status_codes::CHANNEL_FAILED);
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
                    self.count_unsupported();
                }
                RowVerdict::FromMe
                | RowVerdict::Stale
                | RowVerdict::Invalid
                | RowVerdict::NotIMessage => skipped += 1,
            }
        }
        // Reactions and system rows the helper passed over still move the cursor.
        if poll.max_rowid > reached {
            self.save_cursor(poll.max_rowid)?;
            reached = poll.max_rowid;
        }
        if rows > 0 {
            tracing::debug!(
                rows,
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
            rebased: false,
        })
    }

    /// A recreated `chat.db` (another `dbId`, or a `MAX(ROWID)` below the cursor): the cursor
    /// goes to the new base's end, as at a first enable, and nothing of this batch is pushed.
    /// A first `dbId` (none stored yet) is only recorded.
    fn rebase_if_recreated(
        &self,
        cursor: i64,
        poll: &RawPoll,
    ) -> Result<Option<Processed>, ChannelError> {
        let stored = self
            .state
            .try_imessage_db_id()
            .map_err(|_| ChannelError::Local(CURSOR_READ_TEXT.into()))?;
        let new_file = matches!((&stored, &poll.db_id), (Some(a), Some(b)) if a != b);
        let below = poll.db_max_rowid.is_some_and(|m| m < cursor);
        if !new_file && !below {
            if stored.is_none()
                && let Some(id) = &poll.db_id
            {
                self.save_db_id(id)?;
            }
            return Ok(None);
        }
        let end = poll.db_max_rowid.unwrap_or(poll.max_rowid).max(0);
        self.save_cursor(end)?;
        if let Some(id) = &poll.db_id {
            self.save_db_id(id)?;
        }
        tracing::info!(new_file, below, "bots_imessage_cursor_rebased");
        self.status
            .lock()
            .set_error(RESYNC_TEXT, status_codes::HISTORY_CHANGED);
        Ok(Some(Processed {
            pushed: 0,
            cursor: end,
            rebased: true,
        }))
    }

    fn save_db_id(&self, id: &str) -> Result<(), ChannelError> {
        self.state
            .set_imessage_db_id(id)
            .map_err(|_| ChannelError::Local(CURSOR_SAVE_TEXT.into()))
    }

    fn count_unsupported(&self) {
        self.state.record_unsupported(ChannelKind::Imessage, None);
        let mut st = self.status.lock();
        st.unsupported = st.unsupported.saturating_add(1);
    }

    fn save_cursor(&self, rowid: i64) -> Result<(), ChannelError> {
        self.state
            .set_imessage_cursor(rowid)
            .map_err(|_| ChannelError::Local(CURSOR_SAVE_TEXT.into()))
    }

    fn set_status(&self, health: ChannelHealth, error: Option<(String, &str)>) {
        let mut st = self.status.lock();
        st.health = health;
        match error {
            Some((text, code)) => st.set_error(text, code),
            None => st.clear_error(),
        }
    }

    /// `Connected`; a push failure or a resync note stays shown until a later push works.
    fn connected(&self) {
        let mut st = self.status.lock();
        st.health = ChannelHealth::Connected;
        if !is_note(st.last_error.as_deref()) {
            st.clear_error();
        }
    }

    fn fail(&self, e: &ChannelError) {
        tracing::warn!(error = error_kind(e), "bots_imessage_poll_failed");
        self.set_status(ChannelHealth::Error, Some((status_text(e), status_code(e))));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::channels::config::DeliveredLog;
    use crate::test_support::FakeHelper;
    use fondation_store::FondationStore;

    const ME: &str = "+33612345678";

    #[derive(Default)]
    struct Sink(Mutex<Vec<String>>);

    #[async_trait]
    impl InboxSink for Sink {
        async fn push(
            &self,
            _: &str,
            _: InboxSource,
            _: String,
            body: String,
        ) -> Result<(), String> {
            self.0.lock().push(body);
            Ok(())
        }
    }

    /// A runner whose cursor is at 10, on a fake helper that answers each poll in turn.
    fn runner(
        dir: &std::path::Path,
        polls: Vec<Value>,
    ) -> (IMessageRunner, Arc<Sink>, Arc<FondationStore>) {
        let store = Arc::new(FondationStore::open(dir).unwrap());
        let state = Arc::new(ChannelState::new(store.clone()));
        state.set_imessage_cursor(10).unwrap();
        let helper = Arc::new(FakeHelper::new());
        for p in polls {
            helper.push_reply(IMESSAGE_POLL, Ok(FakeHelper::ok_response("", p)));
        }
        let sink = Arc::new(Sink::default());
        let routes = HashMap::from([(ME.to_string(), "b1".to_string())]);
        let r = IMessageRunner {
            helper,
            state,
            sink: sink.clone(),
            status: Arc::new(Mutex::new(ChannelStatus::default())),
            routes: Arc::new(RwLock::new(routes)),
        };
        (r, sink, store)
    }

    fn poll_of(rows: &[(i64, &str, i64)]) -> Value {
        let rows: Vec<Value> = rows
            .iter()
            .map(|(rowid, guid, date)| {
                json!({"rowid": rowid, "guid": guid, "handle": ME, "isGroup": false,
                       "isFromMe": false, "service": "iMessage", "text": "go", "dateMs": date})
            })
            .collect();
        let max = rows
            .iter()
            .filter_map(|r| r["rowid"].as_i64())
            .max()
            .unwrap_or(10);
        json!({"maxRowid": max, "rows": rows, "dbMaxRowid": max})
    }

    /// Re-review minor 1: a corrupt delivered list stops the push, with the status error.
    #[tokio::test]
    async fn corrupt_delivered_list_pushes_nothing() {
        let dir = tempfile::tempdir().unwrap();
        let now = now_ms();
        let (r, sink, store) = runner(dir.path(), vec![poll_of(&[(11, "g11", now)])]);
        store
            .put_kv(
                crate::channels::config::KV_IMESSAGE_DELIVERED,
                &json!("bad"),
                0,
            )
            .unwrap();
        let err = r.poll_once(now).await.unwrap_err();
        assert!(matches!(&err, ChannelError::Local(t) if t == CURSOR_READ_TEXT));
        assert!(sink.0.lock().is_empty());
        let st = r.status.lock().clone();
        assert_eq!(st.health, ChannelHealth::Error);
        assert_eq!(st.last_error.as_deref(), Some(CURSOR_READ_TEXT));
    }

    /// Re-review minor 2: a row dated at or before the eviction watermark is never pushed,
    /// even with a guid the list no longer holds.
    #[tokio::test]
    async fn row_at_or_before_the_watermark_is_skipped() {
        let dir = tempfile::tempdir().unwrap();
        let now = now_ms();
        let mark = now - 1000;
        let (r, sink, _store) = runner(
            dir.path(),
            vec![poll_of(&[
                (11, "evicted", mark - 5),
                (12, "evicted-too", mark),
                (13, "fresh", mark + 1),
            ])],
        );
        let log = DeliveredLog {
            guids: Vec::new(),
            evicted_upto_ms: Some(mark),
        };
        r.state
            .set_imessage_delivered_log(&log, now, DELIVERED_WINDOW_MS)
            .unwrap();
        assert_eq!(r.poll_once(now).await.unwrap(), 1);
        assert_eq!(sink.0.lock().len(), 1);
        assert_eq!(r.state.imessage_cursor(), Some(13));
        // The watermark is kept with the list after the push.
        let stored = r.state.try_imessage_delivered_log().unwrap();
        assert_eq!(stored.evicted_upto_ms, Some(mark));
        assert_eq!(stored.guids.len(), 1);
        assert_eq!(stored.guids[0].date_ms, Some(mark + 1));
    }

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
            "messages_failed: osascript_error 1".into(),
        ));
        assert_eq!(osa.to_string(), MESSAGES_FAILED_TEXT);
        // A send that timed out may have left: its own text, never "not running".
        for m in ["timed out", "messages_failed: timeout"] {
            let e = send_error(&HelperError::HelperUnavailable(m.into()));
            assert_eq!(status_text(&e), SEND_TIMEOUT_TEXT, "{m}");
        }
        assert!(matches!(
            send_error(&HelperError::HelperUnavailable("connect: refused".into())),
            ChannelError::HelperUnavailable
        ));
        assert_eq!(
            helper_error(&HelperError::Stopped).to_string(),
            STOPPED_TEXT
        );
        // The helper's own message never reaches the text.
        let other = helper_error(&HelperError::InvalidArgs("secret +33612345678".into()));
        assert_eq!(other.to_string(), HELPER_ERROR_TEXT);
    }
}
