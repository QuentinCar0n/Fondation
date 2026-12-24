//! A SQLite file in the panel, read only (`DocumentParsers.swift`, `SQLitePreviewDB`).

use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use rusqlite::types::ValueRef;
use rusqlite::{Connection, OpenFlags};

use super::documents::DocumentError;
use crate::logic::plan::grouped;
use crate::logic::swift_text::{longer_than, prefix};

const MAX_TABLES: usize = 100;
const MAX_COLUMNS: usize = 50;
const MAX_CELL: usize = 1024;
const PAGE: u64 = 100;

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SqlitePage {
    pub columns: Vec<String>,
    /// Empty: "This table is empty.".
    pub rows: Vec<Vec<String>>,
    /// "1,234 rows".
    pub total: String,
    /// "101–200", "0" for an empty table.
    pub range: String,
    /// Offsets of the pages before and after.
    pub previous: Option<u64>,
    pub next: Option<u64>,
}

/// A copy of the file, deleted with this object.
#[derive(uniffi::Object)]
pub struct SqlitePreview {
    /// None only while it is dropped: the file cannot go on Windows before.
    db: Mutex<Option<Connection>>,
    /// When the statement under way began.
    started: Arc<Mutex<Instant>>,
    file: PathBuf,
    tables: Vec<String>,
}

/// Longest time of one statement, looked at every `STEPS` steps of the database.
const MOST_TIME: Duration = Duration::from_secs(2);
const STEPS: i32 = 10_000;

fn clock(started: &Mutex<Instant>) -> std::sync::MutexGuard<'_, Instant> {
    started.lock().unwrap_or_else(|p| p.into_inner())
}

impl Drop for SqlitePreview {
    fn drop(&mut self) {
        self.db.get_mut().unwrap_or_else(|p| p.into_inner()).take();
        remove(&self.file);
    }
}

fn remove(file: &std::path::Path) {
    for suffix in ["", "-wal", "-shm", "-journal"] {
        let _ = std::fs::remove_file(format!("{}{suffix}", file.display()));
    }
}

#[uniffi::export]
impl SqlitePreview {
    /// `temp_dir`: a folder of the app for files that may be lost. "Read-only. Up to 50 columns
    /// and 1,024 characters per cell. Blob contents are omitted."
    #[uniffi::constructor]
    pub fn open(data: Vec<u8>, temp_dir: String) -> Result<Arc<Self>, DocumentError> {
        if data.len() < 16 || !data.starts_with(b"SQLite format 3") {
            return Err(DocumentError::NoTables);
        }
        let name = format!("fondation-preview-{}.sqlite", uuid::Uuid::new_v4());
        let file = PathBuf::from(temp_dir).join(name);
        let started = Arc::new(Mutex::new(Instant::now()));
        let open = || -> Option<(Connection, Vec<String>)> {
            crate::logic::private_file::write_bytes(&file, &data).ok()?;
            let mut db =
                Connection::open_with_flags(&file, OpenFlags::SQLITE_OPEN_READ_ONLY).ok()?;
            // The file is not ours: its views and triggers get no function with an effect.
            db.pragma_update(None, "trusted_schema", false).ok()?;
            // Nor does one of its views keep the preview busy for ever: past the time the
            // statement ends, and the table reads as empty.
            let started = Arc::clone(&started);
            db.progress_handler(STEPS, Some(move || clock(&started).elapsed() > MOST_TIME))
                .ok()?;
            let tables = tables(&db).ok()?;
            (!tables.is_empty()).then_some((db, tables))
        };
        match open() {
            Some((db, tables)) => Ok(Arc::new(Self {
                db: Mutex::new(Some(db)),
                started: Arc::clone(&started),
                file,
                tables,
            })),
            None => {
                remove(&file);
                Err(DocumentError::NoTables)
            }
        }
    }

    /// Tables and views, by name, 100 at most.
    pub fn tables(&self) -> Vec<String> {
        self.tables.iter().take(MAX_TABLES).cloned().collect()
    }

    /// "Database previews are limited to 100 tables."
    pub fn has_more_tables(&self) -> bool {
        self.tables.len() > MAX_TABLES
    }

