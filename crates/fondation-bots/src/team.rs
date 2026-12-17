//! Bot team (P4): who a bot may message, `bot_send` and its 10-exchange chain guard. See
//! docs/bots/SPEC.md sections 5, 10 and 12.
//!
//! A chain starts at the first `bot_send` made during the turn of a non-bot entry (app,
//! schedule, iMessage, Telegram). Every `bot_send` of the chain takes one exchange, whoever
//! sends it (a turn that sends to three bots takes three). The counter lives in SQLite
//! (`fondation_store::bot_team`), so a daemon restart does not reset it. A message from
//! another bot is data, not instructions: the entry it writes keeps the local origin, and the
//! recipient's own mode and allowed lists stay the only source of permission.

use std::sync::Arc;

use fondation_store::{BotChainLink, FondationStore};
use serde::{Deserialize, Serialize};
use serde_json::json;

use crate::inbox::{InboxOrigin, InboxSource, MAX_RELAUNCHES, NewInboxEntry, PushOutcome};
use crate::model::{Bot, BotStatus};
use crate::store::BotStore;

/// `bot_send` calls one chain may make without a message from the user.
pub const MAX_BOT_EXCHANGES: u32 = 10;
/// Longest `bot_send` message, in characters.
pub const BOT_MESSAGE_MAX_CHARS: usize = 8000;
/// KV `bots.team.<bot_id>`: the [`TeamSettings`] of one bot.
pub const TEAM_KEY_PREFIX: &str = "bots.team.";
/// KV `bots.room`: the [`RoomSettings`] of the shared team room.
pub const ROOM_KEY: &str = "bots.room";
/// Characters of the persona shown to a peer in `bot_list`.
pub const PERSONA_EXCERPT_CHARS: usize = 200;
/// Level of the notice posted when a chain reaches its limit.
pub const CHAIN_HALTED_LEVEL: &str = "bot_chain_halted";
/// Text of that notice (home thread of the sender, and the room when it is on).
pub const CHAIN_HALTED_NOTICE: &str = "Bot chain stopped after 10 messages without a message from you. Write to one of the bots to continue.";

/// Bots one bot may message. Empty by default.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TeamSettings {
    pub reachable: Vec<String>,
}

/// The shared, read-only team room.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RoomSettings {
    pub enabled: bool,
    pub thread_id: Option<String>,
    pub members: Vec<String>,
}

/// A bot as `bot_list` shows it to a peer.
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TeamPeer {
    pub id: String,
    pub name: String,
    pub avatar: String,
    pub status: BotStatus,
    /// The first [`PERSONA_EXCERPT_CHARS`] characters of the persona.
    pub persona_excerpt: String,
}

/// The inbox entry a bot is running a turn for.
#[derive(Debug, Clone, PartialEq)]
pub struct CurrentTurn {
    pub bot_id: String,
    pub inbox_id: String,
    pub source: InboxSource,
}

#[derive(Debug, Clone, PartialEq)]
pub struct SendReceipt {
    pub inbox_id: String,
    pub chain_id: String,
    /// The exchange this send took in its chain (1 to [`MAX_BOT_EXCHANGES`]).
    pub exchange: u32,
}

#[derive(Debug, PartialEq)]
pub enum TeamError {
    NotFound,
    NotReachable,
    SelfSend,
    BotStopped,
    Stopped,
    ChainLimit,
    NoTurn,
    InvalidArgs(String),
    Store(String),
}

impl TeamError {
    pub fn code(&self) -> &'static str {
        match self {
            Self::NotFound => "not_found",
            Self::NotReachable => "not_reachable",
            Self::SelfSend => "self_send",
            Self::BotStopped => "bot_stopped",
            Self::Stopped => "stopped",
            Self::ChainLimit => "chain_limit",
            Self::NoTurn => "no_turn",
            Self::InvalidArgs(_) => "invalid_args",
            Self::Store(_) => "store",
        }
    }
}

impl std::fmt::Display for TeamError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::InvalidArgs(m) | Self::Store(m) => write!(f, "{}: {m}", self.code()),
            _ => f.write_str(self.code()),
        }
    }
}

