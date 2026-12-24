//! Secret values handed to a command: one owner-only file per value, for a short time.
//!
//! `<temp dir>/fondation-secrets/d_<daemon>/<delivery>/<name>`. Each daemon has its own folder,
//! named after its data directory (one daemon per data directory), because several can run on the
//! same computer: one never removes a file another one just delivered.
//!
//! A file goes away when its time is over, when the daemon stops ([`SecretFiles::close`]), or at
//! the next start after a crash ([`SecretFiles::sweep`]).

use std::collections::BTreeMap;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::{Arc, LazyLock};
use std::time::{Duration, SystemTime};

use parking_lot::{Mutex, RwLock};

use super::{FieldKind, note_given};

/// How long a file from a password manager or the vault lives: just long enough for the command
/// that reads it.
pub const SHORT_TTL: Duration = Duration::from_secs(10 * 60);
/// How long a file with a value the user typed lives.
pub(crate) const TYPED_TTL: Duration = Duration::from_secs(24 * 60 * 60);
/// First letters of a delivery with a typed value.
const TYPED: &str = "sec_";
const DELIVERIES: [&str; 3] = [TYPED, "mgr_", "vault_"];
const DAEMON: &str = "d_";

/// The delivery folder of one daemon.
pub struct SecretFiles {
    root: PathBuf,
    own: PathBuf,
    /// True once the daemon stops: nothing is written any more. Held while files are written or
    /// removed, so a delivery never lands after the clean-up.
    closed: Mutex<bool>,
}

static FILES: LazyLock<RwLock<Arc<SecretFiles>>> = LazyLock::new(|| {
    let owner = format!("pid {}", std::process::id());
    RwLock::new(Arc::new(SecretFiles::new(&root(), &owner)))
});

fn root() -> PathBuf {
    std::env::temp_dir().join("fondation-secrets")
}

/// The folder of the running daemon.
pub fn files() -> Arc<SecretFiles> {
    Arc::clone(&FILES.read())
}

/// Called once by the daemon at its start, with the lock of `data_dir` held: from here its files
/// have their own folder, and what an earlier run left there is removed.
pub fn claim_files(data_dir: &Path) {
    let owner = data_dir
        .canonicalize()
        .unwrap_or_else(|_| data_dir.to_path_buf());
    let mine = Arc::new(SecretFiles::new(&root(), &owner.to_string_lossy()));
    let removed = mine.sweep();
    if removed > 0 {
        tracing::info!(count = removed, "secret_files_left_behind_removed");
    }
    *FILES.write() = mine;
}

/// Called when the daemon stops.
pub fn close_files() {
    let removed = files().close();
    if removed > 0 {
        tracing::info!(count = removed, "secret_files_removed");
    }
}

impl SecretFiles {
    fn new(root: &Path, owner: &str) -> Self {
        use sha2::{Digest, Sha256};
        let name: String = Sha256::digest(owner.as_bytes())
            .iter()
            .take(8)
            .map(|b| format!("{b:02x}"))
            .collect();
        Self {
            root: root.to_path_buf(),
            own: root.join(format!("{DAEMON}{name}")),
            closed: Mutex::new(false),
        }
    }

