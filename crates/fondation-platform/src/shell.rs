//! The shell used to run scripts.

use std::process::Command;

/// The PowerShell program Fondation runs on Windows. The user's script comes in the
/// `FONDATION_SCRIPT` variable (removed before it runs, so its children never see it) and runs
/// as its own script block, dot-sourced: its errors name its own lines, never Fondation's.
/// Before it: no progress records on stderr, UTF-8 output (without a BOM; a daemon without a
/// console cannot set the console page, so the setter may fail), a clean `$LASTEXITCODE`. A
/// script that does not parse fails with the parser's message only.
///
/// The exit code follows GitHub Actions' rule for PowerShell steps: a non-zero
/// `$LASTEXITCODE` (the last native command, or a `.ps1` that called `exit`) is the exit code,
/// even when cmdlets ran after it; else a failed last statement gives 1; else 0. A native
/// command that exited 0 but wrote to stderr through `2>&1` counts as success. A top-level
/// `return` ends the script as its end would. The script always comes with a final new line
/// ([`script_text`]), so an empty one is a blank line and succeeds silently.
#[cfg(windows)]
const PS_WRAPPER: &str = "$ProgressPreference = 'SilentlyContinue'
try { [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false) } catch {}
$OutputEncoding = [Text.UTF8Encoding]::new($false)
if ($null -eq $env:FONDATION_SCRIPT) { [Console]::Error.WriteLine('Fondation: the script is missing (FONDATION_SCRIPT was cleared from the environment).'); exit 1 }
try { $null = [scriptblock]::Create($env:FONDATION_SCRIPT) } catch { $m = $_.Exception.InnerException; if (-not $m) { $m = $_.Exception }; [Console]::Error.WriteLine($m.Message); exit 1 }
$fondationBlock = [scriptblock]::Create($env:FONDATION_SCRIPT + [char]10 + '$global:fondationOk = $?')
Remove-Item Env:\\FONDATION_SCRIPT -ErrorAction SilentlyContinue
$global:LASTEXITCODE = 0
$Error.Clear()
$global:fondationOk = $true
. $fondationBlock
if ($LASTEXITCODE) { exit $LASTEXITCODE }
if (-not $global:fondationOk -and -not ($Error.Count -and ([string]$Error[0].FullyQualifiedErrorId) -like 'NativeCommandError*')) { exit 1 }
exit 0";

/// Windows: the variable [`script_command`] passes the script in. A caller that clears the
/// command's environment must set it again (the pair [`script_env`] gives); without it
/// the command fails with exit 1 and says so, it never runs an empty script.
pub(crate) const SCRIPT_VAR: &str = "FONDATION_SCRIPT";

/// The value of [`SCRIPT_VAR`] for `script`: the script and a final new line (never empty, so
/// Windows never drops the variable).
pub(crate) fn script_text(script: &str) -> String {
    format!("{script}\n")
}

/// The `(name, value)` pair of [`SCRIPT_VAR`] for `script`, to set it again after `env_clear`.
pub fn script_env(script: &str) -> (&'static str, String) {
    (SCRIPT_VAR, script_text(script))
}

/// Exit-code rule of scripts on Windows, for the docs that list `$env:NAME` variables.
pub const WINDOWS_EXIT_RULE: &str = "On Windows the script runs in PowerShell: a non-zero \
$LASTEXITCODE (the last native command, or a .ps1 that called exit) is the exit code, even \
when cmdlets ran after it; else a failed last statement gives 1; else 0.";

/// A shell of macOS or Linux.
#[cfg(any(unix, test))]
#[derive(Debug, PartialEq, Eq)]
pub struct PosixShell {
    pub program: &'static str,
    /// Options that keep the user's startup files out of a `-c` command.
    no_startup_files: &'static [&'static str],
}

