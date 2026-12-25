//! The SQLite store: writes with supersede and dedup, review, edits, hard delete, keyword and
//! vector lookups.

use std::path::Path;
use std::sync::OnceLock;

use parking_lot::Mutex;
use rusqlite::{Connection, OptionalExtension, Row, params, params_from_iter};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::text::{clean_text, normalize_subject, normalize_text, subject_key};
use crate::{
    EMBEDDING_DIMS, Kind, Memory, MemoryError, MemoryPatch, NewMemory, Result, Scope, Status,
    guard, schema,
};

const COLUMNS: &str = "id, scope, kind, text, subject, source, status, valid_from, valid_to, \
    superseded_by, pinned, confidence, sensitivity, created_at, updated_at, last_used_at, use_count, \
    replaces, hidden_at";

pub struct MemoryStore {
    pub(crate) conn: Mutex<Connection>,
    on_change: OnceLock<Box<dyn Fn() + Send + Sync>>,
}

/// What a write did.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AddOutcome {
    pub memory: Memory,
    /// The live memory this one replaced (same scope and subject, or named by the writer).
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
    /// Only the memories the nightly pass hid.
    pub hidden: bool,
    /// Only the memories that were true once: replaced, or marked no longer true.
    pub closed: bool,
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
        replaces: r.get(17)?,
        hidden_at: r.get(18)?,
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
            on_change: OnceLock::new(),
        })
    }

    /// Called after every change a list of memories can show; a use is not one. It runs on the
    /// writing thread and must not call the store. The first one set stays.
    pub fn on_change(&self, f: impl Fn() + Send + Sync + 'static) {
        let _ = self.on_change.set(Box::new(f));
    }

    pub(crate) fn changed(&self) {
        if let Some(f) = self.on_change.get() {
            f();
        }
    }

    pub fn get(&self, id: &str) -> Result<Memory> {
        let c = self.conn.lock();
        get_in(&c, id)?.ok_or(MemoryError::NotFound)
    }

    /// Writes a memory. The same text in the same scope is not stored twice. A new active memory
    /// closes the live ones on its subject and the one it names in `replaces`, unless one of
    /// them is the user's and the writer is not (then the new one waits in Pending).
    pub fn add(&self, m: NewMemory, now: i64) -> Result<AddOutcome> {
        let scope = Scope::parse(&m.scope)
            .ok_or_else(|| MemoryError::Invalid(format!("Unknown scope: {}", m.scope)))?
            .key();
        let text = clean_text(&m.text);
        if text.is_empty() {
            return Err(MemoryError::Invalid("A memory needs a text.".into()));
        }
        no_secret(&m.subject, &text)?;
        let by_user = m.source == "user";
        let mut subject = normalize_subject(&m.subject);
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
                return duplicate(&tx, &id);
            }
            if was_deleted(&tx, key)? || was_deleted(&tx, &text_key(&scope, &text))? {
                return Err(MemoryError::Invalid("This memory was deleted.".into()));
            }
        }
        let target = match m.replaces.as_deref() {
            Some(id) => Some(get_in(&tx, id)?.ok_or(MemoryError::NotFound)?),
            None => None,
        };
        // A correction keeps the subject of what it corrects, so the next one finds it.
        if let Some(t) = &target
            && t.scope == scope
            && !t.subject.is_empty()
        {
            subject = t.subject.clone();
        }
        // The subject comes first: what this write replaces is known before any dedup.
        let mut closes = live_on_subject(&tx, &scope, &subject, "")?;
        if let Some(t) = target
            && t.is_live()
            && t.status != Status::Rejected
            && closes.iter().all(|o| o.id != t.id)
        {
            closes.push(t);
        }
        let mut same = same_text(&tx, &scope, &text)?;
        // A pending copy brings what it was written to replace.
        for p in same.iter().filter(|x| x.status == Status::Pending) {
            closes.extend(live_on_subject(&tx, &scope, &p.subject, "")?);
            if let Some(named) = p.replaces.as_deref()
                && let Some(old) = get_in(&tx, named)?
                && old.is_live()
                && old.status == Status::Active
            {
                closes.push(old);
            }
        }
        // The most settled one speaks for the others: active, then pending, then declined.
        same.sort_by_key(|x| match x.status {
            Status::Active => 0,
            Status::Pending => 1,
            Status::Rejected => 2,
        });
        closes.retain(|o| same.iter().all(|x| x.id != o.id));
        let protected = !by_user && closes.iter().any(Memory::written_by_user);

        if let Some(known) = same.first() {
            // A proposal adds nothing to a text already there, but what it corrects; and an agent
            // does not bring back what the user declined.
            let new_link = m.replaces.is_some() && !closes.is_empty();
            if !by_user
                && (known.status == Status::Rejected
                    || (m.status != Status::Active
                        && !(new_link && known.status == Status::Active)))
            {
                let known = known.clone();
                return said_again(tx, &known, m.replaces.as_deref());
            }
            // The user's memory stands in the way, or it is a proposal: the change waits.
            if protected || m.status != Status::Active {
                if let Some(p) = same.iter().find(|x| x.status == Status::Pending) {
                    let known = p.clone();
                    return said_again(tx, &known, m.replaces.as_deref());
                }
            } else {
                // Said again: this one is true now, whatever stood on its subject.
                let id = known.id.clone();
                if by_user {
                    tx.execute(
                        "UPDATE memories SET source = 'user', confidence = 1, \
                         pinned = MAX(pinned, ?2) WHERE id = ?1",
                        params![id, m.pinned as i64],
                    )?;
                }
                if !subject.is_empty() && (by_user || !known.written_by_user()) {
                    tx.execute(
                        "UPDATE memories SET subject = ?2 WHERE id = ?1 AND subject != ?2",
                        params![id, subject],
                    )?;
                }
                tx.execute(
                    "UPDATE memories SET updated_at = ?2, hidden_at = NULL, \
                     valid_from = CASE WHEN status = 'active' THEN valid_from ELSE ?2 END, \
                     status = 'active' WHERE id = ?1",
                    params![id, now],
                )?;
                for old in &closes {
                    supersede(&tx, &old.id, &id, now)?;
                }
                let memory = get_in(&tx, &id)?.ok_or(MemoryError::NotFound)?;
                tx.commit()?;
                self.changed();
                return Ok(AddOutcome {
                    memory,
                    superseded: closes.first().map(|o| o.id.clone()),
                    duplicate: true,
                });
            }
        }

        let status = if protected && m.status == Status::Active {
            Status::Pending
        } else {
            m.status
        };
        // The page shows what an approval closes, the one on its subject too.
        let replaces = m.replaces.or_else(|| {
            (status == Status::Pending)
                .then(|| closes.first().map(|o| o.id.clone()))
                .flatten()
        });
        let id = new_id();
        let confidence = if by_user {
            1.0
        } else {
            m.confidence.clamp(0.0, 1.0)
        };
        tx.execute(
            "INSERT INTO memories (id, scope, kind, text, subject, source, status, valid_from, \
             pinned, confidence, created_at, updated_at, import_key, replaces, import_path) \
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?8, ?8, ?11, ?12, ?13)",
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
                replaces,
                m.import_path,
            ],
        )?;
        let mut superseded = None;
        if status == Status::Active {
            for old in &closes {
                supersede(&tx, &old.id, &id, now)?;
            }
            superseded = closes.first().map(|o| o.id.clone());
        }
        let memory = get_in(&tx, &id)?.ok_or(MemoryError::NotFound)?;
        tx.commit()?;
        self.changed();
        Ok(AddOutcome {
            memory,
            superseded,
            duplicate: false,
        })
    }

    /// Pending to active: it closes the live memories on its subject, the one it was written to
    /// replace and any other copy of its text. A closed memory comes back the same way, and
    /// closes the one that took its place; its file no longer decides about it.
    pub fn approve(&self, id: &str, now: i64) -> Result<AddOutcome> {
        let mut c = self.conn.lock();
        let tx = c.transaction()?;
        let m = get_in(&tx, id)?.ok_or(MemoryError::NotFound)?;
        no_secret(&m.subject, &m.text)?;
        tx.execute(
            "UPDATE memories SET status = 'active', valid_from = ?2, updated_at = ?2, \
             import_path = CASE WHEN valid_to IS NULL THEN import_path END, \
             valid_to = NULL, superseded_by = NULL, hidden_at = NULL WHERE id = ?1",
            params![id, now],
        )?;
        let mut closes = closed_by_in(&tx, &m)?;
        closes.extend(
            same_text(&tx, &m.scope, &m.text)?
                .into_iter()
                .filter(|x| x.id != id),
        );
        for old in &closes {
            supersede(&tx, &old.id, id, now)?;
        }
        let memory = get_in(&tx, id)?.ok_or(MemoryError::NotFound)?;
        tx.commit()?;
        self.changed();
        Ok(AddOutcome {
            memory,
            superseded: closes.first().map(|o| o.id.clone()),
            duplicate: false,
        })
    }

    /// What the approval of this memory closes, newest first: the live memories on its subject and
    /// the one it was written to replace.
    pub fn closed_by(&self, id: &str) -> Result<Vec<Memory>> {
        let c = self.conn.lock();
        let m = get_in(&c, id)?.ok_or(MemoryError::NotFound)?;
        closed_by_in(&c, &m)
    }

    /// The live memory that took the place of a closed one.
    pub fn successor(&self, m: &Memory) -> Result<Option<Memory>> {
        successor_in(&self.conn.lock(), m)
    }

    /// Active to Pending: no agent reads it until the person approves it.
    pub fn hold(&self, id: &str, now: i64) -> Result<Memory> {
        let c = self.conn.lock();
        c.execute(
            "UPDATE memories SET status = 'pending', updated_at = ?2 \
             WHERE id = ?1 AND status = 'active'",
            params![id, now],
        )?;
        self.changed();
        get_in(&c, id)?.ok_or(MemoryError::NotFound)
    }

    /// Active memories that hold a secret, written before the check existed: back to Pending,
    /// where no agent reads them and where the person rewords or deletes them. Returns the count.
    pub fn set_secrets_aside(&self, now: i64) -> Result<usize> {
        let mut c = self.conn.lock();
        let tx = c.transaction()?;
        let found: Vec<String> = {
            let mut st = tx.prepare(
                "SELECT id, subject, text FROM memories WHERE status = 'active' \
                 AND valid_to IS NULL",
            )?;
            let rows = st.query_map([], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, String>(2)?,
                ))
            })?;
            rows.collect::<rusqlite::Result<Vec<_>>>()?
                .into_iter()
                .filter(|(_, subject, text)| guard::secret_in(subject, text))
                .map(|(id, _, _)| id)
                .collect()
        };
        for id in &found {
            tx.execute(
                "UPDATE memories SET status = 'pending', hidden_at = NULL, updated_at = ?2 \
                 WHERE id = ?1",
                params![id, now],
            )?;
        }
        tx.commit()?;
        Ok(found.len())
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
        self.changed();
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
        // A pin or a new scope says nothing new: what is already there can still be changed.
        if p.text.is_some() || p.subject.is_some() {
            no_secret(p.subject.as_deref().unwrap_or(&m.subject), &m.text)?;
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
             updated_at = ?8, hidden_at = NULL, embedded = CASE WHEN ?9 THEN 0 ELSE embedded END WHERE id = ?1",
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
        if m.status == Status::Active && m.valid_to.is_none() {
            for old in live_on_subject(&tx, &m.scope, &m.subject, id)? {
                supersede(&tx, &old.id, id, now)?;
            }
        }
        let out = get_in(&tx, id)?.ok_or(MemoryError::NotFound)?;
        tx.commit()?;
        self.changed();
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
        self.changed();
        get_in(&c, id)?.ok_or(MemoryError::NotFound)
    }

    /// Hard delete: the row, its FTS entry (trigger) and its vector, and those of the versions it
    /// replaced, which no page shows. Their ids and import keys are remembered, so that they do
    /// not come back.
    pub fn delete(&self, id: &str) -> Result<()> {
        let mut c = self.conn.lock();
        let tx = c.transaction()?;
        let mut ids = vec![id.to_string()];
        let mut next = 0;
        while next < ids.len() {
            let mut st = tx.prepare("SELECT id FROM memories WHERE superseded_by = ?1")?;
            let older: Vec<String> = st
                .query_map([&ids[next]], |r| r.get(0))?
                .collect::<rusqlite::Result<_>>()?;
            ids.extend(
                older
                    .into_iter()
                    .filter(|o| !ids.contains(o))
                    .collect::<Vec<_>>(),
            );
            next += 1;
        }
        if !delete_in(&tx, id)? {
            return Err(MemoryError::NotFound);
        }
        for older in &ids[1..] {
            delete_in(&tx, older)?;
        }
        tx.commit()?;
        self.changed();
        Ok(())
    }

    /// Deletes every memory of a scope ("Forget everything in this project"). Returns the count.
    pub fn delete_scope(&self, scope: &str) -> Result<usize> {
        let mut c = self.conn.lock();
        let tx = c.transaction()?;
        let ids: Vec<String> = {
            let mut st = tx.prepare("SELECT id FROM memories WHERE scope = ?1")?;
            st.query_map([scope], |r| r.get(0))?
                .collect::<rusqlite::Result<_>>()?
        };
        for id in &ids {
            delete_in(&tx, id)?;
        }
        tx.commit()?;
        self.changed();
        Ok(ids.len())
    }

    /// Ids and import keys of what was deleted, for the encrypted backup.
    pub fn deleted_keys(&self) -> Result<Vec<String>> {
        let c = self.conn.lock();
        let mut st = c.prepare("SELECT key FROM deleted ORDER BY key")?;
        let rows = st.query_map([], |r| r.get(0))?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    /// What was deleted on another machine that shares the backup is deleted here too. Returns
    /// how many memories went away.
    pub fn apply_deleted(&self, keys: &[String]) -> Result<usize> {
        let mut c = self.conn.lock();
        let tx = c.transaction()?;
        let mut gone = 0;
        for key in keys {
            tx.execute("INSERT OR IGNORE INTO deleted (key) VALUES (?1)", [key])?;
            gone += usize::from(delete_in(&tx, key)?);
        }
        tx.commit()?;
        if gone > 0 {
            self.changed();
        }
        Ok(gone)
    }

    pub fn list(&self, f: &ListFilter) -> Result<Vec<Memory>> {
        let c = self.conn.lock();
        let mut sql = format!("SELECT {COLUMNS} FROM memories m WHERE 1 = 1");
        let mut args: Vec<String> = Vec::new();
        if let Some(typed) = f.query.as_deref().filter(|q| !q.trim().is_empty()) {
            let Some(q) = crate::text::search_query(typed) else {
                return Ok(Vec::new());
            };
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
        if f.closed {
            sql.push_str(" AND m.valid_to IS NOT NULL");
        } else if f.hidden {
            sql.push_str(" AND m.valid_to IS NULL AND m.hidden_at IS NOT NULL");
        } else if !f.include_history {
            sql.push_str(" AND m.valid_to IS NULL AND m.hidden_at IS NULL");
        }
        sql.push_str(&format!(
            " ORDER BY m.pinned DESC, m.updated_at DESC LIMIT {}",
            f.limit.unwrap_or(500).clamp(1, 5000)
        ));
        let mut st = c.prepare(&sql)?;
        let rows = st.query_map(params_from_iter(args.iter()), row_memory)?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    /// The memory, every other one on its subject in its scope, and those it replaced or was
    /// replaced by, newest first.
    pub fn history(&self, id: &str) -> Result<Vec<Memory>> {
        let c = self.conn.lock();
        let m = get_in(&c, id)?.ok_or(MemoryError::NotFound)?;
        let key = subject_key(&m.subject);
        let mut out = Vec::new();
        if !m.subject.is_empty() {
            out = in_scope(&c, &m.scope, "status != 'rejected'")?;
            out.retain(|x| x.id != m.id && !x.subject.is_empty() && subject_key(&x.subject) == key);
        }
        out.push(m);
        // Named replacements may cross subjects and scopes: follow the links both ways.
        let mut i = 0;
        while i < out.len() {
            let mut st = c.prepare(&format!(
                "SELECT {COLUMNS} FROM memories WHERE superseded_by = ?1 OR id = ?2 OR id = ?3"
            ))?;
            let linked: Vec<Memory> = st
                .query_map(
                    params![out[i].id, out[i].superseded_by, out[i].replaces],
                    row_memory,
                )?
                .collect::<rusqlite::Result<_>>()?;
            for l in linked {
                if out.iter().all(|x| x.id != l.id) {
                    out.push(l);
                }
            }
            i += 1;
        }
        out.sort_by_key(|x| std::cmp::Reverse(x.valid_from));
        Ok(out)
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
             AND m.hidden_at IS NULL \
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

    /// The `want` nearest live active memories of these scopes. The index knows no scope: it is
    /// asked for more rows until enough of them stay.
    pub fn nearest_in(
        &self,
        embedding: &[f32],
        want: usize,
        scopes: &[String],
    ) -> Result<Vec<(String, f32)>> {
        if embedding.len() != EMBEDDING_DIMS || scopes.is_empty() {
            return Ok(Vec::new());
        }
        let c = self.conn.lock();
        let total: i64 = c.query_row("SELECT COUNT(*) FROM memories", [], |r| r.get(0))?;
        let marks = (0..scopes.len())
            .map(|i| format!("?{}", i + 3))
            .collect::<Vec<_>>()
            .join(",");
        let mut st = c.prepare(&format!(
            "SELECT m.id, v.distance FROM (SELECT rowid, distance FROM memories_vec \
             WHERE embedding MATCH ?1 AND k = ?2) v JOIN memories m ON m.rowid = v.rowid \
             WHERE m.status = 'active' AND m.valid_to IS NULL AND m.hidden_at IS NULL \
             AND m.scope IN ({marks}) ORDER BY v.distance"
        ))?;
        // The most sqlite-vec returns at once.
        const MOST: i64 = 4096;
        let blob = vec_blob(embedding);
        let mut k = (want.clamp(1, 500) as i64 * 4).min(MOST);
        loop {
            let mut args: Vec<&dyn rusqlite::ToSql> = vec![&blob, &k];
            args.extend(scopes.iter().map(|s| s as &dyn rusqlite::ToSql));
            let mut rows = st
                .query_map(args.as_slice(), |r| {
                    Ok((r.get::<_, String>(0)?, r.get::<_, f64>(1)? as f32))
                })?
                .collect::<rusqlite::Result<Vec<_>>>()?;
            if rows.len() >= want || k >= total.min(MOST) {
                rows.truncate(want);
                return Ok(rows);
            }
            k = (k * 4).min(MOST);
        }
    }

    /// Every memory of one scope moves to another. Returns the count.
    pub fn move_scope(&self, from: &str, to: &str) -> Result<usize> {
        Ok(self.conn.lock().execute(
            "UPDATE memories SET scope = ?2 WHERE scope = ?1",
            params![from, to],
        )?)
    }

    /// The stored vector of a memory, `None` until it is embedded.
    pub fn embedding(&self, id: &str) -> Result<Option<Vec<f32>>> {
        let c = self.conn.lock();
        Ok(embedding_in(&c, id)?)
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
        let c = self.conn.lock();
        let mut st = c.prepare(&format!("SELECT {COLUMNS} FROM memories ORDER BY id"))?;
        let rows = st.query_map([], row_memory)?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    /// Restores memories from a backup: unknown ids are inserted, known ones left alone, those
    /// that hold a secret and those deleted here left out.
    /// Returns how many were added.
    pub fn restore(&self, memories: &[Memory]) -> Result<usize> {
        let mut c = self.conn.lock();
        let tx = c.transaction()?;
        let mut added = 0;
        for m in memories {
            if guard::secret_in(&m.subject, &m.text) || was_deleted(&tx, &m.id)? {
                continue;
            }
            let n = tx.execute(
                "INSERT OR IGNORE INTO memories (id, scope, kind, text, subject, source, status, \
                 valid_from, valid_to, superseded_by, pinned, confidence, sensitivity, \
                 created_at, updated_at, last_used_at, use_count, replaces, hidden_at) \
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, \
                 ?17, ?18, ?19)",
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
                    m.replaces,
                    m.hidden_at,
                ],
            )?;
            added += n;
        }
        tx.commit()?;
        if added > 0 {
            self.changed();
        }
        Ok(added)
    }

    /// Nothing new for an import: this key was written before, the text is already in the scope,
    /// or the person deleted it.
    pub fn is_imported(&self, key: &str, scope: &str, text: &str) -> Result<bool> {
        let c = self.conn.lock();
        let written = c
            .query_row(
                "SELECT 1 FROM memories WHERE import_key = ?1",
                [key],
                |_| Ok(()),
            )
            .optional()?
            .is_some();
        Ok(written
            || was_deleted(&c, key)?
            || was_deleted(&c, &text_key(scope, text))?
            || !same_text(&c, scope, &clean_text(text))?.is_empty())
    }

    /// Live memories an import read from `path` that nobody edited since, and whose line is no
    /// longer there. `keys`: every line of the file, by key and import path unknown before.
    pub fn import_gone(&self, path: &str, keys: &[String]) -> Result<Vec<String>> {
        let c = self.conn.lock();
        for key in keys {
            c.execute(
                "UPDATE memories SET import_path = ?2 WHERE import_key = ?1 AND import_path IS NULL",
                params![key, path],
            )?;
        }
        let mut st = c.prepare(
            "SELECT id, import_key FROM memories WHERE import_path = ?1 AND valid_to IS NULL \
             AND source LIKE 'import:%' AND import_key IS NOT NULL",
        )?;
        let rows = st.query_map([path], |r| Ok((r.get::<_, String>(0)?, r.get(1)?)))?;
        Ok(rows
            .collect::<rusqlite::Result<Vec<(String, String)>>>()?
            .into_iter()
            .filter(|(_, key)| !keys.contains(key))
            .map(|(id, _)| id)
            .collect())
    }

    /// Closes a memory whose line left its file. The key goes: the same line can come back.
    pub fn close_import(&self, id: &str, now: i64) -> Result<()> {
        self.conn.lock().execute(
            "UPDATE memories SET valid_to = ?2, updated_at = ?2, import_key = NULL WHERE id = ?1",
            params![id, now],
        )?;
        self.changed();
        Ok(())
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
                "SELECT COUNT(*) FROM memories WHERE status = ?1 AND valid_to IS NULL \
                 AND hidden_at IS NULL",
                [s],
                |r| r.get::<_, i64>(0).map(|n| n as u32),
            )
        };
        Ok((q("active")?, q("pending")?))
    }
}

/// Names a text without holding it.
fn text_key(scope: &str, text: &str) -> String {
    let line = format!("{scope}\n{}", normalize_text(text));
    let hex: String = Sha256::digest(line.as_bytes())
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect();
    format!("text:{hex}")
}

fn was_deleted(c: &Connection, key: &str) -> Result<bool> {
    Ok(c.query_row(
        "SELECT EXISTS (SELECT 1 FROM deleted WHERE key = ?1)",
        [key],
        |r| r.get(0),
    )?)
}

/// Deletes a memory and remembers its id and its import key. False when there is none.
fn delete_in(c: &Connection, id: &str) -> Result<bool> {
    type Found = (i64, Option<String>, String, String, bool);
    let found: Option<Found> = c
        .query_row(
            "SELECT rowid, import_key, scope, text, \
             import_key IS NOT NULL OR source LIKE 'import:%' FROM memories WHERE id = ?1",
            [id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
        )
        .optional()?;
    let Some((rowid, import_key, scope, text, imported)) = found else {
        return Ok(false);
    };
    // The same line can be in another file, or come back in its own after it was closed.
    let same_line = imported.then(|| text_key(&scope, &text));
    for key in [Some(id), import_key.as_deref(), same_line.as_deref()]
        .into_iter()
        .flatten()
    {
        c.execute("INSERT OR IGNORE INTO deleted (key) VALUES (?1)", [key])?;
    }
    c.execute("DELETE FROM memories_vec WHERE rowid = ?1", [rowid])?;
    c.execute("DELETE FROM memories WHERE rowid = ?1", [rowid])?;
    c.execute(
        "UPDATE memories SET superseded_by = NULL WHERE superseded_by = ?1",
        [id],
    )?;
    Ok(true)
}

fn no_secret(subject: &str, text: &str) -> Result<()> {
    if guard::secret_in(subject, text) {
        return Err(MemoryError::Invalid(guard::SECRET_REFUSED.into()));
    }
    Ok(())
}

fn get_in(c: &Connection, id: &str) -> Result<Option<Memory>> {
    Ok(c.query_row(
        &format!("SELECT {COLUMNS} FROM memories WHERE id = ?1"),
        [id],
        row_memory,
    )
    .optional()?)
}

/// Memories of a scope matching a fixed SQL condition.
pub(crate) fn in_scope(c: &Connection, scope: &str, and: &str) -> Result<Vec<Memory>> {
    let mut st = c.prepare(&format!(
        "SELECT {COLUMNS} FROM memories WHERE scope = ?1 AND {and} ORDER BY valid_from DESC"
    ))?;
    let rows = st.query_map([scope], row_memory)?;
    Ok(rows.collect::<rusqlite::Result<_>>()?)
}

/// Live active memories on a subject (see [`subject_key`]), newest first. None for no subject.
fn live_on_subject(
    c: &Connection,
    scope: &str,
    subject: &str,
    except: &str,
) -> Result<Vec<Memory>> {
    if subject.is_empty() {
        return Ok(Vec::new());
    }
    let key = subject_key(subject);
    let mut v = in_scope(
        c,
        scope,
        "status = 'active' AND valid_to IS NULL AND subject != ''",
    )?;
    v.retain(|m| m.id != except && subject_key(&m.subject) == key);
    Ok(v)
}

fn closed_by_in(c: &Connection, m: &Memory) -> Result<Vec<Memory>> {
    let mut v = live_on_subject(c, &m.scope, &m.subject, &m.id)?;
    if let Some(named) = m.replaces.as_deref()
        && let Some(old) = get_in(c, named)?
        && old.is_live()
        && v.iter().all(|x| x.id != old.id)
    {
        v.push(old);
    }
    if let Some(newer) = successor_in(c, m)?
        && v.iter().all(|x| x.id != newer.id)
    {
        v.push(newer);
    }
    v.sort_by_key(|x| std::cmp::Reverse(x.updated_at));
    Ok(v)
}

/// The live memory at the end of those that took the place of `m`, one after the other.
fn successor_in(c: &Connection, m: &Memory) -> Result<Option<Memory>> {
    let mut seen = vec![m.id.clone()];
    let mut next = m.superseded_by.clone();
    while let Some(id) = next.filter(|id| !seen.contains(id)) {
        let Some(newer) = get_in(c, &id)? else { break };
        if newer.is_live() {
            return Ok(Some(newer));
        }
        next = newer.superseded_by;
        seen.push(id);
    }
    Ok(None)
}

/// Live memories of a scope with this very text, whatever their status.
fn same_text(c: &Connection, scope: &str, text: &str) -> Result<Vec<Memory>> {
    let norm = normalize_text(text);
    let mut v = in_scope(c, scope, "valid_to IS NULL")?;
    v.retain(|m| normalize_text(&m.text) == norm);
    Ok(v)
}

/// A text that is already there: only what a waiting one corrects can be new.
fn said_again(
    tx: rusqlite::Transaction<'_>,
    known: &Memory,
    replaces: Option<&str>,
) -> Result<AddOutcome> {
    if let (Status::Pending, Some(old)) = (known.status, replaces) {
        tx.execute(
            "UPDATE memories SET replaces = ?2 WHERE id = ?1",
            params![known.id, old],
        )?;
    }
    let out = duplicate(&tx, &known.id)?;
    tx.commit()?;
    Ok(out)
}

fn duplicate(c: &Connection, id: &str) -> Result<AddOutcome> {
    Ok(AddOutcome {
        memory: get_in(c, id)?.ok_or(MemoryError::NotFound)?,
        superseded: None,
        duplicate: true,
    })
}

pub(crate) fn embedding_in(c: &Connection, id: &str) -> rusqlite::Result<Option<Vec<f32>>> {
    let blob: Option<Vec<u8>> = c
        .query_row(
            "SELECT v.embedding FROM memories_vec v \
             WHERE v.rowid = (SELECT rowid FROM memories WHERE id = ?1)",
            [id],
            |r| r.get(0),
        )
        .optional()?;
    Ok(blob.map(|b| {
        b.as_chunks::<4>()
            .0
            .iter()
            .map(|x| f32::from_le_bytes(*x))
            .collect()
    }))
}

pub(crate) fn supersede(c: &Connection, old: &str, new: &str, now: i64) -> Result<()> {
    c.execute(
        "UPDATE memories SET valid_to = ?3, superseded_by = ?2, updated_at = ?3 WHERE id = ?1",
        params![old, new, now],
    )?;
    Ok(())
}
