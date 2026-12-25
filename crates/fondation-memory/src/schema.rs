//! Schema of `memory.sqlite` and the `sqlite-vec` extension.

use rusqlite::Connection;

use crate::EMBEDDING_DIMS;

const VERSION: i64 = 4;

/// Registers `sqlite-vec` on this connection only (not process wide, so the daemon's other
/// databases stay as they are).
pub fn load_vec(conn: &Connection) -> rusqlite::Result<()> {
    type Init = unsafe extern "C" fn(
        *mut rusqlite::ffi::sqlite3,
        *mut *mut std::os::raw::c_char,
        *const rusqlite::ffi::sqlite3_api_routines,
    ) -> std::os::raw::c_int;
    // SAFETY: `sqlite3_vec_init` is the extension entry point, built with SQLITE_CORE against
    // the bundled SQLite; it only registers functions and modules on the given handle.
    let rc = unsafe {
        let init: Init = std::mem::transmute(sqlite_vec::sqlite3_vec_init as *const ());
        init(conn.handle(), std::ptr::null_mut(), std::ptr::null())
    };
    if rc == rusqlite::ffi::SQLITE_OK {
        Ok(())
    } else {
        Err(rusqlite::Error::SqliteFailure(
            rusqlite::ffi::Error::new(rc),
            Some("sqlite-vec init failed".into()),
        ))
    }
}

pub fn migrate(conn: &Connection) -> rusqlite::Result<()> {
    conn.execute_batch("PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON;")?;
    let v: i64 = conn.query_row("PRAGMA user_version", [], |r| r.get(0))?;
    if v >= VERSION {
        return Ok(());
    }
    conn.execute_batch(&format!(
        "
        CREATE TABLE IF NOT EXISTS memories (
            rowid INTEGER PRIMARY KEY,
            id TEXT NOT NULL UNIQUE,
            scope TEXT NOT NULL,
            kind TEXT NOT NULL,
            text TEXT NOT NULL,
            subject TEXT NOT NULL DEFAULT '',
            source TEXT NOT NULL,
            status TEXT NOT NULL,
            valid_from INTEGER NOT NULL,
            valid_to INTEGER,
            superseded_by TEXT,
            pinned INTEGER NOT NULL DEFAULT 0,
            confidence REAL NOT NULL DEFAULT 1,
            sensitivity TEXT NOT NULL DEFAULT 'normal',
            created_at INTEGER NOT NULL,
            updated_at INTEGER NOT NULL,
            last_used_at INTEGER,
            use_count INTEGER NOT NULL DEFAULT 0,
            import_key TEXT,
            embedded INTEGER NOT NULL DEFAULT 0
        );
        CREATE INDEX IF NOT EXISTS memories_scope_subject ON memories(scope, subject);
        CREATE INDEX IF NOT EXISTS memories_status ON memories(status, valid_to);
        CREATE INDEX IF NOT EXISTS memories_import ON memories(import_key);
        CREATE VIRTUAL TABLE IF NOT EXISTS memories_fts USING fts5(
            text, subject, content='memories', content_rowid='rowid',
            tokenize='unicode61 remove_diacritics 2'
        );
        CREATE TRIGGER IF NOT EXISTS memories_ai AFTER INSERT ON memories BEGIN
            INSERT INTO memories_fts(rowid, text, subject) VALUES (new.rowid, new.text, new.subject);
        END;
        CREATE TRIGGER IF NOT EXISTS memories_ad AFTER DELETE ON memories BEGIN
            INSERT INTO memories_fts(memories_fts, rowid, text, subject)
                VALUES ('delete', old.rowid, old.text, old.subject);
        END;
        CREATE TRIGGER IF NOT EXISTS memories_au AFTER UPDATE OF text, subject ON memories BEGIN
            INSERT INTO memories_fts(memories_fts, rowid, text, subject)
                VALUES ('delete', old.rowid, old.text, old.subject);
            INSERT INTO memories_fts(rowid, text, subject) VALUES (new.rowid, new.text, new.subject);
        END;
        CREATE VIRTUAL TABLE IF NOT EXISTS memories_vec USING vec0(
            embedding float[{EMBEDDING_DIMS}] distance_metric=cosine
        );
        "
    ))?;
    // Version 2: the memory a correction names, and the nightly pass's hidden date. Version 4:
    // the file an import read it from.
    for (column, sql) in [
        ("replaces", "ALTER TABLE memories ADD COLUMN replaces TEXT"),
        (
            "hidden_at",
            "ALTER TABLE memories ADD COLUMN hidden_at INTEGER",
        ),
        (
            "import_path",
            "ALTER TABLE memories ADD COLUMN import_path TEXT",
        ),
    ] {
        let exists: bool = conn.query_row(
            "SELECT EXISTS (SELECT 1 FROM pragma_table_info('memories') WHERE name = ?1)",
            [column],
            |r| r.get(0),
        )?;
        if !exists {
            conn.execute_batch(sql)?;
        }
    }
    // Version 3: what the person deleted (memory ids and import keys, never a text), so that
    // neither the backup nor an import brings it back.
    conn.execute_batch("CREATE TABLE IF NOT EXISTS deleted (key TEXT PRIMARY KEY) WITHOUT ROWID;")?;
    conn.execute_batch(&format!("PRAGMA user_version = {VERSION};"))
}