    /// 100 rows of a table from `offset`. A table that cannot be read is empty.
    pub fn page(&self, table: String, offset: u64) -> SqlitePage {
        let db = self.db.lock().unwrap_or_else(|p| p.into_inner());
        let quoted = format!("\"{}\"", table.replace('"', "\"\""));
        let total: u64 = db
            .as_ref()
            .and_then(|db| {
                *clock(&self.started) = Instant::now();
                let sql = format!("SELECT count(*) FROM {quoted}");
                db.query_row(&sql, [], |r| r.get::<_, i64>(0)).ok()
            })
            .map_or(0, |n| n.max(0) as u64);
        let (columns, rows) = db
            .as_ref()
            .and_then(|db| {
                *clock(&self.started) = Instant::now();
                rows(db, &quoted, offset).ok()
            })
            .unwrap_or_default();
        let end = total.min(offset + PAGE);
        SqlitePage {
            columns,
            rows,
            total: format!(
                "{} {}",
                grouped(total as i64),
                if total == 1 { "row" } else { "rows" }
            ),
            range: if total == 0 {
                "0".into()
            } else {
                format!("{}\u{2013}{end}", offset + 1)
            },
            previous: (offset > 0).then(|| offset.saturating_sub(PAGE)),
            next: (offset + PAGE < total).then_some(offset + PAGE),
        }
    }
}

fn tables(db: &Connection) -> rusqlite::Result<Vec<String>> {
    let mut st = db.prepare(&format!(
        "SELECT name FROM sqlite_master WHERE type IN ('table','view') \
         AND name NOT LIKE 'sqlite_%' ORDER BY name LIMIT {}",
        MAX_TABLES + 1
    ))?;
    let names = st.query_map([], |r| Ok(cell(r.get_ref(0)?)))?;
    names.collect()
}

type Rows = (Vec<String>, Vec<Vec<String>>);

fn rows(db: &Connection, quoted: &str, offset: u64) -> rusqlite::Result<Rows> {
    let mut st = db.prepare(&format!(
        "SELECT * FROM {quoted} LIMIT {PAGE} OFFSET {offset}"
    ))?;
    let width = st.column_count().min(MAX_COLUMNS);
    let columns = st.column_names();
    let columns = columns.into_iter().take(width).map(Into::into).collect();
    let mut out = Vec::new();
    let mut found = st.query([])?;
    // A damaged page ends the list: what came before stays.
    while let Ok(Some(row)) = found.next() {
        let cells = (0..width).map(|i| row.get_ref(i).map(cell));
        out.push(cells.collect::<rusqlite::Result<_>>()?);
    }
    Ok((columns, out))
}

fn cell(v: ValueRef) -> String {
    match v {
        ValueRef::Null => "NULL".into(),
        ValueRef::Blob(_) => "BLOB".into(),
        ValueRef::Integer(n) => n.to_string(),
        ValueRef::Real(f) => real(f),
        ValueRef::Text(t) => {
            // Swift reads a C string: it ends at the first zero byte.
            let t = t.split(|b| *b == 0).next().unwrap_or(&[]);
            let text = String::from_utf8_lossy(t);
            if longer_than(&text, MAX_CELL) {
                format!("{}…", prefix(&text, MAX_CELL))
            } else {
                text.into_owned()
            }
        }
    }
}

/// A real number laid out as SQLite does, always with a decimal, in the fewest digits that give it
/// back (SQLite may write 0.33333333333333332).
fn real(f: f64) -> String {
    if f.is_infinite() {
        return if f > 0.0 { "Inf" } else { "-Inf" }.into();
    }
    let scientific = format!("{f:e}");
    let (digits, exponent) = scientific.split_once('e').unwrap_or((&scientific, "0"));
    let exponent: i32 = exponent.parse().unwrap_or(0);
    let decimal = |s: String| if s.contains('.') { s } else { s + ".0" };
    if (-4..=16).contains(&exponent) {
        return decimal(f.to_string());
    }
    let sign = if exponent < 0 { '-' } else { '+' };
    format!("{}e{sign}{:02}", decimal(digits.into()), exponent.abs())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn numbers_read_as_sqlite_writes_them() {
        let db = Connection::open_in_memory().unwrap();
        for f in [
            0.0,
            0.1,
            1.0,
            -2.5,
            1e15,
            1e16,
            1e17,
            1e18,
            123_456_789.123,
            1e100,
            1.5e-7,
            0.0001,
            0.00001,
        ] {
            let text: String = db
                .query_row("SELECT CAST(?1 AS TEXT)", [f], |r| r.get(0))
                .unwrap();
            assert_eq!(real(f), text);
        }
    }
}
