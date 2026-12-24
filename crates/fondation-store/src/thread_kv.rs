//! KV rows that belong to one chat, under a prefix and its id. They go with the chat.

use rusqlite::{Connection, params};

/// The messages a person sent during the turns of a chat (#11).
pub const FOLLOW_UPS_KEY: &str = "follow_up_routes/";
/// Mark of the session notes the agent session of a chat got last (#12, #15).
pub const SESSION_NOTES_KEY: &str = "session_notes/";

/// Which memories the agent session of a chat received, by id, with a mark of each text (#15).
pub const MEMORIES_GIVEN_KEY: &str = "memories_given/";

/// The move of a chat to another machine, and its arrival from one.
pub const HANDOFF_KEY: &str = "thread_handoff:";
pub const ARRIVAL_KEY: &str = "thread_arrival:";
/// The chat whose agent started this one (#28).
pub const STARTED_BY_KEY: &str = "started_by/";

pub(crate) fn delete(conn: &Connection, thread_id: &str) -> rusqlite::Result<()> {
    for prefix in [
        FOLLOW_UPS_KEY,
        SESSION_NOTES_KEY,
        MEMORIES_GIVEN_KEY,
        HANDOFF_KEY,
        ARRIVAL_KEY,
        STARTED_BY_KEY,
    ] {
        conn.execute(
            "DELETE FROM kv_settings WHERE key = ?1",
            params![format!("kv:{prefix}{thread_id}")],
        )?;
    }
    Ok(())
}
