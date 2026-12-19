//! SQLite persistence of bots and the global bot settings.

use crate::BotTables;
use crate::error::{BotsError, BotsResult};
use crate::model::*;
use crate::paths::valid_bot_id;
use fondation_store::FondationStore;
use rusqlite::{OptionalExtension, Row, params};
use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::{Value, json};
use std::sync::Arc;

pub const KV_STOPPED: &str = "bots.stopped";
pub const KV_NEVER_CAPTURE: &str = "bots.never_capture";
pub const KV_STOP_HOTKEY: &str = "bots.stop_hotkey";
pub const KV_JOURNAL_RETENTION_DAYS: &str = "bots.journal_retention_days";
/// KV keys only the supervisor writes (through this store): `/api/kv` refuses `PUT` and
/// `DELETE` on them. The settings keys above stay writable by the apps. Add a future
/// supervisor-owned key here.
pub const SUPERVISOR_KV_KEYS: &[&str] = &[KV_STOPPED];
pub const DEFAULT_NEVER_CAPTURE: [&str; 5] = [
    "com.1password.1password",
    "com.agilebits.onepassword7",
    "com.bitwarden.desktop",
    "com.apple.keychainaccess",
    "com.apple.Passwords",
];
pub const DEFAULT_STOP_HOTKEY: &str = "ctrl+option+cmd+.";

const COLUMNS: &str = "id, name, avatar, persona, engine_json, mode, workspace_json, \
    policy_json, limits_json, home_thread_id, status, status_reason, created_at, updated_at";

/// Raw row, converted to `Bot` outside the SQLite closure so JSON errors stay typed.
struct BotRow {
    id: String,
    name: String,
    avatar: String,
    persona: String,
    engine: String,
    mode: String,
    workspace: String,
    policy: String,
    limits: String,
    home_thread_id: String,
    status: String,
    status_reason: Option<String>,
    created_at: i64,
    updated_at: i64,
}

impl BotRow {
    fn read(r: &Row<'_>) -> rusqlite::Result<Self> {
        Ok(Self {
            id: r.get(0)?,
            name: r.get(1)?,
            avatar: r.get(2)?,
            persona: r.get(3)?,
            engine: r.get(4)?,
            mode: r.get(5)?,
            workspace: r.get(6)?,
            policy: r.get(7)?,
            limits: r.get(8)?,
            home_thread_id: r.get(9)?,
            status: r.get(10)?,
            status_reason: r.get(11)?,
            created_at: r.get(12)?,
            updated_at: r.get(13)?,
        })
    }

    fn into_bot(self) -> BotsResult<Bot> {
        Ok(Bot {
            id: self.id,
            name: self.name,
            avatar: self.avatar,
            persona: self.persona,
            engine: serde_json::from_str(&self.engine)?,
            mode: from_snake(&self.mode)?,
            workspace: serde_json::from_str(&self.workspace)?,
            policy: serde_json::from_str(&self.policy)?,
            limits: serde_json::from_str(&self.limits)?,
            home_thread_id: self.home_thread_id,
            status: from_snake(&self.status)?,
            status_reason: self.status_reason,
            created_at: self.created_at,
            updated_at: self.updated_at,
        })
    }
}

pub(crate) fn to_snake<T: Serialize>(v: &T) -> BotsResult<String> {
    match serde_json::to_value(v)? {
        Value::String(s) => Ok(s),
        other => Err(BotsError::Invalid(format!("not a string enum: {other}"))),
    }
}

pub(crate) fn from_snake<T: DeserializeOwned>(s: &str) -> BotsResult<T> {
    Ok(serde_json::from_value(Value::String(s.to_string()))?)
}

/// Persistence of bots (SQLite tables in `fondation-store`) and global bot settings (KV).
#[derive(Clone)]
pub struct BotStore {
    store: Arc<FondationStore>,
}

