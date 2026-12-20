//! Offline cache: the last shell per environment and the last page of recently opened threads,
//! in `<data_dir>/client-cache.sqlite`.
//!
//! The cache is an accelerator, never a source of truth: a file that is corrupt, of another
//! schema version, or unusable for any reason is deleted and recreated, and when even that fails
//! the client runs without a cache. Writes go through one writer thread, in order, so the caller
//! (the async runtime or the FFI thread) never waits on SQLite; a failed write is logged without
//! content and dropped. Reads are short and take the connection lock.
//!
//! Thread pages hold conversation text: the file stays in the app-private data dir and nothing
//! of it is logged.

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, mpsc};
use std::thread::JoinHandle;

use rusqlite::{Connection, OptionalExtension, params};
use serde::{Deserialize, Serialize};

use crate::ffi_types::{ShellView, TimelineItemView};

pub(crate) const FILE_NAME: &str = "client-cache.sqlite";
const SCHEMA_VERSION: i64 = 1;
/// Cached thread pages kept, most recently saved first.
const MAX_PAGES: i64 = 64;
/// Cached shells kept (one per environment).
const MAX_SHELLS: i64 = 8;

#[derive(Serialize, Deserialize)]
struct CachedPage {
    /// The cache key of the shell it was fetched under: a page of another daemon is ignored.
    env: String,
    items: Vec<TimelineItemView>,
}

enum Op {
    Shell { env: String, shell: ShellView },
    Page { thread_id: String, page: CachedPage },
    DeletePage(String),
}

pub(crate) struct Cache {
    conn: Arc<Mutex<Connection>>,
    tx: Option<mpsc::Sender<Op>>,
    worker: Option<JoinHandle<()>>,
}

fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.as_millis() as i64)
}

fn lock(c: &Mutex<Connection>) -> std::sync::MutexGuard<'_, Connection> {
    c.lock().unwrap_or_else(|p| p.into_inner())
}

/// Opens an existing database of the current schema, or fails.
fn open_existing(path: &Path) -> rusqlite::Result<Connection> {
    let conn = Connection::open(path)?;
    let version: i64 = conn.pragma_query_value(None, "user_version", |r| r.get(0))?;
    if version != SCHEMA_VERSION {
        return Err(rusqlite::Error::InvalidQuery);
    }
    // Reads both tables: a damaged page surfaces here and not in the middle of a session.
    for table in ["shell", "thread_page"] {
        conn.query_row(&format!("SELECT count(*) FROM {table}"), [], |r| {
            r.get::<_, i64>(0)
        })?;
    }
    Ok(conn)
}

fn create(path: &Path) -> rusqlite::Result<Connection> {
    let conn = Connection::open(path)?;
    conn.execute_batch(
        "CREATE TABLE IF NOT EXISTS shell(
             env TEXT PRIMARY KEY, json TEXT, saved_at_ms INTEGER);
         CREATE TABLE IF NOT EXISTS thread_page(
             thread_id TEXT PRIMARY KEY, json TEXT, saved_at_ms INTEGER);",
    )?;
    conn.pragma_update(None, "user_version", SCHEMA_VERSION)?;
    Ok(conn)
}

fn remove_files(path: &Path) {
    let mut names = vec![path.to_path_buf()];
    for suffix in ["-wal", "-shm", "-journal"] {
        let mut s = path.as_os_str().to_owned();
        s.push(suffix);
        names.push(PathBuf::from(s));
    }
    for n in names {
        let _ = std::fs::remove_file(n);
    }
}

fn apply(conn: &Connection, op: Op) -> rusqlite::Result<()> {
    match op {
        Op::Shell { env, shell } => {
            let json = serde_json::to_string(&shell).unwrap_or_default();
            conn.execute(
                "INSERT INTO shell(env, json, saved_at_ms) VALUES(?1, ?2, ?3)
                 ON CONFLICT(env) DO UPDATE SET json = ?2, saved_at_ms = ?3",
                params![env, json, now_ms()],
            )?;
            conn.execute(
                "DELETE FROM shell WHERE env NOT IN
                 (SELECT env FROM shell ORDER BY saved_at_ms DESC, rowid DESC LIMIT ?1)",
                params![MAX_SHELLS],
            )?;
        }
        Op::Page { thread_id, page } => {
            let json = serde_json::to_string(&page).unwrap_or_default();
            conn.execute(
                "INSERT INTO thread_page(thread_id, json, saved_at_ms) VALUES(?1, ?2, ?3)
                 ON CONFLICT(thread_id) DO UPDATE SET json = ?2, saved_at_ms = ?3",
                params![thread_id, json, now_ms()],
            )?;
            conn.execute(
                "DELETE FROM thread_page WHERE thread_id NOT IN
                 (SELECT thread_id FROM thread_page ORDER BY saved_at_ms DESC, rowid DESC LIMIT ?1)",
                params![MAX_PAGES],
            )?;
        }
        Op::DeletePage(thread_id) => {
            conn.execute(
                "DELETE FROM thread_page WHERE thread_id = ?1",
                params![thread_id],
            )?;
        }
    }
    Ok(())
}