    /// Writes the values of one delivery, by file name. They are removed after `ttl`.
    pub fn write<'a>(
        &self,
        delivery: &str,
        values: impl IntoIterator<Item = (&'a str, &'a str)>,
        ttl: Duration,
    ) -> io::Result<BTreeMap<String, PathBuf>> {
        let closed = self.closed.lock();
        if *closed {
            return Err(io::Error::other("the daemon is stopping"));
        }
        let dir = self.own.join(delivery);
        for d in [&self.root, &self.own, &dir] {
            private_dir(d)?;
        }
        remove_later(dir.clone(), ttl);
        values
            .into_iter()
            .map(|(name, value)| {
                let path = dir.join(name);
                private_file(&path, value)?;
                if FieldKind::of(name) != FieldKind::Username {
                    note_given(value);
                }
                Ok((name.to_string(), path))
            })
            .collect()
    }

    /// Removes every file of this daemon and refuses new ones. Returns how many deliveries went.
    fn close(&self) -> usize {
        let mut closed = self.closed.lock();
        *closed = true;
        self.clear()
    }

    /// Removes what an earlier run of this daemon left, then what is past its time elsewhere: the
    /// folder of a daemon that never came back, and the layout without a folder per daemon.
    fn sweep(&self) -> usize {
        let _writing = self.closed.lock();
        let mut removed = self.clear();
        for entry in children(&self.root) {
            if name(&entry).starts_with(DAEMON) {
                removed += children(&entry).iter().filter(|d| remove_old(d)).count();
                // Only when it is empty.
                let _ = std::fs::remove_dir(&entry);
            } else {
                removed += usize::from(remove_old(&entry));
            }
        }
        removed
    }

    fn clear(&self) -> usize {
        let found = children(&self.own).len();
        match std::fs::remove_dir_all(&self.own) {
            Ok(()) => found,
            Err(e) if e.kind() == io::ErrorKind::NotFound => 0,
            Err(e) => {
                tracing::warn!(error = %e, "secret_files_remove_failed");
                0
            }
        }
    }
}

fn name(path: &Path) -> String {
    path.file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_default()
}

fn children(dir: &Path) -> Vec<PathBuf> {
    // A link is not followed: only a real folder has children here.
    if !std::fs::symlink_metadata(dir).is_ok_and(|m| m.is_dir()) {
        return Vec::new();
    }
    std::fs::read_dir(dir)
        .map(|l| l.flatten().map(|e| e.path()).collect())
        .unwrap_or_default()
}

/// Removes a delivery whose time is over. Anything else in the folder is left alone.
fn remove_old(delivery: &Path) -> bool {
    let name = name(delivery);
    if !DELIVERIES.iter().any(|p| name.starts_with(p)) {
        return false;
    }
    let ttl = if name.starts_with(TYPED) {
        TYPED_TTL
    } else {
        SHORT_TTL
    };
    let old = std::fs::symlink_metadata(delivery)
        .ok()
        .filter(|m| m.is_dir())
        .and_then(|m| SystemTime::now().duration_since(m.modified().ok()?).ok())
        .is_some_and(|age| age > ttl);
    old && std::fs::remove_dir_all(delivery).is_ok()
}

fn remove_later(dir: PathBuf, ttl: Duration) {
    if let Ok(h) = tokio::runtime::Handle::try_current() {
        h.spawn(async move {
            tokio::time::sleep(ttl).await;
            let _ = std::fs::remove_dir_all(dir);
        });
    }
}

/// A folder only the user can open. An error when it is a link or belongs to someone else.
fn private_dir(dir: &Path) -> io::Result<()> {
    match std::fs::create_dir(dir) {
        Err(e) if e.kind() != io::ErrorKind::AlreadyExists => return Err(e),
        _ => {}
    }
    if !std::fs::symlink_metadata(dir)?.is_dir() {
        return Err(io::Error::other("not a folder"));
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        // Refused by the system when the folder belongs to another user.
        std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))?;
    }
    Ok(())
}

/// A new file only the user can read. An existing one, or a link in its place, goes first.
fn private_file(path: &Path, value: &str) -> io::Result<()> {
    use std::io::Write;
    match std::fs::remove_file(path) {
        Err(e) if e.kind() != io::ErrorKind::NotFound => return Err(e),
        _ => {}
    }
    let mut opts = std::fs::OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    opts.open(path)?.write_all(value.as_bytes())
}

#[cfg(all(test, unix))]
mod tests {
    use std::os::unix::fs::PermissionsExt;

    use super::*;

    const HOUR: Duration = Duration::from_secs(3600);

