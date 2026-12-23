use super::*;
use crate::engine_native::paths::resolve;
use std::fs;
use std::path::PathBuf;

const KEY: &str = "sk-ant-api03-Zx9Qw7Lm2Pa5Tr8-0123456789abcdef";

fn temp_dir() -> (tempfile::TempDir, PathBuf) {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().to_path_buf();
    (dir, path)
}

async fn sh(command: &str, cwd: &Path, timeout: Duration) -> ShellResult {
    let r = Redactor::new([KEY]);
    run_shell_with_env(
        command,
        cwd,
        timeout,
        &CancellationToken::new(),
        &r,
        &mut |_| {},
        std::env::vars_os().collect::<Vec<_>>(),
    )
    .await
    .unwrap()
}

fn pid_alive(pid: u32) -> bool {
    let out = std::process::Command::new("tasklist")
        .args(["/FI", &format!("PID eq {pid}"), "/NH", "/FO", "CSV"])
        .output()
        .unwrap();
    String::from_utf8_lossy(&out.stdout).contains(&format!("\"{pid}\""))
}

#[test]
fn write_preserves_crlf() {
    let (_d, dir) = temp_dir();
    let path = dir.join("notes").join("a.txt");
    let w = write_file(&path, "one\r\ntwo\r\n", false).unwrap();
    assert_eq!((w.created, w.added, w.removed), (true, 2, 0));
    assert_eq!(fs::read(&path).unwrap(), b"one\r\ntwo\r\n");
    assert_eq!(read_file(&path).unwrap(), "one\r\ntwo\r\n");
    let w = write_file(&path, "one\r\ntwo\r\nthree\r\n", false).unwrap();
    assert_eq!((w.created, w.added, w.removed), (false, 3, 2));
    assert_eq!(fs::read(&path).unwrap(), b"one\r\ntwo\r\nthree\r\n");
}

#[test]
fn write_readonly_reports_error() {
    let (_d, dir) = temp_dir();
    let path = dir.join("ro.txt");
    fs::write(&path, "old\r\n").unwrap();
    let mut perms = fs::metadata(&path).unwrap().permissions();
    perms.set_readonly(true);
    fs::set_permissions(&path, perms).unwrap();
    let err = write_file(&path, "new\r\n", false).unwrap_err();
    assert!(err.contains("read-only"), "{err}");
    assert_eq!(fs::read(&path).unwrap(), b"old\r\n");
    // Full access may replace it; the file stays read-only.
    let w = write_file(&path, "new\r\n", true).unwrap();
    assert_eq!((w.created, w.added, w.removed), (false, 1, 1));
    assert_eq!(fs::read(&path).unwrap(), b"new\r\n");
    assert!(fs::metadata(&path).unwrap().permissions().readonly());
    let left: Vec<_> = fs::read_dir(&dir)
        .unwrap()
        .flatten()
        .filter(|e| e.file_name().to_string_lossy().ends_with(".tmp"))
        .collect();
    assert!(left.is_empty(), "{left:?}");
}

#[test]
fn write_through_junction_is_refused() {
    let (_d, dir) = temp_dir();
    let (_o, outside) = temp_dir();
    fs::write(outside.join("target.txt"), "outside").unwrap();
    let link = dir.join("link");
    let status = std::process::Command::new("cmd")
        .arg("/C")
        .arg("mklink")
        .arg("/J")
        .arg(&link)
        .arg(&outside)
        .stdout(Stdio::null())
        .status()
        .unwrap();
    assert!(status.success());
    let through = link.join("target.txt");
    let err = write_file(&through, "pwned", true).unwrap_err();
    assert!(err.contains("symbolic link"), "{err}");
    let err = write_file(&link.join("new.txt"), "pwned", true).unwrap_err();
    assert!(err.contains("symbolic link"), "{err}");
    let err = read_file(&through).unwrap_err();
    assert!(err.contains("symbolic link"), "{err}");
    // The junction itself as the target is refused too.
    let err = write_file(&link, "pwned", true).unwrap_err();
    assert!(err.contains("symbolic link"), "{err}");
    assert_eq!(
        fs::read_to_string(outside.join("target.txt")).unwrap(),
        "outside"
    );
    assert!(!outside.join("new.txt").exists());
}

#[test]
fn read_and_write_refuse_relative_and_parent_paths() {
    assert!(read_file(Path::new("rel.txt")).is_err());
    let (_d, dir) = temp_dir();
    let err = write_file(&dir.join("a").join("..").join("b.txt"), "x", false).unwrap_err();
    assert!(err.contains(".."), "{err}");
}

#[test]
fn read_file_limits() {
    let (_d, dir) = temp_dir();
    fs::write(dir.join("big.txt"), vec![b'a'; READ_FILE_MAX as usize + 1]).unwrap();
    assert!(read_file(&dir.join("big.txt")).unwrap_err().contains("KiB"));
    fs::write(dir.join("bin"), [0xff, 0xfe]).unwrap();
    assert!(read_file(&dir.join("bin")).unwrap_err().contains("UTF-8"));
    fs::create_dir(dir.join("sub")).unwrap();
    assert!(read_file(&dir.join("sub")).is_err());
    assert!(write_file(&dir.join("sub"), "x", true).is_err());
}