impl BotStore {
    /// Brings the bots tables to this build's schema (`store_tables::migrate`). The core
    /// created them in its migration 1, so a failure is logged and the tables stay usable.
    pub fn new(store: Arc<FondationStore>) -> Self {
        if let Err(e) = crate::store_tables::migrate(&store) {
            tracing::error!(error = %e, "bots_tables_migrate_failed");
        }
        Self { store }
    }

    pub fn fondation(&self) -> &Arc<FondationStore> {
        &self.store
    }

    pub fn create_bot(&self, bot: &Bot) -> BotsResult<()> {
        if !valid_bot_id(&bot.id) {
            return Err(BotsError::Invalid(format!("bot id: {}", bot.id)));
        }
        let engine = serde_json::to_string(&bot.engine)?;
        let workspace = serde_json::to_string(&bot.workspace)?;
        let policy = serde_json::to_string(&bot.policy)?;
        let limits = serde_json::to_string(&bot.limits)?;
        let mode = to_snake(&bot.mode)?;
        let status = to_snake(&bot.status)?;
        self.store.with_bot_tables(|tx| {
            tx.execute(
                &format!("INSERT INTO bots({COLUMNS}) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14)"),
                params![
                    bot.id,
                    bot.name,
                    bot.avatar,
                    bot.persona,
                    engine,
                    mode,
                    workspace,
                    policy,
                    limits,
                    bot.home_thread_id,
                    status,
                    bot.status_reason,
                    bot.created_at,
                    bot.updated_at
                ],
            )?;
            Ok(())
        })?;
        Ok(())
    }

    pub fn get_bot(&self, id: &str) -> BotsResult<Option<Bot>> {
        let row = self.store.with_bot_tables(|tx| {
            tx.query_row(
                &format!("SELECT {COLUMNS} FROM bots WHERE id = ?1"),
                params![id],
                BotRow::read,
            )
            .optional()
        })?;
        row.map(BotRow::into_bot).transpose()
    }

    pub fn list_bots(&self) -> BotsResult<Vec<Bot>> {
        let rows = self.store.with_bot_tables(|tx| {
            let mut st = tx.prepare(&format!(
                "SELECT {COLUMNS} FROM bots ORDER BY created_at ASC, id ASC"
            ))?;
            st.query_map([], BotRow::read)?
                .collect::<Result<Vec<_>, _>>()
        })?;
        rows.into_iter().map(BotRow::into_bot).collect()
    }

    /// Rewrites every mutable column of an existing bot (`created_at` is kept).
    pub fn update_bot(&self, bot: &Bot) -> BotsResult<()> {
        let engine = serde_json::to_string(&bot.engine)?;
        let workspace = serde_json::to_string(&bot.workspace)?;
        let policy = serde_json::to_string(&bot.policy)?;
        let limits = serde_json::to_string(&bot.limits)?;
        let mode = to_snake(&bot.mode)?;
        let status = to_snake(&bot.status)?;
        let n = self.store.with_bot_tables(|tx| {
            tx.execute(
                "UPDATE bots SET name=?2, avatar=?3, persona=?4, engine_json=?5, mode=?6, \
                 workspace_json=?7, policy_json=?8, limits_json=?9, home_thread_id=?10, \
                 status=?11, status_reason=?12, updated_at=?13 WHERE id=?1",
                params![
                    bot.id,
                    bot.name,
                    bot.avatar,
                    bot.persona,
                    engine,
                    mode,
                    workspace,
                    policy,
                    limits,
                    bot.home_thread_id,
                    status,
                    bot.status_reason,
                    bot.updated_at
                ],
            )
        })?;
        if n == 0 {
            return Err(BotsError::NotFound(bot.id.clone()));
        }
        Ok(())
    }

    pub fn set_status(
        &self,
        id: &str,
        status: BotStatus,
        reason: Option<&str>,
        now_ms: i64,
    ) -> BotsResult<Bot> {
        let status_s = to_snake(&status)?;
        let n = self.store.with_bot_tables(|tx| {
            tx.execute(
                "UPDATE bots SET status=?2, status_reason=?3, updated_at=?4 WHERE id=?1",
                params![id, status_s, reason, now_ms],
            )
        })?;
        if n == 0 {
            return Err(BotsError::NotFound(id.to_string()));
        }
        self.get_bot(id)?
            .ok_or_else(|| BotsError::NotFound(id.to_string()))
    }

