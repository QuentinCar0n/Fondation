//! One daemon per data directory.
//!
//! `fondationd up` takes an exclusive advisory lock (`flock`, non-blocking) on `daemon.lock` in
//! its data directory before it opens the store or the search index, and keeps it until the
//! process exits (the kernel releases it on any exit, crash included). Once its listener answers,
//! it writes `daemon.json` (`{"pid", "port"}`) next to the lock so a client can find the daemon
//! that owns the directory. Short CLI subcommands do not take the lock: they legitimately run
//! next to a live daemon.

use std::fs::{File, OpenOptions, TryLockError};
use std::io::Write;
use std::path::{Path, PathBuf};

/// Lock file, held for the lifetime of the daemon. Never deleted: its content is irrelevant.
pub const LOCK_FILE: &str = "daemon.lock";
/// Sidecar naming the daemon that owns the directory: `{"pid": 123, "port": 7480}`.
pub const SIDECAR_FILE: &str = "daemon.json";
/// Exit code of `fondationd up` when another daemon already owns the data directory
/// (`EX_TEMPFAIL`). The macOS app reads it to adopt the running daemon instead of failing.
pub const EXIT_DATA_DIR_LOCKED: i32 = 75;

#[derive(Debug)]
pub enum LockError {
    /// Another process holds the lock.
    Held,
    Io(std::io::Error),
}

impl std::fmt::Display for LockError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            LockError::Held => write!(f, "another fondationd already owns it"),
            LockError::Io(e) => write!(f, "{e}"),
        }
    }
}

/// Exclusive ownership of a data directory. Dropping it releases the lock and removes the sidecar.
#[derive(Debug)]
pub struct DataDirLock {
    /// Keeps the `flock` alive: the lock belongs to this open file.
    _file: File,
    dir: PathBuf,
}

impl DataDirLock {
    /// Takes the lock without waiting. A sidecar left by a previous daemon (crash, kill) is
    /// removed: its pid and port describe a process that no longer owns the directory.
    pub fn acquire(dir: &Path) -> Result<Self, LockError> {
        std::fs::create_dir_all(dir).map_err(LockError::Io)?;
        let file = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(dir.join(LOCK_FILE))
            .map_err(LockError::Io)?;
        match file.try_lock() {
            Ok(()) => {}
            Err(TryLockError::WouldBlock) => return Err(LockError::Held),
            Err(TryLockError::Error(e)) => return Err(LockError::Io(e)),
        }
        let _ = std::fs::remove_file(dir.join(SIDECAR_FILE));
        Ok(Self {
            _file: file,
            dir: dir.to_path_buf(),
        })
    }

    /// Publishes this process and its listening port, atomically (temp file, then rename).
    pub fn write_sidecar(&self, port: u16) -> std::io::Result<()> {
        let body = serde_json::json!({ "pid": std::process::id(), "port": port });
        let tmp = self
            .dir
            .join(format!("{SIDECAR_FILE}.{}.tmp", std::process::id()));
        let written = (|| {
            let mut f = File::create(&tmp)?;
            f.write_all(body.to_string().as_bytes())?;
            f.sync_all()?;
            std::fs::rename(&tmp, self.dir.join(SIDECAR_FILE))
        })();
        if written.is_err() {
            let _ = std::fs::remove_file(&tmp);
        }
        written
    }

    /// For exits that skip destructors (`std::process::exit`).
    pub fn remove_sidecar(&self) {
        let _ = std::fs::remove_file(self.dir.join(SIDECAR_FILE));
    }
}

impl Drop for DataDirLock {
    fn drop(&mut self) {
        self.remove_sidecar();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn second_acquire_fails_until_the_first_is_dropped() {
        let tmp = tempfile::tempdir().unwrap();
        let first = DataDirLock::acquire(tmp.path()).expect("first acquire");
        assert!(matches!(
            DataDirLock::acquire(tmp.path()),
            Err(LockError::Held)
        ));
        drop(first);
        DataDirLock::acquire(tmp.path()).expect("acquire after drop");
    }

    #[test]
    fn acquire_creates_a_missing_data_dir() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join("nested/userdata");
        let _lock = DataDirLock::acquire(&dir).expect("acquire");
        assert!(dir.join(LOCK_FILE).exists());
    }

    #[test]
    fn sidecar_names_pid_and_port_and_goes_with_the_lock() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join(SIDECAR_FILE);
        let lock = DataDirLock::acquire(tmp.path()).unwrap();
        lock.write_sidecar(7480).unwrap();
        let v: serde_json::Value =
            serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
        assert_eq!(v["pid"], std::process::id());
        assert_eq!(v["port"], 7480);
        // No temp file left behind.
        let leftovers: Vec<_> = std::fs::read_dir(tmp.path())
            .unwrap()
            .filter_map(|e| e.ok())
            .filter(|e| e.file_name().to_string_lossy().ends_with(".tmp"))
            .collect();
        assert!(leftovers.is_empty());
        drop(lock);
        assert!(!path.exists());
    }

    #[test]
    fn acquire_clears_a_stale_sidecar() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join(SIDECAR_FILE);
        std::fs::write(&path, r#"{"pid":1,"port":1}"#).unwrap();
        let _lock = DataDirLock::acquire(tmp.path()).unwrap();
        assert!(!path.exists());
    }
}
