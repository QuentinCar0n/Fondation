//! Bots that work together, and the room where they post (`FondationAPI+BotsTeam.swift`).

use crate::logic::machine_words::{machine_word, words};
use std::sync::{Arc, Mutex, MutexGuard};

use serde::Deserialize;

use super::calls::{BotApiError, is_short_id};
use super::engine::NativeRefusal;
use crate::logic::plan::is_ok;

/// The bots a bot may write to: `GET /api/bots/<id>/team`. None when it cannot be read.
#[uniffi::export]
pub fn bot_team(json: String) -> Option<Vec<String>> {
    #[derive(Deserialize)]
    struct Team {
        reachable: Vec<String>,
    }
    serde_json::from_str::<Team>(&json)
        .ok()
        .map(|t| t.reachable)
}

/// `bot_`, then 1 to 64 letters, digits, `_` or `-`. Another id is never sent.
#[uniffi::export]
pub fn is_team_bot_id(id: String) -> bool {
    id.strip_prefix("bot_").is_some_and(is_short_id)
}

/// The team room.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
#[serde(rename_all = "camelCase")]
pub struct BotRoom {
    pub enabled: bool,
    /// Its thread, kept when the room is turned off; none before the first time.
    pub thread_id: Option<String>,
    pub members: Vec<String>,
}

/// In the place of the composer in the room: people do not write there, even when it is off.
#[uniffi::export]
pub fn bot_room_bar_text() -> String {
    "Team room: bots post their reports here. Write to a bot in its own thread.".into()
}

/// The text of a refusal about a team or the room.
#[uniffi::export]
pub fn bot_team_error_text(error: BotApiError) -> String {
    match (error.status, error.code.as_deref()) {
        (0, _) => words("Could not reach the Mac."),
        (_, Some("local_token_required")) => NativeRefusal::LocalTokenRequired.message().into(),
        (_, Some("operate_required")) => "This connection cannot change bots.".into(),
        (_, Some("not_found")) => "This bot no longer exists.".into(),
        (_, Some("room_read_only")) => {
            "The team room is read-only. Write to a bot in its own thread.".into()
        }
        (_, Some(_)) => error.message,
        (404, None) => {
            words("This Mac runs an older Fondation without bot teams. Update Fondation.")
        }
        (status, None) => format!(
            "The {mac} refused the change ({status}).",
            mac = machine_word(None)
        ),
    }
}

#[derive(Default)]
struct Room {
    room: Option<BotRoom>,
    source: Option<String>,
    writes: u32,
    reads: u32,
    last_read: u32,
}

/// Given back with the answer of a read.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct BotRoomRead {
    pub writes: u32,
    pub read: u32,
}

/// The room as it was read last. A read that started before a write, or before a newer read, and
/// answers after it, does not count.
#[derive(Default, uniffi::Object)]
pub struct BotRoomState {
    inner: Mutex<Room>,
}

impl BotRoomState {
    fn lock(&self) -> MutexGuard<'_, Room> {
        self.inner.lock().unwrap_or_else(|p| p.into_inner())
    }
}

#[uniffi::export]
impl BotRoomState {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::default()
    }

    pub fn room(&self) -> Option<BotRoom> {
        self.lock().room.clone()
    }

    /// Whether a thread is the room.
    pub fn is_room(&self, thread_id: Option<String>) -> bool {
        let own = self.room().and_then(|r| r.thread_id);
        own.is_some() && own == thread_id
    }

    /// Before `BotCall::Room` is sent.
    pub fn begin_read(&self) -> BotRoomRead {
        let mut r = self.lock();
        r.reads += 1;
        BotRoomRead {
            writes: r.writes,
            read: r.reads,
        }
    }

    /// `machine`: the one that answered; drop the answer when it is no longer the one in use.
    /// Another failure than a 404 keeps the room of the same machine.
    pub fn read(&self, status: u16, body: String, machine: String, started: BotRoomRead) {
        let mut r = self.lock();
        if r.writes != started.writes || started.read <= r.last_read {
            return;
        }
        r.last_read = started.read;
        let room = is_ok(status).then(|| serde_json::from_str(&body).ok());
        let room: Option<BotRoom> = room.flatten();
        if room.is_some() || status == 404 || r.source.as_ref() != Some(&machine) {
            r.room = room;
            r.source = Some(machine);
        }
    }

    /// The answer 2xx of `BotCall::SaveRoom`. False: it cannot be read.
    pub fn written(&self, body: String, machine: String) -> bool {
        let Ok(room) = serde_json::from_str(&body) else {
            return false;
        };
        let mut r = self.lock();
        r.writes += 1;
        r.room = Some(room);
        r.source = Some(machine);
        true
    }
}
