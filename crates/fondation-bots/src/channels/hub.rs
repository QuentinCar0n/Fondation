//! The channel hub: one place that owns every channel of every bot. It stores a bot's channel
//! settings (the Telegram token in the vault, never in the KV), runs one Telegram long poll per
//! bot and the Mac's one iMessage poll, and sends a turn's report back through the channel its
//! entry came from (`TurnReplyHook`).
//!
//! A reply is text only (`report_text`): a capture never leaves the Mac except toward the
//! bot's model (spec 4.2). It goes only to a conversation still on the allow list of a channel
//! still on, checked when the turn ends; a reply already on its way is cancelled when the
//! sender leaves the list, the channel is turned off, the bot is removed or the hub shuts
//! down. A reply runs detached from the turn end (a split reply can take minutes: 1 s between
//! Telegram messages, 429 waits, up to 5 iMessage sends of up to 60 s each) and is bounded by
//! [`REPLY_TIMEOUT`]. Replies to one conversation go one after the other, in turn-end order;
//! a bot keeps at most [`MAX_REPLIES_PER_BOT`] in flight (the oldest waiting one is dropped and
//! counted). A failed reply sets the channel's `last_error` and is never sent again. Settings
//! that cannot be read fail closed: no reply, no rewrite, the error in the status.
//!
//! Logs carry the bot id, the channel and an error kind: never a token, a handle, a chat id or
//! a text.

use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Weak};
use std::time::Duration;

use async_trait::async_trait;
use fondation_store::FondationStore;
use parking_lot::{Mutex, RwLock};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use tokio::sync::Notify;
use tokio::task::JoinHandle;
use tokio_util::sync::CancellationToken;

use super::config::{
    BotChannelsConfig, CONFIG_READ_FAILED, ChannelState, ChannelStats, IMessageConfig,
    KV_IMESSAGE_CURSOR, TelegramConfig, UnknownSender, normalize_handle, telegram_offset_key,
    telegram_secret_name,
};
use super::imessage::{IMessageChannel, IMessageRunner};
use super::telegram::{self, TelegramChannel, TelegramRunner};
use super::telegram_api::{TelegramApi, TgError};
use super::{
    Channel, ChannelError, ChannelHealth, ChannelKind, ChannelStatus, InboxSink, SecretVault,
    TurnReplyHook, imessage, report_text, status_code,
};
use crate::computer::HelperClient;
use crate::error_codes::status as status_codes;
use crate::inbox::{InboxEntry, InboxSource};
use crate::model::Bot;
use crate::store::BotStore;
use crate::supervisor::TurnOutcome;

/// Longest time one reply may take, all its messages and waits included. Past it the reply is
/// dropped and the channel shows [`REPLY_TIMEOUT_TEXT`].
pub const REPLY_TIMEOUT: Duration = Duration::from_secs(10 * 60);
/// Telegram long poll length.
const POLL_TIMEOUT_SECS: u32 = 50;
/// Longest wait for a cancelled runner to finish the batch it was processing.
const RUNNER_STOP_WAIT: Duration = Duration::from_secs(10);
/// Most replies of one bot waiting or on their way; past it the oldest waiting one is dropped.
pub const MAX_REPLIES_PER_BOT: usize = 4;
/// Pause after a sent Telegram reply before the next one to the same chat (one message per
/// second per chat, Bot API FAQ).
const TELEGRAM_REPLY_GAP: Duration = Duration::from_secs(1);

pub const TOKEN_REFUSED_TEXT: &str = "Telegram refused this token.";
pub const NEED_TOKEN_TEXT: &str = "Add the bot token from @BotFather.";
pub const NEEDS_MACOS_TEXT: &str = "iMessage needs macOS.";
pub const NO_SENDER_TEXT: &str = "Add an allowed sender first.";
pub const VAULT_TEXT: &str = "The Fondation vault is not available.";
pub const REPLY_TIMEOUT_TEXT: &str = "The report took too long to send.";
pub const SHUT_DOWN_TEXT: &str = "Fondation is shutting down.";
pub const CHANNEL_OFF_TEXT: &str = "Turn the channel on first.";
pub const CANCELLED_TEXT: &str = "The message was cancelled.";
pub const BUSY_TEXT: &str = "Too many replies are on their way. Try again later.";
/// Start of the refusal of an iMessage sender another bot already lists (then ` (<name>).`).
pub const SENDER_TAKEN_TEXT: &str = "This sender already talks to another bot";
/// Start of the refusal of a Telegram token another bot already stores (then ` (<name>).`).
pub const TOKEN_TAKEN_TEXT: &str = "This token is already used by another bot";
const LIST_FAILED_TEXT: &str = "Could not read the bots.";
const CURSOR_RESET_TEXT: &str = "Could not save the channel position.";

/// What a channel needs from the daemon.
pub struct ChannelDeps {
    /// The daemon store: channel settings, cursors and counters (KV), and the bots.
    pub store: Arc<FondationStore>,
    pub sink: Arc<dyn InboxSink>,
    pub vault: Arc<dyn SecretVault>,
    pub helper: Arc<dyn HelperClient>,
    /// [`super::telegram_api::TELEGRAM_API_URL`] outside tests.
    pub telegram_api_url: String,
    /// False off macOS: iMessage cannot be turned on.
    pub imessage_supported: bool,
}

