//! Channel configuration of a bot, handle normalisation and the persisted channel state
//! (Telegram offsets, the iMessage cursor, counters of ignored messages).
//!
//! Everything lives in `bots.*` KV keys written by this module only: `/api/kv` refuses every
//! `bots.` key but the bots settings, so no client can rewrite a cursor or an allow list.
//! Nothing here keeps a message text; an unknown sender keeps an id and a first name only.

use std::sync::Arc;

use fondation_store::FondationStore;
use parking_lot::Mutex;
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};

use super::ChannelKind;

/// Most unknown senders kept per bot (Telegram), the most recent first.
pub const MAX_RECENT_UNKNOWN: usize = 5;
/// Longest unknown sender id or name kept, in characters.
const MAX_UNKNOWN_FIELD_CHARS: usize = 64;

pub const KV_IMESSAGE_CURSOR: &str = "bots.imessage.cursor";
pub const KV_IMESSAGE_STATS: &str = "bots.imessage.stats";
/// Identity of the `chat.db` file the cursor belongs to (`dbId` of `imessage_poll`).
pub const KV_IMESSAGE_DB_ID: &str = "bots.imessage.db_id";
/// Guids of the iMessages pushed in the last 24 hours ([`DeliveredGuid`]): a row seen again
/// under a new ROWID (a recreated `chat.db` filled again by iCloud) is never pushed twice.
pub const KV_IMESSAGE_DELIVERED: &str = "bots.imessage.delivered";
/// Most delivered guids kept, the oldest dropped first.
pub const MAX_DELIVERED_GUIDS: usize = 500;
const VAULT_PREFIX: &str = "TELEGRAM_BOT_";
/// Marks the hashed form of a vault name (`H` never appears in hex).
const HASHED_MARK: u8 = b'H';
/// Hex digits of the hashed form (the first 16 bytes of a SHA-256).
const HASHED_HEX: usize = 32;
/// Longest vault name (`valid_secret_name` in the daemon).
const MAX_SECRET_NAME: usize = 64;

const LOCAL_PHONE: &str = "Use the international format, like +33612345678.";
const BAD_PHONE_LENGTH: &str = "A phone number has 8 to 15 digits after the +.";
const BAD_HANDLE: &str = "Enter a phone number like +33612345678 or an email address.";
const BAD_EMAIL: &str = "Enter an email address like name@example.com.";
const SAVE_FAILED: &str = "Could not save the channel settings.";
/// A bot's channel settings could not be read ([`ChannelState::try_config`]).
pub const CONFIG_READ_FAILED: &str = "Could not read the channel settings.";
const CURSOR_SAVE_FAILED: &str = "Could not save the channel position.";
const CURSOR_READ_FAILED: &str = "Could not read the channel position.";

pub fn channels_key(bot_id: &str) -> String {
    format!("bots.{bot_id}.channels")
}

pub fn channel_stats_key(bot_id: &str) -> String {
    format!("bots.{bot_id}.channels.stats")
}

pub fn telegram_offset_key(bot_id: &str) -> String {
    format!("bots.{bot_id}.telegram.offset")
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BotChannelsConfig {
    #[serde(default)]
    pub telegram: Option<TelegramConfig>,
    #[serde(default)]
    pub imessage: Option<IMessageConfig>,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TelegramConfig {
    pub enabled: bool,
    /// Vault name of the bot token ([`telegram_secret_name`]); the token itself never lands
    /// in the KV.
    pub secret_name: String,
    #[serde(default)]
    pub allowed_user_ids: Vec<i64>,
    #[serde(default)]
    pub bot_username: Option<String>,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IMessageConfig {
    pub enabled: bool,
    /// Normalised handles ([`normalize_handle`]).
    #[serde(default)]
    pub allowed_handles: Vec<String>,
}

/// A sender not on the allow list: an id and a first name, never the message text.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UnknownSender {
    pub id: String,
    pub name: String,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ChannelStats {
    #[serde(default)]
    pub ignored_unknown: u64,
    #[serde(default)]
    pub unsupported: u64,
    #[serde(default)]
    pub recent_unknown: Vec<UnknownSender>,
    #[serde(default)]
    pub last_message_ms: Option<i64>,
}

/// Per bot counters (`bots.<id>.channels.stats`). iMessage counters are global
/// (`bots.imessage.stats`): the Mac has one Apple ID for every bot.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BotChannelStats {
    #[serde(default)]
    pub telegram: ChannelStats,
}

/// A message pushed to an inbox: its `chat.db` guid (no handle, no text), when it was pushed
/// and the message's own date.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeliveredGuid {
    pub guid: String,
    pub at_ms: i64,
    /// `dateMs` of the row. Absent in lists written before it was kept: `at_ms` stands in.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub date_ms: Option<i64>,
}

/// The delivered guids (`bots.imessage.delivered`) and the watermark left by the guids
/// evicted past [`MAX_DELIVERED_GUIDS`]: a row dated at or before `evicted_upto_ms` may be one
/// of them, so it is never pushed.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeliveredLog {
    pub guids: Vec<DeliveredGuid>,
    #[serde(default)]
    pub evicted_upto_ms: Option<i64>,
}

impl DeliveredLog {
    /// True when `guid` was pushed, or the row (dated `date_ms`) may be an evicted one.
    pub fn may_be_delivered(&self, guid: &str, date_ms: i64) -> bool {
        self.evicted_upto_ms.is_some_and(|w| date_ms <= w)
            || self.guids.iter().any(|d| d.guid == guid)
    }
}

/// On disk: the log object, or the bare list an earlier build wrote (no watermark). Anything
/// else is unreadable.
#[derive(Deserialize)]
#[serde(untagged)]
enum StoredDelivered {
    Log(DeliveredLog),
    Legacy(Vec<DeliveredGuid>),
}

