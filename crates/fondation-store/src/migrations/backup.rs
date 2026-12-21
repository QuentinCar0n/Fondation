//! Copies of `state.sqlite` taken before a schema migration (audit REL2).
//!
//! A migrated file is refused by the older binary that wrote it ([`super::apply`] refuses a
//! newer schema), so `fondationd update --rollback` used to leave a daemon that could not open
//! its database. Before the first pending migration, [`before_migration`] writes a consistent
//! copy with `VACUUM INTO` to `<data dir>/backups/state-v{N}.sqlite`, `N` being the version of
//! the file before the migration (the schema the older binary writes). Only the [`KEEP`] copies
//! written last stay.
//!
//! [`rollback_plan`] and [`restore`] give the rollback the copy that matches the binary it puts
//! back: the current file is moved aside (never deleted), then the copy is put in its place.
//! What was written after the migration is in the file moved aside, not in the restored one.
//! The search index, a copy of the database, is removed with it and rebuilt at the next open.

use std::path::{Path, PathBuf};

use rusqlite::{Connection, OpenFlags};

use crate::StoreError;

/// Folder of the copies, inside the data directory.
pub const BACKUP_DIR: &str = "backups";
/// Number of pre-migration copies kept.
pub const KEEP: usize = 2;
/// Database file name inside the data directory.
const DB_FILE: &str = "state.sqlite";

/// Copy taken before migrating a file from schema `version`.
pub fn backup_path(data_dir: &Path, version: u32) -> PathBuf {
    data_dir
        .join(BACKUP_DIR)
        .join(format!("state-v{version}.sqlite"))
}

/// Pre-migration copies of `data_dir`, oldest schema first.
pub fn list(data_dir: &Path) -> Vec<(u32, PathBuf)> {
    let Ok(entries) = std::fs::read_dir(data_dir.join(BACKUP_DIR)) else {
        return vec![];
    };
    let mut out: Vec<(u32, PathBuf)> = entries
        .filter_map(|e| e.ok())
        .filter_map(|e| {
            let name = e.file_name().into_string().ok()?;
            let version = name
                .strip_prefix("state-v")?
                .strip_suffix(".sqlite")?
                .parse()
                .ok()?;
            Some((version, e.path()))
        })
        .collect();
    out.sort();
    out
}

/// Writes the copy of the file `conn` has open, before it is migrated from `from_version`.
/// Nothing for an in-memory database or a new, empty file. A failure stops the migration:
/// without the copy, a rollback could not open the database again.
pub(crate) fn before_migration(
    conn: &Connection,
    from_version: u32,
) -> Result<Option<PathBuf>, StoreError> {
    let Some(db) = conn.path().filter(|p| !p.is_empty()).map(PathBuf::from) else {
        return Ok(None);
    };
    let tables: i64 = conn.query_row("SELECT COUNT(*) FROM sqlite_master", [], |r| r.get(0))?;
    if tables == 0 {
        return Ok(None);
    }
    let data_dir = db.parent().unwrap_or(Path::new("."));
    let target = backup_path(data_dir, from_version);
    let dir = data_dir.join(BACKUP_DIR);
    std::fs::create_dir_all(&dir)?;
    restrict(&dir, 0o700)?;
    // `VACUUM INTO` refuses an existing file: write a fresh temporary copy, then rename it, so
    // an interrupted copy never replaces a good one.
    let tmp = dir.join(format!("state-v{from_version}.sqlite.tmp"));
    let _ = std::fs::remove_file(&tmp);
    let written = conn
        .execute("VACUUM INTO ?1", [tmp.to_string_lossy()])
        .map_err(StoreError::from)
        .and_then(|_| restrict(&tmp, 0o600).map_err(StoreError::from))
        .and_then(|_| std::fs::rename(&tmp, &target).map_err(StoreError::from));
    if let Err(e) = written {
        let _ = std::fs::remove_file(&tmp);
        return Err(e);
    }
    tracing::info!(from_version, path = %target.display(), "store_backup_written");
    prune(data_dir, &target);
    Ok(Some(target))
}

