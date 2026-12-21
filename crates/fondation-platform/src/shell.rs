//! The shell used to run scripts.

use std::path::PathBuf;
use std::process::Command;

/// A command running `script` through the platform shell: `/bin/zsh -c` if present else
/// `/bin/sh -c` on Unix; `powershell.exe -NoProfile -NonInteractive -Command` on Windows.
pub fn script_command(script: &str) -> Command {
    #[cfg(windows)]
    {
        let mut c = Command::new("powershell.exe");
        c.args(["-NoProfile", "-NonInteractive", "-Command", script]);
        c
    }
    #[cfg(not(windows))]
    {
        let mut c = Command::new(crate::unix::posix_shell());
        c.args(["-c", script]);
        c
    }
}

/// The shell program itself (not its arguments): zsh or sh on Unix, `powershell.exe` on Windows.
pub fn login_shell() -> PathBuf {
    #[cfg(windows)]
    {
        PathBuf::from("powershell.exe")
    }
    #[cfg(not(windows))]
    {
        PathBuf::from(crate::unix::posix_shell())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn script_command_runs_echo() {
        let out = script_command("echo hello").output().unwrap();
        assert!(out.status.success());
        assert_eq!(String::from_utf8_lossy(&out.stdout).trim(), "hello");
    }
}