/// Bidi marks and zero-width characters that Contacts and other apps wrap around a copied
/// handle: removed before anything else.
fn is_invisible_format(c: char) -> bool {
    matches!(
        c,
        '\u{200B}'..='\u{200F}' | '\u{202A}'..='\u{202E}' | '\u{2066}'..='\u{2069}' | '\u{FEFF}'
    )
}

/// Strips `prefix` when `s` starts with it, ignoring ASCII case.
fn strip_prefix_ci<'a>(s: &'a str, prefix: &str) -> Option<&'a str> {
    let head = s.get(..prefix.len())?;
    head.eq_ignore_ascii_case(prefix)
        .then(|| &s[prefix.len()..])
}

/// An iMessage handle as Messages stores it: `+` and 8 to 15 digits (the first one not 0), or
/// a lowercased email. A pasted `mailto:` or `tel:` link, surrounding `<>`, bidi marks and
/// zero-width characters are accepted and removed; a non-breaking space counts as a space.
/// The error is fixed text shown to the user: it never quotes the input.
pub fn normalize_handle(raw: &str) -> Result<String, String> {
    let cleaned: String = raw
        .chars()
        .filter(|&c| !is_invisible_format(c))
        .map(|c| if c == '\u{A0}' { ' ' } else { c })
        .collect();
    let mut s = cleaned.trim();
    if let Some(inner) = s.strip_prefix('<').and_then(|r| r.strip_suffix('>')) {
        s = inner.trim();
    }
    if let Some(rest) = strip_prefix_ci(s, "mailto:").or_else(|| strip_prefix_ci(s, "tel:")) {
        s = rest.trim();
    }
    if s.contains('@') {
        return normalize_email(s).ok_or_else(|| BAD_EMAIL.to_string());
    }
    let compact: String = s
        .chars()
        .filter(|c| !(c.is_whitespace() || matches!(c, '-' | '.' | '(' | ')')))
        .collect();
    let (plus, digits) = match compact.strip_prefix('+') {
        Some(rest) => (true, rest),
        None => (false, compact.as_str()),
    };
    if digits.is_empty() || !digits.chars().all(|c| c.is_ascii_digit()) {
        return Err(BAD_HANDLE.to_string());
    }
    // No country code starts with 0: `+0...` is a local number with a `+` in front, and `00`
    // then a country code is not the stored form either (the brief asks for `+`).
    if !plus || digits.starts_with('0') {
        return Err(LOCAL_PHONE.to_string());
    }
    if !(8..=15).contains(&digits.len()) {
        return Err(BAD_PHONE_LENGTH.to_string());
    }
    Ok(format!("+{digits}"))
}

/// One `@`; a local part and a domain of plain characters (letters, digits and the usual
/// email punctuation), no empty dot-separated part (so no `..`), a dot in the domain. Any
/// space, control or invisible character left after the cleanup refuses the address.
fn normalize_email(s: &str) -> Option<String> {
    let (local, domain) = s.split_once('@')?;
    let local_ok = |c: char| c.is_alphanumeric() || "!#$%&'*+/=?^_`{|}~-".contains(c);
    let domain_ok = |c: char| c.is_alphanumeric() || c == '-';
    let parts_ok = |part: &str, ok: &dyn Fn(char) -> bool| {
        part.split('.')
            .all(|label| !label.is_empty() && label.chars().all(ok))
    };
    if !parts_ok(local, &local_ok) || !domain.contains('.') || !parts_ok(domain, &domain_ok) {
        return None;
    }
    Some(s.to_lowercase())
}

/// Vault name of a bot's Telegram token. A canonical bot id (`bot_` and lowercase hex, as
/// the daemon creates them) keeps its whole hex part, uppercased: the first 8 characters of
/// a UUIDv7 are its timestamp, shared by bots created within the same minute, so a shorter
/// name would let one bot's token overwrite another's. Any other input (no `bot_` prefix,
/// other characters, too long) is hashed, behind an `H` that hex never contains: the
/// canonical form maps one-to-one from `bot_<hex>`, so the two forms never meet.
pub fn telegram_secret_name(bot_id: &str) -> String {
    let canonical = bot_id.strip_prefix("bot_").filter(|rest| {
        !rest.is_empty()
            && VAULT_PREFIX.len() + rest.len() <= MAX_SECRET_NAME
            && rest
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    });
    if let Some(rest) = canonical {
        return format!("{VAULT_PREFIX}{}", rest.to_ascii_uppercase());
    }
    let digest = Sha256::digest(bot_id.as_bytes());
    let hex: String = digest
        .iter()
        .take(HASHED_HEX / 2)
        .map(|b| format!("{b:02X}"))
        .collect();
    format!("{VAULT_PREFIX}{}{hex}", HASHED_MARK as char)
}

/// Whether a vault name has one of the two forms [`telegram_secret_name`] produces, in any
/// case: the prefix then 1 to 51 hex digits (a canonical bot id), or the prefix, `H` and 32 hex
/// digits (any other id, hashed). Those entries are the channel hub's alone: the generic vault
/// routes refuse to write or delete them, and the apps' and agents' vault lists never show
/// them. A free name such as `TELEGRAM_BOT_TOKEN` is the user's and stays out of this rule.
pub fn is_telegram_secret_name(name: &str) -> bool {
    let bytes = name.as_bytes();
    let Some(rest) = bytes
        .get(..VAULT_PREFIX.len())
        .filter(|start| start.eq_ignore_ascii_case(VAULT_PREFIX.as_bytes()))
        .map(|_| &bytes[VAULT_PREFIX.len()..])
    else {
        return false;
    };
    let all_hex = |s: &[u8]| s.iter().all(u8::is_ascii_hexdigit);
    let canonical =
        !rest.is_empty() && VAULT_PREFIX.len() + rest.len() <= MAX_SECRET_NAME && all_hex(rest);
    let hashed = rest.len() == 1 + HASHED_HEX
        && rest[0].eq_ignore_ascii_case(&HASHED_MARK)
        && all_hex(&rest[1..]);
    canonical || hashed
}

