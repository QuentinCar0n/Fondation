//! One daemon per data directory.
//!
//! `fondationd up` takes an exclusive advisory lock on `daemon.lock` in its data directory before
//! it opens the store or the search index, and keeps it until the process exits (the kernel
//! releases it on any exit, crash included). Once its listener answers, it writes `daemon.json`
//! (`{"pid", "port"}`) next to the lock so a client can find the daemon that owns the directory.
//! Short CLI subcommands do not take the lock: they legitimately run next to a live daemon.
//!
//! The lock is a POSIX write lock (`fcntl` `F_SETLK`, whole file). Unlike a `flock`, another
//! process can ask the kernel who holds it (`F_GETLK` gives the pid): the Computer Helper serves
//! `imessage_*` only to the process that holds it on
//! `~/Library/Application Support/Fondation/daemon.lock`, so a second signed `fondationd` on
//! another data directory is refused.
//!
//! On macOS `flock` and `fcntl` locks on one file conflict, even inside one process (a `flock`
//! shows to `F_GETLK` with pid -1), so the daemon takes only the POSIX lock there; a daemon of an
//! older build, which holds a `flock`, still makes it exit with `EXIT_DATA_DIR_LOCKED`. Elsewhere
//! (Linux) the two are independent: the daemon takes the `flock` first, as older builds did, then
//! the POSIX lock.
//!
//! POSIX locks have one trap: closing ANY descriptor of the file in this process drops them. The
//! daemon therefore opens `daemon.lock` once, in `DataDirLock::acquire`, called once by
//! `fondationd up`, keeps that descriptor until it exits, and nothing else in the process opens
//! the file. A second `acquire` of a file this process already holds answers `Held` without
//! opening it.
//!
//! Windows has no iMessage helper and no POSIX lock: the lock is `File::try_lock` alone
//! (`LockFileEx`, exclusive, per handle, released when the process exits), and a held file is
//! recognized with `fs_identity::same_file`.

