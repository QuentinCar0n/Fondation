//! The Windows side of the risk of a command: `cmd` and PowerShell, with the aliases of
//! PowerShell. It stands beside the Unix list of [`super::summary`] and both are always read: the
//! command runs on the daemon's machine, not on the one that shows the card.
//!
//! What a pattern cannot see: `-EncodedCommand`, the escapes `^` and `` ` ``, a script file.

use std::sync::LazyLock;

use regex::{Regex, RegexBuilder};

/// Start of a command: the line, a separator, a quote, a script block, or the folder of the program.
const START: &str = r#"(?:^|[\s;&|({"'\\/])"#;
/// The rest of the same command.
const ARGS: &str = r"[^\n;&|]*";
/// A drive with nothing behind it (`C:`, `D:\`, `C:\*`).
const DRIVE_ROOT: &str = r#"[a-z]:[\\/]*(?:\*(?:\.\*)?)?(?:["'\s;&|)]|$)"#;
/// `Remove-Item` and its aliases, which are the names of `cmd` and Unix too.
const REMOVE: &str = r"(?:remove-item|ri|rm|rmdir|rd|del|erase)";
/// `-Recurse` or `-Force`, in any of the short forms PowerShell takes (`-r`, `-rec`, `-fo`).
const RECURSE_OR_FORCE: &str = r"-(?:r(?:e(?:c(?:u(?:r(?:se?)?)?)?)?)?|fo(?:r(?:ce?)?)?)";

