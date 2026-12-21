//! The SQLite store: writes with supersede and dedup, review, edits, hard delete, keyword and
//! vector lookups.

use std::path::Path;

use parking_lot::Mutex;
use rusqlite::{Connection, OptionalExtension, Row, params, params_from_iter};
use serde::{Deserialize, Serialize};

use crate::text::{clean_text, normalize_subject, normalize_text};
use crate::{
    EMBEDDING_DIMS, Kind, Memory, MemoryError, MemoryPatch, NewMemory, Result, Scope, Status,
    schema,
};

const COLUMNS: &str = "id, scope, kind, text, subject, source, status, valid_from, valid_to, \
    superseded_by, pinned, confidence, sensitivity, created_at, updated_at, last_used_at, use_count";

pub struct MemoryStore {
    conn: Mutex<Connection>,
}

/// What a write did.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AddOutcome {
    pub memory: Memory,
    /// The live memory this one replaced (same scope and subject).
    pub superseded: Option<String>,
    /// The write matched an existing memory: nothing new was stored.
    pub duplicate: bool,
}

/// Which memories a list returns.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct ListFilter {
    /// Exact scope (`project:abc`) or a prefix ending in `:` (`project:`).
    pub scope: Option<String>,
    pub status: Option<Status>,
    pub kind: Option<Kind>,
    /// Superseded and forgotten memories too.
    pub include_history: bool,
    /// Keyword search (FTS5).
    pub query: Option<String>,
    pub limit: Option<usize>,
}

fn row_memory(r: &Row<'_>) -> rusqlite::Result<Memory> {
    let kind: String = r.get(2)?;
    let status: String = r.get(6)?;
    Ok(Memory {
        id: r.get(0)?,
        scope: r.get(1)?,
        kind: Kind::parse(&kind).unwrap_or(Kind::Semantic),
        text: r.get(3)?,
        subject: r.get(4)?,
        source: r.get(5)?,
        status: Status::parse(&status).unwrap_or(Status::Pending),
        valid_from: r.get(7)?,
        valid_to: r.get(8)?,
        superseded_by: r.get(9)?,
        pinned: r.get::<_, i64>(10)? != 0,
        confidence: r.get::<_, f64>(11)? as f32,
        sensitivity: r.get(12)?,
        created_at: r.get(13)?,
        updated_at: r.get(14)?,
        last_used_at: r.get(15)?,
        use_count: r.get::<_, i64>(16)?.max(0) as u32,
    })
}

fn new_id() -> String {
    format!("mem_{}", uuid::Uuid::now_v7().simple())
}

fn vec_blob(v: &[f32]) -> Vec<u8> {
    v.iter().flat_map(|x| x.to_le_bytes()).collect()
}

impl MemoryStore {
    pub fn open(path: &Path) -> Result<Self> {
        if let Some(dir) = path.parent() {
            let _ = std::fs::create_dir_all(dir);
        }
        let conn = Connection::open(path)?;
        Self::init(conn)
    }

    pub fn open_in_memory() -> Result<Self> {
        Self::init(Connection::open_in_memory()?)
    }

    fn init(conn: Connection) -> Result<Self> {
        schema::load_vec(&conn)?;
        schema::migrate(&conn)?;
        Ok(Self {
            conn: Mutex::new(conn),
        })
    }

    pub fn get(&self, id: &str) -> Result<Memory> {
        let c = self.conn.lock();
        get_in(&c, id)?.ok_or(MemoryError::NotFound)
    }

