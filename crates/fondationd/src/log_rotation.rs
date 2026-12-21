//! Size-based rotation of the daemon's plain stdout/stderr logs (audit OPS4).
//!
//! `fondationd service install` points launchd's `StandardOutPath` and `StandardErrorPath` at
//! `fondationd.log` and `fondationd.err.log` in the data directory, and the Mac app gives its
//! child an O_APPEND `fondationd.log`. Nothing bounded them: a daemon kept alive for months grew
//! them forever (the structured trace file rotates on its own, observability.rs).
//!
//! At start and then every `CHECK_EVERY`, a log over `ROTATE_BYTES` is renamed to `.1` (`.1` to
//! `.2`, `.2` to `.3`, the old `.3` dropped). When this process writes it through stdout or
//! stderr (same device and inode), a fresh file is opened (mode 0600, O_APPEND) and `dup2`ed
//! onto those descriptors, so the very next line lands in the new file; nothing is lost and no
//! other writer is disturbed (a renamed file keeps its writers until they exit). The live logs
//! are also narrowed to 0600: they can quote paths and provider output.
//!
//! Windows: the logon task redirects nothing, so `fondationd up` writes its log itself, through
//! the tracing subscriber, to `fondationd.log` in `paths::logs_dir` (owner-only folder). The
//! writer is a `tracing_appender` file appender that never rolls on its own (`Rotation::NEVER`)
//! behind a lock; the same size check renames the file (open handles allow it) and the writer
//! then opens a fresh one. No `dup2`.

use std::io;
use std::path::{Path, PathBuf};
use std::time::Duration;

/// Rotate a log above 10 MiB.
pub const ROTATE_BYTES: u64 = 10 * 1024 * 1024;
/// Generations kept besides the live file: `.1`, `.2`, `.3`.
pub const KEEP: usize = 3;
pub const CHECK_EVERY: Duration = Duration::from_secs(600);
/// The plain logs next to the data, as `fondationd service install` and the Mac app name them.
pub const LOG_NAMES: &[&str] = &["fondationd.log", "fondationd.err.log"];

fn generation(path: &Path, n: usize) -> PathBuf {
    let mut s = path.as_os_str().to_owned();
    s.push(format!(".{n}"));
    PathBuf::from(s)
}

/// Renames `path` to `path.1` after shifting the older generations up, when `path` is larger
/// than `max_bytes`. Returns whether it rotated. `keep` = 0 keeps no generation (the log is
/// removed).
pub fn rotate_file(path: &Path, max_bytes: u64, keep: usize) -> io::Result<bool> {
    let len = match std::fs::metadata(path) {
        Ok(m) => m.len(),
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(false),
        Err(e) => return Err(e),
    };
    if len <= max_bytes {
        return Ok(false);
    }
    if keep == 0 {
        std::fs::remove_file(path)?;
        return Ok(true);
    }
    // The oldest goes; rename(2) replaces the target atomically.
    let _ = std::fs::remove_file(generation(path, keep));
    for n in (1..keep).rev() {
        let from = generation(path, n);
        if from.exists() {
            std::fs::rename(&from, generation(path, n + 1))?;
        }
    }
    std::fs::rename(path, generation(path, 1))?;
    Ok(true)
}

/// Rotates every over-size log of `data_dir` and points the descriptors in `fds` that wrote to
/// a rotated file at its fresh replacement. Returns the rotated paths.
#[cfg(unix)]
pub fn rotate_streams(
    data_dir: &Path,
    max_bytes: u64,
    keep: usize,
    fds: &[std::os::fd::RawFd],
) -> Vec<PathBuf> {
    use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt};

    let mut rotated = Vec::new();
    for name in LOG_NAMES {
        let path = data_dir.join(name);
        let Ok(meta) = std::fs::metadata(&path) else {
            continue;
        };
        if meta.permissions().mode() & 0o077 != 0 {
            let _ = std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600));
        }
        // Descriptors of this process that write this very file.
        let writers: Vec<std::os::fd::RawFd> = fds
            .iter()
            .copied()
            .filter(|fd| fd_identity(*fd) == Some((meta.dev(), meta.ino())))
            .collect();
        match rotate_file(&path, max_bytes, keep) {
            Ok(true) => {}
            Ok(false) => continue,
            Err(e) => {
                tracing::warn!(error = %e, "daemon_log_rotate_failed");
                continue;
            }
        }
        rotated.push(path.clone());
        if writers.is_empty() {
            continue;
        }
        let fresh = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .mode(0o600)
            .open(&path);
        match fresh {
            Ok(file) => {
                use std::os::fd::AsRawFd;
                for fd in writers {
                    // SAFETY: both descriptors are open; dup2 atomically replaces `fd`.
                    unsafe {
                        libc::dup2(file.as_raw_fd(), fd);
                    }
                }
                // `file` closes its own descriptor; the dup2ed copies stay open.
            }
            Err(e) => tracing::warn!(error = %e, "daemon_log_reopen_failed"),
        }
    }
    rotated
}

