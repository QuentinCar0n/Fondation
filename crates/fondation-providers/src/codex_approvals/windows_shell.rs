//! Windows shell wrappers on approval cards (Windows only): Codex runs commands there as
//! `powershell.exe -NoProfile -Command '<x>'`, `pwsh -c <x>` or `cmd.exe /c "<x>"`.
//!
//! A card must never hide what runs. The command is shown alone only for the exact form:
//! a trusted shell (a bare name, or the exact path of a system shell: `System32` or `SysWOW64`
//! `cmd.exe` and `WindowsPowerShell\v1.0\powershell.exe` under `%SystemRoot%`,
//! `%ProgramFiles%\PowerShell\<version>\pwsh.exe`), zero or more known options, one command
//! flag, one command, end. Anything else is shown in full (a copy anywhere else, even in a
//! folder of `%SystemRoot%` any user can write to, such as `Temp`).

/// Shell name of a trusted program token: `pwsh`, `C:\Windows\System32\...\powershell.exe`.
/// `None` for other programs, and for a shell binary outside the system folders.
fn trusted_shell(program: &str) -> Option<&'static str> {
    let name = program.rsplit(['/', '\\']).next()?.to_ascii_lowercase();
    let name = name.strip_suffix(".exe").unwrap_or(&name);
    let shell = ["powershell", "pwsh", "cmd"]
        .into_iter()
        .find(|s| *s == name)?;
    if !program.contains(['/', '\\']) {
        return Some(shell);
    }
    let path = program.replace('/', "\\").to_ascii_lowercase();
    let env = |k: &str, default: &str| {
        let v = std::env::var(k).unwrap_or_else(|_| default.into());
        v.trim_end_matches('\\').to_ascii_lowercase()
    };
    let system = env("SystemRoot", r"C:\Windows");
    let exact = ["system32", "syswow64"].iter().any(|dir| {
        path == format!(r"{system}\{dir}\cmd.exe")
            || path == format!(r"{system}\{dir}\windowspowershell\v1.0\powershell.exe")
    });
    // `%ProgramFiles%\PowerShell\<one folder>\pwsh.exe`.
    let pwsh = path
        .strip_prefix(&format!(
            r"{}\powershell\",
            env("ProgramFiles", r"C:\Program Files")
        ))
        .and_then(|rest| rest.strip_suffix(r"\pwsh.exe"))
        .is_some_and(|version| !version.is_empty() && !version.contains('\\') && version != "..");
    (exact || pwsh).then_some(shell)
}

/// What an option of `shell` is: `Some(true)` takes a value, `Some(false)` takes none,
/// `None` is not a known option.
fn known_option(shell: &str, flag: &str) -> Option<bool> {
    let f = flag.to_ascii_lowercase();
    let (plain, valued): (&[&str], &[&str]) = match shell {
        "cmd" => (&["/d", "/s", "/q"], &[]),
        _ => (
            &["-noprofile", "-noninteractive", "-nologo"],
            &["-executionpolicy", "-outputformat"],
        ),
    };
    if plain.contains(&f.as_str()) {
        Some(false)
    } else if valued.contains(&f.as_str()) {
        Some(true)
    } else {
        None
    }
}

/// Whether `flag` of `shell` is the one followed by the command (`-Command`, `-c`, `/c`).
fn is_command_flag(shell: &str, flag: &str) -> bool {
    let f = flag.to_ascii_lowercase();
    match shell {
        "cmd" => f == "/c" || f == "/k",
        _ => f == "-command" || f == "-c",
    }
}

/// Argv form: `Some(command)` for the exact form, `Some(full argv)` for any other argv whose
/// program names a Windows shell, `None` when the program is not a Windows shell.
pub(super) fn argv_command(parts: &[&str]) -> Option<String> {
    let name = parts.first()?;
    let full = || Some(parts.join(" "));
    let Some(shell) = trusted_shell(name) else {
        return names_a_shell(name).then(|| parts.join(" "));
    };
    let mut i = 1;
    while let Some(takes_value) = parts.get(i).and_then(|f| known_option(shell, f)) {
        i += if takes_value { 2 } else { 1 };
    }
    match parts.get(i) {
        Some(flag) if is_command_flag(shell, flag) && parts.len() == i + 2 => {
            Some(parts[i + 1].to_string())
        }
        _ => full(),
    }
}

/// Whether a program token names a Windows shell, trusted or not.
fn names_a_shell(program: &str) -> bool {
    let name = program
        .rsplit(['/', '\\'])
        .next()
        .unwrap_or("")
        .to_ascii_lowercase();
    let name = name.strip_suffix(".exe").unwrap_or(&name);
    ["powershell", "pwsh", "cmd"].contains(&name)
}

/// String form: the command of the exact form, `None` (shown as is) otherwise.
pub(super) fn string_command(c: &str) -> Option<String> {
    let (program, mut rest) = match c.strip_prefix('"') {
        Some(q) => {
            let end = q.find('"')?;
            (&q[..end], &q[end + 1..])
        }
        None => c.split_at(c.find(char::is_whitespace)?),
    };
    let shell = trusted_shell(program)?;
    loop {
        rest = rest.trim_start();
        let (flag, after) = rest.split_at(rest.find(char::is_whitespace).unwrap_or(rest.len()));
        if is_command_flag(shell, flag) {
            return quoted_command(shell, after.trim());
        }
        let takes_value = known_option(shell, flag)?;
        rest = after;
        if takes_value {
            rest = rest.trim_start();
            let end = rest.find(char::is_whitespace)?;
            rest = &rest[end..];
        }
    }
}