/// A bot's channels as the app shows them. Never the token.
#[derive(Clone, Debug, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct BotChannelsView {
    pub telegram: Option<TelegramView>,
    pub imessage: Option<IMessageView>,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TelegramView {
    pub enabled: bool,
    pub has_token: bool,
    pub bot_username: Option<String>,
    pub allowed_user_ids: Vec<i64>,
    pub status: ChannelStatus,
    pub recent_unknown: Vec<UnknownSender>,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct IMessageView {
    pub enabled: bool,
    pub allowed_handles: Vec<String>,
    pub status: ChannelStatus,
}

/// New Telegram settings. `token: None` keeps the stored token. No `Debug`: it holds the
/// token.
#[derive(Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TelegramInput {
    pub enabled: bool,
    #[serde(default)]
    pub token: Option<String>,
    #[serde(default)]
    pub allowed_user_ids: Vec<i64>,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IMessageInput {
    pub enabled: bool,
    #[serde(default)]
    pub allowed_handles: Vec<String>,
}

/// A running poll and the way to stop it.
struct Runner {
    cancel: CancellationToken,
    task: JoinHandle<()>,
}

impl Runner {
    /// Cancels the runner and waits [`RUNNER_STOP_WAIT`] for it to finish its batch; past
    /// that the task is aborted, so it never writes a cursor or pushes after this returns.
    async fn stop(self) {
        self.cancel.cancel();
        let mut task = self.task;
        if tokio::time::timeout(RUNNER_STOP_WAIT, &mut task)
            .await
            .is_err()
        {
            tracing::warn!("bots_channel_runner_aborted");
            task.abort();
            let _ = task.await;
        }
    }
}

/// The sink the runners push to. A runner reads its allow list once per batch, so a batch
/// read before a change of settings could still push an entry the new settings refuse. Each
/// push is checked again against the saved settings, under the read side of `gate`; a change
/// of settings is written under its write side. So a push either ends before the write (the
/// change then drops that entry from the queue, see [`ChannelHub::drop_queued`]) or starts
/// after it and is checked against the new settings. A refused push is dropped (at most
/// once: the runner already moved its cursor past it) and reported as done to the runner.
struct GatedSink {
    inner: Arc<dyn InboxSink>,
    state: Arc<ChannelState>,
    imessage_supported: bool,
    gate: Arc<tokio::sync::RwLock<()>>,
}

#[async_trait]
impl InboxSink for GatedSink {
    async fn push(
        &self,
        bot_id: &str,
        source: InboxSource,
        source_ref: String,
        body: String,
    ) -> Result<(), String> {
        let _push = self.gate.read().await;
        let allowed = ChannelKind::from_source(&source).is_some_and(|kind| {
            self.state.try_config(bot_id).is_ok_and(|cfg| {
                allowed_target(&cfg, kind, &source_ref, self.imessage_supported).is_some()
            })
        });
        if !allowed {
            tracing::info!(bot_id, "bots_channel_push_refused");
            return Ok(());
        }
        self.inner.push(bot_id, source, source_ref, body).await
    }
}

struct TelegramSlot {
    runner: Runner,
    status: Arc<Mutex<ChannelStatus>>,
    api: Arc<TelegramApi>,
}

/// A reply on its way.
struct Reply {
    bot_id: String,
    kind: ChannelKind,
    /// Normalised conversation (chat id or handle), to cancel the reply when it leaves the list.
    conversation: String,
    cancel: CancellationToken,
    /// Its turn came: it is sending (it no longer waits for an earlier reply).
    started: bool,
}

/// How one reply ended.
#[derive(Debug)]
enum Delivery {
    Sent,
    Failed(ChannelError),
    TimedOut,
    Cancelled,
}

/// Sends `text` to `conversation`, at most `limit` long, unless `cancel` fires first.
async fn deliver(
    channel: &dyn Channel,
    conversation: &str,
    text: &str,
    cancel: &CancellationToken,
    limit: Duration,
) -> Delivery {
    tokio::select! {
        biased;
        _ = cancel.cancelled() => Delivery::Cancelled,
        r = tokio::time::timeout(limit, channel.send(conversation, text)) => match r {
            Ok(Ok(())) => Delivery::Sent,
            Ok(Err(e)) => Delivery::Failed(e),
            Err(_) => Delivery::TimedOut,
        },
    }
}

fn error_kind(e: &ChannelError) -> &'static str {
    match e {
        ChannelError::Config(_) => "config",
        ChannelError::PermissionMissing(_) => "permission_missing",
        ChannelError::Remote(_) => "remote",
        ChannelError::HelperUnavailable => "helper_unavailable",
        ChannelError::NotAllowed => "not_allowed",
        ChannelError::Local(_) => "local_store",
        ChannelError::SenderTaken(_) | ChannelError::TokenTaken(_) => "taken",
        ChannelError::UnknownBot => "unknown_bot",
    }
}

/// Fixed text of a failed reply, for `last_error`.
fn failure_text(kind: ChannelKind, e: &ChannelError) -> String {
    match kind {
        ChannelKind::Imessage => imessage::status_text(e),
        ChannelKind::Telegram => e.to_string(),
    }
}

/// Status code of a failed reply, for `last_error_code`: a missing permission or an absent
/// helper keeps its own code (the apps show how to fix it), any other failure is
/// `reply_failed`.
fn failure_code(e: &ChannelError) -> &'static str {
    match e {
        ChannelError::PermissionMissing(_) | ChannelError::HelperUnavailable => status_code(e),
        _ => status_codes::REPLY_FAILED,
    }
}

fn token_error(e: TgError) -> ChannelError {
    match e {
        TgError::Unauthorized => ChannelError::Config(TOKEN_REFUSED_TEXT.into()),
        other => ChannelError::Remote(telegram::status_text(&other).into()),
    }
}

/// Keeps the first occurrence of each item, in order.
fn dedup<T: PartialEq>(items: Vec<T>) -> Vec<T> {
    let mut out = Vec::with_capacity(items.len());
    for item in items {
        if !out.contains(&item) {
            out.push(item);
        }
    }
    out
}