#[cfg(unix)]
fn fd_identity(fd: std::os::fd::RawFd) -> Option<(u64, u64)> {
    // SAFETY: fstat only writes into the zeroed struct we own.
    let mut st: libc::stat = unsafe { std::mem::zeroed() };
    let rc = unsafe { libc::fstat(fd, &mut st) };
    if rc != 0 {
        return None;
    }
    #[allow(clippy::unnecessary_cast)]
    Some((st.st_dev as u64, st.st_ino as u64))
}

/// At start: rotates the plain logs of `data_dir` that stdout or stderr writes, then checks
/// them every `CHECK_EVERY` for as long as the daemon runs. Call inside the tokio runtime.
#[cfg(unix)]
pub fn start(data_dir: &Path) {
    let dir = data_dir.to_path_buf();
    for p in rotate_streams(&dir, ROTATE_BYTES, KEEP, &[1, 2]) {
        tracing::info!(file = %p.display(), "daemon_log_rotated");
    }
    tokio::spawn(async move {
        let mut tick = tokio::time::interval(CHECK_EVERY);
        tick.tick().await;
        loop {
            tick.tick().await;
            let d = dir.clone();
            let _ = tokio::task::spawn_blocking(move || {
                rotate_streams(&d, ROTATE_BYTES, KEEP, &[1, 2])
            })
            .await;
        }
    });
}

/// The daemon's own log file on Windows, reopened after each rotation. Cloning shares it.
#[cfg(windows)]
#[derive(Clone)]
pub struct LogFile {
    inner: std::sync::Arc<std::sync::Mutex<tracing_appender::rolling::RollingFileAppender>>,
    path: PathBuf,
}

#[cfg(windows)]
impl LogFile {
    /// Opens (appends to) `dir/name`, creating `dir`.
    pub fn open(dir: &Path, name: &str) -> io::Result<Self> {
        Ok(Self {
            inner: std::sync::Arc::new(std::sync::Mutex::new(Self::appender(dir, name)?)),
            path: dir.join(name),
        })
    }

    /// `tracing_appender::rolling::never`, with the error returned instead of a panic.
    fn appender(
        dir: &Path,
        name: &str,
    ) -> io::Result<tracing_appender::rolling::RollingFileAppender> {
        tracing_appender::rolling::RollingFileAppender::builder()
            .rotation(tracing_appender::rolling::Rotation::NEVER)
            .filename_prefix(name)
            .build(dir)
            .map_err(io::Error::other)
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    /// Points the writer at a fresh file at `path` (after a rotation renamed the old one).
    fn reopen(&self) -> io::Result<()> {
        let (Some(dir), Some(name)) = (self.path.parent(), self.path.file_name()) else {
            return Err(io::Error::other("log path without a folder"));
        };
        let fresh = Self::appender(dir, &name.to_string_lossy())?;
        // The old appender drops here, closing the renamed file.
        *self.inner.lock().unwrap_or_else(|e| e.into_inner()) = fresh;
        Ok(())
    }
}

#[cfg(windows)]
impl io::Write for LogFile {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.inner
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .write(buf)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.inner.lock().unwrap_or_else(|e| e.into_inner()).flush()
    }
}

#[cfg(windows)]
impl<'a> tracing_subscriber::fmt::MakeWriter<'a> for LogFile {
    type Writer = LogFile;
    fn make_writer(&'a self) -> Self::Writer {
        self.clone()
    }
}

/// The log file `fondationd up` writes, rotated by `start`.
#[cfg(windows)]
static LIVE: std::sync::OnceLock<LogFile> = std::sync::OnceLock::new();

/// Windows: opens `fondationd.log` in the logs folder of `data_dir` for the tracing subscriber.
#[cfg(windows)]
pub fn daemon_log_file(data_dir: &Path) -> io::Result<LogFile> {
    let dir = fondation_platform::paths::logs_dir(data_dir);
    fondation_platform::secret_file::ensure_private_dir(&dir)?;
    let file = LogFile::open(&dir, LOG_NAMES[0])?;
    let _ = LIVE.set(file.clone());
    Ok(file)
}

/// Rotates every over-size log of `logs_dir`; a rotated `live` file is reopened. Returns the
/// rotated paths.
#[cfg(windows)]
pub fn rotate_logs(
    logs_dir: &Path,
    max_bytes: u64,
    keep: usize,
    live: Option<&LogFile>,
) -> Vec<PathBuf> {
    let mut rotated = Vec::new();
    for name in LOG_NAMES {
        let path = logs_dir.join(name);
        match rotate_file(&path, max_bytes, keep) {
            Ok(true) => {}
            Ok(false) => continue,
            Err(e) => {
                tracing::warn!(error = %e, "daemon_log_rotate_failed");
                continue;
            }
        }
        if let Some(live) = live.filter(|l| l.path() == path)
            && let Err(e) = live.reopen()
        {
            tracing::warn!(error = %e, "daemon_log_reopen_failed");
        }
        rotated.push(path);
    }
    rotated
}