/// The shells Fondation takes, in this order. macOS always has zsh; most Linux systems have it
/// only when the user installed it. `sh -c` reads no startup file.
#[cfg(any(unix, test))]
const POSIX_SHELLS: [PosixShell; 3] = [
    PosixShell {
        program: "/bin/zsh",
        no_startup_files: &["-f"],
    },
    PosixShell {
        program: "/bin/bash",
        no_startup_files: &["--noprofile", "--norc"],
    },
    PosixShell {
        program: "/bin/sh",
        no_startup_files: &[],
    },
];

#[cfg(any(unix, test))]
fn first_shell(exists: impl Fn(&str) -> bool) -> &'static PosixShell {
    let [_, _, sh] = &POSIX_SHELLS;
    POSIX_SHELLS
        .iter()
        .find(|s| exists(s.program))
        .unwrap_or(sh)
}

/// The shell of this system: `/bin/zsh`, else `/bin/bash`, else `/bin/sh`. Looked up once, so what
/// a model is told and what runs stay the same shell.
#[cfg(unix)]
pub fn posix_shell() -> &'static PosixShell {
    static SHELL: std::sync::OnceLock<&PosixShell> = std::sync::OnceLock::new();
    SHELL.get_or_init(|| first_shell(|p| std::path::Path::new(p).exists()))
}

#[cfg(any(unix, test))]
impl PosixShell {
    /// `script` in this shell, no startup file of the user read: `zsh -f -c`,
    /// `bash --noprofile --norc -c` or `sh -c`, without the two variables that name such a file
    /// (`BASH_ENV`, which bash reads for a script, and `ENV`). A caller that sets the environment
    /// again must leave them out.
    pub fn clean_command(&self, script: &str) -> Command {
        let mut c = Command::new(self.program);
        c.args(self.no_startup_files)
            .args(["-c", script])
            .env_remove("BASH_ENV")
            .env_remove("ENV");
        c
    }
}

