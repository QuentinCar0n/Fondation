//! JSON files of `~/.fondation/bots/<id>/proactive/` (0600, folder 0700) and the proactive
//! log. Every read-modify-write holds [`LOCK`]: the daemon is the only writer.

use std::path::{Path, PathBuf};

use parking_lot::Mutex;
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};

use super::Delivery;
use crate::paths::BotPaths;

/// Serialises the read-modify-write of the proactive files of every bot.
pub static LOCK: Mutex<()> = Mutex::new(());

/// Log entries are kept this long, and at most [`LOG_MAX`] of them.
pub const LOG_KEEP_MS: i64 = 7 * 24 * 3600 * 1000;
pub const LOG_MAX: usize = 1000;

pub fn dir(paths: &BotPaths, bot_id: &str) -> PathBuf {
    paths.bot_dir(bot_id).join("proactive")
}

pub fn read<T: DeserializeOwned + Default>(path: &Path) -> T {
    match std::fs::read(path) {
        Ok(b) => serde_json::from_slice(&b).unwrap_or_else(|_| {
            tracing::warn!("bot_proactive_file_unreadable");
            T::default()
        }),
        Err(_) => T::default(),
    }
}

/// Writes `value` through a temporary file and a rename, private to the user.
pub fn write<T: Serialize>(path: &Path, value: &T) -> std::io::Result<()> {
    if let Some(parent) = path.parent() {
        let mut b = std::fs::DirBuilder::new();
        b.recursive(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::DirBuilderExt;
            b.mode(0o700);
        }
        b.create(parent)?;
    }
    let bytes = serde_json::to_vec_pretty(value).map_err(std::io::Error::other)?;
    let tmp = path.with_extension(format!("{}.tmp", uuid::Uuid::new_v4().simple()));
    let res = (|| {
        use std::io::Write;
        let mut opts = std::fs::OpenOptions::new();
        opts.write(true).create(true).truncate(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        let mut f = opts.open(&tmp)?;
        // Windows: owner-only ACL before any byte is written.
        #[cfg(windows)]
        fondation_platform::secret_file::restrict(&tmp)?;
        f.write_all(&bytes)?;
        f.sync_all()?;
        std::fs::rename(&tmp, path)
    })();
    if res.is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
    res
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LogKind {
    Heartbeat,
    Briefing,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LogOutcome {
    /// `NOTHING`: journaled only.
    Quiet,
    /// A proactive message for the user.
    Message,
    Failed,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LogEntry {
    pub id: String,
    pub kind: LogKind,
    /// `morning` or `evening` for a briefing.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub slot: Option<String>,
    pub inbox_id: String,
    pub at: i64,
    pub outcome: LogOutcome,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    #[serde(default)]
    pub delivered_via: Delivery,
}

fn log_path(paths: &BotPaths, bot_id: &str) -> PathBuf {
    dir(paths, bot_id).join("log.json")
}

pub fn read_log(paths: &BotPaths, bot_id: &str) -> Vec<LogEntry> {
    read(&log_path(paths, bot_id))
}

pub fn append_log(paths: &BotPaths, bot_id: &str, entry: LogEntry) {
    let _g = LOCK.lock();
    let path = log_path(paths, bot_id);
    let mut log: Vec<LogEntry> = read(&path);
    let horizon = entry.at - LOG_KEEP_MS;
    log.retain(|e| e.at >= horizon);
    log.push(entry);
    if log.len() > LOG_MAX {
        let drop = log.len() - LOG_MAX;
        log.drain(..drop);
    }
    if let Err(e) = write(&path, &log) {
        tracing::warn!(bot_id, error = %e, "bot_proactive_log_write_failed");
    }
}