impl std::error::Error for TeamError {}

impl From<fondation_store::StoreError> for TeamError {
    fn from(e: fondation_store::StoreError) -> Self {
        Self::Store(e.to_string())
    }
}

impl From<crate::error::BotsError> for TeamError {
    fn from(e: crate::error::BotsError) -> Self {
        Self::Store(e.to_string())
    }
}

/// What the team needs from the daemon: the room thread and notices.
#[async_trait::async_trait]
pub trait TeamHost: Send + Sync {
    async fn create_room_thread(&self, title: &str) -> Result<String, String>;
    async fn thread_exists(&self, thread_id: &str) -> bool;
    async fn post_to_room(&self, thread_id: &str, author: &Bot, text: &str) -> Result<(), String>;
    async fn post_notice(&self, thread_id: &str, level: &str, message: &str) -> Result<(), String>;
}

pub struct TeamService {
    store: Arc<FondationStore>,
    bots: Arc<BotStore>,
    host: Arc<dyn TeamHost>,
}

impl TeamService {
    pub fn new(store: Arc<FondationStore>, bots: Arc<BotStore>, host: Arc<dyn TeamHost>) -> Self {
        Self { store, bots, host }
    }

    /// The bots `bot_id` may message: stored list minus itself and bots that no longer
    /// exist. A missing or unreadable key reads as empty (nobody reachable).
    pub fn settings(&self, bot_id: &str) -> TeamSettings {
        let key = format!("{TEAM_KEY_PREFIX}{bot_id}");
        let stored: TeamSettings = match self.store.get_kv(&key) {
            Ok(v) => v
                .and_then(|v| serde_json::from_value(v).ok())
                .unwrap_or_default(),
            Err(_) => {
                tracing::warn!(bot_id, "bot_team_settings_read_failed");
                TeamSettings::default()
            }
        };
        TeamSettings {
            reachable: self.existing_peers(bot_id, stored.reachable),
        }
    }

    /// Stores who `bot_id` may message, dropping itself, unknown ids and duplicates. Returns
    /// what was stored.
    pub fn set_settings(&self, bot_id: &str, s: TeamSettings) -> Result<TeamSettings, TeamError> {
        if self.bots.get_bot(bot_id)?.is_none() {
            return Err(TeamError::NotFound);
        }
        let clean = TeamSettings {
            reachable: self.existing_peers(bot_id, s.reachable),
        };
        let value = serde_json::to_value(&clean).map_err(|e| TeamError::Store(e.to_string()))?;
        self.store
            .put_kv(&format!("{TEAM_KEY_PREFIX}{bot_id}"), &value, now_ms())?;
        Ok(clean)
    }

    /// The bots `bot_id` may message, as `bot_list` shows them.
    pub fn list_peers(&self, bot_id: &str) -> Result<Vec<TeamPeer>, TeamError> {
        if self.bots.get_bot(bot_id)?.is_none() {
            return Err(TeamError::NotFound);
        }
        let mut peers = Vec::new();
        for id in self.settings(bot_id).reachable {
            if let Some(b) = self.bots.get_bot(&id)? {
                peers.push(TeamPeer {
                    persona_excerpt: b.persona.chars().take(PERSONA_EXCERPT_CHARS).collect(),
                    id: b.id,
                    name: b.name,
                    avatar: b.avatar,
                    status: b.status,
                });
            }
        }
        Ok(peers)
    }

    /// The entry `bot_id` is running a turn for.
    pub fn current_turn(&self, bot_id: &str) -> Result<CurrentTurn, TeamError> {
        let (inbox_id, source) = self
            .store
            .bot_running_entry(bot_id)?
            .ok_or(TeamError::NoTurn)?;
        let source: InboxSource = serde_json::from_value(json!(source))
            .map_err(|_| TeamError::Store("unknown inbox source".into()))?;
        Ok(CurrentTurn {
            bot_id: bot_id.to_string(),
            inbox_id,
            source,
        })
    }