/// A command running `script` through the platform shell: `-c` of [`posix_shell`] on Unix;
/// `powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass
/// -Command` on Windows, output in UTF-8 and the exit code as [`WINDOWS_EXIT_RULE`] says.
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
            PS_WRAPPER,
        ])
        .env(SCRIPT_VAR, script_text(script));
        c
    }
    #[cfg(not(windows))]
    {
        let mut c = Command::new(posix_shell().program);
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

/// A script's process: on Windows the root of a process tree, ended whole by
/// [`ScriptTree::kill`] or when dropped; elsewhere nothing (a plain spawn, as always).
pub struct ScriptTree {
    #[cfg(windows)]
    tree: crate::process::ProcessTree,
}

impl ScriptTree {
    /// Windows: kills every process of the tree. Elsewhere nothing (the caller kills its child).
    pub fn kill(&self) -> std::io::Result<()> {
        #[cfg(windows)]
        {
            self.tree.kill()
        }
        #[cfg(not(windows))]
        {
            Ok(())
        }
    }
}

/// Spawns a script command: Windows in a process tree, so a time limit or a drop ends what it
/// started too; elsewhere `cmd.spawn()`.
pub fn spawn_script(cmd: &mut Command) -> std::io::Result<(std::process::Child, ScriptTree)> {
    #[cfg(windows)]
    {
        let (child, tree) = crate::process::spawn_tree_std(cmd)?;
        Ok((child, ScriptTree { tree }))
    }
    #[cfg(not(windows))]
    {
        Ok((cmd.spawn()?, ScriptTree {}))
    }
}

/// [`spawn_script`] for a tokio command.
pub fn spawn_script_tokio(
    cmd: &mut tokio::process::Command,
) -> std::io::Result<(tokio::process::Child, ScriptTree)> {
    #[cfg(windows)]
    {
        let (child, tree) = crate::process::spawn_tree(cmd)?;
        Ok((child, ScriptTree { tree }))
    }
    #[cfg(not(windows))]
    {
        Ok((cmd.spawn()?, ScriptTree {}))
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

    /// zsh, else bash, else sh, each with its own way to read no startup file.
    #[test]
    fn the_shell_is_the_first_there_is() {
        let run = |there: &[&str]| {
            let cmd = first_shell(|p| there.contains(&p)).clean_command("x y");
            for (_, value) in cmd.get_envs() {
                assert_eq!(value, None, "BASH_ENV and ENV are taken away");
            }
            assert_eq!(cmd.get_envs().count(), 2);
            let mut line = vec![cmd.get_program().to_str().unwrap().to_string()];
            line.extend(cmd.get_args().map(|a| a.to_str().unwrap().to_string()));
            line.join(" ")
        };
        let all = ["/bin/sh", "/bin/bash", "/bin/zsh"];
        assert_eq!(run(&all), "/bin/zsh -f -c x y");
        assert_eq!(run(&all[..2]), "/bin/bash --noprofile --norc -c x y");
        assert_eq!(run(&all[..1]), "/bin/sh -c x y");
        assert_eq!(run(&[]), "/bin/sh -c x y");
    }

    /// Every shell this machine has, with startup files in the home: none is read.
    #[cfg(unix)]
    #[test]
    fn no_shell_reads_a_startup_file() {
        let home = tempfile::tempdir().unwrap();
        for name in [
            ".zshenv",
            ".zprofile",
            ".zshrc",
            ".zlogin",
            ".bashrc",
            ".bash_profile",
            ".profile",
        ] {
            std::fs::write(home.path().join(name), "echo LEAK; export LEAK=1\n").unwrap();
        }
        let there = POSIX_SHELLS
            .iter()
            .filter(|s| std::path::Path::new(s.program).exists());
        for shell in there {
            let out = shell
                .clean_command("env; echo end")
                .env("HOME", home.path())
                .env_remove("ZDOTDIR")
                .output()
                .unwrap();
            let text = String::from_utf8_lossy(&out.stdout);
            assert!(out.status.success() && text.ends_with("end\n"), "{text}");
            assert!(!text.contains("LEAK"), "{}: {text}", shell.program);
        }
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
        assert_eq!(out.status.code(), Some(3), "a non-zero $LASTEXITCODE stays");
        let out = script_command("cmd /c \"exit 3\"\ncmd /c \"exit 0\"")
            .output()
            .unwrap();
        assert_eq!(out.status.code(), Some(0));
        let out = script_command("Write-Output 'a \"b\" %PATH% c\\d'\nWrite-Output 'Zoé ✓'")
            .output()
            .unwrap();
        assert!(out.status.success());
        let text = String::from_utf8(out.stdout).unwrap();
        let lines: Vec<&str> = text.lines().collect();
        assert_eq!(lines, ["a \"b\" %PATH% c\\d", "Zoé ✓"]);
    }

    /// GitHub Actions' rule: `& .\\x.ps1` whose last native command exits 4 gives 4, `x.ps1`
    /// with `exit 3` gives 3, a native exit 0 that wrote to stderr through `2>&1` gives 0, a
    /// failing cmdlet at the end gives 1.
    #[cfg(windows)]
    #[test]
    fn script_exit_codes_follow_the_github_actions_rule_windows() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(
            dir.path().join("x.ps1"),
            "Write-Output in-x\r\ncmd /c exit 4\r\n",
        )
        .unwrap();
        std::fs::write(dir.path().join("y.ps1"), "exit 3\r\n").unwrap();
        let code = |script: &str| {
            let out = script_command(script)
                .current_dir(dir.path())
                .output()
                .unwrap();
            out.status.code()
        };
        assert_eq!(code("& .\\x.ps1"), Some(4));
        assert_eq!(code(".\\y.ps1"), Some(3));
        assert_eq!(code("cmd /c \"echo warn 1>&2 & exit 0\" 2>&1"), Some(0));
        assert_eq!(
            code("Write-Output a\nGet-Item C:\\nope-fondation-zz"),
            Some(1)
        );
        assert_eq!(code("Write-Error boom"), Some(1));
        assert_eq!(code("exit 5"), Some(5));
        // A top-level `return` ends the script like the end of the file.
        assert_eq!(code("Write-Output ok; return"), Some(0));
        assert_eq!(code("return 5"), Some(0));
        assert_eq!(code("cmd /c exit 4\nreturn"), Some(4));
    }

    /// Errors name the user's own lines, never Fondation's wrapper; the script text is not
    /// left in the environment of what it starts.
    #[cfg(windows)]
    #[test]
    fn script_errors_show_the_users_lines_windows() {
        let out = script_command("Write-Output a\nGet-Item C:\\nope-fondation-zz")
            .output()
            .unwrap();
        let err = String::from_utf8_lossy(&out.stderr);
        assert!(err.trim_start().starts_with("Get-Item : "), "{err}");
        assert!(err.contains("At line:2 char:1"), "{err}");
        assert!(
            !err.contains("ProgressPreference") && !err.contains("fondationBlock"),
            "{err}"
        );
        let out = script_command("if (").output().unwrap();
        assert_eq!(out.status.code(), Some(1));
        let err = String::from_utf8_lossy(&out.stderr);
        assert!(err.starts_with("At line:1 char:5"), "{err}");
        assert!(
            !err.contains("scriptblock") && !err.contains("FONDATION"),
            "{err}"
        );
        let out = script_command("cmd /c \"echo [%FONDATION_SCRIPT%]\"")
            .output()
            .unwrap();
        assert_eq!(
            String::from_utf8_lossy(&out.stdout).trim(),
            "[%FONDATION_SCRIPT%]"
        );
        // A caller that cleared the variable gets a failure, never an empty script that passes.
        let out = script_command("exit 0")
            .env_remove(SCRIPT_VAR)
            .output()
            .unwrap();
        assert_eq!(out.status.code(), Some(1));
        assert!(String::from_utf8_lossy(&out.stderr).contains("script is missing"));
    }

    /// An empty script succeeds silently, as `sh -c ''` does, with or without a console.
    #[cfg(windows)]
    #[test]
    fn empty_script_gives_0_and_prints_nothing_windows() {
        use std::os::windows::process::CommandExt;
        const DETACHED_PROCESS: u32 = 0x0000_0008;
        for detached in [false, true] {
            let mut cmd = script_command("");
            if detached {
                cmd.creation_flags(DETACHED_PROCESS);
            }
            let out = cmd.output().unwrap();
            assert_eq!(out.status.code(), Some(0), "detached {detached}: {out:?}");
            assert!(
                out.stdout.is_empty() && out.stderr.is_empty(),
                "detached {detached}: {out:?}"
            );
        }
    }

    /// A script's tree: killing it ends the grandchildren too (Windows only: Unix spawns plainly).
    #[cfg(windows)]
    #[test]
    fn spawn_script_kill_ends_the_whole_tree() {
        let script = "$p = Start-Process -PassThru -WindowStyle Hidden ping.exe -ArgumentList '-n','60','127.0.0.1'; Write-Output $p.Id; Start-Sleep 60";
        let mut cmd = script_command(script);
        cmd.stdout(std::process::Stdio::piped());
        let (mut child, tree) = spawn_script(&mut cmd).unwrap();
        let mut line = String::new();
        std::io::BufRead::read_line(
            &mut std::io::BufReader::new(child.stdout.take().unwrap()),
            &mut line,
        )
        .unwrap();
        let grandchild: u32 = line.trim().parse().unwrap();
        tree.kill().unwrap();
        let _ = child.kill();
        child.wait().unwrap();
        let t0 = std::time::Instant::now();
        while crate::process::live_image(grandchild).is_some() {
            assert!(t0.elapsed().as_secs() < 10, "{grandchild} survived");
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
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