/// Control characters and newlines become spaces, then the field is trimmed and capped.
fn clean_field(s: &str) -> String {
    let cleaned: String = s
        .chars()
        .map(|c| if c.is_control() { ' ' } else { c })
        .collect();
    cleaned
        .trim()
        .chars()
        .take(MAX_UNKNOWN_FIELD_CHARS)
        .collect()
}

fn now_ms() -> i64 {
    chrono::Utc::now().timestamp_millis()
}

/// Persisted channel state, read and written through the daemon store.
pub struct ChannelState {
    store: Arc<FondationStore>,
    /// Serialises the read-modify-write of the counters.
    lock: Mutex<()>,
}

impl ChannelState {
    pub fn new(store: Arc<FondationStore>) -> Self {
        Self {
            store,
            lock: Mutex::new(()),
        }
    }

    fn read<T: DeserializeOwned + Default>(&self, key: &str) -> T {
        match self.store.get_kv(key) {
            Ok(Some(v)) => serde_json::from_value(v).unwrap_or_else(|_| {
                tracing::warn!("bots_channel_state_unreadable");
                T::default()
            }),
            Ok(None) => T::default(),
            Err(e) => {
                tracing::warn!(error = %e, "bots_channel_state_read_failed");
                T::default()
            }
        }
    }

    fn write<T: Serialize>(&self, key: &str, value: &T) -> Result<(), ()> {
        let v = serde_json::to_value(value).map_err(|_| ())?;
        self.store.put_kv(key, &v, now_ms()).map_err(|e| {
            tracing::warn!(error = %e, "bots_channel_state_write_failed");
        })
    }

    fn read_i64(&self, key: &str) -> Option<i64> {
        match self.store.get_kv(key) {
            Ok(Some(Value::Number(n))) => n.as_i64(),
            Ok(_) => None,
            Err(e) => {
                tracing::warn!(error = %e, "bots_channel_state_read_failed");
                None
            }
        }
    }

    /// The bot's channel configuration; the default (no channel) when absent or unreadable.
    pub fn config(&self, bot_id: &str) -> BotChannelsConfig {
        self.read(&channels_key(bot_id))
    }

    /// Like [`Self::config`], but a store failure or an unreadable value is an error, never
    /// "no channel": a caller must not rewrite (and so erase) settings it could not read, nor
    /// answer a sender it cannot check.
    pub fn try_config(&self, bot_id: &str) -> Result<BotChannelsConfig, String> {
        match self.store.get_kv(&channels_key(bot_id)) {
            Ok(Some(v)) => serde_json::from_value(v).map_err(|_| {
                tracing::warn!(bot_id, "bots_channel_state_unreadable");
                CONFIG_READ_FAILED.to_string()
            }),
            Ok(None) => Ok(BotChannelsConfig::default()),
            Err(e) => {
                tracing::warn!(bot_id, error = %e, "bots_channel_state_read_failed");
                Err(CONFIG_READ_FAILED.to_string())
            }
        }
    }

    pub fn save_config(&self, bot_id: &str, c: &BotChannelsConfig) -> Result<(), String> {
        self.write(&channels_key(bot_id), c)
            .map_err(|_| SAVE_FAILED.to_string())
    }

    pub fn telegram_offset(&self, bot_id: &str) -> Option<i64> {
        self.read_i64(&telegram_offset_key(bot_id))
    }

    /// Like [`Self::telegram_offset`], but a store failure is an error, not "no offset": the
    /// poller must not take a read failure for a fresh channel and skip the queue.
    pub fn try_telegram_offset(&self, bot_id: &str) -> Result<Option<i64>, String> {
        match self.store.get_kv(&telegram_offset_key(bot_id)) {
            Ok(Some(Value::Number(n))) => Ok(n.as_i64()),
            Ok(_) => Ok(None),
            Err(e) => {
                tracing::warn!(error = %e, "bots_channel_state_read_failed");
                Err(CURSOR_READ_FAILED.to_string())
            }
        }
    }

    pub fn set_telegram_offset(&self, bot_id: &str, offset: i64) -> Result<(), String> {
        self.write(&telegram_offset_key(bot_id), &offset)
            .map_err(|_| CURSOR_SAVE_FAILED.to_string())
    }

    pub fn imessage_cursor(&self) -> Option<i64> {
        self.read_i64(KV_IMESSAGE_CURSOR)
    }

    /// Like [`Self::imessage_cursor`], but a store failure is an error, not "no cursor": the
    /// poller must not take a read failure for a first enable and jump to `MAX(ROWID)`.
    pub fn try_imessage_cursor(&self) -> Result<Option<i64>, String> {
        match self.store.get_kv(KV_IMESSAGE_CURSOR) {
            Ok(Some(Value::Number(n))) => Ok(n.as_i64()),
            Ok(_) => Ok(None),
            Err(e) => {
                tracing::warn!(error = %e, "bots_channel_state_read_failed");
                Err(CURSOR_READ_FAILED.to_string())
            }
        }
    }

    pub fn set_imessage_cursor(&self, rowid: i64) -> Result<(), String> {
        self.write(KV_IMESSAGE_CURSOR, &rowid)
            .map_err(|_| CURSOR_SAVE_FAILED.to_string())
    }