    /// Writes a memory: same text in the same scope is a duplicate; a new active memory on the
    /// subject of a live one supersedes it, unless the live one is the user's and the writer is
    /// not (then the new one waits in Pending).
    pub fn add(&self, m: NewMemory, now: i64) -> Result<AddOutcome> {
        let scope = Scope::parse(&m.scope)
            .ok_or_else(|| MemoryError::Invalid(format!("Unknown scope: {}", m.scope)))?
            .key();
        let text = clean_text(&m.text);
        if text.is_empty() {
            return Err(MemoryError::Invalid("A memory needs a text.".into()));
        }
        let subject = normalize_subject(&m.subject);
        let mut c = self.conn.lock();
        let tx = c.transaction()?;
        if let Some(key) = m.import_key.as_deref() {
            let found: Option<String> = tx
                .query_row(
                    "SELECT id FROM memories WHERE import_key = ?1",
                    [key],
                    |r| r.get(0),
                )
                .optional()?;
            if let Some(id) = found {
                let memory = get_in(&tx, &id)?.ok_or(MemoryError::NotFound)?;
                return Ok(AddOutcome {
                    memory,
                    superseded: None,
                    duplicate: true,
                });
            }
        }
        // Same text already live in this scope (pending, active or declined).
        let norm = normalize_text(&text);
        let same: Option<Memory> = {
            let mut st = tx.prepare(&format!(
                "SELECT {COLUMNS} FROM memories WHERE scope = ?1 AND valid_to IS NULL"
            ))?;
            let rows = st.query_map([&scope], row_memory)?;
            let mut found = None;
            for r in rows {
                let r = r?;
                if normalize_text(&r.text) == norm {
                    found = Some(r);
                    break;
                }
            }
            found
        };
        if let Some(existing) = same {
            // The user saying it again confirms a pending one.
            if m.source == "user" && existing.status == Status::Pending {
                tx.execute(
                    "UPDATE memories SET status = 'active', updated_at = ?2 WHERE id = ?1",
                    params![existing.id, now],
                )?;
            }
            let memory = get_in(&tx, &existing.id)?.ok_or(MemoryError::NotFound)?;
            tx.commit()?;
            return Ok(AddOutcome {
                memory,
                superseded: None,
                duplicate: true,
            });
        }
        let mut status = m.status;
        let live = if subject.is_empty() {
            None
        } else {
            live_on_subject(&tx, &scope, &subject, None)?
        };
        if status == Status::Active
            && m.source != "user"
            && live.as_ref().is_some_and(Memory::written_by_user)
        {
            status = Status::Pending;
        }
        let id = new_id();
        let confidence = if m.source == "user" {
            1.0
        } else {
            m.confidence.clamp(0.0, 1.0)
        };
        tx.execute(
            "INSERT INTO memories (id, scope, kind, text, subject, source, status, valid_from, \
             pinned, confidence, created_at, updated_at, import_key) \
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?8, ?8, ?11)",
            params![
                id,
                scope,
                m.kind.as_str(),
                text,
                subject,
                m.source,
                status.as_str(),
                now,
                m.pinned as i64,
                f64::from(confidence),
                m.import_key,
            ],
        )?;
        let mut superseded = None;
        if status == Status::Active
            && let Some(old) = live
        {
            supersede(&tx, &old.id, &id, now)?;
            superseded = Some(old.id);
        }
        let memory = get_in(&tx, &id)?.ok_or(MemoryError::NotFound)?;
        tx.commit()?;
        Ok(AddOutcome {
            memory,
            superseded,
            duplicate: false,
        })
    }

    /// Pending to active: it supersedes the live memory on its subject.
    pub fn approve(&self, id: &str, now: i64) -> Result<AddOutcome> {
        let mut c = self.conn.lock();
        let tx = c.transaction()?;
        let m = get_in(&tx, id)?.ok_or(MemoryError::NotFound)?;
        tx.execute(
            "UPDATE memories SET status = 'active', valid_from = ?2, updated_at = ?2, \
             valid_to = NULL, superseded_by = NULL WHERE id = ?1",
            params![id, now],
        )?;
        let mut superseded = None;
        if !m.subject.is_empty()
            && let Some(old) = live_on_subject(&tx, &m.scope, &m.subject, Some(id))?
        {
            supersede(&tx, &old.id, id, now)?;
            superseded = Some(old.id);
        }
        let memory = get_in(&tx, id)?.ok_or(MemoryError::NotFound)?;
        tx.commit()?;
        Ok(AddOutcome {
            memory,
            superseded,
            duplicate: false,
        })
    }