impl Cache {
    /// Opens (or rebuilds) the cache in `dir`. `None` when no file can be had at all.
    pub fn open(dir: &Path) -> Option<Cache> {
        if let Err(e) = std::fs::create_dir_all(dir) {
            tracing::warn!("cache unavailable: {}", e.kind());
            return None;
        }
        let path = dir.join(FILE_NAME);
        let conn = match open_existing(&path) {
            Ok(c) => c,
            Err(_) => {
                if path.exists() {
                    tracing::info!("cache dropped: unreadable or of another schema version");
                }
                remove_files(&path);
                match create(&path) {
                    Ok(c) => c,
                    Err(e) => {
                        tracing::warn!("cache unavailable: {:?}", e.sqlite_error_code());
                        return None;
                    }
                }
            }
        };
        let _ = conn.busy_timeout(std::time::Duration::from_secs(2));
        let conn = Arc::new(Mutex::new(conn));
        let (tx, rx) = mpsc::channel::<Op>();
        let writer = Arc::clone(&conn);
        let worker = std::thread::Builder::new()
            .name("fondation-cache".into())
            .spawn(move || {
                for op in rx {
                    if let Err(e) = apply(&lock(&writer), op) {
                        tracing::warn!("cache write failed: {:?}", e.sqlite_error_code());
                    }
                }
            })
            .ok()?;
        Some(Cache {
            conn,
            tx: Some(tx),
            worker: Some(worker),
        })
    }

    fn send(&self, op: Op) {
        if let Some(tx) = &self.tx {
            let _ = tx.send(op);
        }
    }

    pub fn put_shell(&self, env: &str, shell: ShellView) {
        self.send(Op::Shell {
            env: env.to_string(),
            shell,
        });
    }

    pub fn put_page(&self, env: &str, thread_id: &str, items: Vec<TimelineItemView>) {
        self.send(Op::Page {
            thread_id: thread_id.to_string(),
            page: CachedPage {
                env: env.to_string(),
                items,
            },
        });
    }

    pub fn delete_page(&self, thread_id: &str) {
        self.send(Op::DeletePage(thread_id.to_string()));
    }

    /// The shell of `env`, or the most recently saved one when `env` is `None`. Returns the
    /// environment key with it. An unreadable row is removed.
    pub fn load_shell(&self, env: Option<&str>) -> Option<(String, ShellView)> {
        let conn = lock(&self.conn);
        let row: (String, String) = match env {
            Some(e) => conn
                .query_row(
                    "SELECT env, json FROM shell WHERE env = ?1",
                    params![e],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .optional(),
            None => conn
                .query_row(
                    "SELECT env, json FROM shell ORDER BY saved_at_ms DESC, rowid DESC LIMIT 1",
                    [],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .optional(),
        }
        .ok()??;
        match serde_json::from_str::<ShellView>(&row.1) {
            Ok(shell) => Some((row.0, shell)),
            Err(_) => {
                let _ = conn.execute("DELETE FROM shell WHERE env = ?1", params![row.0]);
                None
            }
        }
    }

    /// The cached page of a thread, when it was saved under `env`.
    pub fn load_page(&self, env: &str, thread_id: &str) -> Option<Vec<TimelineItemView>> {
        let conn = lock(&self.conn);
        let json: String = conn
            .query_row(
                "SELECT json FROM thread_page WHERE thread_id = ?1",
                params![thread_id],
                |r| r.get(0),
            )
            .optional()
            .ok()??;
        match serde_json::from_str::<CachedPage>(&json) {
            Ok(p) if p.env == env => Some(p.items),
            Ok(_) => None,
            Err(_) => {
                let _ = conn.execute(
                    "DELETE FROM thread_page WHERE thread_id = ?1",
                    params![thread_id],
                );
                None
            }
        }
    }
}

impl Drop for Cache {
    /// Lets the writer finish what was queued, so a client opened right after sees it.
    fn drop(&mut self) {
        self.tx = None;
        if let Some(w) = self.worker.take() {
            let _ = w.join();
        }
    }
}