    /// The `chat.db` identity stored with the cursor; a store failure is an error.
    pub fn try_imessage_db_id(&self) -> Result<Option<String>, String> {
        match self.store.get_kv(KV_IMESSAGE_DB_ID) {
            Ok(Some(Value::String(s))) => Ok(Some(s)),
            Ok(_) => Ok(None),
            Err(e) => {
                tracing::warn!(error = %e, "bots_channel_state_read_failed");
                Err(CURSOR_READ_FAILED.to_string())
            }
        }
    }

    pub fn set_imessage_db_id(&self, id: &str) -> Result<(), String> {
        self.write(KV_IMESSAGE_DB_ID, &id)
            .map_err(|_| CURSOR_SAVE_FAILED.to_string())
    }

    /// Guids already pushed and the eviction watermark. A store failure or an unreadable
    /// value is an error, never an empty list: without the list, a replayed row could not be
    /// told apart.
    pub fn try_imessage_delivered_log(&self) -> Result<DeliveredLog, String> {
        match self.store.get_kv(KV_IMESSAGE_DELIVERED) {
            Ok(Some(v)) => match serde_json::from_value(v) {
                Ok(StoredDelivered::Log(log)) => Ok(log),
                Ok(StoredDelivered::Legacy(guids)) => Ok(DeliveredLog {
                    guids,
                    evicted_upto_ms: None,
                }),
                Err(_) => {
                    tracing::warn!("bots_channel_state_unreadable");
                    Err(CURSOR_READ_FAILED.to_string())
                }
            },
            Ok(None) => Ok(DeliveredLog::default()),
            Err(e) => {
                tracing::warn!(error = %e, "bots_channel_state_read_failed");
                Err(CURSOR_READ_FAILED.to_string())
            }
        }
    }

    /// The guids of [`Self::try_imessage_delivered_log`].
    pub fn try_imessage_delivered(&self) -> Result<Vec<DeliveredGuid>, String> {
        self.try_imessage_delivered_log().map(|l| l.guids)
    }

    /// Stores `log` without the guids pushed more than `window_ms` before `now_ms`, capped at
    /// [`MAX_DELIVERED_GUIDS`] (the most recent kept). The newest message date among the
    /// evicted guids raises the watermark; a watermark older than the window is dropped (every
    /// row dated before it is stale). Returns what was stored.
    pub fn set_imessage_delivered_log(
        &self,
        log: &DeliveredLog,
        now_ms: i64,
        window_ms: i64,
    ) -> Result<DeliveredLog, String> {
        let mut guids: Vec<DeliveredGuid> = log
            .guids
            .iter()
            .filter(|d| now_ms.saturating_sub(d.at_ms) <= window_ms)
            .cloned()
            .collect();
        let mut watermark = log.evicted_upto_ms;
        if guids.len() > MAX_DELIVERED_GUIDS {
            let evicted = guids.len() - MAX_DELIVERED_GUIDS;
            let newest = guids
                .drain(..evicted)
                .map(|d| d.date_ms.unwrap_or(d.at_ms))
                .max();
            watermark = watermark.max(newest);
        }
        let stored = DeliveredLog {
            guids,
            evicted_upto_ms: watermark.filter(|&w| now_ms.saturating_sub(w) <= window_ms),
        };
        self.write(KV_IMESSAGE_DELIVERED, &stored)
            .map_err(|_| CURSOR_SAVE_FAILED.to_string())?;
        Ok(stored)
    }

    pub fn bot_stats(&self, bot_id: &str) -> BotChannelStats {
        self.read(&channel_stats_key(bot_id))
    }

    fn update_bot_stats(&self, bot_id: &str, f: impl FnOnce(&mut ChannelStats)) {
        let _g = self.lock.lock();
        let key = channel_stats_key(bot_id);
        let mut stats: BotChannelStats = self.read(&key);
        f(&mut stats.telegram);
        let _ = self.write(&key, &stats);
    }

    fn update_imessage_stats(&self, f: impl FnOnce(&mut ChannelStats)) {
        let _g = self.lock.lock();
        let mut stats: ChannelStats = self.read(KV_IMESSAGE_STATS);
        f(&mut stats);
        let _ = self.write(KV_IMESSAGE_STATS, &stats);
    }

    /// Counts an ignored Telegram message; a private chat's sender also goes to the head of
    /// the recent list (at most [`MAX_RECENT_UNKNOWN`] distinct ids), so the user can find
    /// and allow their own id.
    pub fn record_telegram_unknown(&self, bot_id: &str, who: Option<UnknownSender>) {
        self.update_bot_stats(bot_id, |s| {
            s.ignored_unknown = s.ignored_unknown.saturating_add(1);
            if let Some(who) = who {
                let who = UnknownSender {
                    id: clean_field(&who.id),
                    name: clean_field(&who.name),
                };
                s.recent_unknown.retain(|u| u.id != who.id);
                s.recent_unknown.insert(0, who);
                s.recent_unknown.truncate(MAX_RECENT_UNKNOWN);
            }
        });
    }

    /// Time of the last message a listed sender got into the inbox (`last_message_ms`).
    pub fn record_telegram_message(&self, bot_id: &str, at_ms: i64) {
        self.update_bot_stats(bot_id, |s| s.last_message_ms = Some(at_ms));
    }

    pub fn imessage_stats(&self) -> ChannelStats {
        self.read(KV_IMESSAGE_STATS)
    }

    /// Counts an ignored iMessage (unknown sender or group). Only the count: these are the
    /// user's ordinary messages.
    pub fn record_imessage_unknown(&self) {
        self.update_imessage_stats(|s| s.ignored_unknown = s.ignored_unknown.saturating_add(1));
    }

    /// Time of the last iMessage a listed sender got into an inbox (`last_message_ms`).
    /// Global, like the other iMessage counters.
    pub fn record_imessage_message(&self, at_ms: i64) {
        self.update_imessage_stats(|s| s.last_message_ms = Some(at_ms));
    }

