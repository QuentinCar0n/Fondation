//! Offline cache: the last shell per environment and the last page of recently opened threads,
//! in `<data_dir>/client-cache.sqlite`.
//!
//! The cache is an accelerator, never a source of truth: a file that is corrupt, of another
//! schema version is deleted and recreated, and when even that fails
//! the client runs without a cache. A file that cannot be read for a passing reason (locked,
//! I/O error) is left alone and the client runs without a cache for this session. One client
//! per data dir is supported. Writes go through one writer thread, in order, so the caller
//! (the async runtime or the FFI thread) never waits on SQLite; queued writes are coalesced per
//! key so a slow disk cannot grow the queue; a failed write is logged without
//! content and dropped. Reads are short and take the connection lock.
//!
//! Thread pages hold conversation text: the file stays in the app-private data dir and nothing
//! of it is logged.

use std::collections::HashMap;
use std::panic::AssertUnwindSafe;
use std::path::{Path, PathBuf};
use std::sync::atomic::AtomicUsize;
use std::sync::{Arc, Mutex, mpsc};
use std::thread::JoinHandle;

use rusqlite::{Connection, ErrorCode, OptionalExtension, params};
use serde::{Deserialize, Serialize};

use crate::ffi_types::{ShellView, TimelineItemView};

pub(crate) const FILE_NAME: &str = "client-cache.sqlite";
const SCHEMA_VERSION: i64 = 1;
/// Cached thread pages kept, most recently saved first.
const MAX_PAGES: i64 = 64;
/// Cached shells kept (one per environment).
const MAX_SHELLS: i64 = 8;
const BUSY_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(2);

#[derive(Serialize, Deserialize)]
struct CachedPage {
    /// The cache key of the shell it was fetched under: a page of another daemon is ignored.
    env: String,
    items: Vec<TimelineItemView>,
}

enum Op {
    Shell {
        env: String,
        shell: Box<ShellView>,
        saved_at_ms: i64,
    },
    Page {
        thread_id: String,
        page: CachedPage,
    },
    DeletePage(String),
    /// Forgets an environment: its shell and every page saved under it. `prefix`: every
    /// environment whose key starts with `env` (all Connect machines of an account).
    DeleteEnv {
        env: String,
        prefix: bool,
    },
}

/// Writes of one key replace each other: only the last one counts.
#[derive(PartialEq, Eq, Hash)]
enum Key {
    Shell(String),
    Page(String),
    Forget(String, bool),
}

impl Op {
    fn key(&self) -> Key {
        match self {
            Op::Shell { env, .. } => Key::Shell(env.clone()),
            Op::Page { thread_id, .. } | Op::DeletePage(thread_id) => Key::Page(thread_id.clone()),
            Op::DeleteEnv { env, prefix } => Key::Forget(env.clone(), *prefix),
        }
    }

    /// Whether this write puts something under an environment `forget` removes.
    fn is_covered_by(&self, forget: &Op) -> bool {
        let Op::DeleteEnv { env, prefix } = forget else {
            return false;
        };
        let hit = |e: &str| {
            if *prefix {
                e.starts_with(env.as_str())
            } else {
                e == env
            }
        };
        match self {
            Op::Shell { env, .. } => hit(env),
            Op::Page { page, .. } => hit(&page.env),
            _ => false,
        }
    }
}

/// Adds `op` to the writes waiting. Writes of one key replace each other; a `DeleteEnv`
/// also cancels the earlier writes under its environment (the batch runs deletes first, so
/// later writes of the same batch still land).
fn enqueue(batch: &mut HashMap<Key, Op>, op: Op) {
    if matches!(op, Op::DeleteEnv { .. }) {
        batch.retain(|_, queued| !queued.is_covered_by(&op));
    }
    batch.insert(op.key(), op);
}

pub(crate) struct Cache {
    conn: Arc<Mutex<Connection>>,
    tx: Option<mpsc::Sender<Op>>,
    worker: Option<JoinHandle<()>>,
    /// Operations applied to the database (tests: proves coalescing).
    #[cfg_attr(not(test), allow(dead_code))]
    writes: Arc<AtomicUsize>,
}