    /// Deletes the bot with its inbox and journal rows, atomically. The chain links of its
    /// inbox entries go too, then every chain left with no entry and no root entry.
    pub fn delete_bot(&self, id: &str) -> BotsResult<()> {
        let n = self.store.with_bot_tables(|tx| {
            tx.execute(
                "DELETE FROM bot_chain_entries WHERE inbox_id IN \
                 (SELECT id FROM bot_inbox WHERE bot_id = ?1)",
                params![id],
            )?;
            tx.execute("DELETE FROM bot_inbox WHERE bot_id = ?1", params![id])?;
            tx.execute("DELETE FROM bot_journal WHERE bot_id = ?1", params![id])?;
            let n = tx.execute("DELETE FROM bots WHERE id = ?1", params![id])?;
            tx.execute(
                "DELETE FROM bot_chains WHERE \
                 NOT EXISTS (SELECT 1 FROM bot_chain_entries e WHERE e.chain_id = bot_chains.id) \
                 AND NOT EXISTS (SELECT 1 FROM bot_inbox i WHERE i.id = bot_chains.root_inbox_id)",
                [],
            )?;
            Ok(n)
        })?;
        if n == 0 {
            return Err(BotsError::NotFound(id.to_string()));
        }
        Ok(())
    }

    pub fn bot_by_home_thread(&self, thread_id: &str) -> BotsResult<Option<Bot>> {
        let row = self.store.with_bot_tables(|tx| {
            tx.query_row(
                &format!("SELECT {COLUMNS} FROM bots WHERE home_thread_id = ?1 ORDER BY created_at ASC LIMIT 1"),
                params![thread_id],
                BotRow::read,
            )
            .optional()
        })?;
        row.map(BotRow::into_bot).transpose()
    }

    fn kv(&self, key: &str) -> Option<Value> {
        match self.store.get_kv(key) {
            Ok(v) => v,
            Err(_) => {
                tracing::warn!(key, "bot_setting_read_failed");
                None
            }
        }
    }

    /// The global stop (`bots.stopped`). A key never written reads as not stopped; a failed
    /// read reads as stopped: a daemon that cannot tell must not start bots on its own.
    pub fn stopped(&self) -> bool {
        match self.store.get_kv(KV_STOPPED) {
            Ok(v) => v.and_then(|v| v.as_bool()).unwrap_or(false),
            Err(_) => {
                tracing::warn!(key = KV_STOPPED, "bot_setting_read_failed");
                true
            }
        }
    }

    pub fn set_stopped(&self, stopped: bool, now: i64) -> BotsResult<()> {
        self.store.put_kv(KV_STOPPED, &json!(stopped), now)?;
        Ok(())
    }

    pub fn never_capture(&self) -> Vec<String> {
        self.kv(KV_NEVER_CAPTURE)
            .and_then(|v| serde_json::from_value(v).ok())
            .unwrap_or_else(|| {
                DEFAULT_NEVER_CAPTURE
                    .iter()
                    .map(|s| s.to_string())
                    .collect()
            })
    }

    pub fn stop_hotkey(&self) -> String {
        self.kv(KV_STOP_HOTKEY)
            .and_then(|v| v.as_str().map(str::to_string))
            .unwrap_or_else(|| DEFAULT_STOP_HOTKEY.to_string())
    }

