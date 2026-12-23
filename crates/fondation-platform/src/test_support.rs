//! Tests only (feature `test-support`, turned on by dev-dependencies): what a test does when the
//! machine lacks something it needs, and scripts a test starts right after it wrote them.

use std::io::Write;

/// Whether the machines of the CI have what a test needs.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OnCi {
    /// They have it: a skip there would prove nothing and nobody would see it, so it fails.
    Has,
    /// A runner image may lack it: the test may skip there too.
    MayLack,
}

/// A test that cannot run on this machine calls this, then returns. With `CI` set and
/// [`OnCi::Has`] it fails; else it says why, past the output capture of the test harness: the
/// line shows in the log of a run that passes.
#[track_caller]
pub fn skip(ci: OnCi, why: &str) {
    let at = std::panic::Location::caller();
    match skip_line(ci, std::env::var_os("CI").is_some(), why) {
        Ok(line) => {
            let _ = writeln!(std::io::stderr(), "{line} ({}:{})", at.file(), at.line());
        }
        Err(e) => panic!("{e}"),
    }
}

fn skip_line(ci: OnCi, in_ci: bool, why: &str) -> Result<String, String> {
    if in_ci && ci == OnCi::Has {
        return Err(format!(
            "this test cannot run here, and in CI it must: {why}"
        ));
    }
    Ok(format!("skipped: {why}"))
}

/// Makes the script a test just wrote startable: mode 0755, then waits until no process holds it
/// open for writing. A process another test thread starts while the script is being written
/// inherits that descriptor for a moment, and Linux then refuses to start the script with "Text
/// file busy" (`ETXTBSY`).
#[cfg(unix)]
pub fn make_script_startable(path: &std::path::Path) {
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
    #[cfg(target_os = "linux")]
    {
        let start = std::time::Instant::now();
        while open_for_writing(path) {
            assert!(
                start.elapsed() < std::time::Duration::from_secs(10),
                "{} stays open for writing",
                path.display()
            );
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
    }
}

/// Whether a process holds `path` open for writing: the kernel then refuses a read lease with
/// `EAGAIN`, for the same reason it refuses to start the file. A file system without leases
/// says nothing (`false`).
#[cfg(target_os = "linux")]
fn open_for_writing(path: &std::path::Path) -> bool {
    use std::os::fd::AsRawFd;
    let file = std::fs::File::open(path).unwrap();
    // SAFETY: the descriptor is open for the call; closing the file gives the lease back.
    let got = unsafe { libc::fcntl(file.as_raw_fd(), libc::F_SETLEASE, libc::F_RDLCK) };
    got != 0 && std::io::Error::last_os_error().raw_os_error() == Some(libc::EAGAIN)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_skip_fails_in_ci_when_the_runner_has_it() {
        assert!(skip_line(OnCi::Has, true, "no browser").is_err_and(|e| e.contains("no browser")));
        assert_eq!(
            skip_line(OnCi::Has, false, "no browser").unwrap(),
            "skipped: no browser"
        );
        assert!(skip_line(OnCi::MayLack, true, "no ffmpeg").is_ok());
    }

    /// The writer is this process, as a child started in between would be.
    #[cfg(target_os = "linux")]
    #[test]
    fn a_script_still_open_for_writing_is_waited_for() {
        let dir = tempfile::tempdir().unwrap();
        let script = dir.path().join("fake");
        std::fs::write(&script, "#!/bin/sh\nexit 0\n").unwrap();
        let writer = std::fs::OpenOptions::new()
            .append(true)
            .open(&script)
            .unwrap();
        let held = std::time::Duration::from_millis(300);
        let closes = std::thread::spawn(move || {
            std::thread::sleep(held);
            drop(writer);
        });
        let start = std::time::Instant::now();
        make_script_startable(&script);
        assert!(start.elapsed() >= held / 2, "{:?}", start.elapsed());
        assert!(
            std::process::Command::new(&script)
                .status()
                .unwrap()
                .success()
        );
        closes.join().unwrap();
    }
}