pub(crate) fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.as_millis() as i64)
}

fn lock(c: &Mutex<Connection>) -> std::sync::MutexGuard<'_, Connection> {
    c.lock().unwrap_or_else(|p| p.into_inner())
}

/// What to do about a database that failed to open.
enum Fail {
    /// Not a database, damaged, or of another schema: delete it and start over.
    Reset,
    /// Locked, I/O error and the like: the file may be fine, leave it alone.
    Keep,
}

fn classify(e: &rusqlite::Error) -> Fail {
    match e.sqlite_error_code() {
        Some(ErrorCode::NotADatabase | ErrorCode::DatabaseCorrupt) => Fail::Reset,
        _ => Fail::Keep,
    }
}

fn is_corrupt(e: &rusqlite::Error) -> bool {
    matches!(
        e.sqlite_error_code(),
        Some(ErrorCode::NotADatabase | ErrorCode::DatabaseCorrupt)
    )
}

fn connect(path: &Path, busy: std::time::Duration) -> rusqlite::Result<Connection> {
    let conn = Connection::open(path)?;
    // First thing: every later statement waits for a lock instead of failing at once.
    conn.busy_timeout(busy)?;
    Ok(conn)
}

/// Opens an existing database of the current schema, or says what to do.
fn open_existing(path: &Path, busy: std::time::Duration) -> Result<Connection, Fail> {
    let check = |conn: &Connection| -> rusqlite::Result<bool> {
        let version: i64 = conn.pragma_query_value(None, "user_version", |r| r.get(0))?;
        if version != SCHEMA_VERSION {
            return Ok(false);
        }
        // A missing table is decided here, not guessed from an SQL error code.
        let present: i64 = conn.query_row(
            "SELECT count(*) FROM sqlite_master
             WHERE type = 'table' AND name IN ('shell', 'thread_page')",
            [],
            |r| r.get(0),
        )?;
        if present != 2 {
            return Ok(false);
        }
        // Reads both tables: a damaged page shows here.
        for table in ["shell", "thread_page"] {
            conn.query_row(&format!("SELECT count(*) FROM {table}"), [], |r| {
                r.get::<_, i64>(0)
            })?;
        }
        Ok(true)
    };
    let conn = connect(path, busy).map_err(|e| classify(&e))?;
    match check(&conn) {
        Ok(true) => Ok(conn),
        Ok(false) => Err(Fail::Reset),
        Err(e) => Err(classify(&e)),
    }
}

fn create(
    path: &Path,
    busy: std::time::Duration,
    drop_first: bool,
) -> rusqlite::Result<Connection> {
    let conn = connect(path, busy)?;
    if drop_first {
        conn.execute_batch("DROP TABLE IF EXISTS shell; DROP TABLE IF EXISTS thread_page;")?;
    }
    conn.execute_batch(
        "CREATE TABLE IF NOT EXISTS shell(
             env TEXT PRIMARY KEY, json TEXT, saved_at_ms INTEGER);
         CREATE TABLE IF NOT EXISTS thread_page(
             thread_id TEXT PRIMARY KEY, json TEXT, saved_at_ms INTEGER);",
    )?;
    conn.pragma_update(None, "user_version", SCHEMA_VERSION)?;
    Ok(conn)
}

/// Deletes the database files. Returns whether the main file is gone.
fn remove_files(path: &Path) -> bool {
    let mut names = vec![path.to_path_buf()];
    for suffix in ["-wal", "-shm", "-journal"] {
        let mut s = path.as_os_str().to_owned();
        s.push(suffix);
        names.push(PathBuf::from(s));
    }
    let mut gone = true;
    for (i, n) in names.into_iter().enumerate() {
        if let Err(e) = std::fs::remove_file(n)
            && e.kind() != std::io::ErrorKind::NotFound
        {
            tracing::warn!("cache file not deleted: {:?}", e.kind());
            gone &= i != 0;
        }
    }
    gone
}

