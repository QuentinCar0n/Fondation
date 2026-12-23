//! A folder for a test of a whole daemon, gone once the program of the tests has ended.

#[cfg(windows)]
use std::path::Path;
#[cfg(windows)]
use std::time::{Duration, Instant};

/// How long the cleaner tries.
#[cfg(windows)]
const LIMIT: Duration = Duration::from_secs(30);

/// The folder of a test. Windows: the daemon keeps its database open until this program ends (the
/// automations of a data folder live as long as the process), and an open file cannot be removed:
/// [`folder_cleaner`] finishes the removal then.
pub fn test_dir() -> tempfile::TempDir {
    let dir = tempfile::tempdir().unwrap();
    #[cfg(windows)]
    {
        use std::io::Write;
        use std::process::{Child, Command, Stdio};
        use std::sync::{Mutex, OnceLock};
        // Its stdin is never closed: the end of this program does it, which is what the cleaner waits for.
        static CLEANER: OnceLock<Mutex<Child>> = OnceLock::new();
        let cleaner = CLEANER.get_or_init(|| {
            let child = Command::new(std::env::current_exe().unwrap())
                .args(["--exact", "test_dir::folder_cleaner", "--ignored"])
                .env(CLEANER_ENV, "1")
                .stdin(Stdio::piped())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
                .unwrap();
            Mutex::new(child)
        });
        let mut cleaner = cleaner.lock().unwrap();
        let stdin = cleaner.stdin.as_mut().unwrap();
        writeln!(stdin, "{}", dir.path().display()).unwrap();
    }
    dir
}

#[cfg(windows)]
const CLEANER_ENV: &str = "FONDATION_TEST_FOLDER_CLEANER";

/// Removes the folders named on its stdin once that is closed.
#[cfg(windows)]
#[test]
#[ignore = "child process of test_dir"]
fn folder_cleaner() {
    if std::env::var_os(CLEANER_ENV).is_none() {
        return;
    }
    let names = std::io::read_to_string(std::io::stdin()).unwrap();
    let start = Instant::now();
    for dir in names.lines().map(Path::new) {
        while dir.exists() && std::fs::remove_dir_all(dir).is_err() && start.elapsed() < LIMIT {
            std::thread::sleep(Duration::from_millis(50));
        }
    }
}