/// A status error: its fixed text and its code (`error_codes::status`).
type StatusError = (String, &'static str);

/// The status shown: health and error of the running poll (or of the last reply), counters
/// from the persisted stats (their one source).
fn merged_status(
    live: Option<ChannelStatus>,
    enabled: bool,
    stats: &ChannelStats,
    reply_error: Option<StatusError>,
) -> ChannelStatus {
    let mut st = if enabled {
        live.unwrap_or_default()
    } else {
        ChannelStatus::default()
    };
    st.ignored_unknown = stats.ignored_unknown;
    st.unsupported = stats.unsupported;
    st.last_message_ms = st.last_message_ms.max(stats.last_message_ms);
    if enabled
        && st.last_error.is_none()
        && let Some((text, code)) = reply_error
    {
        st.set_error(text, code);
    }
    st
}

pub struct ChannelHub {
    me: Weak<ChannelHub>,
    deps: ChannelDeps,
    state: Arc<ChannelState>,
    bots: BotStore,
    /// Cancelled by [`ChannelHub::shutdown`]: every runner and reply token is a child.
    shutdown: CancellationToken,
    /// Serialises configuration changes: one change of settings, runners and routes at a time.
    config_gate: tokio::sync::Mutex<()>,
    /// Held for writing while channel settings are written; each runner push holds it for
    /// reading (see [`GatedSink`]).
    push_gate: Arc<tokio::sync::RwLock<()>>,
    /// [`GatedSink`] around `deps.sink`: the sink every runner gets.
    sink: Arc<dyn InboxSink>,
    telegram: Mutex<HashMap<String, TelegramSlot>>,
    /// Whether the vault holds the bot's Telegram token, as last seen by this hub (start,
    /// configure, disable): `view` never reads the vault.
    tokens: Mutex<HashMap<String, bool>>,
    imessage: Mutex<Option<Runner>>,
    imessage_status: Arc<Mutex<ChannelStatus>>,
    /// Normalised handle -> bot id, read by the iMessage runner at each poll.
    routes: Arc<RwLock<HashMap<String, String>>>,
    /// Replies waiting or on their way, by id (ids grow in turn-end order). Lock order:
    /// `replies`, then the store (the settings are read under it).
    replies: Mutex<HashMap<u64, Reply>>,
    next_reply: AtomicU64,
    /// Woken when a reply leaves `replies`: the next one of its conversation may start.
    lane_changed: Notify,
    /// Replies dropped because their bot already had [`MAX_REPLIES_PER_BOT`] in flight.
    dropped: AtomicU64,
    /// Fixed text and status code of the last failed reply (or unreadable settings) per bot
    /// and channel, cleared by the next reply sent.
    reply_errors: Mutex<HashMap<(String, ChannelKind), StatusError>>,
    /// Bots removed by [`ChannelHub::remove_bot`]. The route deletes the bot from the store
    /// after that call: a configuration or a test arriving in between must not bring the bot's
    /// channels back. Bot ids are never reused.
    removed: Mutex<HashSet<String>>,
}

/// Why no reply was registered.
enum Skip {
    /// The settings could not be read: fail closed, the error goes in the status.
    Unreadable,
    /// The channel is off or the conversation is not on its list.
    NotAllowed,
    /// The bot has [`MAX_REPLIES_PER_BOT`] replies in flight and none of them waits.
    Full,
}

impl ChannelHub {
    pub fn new(deps: ChannelDeps) -> Arc<Self> {
        let state = Arc::new(ChannelState::new(deps.store.clone()));
        let bots = BotStore::new(deps.store.clone());
        let push_gate = Arc::new(tokio::sync::RwLock::new(()));
        let sink: Arc<dyn InboxSink> = Arc::new(GatedSink {
            inner: deps.sink.clone(),
            state: state.clone(),
            imessage_supported: deps.imessage_supported,
            gate: push_gate.clone(),
        });
        Arc::new_cyclic(|me| Self {
            me: me.clone(),
            deps,
            state,
            bots,
            shutdown: CancellationToken::new(),
            config_gate: tokio::sync::Mutex::new(()),
            push_gate,
            sink,
            telegram: Mutex::default(),
            tokens: Mutex::default(),
            imessage: Mutex::default(),
            imessage_status: Arc::default(),
            routes: Arc::default(),
            replies: Mutex::default(),
            next_reply: AtomicU64::new(0),
            lane_changed: Notify::new(),
            dropped: AtomicU64::new(0),
            reply_errors: Mutex::default(),
            removed: Mutex::default(),
        })
    }

    /// The persisted channel state, shared with the runners (one instance per daemon).
    pub fn state(&self) -> &Arc<ChannelState> {
        &self.state
    }

    /// Starts the channels turned on in the settings of `bot_ids` (daemon start), and notes
    /// which bots have a Telegram token.
    pub async fn start_all(self: &Arc<Self>, bot_ids: &[String]) {
        let _g = self.config_gate.lock().await;
        if self.shutdown.is_cancelled() {
            return;
        }
        for bot_id in bot_ids {
            let Ok(cfg) = self.state.try_config(bot_id) else {
                self.note_unreadable(bot_id, ChannelKind::Telegram);
                continue;
            };
            let Some(tg) = cfg.telegram else {
                continue;
            };
            let token = match self.vault_get(&tg.secret_name).await {
                Ok(t) => t,
                Err(_) => {
                    tracing::warn!(bot_id = %bot_id, "bots_telegram_vault_unavailable");
                    continue;
                }
            };
            self.tokens.lock().insert(bot_id.clone(), token.is_some());
            match token {
                Some(token) if tg.enabled => {
                    let api = Arc::new(TelegramApi::new(&self.deps.telegram_api_url, token));
                    self.start_telegram(bot_id, api).await;
                }
                None if tg.enabled => {
                    tracing::warn!(bot_id = %bot_id, "bots_telegram_token_missing");
                }
                _ => {}
            }
        }
        // A daemon start resumes from the saved cursor (at most once, nothing lost).
        if let Err(e) = self.sync_imessage(true).await {
            tracing::warn!(error = error_kind(&e), "bots_imessage_start_failed");
        }
    }

    /// Stops every runner and cancels every reply on its way. Nothing starts afterwards.
    pub fn shutdown(&self) {
        self.shutdown.cancel();
    }

    /// Replies waiting or on their way.
    pub fn replies_in_flight(&self) -> usize {
        self.replies.lock().len()
    }

    /// Replies dropped since the start because their bot had too many in flight.
    pub fn replies_dropped(&self) -> u64 {
        self.dropped.load(Ordering::Relaxed)
    }

    /// Saves the Telegram settings of `bot`. A new `token` is checked with `getMe` first (a
    /// refused one is never stored); the old poll is stopped and awaited, then the token is
    /// stored and the offset erased (a new token may be another Telegram bot, and the old poll
    /// can no longer write its offset), and the poll restarts. Turning the channel on again
    /// after `enabled: false` erases the offset too, before the settings are written (a failed
    /// erase leaves the channel off): updates sent while it was off are skipped. Queued entries
    /// of a sender no longer allowed (or of a channel turned off) are dropped once the poll has
    /// stopped or follows the new settings.
    /// Turning the channel on without any token stored is refused. Settings that cannot be read
    /// are never rewritten.
    pub async fn configure_telegram(
        self: &Arc<Self>,
        bot: &Bot,
        input: TelegramInput,
    ) -> Result<BotChannelsView, ChannelError> {
        let _g = self.config_gate.lock().await;
        if self.shutdown.is_cancelled() {
            return Err(ChannelError::Local(SHUT_DOWN_TEXT.into()));
        }
        self.check_bot_exists(&bot.id)?;
        let secret = telegram_secret_name(&bot.id);
        let mut cfg = self.read_config(&bot.id, ChannelKind::Telegram)?;
        let old = cfg.telegram.clone().unwrap_or_default();
        let token = input
            .token
            .map(|t| t.trim().to_string())
            .filter(|t| !t.is_empty());
        let mut username = old.bot_username.clone();
        let new_api = match token {
            Some(token) => {
                if let Some(name) = self.token_owner(&bot.id, &token).await? {
                    return Err(ChannelError::TokenTaken(name));
                }
                let api = Arc::new(TelegramApi::new(&self.deps.telegram_api_url, token.clone()));
                let info = api.get_me().await.map_err(|e| {
                    tracing::warn!(bot_id = %bot.id, "bots_telegram_token_refused");
                    token_error(e)
                })?;
                // The old poll ends before anything changes: it can no longer write an offset
                // of the old Telegram bot after the erase below.
                self.stop_telegram(&bot.id).await;
                let description = format!("Telegram token of bot {}", bot.name);
                if let Err(e) = self.vault_put(&secret, &token, &description).await {
                    tracing::warn!(bot_id = %bot.id, "bots_telegram_vault_unavailable");
                    self.restart_from_vault(&bot.id, old.enabled).await;
                    return Err(e);
                }
                self.tokens.lock().insert(bot.id.clone(), true);
                self.reset_telegram_offset(&bot.id)?;
                username = info.username;
                Some(api)
            }
            None => None,
        };
        let has_token =
            new_api.is_some() || (input.enabled && self.has_token(&bot.id, &secret).await?);
        if input.enabled && !has_token {
            return Err(ChannelError::Config(NEED_TOKEN_TEXT.into()));
        }
        let running = self.telegram.lock().contains_key(&bot.id);
        if input.enabled && new_api.is_none() && !running {
            // Turned on again after being off: the updates sent meanwhile are skipped, as on a
            // first enable (offset -1). A daemon restart resumes instead (`start_all`). Erased
            // before the settings are written: if the erase fails the channel stays saved as
            // off, so a daemon restart cannot resume from the old offset.
            self.reset_telegram_offset(&bot.id)?;
        }
        cfg.telegram = Some(TelegramConfig {
            enabled: input.enabled,
            secret_name: secret.clone(),
            allowed_user_ids: dedup(input.allowed_user_ids),
            bot_username: username,
        });
        self.save_config(&bot.id, &cfg)
            .await
            .map_err(ChannelError::Local)?;
        // Written first, cancelled second: a turn ending from now on reads the new settings.
        if new_api.is_some() {
            // Replies on their way use the old token.
            self.cancel_replies(|r| r.bot_id == bot.id && r.kind == ChannelKind::Telegram);
        }
        self.cancel_replies_not_allowed(&bot.id, &cfg);
        if !input.enabled {
            self.stop_telegram(&bot.id).await;
        } else if let Some(api) = new_api {
            self.start_telegram(&bot.id, api).await;
        } else if !running {
            self.restart_from_vault(&bot.id, true).await;
        }
        // Once the old poll has stopped: an entry its last batch pushed is dropped too.
        self.drop_queued_not_allowed(&bot.id, &cfg);
        tracing::info!(bot_id = %bot.id, enabled = input.enabled, "bots_telegram_configured");
        Ok(self.view(&bot.id))
    }

    /// Saves the iMessage settings of `bot`. Handles are normalised; a handle another bot
    /// already listed (channel on) is refused: the Mac has one Apple ID, so a handle routes
    /// to one bot. The shared poll then follows the routes: started with the first one (from
    /// the base's end, see [`Self::sync_imessage`]), stopped with the last. When the poll is
    /// about to start, the saved cursor is erased before the settings are written (a failed
    /// erase leaves the channel as it was). Queued entries of a handle no longer allowed are
    /// dropped once the poll has stopped or follows the new routes. Settings that cannot be
    /// read (this bot's or another's) refuse the change.
    pub async fn configure_imessage(
        self: &Arc<Self>,
        bot: &Bot,
        input: IMessageInput,
    ) -> Result<BotChannelsView, ChannelError> {
        let _g = self.config_gate.lock().await;
        if self.shutdown.is_cancelled() {
            return Err(ChannelError::Local(SHUT_DOWN_TEXT.into()));
        }
        self.check_bot_exists(&bot.id)?;
        if !self.deps.imessage_supported {
            return Err(ChannelError::Config(NEEDS_MACOS_TEXT.into()));
        }
        let handles = input
            .allowed_handles
            .iter()
            .map(|h| normalize_handle(h).map_err(ChannelError::Config))
            .collect::<Result<Vec<_>, _>>()?;
        let handles = dedup(handles);
        let mut cfg = self.read_config(&bot.id, ChannelKind::Imessage)?;
        if input.enabled {
            let others = self.bots.list_bots().map_err(|e| {
                tracing::warn!(error = %e, "bots_channel_list_failed");
                ChannelError::Local(LIST_FAILED_TEXT.into())
            })?;
            for other in others.iter().filter(|o| o.id != bot.id) {
                let theirs = self
                    .state
                    .try_config(&other.id)
                    .map_err(ChannelError::Local)?;
                let Some(theirs) = theirs.imessage.filter(|i| i.enabled) else {
                    continue;
                };
                // Their list normalised too: an older setting may hold another form.
                let taken = theirs
                    .allowed_handles
                    .iter()
                    .filter_map(|t| normalize_handle(t).ok())
                    .any(|t| handles.contains(&t));
                if taken {
                    return Err(ChannelError::SenderTaken(other.name.clone()));
                }
            }
        }
        let starts = input.enabled
            && !handles.is_empty()
            && self.imessage.lock().is_none()
            && !self.shutdown.is_cancelled();
        if starts {
            // The poll starts from the base's end (see `sync_imessage`). Erased before the
            // settings are written: if the erase fails the channel stays saved as it was, so a
            // daemon restart cannot resume from the old cursor.
            self.reset_imessage_cursor()?;
        }
        cfg.imessage = Some(IMessageConfig {
            enabled: input.enabled,
            allowed_handles: handles,
        });
        self.save_config(&bot.id, &cfg)
            .await
            .map_err(ChannelError::Local)?;
        self.cancel_replies_not_allowed(&bot.id, &cfg);
        let synced = self.sync_imessage(false).await;
        // Once the routes follow the new settings (or the poll has stopped): an entry a batch
        // pushed meanwhile is dropped too.
        self.drop_queued_not_allowed(&bot.id, &cfg);
        synced?;
        tracing::info!(bot_id = %bot.id, enabled = input.enabled, "bots_imessage_configured");
        Ok(self.view(&bot.id))
    }

    /// Turns a channel off. The settings are written first, then the replies on their way
    /// (test messages included) are cancelled: a turn ending meanwhile reads the channel off.
    /// Once the poll has stopped, the channel's entries not yet started are dropped.
    /// Telegram then stops its poll and deletes the token from the vault; iMessage keeps the
    /// list (the handles stay with the bot only while the channel is on). Settings that cannot
    /// be read are not rewritten: the error goes in the status, and the replies and the
    /// Telegram poll stop all the same.
    pub async fn disable(self: &Arc<Self>, bot_id: &str, kind: ChannelKind) -> BotChannelsView {
        let _g = self.config_gate.lock().await;
        if self.removed.lock().contains(bot_id) {
            // `remove_bot` already stopped and erased everything: writing settings now would
            // leave them behind the deleted bot.
            return self.view(bot_id);
        }
        self.reply_errors.lock().remove(&(bot_id.to_string(), kind));
        let written = match self.read_config(bot_id, kind) {
            Ok(mut cfg) => {
                match kind {
                    ChannelKind::Telegram => {
                        if let Some(tg) = cfg.telegram.as_mut() {
                            tg.enabled = false;
                            tg.bot_username = None;
                        }
                    }
                    ChannelKind::Imessage => {
                        if let Some(im) = cfg.imessage.as_mut() {
                            im.enabled = false;
                        }
                    }
                }
                match self.save_config(bot_id, &cfg).await {
                    Ok(()) => true,
                    Err(e) => {
                        tracing::warn!(bot_id, "bots_channel_disable_save_failed");
                        self.reply_errors.lock().insert(
                            (bot_id.to_string(), kind),
                            (e, status_codes::CHANNEL_FAILED),
                        );
                        false
                    }
                }
            }
            Err(_) => false,
        };
        self.cancel_replies(|r| r.bot_id == bot_id && r.kind == kind);
        match kind {
            ChannelKind::Telegram => {
                self.stop_telegram(bot_id).await;
                if written {
                    self.delete_token(bot_id).await;
                }
            }
            ChannelKind::Imessage => {
                if let Err(e) = self.sync_imessage(false).await {
                    tracing::warn!(error = error_kind(&e), "bots_imessage_sync_failed");
                }
            }
        }
        // After the poll stopped: an entry its last batch pushed is dropped too.
        self.drop_queued(bot_id, |k, _| k == kind);
        tracing::info!(bot_id, channel = kind.label(), "bots_channel_disabled");
        self.view(bot_id)
    }

    /// A deleted bot: its channel settings, counters and offset are erased first, then its
    /// replies are cancelled, its poll stops and its token leaves the vault; then its channel
    /// entries not yet started are dropped.
    pub async fn remove_bot(&self, bot_id: &str) {
        let _g = self.config_gate.lock().await;
        self.removed.lock().insert(bot_id.to_string());
        {
            let _w = self.push_gate.write().await;
            self.state.forget_bot(bot_id);
        }
        self.cancel_replies(|r| r.bot_id == bot_id);
        self.reply_errors.lock().retain(|(b, _), _| b != bot_id);
        self.stop_telegram(bot_id).await;
        self.delete_token(bot_id).await;
        self.tokens.lock().remove(bot_id);
        if let Err(e) = self.sync_imessage(false).await {
            tracing::warn!(error = error_kind(&e), "bots_imessage_sync_failed");
        }
        self.drop_queued(bot_id, |_, _| true);
        tracing::info!(bot_id, "bots_channels_removed");
    }

    /// Undoes the removed mark of [`ChannelHub::remove_bot`] when the route could not delete
    /// the bot from the store: the bot stays listed, so its channels must answer again instead
    /// of `not_found`. What `remove_bot` erased (settings, counters, token) stays erased: the
    /// bot comes back with both channels off, and the user sets them up again.
    pub async fn restore_bot(&self, bot_id: &str) {
        let _g = self.config_gate.lock().await;
        self.removed.lock().remove(bot_id);
        tracing::info!(bot_id, "bots_channels_restored");
    }

    /// The bot's channels. Never reads the vault. Settings that cannot be read show both
    /// channels off, with the error in their status.
    pub fn view(&self, bot_id: &str) -> BotChannelsView {
        let cfg = match self.state.try_config(bot_id) {
            Ok(cfg) => cfg,
            Err(e) => return unreadable_view(&e),
        };
        let reply_error = |kind| {
            self.reply_errors
                .lock()
                .get(&(bot_id.to_string(), kind))
                .cloned()
        };
        let telegram = cfg.telegram.map(|t| {
            let stats = self.state.bot_stats(bot_id).telegram;
            let live = self
                .telegram
                .lock()
                .get(bot_id)
                .map(|s| s.status.lock().clone());
            TelegramView {
                enabled: t.enabled,
                has_token: self.tokens.lock().get(bot_id).copied().unwrap_or(false),
                bot_username: t.bot_username,
                allowed_user_ids: t.allowed_user_ids,
                status: merged_status(live, t.enabled, &stats, reply_error(ChannelKind::Telegram)),
                recent_unknown: stats.recent_unknown,
            }
        });
        let imessage = cfg.imessage.map(|i| {
            let stats = self.state.imessage_stats();
            let live = self
                .imessage
                .lock()
                .is_some()
                .then(|| self.imessage_status.lock().clone());
            IMessageView {
                enabled: i.enabled,
                allowed_handles: i.allowed_handles,
                status: merged_status(live, i.enabled, &stats, reply_error(ChannelKind::Imessage)),
            }
        });
        BotChannelsView { telegram, imessage }
    }

    /// Sends `Test message from <bot name> (Fondation).` to `to` when it is on the list, else
    /// to the first allowed sender. Refused when the channel is off. Waits for the send, in
    /// line with the replies to that conversation; `disable` and `remove_bot` cancel it.
    pub async fn send_test(
        &self,
        bot: &Bot,
        kind: ChannelKind,
        to: Option<String>,
    ) -> Result<(), ChannelError> {
        // The bot is checked and the reply registered under the gate: a `remove_bot` that
        // follows cancels the reply, and one that came first refuses the test.
        let gate = self.config_gate.lock().await;
        self.check_bot_exists(&bot.id)?;
        let cfg = self
            .state
            .try_config(&bot.id)
            .map_err(ChannelError::Local)?;
        let (enabled, allowed): (bool, Vec<String>) = match kind {
            ChannelKind::Telegram => cfg.telegram.map_or((false, Vec::new()), |t| {
                (
                    t.enabled,
                    t.allowed_user_ids.iter().map(i64::to_string).collect(),
                )
            }),
            ChannelKind::Imessage => cfg
                .imessage
                .map_or((false, Vec::new()), |i| (i.enabled, i.allowed_handles)),
        };
        if !enabled {
            return Err(ChannelError::Config(CHANNEL_OFF_TEXT.into()));
        }
        let wanted = to.and_then(|t| normalize_ref(kind, &t));
        let target = wanted
            .filter(|t| allowed.contains(t))
            .or_else(|| allowed.first().cloned())
            .ok_or_else(|| ChannelError::Config(NO_SENDER_TEXT.into()))?;
        let Some(hub) = self.me.upgrade() else {
            return Err(ChannelError::Local(SHUT_DOWN_TEXT.into()));
        };
        let (id, target, cancel) = match self.register(&bot.id, kind, &target) {
            Ok(r) => r,
            Err(Skip::Unreadable) => {
                return Err(ChannelError::Local(CONFIG_READ_FAILED.into()));
            }
            Err(Skip::NotAllowed) => return Err(ChannelError::Config(CHANNEL_OFF_TEXT.into())),
            Err(Skip::Full) => return Err(ChannelError::Remote(BUSY_TEXT.into())),
        };
        drop(gate);
        let text = format!("Test message from {} (Fondation).", bot.name);
        match hub
            .run_reply(id, bot.id.clone(), kind, target, text, cancel)
            .await
        {
            Delivery::Sent => Ok(()),
            Delivery::Failed(e) => Err(e),
            Delivery::TimedOut => Err(ChannelError::Remote(REPLY_TIMEOUT_TEXT.into())),
            Delivery::Cancelled => Err(ChannelError::Local(CANCELLED_TEXT.into())),
        }
    }

    /// Under `config_gate`: the bot was not removed ([`ChannelHub::remove_bot`]) and is still
    /// in the store. A store that cannot be read refuses the change.
    fn check_bot_exists(&self, bot_id: &str) -> Result<(), ChannelError> {
        if self.removed.lock().contains(bot_id) {
            return Err(ChannelError::UnknownBot);
        }
        match self.bots.get_bot(bot_id) {
            Ok(Some(_)) => Ok(()),
            Ok(None) => Err(ChannelError::UnknownBot),
            Err(_) => {
                tracing::warn!(bot_id, "bots_channel_bot_read_failed");
                Err(ChannelError::Local(LIST_FAILED_TEXT.into()))
            }
        }
    }

    /// The bot's settings, or a fixed-text error noted in the channel's status.
    fn read_config(
        &self,
        bot_id: &str,
        kind: ChannelKind,
    ) -> Result<BotChannelsConfig, ChannelError> {
        self.state.try_config(bot_id).map_err(|e| {
            self.note_unreadable(bot_id, kind);
            ChannelError::Local(e)
        })
    }

    fn note_unreadable(&self, bot_id: &str, kind: ChannelKind) {
        self.reply_errors.lock().insert(
            (bot_id.to_string(), kind),
            (CONFIG_READ_FAILED.to_string(), status_codes::CHANNEL_FAILED),
        );
    }

    /// The vault, off the async workers (a Keychain call can block on a prompt).
    async fn vault_get(&self, name: &str) -> Result<Option<String>, ChannelError> {
        let vault = self.deps.vault.clone();
        let name = name.to_string();
        tokio::task::spawn_blocking(move || vault.get(&name))
            .await
            .map_err(|_| ChannelError::Local(VAULT_TEXT.into()))?
            .map_err(|_| ChannelError::Local(VAULT_TEXT.into()))
    }

    async fn vault_put(
        &self,
        name: &str,
        value: &str,
        description: &str,
    ) -> Result<(), ChannelError> {
        let vault = self.deps.vault.clone();
        let (name, value, description) =
            (name.to_string(), value.to_string(), description.to_string());
        tokio::task::spawn_blocking(move || vault.put(&name, &value, &description))
            .await
            .map_err(|_| ChannelError::Local(VAULT_TEXT.into()))?
            .map_err(|_| ChannelError::Local(VAULT_TEXT.into()))
    }

    async fn delete_token(&self, bot_id: &str) {
        let vault = self.deps.vault.clone();
        let name = telegram_secret_name(bot_id);
        let deleted = tokio::task::spawn_blocking(move || vault.delete(&name)).await;
        if !matches!(deleted, Ok(Ok(()))) {
            tracing::warn!(bot_id, "bots_telegram_token_delete_failed");
        }
        self.tokens.lock().insert(bot_id.to_string(), false);
    }

    /// Name of another bot whose stored Telegram token is `token`: two polls on one token
    /// conflict, and replies would leave as the wrong bot. Compares SHA-256 digests of the
    /// vault values; neither value is logged. Runs under `config_gate`, so two saves of one
    /// token cannot both pass.
    async fn token_owner(&self, bot_id: &str, token: &str) -> Result<Option<String>, ChannelError> {
        let bots = self.bots.list_bots().map_err(|e| {
            tracing::warn!(error = %e, "bots_channel_list_failed");
            ChannelError::Local(LIST_FAILED_TEXT.into())
        })?;
        let wanted = Sha256::digest(token.as_bytes());
        for other in bots.iter().filter(|b| b.id != bot_id) {
            let Some(stored) = self.vault_get(&telegram_secret_name(&other.id)).await? else {
                continue;
            };
            if Sha256::digest(stored.trim().as_bytes()) == wanted {
                tracing::warn!(bot_id, "bots_telegram_token_taken");
                return Ok(Some(other.name.clone()));
            }
        }
        Ok(None)
    }

    /// Whether a token is stored: the noted answer, else one vault read.
    async fn has_token(&self, bot_id: &str, secret: &str) -> Result<bool, ChannelError> {
        if let Some(known) = self.tokens.lock().get(bot_id).copied() {
            return Ok(known);
        }
        let present = self.vault_get(secret).await?.is_some();
        self.tokens.lock().insert(bot_id.to_string(), present);
        Ok(present)
    }

    /// Starts the bot's poll with the stored token when `enabled` (after a failed change).
    async fn restart_from_vault(&self, bot_id: &str, enabled: bool) {
        if !enabled {
            return;
        }
        match self.vault_get(&telegram_secret_name(bot_id)).await {
            Ok(Some(token)) => {
                let api = Arc::new(TelegramApi::new(&self.deps.telegram_api_url, token));
                self.start_telegram(bot_id, api).await;
            }
            _ => tracing::warn!(bot_id, "bots_telegram_restart_failed"),
        }
    }

    /// Starts (or restarts) the bot's Telegram poll with `api`; the previous one is stopped
    /// first, so two polls never process the same updates.
    async fn start_telegram(&self, bot_id: &str, api: Arc<TelegramApi>) {
        self.stop_telegram(bot_id).await;
        if self.shutdown.is_cancelled() {
            return;
        }
        let status = Arc::new(Mutex::new(ChannelStatus::default()));
        let cancel = self.shutdown.child_token();
        let runner = TelegramRunner {
            bot_id: bot_id.to_string(),
            api: api.clone(),
            state: self.state.clone(),
            sink: self.sink.clone(),
            status: status.clone(),
            poll_timeout_secs: POLL_TIMEOUT_SECS,
        };
        let task = tokio::spawn(runner.run(cancel.clone()));
        self.telegram.lock().insert(
            bot_id.to_string(),
            TelegramSlot {
                runner: Runner { cancel, task },
                status,
                api,
            },
        );
    }

    /// Writes the bot's channel settings under the write side of `push_gate`: a runner push
    /// on its way ends first, any later one is checked against these settings ([`GatedSink`]).
    async fn save_config(&self, bot_id: &str, cfg: &BotChannelsConfig) -> Result<(), String> {
        let _w = self.push_gate.write().await;
        self.state.save_config(bot_id, cfg)
    }

    /// Erases the shared iMessage cursor: the next poll starts as a first one and puts it on
    /// `MAX(ROWID)`, so nothing written before reaches a bot.
    fn reset_imessage_cursor(&self) -> Result<(), ChannelError> {
        if self.deps.store.delete_kv(KV_IMESSAGE_CURSOR).is_err() {
            tracing::warn!("bots_imessage_cursor_reset_failed");
            return Err(ChannelError::Local(CURSOR_RESET_TEXT.into()));
        }
        Ok(())
    }

    /// Erases the bot's Telegram offset: its next poll starts as a first one (`offset = -1`)
    /// and skips the updates waiting on Telegram's side.
    fn reset_telegram_offset(&self, bot_id: &str) -> Result<(), ChannelError> {
        if self
            .deps
            .store
            .delete_kv(&telegram_offset_key(bot_id))
            .is_err()
        {
            tracing::warn!(bot_id, "bots_telegram_offset_reset_failed");
            return Err(ChannelError::Local(CURSOR_RESET_TEXT.into()));
        }
        Ok(())
    }

    /// Fails the bot's channel entries still waiting in its inbox (never taken by a turn)
    /// that `pick` selects by channel and conversation: an order sent before the channel was
    /// turned off, or before its sender left the list, does not run afterwards. An entry
    /// already running is left alone (its reply is cancelled instead).
    fn drop_queued(&self, bot_id: &str, pick: impl Fn(ChannelKind, &str) -> bool) {
        let pending = match self.bots.pending(bot_id) {
            Ok(p) => p,
            Err(_) => {
                tracing::warn!(bot_id, "bots_channel_queue_read_failed");
                return;
            }
        };
        let ids: Vec<String> = pending
            .into_iter()
            .filter(|e| {
                ChannelKind::from_source(&e.source)
                    .is_some_and(|k| pick(k, e.source_ref.as_deref().unwrap_or("")))
            })
            .map(|e| e.id)
            .collect();
        if ids.is_empty() {
            return;
        }
        match self.bots.fail_pending_entries(&ids, wall_ms()) {
            Ok(dropped) => tracing::info!(bot_id, dropped, "bots_channel_queue_dropped"),
            Err(_) => tracing::warn!(bot_id, "bots_channel_queue_drop_failed"),
        }
    }

    /// [`Self::drop_queued`] for the entries whose conversation `cfg` no longer allows.
    fn drop_queued_not_allowed(&self, bot_id: &str, cfg: &BotChannelsConfig) {
        self.drop_queued(bot_id, |kind, conversation| {
            self.allowed_target(cfg, kind, conversation).is_none()
        });
    }

    async fn stop_telegram(&self, bot_id: &str) {
        let slot = self.telegram.lock().remove(bot_id);
        if let Some(slot) = slot {
            slot.runner.stop().await;
        }
    }

    /// Rebuilds the handle routes from the bots' settings (channel on), then starts the shared
    /// iMessage poll when a route exists, or stops it when none is left. A bot whose settings
    /// cannot be read gets no route (its senders are ignored, never sent to another bot).
    ///
    /// `resume` is true only at daemon start: the poll goes on from the saved cursor. Any
    /// other start comes after the poll was stopped (no route was left, or none existed at
    /// start): the saved cursor is erased first, so the first poll puts it on `MAX(ROWID)` and
    /// nothing written while the channel was off reaches a bot. A cursor that cannot be erased
    /// leaves the poll stopped.
    async fn sync_imessage(&self, resume: bool) -> Result<(), ChannelError> {
        if !self.deps.imessage_supported {
            return Ok(());
        }
        let bots = self.bots.list_bots().map_err(|e| {
            tracing::warn!(error = %e, "bots_channel_list_failed");
            ChannelError::Local(LIST_FAILED_TEXT.into())
        })?;
        let mut routes = HashMap::new();
        for b in &bots {
            let Ok(cfg) = self.state.try_config(&b.id) else {
                self.note_unreadable(&b.id, ChannelKind::Imessage);
                continue;
            };
            let Some(im) = cfg.imessage.filter(|i| i.enabled) else {
                continue;
            };
            for handle in im.allowed_handles {
                // Keys normalised here too (an older setting may hold another form).
                let Ok(handle) = normalize_handle(&handle) else {
                    continue;
                };
                if routes.contains_key(&handle) {
                    tracing::warn!(bot_id = %b.id, "bots_imessage_handle_shared");
                    continue;
                }
                routes.insert(handle, b.id.clone());
            }
        }
        let any = !routes.is_empty();
        *self.routes.write() = routes;
        let running = self.imessage.lock().is_some();
        if any && !running && !self.shutdown.is_cancelled() {
            if !resume {
                self.reset_imessage_cursor()?;
            }
            let cancel = self.shutdown.child_token();
            let runner = IMessageRunner {
                helper: self.deps.helper.clone(),
                state: self.state.clone(),
                sink: self.sink.clone(),
                status: self.imessage_status.clone(),
                routes: self.routes.clone(),
            };
            let task = tokio::spawn(runner.run(cancel.clone()));
            *self.imessage.lock() = Some(Runner { cancel, task });
        } else if !any && running {
            let runner = self.imessage.lock().take();
            if let Some(runner) = runner {
                runner.stop().await;
            }
            *self.imessage_status.lock() = ChannelStatus::default();
        }
        Ok(())
    }

    /// The channel that sends a reply of `bot_id`: Telegram with the running poll's client
    /// (else one built from the stored token), iMessage through the helper. Called once the
    /// reply is allowed: the vault is read only then.
    async fn channel_for(
        &self,
        bot_id: &str,
        kind: ChannelKind,
    ) -> Result<Arc<dyn Channel>, ChannelError> {
        match kind {
            ChannelKind::Telegram => {
                let api = self.telegram.lock().get(bot_id).map(|s| s.api.clone());
                let api = match api {
                    Some(api) => api,
                    None => {
                        let token = self
                            .vault_get(&telegram_secret_name(bot_id))
                            .await?
                            .ok_or_else(|| ChannelError::Config(NEED_TOKEN_TEXT.into()))?;
                        Arc::new(TelegramApi::new(&self.deps.telegram_api_url, token))
                    }
                };
                Ok(Arc::new(TelegramChannel::new(bot_id, api)))
            }
            ChannelKind::Imessage => {
                if !self.deps.imessage_supported {
                    return Err(ChannelError::Config(NEEDS_MACOS_TEXT.into()));
                }
                Ok(Arc::new(IMessageChannel::new(self.deps.helper.clone())))
            }
        }
    }

    /// [`allowed_target`] on this Mac.
    fn allowed_target(
        &self,
        cfg: &BotChannelsConfig,
        kind: ChannelKind,
        conversation: &str,
    ) -> Option<String> {
        allowed_target(cfg, kind, conversation, self.deps.imessage_supported)
    }

    /// Registers a reply after reading the bot's settings under the `replies` lock: a change
    /// of settings writes first and cancels second (under the same lock), so a reply is either
    /// seen and cancelled, or registered after the change and checked against it. A bot with
    /// [`MAX_REPLIES_PER_BOT`] replies in flight drops its oldest waiting one (counted), or
    /// this one when none waits.
    fn register(
        &self,
        bot_id: &str,
        kind: ChannelKind,
        conversation: &str,
    ) -> Result<(u64, String, CancellationToken), Skip> {
        let mut replies = self.replies.lock();
        let cfg = self
            .state
            .try_config(bot_id)
            .map_err(|_| Skip::Unreadable)?;
        let target = self
            .allowed_target(&cfg, kind, conversation)
            .ok_or(Skip::NotAllowed)?;
        let live: Vec<(u64, bool)> = replies
            .iter()
            .filter(|(_, r)| r.bot_id == bot_id && !r.cancel.is_cancelled())
            .map(|(id, r)| (*id, r.started))
            .collect();
        if live.len() >= MAX_REPLIES_PER_BOT {
            self.dropped.fetch_add(1, Ordering::Relaxed);
            tracing::warn!(bot_id, channel = kind.label(), "bots_channel_reply_dropped");
            let oldest_waiting = live.iter().filter(|(_, s)| !s).map(|(id, _)| *id).min();
            match oldest_waiting.and_then(|id| replies.get(&id)) {
                Some(r) => r.cancel.cancel(),
                None => return Err(Skip::Full),
            }
        }
        let id = self.next_reply.fetch_add(1, Ordering::Relaxed);
        let cancel = self.shutdown.child_token();
        replies.insert(
            id,
            Reply {
                bot_id: bot_id.to_string(),
                kind,
                conversation: target.clone(),
                cancel: cancel.clone(),
                started: false,
            },
        );
        Ok((id, target, cancel))
    }

    /// True when `id` is the oldest live reply of its conversation; it is then marked started.
    fn take_turn(&self, id: u64) -> bool {
        let mut replies = self.replies.lock();
        let Some(me) = replies.get(&id) else {
            return false;
        };
        let ahead = replies.iter().any(|(other, r)| {
            *other < id
                && !r.cancel.is_cancelled()
                && r.bot_id == me.bot_id
                && r.kind == me.kind
                && r.conversation == me.conversation
        });
        if ahead {
            return false;
        }
        if let Some(me) = replies.get_mut(&id) {
            me.started = true;
        }
        true
    }

    /// Waits for the replies before it to the same conversation, then sends. Telegram keeps
    /// one second after a sent reply before the next one starts (Bot API FAQ).
    async fn run_reply(
        self: Arc<Self>,
        id: u64,
        bot_id: String,
        kind: ChannelKind,
        target: String,
        text: String,
        cancel: CancellationToken,
    ) -> Delivery {
        loop {
            let changed = self.lane_changed.notified();
            tokio::pin!(changed);
            changed.as_mut().enable();
            if self.take_turn(id) {
                break;
            }
            tokio::select! {
                biased;
                _ = cancel.cancelled() => {
                    self.finish_reply(id, &bot_id, kind, &Delivery::Cancelled);
                    return Delivery::Cancelled;
                }
                _ = changed => {}
            }
        }
        let outcome = match self.channel_for(&bot_id, kind).await {
            Ok(channel) => deliver(channel.as_ref(), &target, &text, &cancel, REPLY_TIMEOUT).await,
            Err(e) => Delivery::Failed(e),
        };
        if matches!(outcome, Delivery::Sent) && kind == ChannelKind::Telegram {
            tokio::select! {
                _ = cancel.cancelled() => {}
                _ = tokio::time::sleep(TELEGRAM_REPLY_GAP) => {}
            }
        }
        self.finish_reply(id, &bot_id, kind, &outcome);
        outcome
    }

    fn cancel_replies(&self, pick: impl Fn(&Reply) -> bool) {
        for r in self.replies.lock().values().filter(|r| pick(r)) {
            r.cancel.cancel();
        }
    }

    /// Cancels the bot's replies whose conversation `cfg` no longer allows. Runs after the new
    /// settings are saved (see [`Self::register`]).
    fn cancel_replies_not_allowed(&self, bot_id: &str, cfg: &BotChannelsConfig) {
        for r in self.replies.lock().values() {
            if r.bot_id == bot_id && self.allowed_target(cfg, r.kind, &r.conversation).is_none() {
                r.cancel.cancel();
            }
        }
    }

    fn finish_reply(&self, id: u64, bot_id: &str, kind: ChannelKind, outcome: &Delivery) {
        self.replies.lock().remove(&id);
        self.lane_changed.notify_waiters();
        let key = (bot_id.to_string(), kind);
        match outcome {
            Delivery::Sent => {
                self.reply_errors.lock().remove(&key);
                tracing::info!(bot_id, channel = kind.label(), "bots_channel_reply_sent");
            }
            Delivery::Failed(e) => {
                tracing::warn!(
                    bot_id,
                    channel = kind.label(),
                    error = error_kind(e),
                    "bots_channel_reply_failed"
                );
                self.reply_errors
                    .lock()
                    .insert(key, (failure_text(kind, e), failure_code(e)));
            }
            Delivery::TimedOut => {
                tracing::warn!(
                    bot_id,
                    channel = kind.label(),
                    "bots_channel_reply_timed_out"
                );
                self.reply_errors.lock().insert(
                    key,
                    (REPLY_TIMEOUT_TEXT.to_string(), status_codes::REPLY_FAILED),
                );
            }
            Delivery::Cancelled => {
                tracing::info!(
                    bot_id,
                    channel = kind.label(),
                    "bots_channel_reply_cancelled"
                );
            }
        }
    }
}

/// The normalised conversation when `kind` is on in `cfg` and `conversation` is on its list
/// (iMessage only where `imessage_supported`).
fn allowed_target(
    cfg: &BotChannelsConfig,
    kind: ChannelKind,
    conversation: &str,
    imessage_supported: bool,
) -> Option<String> {
    let target = normalize_ref(kind, conversation)?;
    let allowed = match kind {
        ChannelKind::Telegram => cfg.telegram.as_ref().is_some_and(|t| {
            t.enabled && t.allowed_user_ids.iter().any(|id| id.to_string() == target)
        }),
        ChannelKind::Imessage => {
            imessage_supported
                && cfg
                    .imessage
                    .as_ref()
                    .is_some_and(|i| i.enabled && i.allowed_handles.contains(&target))
        }
    };
    allowed.then_some(target)
}

fn wall_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.as_millis() as i64)
}