    pub fn reject(&self, id: &str, now: i64) -> Result<Memory> {
        let c = self.conn.lock();
        let n = c.execute(
            "UPDATE memories SET status = 'rejected', updated_at = ?2 WHERE id = ?1",
            params![id, now],
        )?;
        if n == 0 {
            return Err(MemoryError::NotFound);
        }
        get_in(&c, id)?.ok_or(MemoryError::NotFound)
    }

    /// An edit of the user: it becomes the user's memory (confidence 1, active).
    pub fn update(&self, id: &str, p: &MemoryPatch, now: i64) -> Result<Memory> {
        let mut c = self.conn.lock();
        let tx = c.transaction()?;
        let mut m = get_in(&tx, id)?.ok_or(MemoryError::NotFound)?;
        let mut text_changed = false;
        if let Some(t) = &p.text {
            let t = clean_text(t);
            if t.is_empty() {
                return Err(MemoryError::Invalid("A memory needs a text.".into()));
            }
            text_changed = t != m.text;
            m.text = t;
        }
        if let Some(s) = &p.scope {
            m.scope = Scope::parse(s)
                .ok_or_else(|| MemoryError::Invalid(format!("Unknown scope: {s}")))?
                .key();
        }
        if let Some(k) = p.kind {
            m.kind = k;
        }
        if let Some(s) = &p.subject {
            m.subject = normalize_subject(s);
        }
        if let Some(pin) = p.pinned {
            m.pinned = pin;
        }
        let only_pin =
            p.text.is_none() && p.scope.is_none() && p.kind.is_none() && p.subject.is_none();
        let source = if only_pin {
            m.source.clone()
        } else {
            "user".to_string()
        };
        tx.execute(
            "UPDATE memories SET text = ?2, scope = ?3, kind = ?4, subject = ?5, pinned = ?6, \
             source = ?7, confidence = CASE WHEN ?7 = 'user' THEN 1 ELSE confidence END, \
             updated_at = ?8, embedded = CASE WHEN ?9 THEN 0 ELSE embedded END WHERE id = ?1",
            params![
                id,
                m.text,
                m.scope,
                m.kind.as_str(),
                m.subject,
                m.pinned as i64,
                source,
                now,
                text_changed,
            ],
        )?;
        if text_changed {
            tx.execute(
                "DELETE FROM memories_vec WHERE rowid = (SELECT rowid FROM memories WHERE id = ?1)",
                [id],
            )?;
        }
        if m.status == Status::Active
            && m.valid_to.is_none()
            && !m.subject.is_empty()
            && let Some(old) = live_on_subject(&tx, &m.scope, &m.subject, Some(id))?
        {
            supersede(&tx, &old.id, id, now)?;
        }
        let out = get_in(&tx, id)?.ok_or(MemoryError::NotFound)?;
        tx.commit()?;
        Ok(out)
    }

    /// An agent marks a memory no longer true: closed, kept in the history.
    pub fn forget(&self, id: &str, now: i64) -> Result<Memory> {
        let c = self.conn.lock();
        let n = c.execute(
            "UPDATE memories SET valid_to = ?2, updated_at = ?2 WHERE id = ?1 AND valid_to IS NULL",
            params![id, now],
        )?;
        if n == 0 && get_in(&c, id)?.is_none() {
            return Err(MemoryError::NotFound);
        }
        get_in(&c, id)?.ok_or(MemoryError::NotFound)
    }