    fn deliver(files: &SecretFiles, delivery: &str) -> PathBuf {
        files
            .write(delivery, [("token", "fake-value")], HOUR)
            .unwrap()
            .remove("token")
            .unwrap()
    }

    fn age(delivery: &Path, by: Duration) {
        let dir = std::fs::File::open(delivery).unwrap();
        dir.set_modified(SystemTime::now() - by).unwrap();
    }

    #[test]
    fn only_the_user_can_read_a_delivery() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().join("fondation-secrets");
        // A folder an earlier version left open to list.
        std::fs::create_dir(&root).unwrap();
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o755)).unwrap();
        let files = SecretFiles::new(&root, "/data");
        let path = deliver(&files, "mgr_1");
        assert_eq!(std::fs::read_to_string(&path).unwrap(), "fake-value");
        let mode = |p: &Path| std::fs::metadata(p).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode(&path), 0o600);
        for dir in [path.parent().unwrap(), &files.own, &root] {
            assert_eq!(mode(dir), 0o700, "{}", dir.display());
        }
    }

    #[test]
    fn a_link_in_the_way_receives_no_value() {
        let tmp = tempfile::tempdir().unwrap();
        let elsewhere = tmp.path().join("elsewhere");
        std::fs::create_dir(&elsewhere).unwrap();
        let root = tmp.path().join("fondation-secrets");
        std::os::unix::fs::symlink(&elsewhere, &root).unwrap();
        let files = SecretFiles::new(&root, "/data");
        assert!(files.write("mgr_1", [("token", "v")], HOUR).is_err());
        assert_eq!(files.sweep(), 0);
        assert!(children(&elsewhere).is_empty());
    }

    #[test]
    fn stopping_removes_every_delivery_and_refuses_new_ones() {
        let tmp = tempfile::tempdir().unwrap();
        let files = SecretFiles::new(tmp.path(), "/data");
        let other = SecretFiles::new(tmp.path(), "/other");
        let (mine, typed) = (deliver(&files, "mgr_1"), deliver(&files, "sec_1"));
        let theirs = deliver(&other, "mgr_1");
        assert_eq!(files.close(), 2);
        assert!(!mine.exists() && !typed.exists() && !files.own.exists());
        assert!(theirs.exists(), "another daemon keeps its files");
        assert!(files.write("mgr_2", [("token", "v")], HOUR).is_err());
        assert!(!files.own.exists());
    }

    #[test]
    fn a_start_removes_what_a_crash_left() {
        let tmp = tempfile::tempdir().unwrap();
        // Nothing closed this one: the daemon crashed.
        let left = deliver(&SecretFiles::new(tmp.path(), "/data"), "mgr_1");
        let running = SecretFiles::new(tmp.path(), "/other");
        let theirs = deliver(&running, "mgr_1");
        let theirs_old = deliver(&running, "vault_1");
        age(theirs_old.parent().unwrap(), HOUR);
        // The layout before there was a folder per daemon.
        let flat = |name: &str, by| {
            let dir = tmp.path().join(name);
            std::fs::create_dir(&dir).unwrap();
            std::fs::write(dir.join("secret"), "fake-value").unwrap();
            age(&dir, by);
            dir
        };
        let old = flat("mgr_old", HOUR);
        let fresh = flat("vault_fresh", Duration::from_secs(60));
        let typed = flat("sec_typed", HOUR);
        let unknown = flat("notes", 48 * HOUR);

        let files = SecretFiles::new(tmp.path(), "/data");
        assert_eq!(files.sweep(), 3);
        for gone in [&left, &theirs_old, &old] {
            assert!(!gone.exists(), "{}", gone.display());
        }
        for kept in [&theirs, &fresh, &typed, &unknown] {
            assert!(kept.exists(), "{}", kept.display());
        }
        // It delivers as usual afterwards.
        assert!(deliver(&files, "mgr_2").exists());
    }
}