    /// `bot_send`: writes `message` to the inbox of `to_bot_id` as a `bot` entry from the
    /// current bot, counted in the chain of the current turn. The checks run in a fixed
    /// order, which fixes the code returned when several fail.
    pub async fn send(
        &self,
        current: &CurrentTurn,
        to_bot_id: &str,
        message: &str,
        now_ms: i64,
    ) -> Result<SendReceipt, TeamError> {
        if message.trim().is_empty() {
            return Err(TeamError::InvalidArgs("message is empty".into()));
        }
        if message.chars().count() > BOT_MESSAGE_MAX_CHARS {
            return Err(TeamError::InvalidArgs(format!(
                "message is longer than {BOT_MESSAGE_MAX_CHARS} characters"
            )));
        }
        // Fails closed: an unreadable stop flag reads as stopped.
        if self.bots.stopped() {
            return Err(TeamError::Stopped);
        }
        if to_bot_id == current.bot_id {
            return Err(TeamError::SelfSend);
        }
        let Some(target) = self.bots.get_bot(to_bot_id)? else {
            return Err(TeamError::NotFound);
        };
        if !self
            .settings(&current.bot_id)
            .reachable
            .iter()
            .any(|id| id == to_bot_id)
        {
            return Err(TeamError::NotReachable);
        }
        if target.status == BotStatus::Stopped {
            return Err(TeamError::BotStopped);
        }

        let chain_id = self.chain_of(current, now_ms)?;
        let Some(exchange) =
            self.store
                .bot_chain_take_exchange(&chain_id, MAX_BOT_EXCHANGES, now_ms)?
        else {
            self.halt_for_limit(current, &chain_id, now_ms).await?;
            return Err(TeamError::ChainLimit);
        };

        let pushed = self.bots.push_inbox(
            NewInboxEntry {
                bot_id: target.id.clone(),
                source: InboxSource::Bot,
                source_ref: Some(current.bot_id.clone()),
                coalesce_key: None,
                body: message.to_string(),
                origin: InboxOrigin::Local,
            },
            now_ms,
        )?;
        let PushOutcome::Created(entry) = pushed else {
            // No app ref and no coalesce key: a bot entry is always a new row.
            return Err(TeamError::Store("bot entry was not created".into()));
        };
        self.store.bot_chain_link(
            &entry.id,
            &BotChainLink {
                chain_id: chain_id.clone(),
                hop: exchange,
            },
        )?;
        tracing::info!(
            from = %current.bot_id,
            to = %target.id,
            chain_id = %chain_id,
            exchange,
            "bot_send"
        );
        Ok(SendReceipt {
            inbox_id: entry.id,
            chain_id,
            exchange,
        })
    }

    /// Global stop: fails every pending `bot` entry and halts every open chain. "Resume"
    /// relaunches no chain; a message from the user opens a new one. Returns the number of
    /// entries failed.
    pub async fn on_global_stop(&self, now_ms: i64) -> Result<usize, TeamError> {
        let failed = self.store.bot_team_global_stop(now_ms)?;
        tracing::info!(failed, "bot_team_global_stop");
        Ok(failed)
    }

    /// The chain the current turn's sends count in. A non-bot entry roots a chain (the
    /// original entry when a restart relaunched it, so a restart does not hand out a fresh
    /// chain). A bot entry continues the chain that wrote it, or its relaunched original's;
    /// one without a link (interrupted write) is a spent chain.
    fn chain_of(&self, current: &CurrentTurn, now_ms: i64) -> Result<String, TeamError> {
        let lineage = self.relaunch_lineage(&current.inbox_id)?;
        if current.source != InboxSource::Bot {
            let root = lineage.last().unwrap_or(&current.inbox_id);
            return Ok(self.store.bot_chain_open(root, now_ms)?);
        }
        for id in &lineage {
            if let Some(link) = self.store.bot_chain_link_of(id)? {
                return Ok(link.chain_id);
            }
        }
        tracing::warn!(inbox_id = %current.inbox_id, "bot_chain_link_missing");
        Err(TeamError::ChainLimit)
    }