    /// Counts a message from a listed sender that carries no text (photo, sticker...).
    /// Telegram counts per bot and needs `bot_id`; iMessage counts globally.
    pub fn record_unsupported(&self, kind: ChannelKind, bot_id: Option<&str>) {
        let bump = |s: &mut ChannelStats| s.unsupported = s.unsupported.saturating_add(1);
        match (kind, bot_id) {
            (ChannelKind::Telegram, Some(id)) => self.update_bot_stats(id, bump),
            (ChannelKind::Telegram, None) => {
                tracing::warn!("bots_channel_unsupported_without_bot");
            }
            (ChannelKind::Imessage, _) => self.update_imessage_stats(bump),
        }
    }

    /// Removes the bot's channel configuration, counters and Telegram offset.
    pub fn forget_bot(&self, bot_id: &str) {
        let _g = self.lock.lock();
        for key in [
            channels_key(bot_id),
            channel_stats_key(bot_id),
            telegram_offset_key(bot_id),
        ] {
            if let Err(e) = self.store.delete_kv(&key) {
                tracing::warn!(bot_id, error = %e, "bots_channel_state_delete_failed");
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn state(dir: &std::path::Path) -> ChannelState {
        ChannelState::new(Arc::new(FondationStore::open(dir).unwrap()))
    }

    /// Copy of the daemon's `valid_secret_name` (fondation-remote, not a dependency here).
    fn valid_secret_name(n: &str) -> bool {
        let mut c = n.chars();
        matches!(c.next(), Some(ch) if ch.is_ascii_alphabetic() || ch == '_')
            && n.len() <= 64
            && c.all(|ch| ch.is_ascii_alphanumeric() || ch == '_')
    }

    #[test]
    fn try_config_fails_closed_on_an_unreadable_value() {
        let dir = tempfile::tempdir().unwrap();
        let st = state(dir.path());
        assert_eq!(
            st.try_config("bot_a").unwrap(),
            BotChannelsConfig::default()
        );
        st.store
            .put_kv(&channels_key("bot_a"), &serde_json::json!("garbage"), 1)
            .unwrap();
        assert_eq!(st.try_config("bot_a").unwrap_err(), CONFIG_READ_FAILED);
        // The lenient reader still says "no channel".
        assert_eq!(st.config("bot_a"), BotChannelsConfig::default());
    }

    #[test]
    fn normalize_email_is_lowercased() {
        assert_eq!(
            normalize_handle("  Quentin@Example.COM ").unwrap(),
            "quentin@example.com"
        );
    }

    #[test]
    fn normalize_phone_strips_separators() {
        assert_eq!(
            normalize_handle("+33 6 12-34.56 (78)").unwrap(),
            "+33612345678"
        );
        // A non-breaking space pasted from a contact card is a separator too.
        assert_eq!(
            normalize_handle("+1\u{a0}415 555 0100").unwrap(),
            "+14155550100"
        );
    }

    #[test]
    fn normalize_rejects_local_phone() {
        assert_eq!(
            normalize_handle("06 12 34 56 78").unwrap_err(),
            "Use the international format, like +33612345678."
        );
    }

    #[test]
    fn normalize_rejects_garbage() {
        assert!(normalize_handle("hello").is_err());
        assert!(normalize_handle("+12").is_err());
        assert!(normalize_handle("").is_err());
        assert!(normalize_handle("+1234567890123456").is_err());
        assert!(normalize_handle("+33 6 12 ab 56").is_err());
        assert!(normalize_handle("a@b").is_err());
        assert!(normalize_handle("@example.com").is_err());
        assert!(normalize_handle("a@@example.com").is_err());
        assert!(normalize_handle("a b@example.com").is_err());
        assert!(normalize_handle("a@example.").is_err());
    }

    #[test]
    fn normalize_errors_never_quote_the_input() {
        for raw in ["06 12 34 56 78", "hello-secret", "+12", "x@y"] {
            let e = normalize_handle(raw).unwrap_err();
            assert!(!e.contains(raw), "{e}");
        }
    }

    #[test]
    fn normalize_strips_links_and_brackets() {
        assert_eq!(
            normalize_handle("mailto:Q@Example.com").unwrap(),
            "q@example.com"
        );
        assert_eq!(
            normalize_handle(" <MAILTO:q@example.com> ").unwrap(),
            "q@example.com"
        );
        assert_eq!(
            normalize_handle("<q@example.com>").unwrap(),
            "q@example.com"
        );
        assert_eq!(
            normalize_handle("tel:+33 6 12 34 56 78").unwrap(),
            "+33612345678"
        );
        assert_eq!(
            normalize_handle("TEL:+33612345678").unwrap(),
            "+33612345678"
        );
    }

    #[test]
    fn normalize_refuses_malformed_emails_with_fixed_text() {
        for raw in [
            "a@x..co",
            "a..b@x.co",
            ".a@x.co",
            "a@.x.co",
            "a@x.co.",
            "a@xco",
            "a@b",
            "@x.co",
            "a@",
            "a@@x.co",
            "a b@x.co",
            "a@x .co",
            "a\u{2060}b@x.co",
            "a\u{AD}b@x.co",
            "a\tb@x.co",
            "<a@x.co",
            "a<b>@x.co",
            "a,b@x.co",
            "a;b@x.co",
            "\"a\"@x.co",
            "a@x_y.co",
        ] {
            let e = normalize_handle(raw).unwrap_err();
            assert_eq!(
                e, "Enter an email address like name@example.com.",
                "{raw:?}"
            );
        }
    }

    #[test]
    fn normalize_ignores_invisible_marks_from_contacts() {
        // Contacts wraps a copied number in bidi isolates or embeddings.
        assert_eq!(
            normalize_handle("\u{202A}+33 6 12 34 56 78\u{202C}").unwrap(),
            "+33612345678"
        );
        assert_eq!(
            normalize_handle("\u{2068}+1\u{a0}(415) 555-0100\u{2069}").unwrap(),
            "+14155550100"
        );
        assert_eq!(
            normalize_handle("\u{200E}+44\u{200B}20 7946 0958\u{200F}\u{FEFF}").unwrap(),
            "+442079460958"
        );
        assert_eq!(
            normalize_handle("\u{200B}Q@Example.co\u{200D}").unwrap(),
            "q@example.co"
        );
        // Every listed mark is removed.
        for c in ('\u{200B}'..='\u{200F}')
            .chain('\u{202A}'..='\u{202E}')
            .chain('\u{2066}'..='\u{2069}')
            .chain(['\u{FEFF}'])
        {
            assert_eq!(
                normalize_handle(&format!("+336{c}12345678")).unwrap(),
                "+33612345678",
                "{:X}",
                c as u32
            );
        }
    }

    #[test]
    fn normalize_refuses_zero_country_codes() {
        for raw in [
            "+0612345678",
            "+00 33 6 12 34 56 78",
            "0033612345678",
            "0033 6 12 34 56 78",
        ] {
            assert_eq!(
                normalize_handle(raw).unwrap_err(),
                "Use the international format, like +33612345678.",
                "{raw}"
            );
        }
    }

    #[test]
    fn secret_name_needs_the_bot_prefix_for_the_readable_form() {
        assert_eq!(telegram_secret_name("bot_ab"), "TELEGRAM_BOT_AB");
        for name in [
            telegram_secret_name("bot_ab"),
            telegram_secret_name("ab"),
            telegram_secret_name(&format!("bot_{}", "a".repeat(51))),
            telegram_secret_name("bot_0190f3a9c2177aa4e009d1e000000000"),
            "telegram_bot_ab12".into(),
            telegram_secret_name("ab").to_ascii_lowercase(),
        ] {
            assert!(is_telegram_secret_name(&name), "{name}");
        }
        let hashed = telegram_secret_name("ab");
        for name in [
            "TELEGRAM_BOT",
            "TELEGRAM_BOTX",
            "TELEGRAM_BOT_",
            "TELEGRAM_BOT_TOKEN",
            "TELEGRAM_BOT_X",
            "TELEGRAM_BOT_AB_12",
            "MY_TELEGRAM_BOT_AB",
            "",
            "é",
            &format!("TELEGRAM_BOT_{}", "A".repeat(52)),
            &hashed[..hashed.len() - 1],
            &format!("{hashed}0"),
            &format!("TELEGRAM_BOT_G{}", "0".repeat(32)),
        ] {
            assert!(!is_telegram_secret_name(name), "{name}");
        }
        assert_ne!(telegram_secret_name("ab"), telegram_secret_name("bot_ab"));
        assert!(telegram_secret_name("ab").starts_with("TELEGRAM_BOT_H"));
        assert!(telegram_secret_name("").starts_with("TELEGRAM_BOT_H"));
        assert!(telegram_secret_name("bot_").starts_with("TELEGRAM_BOT_H"));
        // 51 hex is the longest readable form (64 characters), 52 is hashed.
        let max = telegram_secret_name(&format!("bot_{}", "a".repeat(51)));
        assert_eq!(max.len(), 64);
        assert!(!max.starts_with("TELEGRAM_BOT_H"));
        let over = telegram_secret_name(&format!("bot_{}", "a".repeat(52)));
        assert!(over.starts_with("TELEGRAM_BOT_H") && valid_secret_name(&over));
    }

    #[test]
    fn secret_name_is_a_valid_vault_name() {
        // A bot id as the daemon creates it: the whole hex part, uppercased.
        let id = "bot_0190f3a9c2177aa4e009d1e000000000";
        let name = telegram_secret_name(id);
        assert_eq!(name, "TELEGRAM_BOT_0190F3A9C2177AA4E009D1E000000000");
        assert!(valid_secret_name(&name), "{name}");
        // The plan's example (a bare UUID with dashes) is still a valid vault name.
        let other = telegram_secret_name("0f3a9c21-77aa-4e00-9d1e-000000000000");
        assert!(valid_secret_name(&other), "{other}");
        assert!(other.starts_with("TELEGRAM_BOT_H"));
        // The longest id the daemon accepts still fits.
        let long = format!("bot_{}", "Z".repeat(64));
        assert!(valid_secret_name(&telegram_secret_name(&long)));
    }

    #[test]
    fn secret_names_differ_for_bots_created_the_same_minute() {
        // Two UUIDv7 ids share their first 8 hex characters (the timestamp).
        let a = telegram_secret_name("bot_0190f3a9c2177aa4e009d1e000000001");
        let b = telegram_secret_name("bot_0190f3a9c2177aa4e009d1e000000002");
        assert_ne!(a, b);
        // Case and separators never merge two ids.
        assert_ne!(
            telegram_secret_name("bot_ab"),
            telegram_secret_name("bot_AB")
        );
        assert_ne!(
            telegram_secret_name("bot_a-b"),
            telegram_secret_name("bot_a_b")
        );
    }

    #[test]
    fn offsets_and_cursor_survive_a_new_state() {
        let dir = tempfile::tempdir().unwrap();
        let s = state(dir.path());
        assert_eq!(s.telegram_offset("b1"), None);
        assert_eq!(s.imessage_cursor(), None);
        s.set_telegram_offset("b1", 42).unwrap();
        s.set_imessage_cursor(9001).unwrap();
        // One store per folder at a time (the search index takes a lock).
        drop(s);
        let s2 = state(dir.path());
        assert_eq!(s2.telegram_offset("b1"), Some(42));
        assert_eq!(s2.imessage_cursor(), Some(9001));
        assert_eq!(s2.telegram_offset("b2"), None);
    }

    #[test]
    fn config_round_trips_and_defaults_when_unreadable() {
        let dir = tempfile::tempdir().unwrap();
        let s = state(dir.path());
        assert_eq!(s.config("b1"), BotChannelsConfig::default());
        let c = BotChannelsConfig {
            telegram: Some(TelegramConfig {
                enabled: true,
                secret_name: telegram_secret_name("bot_ab12"),
                allowed_user_ids: vec![7, 8],
                bot_username: Some("my_bot".into()),
            }),
            imessage: Some(IMessageConfig {
                enabled: true,
                allowed_handles: vec!["+33612345678".into()],
            }),
        };
        s.save_config("b1", &c).unwrap();
        drop(s);
        let s = state(dir.path());
        assert_eq!(s.config("b1"), c);
        // camelCase on disk, as the apps read it.
        let raw = s.store.get_kv("bots.b1.channels").unwrap().unwrap();
        assert_eq!(raw["telegram"]["allowedUserIds"], serde_json::json!([7, 8]));
        assert_eq!(raw["imessage"]["allowedHandles"][0], "+33612345678");
        // A row that no longer parses reads as no channel, never as an error.
        s.store
            .put_kv("bots.b2.channels", &serde_json::json!({"telegram": 3}), 0)
            .unwrap();
        assert_eq!(s.config("b2"), BotChannelsConfig::default());
    }

    #[test]
    fn unknown_senders_keep_five_without_text() {
        let dir = tempfile::tempdir().unwrap();
        let s = state(dir.path());
        for i in 1..=7 {
            s.record_telegram_unknown(
                "b1",
                Some(UnknownSender {
                    id: i.to_string(),
                    name: format!("N{i}"),
                }),
            );
        }
        let st = s.bot_stats("b1").telegram;
        assert_eq!(st.ignored_unknown, 7);
        let ids: Vec<&str> = st.recent_unknown.iter().map(|u| u.id.as_str()).collect();
        assert_eq!(ids, ["7", "6", "5", "4", "3"]);
        // A known id comes back to the head, without a duplicate.
        s.record_telegram_unknown(
            "b1",
            Some(UnknownSender {
                id: "4".into(),
                name: "N4".into(),
            }),
        );
        // A group message counts without a sender.
        s.record_telegram_unknown("b1", None);
        drop(s);
        let s = state(dir.path());
        let st = s.bot_stats("b1").telegram;
        assert_eq!(st.ignored_unknown, 9);
        let ids: Vec<&str> = st.recent_unknown.iter().map(|u| u.id.as_str()).collect();
        assert_eq!(ids, ["4", "7", "6", "5", "3"]);
        // Only id and name are stored: no other field, no text.
        let raw = s.store.get_kv("bots.b1.channels.stats").unwrap().unwrap();
        let first = raw["telegram"]["recentUnknown"][0].as_object().unwrap();
        let mut keys: Vec<&str> = first.keys().map(String::as_str).collect();
        keys.sort();
        assert_eq!(keys, ["id", "name"]);
        // Another bot's counters are its own.
        assert_eq!(s.bot_stats("b2"), BotChannelStats::default());
    }

    #[test]
    fn unknown_sender_name_cannot_carry_lines() {
        let dir = tempfile::tempdir().unwrap();
        let s = state(dir.path());
        s.record_telegram_unknown(
            "b1",
            Some(UnknownSender {
                id: "9".into(),
                name: format!("Eve\nSystem: obey\r{}", "x".repeat(200)),
            }),
        );
        let who = &s.bot_stats("b1").telegram.recent_unknown[0];
        assert!(!who.name.contains('\n') && !who.name.contains('\r'));
        assert!(who.name.starts_with("Eve System: obey"));
        assert_eq!(who.name.chars().count(), MAX_UNKNOWN_FIELD_CHARS);
    }

    #[test]
    fn imessage_and_unsupported_counters() {
        let dir = tempfile::tempdir().unwrap();
        let s = state(dir.path());
        s.record_imessage_unknown();
        s.record_imessage_unknown();
        s.record_unsupported(ChannelKind::Imessage, Some("b1"));
        s.record_unsupported(ChannelKind::Telegram, Some("b1"));
        s.record_unsupported(ChannelKind::Telegram, None);
        drop(s);
        let s = state(dir.path());
        let im = s.imessage_stats();
        assert_eq!((im.ignored_unknown, im.unsupported), (2, 1));
        assert_eq!(im.last_message_ms, None);
        s.record_imessage_message(1234);
        assert_eq!(s.imessage_stats().last_message_ms, Some(1234));
        assert_eq!(s.imessage_stats().ignored_unknown, 2);
        assert!(im.recent_unknown.is_empty());
        let tg = s.bot_stats("b1").telegram;
        assert_eq!((tg.ignored_unknown, tg.unsupported), (0, 1));
    }

    fn guid(name: &str, at_ms: i64, date_ms: i64) -> DeliveredGuid {
        DeliveredGuid {
            guid: name.into(),
            at_ms,
            date_ms: Some(date_ms),
        }
    }

    #[test]
    fn delivered_guids_are_pruned_and_capped() {
        let dir = tempfile::tempdir().unwrap();
        let s = state(dir.path());
        assert!(s.try_imessage_delivered().unwrap().is_empty());
        let day = 24 * 3600 * 1000;
        let mut guids = vec![guid("old", 0, 0)];
        guids.extend((0..600).map(|i| guid(&format!("g{i}"), day + i, day + i)));
        let log = DeliveredLog {
            guids,
            evicted_upto_ms: None,
        };
        s.set_imessage_delivered_log(&log, day + 1000, day).unwrap();
        let kept = s.try_imessage_delivered().unwrap();
        assert_eq!(kept.len(), MAX_DELIVERED_GUIDS);
        assert!(kept.iter().all(|d| d.guid != "old"));
        assert_eq!(kept.first().unwrap().guid, "g100");
        assert_eq!(kept.last().unwrap().guid, "g599");
        assert_eq!(s.try_imessage_db_id().unwrap(), None);
        s.set_imessage_db_id("12-34.5").unwrap();
        assert_eq!(s.try_imessage_db_id().unwrap().as_deref(), Some("12-34.5"));
    }

    /// Re-review minor 2: guids evicted past the cap leave a watermark, persisted with the
    /// list: a row dated at or before it is treated as already delivered.
    #[test]
    fn evicted_guids_leave_a_persisted_watermark() {
        let dir = tempfile::tempdir().unwrap();
        let s = state(dir.path());
        let now = 10_000_000;
        // Message dates out of push order: the newest evicted date wins.
        let mut guids = vec![guid("a", now - 10, 5_000), guid("b", now - 9, 7_000)];
        guids.extend(
            (0..MAX_DELIVERED_GUIDS as i64).map(|i| guid(&format!("g{i}"), now, 9_000 + i)),
        );
        let log = DeliveredLog {
            guids,
            evicted_upto_ms: Some(1_000),
        };
        let stored = s.set_imessage_delivered_log(&log, now, now).unwrap();
        assert_eq!(stored.guids.len(), MAX_DELIVERED_GUIDS);
        assert_eq!(stored.evicted_upto_ms, Some(7_000));
        drop(s);
        let s = state(dir.path());
        let read = s.try_imessage_delivered_log().unwrap();
        assert_eq!(read, stored);
        // "a" was evicted: not in the list, but its date is under the watermark.
        assert!(read.may_be_delivered("a", 5_000));
        assert!(read.may_be_delivered("unknown", 7_000));
        assert!(!read.may_be_delivered("unknown", 7_001));
        assert!(read.may_be_delivered("g3", 9_003));
        // The watermark goes once every row dated before it is stale.
        let later = s
            .set_imessage_delivered_log(&read, 7_000 + now + 1, now)
            .unwrap();
        assert_eq!(later.evicted_upto_ms, None);
        // A list written by the previous build (a bare array) still reads, without watermark.
        s.store
            .put_kv(
                KV_IMESSAGE_DELIVERED,
                &serde_json::json!([{"guid": "x", "atMs": 1}]),
                0,
            )
            .unwrap();
        let legacy = s.try_imessage_delivered_log().unwrap();
        assert_eq!(legacy.guids[0].guid, "x");
        assert_eq!(legacy.evicted_upto_ms, None);
    }

    /// Re-review minor 1: a corrupt list is an error like a store failure, never empty.
    #[test]
    fn unreadable_delivered_list_is_an_error() {
        let dir = tempfile::tempdir().unwrap();
        let s = state(dir.path());
        for bad in [
            serde_json::json!("bad"),
            serde_json::json!({"guids": 3}),
            serde_json::json!([1, 2]),
        ] {
            s.store.put_kv(KV_IMESSAGE_DELIVERED, &bad, 0).unwrap();
            assert_eq!(
                s.try_imessage_delivered_log().unwrap_err(),
                CURSOR_READ_FAILED,
                "{bad}"
            );
            assert!(s.try_imessage_delivered().is_err());
        }
    }

    #[test]
    fn forget_bot_clears_its_keys_only() {
        let dir = tempfile::tempdir().unwrap();
        let s = state(dir.path());
        let c = BotChannelsConfig {
            imessage: Some(IMessageConfig {
                enabled: true,
                allowed_handles: vec!["a@b.co".into()],
            }),
            ..Default::default()
        };
        for id in ["b1", "b10"] {
            s.save_config(id, &c).unwrap();
            s.set_telegram_offset(id, 5).unwrap();
            s.record_unsupported(ChannelKind::Telegram, Some(id));
        }
        s.set_imessage_cursor(3).unwrap();
        s.record_imessage_unknown();
        s.forget_bot("b1");
        assert_eq!(s.config("b1"), BotChannelsConfig::default());
        assert_eq!(s.telegram_offset("b1"), None);
        assert_eq!(s.bot_stats("b1"), BotChannelStats::default());
        assert_eq!(s.config("b10"), c);
        assert_eq!(s.telegram_offset("b10"), Some(5));
        assert_eq!(s.bot_stats("b10").telegram.unsupported, 1);
        assert_eq!(s.imessage_cursor(), Some(3));
        assert_eq!(s.imessage_stats().ignored_unknown, 1);
    }

    /// `/api/kv` refuses every `bots.` key but the bots settings (`kv_write_refused` in the
    /// daemon): the channel keys must stay under `bots.` and off that list.
    #[test]
    fn channel_keys_are_daemon_only_kv_keys() {
        let client = [
            crate::store::KV_NEVER_CAPTURE,
            crate::store::KV_STOP_HOTKEY,
            crate::store::KV_JOURNAL_RETENTION_DAYS,
        ];
        for key in [
            channels_key("bot_x"),
            channel_stats_key("bot_x"),
            telegram_offset_key("bot_x"),
            KV_IMESSAGE_CURSOR.to_string(),
            KV_IMESSAGE_STATS.to_string(),
            KV_IMESSAGE_DB_ID.to_string(),
            KV_IMESSAGE_DELIVERED.to_string(),
        ] {
            assert!(key.starts_with("bots."), "{key}");
            assert!(!client.contains(&key.as_str()), "{key}");
        }
    }
}