    /// Hard delete: the row, its FTS entry (trigger) and its vector.
    pub fn delete(&self, id: &str) -> Result<()> {
        let mut c = self.conn.lock();
        let tx = c.transaction()?;
        let rowid: Option<i64> = tx
            .query_row("SELECT rowid FROM memories WHERE id = ?1", [id], |r| {
                r.get(0)
            })
            .optional()?;
        let Some(rowid) = rowid else {
            return Err(MemoryError::NotFound);
        };
        tx.execute("DELETE FROM memories_vec WHERE rowid = ?1", [rowid])?;
        tx.execute("DELETE FROM memories WHERE rowid = ?1", [rowid])?;
        tx.execute(
            "UPDATE memories SET superseded_by = NULL WHERE superseded_by = ?1",
            [id],
        )?;
        tx.commit()?;
        Ok(())
    }

    /// Deletes every memory of a scope ("Forget everything in this project"). Returns the count.
    pub fn delete_scope(&self, scope: &str) -> Result<usize> {
        let ids: Vec<String> = {
            let c = self.conn.lock();
            let mut st = c.prepare("SELECT id FROM memories WHERE scope = ?1")?;
            st.query_map([scope], |r| r.get(0))?
                .collect::<rusqlite::Result<_>>()?
        };
        for id in &ids {
            self.delete(id)?;
        }
        Ok(ids.len())
    }