use std::fs::{File, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

/// Lock file, held for the lifetime of the daemon. Never deleted: its content is irrelevant.
pub const LOCK_FILE: &str = fondation_platform::daemon::LOCK_FILE;
/// Sidecar naming the daemon that owns the directory: `{"pid": 123, "port": 7480}`.
pub const SIDECAR_FILE: &str = "daemon.json";
/// Exit code of `fondationd up` when another daemon already owns the data directory
/// (`EX_TEMPFAIL`). The macOS app reads it to adopt the running daemon instead of failing.
pub const EXIT_DATA_DIR_LOCKED: i32 = fondation_platform::daemon::EXIT_DATA_DIR_LOCKED;

/// Lock files this process holds: (device, inode) on Unix, the path on Windows (compared with
/// `fs_identity::same_file`). Checked before opening, since opening and closing the file again
/// would release this process's POSIX lock.
static HELD: Mutex<Vec<Key>> = Mutex::new(Vec::new());

#[cfg(unix)]
type Key = (u64, u64);
#[cfg(windows)]
type Key = PathBuf;

/// Whether `path` is a lock file this process holds, before opening it.
#[cfg(unix)]
fn held_before_open(held: &[Key], path: &Path) -> bool {
    use std::os::unix::fs::MetadataExt;
    std::fs::metadata(path).is_ok_and(|m| held.contains(&(m.dev(), m.ino())))
}

#[cfg(windows)]
fn held_before_open(held: &[Key], path: &Path) -> bool {
    path.exists()
        && held
            .iter()
            .any(|k| fondation_platform::fs_identity::same_file(k, path).unwrap_or(false))
}

/// The key of the opened lock file.
#[cfg(unix)]
fn key_of(file: &File, _path: &Path) -> std::io::Result<Key> {
    use std::os::unix::fs::MetadataExt;
    let meta = file.metadata()?;
    Ok((meta.dev(), meta.ino()))
}

#[cfg(windows)]
fn key_of(_file: &File, path: &Path) -> std::io::Result<Key> {
    Ok(path.to_path_buf())
}

#[derive(Debug)]
pub enum LockError {
    /// Another process (or this one, through another `DataDirLock`) holds the lock.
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
    /// Keeps the locks alive: never closed before the process exits (or the drop), and the only
    /// descriptor of `daemon.lock` this process opens. `None` only inside `drop`.
    file: Option<File>,
    key: Key,
    dir: PathBuf,
}

impl DataDirLock {
    /// Takes the lock without waiting. A sidecar left by a previous daemon (crash, kill) is
    /// removed: its pid and port describe a process that no longer owns the directory.
    pub fn acquire(dir: &Path) -> Result<Self, LockError> {
        std::fs::create_dir_all(dir).map_err(LockError::Io)?;
        let path = dir.join(LOCK_FILE);
        let mut held = HELD.lock().unwrap_or_else(|e| e.into_inner());
        if held_before_open(&held, &path) {
            return Err(LockError::Held);
        }
        let file = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(&path)
            .map_err(LockError::Io)?;
        let key = key_of(&file, &path).map_err(LockError::Io)?;
        // Windows: `held_before_open` follows links already, and closing a handle drops no lock.
        #[cfg(unix)]
        if held.contains(&key) {
            // Reached through another name: never close it (`file` is leaked on purpose).
            std::mem::forget(file);
            return Err(LockError::Held);
        }
        #[cfg(not(target_os = "macos"))]
        match file.try_lock() {
            Ok(()) => {}
            Err(std::fs::TryLockError::WouldBlock) => return Err(LockError::Held),
            Err(std::fs::TryLockError::Error(e)) => return Err(LockError::Io(e)),
        }
        #[cfg(unix)]
        set_posix_write_lock(&file)?;
        #[cfg(unix)]
        held.push(key);
        #[cfg(windows)]
        held.push(key.clone());
        drop(held);
        let _ = std::fs::remove_file(dir.join(SIDECAR_FILE));
        Ok(Self {
            file: Some(file),
            key,
            dir: dir.to_path_buf(),
        })
    }

    /// Publishes this process and its listening port, atomically (temp file, then rename).
    /// Without a port (Windows, store unavailable) clients find no daemon to talk to, but
    /// `service install` still learns who holds the directory.
    pub fn write_sidecar(&self, port: Option<u16>) -> std::io::Result<()> {
        let mut body = serde_json::json!({ "pid": std::process::id() });
        if let Some(port) = port {
            body["port"] = port.into();
        }
        // Windows: started by the launcher (the logon task), so `service install` can tell its
        // own daemon from one started by hand.
        #[cfg(windows)]
        if fondation_platform::daemon::supervised() {
            body["supervised"] = serde_json::Value::Bool(true);
        }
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

    /// Windows: releases the lock while this process goes on (a restart in a new process,
    /// which must be able to take it). The handle stays open until the process exits.
    #[cfg(windows)]
    pub fn release(&self) {
        if let Some(f) = &self.file {
            let _ = f.unlock();
        }
    }
}

/// Windows: a data directory any command creates is private to the user (`ensure_private_dir`);
/// one that already exists keeps its permissions. Returns whether it was created.
#[cfg(windows)]
pub fn create_private_if_missing(dir: &Path) -> std::io::Result<bool> {
    if dir.exists() {
        return Ok(false);
    }
    fondation_platform::secret_file::ensure_private_dir(dir)?;
    Ok(true)
}

/// Windows: why `up` cannot use a data directory, with the text to print.
#[cfg(windows)]
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Refusal {
    /// It is not there and cannot be made: a drive that is not connected yet, for example. The
    /// launcher tries again.
    NotMade(String),
    /// Other accounts can write to it: only the user can change that.
    NotPrivate(String),
}

#[cfg(windows)]
impl Refusal {
    /// The exit code of `up`.
    pub fn exit_code(&self) -> i32 {
        match self {
            Refusal::NotMade(_) => 1,
            Refusal::NotPrivate(_) => fondation_platform::daemon::EXIT_DATA_DIR_NOT_PRIVATE,
        }
    }
}

#[cfg(windows)]
impl std::fmt::Display for Refusal {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let (Refusal::NotMade(why) | Refusal::NotPrivate(why)) = self;
        f.write_str(why)
    }
}

/// Windows: makes the data directory when it is missing (private), and refuses, with the text to
/// print, an existing one that other accounts can write to or that is another account's: they
/// could plant an API token in it, or replace the database. `Ok(Some(warning))` when others can
/// only read it, or its permissions cannot be read.
#[cfg(windows)]
pub fn prepare_data_dir(dir: &Path) -> Result<Option<String>, Refusal> {
    use fondation_platform::secret_file::{FolderAccess, folder_access, keeps_permissions};
    let shown = fondation_platform::paths::shown(dir);
    if !dir.exists() && keeps_permissions(dir).is_ok_and(|keeps| !keeps) {
        let why = fondation_platform::secret_file::needs_ntfs(dir);
        return Err(Refusal::NotPrivate(why));
    }
    if create_private_if_missing(dir)
        .map_err(|e| Refusal::NotMade(format!("cannot create data directory {shown}: {e}")))?
    {
        return Ok(None);
    }
    match folder_access(dir) {
        Ok(FolderAccess::Private) => Ok(None),
        Ok(FolderAccess::Readable(warning)) => Ok(Some(warning)),
        Ok(FolderAccess::Writable(why)) => Err(Refusal::NotPrivate(why)),
        Err(e) => Ok(Some(format!(
            "cannot read who has access to the data folder {shown} ({e}): other accounts may reach it"
        ))),
    }
}

/// `F_SETLK` with `F_WRLCK` over the whole file (`l_start` 0, `l_len` 0), without waiting.
#[cfg(unix)]
fn set_posix_write_lock(file: &File) -> Result<(), LockError> {
    use std::os::fd::AsRawFd;
    // SAFETY: `flock` is plain old data; zeroed is a valid value.
    let mut fl: libc::flock = unsafe { std::mem::zeroed() };
    fl.l_type = libc::F_WRLCK as _;
    fl.l_whence = libc::SEEK_SET as _;
    fl.l_start = 0;
    fl.l_len = 0;
    // SAFETY: valid descriptor, pointer to a live `flock`.
    if unsafe { libc::fcntl(file.as_raw_fd(), libc::F_SETLK, &fl) } == 0 {
        return Ok(());
    }
    let err = std::io::Error::last_os_error();
    match err.raw_os_error() {
        Some(libc::EAGAIN) | Some(libc::EACCES) => Err(LockError::Held),
        _ => Err(LockError::Io(err)),
    }
}

/// `F_GETLK`: the pid of another process holding a POSIX lock on `file`, `None` if none. The
/// caller's own locks never show (the kernel reports conflicting locks only).
#[cfg(all(test, unix))]
fn posix_lock_holder(file: &File) -> Option<i32> {
    use std::os::fd::AsRawFd;
    // SAFETY: as above.
    let mut fl: libc::flock = unsafe { std::mem::zeroed() };
    fl.l_type = libc::F_WRLCK as _;
    fl.l_whence = libc::SEEK_SET as _;
    // SAFETY: valid descriptor, pointer to a live `flock`.
    if unsafe { libc::fcntl(file.as_raw_fd(), libc::F_GETLK, &mut fl) } != 0 {
        return None;
    }
    // `F_UNLCK` is a c_short on macOS and a c_int on Linux.
    #[allow(clippy::useless_conversion)]
    let unlocked = i32::from(libc::F_UNLCK);
    (i32::from(fl.l_type) != unlocked).then_some(fl.l_pid)
}

impl Drop for DataDirLock {
    fn drop(&mut self) {
        self.remove_sidecar();
        let mut held = HELD.lock().unwrap_or_else(|e| e.into_inner());
        // Close (and unlock) before another `acquire` of this file can run.
        if let Some(file) = self.file.take() {
            // Linux: a child between its fork and its exec still has a copy of the descriptor, so
            // closing ours alone would leave the lock held for that long.
            #[cfg(not(target_os = "macos"))]
            let _ = file.unlock();
            drop(file);
        }
        held.retain(|k| *k != self.key);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A child between its fork and its exec holds a copy of the descriptor: the lock goes anyway.
    #[cfg(unix)]
    #[test]
    fn an_inherited_descriptor_does_not_keep_the_lock() {
        let tmp = tempfile::tempdir().unwrap();
        let first = DataDirLock::acquire(tmp.path()).expect("first acquire");
        let inherited = first.file.as_ref().unwrap().try_clone().unwrap();
        drop(first);
        DataDirLock::acquire(tmp.path()).expect("acquire while a copy is open");
        drop(inherited);
    }

    #[cfg(unix)]
    #[test]
    fn second_acquire_fails_until_the_first_is_dropped() {
        let tmp = tempfile::tempdir().unwrap();
        let first = DataDirLock::acquire(tmp.path()).expect("first acquire");
        assert!(matches!(
            DataDirLock::acquire(tmp.path()),
            Err(LockError::Held)
        ));
        // The refused second attempt did not open and close the file: the POSIX lock stays.
        assert_eq!(
            probe(&tmp.path().join(LOCK_FILE)),
            std::process::id().to_string()
        );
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
        lock.write_sidecar(Some(7480)).unwrap();
        let v: serde_json::Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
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

    /// Store unavailable on Windows: a sidecar without a port, which `live_daemon` ignores.
    #[test]
    fn a_sidecar_without_port_names_only_the_pid() {
        let tmp = tempfile::tempdir().unwrap();
        let lock = DataDirLock::acquire(tmp.path()).unwrap();
        lock.write_sidecar(None).unwrap();
        let text = std::fs::read_to_string(tmp.path().join(SIDECAR_FILE)).unwrap();
        let v: serde_json::Value = serde_json::from_str(&text).unwrap();
        assert_eq!(v["pid"], std::process::id());
        assert!(v.get("port").is_none(), "{text}");
        assert_eq!(crate::cli_daemon::sidecar_port(tmp.path()), None);
    }

    /// Env var naming the file the probe child queries (see `posix_lock_probe_child`).
    #[cfg(unix)]
    const PROBE_ENV: &str = "FONDATIOND_TEST_POSIX_LOCK_PROBE";

    /// Not a test on its own: run by `another_process_sees_the_holder_pid` as a child process
    /// (POSIX locks are per process, so the holder is invisible to `F_GETLK` from itself).
    /// Prints `holder=<pid>` or `holder=none`.
    #[cfg(unix)]
    #[test]
    fn posix_lock_probe_child() {
        let Ok(path) = std::env::var(PROBE_ENV) else {
            return;
        };
        let file = File::open(path).expect("probe open");
        match posix_lock_holder(&file) {
            Some(pid) => println!("holder={pid} "),
            None => println!("holder=none "),
        }
    }

    const HOLD_ENV: &str = "FONDATIOND_TEST_POSIX_LOCK_HOLD";
    /// `flock`: the hold child takes a `flock` instead, like a daemon of an older build.
    const HOLD_KIND_ENV: &str = "FONDATIOND_TEST_LOCK_HOLD_KIND";

    /// Not a test on its own: a child that holds a POSIX write lock on the file
    /// named by `HOLD_ENV`, prints `lock_ready`, and keeps it until its stdin closes. Windows
    /// has only one kind: `File::try_lock`, what the daemon takes.
    #[test]
    fn posix_lock_hold_child() {
        let Ok(path) = std::env::var(HOLD_ENV) else {
            return;
        };
        let file = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(path)
            .unwrap();
        if cfg!(windows) || std::env::var(HOLD_KIND_ENV).is_ok_and(|k| k == "flock") {
            file.try_lock().expect("hold flock");
        } else {
            #[cfg(unix)]
            set_posix_write_lock(&file).expect("hold");
        }
        println!("lock_ready");
        let mut sink = Vec::new();
        let _ = std::io::Read::read_to_end(&mut std::io::stdin(), &mut sink);
        drop(file);
    }

    #[cfg(unix)]
    fn probe(path: &Path) -> String {
        let out = std::process::Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "data_dir_lock::tests::posix_lock_probe_child",
                "--nocapture",
                "--test-threads=1",
            ])
            .env(PROBE_ENV, path)
            .output()
            .expect("run probe child");
        let stdout = String::from_utf8_lossy(&out.stdout).into_owned();
        stdout
            .lines()
            .find_map(|l| {
                // libtest prints the test name first on the same line.
                let rest = &l[l.find("holder=")? + "holder=".len()..];
                rest.split_whitespace().next().map(str::to_owned)
            })
            .unwrap_or_else(|| panic!("probe printed no holder line: {stdout}"))
    }

    #[cfg(unix)]
    #[test]
    fn another_process_sees_the_holder_pid() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join(LOCK_FILE);
        let lock = DataDirLock::acquire(tmp.path()).unwrap();
        assert_eq!(probe(&path), std::process::id().to_string());
        // Writing the sidecar opens other files of the directory, never the lock file.
        lock.write_sidecar(Some(7480)).unwrap();
        lock.remove_sidecar();
        assert_eq!(probe(&path), std::process::id().to_string());
        drop(lock);
        assert_eq!(probe(&path), "none");
    }

    /// Starts a child holding a lock of `kind` on `dir/daemon.lock`; returns once it holds it.
    fn hold_in_child(dir: &Path, kind: &str) -> std::process::Child {
        use std::io::BufRead;
        let mut child = std::process::Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "data_dir_lock::tests::posix_lock_hold_child",
                "--nocapture",
                "--test-threads=1",
            ])
            .env(HOLD_ENV, dir.join(LOCK_FILE))
            .env(HOLD_KIND_ENV, kind)
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .spawn()
            .unwrap();
        let mut out = std::io::BufReader::new(child.stdout.take().unwrap());
        let mut line = String::new();
        // libtest prints the test name first on the same line.
        while !line.contains("lock_ready") {
            line.clear();
            assert!(out.read_line(&mut line).unwrap() > 0, "hold child ended");
        }
        // Keep reading so the child's last lines never hit a closed pipe.
        std::thread::spawn(move || std::io::copy(&mut out, &mut std::io::sink()));
        child
    }

    fn release(mut child: std::process::Child) {
        drop(child.stdin.take());
        child.wait().unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn a_posix_lock_held_by_another_process_means_held() {
        let tmp = tempfile::tempdir().unwrap();
        let child = hold_in_child(tmp.path(), "posix");
        assert_eq!(probe(&tmp.path().join(LOCK_FILE)), child.id().to_string());
        assert!(matches!(
            DataDirLock::acquire(tmp.path()),
            Err(LockError::Held)
        ));
        release(child);
        // The refused attempt left nothing behind: the directory can be taken now.
        DataDirLock::acquire(tmp.path()).expect("acquire after the holder left");
    }

    /// A daemon of an older build holds only a `flock`: still one daemon per directory.
    #[test]
    fn an_older_daemons_flock_means_held() {
        let tmp = tempfile::tempdir().unwrap();
        let child = hold_in_child(tmp.path(), "flock");
        assert!(matches!(
            DataDirLock::acquire(tmp.path()),
            Err(LockError::Held)
        ));
        release(child);
        DataDirLock::acquire(tmp.path()).expect("acquire after the older daemon left");
    }

    /// Windows: a second acquire, in this process or another one, is refused (the second
    /// `fondationd up` exits with `EXIT_DATA_DIR_LOCKED`); the lock goes with its holder.
    #[cfg(windows)]
    #[test]
    fn second_acquire_is_held() {
        let tmp = tempfile::tempdir().unwrap();
        let first = DataDirLock::acquire(tmp.path()).expect("first acquire");
        assert!(matches!(
            DataDirLock::acquire(tmp.path()),
            Err(LockError::Held)
        ));
        // The same file under another name (a junction to the directory, in its own tempdir).
        let links = tempfile::tempdir().unwrap();
        let alias = links.path().join("alias");
        fondation_platform::fs_link::link_or_copy(tmp.path(), &alias).expect("junction");
        assert!(matches!(DataDirLock::acquire(&alias), Err(LockError::Held)));
        fondation_platform::fs_link::remove_link(&alias).unwrap();
        drop(first);

        let child = hold_in_child(tmp.path(), "flock");
        assert!(matches!(
            DataDirLock::acquire(tmp.path()),
            Err(LockError::Held)
        ));
        release(child);
        DataDirLock::acquire(tmp.path()).expect("acquire after the holder left");
    }

    /// Windows: `release` lets a new process take the lock while this one goes on.
    #[cfg(windows)]
    #[test]
    fn release_lets_another_process_take_the_lock() {
        let tmp = tempfile::tempdir().unwrap();
        let first = DataDirLock::acquire(tmp.path()).expect("first acquire");
        first.release();
        let child = hold_in_child(tmp.path(), "flock");
        release(child);
        drop(first);
    }

    /// Windows: `up` makes a missing data directory private, and leaves an existing one alone.
    #[cfg(windows)]
    #[test]
    fn a_data_dir_up_creates_is_private_and_an_existing_one_is_left_alone() {
        use fondation_platform::secret_file::is_private;
        let tmp = tempfile::tempdir().unwrap();
        let fresh = tmp.path().join("Jean Dupont").join("data");
        assert!(create_private_if_missing(&fresh).unwrap());
        assert!(is_private(&fresh).unwrap());
        let existing = tmp.path().join("shared");
        std::fs::create_dir(&existing).unwrap();
        let before = is_private(&existing).unwrap();
        assert!(!before, "a plain folder of the temp dir is not owner-only");
        assert!(!create_private_if_missing(&existing).unwrap());
        assert_eq!(is_private(&existing).unwrap(), before);
    }

    /// Gives other accounts a right on `dir`, as `icacls /grant` does.
    #[cfg(windows)]
    fn grant(dir: &Path, who_and_what: &str) {
        let out = std::process::Command::new("icacls")
            .arg(dir)
            .args(["/grant", who_and_what])
            .output()
            .unwrap();
        assert!(out.status.success(), "{out:?}");
    }

    #[cfg(windows)]
    #[test]
    fn a_data_dir_others_write_to_is_refused_and_a_readable_one_warned_about() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join("Zoé data");
        assert_eq!(prepare_data_dir(&dir), Ok(None));
        assert!(fondation_platform::secret_file::is_private(&dir).unwrap());
        assert_eq!(prepare_data_dir(&dir), Ok(None));
        // Users: read, then what a folder made below `C:\` gives Authenticated Users.
        grant(&dir, "*S-1-5-32-545:(OI)(CI)RX");
        let warning = prepare_data_dir(&dir).unwrap().unwrap();
        assert!(warning.contains("can read"), "{warning}");
        grant(&dir, "*S-1-5-11:(OI)(CI)(IO)M");
        let refusal = prepare_data_dir(&dir).unwrap_err();
        assert_eq!(refusal.exit_code(), 77);
        let why = refusal.to_string();
        assert!(
            why.contains("can write") && why.contains("icacls") && why.contains("--data-dir"),
            "{why}"
        );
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