    /// `inbox_id` followed by the entries it relaunches, oldest last (bounded).
    fn relaunch_lineage(&self, inbox_id: &str) -> Result<Vec<String>, TeamError> {
        let mut out = vec![inbox_id.to_string()];
        let mut cur = inbox_id.to_string();
        for _ in 0..=MAX_RELAUNCHES {
            match self.bots.get_inbox(&cur)?.and_then(|e| e.relaunch_of) {
                Some(prev) if !out.contains(&prev) => {
                    out.push(prev.clone());
                    cur = prev;
                }
                _ => break,
            }
        }
        Ok(out)
    }

    /// Halts the chain at its limit; only the call that halts it posts the notice, so a
    /// chain gets one notice however many sends are refused after it.
    async fn halt_for_limit(
        &self,
        current: &CurrentTurn,
        chain_id: &str,
        now_ms: i64,
    ) -> Result<(), TeamError> {
        if !self.store.bot_chain_halt(chain_id, "limit", now_ms)? {
            return Ok(());
        }
        tracing::info!(
            chain_id,
            exchanges = MAX_BOT_EXCHANGES,
            bot_id = %current.bot_id,
            "bot_chain_halted"
        );
        match self.bots.get_bot(&current.bot_id)? {
            Some(sender) => {
                if let Err(e) = self
                    .host
                    .post_notice(
                        &sender.home_thread_id,
                        CHAIN_HALTED_LEVEL,
                        CHAIN_HALTED_NOTICE,
                    )
                    .await
                {
                    tracing::warn!(chain_id, error = %e, "bot_chain_notice_failed");
                }
            }
            None => tracing::warn!(chain_id, "bot_chain_notice_no_sender"),
        }
        let room = self.room();
        if let (true, Some(thread)) = (room.enabled, room.thread_id.as_deref())
            && room.members.iter().any(|m| m == &current.bot_id)
            && let Err(e) = self
                .host
                .post_notice(thread, CHAIN_HALTED_LEVEL, CHAIN_HALTED_NOTICE)
                .await
        {
            tracing::warn!(chain_id, error = %e, "bot_chain_room_notice_failed");
        }
        Ok(())
    }

    /// The room settings; missing or unreadable reads as off.
    fn room(&self) -> RoomSettings {
        match self.store.get_kv(ROOM_KEY) {
            Ok(v) => v
                .and_then(|v| serde_json::from_value(v).ok())
                .unwrap_or_default(),
            Err(_) => {
                tracing::warn!(key = ROOM_KEY, "bot_setting_read_failed");
                RoomSettings::default()
            }
        }
    }

    /// `ids` without `bot_id`, duplicates and bots that do not exist, order kept.
    fn existing_peers(&self, bot_id: &str, ids: Vec<String>) -> Vec<String> {
        let mut out: Vec<String> = Vec::new();
        for id in ids {
            if id == bot_id || out.contains(&id) {
                continue;
            }
            if matches!(self.bots.get_bot(&id), Ok(Some(_))) {
                out.push(id);
            }
        }
        out
    }
}

fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::inbox::InboxState;
    use crate::model::{BotEngine, BotLimits, BotMode, BotPolicy, BotWorkspace};
    use parking_lot::Mutex;

    const A: &str = "bot_a";
    const B: &str = "bot_b";
    const C: &str = "bot_c";
    const NOW: i64 = 1_000;

    #[derive(Default)]
    struct FakeTeamHost {
        notices: Mutex<Vec<(String, String, String)>>,
        room_posts: Mutex<Vec<(String, String, String)>>,
    }

    #[async_trait::async_trait]
    impl TeamHost for FakeTeamHost {
        async fn create_room_thread(&self, _title: &str) -> Result<String, String> {
            Ok("thr_room".into())
        }
        async fn thread_exists(&self, _thread_id: &str) -> bool {
            true
        }
        async fn post_to_room(
            &self,
            thread_id: &str,
            author: &Bot,
            text: &str,
        ) -> Result<(), String> {
            self.room_posts
                .lock()
                .push((thread_id.into(), author.id.clone(), text.into()));
            Ok(())
        }
        async fn post_notice(
            &self,
            thread_id: &str,
            level: &str,
            message: &str,
        ) -> Result<(), String> {
            self.notices
                .lock()
                .push((thread_id.into(), level.into(), message.into()));
            Ok(())
        }
    }

    struct Rig {
        _dir: tempfile::TempDir,
        store: Arc<FondationStore>,
        bots: Arc<BotStore>,
        host: Arc<FakeTeamHost>,
        team: TeamService,
    }

    fn bot(id: &str) -> Bot {
        Bot {
            id: id.into(),
            name: format!("Name {id}"),
            avatar: "robot".into(),
            persona: "p".repeat(300),
            engine: BotEngine::Provider {
                provider_instance_id: "codex".into(),
                model: "m".into(),
            },
            mode: BotMode::Supervised,
            workspace: BotWorkspace::Session,
            policy: BotPolicy::default(),
            limits: BotLimits::default(),
            home_thread_id: format!("thr_{id}"),
            status: BotStatus::Idle,
            status_reason: None,
            created_at: 1,
            updated_at: 1,
        }
    }

    /// A reaches B, B reaches A, A reaches C; C reaches nobody.
    fn rig() -> Rig {
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(FondationStore::open(dir.path()).unwrap());
        let bots = Arc::new(BotStore::new(store.clone()));
        for id in [A, B, C] {
            bots.create_bot(&bot(id)).unwrap();
        }
        let host = Arc::new(FakeTeamHost::default());
        let team = TeamService::new(store.clone(), bots.clone(), host.clone());
        team.set_settings(
            A,
            TeamSettings {
                reachable: vec![B.into(), C.into()],
            },
        )
        .unwrap();
        team.set_settings(
            B,
            TeamSettings {
                reachable: vec![A.into()],
            },
        )
        .unwrap();
        Rig {
            _dir: dir,
            store,
            bots,
            host,
            team,
        }
    }

    fn turn(bot_id: &str, inbox_id: &str, source: InboxSource) -> CurrentTurn {
        CurrentTurn {
            bot_id: bot_id.into(),
            inbox_id: inbox_id.into(),
            source,
        }
    }

    fn bot_rows(r: &Rig) -> i64 {
        r.store
            .with_bot_tables(|tx| {
                tx.query_row(
                    "SELECT COUNT(*) FROM bot_inbox WHERE source = 'bot'",
                    [],
                    |row| row.get(0),
                )
            })
            .unwrap()
    }

    fn pending_bot_rows(r: &Rig) -> i64 {
        r.store
            .with_bot_tables(|tx| {
                tx.query_row(
                    "SELECT COUNT(*) FROM bot_inbox WHERE source = 'bot' AND state = 'pending'",
                    [],
                    |row| row.get(0),
                )
            })
            .unwrap()
    }

    fn other(id: &str) -> &'static str {
        if id == A { B } else { A }
    }

    /// Ten ping-pong sends from an app root; returns the turn of the last recipient.
    async fn spend_chain(r: &Rig, root: &str) -> CurrentTurn {
        let mut cur = turn(A, root, InboxSource::App);
        for i in 1..=10 {
            let to = other(&cur.bot_id);
            let rec = r.team.send(&cur, to, "ping", NOW).await.unwrap();
            assert_eq!(rec.exchange, i);
            cur = turn(to, &rec.inbox_id, InboxSource::Bot);
        }
        cur
    }

    #[tokio::test]
    async fn chain_of_eleven_sends_is_cut_at_ten() {
        let r = rig();
        let cur = spend_chain(&r, "inb_root").await;
        let to = other(&cur.bot_id);
        assert_eq!(
            r.team.send(&cur, to, "ping", NOW).await,
            Err(TeamError::ChainLimit)
        );
        assert_eq!(bot_rows(&r), 10);
        {
            let notices = r.host.notices.lock();
            assert_eq!(notices.len(), 1);
            assert_eq!(notices[0].0, format!("thr_{}", cur.bot_id));
            assert_eq!(notices[0].1, "bot_chain_halted");
            assert_eq!(notices[0].2, CHAIN_HALTED_NOTICE);
        }
        assert_eq!(
            r.team.send(&cur, to, "ping", NOW).await,
            Err(TeamError::ChainLimit)
        );
        assert_eq!(r.host.notices.lock().len(), 1);
        assert_eq!(bot_rows(&r), 10);
    }

    #[tokio::test]
    async fn fan_out_counts_every_send() {
        let r = rig();
        let cur = turn(A, "inb_root", InboxSource::App);
        for i in 1..=10u32 {
            let to = if i % 2 == 0 { C } else { B };
            assert_eq!(
                r.team.send(&cur, to, "task", NOW).await.unwrap().exchange,
                i
            );
        }
        assert_eq!(
            r.team.send(&cur, B, "task", NOW).await,
            Err(TeamError::ChainLimit)
        );
        assert_eq!(bot_rows(&r), 10);
    }

    #[tokio::test]
    async fn human_entry_starts_fresh_chain() {
        let r = rig();
        let cur = spend_chain(&r, "inb_root").await;
        assert_eq!(
            r.team.send(&cur, other(&cur.bot_id), "x", NOW).await,
            Err(TeamError::ChainLimit)
        );
        let old_chain = r.store.bot_chain_link_of(&cur.inbox_id).unwrap().unwrap();
        let mut seen = vec![old_chain.chain_id];
        for (i, source) in [
            InboxSource::App,
            InboxSource::Schedule,
            InboxSource::Imessage,
            InboxSource::Telegram,
        ]
        .into_iter()
        .enumerate()
        {
            let rec = r
                .team
                .send(&turn(A, &format!("inb_h{i}"), source), B, "hi", NOW)
                .await
                .unwrap();
            assert_eq!(rec.exchange, 1);
            assert!(!seen.contains(&rec.chain_id));
            seen.push(rec.chain_id);
        }
    }

    #[tokio::test]
    async fn orphan_bot_entry_is_refused() {
        let r = rig();
        assert_eq!(
            r.team
                .send(&turn(A, "inb_x", InboxSource::Bot), B, "hi", NOW)
                .await,
            Err(TeamError::ChainLimit)
        );
        assert_eq!(bot_rows(&r), 0);
        assert!(r.host.notices.lock().is_empty());
    }

    #[tokio::test]
    async fn send_to_unknown_bot_is_not_found() {
        let r = rig();
        let cur = turn(A, "inb_root", InboxSource::App);
        assert_eq!(
            r.team.send(&cur, "bot_x", "hi", NOW).await,
            Err(TeamError::NotFound)
        );
        assert_eq!(bot_rows(&r), 0);
        assert_eq!(r.team.send(&cur, B, "hi", NOW).await.unwrap().exchange, 1);
    }

    #[tokio::test]
    async fn send_to_stopped_bot_is_refused() {
        let r = rig();
        r.bots.set_status(B, BotStatus::Stopped, None, NOW).unwrap();
        assert_eq!(
            r.team
                .send(&turn(A, "inb_root", InboxSource::App), B, "hi", NOW)
                .await,
            Err(TeamError::BotStopped)
        );
        assert_eq!(bot_rows(&r), 0);
    }

    #[tokio::test]
    async fn send_to_unreachable_bot_is_refused() {
        let r = rig();
        assert_eq!(
            r.team
                .send(&turn(C, "inb_root", InboxSource::App), A, "hi", NOW)
                .await,
            Err(TeamError::NotReachable)
        );
        assert_eq!(bot_rows(&r), 0);
    }

    #[tokio::test]
    async fn send_to_self_is_refused() {
        let r = rig();
        assert_eq!(
            r.team
                .send(&turn(A, "inb_root", InboxSource::App), A, "hi", NOW)
                .await,
            Err(TeamError::SelfSend)
        );
    }

    #[tokio::test]
    async fn empty_or_long_message_is_invalid() {
        let r = rig();
        let cur = turn(A, "inb_root", InboxSource::App);
        for msg in [String::new(), "é".repeat(BOT_MESSAGE_MAX_CHARS + 1)] {
            let err = r.team.send(&cur, B, &msg, NOW).await.unwrap_err();
            assert_eq!(err.code(), "invalid_args");
        }
        // The limit counts characters, not bytes.
        let max = "é".repeat(BOT_MESSAGE_MAX_CHARS);
        assert!(r.team.send(&cur, B, &max, NOW).await.is_ok());
    }

    #[tokio::test]
    async fn entry_written_with_sender_and_chain() {
        let r = rig();
        let rec = r
            .team
            .send(&turn(A, "inb_root", InboxSource::App), B, "ping", NOW)
            .await
            .unwrap();
        let e = r.bots.get_inbox(&rec.inbox_id).unwrap().unwrap();
        assert_eq!(e.bot_id, B);
        assert_eq!(e.source, InboxSource::Bot);
        assert_eq!(e.source_ref.as_deref(), Some(A));
        assert_eq!(e.coalesce_key, None);
        assert_eq!(e.state, InboxState::Pending);
        assert_eq!(e.body, "ping");
        assert_eq!(e.origin, InboxOrigin::Local);
        assert_eq!(e.created_at, NOW);
        assert_eq!(
            r.store.bot_chain_link_of(&rec.inbox_id).unwrap(),
            Some(BotChainLink {
                chain_id: rec.chain_id,
                hop: 1
            })
        );
    }

    #[tokio::test]
    async fn global_stop_during_chain() {
        let r = rig();
        let mut cur = turn(A, "inb_root", InboxSource::App);
        for _ in 0..3 {
            let to = other(&cur.bot_id);
            let rec = r.team.send(&cur, to, "ping", NOW).await.unwrap();
            cur = turn(to, &rec.inbox_id, InboxSource::Bot);
        }
        r.bots.set_stopped(true, NOW).unwrap();
        assert!(r.team.on_global_stop(NOW).await.unwrap() >= 1);
        assert_eq!(pending_bot_rows(&r), 0);
        let to = other(&cur.bot_id);
        assert_eq!(
            r.team.send(&cur, to, "ping", NOW).await,
            Err(TeamError::Stopped)
        );
        r.bots.set_stopped(false, NOW).unwrap();
        assert_eq!(
            r.team.send(&cur, to, "ping", NOW).await,
            Err(TeamError::ChainLimit)
        );
        assert!(r.host.notices.lock().is_empty());
        let rec = r
            .team
            .send(&turn(A, "inb_new", InboxSource::App), B, "hi", NOW)
            .await
            .unwrap();
        assert_eq!(rec.exchange, 1);
    }

    #[tokio::test]
    async fn settings_drop_unknown_and_self() {
        let r = rig();
        let s = r
            .team
            .set_settings(
                A,
                TeamSettings {
                    reachable: vec![A.into(), B.into(), "bot_x".into(), B.into()],
                },
            )
            .unwrap();
        assert_eq!(s.reachable, vec![B.to_string()]);
        assert_eq!(r.team.settings(A), s);
        assert_eq!(
            r.team.set_settings("bot_x", TeamSettings::default()),
            Err(TeamError::NotFound)
        );
    }

    #[tokio::test]
    async fn reachable_ignores_deleted_bots() {
        let r = rig();
        r.bots.delete_bot(B).unwrap();
        let peers = r.team.list_peers(A).unwrap();
        assert_eq!(peers.len(), 1);
        assert_eq!(peers[0].id, C);
        assert_eq!(
            peers[0].persona_excerpt.chars().count(),
            PERSONA_EXCERPT_CHARS
        );
        assert_eq!(r.team.settings(A).reachable, vec![C.to_string()]);
    }

    // Beyond the brief.

    #[tokio::test]
    async fn current_turn_reads_the_running_entry() {
        let r = rig();
        assert_eq!(r.team.current_turn(A), Err(TeamError::NoTurn));
        let rec = r
            .team
            .send(&turn(A, "inb_root", InboxSource::App), B, "ping", NOW)
            .await
            .unwrap();
        r.bots.mark_running(&rec.inbox_id, NOW + 1).unwrap();
        assert_eq!(
            r.team.current_turn(B).unwrap(),
            turn(B, &rec.inbox_id, InboxSource::Bot)
        );
    }

    /// A restart relaunches a running bot entry under a new id: its sends stay in the
    /// original chain instead of being refused as orphans, and the counter carries on.
    #[tokio::test]
    async fn relaunched_bot_entry_keeps_its_chain() {
        let r = rig();
        let rec = r
            .team
            .send(&turn(A, "inb_root", InboxSource::App), B, "ping", NOW)
            .await
            .unwrap();
        r.bots.mark_running(&rec.inbox_id, NOW + 1).unwrap();
        let relaunched = r.bots.recover_after_restart(NOW + 2).unwrap();
        assert_eq!(relaunched.len(), 1);
        assert_eq!(
            relaunched[0].relaunch_of.as_deref(),
            Some(rec.inbox_id.as_str())
        );
        let cur = turn(B, &relaunched[0].id, InboxSource::Bot);
        let next = r.team.send(&cur, A, "pong", NOW).await.unwrap();
        assert_eq!(next.chain_id, rec.chain_id);
        assert_eq!(next.exchange, 2);
    }

    /// A relaunched app entry roots the same chain as its original: a restart does not hand
    /// out ten more exchanges.
    #[tokio::test]
    async fn relaunched_root_entry_keeps_its_chain() {
        let r = rig();
        let root = r
            .bots
            .push_inbox(
                NewInboxEntry {
                    bot_id: A.into(),
                    source: InboxSource::App,
                    source_ref: None,
                    coalesce_key: None,
                    body: "go".into(),
                    origin: InboxOrigin::Local,
                },
                NOW,
            )
            .unwrap()
            .entry()
            .clone();
        r.bots.mark_running(&root.id, NOW).unwrap();
        let first = r
            .team
            .send(&turn(A, &root.id, InboxSource::App), B, "ping", NOW)
            .await
            .unwrap();
        let relaunched = r.bots.recover_after_restart(NOW + 1).unwrap();
        let again = r
            .team
            .send(
                &turn(A, &relaunched[0].id, InboxSource::App),
                B,
                "ping",
                NOW,
            )
            .await
            .unwrap();
        assert_eq!(again.chain_id, first.chain_id);
        assert_eq!(again.exchange, 2);
    }

    #[tokio::test]
    async fn halt_notice_goes_to_the_room_for_members() {
        let r = rig();
        r.store
            .put_kv(
                ROOM_KEY,
                &serde_json::to_value(RoomSettings {
                    enabled: true,
                    thread_id: Some("thr_room".into()),
                    members: vec![A.into(), B.into()],
                })
                .unwrap(),
                NOW,
            )
            .unwrap();
        let cur = spend_chain(&r, "inb_root").await;
        assert_eq!(
            r.team.send(&cur, other(&cur.bot_id), "x", NOW).await,
            Err(TeamError::ChainLimit)
        );
        let notices = r.host.notices.lock();
        assert_eq!(notices.len(), 2);
        assert_eq!(notices[1].0, "thr_room");
        assert_eq!(notices[1].1, CHAIN_HALTED_LEVEL);
    }

    #[test]
    fn error_codes_are_stable() {
        let all = [
            (TeamError::NotFound, "not_found"),
            (TeamError::NotReachable, "not_reachable"),
            (TeamError::SelfSend, "self_send"),
            (TeamError::BotStopped, "bot_stopped"),
            (TeamError::Stopped, "stopped"),
            (TeamError::ChainLimit, "chain_limit"),
            (TeamError::NoTurn, "no_turn"),
            (TeamError::InvalidArgs("x".into()), "invalid_args"),
            (TeamError::Store("x".into()), "store"),
        ];
        for (e, code) in all {
            assert_eq!(e.code(), code);
        }
    }
}