/// Both channels off, with `error` in their status: settings that could not be read.
fn unreadable_view(error: &str) -> BotChannelsView {
    let mut status = ChannelStatus {
        health: ChannelHealth::Error,
        ..ChannelStatus::default()
    };
    status.set_error(error, status_codes::CHANNEL_FAILED);
    BotChannelsView {
        telegram: Some(TelegramView {
            enabled: false,
            has_token: false,
            bot_username: None,
            allowed_user_ids: Vec::new(),
            status: status.clone(),
            recent_unknown: Vec::new(),
        }),
        imessage: Some(IMessageView {
            enabled: false,
            allowed_handles: Vec::new(),
            status,
        }),
    }
}

/// A conversation reference in its stored form: a Telegram chat id as decimal, an iMessage
/// handle normalised. `None` when it is not one.
fn normalize_ref(kind: ChannelKind, conversation: &str) -> Option<String> {
    match kind {
        ChannelKind::Telegram => conversation
            .trim()
            .parse::<i64>()
            .ok()
            .map(|id| id.to_string()),
        ChannelKind::Imessage => normalize_handle(conversation).ok(),
    }
}

impl Drop for ChannelHub {
    fn drop(&mut self) {
        self.shutdown.cancel();
    }
}

#[async_trait]
impl TurnReplyHook for ChannelHub {
    /// Registers the reply of a channel entry and returns: it waits for the replies before it
    /// to the same conversation and is sent detached, bounded by [`REPLY_TIMEOUT`]. Nothing
    /// for an entry from elsewhere, without a conversation, or whose conversation the bot's
    /// settings no longer allow (checked before any vault read). Unreadable settings: no
    /// reply, the error goes in the status.
    async fn on_turn_end(&self, bot: &Bot, entry: &InboxEntry, outcome: &TurnOutcome) {
        let Some(kind) = ChannelKind::from_source(&entry.source) else {
            return;
        };
        let Some(conversation) = entry.source_ref.as_deref() else {
            return;
        };
        if self.shutdown.is_cancelled() {
            return;
        }
        let Some(hub) = self.me.upgrade() else {
            return;
        };
        let (id, target, cancel) = match self.register(&bot.id, kind, conversation) {
            Ok(r) => r,
            Err(Skip::Unreadable) => {
                tracing::warn!(bot_id = %bot.id, channel = kind.label(), "bots_channel_reply_unreadable_settings");
                self.note_unreadable(&bot.id, kind);
                return;
            }
            Err(Skip::NotAllowed) => {
                tracing::info!(bot_id = %bot.id, channel = kind.label(), "bots_channel_reply_skipped");
                return;
            }
            Err(Skip::Full) => return,
        };
        let text = report_text(outcome);
        tokio::spawn(hub.run_reply(id, bot.id.clone(), kind, target, text, cancel));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A channel that never answers, or records what it sent.
    #[derive(Default)]
    struct SlowChannel {
        hang: bool,
        sent: Mutex<Vec<(String, String)>>,
    }

    #[async_trait]
    impl Channel for SlowChannel {
        fn kind(&self) -> ChannelKind {
            ChannelKind::Telegram
        }
        async fn send(&self, conversation_ref: &str, text: &str) -> Result<(), ChannelError> {
            if self.hang {
                std::future::pending::<()>().await;
            }
            self.sent
                .lock()
                .push((conversation_ref.to_string(), text.to_string()));
            Ok(())
        }
    }

    #[tokio::test(start_paused = true)]
    async fn a_reply_that_never_ends_is_dropped_at_the_bound() {
        let ch = SlowChannel {
            hang: true,
            ..SlowChannel::default()
        };
        let cancel = CancellationToken::new();
        let started = tokio::time::Instant::now();
        let out = deliver(&ch, "7", "x", &cancel, REPLY_TIMEOUT).await;
        assert!(matches!(out, Delivery::TimedOut), "{out:?}");
        assert_eq!(started.elapsed(), REPLY_TIMEOUT);
    }

    #[tokio::test(start_paused = true)]
    async fn a_cancelled_reply_stops_at_once() {
        let ch = SlowChannel {
            hang: true,
            ..SlowChannel::default()
        };
        let cancel = CancellationToken::new();
        let c = cancel.clone();
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_secs(5)).await;
            c.cancel();
        });
        let started = tokio::time::Instant::now();
        let out = deliver(&ch, "7", "x", &cancel, REPLY_TIMEOUT).await;
        assert!(matches!(out, Delivery::Cancelled), "{out:?}");
        assert_eq!(started.elapsed(), Duration::from_secs(5));
    }

    #[tokio::test]
    async fn a_reply_is_sent_once() {
        let ch = SlowChannel::default();
        let out = deliver(&ch, "7", "Saved.", &CancellationToken::new(), REPLY_TIMEOUT).await;
        assert!(matches!(out, Delivery::Sent));
        assert_eq!(
            *ch.sent.lock(),
            vec![("7".to_string(), "Saved.".to_string())]
        );
    }

    /// Final minor 4: a runner stuck past the grace (a push that never returns) is aborted,
    /// so it cannot finish its batch after `stop` returned.
    #[tokio::test(start_paused = true)]
    async fn a_stuck_runner_is_aborted_after_the_grace() {
        struct Flag(Arc<std::sync::atomic::AtomicBool>);
        impl Drop for Flag {
            fn drop(&mut self) {
                self.0.store(true, Ordering::SeqCst);
            }
        }
        let dropped = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let finished = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let cancel = CancellationToken::new();
        let (flag, done) = (Flag(dropped.clone()), finished.clone());
        // Ignores its cancel token, like a runner blocked in `sink.push`.
        let task = tokio::spawn(async move {
            let _flag = flag;
            tokio::time::sleep(Duration::from_secs(3600)).await;
            done.store(true, Ordering::SeqCst);
        });
        let started = tokio::time::Instant::now();
        Runner { cancel, task }.stop().await;
        assert_eq!(started.elapsed(), RUNNER_STOP_WAIT);
        assert!(dropped.load(Ordering::SeqCst), "the task was not aborted");
        tokio::time::sleep(Duration::from_secs(7200)).await;
        assert!(!finished.load(Ordering::SeqCst));
    }

    #[test]
    fn references_are_normalised_per_channel() {
        assert_eq!(
            normalize_ref(ChannelKind::Telegram, " 7 ").as_deref(),
            Some("7")
        );
        assert_eq!(normalize_ref(ChannelKind::Telegram, "+7"), Some("7".into()));
        assert_eq!(normalize_ref(ChannelKind::Telegram, "abc"), None);
        assert_eq!(
            normalize_ref(ChannelKind::Imessage, "+33 6 12 34 56 78").as_deref(),
            Some("+33612345678")
        );
        assert_eq!(normalize_ref(ChannelKind::Imessage, "0612"), None);
    }

    #[test]
    fn view_counters_come_from_the_persisted_stats() {
        let live = ChannelStatus {
            health: ChannelHealth::Connected,
            last_error: None,
            last_error_code: None,
            ignored_unknown: 1,
            unsupported: 1,
            last_message_ms: Some(5),
        };
        let stats = ChannelStats {
            ignored_unknown: 9,
            unsupported: 4,
            recent_unknown: Vec::new(),
            last_message_ms: Some(7),
        };
        let failed = || Some(("e".to_string(), status_codes::REPLY_FAILED));
        let st = merged_status(Some(live.clone()), true, &stats, failed());
        assert_eq!(st.health, ChannelHealth::Connected);
        assert_eq!((st.ignored_unknown, st.unsupported), (9, 4));
        assert_eq!(st.last_message_ms, Some(7));
        assert_eq!(st.last_error.as_deref(), Some("e"));
        assert_eq!(st.last_error_code.as_deref(), Some("reply_failed"));
        let off = merged_status(Some(live), false, &stats, failed());
        assert_eq!(off.health, ChannelHealth::Disabled);
        assert_eq!((off.last_error, off.last_error_code), (None, None));
    }
}
