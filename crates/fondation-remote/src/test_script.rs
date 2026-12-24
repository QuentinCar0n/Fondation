//! Scripts that a test writes and runs at once.

use std::io::Write;
use std::path::PathBuf;
use std::process::{Command, Stdio};

/// Writes `body` to `path` as a program. Another process writes the file: a program that another
/// test starts at this moment holds the open files of this process for a short time, and Linux
/// does not run a file that is open for writing ("Text file busy").
pub(crate) fn write_script(path: impl Into<PathBuf>, body: &str) -> PathBuf {
    let path = path.into();
    let mut shell = Command::new("/bin/sh")
        .args(["-c", r#"cat > "$0" && chmod 755 "$0""#])
        .arg(&path)
        .stdin(Stdio::piped())
        .spawn()
        .unwrap();
    let mut input = shell.stdin.take().unwrap();
    input.write_all(body.as_bytes()).unwrap();
    drop(input);
    assert!(shell.wait().unwrap().success(), "{}", path.display());
    path
}