#[tokio::test]
async fn shell_tool_runs_powershell() {
    let (_d, dir) = temp_dir();
    let r = sh("Write-Output ok", &dir, SHELL_DEFAULT_TIMEOUT).await;
    assert_eq!(r.exit_code, Some(0), "{}", r.output);
    assert_eq!(r.output.trim(), "ok");
    assert!(!r.timed_out && !r.cancelled);
    let r = sh(
        "Write-Output one; [Console]::Error.WriteLine('two'); exit 3",
        &dir,
        SHELL_DEFAULT_TIMEOUT,
    )
    .await;
    assert_eq!(r.exit_code, Some(3));
    assert!(
        r.output.contains("one") && r.output.contains("two"),
        "{}",
        r.output
    );
    let r = sh("(Get-Location).Path", &dir, SHELL_DEFAULT_TIMEOUT).await;
    assert_eq!(
        fs::canonicalize(r.output.trim()).unwrap(),
        fs::canonicalize(&dir).unwrap()
    );
}

#[tokio::test]
async fn shell_tool_redacts_and_filters_env() {
    let (_d, dir) = temp_dir();
    let r = Redactor::new([KEY]);
    let mut env: Vec<(OsString, OsString)> = std::env::vars_os().collect();
    env.push(("ANTHROPIC_API_KEY".into(), "sk-env-leak-anthropic".into()));
    let res = run_shell_with_env(
        &format!(
            "Write-Output '{KEY}'; Get-ChildItem env: | ForEach-Object {{ $_.Name + '=' + $_.Value }}"
        ),
        &dir,
        SHELL_DEFAULT_TIMEOUT,
        &CancellationToken::new(),
        &r,
        &mut |_| {},
        env,
    )
    .await
    .unwrap();
    assert!(!res.output.contains(KEY), "{}", res.output);
    assert!(!res.output.contains("sk-env-leak"), "{}", res.output);
    assert!(
        res.output.to_ascii_lowercase().contains("systemroot="),
        "{}",
        res.output
    );
}

/// The time-out ends the whole tree. The grandchild must be running when the time-out comes:
/// on a slow machine starting two PowerShells can take longer than a short limit, so the
/// limit doubles (8 s up to 64 s) until the grandchild wrote its pid first.
#[tokio::test]
async fn shell_tool_timeout_kills_tree() {
    let script = "$p = Start-Process -FilePath powershell.exe \
        -ArgumentList '-NoProfile','-Command','Start-Sleep 300' -PassThru -WindowStyle Hidden; \
        Set-Content -Path child.pid -Value $p.Id; Start-Sleep 300";
    let mut pid = None;
    for secs in [8, 16, 32, 64] {
        let (_d, dir) = temp_dir();
        let limit = Duration::from_secs(secs);
        let started = Instant::now();
        let r = sh(script, &dir, limit).await;
        assert!(r.timed_out);
        assert!(
            started.elapsed() < limit + Duration::from_secs(20),
            "{:?}",
            started.elapsed()
        );
        if let Ok(text) = fs::read_to_string(dir.join("child.pid")) {
            pid = Some(text.trim().parse::<u32>().unwrap());
            break;
        }
        eprintln!("the grandchild had not started within {secs} s, trying a longer limit");
    }
    let pid = pid.expect("the grandchild wrote its pid before a 64 s time-out");
    let deadline = Instant::now() + Duration::from_secs(30);
    while pid_alive(pid) && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(100));
    }
    assert!(!pid_alive(pid), "grandchild {pid} outlived the call");
}

/// A bot shell keeps the daemon's pid marker (names without case), so `fondationd service
/// install` run from it refuses as it does in an app terminal; the launcher's flag stays out.
#[test]
fn shell_env_keeps_the_daemon_pid_marker() {
    let base = vec![
        (
            OsString::from("Fondation_Daemon_Pid"),
            OsString::from("4242"),
        ),
        (OsString::from("FONDATION_SUPERVISED"), OsString::from("1")),
    ];
    let env = shell_env(base, &Redactor::default());
    let names: Vec<&str> = env.iter().map(|(k, _)| k.to_str().unwrap()).collect();
    assert_eq!(names, ["PATH", "Fondation_Daemon_Pid"]);
}

/// After `\\?\` a `/` belongs to the name, for the walk that judges the folder but not for the
/// shell started there: `link/../x` would be judged as one missing name and run in `x`. It is
/// refused; written with `\`, the shell runs in the folder judged, the one behind the junction.
#[tokio::test]
async fn a_shell_runs_in_the_folder_judged_windows() {
    let (_d, dir) = temp_dir();
    let (work, away) = (dir.join("work"), dir.join("away"));
    for d in [work.join("x"), away.join("in"), away.join("x")] {
        fs::create_dir_all(d).unwrap();
    }
    crate::engine_native::paths::tests::junction(&work.join("link"), &away.join("in"));
    let verbatim = format!(r"\\?\{}", work.display());
    for raw in [
        format!(r"{verbatim}\link/../x"),
        format!("{verbatim}/link/../x"),
        format!(r"{verbatim}\x/y"),
    ] {
        assert!(resolve(&work, &raw, &dir).is_err(), "{raw}");
    }
    let judged = resolve(&work, r"link\..\x", &dir).unwrap();
    let r = sh("(Get-Location).Path", &judged, SHELL_DEFAULT_TIMEOUT).await;
    let ran = fs::canonicalize(r.output.trim()).unwrap();
    assert_eq!(ran, fs::canonicalize(away.join("x")).unwrap());
}