    pub fn list(&self, f: &ListFilter) -> Result<Vec<Memory>> {
        let c = self.conn.lock();
        let mut sql = format!("SELECT {COLUMNS} FROM memories m WHERE 1 = 1");
        let mut args: Vec<String> = Vec::new();
        if let Some(q) = f.query.as_deref().and_then(crate::text::fts_query) {
            args.push(q);
            sql.push_str(&format!(
                " AND m.rowid IN (SELECT rowid FROM memories_fts WHERE memories_fts MATCH ?{})",
                args.len()
            ));
        }
        if let Some(s) = f.scope.as_deref().filter(|s| !s.is_empty()) {
            if let Some(prefix) = s.strip_suffix(':') {
                args.push(format!("{prefix}:%"));
                sql.push_str(&format!(" AND m.scope LIKE ?{}", args.len()));
            } else {
                args.push(s.to_string());
                sql.push_str(&format!(" AND m.scope = ?{}", args.len()));
            }
        }
        if let Some(s) = f.status {
            args.push(s.as_str().into());
            sql.push_str(&format!(" AND m.status = ?{}", args.len()));
        }
        if let Some(k) = f.kind {
            args.push(k.as_str().into());
            sql.push_str(&format!(" AND m.kind = ?{}", args.len()));
        }
        if !f.include_history {
            sql.push_str(" AND m.valid_to IS NULL");
        }
        sql.push_str(&format!(
            " ORDER BY m.pinned DESC, m.updated_at DESC LIMIT {}",
            f.limit.unwrap_or(500).clamp(1, 5000)
        ));
        let mut st = c.prepare(&sql)?;
        let rows = st.query_map(params_from_iter(args.iter()), row_memory)?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    /// The memory and every other one on its subject in its scope, newest first.
    pub fn history(&self, id: &str) -> Result<Vec<Memory>> {
        let c = self.conn.lock();
        let m = get_in(&c, id)?.ok_or(MemoryError::NotFound)?;
        if m.subject.is_empty() {
            return Ok(vec![m]);
        }
        let mut st = c.prepare(&format!(
            "SELECT {COLUMNS} FROM memories WHERE scope = ?1 AND subject = ?2 \
             AND status != 'rejected' ORDER BY valid_from DESC"
        ))?;
        let rows = st.query_map(params![m.scope, m.subject], row_memory)?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    /// Live active memories in these scopes that the user pinned.
    pub fn pinned(&self, scopes: &[String]) -> Result<Vec<Memory>> {
        if scopes.is_empty() {
            return Ok(Vec::new());
        }
        let c = self.conn.lock();
        let marks = (1..=scopes.len())
            .map(|i| format!("?{i}"))
            .collect::<Vec<_>>()
            .join(",");
        let mut st = c.prepare(&format!(
            "SELECT {COLUMNS} FROM memories WHERE pinned = 1 AND status = 'active' \
             AND valid_to IS NULL AND scope IN ({marks}) ORDER BY updated_at DESC"
        ))?;
        let rows = st.query_map(params_from_iter(scopes.iter()), row_memory)?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    /// Keyword lookup among live active memories of these scopes, best first.
    pub fn keyword(&self, query: &str, scopes: &[String], k: usize) -> Result<Vec<String>> {
        let Some(q) = crate::text::fts_query(query) else {
            return Ok(Vec::new());
        };
        if scopes.is_empty() {
            return Ok(Vec::new());
        }
        let c = self.conn.lock();
        let marks = (0..scopes.len())
            .map(|i| format!("?{}", i + 2))
            .collect::<Vec<_>>()
            .join(",");
        let mut st = c.prepare(&format!(
            "SELECT m.id FROM memories_fts f JOIN memories m ON m.rowid = f.rowid \
             WHERE memories_fts MATCH ?1 AND m.status = 'active' AND m.valid_to IS NULL \
             AND m.scope IN ({marks}) ORDER BY bm25(memories_fts) LIMIT {}",
            k.clamp(1, 200)
        ))?;
        let mut args = vec![q];
        args.extend(scopes.iter().cloned());
        let rows = st.query_map(params_from_iter(args.iter()), |r| r.get(0))?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    /// Nearest memories to an embedding (cosine distance), any status; the caller filters.
    pub fn nearest(&self, embedding: &[f32], k: usize) -> Result<Vec<(String, f32)>> {
        if embedding.len() != EMBEDDING_DIMS {
            return Ok(Vec::new());
        }
        let c = self.conn.lock();
        let mut st = c.prepare(
            "SELECT m.id, v.distance FROM (SELECT rowid, distance FROM memories_vec \
             WHERE embedding MATCH ?1 AND k = ?2) v JOIN memories m ON m.rowid = v.rowid \
             ORDER BY v.distance",
        )?;
        let rows = st.query_map(params![vec_blob(embedding), k.clamp(1, 500) as i64], |r| {
            Ok((r.get::<_, String>(0)?, r.get::<_, f64>(1)? as f32))
        })?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    pub fn set_embedding(&self, id: &str, embedding: &[f32]) -> Result<()> {
        if embedding.len() != EMBEDDING_DIMS {
            return Err(MemoryError::Invalid("Embedding of the wrong size.".into()));
        }
        let mut c = self.conn.lock();
        let tx = c.transaction()?;
        let rowid: Option<i64> = tx
            .query_row("SELECT rowid FROM memories WHERE id = ?1", [id], |r| {
                r.get(0)
            })
            .optional()?;
        let Some(rowid) = rowid else {
            return Err(MemoryError::NotFound);
        };
        tx.execute("DELETE FROM memories_vec WHERE rowid = ?1", [rowid])?;
        tx.execute(
            "INSERT INTO memories_vec (rowid, embedding) VALUES (?1, ?2)",
            params![rowid, vec_blob(embedding)],
        )?;
        tx.execute("UPDATE memories SET embedded = 1 WHERE rowid = ?1", [rowid])?;
        tx.commit()?;
        Ok(())
    }

    /// Memories still without a vector (written before the model was ready, or edited).
    pub fn unembedded(&self, limit: usize) -> Result<Vec<(String, String)>> {
        let c = self.conn.lock();
        let mut st = c.prepare(&format!(
            "SELECT id, text FROM memories WHERE embedded = 0 AND status != 'rejected' \
             ORDER BY updated_at DESC LIMIT {}",
            limit.clamp(1, 1000)
        ))?;
        let rows = st.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    /// Counts injections: ranking and cleanup.
    pub fn touch_used(&self, ids: &[String], now: i64) -> Result<()> {
        let c = self.conn.lock();
        for id in ids {
            c.execute(
                "UPDATE memories SET last_used_at = ?2, use_count = use_count + 1 WHERE id = ?1",
                params![id, now],
            )?;
        }
        Ok(())
    }

    /// Every memory, for the encrypted backup and the JSON export.
    pub fn export_all(&self) -> Result<Vec<Memory>> {
        self.list(&ListFilter {
            include_history: true,
            limit: Some(5000),
            ..Default::default()
        })
    }

    /// Restores memories from a backup: unknown ids are inserted, known ones left alone.
    /// Returns how many were added.
    pub fn restore(&self, memories: &[Memory]) -> Result<usize> {
        let mut c = self.conn.lock();
        let tx = c.transaction()?;
        let mut added = 0;
        for m in memories {
            let n = tx.execute(
                "INSERT OR IGNORE INTO memories (id, scope, kind, text, subject, source, status, \
                 valid_from, valid_to, superseded_by, pinned, confidence, sensitivity, \
                 created_at, updated_at, last_used_at, use_count) \
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17)",
                params![
                    m.id,
                    m.scope,
                    m.kind.as_str(),
                    m.text,
                    m.subject,
                    m.source,
                    m.status.as_str(),
                    m.valid_from,
                    m.valid_to,
                    m.superseded_by,
                    m.pinned as i64,
                    f64::from(m.confidence),
                    m.sensitivity,
                    m.created_at,
                    m.updated_at,
                    m.last_used_at,
                    i64::from(m.use_count),
                ],
            )?;
            added += n;
        }
        tx.commit()?;
        Ok(added)
    }

    /// An import already wrote this key (idempotent imports).
    pub fn has_import_key(&self, key: &str) -> Result<bool> {
        let c = self.conn.lock();
        Ok(c.query_row(
            "SELECT 1 FROM memories WHERE import_key = ?1",
            [key],
            |_| Ok(()),
        )
        .optional()?
        .is_some())
    }

    /// Every scope that holds a memory (search across all of them on the Memory page).
    pub fn scopes(&self) -> Result<Vec<String>> {
        let c = self.conn.lock();
        let mut st = c.prepare("SELECT DISTINCT scope FROM memories")?;
        let rows = st.query_map([], |r| r.get(0))?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    /// Live counts by status (Memory page badges).
    pub fn counts(&self) -> Result<(u32, u32)> {
        let c = self.conn.lock();
        let q = |s: &str| -> rusqlite::Result<u32> {
            c.query_row(
                "SELECT COUNT(*) FROM memories WHERE status = ?1 AND valid_to IS NULL",
                [s],
                |r| r.get::<_, i64>(0).map(|n| n as u32),
            )
        };
        Ok((q("active")?, q("pending")?))
    }
}

fn get_in(c: &Connection, id: &str) -> Result<Option<Memory>> {
    Ok(c.query_row(
        &format!("SELECT {COLUMNS} FROM memories WHERE id = ?1"),
        [id],
        row_memory,
    )
    .optional()?)
}

fn live_on_subject(
    c: &Connection,
    scope: &str,
    subject: &str,
    except: Option<&str>,
) -> Result<Option<Memory>> {
    Ok(c.query_row(
        &format!(
            "SELECT {COLUMNS} FROM memories WHERE scope = ?1 AND subject = ?2 \
                 AND status = 'active' AND valid_to IS NULL AND id != ?3 \
                 ORDER BY valid_from DESC LIMIT 1"
        ),
        params![scope, subject, except.unwrap_or("")],
        row_memory,
    )
    .optional()?)
}

fn supersede(c: &Connection, old: &str, new: &str, now: i64) -> Result<()> {
    c.execute(
        "UPDATE memories SET valid_to = ?3, superseded_by = ?2, updated_at = ?3 WHERE id = ?1",
        params![old, new, now],
    )?;
    Ok(())
}