    pub fn journal_retention_days(&self) -> u32 {
        self.kv(KV_JOURNAL_RETENTION_DAYS)
            .and_then(|v| v.as_u64())
            .map(|d| d as u32)
            .unwrap_or(DEFAULT_JOURNAL_RETENTION_DAYS)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn open() -> (tempfile::TempDir, BotStore) {
        let dir = tempfile::tempdir().unwrap();
        let s = Arc::new(FondationStore::open(dir.path()).unwrap());
        (dir, BotStore::new(s))
    }

    /// Never written: not stopped. Unreadable: stopped (a daemon that cannot tell does not
    /// start bots on its own).
    #[test]
    fn stopped_fails_closed_on_a_read_error() {
        let (_d, s) = open();
        assert!(!s.stopped());
        s.set_stopped(false, 1).unwrap();
        assert!(!s.stopped());
        s.fondation()
            .with_bot_tables(|tx| {
                tx.execute(
                    "UPDATE kv_settings SET json = 'not json' WHERE key = ?1",
                    params![format!("kv:{KV_STOPPED}")],
                )
            })
            .unwrap();
        assert!(s.fondation().get_kv(KV_STOPPED).is_err());
        assert!(s.stopped());
    }

    fn bot(id: &str, thread: &str, created_at: i64) -> Bot {
        Bot {
            id: id.into(),
            name: "Scout".into(),
            avatar: "S".into(),
            persona: "p".into(),
            engine: BotEngine::Native {
                vendor: NativeVendor::Xai,
                model: "grok".into(),
                secret_id: "sec".into(),
            },
            mode: BotMode::FullAccess,
            workspace: BotWorkspace::Vm {
                vm_id: "vm1".into(),
            },
            policy: BotPolicy {
                allowed_apps: vec!["com.apple.Notes".into()],
                allowed_folders: vec!["/tmp".into()],
                approval_timeout_secs: 60,
                auto_resume: false,
            },
            limits: BotLimits {
                max_turn_secs: 10,
                max_actions_per_turn: 3,
                max_cost_usd_per_day: 1.5,
            },
            home_thread_id: thread.into(),
            status: BotStatus::Idle,
            status_reason: None,
            created_at,
            updated_at: created_at,
        }
    }

    #[test]
    fn bot_round_trips_through_sqlite() {
        let (_d, s) = open();
        let b = bot("bot_a", "t1", 10);
        s.create_bot(&b).unwrap();
        assert_eq!(s.get_bot("bot_a").unwrap(), Some(b));
        assert_eq!(s.get_bot("nope").unwrap(), None);
    }

    #[test]
    fn list_orders_by_creation() {
        let (_d, s) = open();
        s.create_bot(&bot("bot_b", "t2", 20)).unwrap();
        s.create_bot(&bot("bot_a", "t1", 10)).unwrap();
        let ids: Vec<_> = s.list_bots().unwrap().into_iter().map(|b| b.id).collect();
        assert_eq!(ids, ["bot_a", "bot_b"]);
    }

    #[test]
    fn lookup_by_home_thread() {
        let (_d, s) = open();
        s.create_bot(&bot("bot_a", "t1", 10)).unwrap();
        assert_eq!(s.bot_by_home_thread("t1").unwrap().unwrap().id, "bot_a");
        assert!(s.bot_by_home_thread("t9").unwrap().is_none());
    }

    #[test]
    fn update_and_set_status() {
        let (_d, s) = open();
        let mut b = bot("bot_a", "t1", 10);
        s.create_bot(&b).unwrap();
        b.name = "Renamed".into();
        s.update_bot(&b).unwrap();
        assert_eq!(s.get_bot("bot_a").unwrap().unwrap().name, "Renamed");
        let u = s
            .set_status("bot_a", BotStatus::Blocked, Some("why"), 99)
            .unwrap();
        assert_eq!(u.status, BotStatus::Blocked);
        assert_eq!(u.status_reason.as_deref(), Some("why"));
        assert_eq!(u.updated_at, 99);
        assert!(matches!(
            s.set_status("zz", BotStatus::Idle, None, 1),
            Err(BotsError::NotFound(_))
        ));
        assert!(matches!(
            s.update_bot(&bot("zz", "t", 1)),
            Err(BotsError::NotFound(_))
        ));
    }

    #[test]
    fn delete_removes_chain_links_and_orphan_chains() {
        let (_d, s) = open();
        s.create_bot(&bot("bot_a", "t1", 10)).unwrap();
        s.create_bot(&bot("bot_b", "t2", 20)).unwrap();
        s.fondation()
            .with_bot_tables(|tx| {
                for (id, bot, source) in [
                    ("ia", "bot_a", "app"),
                    ("ib", "bot_b", "bot"),
                    ("ia2", "bot_a", "bot"),
                    ("ib2", "bot_b", "app"),
                ] {
                    tx.execute(
                        "INSERT INTO bot_inbox(id,bot_id,source,body,state,created_at) VALUES(?1,?2,?3,'b','done',1)",
                        params![id, bot, source],
                    )?;
                }
                // c1: rooted at A's entry, one entry in B's inbox (kept: B's entry links it).
                // c2: rooted at B's entry, one entry in A's inbox (kept: its root stays).
                // c3: rooted at another A entry, with no entry (an orphan once A goes).
                tx.execute_batch(
                    "INSERT INTO bot_chains(id,root_inbox_id,created_at,updated_at) VALUES('c1','ia',1,1),('c2','ib2',1,1),('c3','ia2',1,1);
                     INSERT INTO bot_chain_entries(inbox_id,chain_id,hop) VALUES('ib','c1',1),('ia2','c2',1);",
                )?;
                Ok(())
            })
            .unwrap();
        s.delete_bot("bot_a").unwrap();
        let ids = |sql: &str| -> Vec<String> {
            s.fondation()
                .with_bot_tables(|tx| {
                    let mut st = tx.prepare(sql)?;
                    st.query_map([], |r| r.get(0))?.collect()
                })
                .unwrap()
        };
        assert_eq!(ids("SELECT inbox_id FROM bot_chain_entries"), ["ib"]);
        assert_eq!(ids("SELECT id FROM bot_chains ORDER BY id"), ["c1", "c2"]);
    }

    #[test]
    fn delete_removes_inbox_and_journal() {
        let (_d, s) = open();
        s.create_bot(&bot("bot_a", "t1", 10)).unwrap();
        s.fondation()
            .with_bot_tables(|tx| {
                tx.execute(
                    "INSERT INTO bot_inbox(id,bot_id,source,body,state,created_at) VALUES('i1','bot_a','app','b','pending',1)",
                    [],
                )?;
                tx.execute(
                    "INSERT INTO bot_journal(id,bot_id,inbox_id,tool,target_json,decision,outcome,duration_ms,created_at) VALUES('j1','bot_a','i1','click','{}','auto','ok',1,1)",
                    [],
                )?;
                Ok(())
            })
            .unwrap();
        s.delete_bot("bot_a").unwrap();
        let n: i64 = s
            .fondation()
            .with_bot_tables(|tx| {
                tx.query_row(
                    "SELECT (SELECT COUNT(*) FROM bots)+(SELECT COUNT(*) FROM bot_inbox)+(SELECT COUNT(*) FROM bot_journal)",
                    [],
                    |r| r.get(0),
                )
            })
            .unwrap();
        assert_eq!(n, 0);
    }

    #[test]
    fn kv_defaults() {
        let (_d, s) = open();
        assert!(!s.stopped());
        let nc = s.never_capture();
        for id in DEFAULT_NEVER_CAPTURE {
            assert!(nc.iter().any(|x| x == id));
        }
        assert_eq!(s.stop_hotkey(), "ctrl+option+cmd+.");
        assert_eq!(s.journal_retention_days(), 14);
    }

    #[test]
    fn stopped_survives_reopen() {
        let dir = tempfile::tempdir().unwrap();
        {
            let s = BotStore::new(Arc::new(FondationStore::open(dir.path()).unwrap()));
            s.set_stopped(true, 5).unwrap();
        }
        let s = BotStore::new(Arc::new(FondationStore::open(dir.path()).unwrap()));
        assert!(s.stopped());
    }
}
