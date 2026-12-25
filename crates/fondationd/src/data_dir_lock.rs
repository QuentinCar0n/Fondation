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
//! another data directory is refused (final review I2).
//!
//! On macOS `flock` and `fcntl` locks on one file conflict, even inside one process (a `flock`
//! shows to `F_GETLK` with pid -1), so the daemon takes only the POSIX lock there; a daemon of an
//! older build, which holds a `flock`, still makes it exit with `EXIT_DATA_DIR_LOCKED`. Elsewhere
//! (Linux) the two are independent: the daemon takes the `flock` first, as older builds did, then
//! the POSIX lock.
//!
//! A program the daemon started never keeps the lock: the descriptor is close-on-exec. Only a
//! child caught between `fork` and `exec` still has it, and there the `flock` (not the POSIX
//! lock) outlives a daemon that ends or re-executes itself at that moment. `acquire` waits for
//! such a child, see `FORK_WAIT`.
//!
//! POSIX locks have one trap: closing ANY descriptor of the file in this process drops them. The
//! daemon therefore opens `daemon.lock` once, in `DataDirLock::acquire`, called once by
//! `fondationd up`, keeps that descriptor until it exits, and nothing else in the process opens
//! the file. A second `acquire` of a file this process already holds answers `Held` without
//! opening it.

use std::fs::{File, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

/// Lock file, held for the lifetime of the daemon. Never deleted: its content is irrelevant.
pub const LOCK_FILE: &str = "daemon.lock";
/// Sidecar naming the daemon that owns the directory: `{"pid": 123, "port": 7480}`.
pub const SIDECAR_FILE: &str = "daemon.json";
/// Exit code of `fondationd up` when another daemon already owns the data directory
/// (`EX_TEMPFAIL`). The macOS app reads it to adopt the running daemon instead of failing.
pub const EXIT_DATA_DIR_LOCKED: i32 = 75;

/// How long `acquire` waits for a `flock` that no daemon of this build owns: a child of the
/// daemon before, not yet at its `exec`. A daemon of an older build looks the same, so it is
/// reported after this time. A daemon of this build also has the POSIX lock: reported at once.
#[cfg(not(target_os = "macos"))]
const FORK_WAIT: std::time::Duration = std::time::Duration::from_secs(2);

/// Lock files (device, inode) this process holds or is taking. Checked before opening, since
/// opening and closing the file again would release this process's POSIX lock.
static HELD: Mutex<Vec<(u64, u64)>> = Mutex::new(Vec::new());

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
    key: (u64, u64),
    dir: PathBuf,
}

