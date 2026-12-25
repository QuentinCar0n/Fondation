//! A small process that stops a browser when its host ends, however the host ends: a crash, SIGKILL,
//! a normal return with the browser in a static, or an `exec` in place, which keeps the pid. It
//! waits for the end of its input: the system closes that pipe in each of these cases.

use std::io;
use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::{Child, Command, Stdio};

use crate::FOLDER_PREFIX;

/// Prints when the process `$1` started: clock ticks since the boot on Linux, a date elsewhere.
const START: &str = r#"start() { if [ -r "/proc/$1/stat" ]; then sed 's/.*) //' "/proc/$1/stat" | cut -d ' ' -f 20; else TZ=UTC LC_ALL=C ps -o lstart= -p "$1"; fi; }; "#;

/// At the end of the input: stops the browser `$1` if it is still the process that started at `$2`,
/// then removes the folder `$3`. The helpers of the browser may write for a moment more, or make the
/// folder again, so it looks a second later. On one line, for `ps`.
const WATCH: &str = r#"read -r _; [ "$(start "$1")" = "$2" ] && kill -9 "$1"; for _ in 1 2 3 4 5; do [ -n "$3" ] && [ ! -L "$3" ] || break; rm -rf -- "$3"; sleep 1; [ -d "$3" ] || break; done"#;

/// Watches over `browser`, a child of this process that nobody has waited for yet, so its pid is its
/// own. `folder` is removed only if [`is_ours`].
pub(crate) fn watch(browser: u32, folder: &Path) -> io::Result<Child> {
    let out = Command::new("/bin/sh")
        .args(["-c", &format!("{START}start \"$1\""), "sh"])
        .arg(browser.to_string())
        .output()?;
    let start = String::from_utf8_lossy(&out.stdout);
    // As `$(...)` in the watcher: only the end of the line goes, not the spaces of `ps` on macOS.
    let start = start.trim_end_matches('\n');
    if start.is_empty() {
        return Err(io::Error::other("no start time"));
    }
    let folder = if is_ours(folder) {
        folder
    } else {
        Path::new("")
    };
    watcher(browser, start, folder)
}

/// In its own group, so that a Ctrl-C does not end it first.
fn watcher(browser: u32, start: &str, folder: &Path) -> io::Result<Child> {
    Command::new("/bin/sh")
        .args(["-c", &format!("{START}{WATCH}"), "sh"])
        .arg(browser.to_string())
        .arg(start)
        .arg(folder)
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .process_group(0)
        .spawn()
}

/// A folder this process made for a browser: an absolute path, right inside the temporary folder,
/// with our name, a real folder and not a link.
fn is_ours(folder: &Path) -> bool {
    let named = |name: &std::ffi::OsStr| name.to_string_lossy().starts_with(FOLDER_PREFIX);
    folder.is_absolute()
        && folder.parent() == Some(std::env::temp_dir().as_path())
        && folder.file_name().is_some_and(named)
        && std::fs::symlink_metadata(folder).is_ok_and(|m| m.is_dir())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Ends by itself, with success, when nothing stops it.
    fn dummy_browser() -> Child {
        Command::new("sleep").arg("20").spawn().unwrap()
    }

    fn folder() -> tempfile::TempDir {
        let folder = tempfile::Builder::new()
            .prefix(FOLDER_PREFIX)
            .tempdir()
            .unwrap();
        std::fs::write(folder.path().join("Cookies"), b"x").unwrap();
        folder
    }

    /// The end of the host, as the watcher sees it.
    fn host_ends(mut watcher: Child) {
        drop(watcher.stdin.take());
        assert!(watcher.wait().unwrap().code().is_some());
    }

    #[test]
    fn the_browser_and_its_folder_go_with_the_host() {
        let (mut browser, folder) = (dummy_browser(), folder());
        let watcher = watch(browser.id(), folder.path()).unwrap();
        assert!(browser.try_wait().unwrap().is_none() && folder.path().exists());
        host_ends(watcher);
        assert!(!browser.wait().unwrap().success());
        assert!(!folder.path().exists());
    }

    /// A helper of the browser that ends last makes the folder again.
    #[test]
    fn a_folder_made_again_goes_too() {
        let (mut browser, folder) = (dummy_browser(), folder());
        let watcher = watch(browser.id(), folder.path()).unwrap();
        let path = folder.path().to_path_buf();
        let helper = std::thread::spawn(move || {
            while path.exists() {
                std::thread::sleep(std::time::Duration::from_millis(5));
            }
            std::fs::create_dir(&path).unwrap();
        });
        host_ends(watcher);
        browser.wait().unwrap();
        helper.join().unwrap();
        assert!(!folder.path().exists());
    }

    /// The pid of the browser went to a program that started at another time.
    #[test]
    fn another_process_with_the_same_pid_goes_on() {
        let (mut other, folder) = (dummy_browser(), folder());
        host_ends(watcher(other.id(), "1", folder.path()).unwrap());
        assert!(other.try_wait().unwrap().is_none());
        other.kill().unwrap();
        other.wait().unwrap();
        assert!(!folder.path().exists());
    }

    #[test]
    fn a_folder_we_did_not_make_stays() {
        let ours = folder();
        assert!(is_ours(ours.path()));
        let elsewhere = ours.path().join("fondation-browser-inside");
        let other_name = tempfile::tempdir().unwrap();
        let link = std::env::temp_dir().join(format!("{FOLDER_PREFIX}link-{}", std::process::id()));
        std::fs::create_dir(&elsewhere).unwrap();
        std::os::unix::fs::symlink(other_name.path(), &link).unwrap();
        let relative = Path::new("fondation-browser-relative");
        for path in [&elsewhere, other_name.path(), &link, relative] {
            assert!(!is_ours(path), "{}", path.display());
            let mut browser = dummy_browser();
            host_ends(watch(browser.id(), path).unwrap());
            assert!(!browser.wait().unwrap().success());
        }
        assert!(elsewhere.exists() && other_name.path().exists());
        assert!(link.symlink_metadata().is_ok());
        std::fs::remove_file(&link).unwrap();
    }

    /// The folder became a link after the start: neither the link nor its target goes.
    #[test]
    fn a_link_in_place_of_the_folder_stays() {
        let (mut browser, folder, target) =
            (dummy_browser(), folder(), tempfile::tempdir().unwrap());
        let watcher = watch(browser.id(), folder.path()).unwrap();
        std::fs::remove_dir_all(folder.path()).unwrap();
        std::os::unix::fs::symlink(target.path(), folder.path()).unwrap();
        host_ends(watcher);
        browser.wait().unwrap();
        assert!(folder.path().symlink_metadata().is_ok() && target.path().exists());
        std::fs::remove_file(folder.path()).unwrap();
    }
}