/// Keeps the [`KEEP`] copies written last, `just_written` always among them.
fn prune(data_dir: &Path, just_written: &Path) {
    let mut all: Vec<(std::time::SystemTime, u32, PathBuf)> = list(data_dir)
        .into_iter()
        .map(|(v, p)| {
            let at = std::fs::metadata(&p)
                .and_then(|m| m.modified())
                .unwrap_or(std::time::UNIX_EPOCH);
            (at, v, p)
        })
        .collect();
    all.sort();
    let mut extra = all.len().saturating_sub(KEEP);
    for (_, version, path) in all {
        if extra == 0 {
            break;
        }
        if path == just_written {
            continue;
        }
        extra -= 1;
        match std::fs::remove_file(&path) {
            Ok(()) => tracing::info!(version, "store_backup_pruned"),
            Err(e) => tracing::warn!(version, error = %e, "store_backup_prune_failed"),
        }
    }
}

fn restrict(path: &Path, mode: u32) -> std::io::Result<()> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode))?;
    }
    #[cfg(windows)]
    {
        let _ = mode;
        fondation_platform::secret_file::restrict(path)?;
    }
    Ok(())
}

/// Schema version of the database in `data_dir`, read without migrating or writing anything.
/// `None` when there is no database yet.
pub fn current_version(data_dir: &Path) -> Result<Option<u32>, StoreError> {
    let db = data_dir.join(DB_FILE);
    if !db.exists() {
        return Ok(None);
    }
    let conn = Connection::open_with_flags(&db, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    Ok(Some(super::user_version(&conn)?))
}

/// The copy a rollback to a binary that writes schema `previous_schema` must restore: `None`
/// when the database can already be opened by that binary (no newer schema, or no database).
/// An error when the database is newer and no copy of that schema is kept.
pub fn rollback_plan(data_dir: &Path, previous_schema: u32) -> Result<Option<PathBuf>, String> {
    let current = current_version(data_dir)
        .map_err(|e| format!("Could not read the database version: {e}"))?;
    match current {
        Some(v) if v > previous_schema => {
            let path = backup_path(data_dir, previous_schema);
            if path.exists() {
                Ok(Some(path))
            } else {
                Err(format!(
                    "The database was migrated to schema {v} and no copy at schema {previous_schema} is kept in {}, so the previous fondationd could not open it.",
                    data_dir.join(BACKUP_DIR).display()
                ))
            }
        }
        _ => Ok(None),
    }
}

/// Puts `backup` in place of the database of `data_dir`. The daemon must not run. The current
/// file (with its `-wal` and `-shm`) is moved to `backups/state-rolled-back-<ms>.sqlite`;
/// returns that path.
pub fn restore(data_dir: &Path, backup: &Path) -> Result<PathBuf, String> {
    let db = data_dir.join(DB_FILE);
    let stamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0);
    let aside = data_dir
        .join(BACKUP_DIR)
        .join(format!("state-rolled-back-{stamp}.sqlite"));
    let tmp = data_dir.join(format!("{DB_FILE}.restore-tmp"));
    std::fs::copy(backup, &tmp).map_err(|e| format!("Could not copy the backup: {e}"))?;
    let moved = (|| -> std::io::Result<()> {
        if db.exists() {
            std::fs::rename(&db, &aside)?;
        }
        for suffix in ["-wal", "-shm"] {
            let side = data_dir.join(format!("{DB_FILE}{suffix}"));
            if side.exists() {
                let to = PathBuf::from(format!("{}{suffix}", aside.display()));
                std::fs::rename(&side, to)?;
            }
        }
        std::fs::rename(&tmp, &db)?;
        restrict(&db, 0o600)
    })();
    if let Err(e) = moved {
        let _ = std::fs::remove_file(&tmp);
        return Err(format!(
            "Could not put the backup in place ({e}). The current database is at {} or {}.",
            db.display(),
            aside.display()
        ));
    }
    // The search index is a copy of the migrated file: dropped, so the store fills it again
    // from the restored one at its next open (no hit for a thread the restored file lacks).
    let index = data_dir.join("search_index");
    if index.exists()
        && let Err(e) = std::fs::remove_dir_all(&index)
    {
        tracing::warn!(error = %e, "store_backup_search_index_not_removed");
    }
    tracing::info!(backup = %backup.display(), aside = %aside.display(), "store_backup_restored");
    Ok(aside)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::migrations::{SCHEMA_VERSION, user_version};
    use crate::{FondationStore, migrations};

    /// A file at schema `version` with one row, as an older binary leaves it.
    fn older_file(dir: &Path, version: u32) {
        let conn = Connection::open(dir.join(DB_FILE)).unwrap();
        conn.execute_batch(&format!(
            "CREATE TABLE kv_settings (key TEXT PRIMARY KEY, json TEXT NOT NULL,
                 updated_at INTEGER NOT NULL);
             INSERT INTO kv_settings VALUES ('marker', '\"old\"', 1);
             PRAGMA user_version = {version};"
        ))
        .unwrap();
    }

    #[test]
    fn a_new_database_gets_no_backup() {
        let dir = tempfile::tempdir().unwrap();
        drop(FondationStore::open(dir.path()).unwrap());
        assert!(list(dir.path()).is_empty());
        drop(FondationStore::open(dir.path()).unwrap());
        assert!(list(dir.path()).is_empty(), "no pending migration, no copy");
    }

    #[test]
    fn a_migration_is_preceded_by_a_copy_of_the_old_schema() {
        let dir = tempfile::tempdir().unwrap();
        older_file(dir.path(), 0);
        drop(FondationStore::open(dir.path()).unwrap());
        let copies = list(dir.path());
        assert_eq!(copies.len(), 1, "{copies:?}");
        assert_eq!(copies[0].0, 0);
        let conn = Connection::open(&copies[0].1).unwrap();
        assert_eq!(
            user_version(&conn).unwrap(),
            0,
            "the copy keeps the old version"
        );
        let v: String = conn
            .query_row(
                "SELECT json FROM kv_settings WHERE key = 'marker'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(v, "\"old\"");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(&copies[0].1)
                .unwrap()
                .permissions()
                .mode();
            assert_eq!(mode & 0o777, 0o600);
        }
        #[cfg(windows)]
        assert!(fondation_platform::secret_file::is_private(&copies[0].1).unwrap());
        let live = Connection::open(dir.path().join(DB_FILE)).unwrap();
        assert_eq!(user_version(&live).unwrap(), SCHEMA_VERSION);
    }

    #[test]
    fn only_the_two_copies_written_last_are_kept() {
        let dir = tempfile::tempdir().unwrap();
        let backups = dir.path().join(BACKUP_DIR);
        std::fs::create_dir_all(&backups).unwrap();
        let day = std::time::Duration::from_secs(86_400);
        for (v, age) in [(100, 3), (101, 2)] {
            let f = std::fs::File::create(backup_path(dir.path(), v)).unwrap();
            f.set_modified(std::time::SystemTime::now() - day * age)
                .unwrap();
        }
        std::fs::write(backups.join("unrelated.txt"), b"x").unwrap();
        older_file(dir.path(), 1);
        let conn = Connection::open(dir.path().join(DB_FILE)).unwrap();
        before_migration(&conn, 1).unwrap().unwrap();
        let versions: Vec<u32> = list(dir.path()).into_iter().map(|(v, _)| v).collect();
        assert_eq!(versions, [1, 101], "the oldest copy goes");
        before_migration(&conn, 1).unwrap().unwrap();
        let versions: Vec<u32> = list(dir.path()).into_iter().map(|(v, _)| v).collect();
        assert_eq!(versions, [1, 101], "a copy of the same schema replaces it");
        assert!(backups.join("unrelated.txt").exists());
    }

    /// The rollback scenario: a binary at schema 0 is replaced by one that migrates, then put
    /// back. The restored file opens at its old schema with its old rows; the migrated file is
    /// kept aside.
    #[test]
    fn a_rollback_restores_the_copy_of_the_previous_schema() {
        let dir = tempfile::tempdir().unwrap();
        older_file(dir.path(), 0);
        drop(FondationStore::open(dir.path()).unwrap());
        assert_eq!(current_version(dir.path()).unwrap(), Some(SCHEMA_VERSION));

        // A previous binary on the current schema needs nothing.
        assert_eq!(rollback_plan(dir.path(), SCHEMA_VERSION).unwrap(), None);
        // One on a schema without a copy is refused, with the reason.
        let err = rollback_plan(dir.path(), 1).unwrap_err();
        assert!(err.contains("no copy at schema 1"), "{err}");

        let copy = rollback_plan(dir.path(), 0).unwrap().expect("a copy");
        let aside = restore(dir.path(), &copy).unwrap();
        assert_eq!(current_version(dir.path()).unwrap(), Some(0));
        let conn = Connection::open(dir.path().join(DB_FILE)).unwrap();
        let n: i64 = conn
            .query_row("SELECT COUNT(*) FROM kv_settings", [], |r| r.get(0))
            .unwrap();
        assert_eq!(n, 1);
        let moved = Connection::open(&aside).unwrap();
        assert_eq!(migrations::user_version(&moved).unwrap(), SCHEMA_VERSION);
        assert!(copy.exists(), "the copy stays for another try");
    }
}