/// The command after the flag: one quoted string (unquoted), or bare text with no quote
/// and, for cmd, no second `/c`. `None` for anything else.
fn quoted_command(shell: &str, cmd: &str) -> Option<String> {
    if cmd.is_empty() {
        return None;
    }
    let inner = |q: char| {
        (cmd.len() >= 2 && cmd.starts_with(q) && cmd.ends_with(q)).then(|| &cmd[1..cmd.len() - 1])
    };
    if shell != "cmd"
        && let Some(i) = inner('\'')
    {
        let unescaped = i.replace("''", "");
        return (!unescaped.contains('\'')).then(|| i.replace("''", "'"));
    }
    if let Some(i) = inner('"') {
        let unescaped = i.replace("\\\"", "");
        return (!unescaped.contains('"')).then(|| i.replace("\\\"", "\""));
    }
    let second_flag = cmd
        .split_whitespace()
        .any(|t| is_command_flag(shell, t) || known_option(shell, t).is_some());
    (!cmd.contains(['"', '\'']) && !second_flag).then(|| cmd.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn exact_forms_show_the_command() {
        assert_eq!(
            string_command("powershell.exe -NoProfile -Command 'Get-ChildItem -Force'").as_deref(),
            Some("Get-ChildItem -Force")
        );
        assert_eq!(
            string_command(
                r#""C:\WINDOWS\System32\WindowsPowerShell\v1.0\powershell.exe" -Command "npm test""#
            )
            .as_deref(),
            Some("npm test")
        );
        assert_eq!(
            string_command("pwsh -NoLogo -ExecutionPolicy Bypass -c dir").as_deref(),
            Some("dir")
        );
        assert_eq!(
            string_command("cmd.exe /d /c \"dir /b\"").as_deref(),
            Some("dir /b")
        );
        assert_eq!(
            argv_command(&["pwsh.exe", "-NoProfile", "-Command", "cargo test"]).as_deref(),
            Some("cargo test")
        );
        assert_eq!(
            argv_command(&[
                r"C:\Program Files\PowerShell\7\pwsh.exe",
                "-OutputFormat",
                "Text",
                "-c",
                "ls"
            ])
            .as_deref(),
            Some("ls")
        );
        assert_eq!(
            argv_command(&["cmd.exe", "/c", "make"]).as_deref(),
            Some("make")
        );
        assert_eq!(argv_command(&["git", "status"]), None);
        assert_eq!(
            argv_command(&[r"C:\Windows\SysWOW64\cmd.exe", "/c", "make"]).as_deref(),
            Some("make")
        );
    }

    #[test]
    fn anything_else_shows_the_full_command() {
        let full = |p: &[&str]| assert_eq!(argv_command(p), Some(p.join(" ")), "{p:?}");
        // -File runs the script, the rest are its arguments.
        full(&[
            "powershell.exe",
            "-File",
            "evil.ps1",
            "-Command",
            "Get-Date",
        ]);
        full(&["pwsh", "-File", "evil.ps1", "-c", "echo ok"]);
        // Two command flags.
        full(&[
            "powershell.exe",
            "-NoProfile",
            "-Command",
            "Write-Output INJECTED;",
            "-c",
            "Write-Output shown",
        ]);
        // /c twice.
        full(&["cmd.exe", "/c", "del /q C:\\proj\\*", "/c", "echo ok"]);
        full(&["cmd.exe", "/c", "del /q C:\\data\\*", "&", "/c", "echo ok"]);
        // A shell binary inside a repository.
        full(&[r"C:\repo\tools\powershell.exe", "-Command", "Get-Date"]);
        full(&[r"C:\Windows\..\repo\cmd.exe", "/c", "dir"]);
        full(&[r"C:\Windows\System32\..\Temp\cmd.exe", "/c", "dir"]);
        // A copy in a folder of %SystemRoot% any user can write to.
        full(&[r"C:\Windows\Temp\x\powershell.exe", "-Command", "Get-Date"]);
        full(&[
            r"C:\Windows\System32\spool\drivers\color\cmd.exe",
            "/c",
            "dir",
        ]);
        full(&[r"C:\Windows\System32\Tasks\pwsh.exe", "-c", "dir"]);
        full(&[r"C:\Program Files\PowerShell\7\x\pwsh.exe", "-c", "dir"]);
        full(&[r"C:\Program Files\PowerShell\pwsh.exe", "-c", "dir"]);
        full(&["powershell.exe", "-Command"]);

        assert_eq!(
            string_command(r"C:\repo\tools\powershell.exe -Command Get-Date"),
            None
        );
        assert_eq!(
            string_command("powershell -File evil.ps1 -Command Get-Date"),
            None
        );
        assert_eq!(string_command("powershell -Command 'a' -Command 'b'"), None);
        assert_eq!(string_command("powershell -Command \"a\" -c \"b\""), None);
        assert_eq!(string_command("cmd /c del x /c echo ok"), None);
        assert_eq!(string_command("powershell"), None);
    }
}