fn destructive() -> Vec<String> {
    let switch = |names: &str, letters: &str| {
        format!(
            r#"{START}(?:{names})(?:\s{ARGS}?\s)?\s*(?:/[a-z](?::[-a-z]+)?\s*)*/[{letters}](?:[\s/"')]|$)"#
        )
    };
    vec![
        // cmd: the whole tree, read-only files, or no question asked.
        switch("del|erase", "sfq"),
        switch("rd|rmdir", "s"),
        format!(r#"{START}format(?:\.com)?(?:\s+/\S+)*\s+["']?[a-z]:\\?(?:["'\s]|$)"#),
        format!(r"{START}diskpart(?:\.exe)?\b"),
        format!(r"{START}reg(?:\.exe)?\s+delete\b"),
        format!(r"{START}cipher(?:\.exe)?\s+(?:{ARGS}\s)?/w\b"),
        format!(r"{START}vssadmin(?:\.exe)?\s+delete\b"),
        format!(r"{START}wmic(?:\.exe)?\s+shadowcopy\s+{ARGS}\bdelete\b"),
        // PowerShell.
        format!(r"{START}{REMOVE}\s(?:{ARGS}\s)?{RECURSE_OR_FORCE}\b"),
        format!(r"\s{RECURSE_OR_FORCE}\b[^\n;]*\|\s*{REMOVE}\b"),
        format!(r"{START}remove-item(?:property)?\s{ARGS}\bhk(?:lm|cu|cr|u|cc|ey_)"),
        format!(r"{START}(?:clear-disk|format-volume|remove-partition)\b"),
        r"\bdirectory\]::delete\(".into(),
        // Any deletion of a whole drive.
        format!(r#"{START}{REMOVE}\s(?:{ARGS}[\s"'])?{DRIVE_ROOT}"#),
    ]
}

fn outside() -> Vec<String> {
    /// Before a path.
    const PATH: &str = r#"(?:^|[\s'"=:>(,])"#;
    const END: &str = r#"(?:[\\/"'\s;&|),]|$)"#;
    vec![
        format!(
            r"{PATH}(?:\\\\[?.]\\)?[a-z]:[\\/]+(?:windows|program files(?: \(x86\))?|programdata){END}"
        ),
        // Without quotes cmd takes the short names.
        format!(r"{PATH}[a-z]:[\\/]+progra~[0-9]{END}"),
        r"%(?:systemroot|windir|systemdrive|programfiles(?:\(x86\))?|programw6432|programdata)%"
            .into(),
        r"\$\{?env:(?:systemroot|windir|systemdrive|programfiles|programw6432|programdata)\b".into(),
        format!("{PATH}{DRIVE_ROOT}"),
        // Credentials of the user, as in the Unix list.
        r"(?:[a-z]:[\\/]+users[\\/]+[^\\/\n]+|%userprofile%|\$home|\$\{?env:userprofile\}?|~)[\\/]+\.(?:ssh|aws|gnupg|config|kube|docker|netrc|npmrc)"
            .into(),
    ]
}

fn compile(patterns: Vec<String>) -> Vec<Regex> {
    patterns
        .iter()
        .map(|p| {
            RegexBuilder::new(p)
                .case_insensitive(true)
                .build()
                .expect("a pattern of this file")
        })
        .collect()
}

static DESTRUCTIVE: LazyLock<Vec<Regex>> = LazyLock::new(|| compile(destructive()));
static OUTSIDE: LazyLock<Vec<Regex>> = LazyLock::new(|| compile(outside()));

pub(super) fn is_destructive(text: &str) -> bool {
    DESTRUCTIVE.iter().any(|r| r.is_match(text))
}

/// A system folder, the root of a drive, or a folder of credentials.
pub(super) fn is_outside(text: &str) -> bool {
    OUTSIDE.iter().any(|r| r.is_match(text))
}

#[cfg(test)]
mod tests {
    use super::super::summary::{ApprovalRisk, approval_risk};

    fn risk(command: &str) -> Option<ApprovalRisk> {
        approval_risk(Some(command.into()), None)
    }

    #[test]
    fn destructive_cmd_commands() {
        for c in [
            r"del /s *.log",
            r"del /q /s build",
            r"DEL/S/Q build",
            r"del build\out.txt /f",
            r"del /a:h /s x",
            r"erase /S x",
            r"rd /s /q node_modules",
            r"rmdir node_modules /s",
            r"RD /S/Q x",
            r#"cmd /c "rd /s /q dist""#,
            r"cd x && del /q *",
            r"format D:",
            r"format /fs:ntfs /q E:",
            r"C:\Windows\System32\format.com d: /q",
            r"diskpart",
            r"diskpart.exe /s wipe.txt",
            r"echo select disk 1 | diskpart",
            r"reg delete HKCU\Software\X /f",
            r"REG.EXE DELETE HKLM\Software\X",
            r"cipher /w:C",
            r"cipher.exe /w:D:\data",
            r"vssadmin delete shadows /all",
            r"wmic shadowcopy where x delete",
            r"wmic shadowcopy delete",
            r"del C:\*.*",
        ] {
            assert_eq!(risk(c), Some(ApprovalRisk::Destructive), "{c}");
        }
    }

    #[test]
    fn destructive_powershell_commands() {
        for c in [
            r"Remove-Item -Recurse -Force .\dist",
            r"Remove-Item .\dist -Recurse",
            r"remove-item x -Force",
            r"Remove-Item x -rec -fo",
            r"ri x -r",
            r"rm dist -Recurse",
            r"rmdir dist -Recurse",
            r"rd dist -r",
            r"del dist -Recurse",
            r"erase dist -force",
            r#"powershell -Command "Remove-Item dist -Recurse""#,
            r"pwsh -c { ri dist -Recurse:$true }",
            r"Get-ChildItem . -Recurse | Remove-Item",
            r"gci -r *.tmp | where Length -gt 0 | ri",
            r"Remove-Item HKLM:\Software\X",
            r"Remove-ItemProperty -Path HKCU:\Software\X -Name y",
            r"Clear-Disk -Number 1",
            r"Format-Volume -DriveLetter D",
            r"Remove-Partition -DiskNumber 1",
            r"[System.IO.Directory]::Delete('x', $true)",
            r"Remove-Item C:\",
            r"Remove-Item 'D:\*'",
        ] {
            assert_eq!(risk(c), Some(ApprovalRisk::Destructive), "{c}");
        }
    }

    #[test]
    fn system_folders_and_drive_roots() {
        for c in [
            r"type C:\Windows\System32\drivers\etc\hosts",
            r"copy a.dll c:/windows/",
            r"dir C:\Windows",
            r#"copy a.exe "C:\Program Files\App\""#,
            r#"dir "D:\Program Files (x86)""#,
            r"dir C:\PROGRA~1\App",
            r"copy a C:\ProgramData\x",
            r"copy a %SystemRoot%\x",
            r"copy a $env:ProgramFiles\x",
            r"copy a ${env:ProgramFiles(x86)}\x",
            r"dir C:\",
            r"copy a.txt D:",
            r"type C:\Users\me\.ssh\config",
            r"cat $HOME\.aws\credentials",
        ] {
            assert_eq!(risk(c), Some(ApprovalRisk::OutsideWorkspace), "{c}");
        }
        assert_eq!(
            approval_risk(None, Some(r"C:\Windows\win.ini".into())),
            Some(ApprovalRisk::OutsideWorkspace)
        );
    }

    #[test]
    fn ordinary_commands_carry_no_risk() {
        for c in [
            r"del out.txt",
            r"del src/s/file.txt",
            r"rd empty",
            r"npm run format",
            r"dotnet format C:\src\app",
            r"cargo fmt --all",
            r"git log --format C",
            r"reg query HKCU\Software\X",
            r"cipher /e x",
            r"vssadmin list shadows",
            r"Remove-Item out.txt",
            r"Get-ChildItem -Recurse",
            r"Get-ChildItem -Recurse | Select-Object Name",
            r"docker run --rm image -r 1",
            r"type C:\Users\me\project\readme.md",
            r"cd D:\src\windows",
            r"dir C:\WindowsApps2",
            r"curl https://example.com/windows/",
            r"python deliver.py /s",
            r"robocopy a b /s",
            r"echo model: x",
        ] {
            assert_eq!(risk(c), None, "{c}");
        }
    }
}