/// At start: rotates the logs of `data_dir`'s logs folder, then checks them every
/// `CHECK_EVERY` for as long as the daemon runs. Call inside the tokio runtime.
#[cfg(windows)]
pub fn start(data_dir: &Path) {
    let dir = fondation_platform::paths::logs_dir(data_dir);
    for p in rotate_logs(&dir, ROTATE_BYTES, KEEP, LIVE.get()) {
        tracing::info!(file = %p.display(), "daemon_log_rotated");
    }
    tokio::spawn(async move {
        let mut tick = tokio::time::interval(CHECK_EVERY);
        tick.tick().await;
        loop {
            tick.tick().await;
            let d = dir.clone();
            let _ = tokio::task::spawn_blocking(move || {
                rotate_logs(&d, ROTATE_BYTES, KEEP, LIVE.get())
            })
            .await;
        }
    });
}

#[cfg(not(any(unix, windows)))]
pub fn start(_data_dir: &Path) {}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn small_logs_stay() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("fondationd.log");
        std::fs::write(&p, b"short").unwrap();
        assert!(!rotate_file(&p, 10, KEEP).unwrap());
        assert!(!rotate_file(&dir.path().join("missing.log"), 10, KEEP).unwrap());
        assert_eq!(std::fs::read(&p).unwrap(), b"short");
    }

    #[test]
    fn rotation_keeps_three_generations() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("fondationd.log");
        for round in 0..5u8 {
            std::fs::write(&p, vec![b'a' + round; 20]).unwrap();
            assert!(rotate_file(&p, 10, KEEP).unwrap());
            assert!(!p.exists());
        }
        // Newest in .1 (round 4 = 'e'), oldest kept in .3 (round 2 = 'c'), nothing beyond.
        assert_eq!(std::fs::read(generation(&p, 1)).unwrap()[0], b'e');
        assert_eq!(std::fs::read(generation(&p, 2)).unwrap()[0], b'd');
        assert_eq!(std::fs::read(generation(&p, 3)).unwrap()[0], b'c');
        assert!(!generation(&p, 4).exists());
    }

    #[test]
    fn keep_zero_removes_the_log() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("fondationd.log");
        std::fs::write(&p, vec![0u8; 20]).unwrap();
        assert!(rotate_file(&p, 10, 0).unwrap());
        assert!(!p.exists() && !generation(&p, 1).exists());
    }

    #[cfg(unix)]
    #[test]
    fn a_live_writer_moves_to_the_fresh_file() {
        use std::io::Write;
        use std::os::fd::{FromRawFd, IntoRawFd};
        use std::os::unix::fs::PermissionsExt;

        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("fondationd.log");
        let mut f = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(&p)
            .unwrap();
        f.write_all(&[b'x'; 64]).unwrap();
        std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o644)).unwrap();
        let fd = f.into_raw_fd();

        let rotated = rotate_streams(dir.path(), 32, KEEP, &[fd]);
        assert_eq!(rotated, vec![p.clone()]);

        // SAFETY: `fd` came from `into_raw_fd` above and is owned here only.
        let mut f = unsafe { std::fs::File::from_raw_fd(fd) };
        f.write_all(b"after\n").unwrap();
        drop(f);
        assert_eq!(std::fs::read(&p).unwrap(), b"after\n");
        assert_eq!(std::fs::read(generation(&p, 1)).unwrap().len(), 64);
        assert_eq!(
            std::fs::metadata(&p).unwrap().permissions().mode() & 0o777,
            0o600
        );
        // Under the limit now: a second pass changes nothing.
        assert!(rotate_streams(dir.path(), 32, KEEP, &[fd]).is_empty());
    }

    #[cfg(windows)]
    #[test]
    fn the_live_log_file_reopens_after_rotation() {
        use std::io::Write;

        let dir = tempfile::tempdir().unwrap();
        let logs = dir.path().join("Jean Dupont").join("logs");
        let mut f = LogFile::open(&logs, LOG_NAMES[0]).unwrap();
        let p = logs.join(LOG_NAMES[0]);
        f.write_all(&[b'x'; 64]).unwrap();

        // Renamed while open, then the writer moves to a fresh file.
        assert_eq!(rotate_logs(&logs, 32, KEEP, Some(&f)), vec![p.clone()]);
        f.clone().write_all(b"after\n").unwrap();
        f.flush().unwrap();
        assert_eq!(std::fs::read(&p).unwrap(), b"after\n");
        assert_eq!(std::fs::read(generation(&p, 1)).unwrap().len(), 64);
        assert!(rotate_logs(&logs, 32, KEEP, Some(&f)).is_empty());
        // Drop all handles before the temp folder goes.
        drop(f);
    }
}