impl DataDirLock {
    /// Takes the lock. Another daemon is reported at once; `FORK_WAIT` tells the one wait. A
    /// sidecar left by a previous daemon (crash, kill) is removed: its pid and port describe a
    /// process that no longer owns the directory.
    pub fn acquire(dir: &Path) -> Result<Self, LockError> {
        use std::os::unix::fs::MetadataExt;
        std::fs::create_dir_all(dir).map_err(LockError::Io)?;
        let path = dir.join(LOCK_FILE);
        let mut held = HELD.lock().unwrap_or_else(|e| e.into_inner());
        if let Ok(meta) = std::fs::metadata(&path)
            && held.contains(&(meta.dev(), meta.ino()))
        {
            return Err(LockError::Held);
        }
        let file = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(&path)
            .map_err(LockError::Io)?;
        let meta = file.metadata().map_err(LockError::Io)?;
        let key = (meta.dev(), meta.ino());
        if held.contains(&key) {
            // Reached through another name: never close it (`file` is leaked on purpose).
            std::mem::forget(file);
            return Err(LockError::Held);
        }
        // Named before the locks are taken: no other `acquire` opens the file while this one waits.
        held.push(key);
        drop(held);
        if let Err(e) = take_locks(&file) {
            close(file, key);
            return Err(e);
        }
        let _ = std::fs::remove_file(dir.join(SIDECAR_FILE));
        Ok(Self {
            file: Some(file),
            key,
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

fn take_locks(file: &File) -> Result<(), LockError> {
    #[cfg(not(target_os = "macos"))]
    take_flock(file)?;
    set_posix_write_lock(file)
}

/// Closes (and unlocks) the file before another `acquire` of it can run.
fn close(file: File, key: (u64, u64)) {
    let mut held = HELD.lock().unwrap_or_else(|e| e.into_inner());
    drop(file);
    held.retain(|k| *k != key);
}

#[cfg(not(target_os = "macos"))]
fn take_flock(file: &File) -> Result<(), LockError> {
    use std::fs::TryLockError;
    let started = std::time::Instant::now();
    loop {
        match file.try_lock() {
            Ok(()) => return Ok(()),
            Err(TryLockError::Error(e)) => return Err(LockError::Io(e)),
            Err(TryLockError::WouldBlock)
                if started.elapsed() >= FORK_WAIT || posix_lock_holder(file).is_some() =>
            {
                return Err(LockError::Held);
            }
            Err(TryLockError::WouldBlock) => {
                std::thread::sleep(std::time::Duration::from_millis(10));
            }
        }
    }
}

/// `F_SETLK` with `F_WRLCK` over the whole file (`l_start` 0, `l_len` 0), without waiting.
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
#[cfg(any(test, not(target_os = "macos")))]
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
    // The constant is a `c_short` on macOS and a `c_int` on Linux.
    let unlocked: libc::c_short = libc::F_UNLCK as _;
    (fl.l_type != unlocked).then_some(fl.l_pid)
}

impl Drop for DataDirLock {
    fn drop(&mut self) {
        self.remove_sidecar();
        if let Some(file) = self.file.take() {
            close(file, self.key);
        }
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
        // The refused second attempt did not open and close the file: the POSIX lock stays.
        assert_eq!(
            probe(&tmp.path().join(LOCK_FILE)),
            std::process::id().to_string()
        );
        drop(first);
        DataDirLock::acquire(tmp.path()).expect("acquire after drop");
    }

    /// A program the daemon started and that still runs after it does not keep the lock.
    #[test]
    fn a_running_child_does_not_keep_the_lock() {
        let tmp = tempfile::tempdir().unwrap();
        let first = DataDirLock::acquire(tmp.path()).unwrap();
        // `spawn` returns once the child is past its `exec`.
        let mut child = std::process::Command::new("sleep")
            .arg("30")
            .spawn()
            .unwrap();
        drop(first);
        let again = DataDirLock::acquire(tmp.path());
        assert!(child.try_wait().unwrap().is_none(), "the child still runs");
        let _ = child.kill();
        let _ = child.wait();
        again.expect("acquire while the child runs");
    }

    /// The daemon ends, or re-executes itself, while a thread is starting a program: the child
    /// has the descriptor until its `exec`. The next daemon waits for it instead of giving up.
    #[test]
    fn a_child_before_its_exec_does_not_refuse_the_next_daemon() {
        use std::io::Read;
        use std::os::fd::AsRawFd;
        use std::os::unix::process::CommandExt;
        let tmp = tempfile::tempdir().unwrap();
        let first = DataDirLock::acquire(tmp.path()).unwrap();
        let (mut forked, child_side) = std::io::pipe().unwrap();
        let mut command = std::process::Command::new("true");
        let fd = child_side.as_raw_fd();
        // SAFETY: only `write` and `usleep`, both async-signal-safe; `child_side` is open until
        // the thread below ends.
        unsafe {
            command.pre_exec(move || {
                libc::write(fd, b"f".as_ptr().cast(), 1);
                libc::usleep(400_000);
                Ok(())
            });
        }
        let starting = std::thread::spawn(move || {
            let status = command.status();
            drop(child_side);
            status
        });
        forked.read_exact(&mut [0]).unwrap();
        drop(first);
        let again = DataDirLock::acquire(tmp.path());
        assert!(starting.join().unwrap().unwrap().success());
        again.expect("acquire after the child's exec");
    }

    /// Another daemon of this build is reported at once: the app adopts it.
    #[test]
    fn a_running_daemon_is_reported_without_a_wait() {
        let tmp = tempfile::tempdir().unwrap();
        let child = hold_in_child(tmp.path(), "both");
        let started = std::time::Instant::now();
        let refused = DataDirLock::acquire(tmp.path());
        let waited = started.elapsed();
        release(child);
        assert!(matches!(refused, Err(LockError::Held)));
        assert!(waited < std::time::Duration::from_secs(1), "{waited:?}");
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

    /// Env var naming the file the probe child queries (see `posix_lock_probe_child`).
    const PROBE_ENV: &str = "FONDATIOND_TEST_POSIX_LOCK_PROBE";

    /// Not a test on its own: run by `another_process_sees_the_holder_pid` as a child process
    /// (POSIX locks are per process, so the holder is invisible to `F_GETLK` from itself).
    /// Prints `holder=<pid>` or `holder=none`.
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
    /// `flock`: the hold child takes a `flock` instead, like a daemon of an older build. `both`:
    /// the locks of a daemon of this build.
    const HOLD_KIND_ENV: &str = "FONDATIOND_TEST_LOCK_HOLD_KIND";

    /// Not a test on its own: a child that holds a POSIX write lock on the file
    /// named by `HOLD_ENV`, prints `lock_ready`, and keeps it until its stdin closes.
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
        let kind = std::env::var(HOLD_KIND_ENV).unwrap_or_default();
        // On macOS the two conflict, and the daemon takes only the POSIX lock.
        if kind == "flock" || (kind == "both" && cfg!(not(target_os = "macos"))) {
            file.try_lock().expect("hold flock");
        }
        if kind != "flock" {
            set_posix_write_lock(&file).expect("hold");
        }
        println!("lock_ready");
        let mut sink = Vec::new();
        let _ = std::io::Read::read_to_end(&mut std::io::stdin(), &mut sink);
        drop(file);
    }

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

    #[test]
    fn another_process_sees_the_holder_pid() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join(LOCK_FILE);
        let lock = DataDirLock::acquire(tmp.path()).unwrap();
        assert_eq!(probe(&path), std::process::id().to_string());
        // Writing the sidecar opens other files of the directory, never the lock file.
        lock.write_sidecar(7480).unwrap();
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

    #[test]
    fn acquire_clears_a_stale_sidecar() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join(SIDECAR_FILE);
        std::fs::write(&path, r#"{"pid":1,"port":1}"#).unwrap();
        let _lock = DataDirLock::acquire(tmp.path()).unwrap();
        assert!(!path.exists());
    }
}
