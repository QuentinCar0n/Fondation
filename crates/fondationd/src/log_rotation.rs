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

#[cfg(not(unix))]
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
}