/// Starts the database over (the old connection is closed). A file that cannot be deleted (held
/// open on Windows) has its tables dropped instead.
fn rebuild(path: &Path, busy: std::time::Duration) -> rusqlite::Result<Connection> {
    let gone = remove_files(path);
    create(path, busy, !gone)
}

fn apply(conn: &Connection, op: &Op) -> rusqlite::Result<()> {
    match op {
        Op::Shell {
            env,
            shell,
            saved_at_ms,
        } => {
            let json = serde_json::to_string(shell).unwrap_or_default();
            conn.execute(
                "INSERT INTO shell(env, json, saved_at_ms) VALUES(?1, ?2, ?3)
                 ON CONFLICT(env) DO UPDATE SET json = ?2, saved_at_ms = ?3",
                params![env, json, saved_at_ms],
            )?;
            conn.execute(
                "DELETE FROM shell WHERE env NOT IN
                 (SELECT env FROM shell ORDER BY saved_at_ms DESC, rowid DESC LIMIT ?1)",
                params![MAX_SHELLS],
            )?;
        }
        Op::Page { thread_id, page } => {
            let json = serde_json::to_string(page).unwrap_or_default();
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
        Op::DeleteEnv { env, prefix } => {
            // `substr` and not LIKE: the key may hold `%` or `_`.
            conn.execute(
                "DELETE FROM shell WHERE env = ?1
                 OR (?2 AND substr(env, 1, length(?1)) = ?1)",
                params![env, prefix],
            )?;
            conn.execute(
                "DELETE FROM thread_page WHERE json_extract(json, '$.env') = ?1
                 OR (?2 AND substr(json_extract(json, '$.env'), 1, length(?1)) = ?1)",
                params![env, prefix],
            )?;
        }
    }
    Ok(())
}

impl Cache {
    /// Opens (or rebuilds) the cache in `dir`. `None` when no usable file can be had: the client
    /// then runs without a cache.
    pub fn open(dir: &Path) -> Option<Cache> {
        Self::open_with(dir, BUSY_TIMEOUT)
    }

    fn open_with(dir: &Path, busy: std::time::Duration) -> Option<Cache> {
        if let Err(e) = std::fs::create_dir_all(dir) {
            tracing::warn!("cache unavailable: {:?}", e.kind());
            return None;
        }
        let path = dir.join(FILE_NAME);
        let conn = match open_existing(&path, busy) {
            Ok(c) => c,
            Err(Fail::Keep) => {
                tracing::warn!("cache unavailable this session: file busy or unreadable");
                return None;
            }
            Err(Fail::Reset) => {
                if std::fs::metadata(&path).is_ok_and(|m| m.len() > 0) {
                    tracing::info!("cache dropped: unreadable or of another schema version");
                }
                match rebuild(&path, busy) {
                    Ok(c) => c,
                    Err(e) => {
                        tracing::warn!("cache unavailable: {:?}", e.sqlite_error_code());
                        return None;
                    }
                }
            }
        };
        let conn = Arc::new(Mutex::new(conn));
        let (tx, rx) = mpsc::channel::<Op>();
        let writes = Arc::new(AtomicUsize::new(0));
        let worker = {
            let conn = Arc::clone(&conn);
            let writes = Arc::clone(&writes);
            std::thread::Builder::new()
                .name("fondation-cache".into())
                .spawn(move || write_loop(rx, conn, path, busy, writes))
                .ok()?
        };
        Some(Cache {
            conn,
            tx: Some(tx),
            worker: Some(worker),
            writes,
        })
    }

    fn send(&self, op: Op) {
        if let Some(tx) = &self.tx {
            let _ = tx.send(op);
        }
    }

    pub fn put_shell(&self, env: &str, shell: ShellView, saved_at_ms: i64) {
        self.send(Op::Shell {
            env: env.to_string(),
            shell: Box::new(shell),
            saved_at_ms,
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

    /// Removes the shell and the pages saved under `env`.
    pub fn delete_env(&self, env: &str) {
        self.send(Op::DeleteEnv {
            env: env.to_string(),
            prefix: false,
        });
    }

    /// Removes the shell and the pages of every environment whose key starts with `prefix`.
    pub fn delete_env_prefix(&self, prefix: &str) {
        self.send(Op::DeleteEnv {
            env: prefix.to_string(),
            prefix: true,
        });
    }

    /// How much the shells and the pages take, in bytes. 0 when the file cannot be read.
    pub fn bytes(&self) -> u64 {
        lock(&self.conn)
            .query_row(
                "SELECT (SELECT COALESCE(SUM(LENGTH(CAST(json AS BLOB))), 0) FROM shell)
                      + (SELECT COALESCE(SUM(LENGTH(CAST(json AS BLOB))), 0) FROM thread_page)",
                [],
                |r| r.get::<_, i64>(0),
            )
            .map_or(0, |n| n.max(0) as u64)
    }

    /// The shell of `env`, or the most recently saved one when `env` is `None`. Returns the
    /// environment key and the save time with it. An unreadable row is removed.
    pub fn load_shell(&self, env: Option<&str>) -> Option<(String, ShellView, i64)> {
        let conn = lock(&self.conn);
        let row: (String, String, i64) = match env {
            Some(e) => conn
                .query_row(
                    "SELECT env, json, saved_at_ms FROM shell WHERE env = ?1",
                    params![e],
                    |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
                )
                .optional(),
            None => conn
                .query_row(
                    "SELECT env, json, saved_at_ms FROM shell
                     ORDER BY saved_at_ms DESC, rowid DESC LIMIT 1",
                    [],
                    |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
                )
                .optional(),
        }
        .ok()??;
        match serde_json::from_str::<ShellView>(&row.1) {
            Ok(shell) => Some((row.0, shell, row.2)),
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

/// The writer thread: takes what is queued, keeps the last write of each key, applies them.
fn write_loop(
    rx: mpsc::Receiver<Op>,
    conn: Arc<Mutex<Connection>>,
    path: PathBuf,
    busy: std::time::Duration,
    writes: Arc<AtomicUsize>,
) {
    use std::sync::atomic::Ordering::SeqCst;
    let mut recreated = false;
    // Set when a mid-session rebuild failed: the connection has no tables, so every further
    // write would fail and log. One warning, then the queue is drained and dropped.
    let mut disabled = false;
    while let Ok(first) = rx.recv() {
        let mut batch: HashMap<Key, Op> = HashMap::new();
        enqueue(&mut batch, first);
        while let Ok(op) = rx.try_recv() {
            enqueue(&mut batch, op);
        }
        if disabled {
            continue;
        }
        // Deletes of an environment first: what remains of the batch was queued after them.
        let (forgets, others): (Vec<Op>, Vec<Op>) = batch
            .into_values()
            .partition(|op| matches!(op, Op::DeleteEnv { .. }));
        for op in forgets.into_iter().chain(others) {
            writes.fetch_add(1, SeqCst);
            let run = || std::panic::catch_unwind(AssertUnwindSafe(|| apply(&lock(&conn), &op)));
            let mut result = run();
            // Damaged mid-session: start the file over once, then write again.
            if !recreated && matches!(&result, Ok(Err(e)) if is_corrupt(e)) {
                recreated = true;
                let mut guard = lock(&conn);
                if let Ok(mem) = Connection::open_in_memory() {
                    *guard = mem; // closes the old connection first
                }
                match rebuild(&path, busy) {
                    Ok(fresh) => *guard = fresh,
                    Err(e) => {
                        tracing::warn!(
                            "cache rebuild failed, cache writes disabled: {:?}",
                            e.sqlite_error_code()
                        );
                        disabled = true;
                    }
                }
                drop(guard);
                if disabled {
                    break;
                }
                tracing::warn!("cache damaged while running: recreated");
                result = run();
            }
            match result {
                Ok(Ok(())) => {}
                Ok(Err(e)) => {
                    tracing::warn!("cache write failed: {:?}", e.sqlite_error_code());
                }
                Err(_) => tracing::warn!("cache write panicked"),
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

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ffi_types::TimelineKind;
    use std::sync::atomic::Ordering::SeqCst;

    fn shell(name: &str) -> ShellView {
        ShellView {
            environment_name: name.into(),
            projects: vec![],
            active_threads: vec![],
            settled_count: 0,
            ..Default::default()
        }
    }

    fn item(n: u64) -> TimelineItemView {
        TimelineItemView {
            id: format!("i{n}"),
            ordinal: n,
            kind: TimelineKind::User,
            text: "t".into(),
            streaming: false,
            cached: false,
            item_type: "user_message".into(),
            run_id: "r".into(),
            created_at_ms: 1,
            updated_at_ms: 1,
            details: None,
        }
    }

    fn page_count(dir: &Path) -> i64 {
        let db = Connection::open(dir.join(FILE_NAME)).unwrap();
        db.query_row("SELECT count(*) FROM thread_page", [], |r| r.get(0))
            .unwrap()
    }

    /// Polls `cond` until it holds, failing the test after 10 s instead of spinning forever.
    fn wait_until(cond: impl Fn() -> bool) {
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
        while !cond() {
            assert!(std::time::Instant::now() < deadline, "timed out waiting");
            std::thread::sleep(std::time::Duration::from_millis(1));
        }
    }

    fn shell_count(dir: &Path) -> i64 {
        let db = Connection::open(dir.join(FILE_NAME)).unwrap();
        db.query_row("SELECT count(*) FROM shell", [], |r| r.get(0))
            .unwrap()
    }

    #[test]
    fn delete_env_removes_the_shell_and_the_pages_of_that_env_only() {
        let dir = tempfile::tempdir().unwrap();
        {
            let cache = Cache::open(dir.path()).unwrap();
            cache.put_shell("env_a", shell("a"), 1);
            cache.put_page("env_a", "t1", vec![item(1)]);
            cache.put_shell("env_b", shell("b"), 2);
            cache.put_page("env_b", "t2", vec![item(2)]);
            cache.delete_env("env_a");
        } // dropped: the writer finishes what was queued
        assert_eq!(shell_count(dir.path()), 1);
        assert_eq!(page_count(dir.path()), 1);
        let cache = Cache::open(dir.path()).unwrap();
        assert!(cache.load_shell(Some("env_a")).is_none());
        assert!(cache.load_page("env_a", "t1").is_none());
        assert!(cache.load_shell(Some("env_b")).is_some());
        assert!(cache.load_page("env_b", "t2").is_some());
    }

    #[test]
    fn delete_env_prefix_removes_every_machine_of_the_account() {
        let dir = tempfile::tempdir().unwrap();
        {
            let cache = Cache::open(dir.path()).unwrap();
            cache.put_shell("connect:h1", shell("1"), 1);
            cache.put_page("connect:h1", "t1", vec![item(1)]);
            cache.put_shell("connect:h2", shell("2"), 2);
            cache.put_shell("http://lan", shell("lan"), 3);
            cache.put_page("http://lan", "t3", vec![item(3)]);
            cache.delete_env_prefix("connect:");
        }
        let cache = Cache::open(dir.path()).unwrap();
        assert!(cache.load_shell(Some("connect:h1")).is_none());
        assert!(cache.load_shell(Some("connect:h2")).is_none());
        assert!(cache.load_page("connect:h1", "t1").is_none());
        assert!(cache.load_shell(Some("http://lan")).is_some());
        assert!(cache.load_page("http://lan", "t3").is_some());
    }

    #[test]
    fn a_delete_cancels_earlier_queued_writes_but_not_later_ones() {
        let put_shell = |env: &str, at: i64| Op::Shell {
            env: env.into(),
            shell: Box::new(shell(env)),
            saved_at_ms: at,
        };
        let put_page = |env: &str, thread: &str| Op::Page {
            thread_id: thread.into(),
            page: CachedPage {
                env: env.into(),
                items: vec![item(1)],
            },
        };
        let mut batch = HashMap::new();
        enqueue(&mut batch, put_shell("a", 1));
        enqueue(&mut batch, put_page("a", "t1"));
        enqueue(&mut batch, put_shell("b", 2));
        enqueue(
            &mut batch,
            Op::DeleteEnv {
                env: "a".into(),
                prefix: false,
            },
        );
        enqueue(&mut batch, put_shell("a", 3)); // after the delete: it stays
        assert!(!batch.contains_key(&Key::Page("t1".into())));
        assert!(batch.contains_key(&Key::Shell("b".into())));
        assert!(batch.contains_key(&Key::Shell("a".into())));
        assert!(batch.contains_key(&Key::Forget("a".into(), false)));
    }

    const HEADER: &[u8] = b"SQLite format 3\0";

    #[test]
    fn corrupt_file_is_deleted_and_recreated() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join(FILE_NAME);
        std::fs::write(&path, vec![0x5Au8; 4096]).unwrap();
        let cache = Cache::open(dir.path()).expect("recreated");
        cache.put_shell("e", shell("x"), 5);
        drop(cache);
        assert_eq!(&std::fs::read(&path).unwrap()[..16], HEADER);
        let cache = Cache::open(dir.path()).unwrap();
        assert_eq!(cache.load_shell(Some("e")).unwrap().2, 5);
    }

    #[test]
    fn locked_file_is_kept_and_the_client_runs_cacheless() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join(FILE_NAME);
        let cache = Cache::open(dir.path()).unwrap();
        cache.put_shell("e", shell("keep"), 7);
        drop(cache);
        let before = std::fs::read(&path).unwrap();

        let other = Connection::open(&path).unwrap();
        other.execute_batch("BEGIN EXCLUSIVE").unwrap();
        let locked = Cache::open_with(dir.path(), std::time::Duration::from_millis(50));
        assert!(locked.is_none());
        other.execute_batch("ROLLBACK").unwrap();
        drop(other);

        assert_eq!(
            std::fs::read(&path).unwrap(),
            before,
            "healthy cache untouched"
        );
        let cache = Cache::open(dir.path()).unwrap();
        assert_eq!(
            cache.load_shell(Some("e")).unwrap().1.environment_name,
            "keep"
        );
    }

    #[test]
    fn a_burst_of_writes_for_one_key_is_coalesced() {
        let dir = tempfile::tempdir().unwrap();
        let cache = Cache::open(dir.path()).unwrap();
        {
            // The writer is stuck on the lock while the burst queues up.
            let _held = lock(&cache.conn);
            for n in 0..500 {
                cache.put_page("e", "t1", vec![item(n)]);
                cache.put_shell("e", shell(&n.to_string()), n as i64);
            }
        }
        let writes = Arc::clone(&cache.writes);
        let dir_path = dir.path().to_path_buf();
        let last = {
            drop(cache);
            Cache::open(&dir_path).unwrap()
        };
        assert!(writes.load(SeqCst) <= 6, "writes: {}", writes.load(SeqCst));
        assert_eq!(last.load_page("e", "t1").unwrap()[0].ordinal, 499);
        assert_eq!(
            last.load_shell(Some("e")).unwrap().1.environment_name,
            "499"
        );
    }

    #[test]
    fn the_copies_of_every_machine_can_be_measured_and_cleared() {
        let dir = tempfile::tempdir().unwrap();
        let cache = Cache::open(dir.path()).unwrap();
        cache.put_shell("e", shell("one"), 1);
        cache.put_page("connect:x", "t1", vec![item(1)]);
        wait_until(|| cache.writes.load(SeqCst) == 2);
        assert!(cache.bytes() > 20);
        cache.delete_env_prefix("");
        wait_until(|| cache.writes.load(SeqCst) == 3);
        assert_eq!(cache.bytes(), 0);
        assert!(cache.load_shell(None).is_none());
    }

    #[test]
    fn the_last_operation_of_a_key_wins() {
        let dir = tempfile::tempdir().unwrap();
        let cache = Cache::open(dir.path()).unwrap();
        cache.put_page("e", "t1", vec![item(1)]);
        cache.delete_page("t1");
        cache.put_page("e", "t2", vec![item(1)]);
        drop(cache);
        let cache = Cache::open(dir.path()).unwrap();
        assert!(cache.load_page("e", "t1").is_none());
        assert!(cache.load_page("e", "t2").is_some());
    }

    #[test]
    fn only_the_newest_64_pages_are_kept() {
        let dir = tempfile::tempdir().unwrap();
        let cache = Cache::open(dir.path()).unwrap();
        for n in 0..70u64 {
            cache.put_page("e", &format!("t{n}"), vec![item(n)]);
            // One write at a time: the cap applies to what is stored, not to a batch.
            wait_until(|| cache.writes.load(SeqCst) > n as usize);
        }
        drop(cache);
        assert_eq!(page_count(dir.path()), 64);
        let cache = Cache::open(dir.path()).unwrap();
        assert!(cache.load_page("e", "t0").is_none());
        assert!(cache.load_page("e", "t69").is_some());
    }

    #[test]
    fn a_page_of_another_key_is_ignored() {
        let dir = tempfile::tempdir().unwrap();
        let cache = Cache::open(dir.path()).unwrap();
        cache.put_page("daemon-a", "t1", vec![item(1)]);
        drop(cache);
        let cache = Cache::open(dir.path()).unwrap();
        assert!(cache.load_page("daemon-b", "t1").is_none());
        assert!(cache.load_page("daemon-a", "t1").is_some());
    }

    #[test]
    fn a_file_damaged_while_running_is_recreated_once() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join(FILE_NAME);
        let cache = Cache::open(dir.path()).unwrap();
        cache.put_shell("e", shell("a"), 1);
        wait_until(|| !(cache.writes.load(SeqCst) < 1));
        std::fs::write(&path, vec![0x5Au8; 8192]).unwrap();
        cache.put_shell("e", shell("b"), 2);
        drop(cache);
        let cache = Cache::open(dir.path()).unwrap();
        assert_eq!(cache.load_shell(Some("e")).unwrap().1.environment_name, "b");
    }

    #[test]
    fn a_version_1_file_without_tables_is_rebuilt() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join(FILE_NAME);
        {
            let c = Connection::open(&path).unwrap();
            c.pragma_update(None, "user_version", SCHEMA_VERSION)
                .unwrap();
            c.execute_batch("CREATE TABLE other(x)").unwrap();
        }
        assert!(matches!(
            open_existing(&path, std::time::Duration::from_millis(50)),
            Err(Fail::Reset)
        ));
        let cache = Cache::open(dir.path()).expect("rebuilt");
        cache.put_shell("e", shell("x"), 3);
        drop(cache);
        let cache = Cache::open(dir.path()).unwrap();
        assert_eq!(cache.load_shell(Some("e")).unwrap().2, 3);
    }

    #[test]
    fn other_sql_errors_keep_the_file() {
        let e = rusqlite::Error::SqliteFailure(
            rusqlite::ffi::Error::new(rusqlite::ffi::SQLITE_ERROR),
            None,
        );
        assert!(matches!(classify(&e), Fail::Keep));
    }

    #[cfg(unix)]
    #[test]
    fn a_failed_rebuild_disables_further_writes() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join(FILE_NAME);
        let cache = Cache::open(dir.path()).unwrap();
        cache.put_shell("e", shell("a"), 1);
        // Wait until the first write is really on disk (the counter moves before the write).
        wait_until(|| cache.load_shell(Some("e")).is_some());
        // Damage the file, and make the directory read-only so the rebuild cannot delete it.
        std::fs::write(&path, vec![0x5Au8; 8192]).unwrap();
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o500)).unwrap();
        let probe = std::fs::File::create(dir.path().join("probe"));
        if probe.is_ok() {
            // Running as root: permissions do not apply, nothing to prove here.
            std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
            return;
        }
        cache.put_shell("e", shell("b"), 2);
        wait_until(|| !(cache.writes.load(SeqCst) < 2));
        // Give the writer time to finish the failed rebuild, then queue more.
        std::thread::sleep(std::time::Duration::from_millis(200));
        for n in 3..6 {
            cache.put_shell("e", shell("c"), n);
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
        assert_eq!(
            cache.writes.load(SeqCst),
            2,
            "writes are skipped once disabled"
        );
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    }
}
