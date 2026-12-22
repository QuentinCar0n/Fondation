//! Starting and stopping agent CLIs (Claude Code, Codex, ACP agents).
//!
//! macOS and Linux: the resolved binary, spawned as is, stopped with `kill -TERM` / `kill -KILL`
//! on its pid, as always.
//!
//! Windows: a name resolves to `<name>.exe`, then `<name>.cmd`, in `PATH` and the usual install
//! folders, never to the extensionless file npm also installs (a `sh` script). A standard npm
//! `.cmd` shim starts `node.exe` with its script directly; any other `.cmd` runs through
//! `cmd.exe /c` (Rust's std quotes the arguments for it and refuses one it cannot pass safely,
//! which then fails the spawn with that reason). Each turn's process is the root of a process
//! tree (a Job Object): Stop interrupts it with Ctrl+Break, a forced stop or the end of the turn
//! kills everything it started.

use std::path::Path;
#[cfg(windows)]
use std::path::PathBuf;

use tokio::process::{Child, Command};

/// The command starting agent binary `bin` (resolved as [`crate::resolve_binary`]); arguments
/// are the caller's. On Windows a standard npm shim becomes `node.exe <script>`.
pub fn agent_command(bin: &Path) -> Command {
    let path = crate::exe(bin);
    #[cfg(windows)]
    if let Some((node, script)) = npm_shim_target(&path) {
        let mut cmd = Command::new(node);
        cmd.arg(script);
        return cmd;
    }
    Command::new(path)
}

/// Spawns a turn's agent process. Windows: as the root of a process tree, registered by pid
/// for [`stop`] until the returned guard drops (which kills what is left of the tree).
/// Elsewhere: a plain spawn, as before.
pub fn spawn_agent(cmd: &mut Command) -> std::io::Result<(Child, AgentTree)> {
    #[cfg(windows)]
    {
        let (child, tree) = fondation_platform::process::spawn_tree(cmd)?;
        let pid = child.id();
        if let Some(pid) = pid {
            trees().lock().insert(pid, tree);
        }
        Ok((child, AgentTree(pid)))
    }
    #[cfg(not(windows))]
    {
        Ok((cmd.spawn()?, AgentTree(None)))
    }
}

