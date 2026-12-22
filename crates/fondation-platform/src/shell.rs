//! The shell used to run scripts.

use std::path::PathBuf;
use std::process::Command;

/// Lines run before the script on Windows: no progress records on stderr, UTF-8 output (without
/// a BOM; a daemon without a console cannot set the console page, so the setter may fail), and
/// a clean `$LASTEXITCODE`.
#[cfg(windows)]
const PS_PRELUDE: &str = "$ProgressPreference = 'SilentlyContinue'\n\
try { [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false) } catch {}\n\
$OutputEncoding = [Text.UTF8Encoding]::new($false)\n\
$global:LASTEXITCODE = 0\n";

/// Lines run after the script on Windows, so its status comes back as with `sh -c`: the last
/// statement failed: the exit code of its native command, else 1; it succeeded: 0. Without
/// this, `-Command` turns any native exit code into 1 or 0.
#[cfg(windows)]
const PS_EPILOGUE: &str =
    "\nif (-not $?) { if ($LASTEXITCODE) { exit $LASTEXITCODE } else { exit 1 } }\nexit 0";

/// A command running `script` through the platform shell: `/bin/zsh -c` if present else
/// `/bin/sh -c` on Unix; `powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass
/// -Command` on Windows, output in UTF-8 and the script's exit code returned.
pub fn script_command(script: &str) -> Command {
    #[cfg(windows)]
    {
        let mut c = Command::new("powershell.exe");
        c.args([
            "-NoProfile",
            "-NonInteractive",
            "-ExecutionPolicy",
            "Bypass",
            "-Command",
            &format!("{PS_PRELUDE}{script}{PS_EPILOGUE}"),
        ]);
        c
    }
    #[cfg(not(windows))]
    {
        let mut c = Command::new(crate::unix::posix_shell());
        c.args(["-c", script]);
        c
    }
}

/// `unix_program unix_flags... script` on Unix, exactly as the call site gives them (a site that
/// wants `/bin/sh` or a login shell keeps it); [`script_command`] on Windows.
pub fn script_command_or(unix_program: &str, unix_flags: &[&str], script: &str) -> Command {
    #[cfg(windows)]
    {
        let _ = (unix_program, unix_flags);
        script_command(script)
    }
    #[cfg(not(windows))]
    {
        let mut c = Command::new(unix_program);
        c.args(unix_flags).arg(script);
        c
    }
}

/// Like [`script_command_or`], the script's stderr going to its stdout, both read from the
/// returned pipe; stdin is null. Unix appends ` 2>&1` to the script as the sites always did;
/// Windows hands one pipe to both streams (a `2>&1` in PowerShell covers only the last
/// statement). The command holds write ends: drop it once spawned, or the reader never ends.
pub fn merged_script_command(
    unix_program: &str,
    unix_flags: &[&str],
    script: &str,
) -> std::io::Result<(Command, std::io::PipeReader)> {
    let (reader, writer) = std::io::pipe()?;
    #[cfg(windows)]
    let mut c = {
        let mut c = script_command_or(unix_program, unix_flags, script);
        c.stderr(writer.try_clone()?);
        c
    };
    #[cfg(not(windows))]
    let mut c = {
        let mut c = script_command_or(unix_program, unix_flags, &format!("{script} 2>&1"));
        c.stderr(std::process::Stdio::null());
        c
    };
    c.stdin(std::process::Stdio::null()).stdout(writer);
    Ok((c, reader))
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
    use std::io::Read;

    #[test]
    fn script_command_runs_echo() {
        let out = script_command("echo hello").output().unwrap();
        assert!(out.status.success());
        assert_eq!(String::from_utf8_lossy(&out.stdout).trim(), "hello");
    }

    #[test]
    fn merged_script_command_reads_both_streams_and_the_status() {
        let script = if cfg!(windows) {
            "Write-Output out; [Console]::Error.WriteLine('err'); exit 4"
        } else {
            "{ echo out; echo err >&2; exit 4; }"
        };
        let (mut cmd, mut reader) = merged_script_command("/bin/sh", &["-c"], script).unwrap();
        let mut child = cmd.spawn().unwrap();
        drop(cmd);
        let mut text = String::new();
        reader.read_to_string(&mut text).unwrap();
        assert_eq!(child.wait().unwrap().code(), Some(4));
        let lines: Vec<&str> = text.lines().map(str::trim).collect();
        assert_eq!(lines, ["out", "err"], "{text:?}");
    }

    /// A native command's exit code comes back, not just 1; quotes, percent signs, backslashes
    /// and new lines reach the script as written; output is UTF-8.
    #[cfg(windows)]
    #[test]
    fn script_command_keeps_exit_code_quotes_and_utf8_windows() {
        let out = script_command("cmd /c \"exit 3\"").output().unwrap();
        assert_eq!(out.status.code(), Some(3));
        let out = script_command("cmd /c \"exit 3\"\nWrite-Output after")
            .output()
            .unwrap();
        assert_eq!(out.status.code(), Some(0), "the last statement decides");
        let out = script_command("Get-Item C:\\nope-fondation-zz")
            .output()
            .unwrap();
        assert_eq!(out.status.code(), Some(1));
        let out = script_command("Write-Output 'a \"b\" %PATH% c\\d'\nWrite-Output 'Zoé ✓'")
            .output()
            .unwrap();
        assert!(out.status.success());
        let text = String::from_utf8(out.stdout).unwrap();
        let lines: Vec<&str> = text.lines().collect();
        assert_eq!(lines, ["a \"b\" %PATH% c\\d", "Zoé ✓"]);
    }

    #[cfg(windows)]
    #[test]
    fn script_command_or_uses_powershell_on_windows() {
        let c = script_command_or("/bin/sh", &["-lc"], "exit 0");
        assert_eq!(c.get_program(), "powershell.exe");
    }

    #[cfg(unix)]
    #[test]
    fn script_command_or_keeps_the_unix_program_and_flags() {
        let c = script_command_or("/bin/sh", &["-lc"], "true");
        assert_eq!(c.get_program(), "/bin/sh");
        let args: Vec<_> = c.get_args().collect();
        assert_eq!(args, ["-lc", "true"]);
    }
}