/// Holds a Windows process tree registered by [`spawn_agent`]; dropping it unregisters the tree
/// and kills any process still in it. Nothing on Unix.
pub struct AgentTree(#[cfg_attr(not(windows), allow(dead_code))] Option<u32>);

impl Drop for AgentTree {
    fn drop(&mut self) {
        #[cfg(windows)]
        if let Some(pid) = self.0 {
            let tree = trees().lock().remove(&pid);
            drop(tree);
        }
    }
}

#[cfg(windows)]
fn trees() -> &'static parking_lot::Mutex<
    std::collections::HashMap<u32, fondation_platform::process::ProcessTree>,
> {
    static TREES: std::sync::OnceLock<
        parking_lot::Mutex<
            std::collections::HashMap<u32, fondation_platform::process::ProcessTree>,
        >,
    > = std::sync::OnceLock::new();
    TREES.get_or_init(Default::default)
}

/// Stops agent process `pid`: `graceful` asks it to end (SIGTERM; Ctrl+Break to its tree on
/// Windows), otherwise it is killed (SIGKILL; the whole tree on Windows).
pub async fn stop(pid: u32, graceful: bool) {
    #[cfg(windows)]
    {
        let done = trees().lock().get(&pid).map(|tree| {
            if graceful {
                tree.interrupt().map(|_| ())
            } else {
                tree.kill()
            }
        });
        if done.is_none() {
            let _ = fondation_platform::process::signal_pid(pid, false);
        }
    }
    #[cfg(not(windows))]
    {
        let signal = if graceful { "-TERM" } else { "-KILL" };
        let _ = Command::new("kill")
            .args([signal, &pid.to_string()])
            .status()
            .await;
    }
}

/// Windows file names tried for a bare agent name, in this order over every folder.
#[cfg(windows)]
pub(crate) const WINDOWS_EXTENSIONS: [&str; 2] = ["exe", "cmd"];

/// First `<name>.exe` in `dirs`, else the first `<name>.cmd`.
#[cfg(windows)]
pub(crate) fn find_windows(name: &str, dirs: &[PathBuf]) -> Option<PathBuf> {
    WINDOWS_EXTENSIONS.iter().find_map(|ext| {
        dirs.iter()
            .map(|d| d.join(format!("{name}.{ext}")))
            .find(|p| p.is_file())
    })
}

/// An explicit path on Windows: as is when it has an extension, else `.exe` then `.cmd` added.
#[cfg(windows)]
pub(crate) fn existing_windows(path: &Path) -> Option<PathBuf> {
    if path.extension().is_some() {
        return path.is_file().then(|| path.to_path_buf());
    }
    WINDOWS_EXTENSIONS.iter().find_map(|ext| {
        let mut p = path.as_os_str().to_owned();
        p.push(format!(".{ext}"));
        let p = PathBuf::from(p);
        p.is_file().then_some(p)
    })
}

/// `node.exe` and the script a standard npm `.cmd` shim runs: the last line starts
/// `"%_prog%"  "%dp0%\<script>" %*`, `%_prog%` being `node.exe` next to the shim when present,
/// else `node`. `None` for anything else (not a `.cmd`, another form, no `node.exe` found).
#[cfg(windows)]
pub(crate) fn npm_shim_target(cmd: &Path) -> Option<(PathBuf, PathBuf)> {
    let is_cmd = cmd
        .extension()
        .is_some_and(|e| e.eq_ignore_ascii_case("cmd"));
    if !is_cmd {
        return None;
    }
    let text = std::fs::read_to_string(cmd).ok()?;
    let rel = shim_script(&text)?;
    let dir = cmd.parent()?;
    let script = dir.join(rel);
    if !script.is_file() {
        return None;
    }
    let local_node = dir.join("node.exe");
    let node = if local_node.is_file() {
        local_node
    } else {
        crate::resolve_binary("node")
            .filter(|n| n.extension().is_some_and(|e| e.eq_ignore_ascii_case("exe")))?
    };
    Some((node, script))
}

/// The script of a standard npm shim, relative to its folder (`node_modules\x\cli.js`).
#[cfg(any(windows, test))]
pub(crate) fn shim_script(text: &str) -> Option<String> {
    let line = text.lines().rev().find(|l| l.contains("\"%_prog%\""))?;
    let after = &line[line.find("\"%_prog%\"")? + "\"%_prog%\"".len()..];
    let rest = after.trim_start().strip_prefix("\"%dp0%\\")?;
    let end = rest.find('"')?;
    let (rel, tail) = (&rest[..end], &rest[end + 1..]);
    let script_like = [".js", ".mjs", ".cjs"]
        .iter()
        .any(|x| rel.to_ascii_lowercase().ends_with(x));
    (script_like && tail.trim() == "%*" && !rel.contains('%')).then(|| rel.to_string())
}

/// Tests only: makes the Python fake CLI at `path` (`#!/usr/bin/env python3`) startable as an
/// agent binary. Unix: mode 0755, the shebang runs it. Windows: a `<path>.cmd` next to it runs
/// it with the Python launcher (`py -3`), else `python.exe`; the agent lookup takes the `.cmd`
/// when given `path`, as it takes npm's `claude.cmd` for `claude`.
#[doc(hidden)]
pub fn install_script_fake(path: &Path) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    #[cfg(windows)]
    {
        let text = std::fs::read_to_string(path).unwrap();
        assert!(
            text.starts_with("#!/usr/bin/env python3"),
            "only Python fakes run on Windows: {}",
            path.display()
        );
        let dirs: Vec<PathBuf> = std::env::var_os("PATH")
            .map(|p| std::env::split_paths(&p).collect())
            .unwrap_or_default();
        let found = |name: &str| {
            dirs.iter()
                .map(|d| d.join(name))
                .find(|p| p.is_file() && !p.to_string_lossy().contains("WindowsApps"))
        };
        let runner = found("py.exe")
            .or_else(|| Some(PathBuf::from(r"C:\Windows\py.exe")).filter(|p| p.is_file()))
            .map(|py| format!("\"{}\" -3", py.display()))
            .or_else(|| found("python.exe").map(|p| format!("\"{}\"", p.display())))
            .expect("Python 3 (py.exe or python.exe) is needed for the fake CLIs on Windows");
        let name = path.file_name().unwrap().to_string_lossy();
        let mut cmd = path.as_os_str().to_owned();
        cmd.push(".cmd");
        std::fs::write(
            PathBuf::from(cmd),
            format!("@{runner} \"%~dp0{name}\" %*\r\n"),
        )
        .unwrap();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The shim `npm install -g @anthropic-ai/claude-code` writes (cmd-shim).
    const CLAUDE_SHIM: &str = "@ECHO off\r\nGOTO start\r\n:find_dp0\r\nSET dp0=%~dp0\r\nEXIT /b\r\n:start\r\nSETLOCAL\r\nCALL :find_dp0\r\n\r\nIF EXIST \"%dp0%\\node.exe\" (\r\n  SET \"_prog=%dp0%\\node.exe\"\r\n) ELSE (\r\n  SET \"_prog=node\"\r\n  SET PATHEXT=%PATHEXT:;.JS;=;%\r\n)\r\n\r\nendLocal & goto #_undefined_# 2>NUL || title %COMSPEC% & \"%_prog%\"  \"%dp0%\\node_modules\\@anthropic-ai\\claude-code\\cli.js\" %*\r\n";

    #[test]
    fn reads_the_script_of_a_standard_npm_shim() {
        assert_eq!(
            shim_script(CLAUDE_SHIM).as_deref(),
            Some(r"node_modules\@anthropic-ai\claude-code\cli.js")
        );
        assert_eq!(shim_script("@echo off\r\nclaude.exe %*\r\n"), None);
        let other = CLAUDE_SHIM.replace("cli.js\" %*", "cli.js\" --flag %*");
        assert_eq!(shim_script(&other), None);
    }

    /// `claude.cmd` from npm starts `node.exe` with the shim's script, both under a folder with a
    /// space; no extensionless `claude` (the npm `sh` script) is ever taken.
    #[cfg(windows)]
    #[test]
    fn resolves_claude_cmd_shim_windows() {
        let tmp = tempfile::tempdir().unwrap();
        let npm = tmp.path().join("Jean Dupont").join("npm");
        let pkg = npm
            .join("node_modules")
            .join("@anthropic-ai")
            .join("claude-code");
        std::fs::create_dir_all(&pkg).unwrap();
        std::fs::write(pkg.join("cli.js"), "").unwrap();
        std::fs::write(npm.join("claude"), "#!/bin/sh\n").unwrap();
        std::fs::write(npm.join("claude.cmd"), CLAUDE_SHIM).unwrap();
        std::fs::write(npm.join("node.exe"), "").unwrap();

        let found = find_windows("claude", std::slice::from_ref(&npm)).unwrap();
        assert_eq!(found, npm.join("claude.cmd"));
        assert_eq!(
            existing_windows(&npm.join("claude")),
            Some(npm.join("claude.cmd"))
        );
        let (node, script) = npm_shim_target(&found).unwrap();
        assert_eq!(node, npm.join("node.exe"));
        assert_eq!(script, pkg.join("cli.js"));
        let cmd = agent_command(&found);
        assert_eq!(cmd.as_std().get_program(), npm.join("node.exe").as_os_str());
        let args: Vec<_> = cmd.as_std().get_args().collect();
        assert_eq!(args, [pkg.join("cli.js").as_os_str()]);
    }

    /// An `.exe` anywhere in the folders wins over a `.cmd` in an earlier folder.
    #[cfg(windows)]
    #[test]
    fn resolves_exe_before_cmd() {
        let tmp = tempfile::tempdir().unwrap();
        let (npm, local) = (tmp.path().join("npm"), tmp.path().join("local"));
        std::fs::create_dir_all(&npm).unwrap();
        std::fs::create_dir_all(&local).unwrap();
        std::fs::write(npm.join("claude.cmd"), CLAUDE_SHIM).unwrap();
        std::fs::write(local.join("claude.exe"), "").unwrap();
        let dirs = [npm.clone(), local.clone()];
        assert_eq!(
            find_windows("claude", &dirs),
            Some(local.join("claude.exe"))
        );
        std::fs::remove_file(local.join("claude.exe")).unwrap();
        assert_eq!(find_windows("claude", &dirs), Some(npm.join("claude.cmd")));
        assert_eq!(find_windows("codex", &dirs), None);
    }

    /// A `.cmd` that is not an npm shim runs through `cmd.exe`: spaces, quotes and percent signs
    /// reach it as written (std quotes them for cmd).
    #[cfg(windows)]
    #[tokio::test]
    async fn other_cmd_runs_through_cmd_with_its_arguments() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join("Zoé tools");
        std::fs::create_dir_all(&dir).unwrap();
        let bat = dir.join("agent.cmd");
        std::fs::write(&bat, "@echo off\r\necho [%~1] [%~2]\r\n").unwrap();
        let mut cmd = agent_command(&bat);
        assert_eq!(cmd.as_std().get_program(), bat.as_os_str());
        let out = cmd
            .args(["two words", "100% \"sure\""])
            .output()
            .await
            .unwrap();
        assert!(out.status.success(), "{out:?}");
        let text = String::from_utf8_lossy(&out.stdout);
        assert!(text.contains("[two words]"), "{text}");
        assert!(text.contains("100%"), "{text}");
    }

    /// Stop on Windows kills the whole tree of a turn's process, grandchildren included.
    #[cfg(windows)]
    #[tokio::test]
    async fn stop_kills_the_agent_tree_windows() {
        let mut cmd = Command::from(fondation_platform::shell::script_command(
            "$p = Start-Process -PassThru -WindowStyle Hidden ping.exe -ArgumentList '-n','60','127.0.0.1'; Write-Output $p.Id; Start-Sleep 60",
        ));
        cmd.stdout(std::process::Stdio::piped());
        let (mut child, _tree) = spawn_agent(&mut cmd).unwrap();
        let pid = child.id().unwrap();
        let mut out = tokio::io::BufReader::new(child.stdout.take().unwrap());
        let mut line = String::new();
        tokio::io::AsyncBufReadExt::read_line(&mut out, &mut line)
            .await
            .unwrap();
        let grandchild: u32 = line.trim().parse().unwrap();
        stop(pid, false).await;
        let status = tokio::time::timeout(std::time::Duration::from_secs(10), child.wait())
            .await
            .unwrap()
            .unwrap();
        assert!(!status.success());
        let t0 = std::time::Instant::now();
        while fondation_platform::process::live_image(grandchild).is_some() {
            assert!(
                t0.elapsed().as_secs() < 10,
                "grandchild {grandchild} survived"
            );
            tokio::time::sleep(std::time::Duration::from_millis(50)).await;
        }
    }
}
