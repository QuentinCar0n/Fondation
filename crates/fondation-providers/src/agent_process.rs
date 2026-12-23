//! Starting and stopping agent CLIs (Claude Code, Codex, ACP agents).
//!
//! macOS and Linux: the resolved binary, spawned as is, stopped with `kill -TERM` / `kill -KILL`
//! on its pid, as always.
//!
//! Windows: a name resolves to `<name>.exe`, then `<name>.cmd`, in `PATH` and the usual install
//! folders, never to the extensionless file npm also installs (a `sh` script). A `.cmd` shim of
//! npm, pnpm or yarn (cmd-shim, old and new forms) starts `node.exe` with its script directly,
//! a one-line launcher wrapper (`@"<prog.exe>" "%~dp0<script>" %*`) its program; any other
//! `.cmd` runs through `cmd.exe /c` (Rust's std quotes the arguments for it and refuses one it
//! cannot pass safely, which then fails the spawn with that reason), with
//! `NoDefaultCurrentDirectoryInExePath` set so cmd.exe never takes a `node.bat` from the
//! repository. Each turn's process is the root of a process tree (a Job Object), as a process
//! group is elsewhere: Stop interrupts it with Ctrl+Break or kills it. At the end of a turn
//! ([`AgentTree::finish`]) a normal end releases the tree, so what the agent left running (a dev
//! server) stays, as on macOS and Linux, also when the agent itself did not exit in time and was
//! ended ([`kill_agent`]); a stop, an error or a timeout kills the whole tree.

use std::path::Path;
#[cfg(windows)]
use std::path::PathBuf;

use tokio::process::{Child, Command};

/// The command starting agent binary `bin` (resolved as [`crate::resolve_binary`]); arguments
/// are the caller's. On Windows a standard npm shim becomes `node.exe <script>`, or the
/// package's own program when its bin is one (`bin\claude.exe`).
pub fn agent_command(bin: &Path) -> Command {
    let path = crate::exe(bin);
    #[cfg(windows)]
    {
        if let Some(t) = npm_shim_target(&path)
            .or_else(|| exe_shim_target(&path))
            .or_else(|| wrapper_target(&path))
        {
            let mut cmd = Command::new(t.program);
            cmd.args(t.args).envs(t.env);
            return cmd;
        }
        let mut cmd = Command::new(&path);
        if is_batch(&path) {
            // cmd.exe looks a bare `node` up in the current folder (the repository) first.
            cmd.env("NoDefaultCurrentDirectoryInExePath", "1");
        }
        cmd
    }
    #[cfg(not(windows))]
    Command::new(path)
}

/// A `.cmd` or `.bat` file: started through cmd.exe.
#[cfg(windows)]
pub(crate) fn is_batch(path: &Path) -> bool {
    path.extension()
        .is_some_and(|x| x.eq_ignore_ascii_case("cmd") || x.eq_ignore_ascii_case("bat"))
}

/// What a recognised `.cmd` starts instead of cmd.exe.
#[cfg(windows)]
pub(crate) struct DirectTarget {
    pub program: PathBuf,
    pub args: Vec<PathBuf>,
    pub env: Vec<(String, String)>,
}

/// Spawns a turn's agent process. Windows: as the root of a process tree, registered by pid
/// for [`stop`] until the returned guard drops (which kills what is left of the tree).
/// Elsewhere: a plain spawn, as before.
pub fn spawn_agent(cmd: &mut Command) -> std::io::Result<(Child, AgentTree)> {
    #[cfg(windows)]
    {
        let (child, tree) = fondation_platform::process::spawn_tree(cmd).map_err(|e| {
            let program = Path::new(cmd.as_std().get_program());
            if is_batch(program) && e.kind() == std::io::ErrorKind::InvalidInput {
                std::io::Error::new(
                    e.kind(),
                    format!(
                        "{} is a batch file and cmd.exe cannot be given these arguments safely \
                         ({e}); install the agent's .exe or its npm package",
                        program.display()
                    ),
                )
            } else {
                e
            }
        })?;
        let pid = child.id();
        if let Some(pid) = pid {
            trees().lock().insert(
                pid,
                Entry {
                    tree,
                    stopped: false,
                    through_cmd: is_batch(Path::new(cmd.as_std().get_program())),
                },
            );
        }
        Ok((child, AgentTree(pid)))
    }
    #[cfg(not(windows))]
    {
        Ok((cmd.spawn()?, AgentTree(None)))
    }
}

/// Holds a Windows process tree registered by [`spawn_agent`] until the turn is over. Dropping
/// it is [`AgentTree::finish`] with `normal: false`. Nothing on Unix.
pub struct AgentTree(#[cfg_attr(not(windows), allow(dead_code))] Option<u32>);

impl AgentTree {
    /// The turn is over. `normal` (it was completed, whether or not the agent exited on its own)
    /// releases the tree: processes the agent left running stay, as on macOS and Linux. A
    /// stopped turn ([`stop`]), an error or a timeout (`normal: false`) kills the whole tree.
    pub fn finish(mut self, normal: bool) {
        self.end(normal);
    }

    fn end(&mut self, normal: bool) {
        #[cfg(windows)]
        if let Some(pid) = self.0.take() {
            let Some(entry) = trees().lock().remove(&pid) else {
                return;
            };
            if normal
                && !entry.stopped
                && let Err(e) = entry.tree.release()
            {
                tracing::warn!(pid, error = %e, "agent_tree_release_failed");
            }
        }
        let _ = normal;
    }
}

impl Drop for AgentTree {
    fn drop(&mut self) {
        self.end(false);
    }
}

/// A registered tree; `stopped` once [`stop`] reached it, so the turn end kills it.
#[cfg(windows)]
struct Entry {
    tree: fondation_platform::process::ProcessTree,
    stopped: bool,
    /// Started through cmd.exe, whose child is the agent.
    through_cmd: bool,
}

#[cfg(windows)]
fn trees() -> &'static parking_lot::Mutex<std::collections::HashMap<u32, Entry>> {
    static TREES: std::sync::OnceLock<parking_lot::Mutex<std::collections::HashMap<u32, Entry>>> =
        std::sync::OnceLock::new();
    TREES.get_or_init(Default::default)
}

/// Runs a short agent command (`--version`) to its end. Windows: in a process tree, killed
/// whole past `limit`. Elsewhere: `output()`, as before.
pub async fn short_output(
    cmd: &mut Command,
    limit: std::time::Duration,
) -> std::io::Result<std::process::Output> {
    #[cfg(windows)]
    {
        // stdin null, as `output()` gives it.
        cmd.stdin(std::process::Stdio::null()).kill_on_drop(true);
        let (child, _tree) = spawn_agent(cmd)?;
        tokio::time::timeout(limit, child.wait_with_output())
            .await
            .map_err(|_| std::io::Error::new(std::io::ErrorKind::TimedOut, "no answer in time"))?
    }
    #[cfg(not(windows))]
    {
        let _ = limit;
        cmd.output().await
    }
}

/// The children of `pid` when it is a cmd.exe an agent was started through: the agent, and the
/// console Windows may give it. Empty for any other process.
#[cfg(windows)]
fn behind_cmd(pid: u32) -> Vec<fondation_platform::proc_list::ProcessInfo> {
    if !trees().lock().get(&pid).is_some_and(|e| e.through_cmd) {
        return Vec::new();
    }
    let mut all = fondation_platform::proc_list::list().unwrap_or_default();
    all.retain(|p| p.ppid == pid);
    all
}

/// Windows: the process of the agent started as `pid`: its child when `pid` is the cmd.exe it was
/// started through.
#[cfg(windows)]
pub fn agent_pid(pid: u32) -> u32 {
    behind_cmd(pid)
        .into_iter()
        .find(|p| !p.exe.eq_ignore_ascii_case("conhost.exe"))
        .map_or(pid, |p| p.pid)
}

/// Kills an agent that did not exit after its turn, and only it: what it started runs on until
/// [`AgentTree::finish`] decides. On Windows an agent started through cmd.exe is its child.
pub(crate) async fn kill_agent(child: &mut Child) {
    #[cfg(windows)]
    if let Some(pid) = child.id() {
        let agents: Vec<u32> = tokio::task::spawn_blocking(move || behind_cmd(pid))
            .await
            .unwrap_or_default()
            .into_iter()
            .map(|p| p.pid)
            .collect();
        for agent in agents {
            if let Err(e) = fondation_platform::process::signal_pid(agent, false) {
                tracing::warn!(pid = agent, error = %e, "agent_kill_failed");
            }
        }
    }
    let _ = child.kill().await;
}

/// Stops agent process `pid`: `graceful` asks it to end (SIGTERM; Ctrl+Break to its tree on
/// Windows), otherwise it is killed (SIGKILL; the whole tree on Windows).
pub async fn stop(pid: u32, graceful: bool) {
    #[cfg(windows)]
    {
        let done = trees().lock().get_mut(&pid).map(|entry| {
            entry.stopped = true;
            if graceful {
                entry.tree.interrupt().map(|_| ())
            } else {
                entry.tree.kill()
            }
        });
        // No tree (spawned elsewhere, or already over): killed by pid, Windows has no
        // graceful stop by pid.
        let done = done.unwrap_or_else(|| fondation_platform::process::signal_pid(pid, false));
        if let Err(e) = done {
            tracing::warn!(pid, error = %e, graceful, "agent_stop_failed");
        }
    }
    #[cfg(not(windows))]
    {
        let signal = if graceful { "-TERM" } else { "-KILL" };
        if let Err(e) = Command::new("kill")
            .args([signal, &pid.to_string()])
            .status()
            .await
        {
            tracing::warn!(pid, error = %e, graceful, "agent_stop_failed");
        }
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

/// `node.exe` and the script a cmd-shim `.cmd` (npm, pnpm, yarn) runs, `%_prog%` or
/// `%~dp0\node.exe` being `node.exe` next to the shim when present, else `node.exe` in `PATH`.
/// pnpm's `NODE_PATH` is set as the shim sets it. `None` for anything else (not a `.cmd`,
/// another form, no `node.exe` found).
#[cfg(windows)]
pub(crate) fn npm_shim_target(cmd: &Path) -> Option<DirectTarget> {
    let is_cmd = cmd
        .extension()
        .is_some_and(|e| e.eq_ignore_ascii_case("cmd"));
    if !is_cmd {
        return None;
    }
    let text = std::fs::read_to_string(cmd).ok()?;
    let rel = shim_script(&text)?;
    let node_path = shim_node_path(&text)?;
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
    let env = node_path
        .map(|v| {
            let joined = match std::env::var("NODE_PATH") {
                Ok(old) if !old.is_empty() => format!("{old};{v}"),
                _ => v,
            };
            vec![("NODE_PATH".to_string(), joined)]
        })
        .unwrap_or_default();
    Some(DirectTarget {
        program: node,
        args: vec![script],
        env,
    })
}

/// The program a cmd-shim `.cmd` of a native bin runs (npm writes `"%dp0%\<bin>.exe" %*` when
/// the package's bin is a program, as `@anthropic-ai/claude-code` 2.1 does), started without
/// cmd.exe so the agent's arguments reach it exactly. `None` for any other `.cmd`, or when the
/// program is not there.
#[cfg(windows)]
pub(crate) fn exe_shim_target(cmd: &Path) -> Option<DirectTarget> {
    if !cmd
        .extension()
        .is_some_and(|e| e.eq_ignore_ascii_case("cmd"))
    {
        return None;
    }
    let text = std::fs::read_to_string(cmd).ok()?;
    let program = cmd.parent()?.join(shim_exe(&text)?);
    program.is_file().then(|| DirectTarget {
        program,
        args: Vec::new(),
        env: Vec::new(),
    })
}

/// The program of a cmd-shim `.cmd` of a native bin, relative to its folder: exactly the lines
/// cmd-shim writes, in its order (blank lines aside), `SET dp0=%~dp0` included, then one line
/// `"%dp0%\<path>.exe" %*`. Any other line, order or form goes through cmd.exe: cmd stops at an
/// early `EXIT /b`, and without `SET dp0=` it would run `\<path>.exe` from the drive's root.
#[cfg(any(windows, test))]
pub(crate) fn shim_exe(text: &str) -> Option<String> {
    const OWN_LINES: [&str; 8] = [
        "echo off",
        "goto start",
        ":find_dp0",
        "set dp0=%~dp0",
        "exit /b",
        ":start",
        "setlocal",
        "call :find_dp0",
    ];
    let lines: Vec<String> = text
        .lines()
        .map(|l| {
            let l = l.trim();
            l.strip_prefix('@').unwrap_or(l).trim().to_string()
        })
        .filter(|l| !l.is_empty())
        .collect();
    let [own @ .., run] = lines.as_slice() else {
        return None;
    };
    if own.len() != OWN_LINES.len()
        || own
            .iter()
            .zip(OWN_LINES)
            .any(|(l, want)| !l.eq_ignore_ascii_case(want))
    {
        return None;
    }
    let body = run.strip_suffix("%*")?.trim_end().strip_suffix('"')?;
    let rel = body.strip_prefix("\"%dp0%\\")?;
    let plain = !rel.is_empty() && !rel.contains(['%', '"', '&', '|', '<', '>', '^']);
    (plain && rel.to_ascii_lowercase().ends_with(".exe")).then(|| rel.to_string())
}

/// A one-line `.cmd` wrapper `@"C:\...\prog.exe" [flags] "%~dp0<script>" %*` (a launcher
/// running a script next to it): the program and its arguments, started without `cmd.exe` so
/// the agent's arguments reach it exactly. `None` for any other `.cmd`.
#[cfg(windows)]
pub(crate) fn wrapper_target(cmd: &Path) -> Option<DirectTarget> {
    if !cmd
        .extension()
        .is_some_and(|e| e.eq_ignore_ascii_case("cmd"))
    {
        return None;
    }
    let text = std::fs::read_to_string(cmd).ok()?;
    let (program, flags, rel) = wrapper_parts(&text)?;
    let program = PathBuf::from(program);
    let script = cmd.parent()?.join(rel);
    if !program.is_absolute() || !program.is_file() || !script.is_file() {
        return None;
    }
    let mut args: Vec<PathBuf> = flags.into_iter().map(PathBuf::from).collect();
    args.push(script);
    Some(DirectTarget {
        program,
        args,
        env: Vec::new(),
    })
}

/// `(program, flags, script)` of a one-line wrapper `@"<program>" <flags> "%~dp0<script>" %*`,
/// the flags plain words (`-3`); blank lines and `@echo off` around it are allowed.
#[cfg(any(windows, test))]
pub(crate) fn wrapper_parts(text: &str) -> Option<(String, Vec<String>, String)> {
    let mut lines = text
        .lines()
        .map(str::trim)
        .filter(|l| !l.is_empty() && !l.eq_ignore_ascii_case("@echo off"));
    let line = lines.next()?;
    if lines.next().is_some() {
        return None;
    }
    let rest = line.strip_prefix('@').unwrap_or(line).strip_prefix('"')?;
    let end = rest.find('"')?;
    let program = &rest[..end];
    let rest = rest[end + 1..].strip_suffix("%*")?.trim_end();
    let (flags, script) = rest.rsplit_once(" \"%~dp0")?;
    let script = script.strip_suffix('"')?;
    let flags: Vec<String> = flags.split_whitespace().map(str::to_string).collect();
    let plain = |s: &str| !s.is_empty() && !s.contains(['%', '"', '&', '|', '<', '>', '^']);
    (plain(program) && plain(script) && flags.iter().all(|f| plain(f)))
        .then(|| (program.to_string(), flags, script.to_string()))
}

/// The script of a cmd-shim `.cmd`, relative to its folder (`node_modules\x\cli.js`). Every
/// line must be one cmd-shim writes (npm, pnpm, yarn, older npm): its own `IF`/`SET`/`GOTO`
/// lines, and the lines that run node on `"%dp0%\<script>" %*` or `"%~dp0\<script>" %*`, node
/// being `"%_prog%"`, `"%~dp0\node.exe"` or a bare `node`. A bare `node` also needs cmd-shim's
/// marks (`SET PATHEXT=%PATHEXT:;.JS;=;%` or `IF EXIST "%~dp0\node.exe"`). Any other line
/// (`call`, another `set`, a command before `node`) and the `.cmd` goes through cmd.exe.
#[cfg(any(windows, test))]
pub(crate) fn shim_script(text: &str) -> Option<String> {
    const OWN_LINES: [&str; 18] = [
        "",
        "echo off",
        "goto start",
        ":find_dp0",
        "set dp0=%~dp0",
        "exit /b",
        ":start",
        "setlocal",
        "call :find_dp0",
        "endlocal",
        r#"if exist "%dp0%\node.exe" ("#,
        r#"if exist "%~dp0\node.exe" ("#,
        r#"set "_prog=%dp0%\node.exe""#,
        r#"set "_prog=node""#,
        ") else (",
        ")",
        "set pathext=%pathext:;.js;=;%",
        "if not defined node_path (",
    ];
    let (mut rel, mut bare_node, mut marks) = (None::<String>, false, false);
    for line in text.lines() {
        let l = line.trim();
        let l = l.strip_prefix('@').unwrap_or(l).trim();
        if let Some((r, bare)) = shim_line_script(l) {
            if rel.as_ref().is_some_and(|x| *x != r) {
                return None;
            }
            rel = Some(r);
            bare_node |= bare;
            continue;
        }
        let low = l.to_ascii_lowercase();
        marks |= low == "set pathext=%pathext:;.js;=;%" || low.starts_with("if exist ");
        let own = OWN_LINES.contains(&low.as_str()) || node_path_value(l).is_some();
        if !own {
            return None;
        }
    }
    if bare_node && !marks {
        return None;
    }
    rel
}

/// `(script, bare node)` of one cmd-shim line that runs node, `@` already stripped.
#[cfg(any(windows, test))]
fn shim_line_script(line: &str) -> Option<(String, bool)> {
    let body = line.strip_suffix("%*")?.trim_end().strip_suffix('"')?;
    let (before, rel) = ["\"%dp0%\\", "\"%~dp0\\"]
        .iter()
        .filter_map(|p| body.rfind(p).map(|i| (&body[..i], &body[i + p.len()..])))
        .max_by_key(|(before, _)| before.len())?;
    let node = before.trim().to_ascii_lowercase();
    let bare = node == "node";
    let runs_node = bare
        || [
            r#""%_prog%""#,
            r#"endlocal & goto #_undefined_# 2>nul || title %comspec% & "%_prog%""#,
            r#""%~dp0\node.exe""#,
            r#""%dp0%\node.exe""#,
        ]
        .contains(&node.as_str());
    let script_like = [".js", ".mjs", ".cjs"]
        .iter()
        .any(|x| rel.to_ascii_lowercase().ends_with(x));
    (runs_node && script_like && !rel.contains(['%', '"'])).then(|| (rel.to_string(), bare))
}

/// The value of a cmd-shim `SET "NODE_PATH=<value>"` line (`@` optional, already stripped or
/// not), the line ending right after the closing quote and the value free of `"&|<>^`. `None`
/// for any other line, so a chained command after it never passes for one of the shim's lines.
#[cfg(any(windows, test))]
fn node_path_value(line: &str) -> Option<&str> {
    const PREFIX: &str = "set \"node_path=";
    let l = line.trim();
    let l = l.strip_prefix('@').unwrap_or(l);
    let head = l.get(..PREFIX.len())?;
    if !head.eq_ignore_ascii_case(PREFIX) {
        return None;
    }
    let value = l[PREFIX.len()..].strip_suffix('"')?;
    (!value.contains(['"', '&', '|', '<', '>', '^'])).then_some(value)
}

/// pnpm's `@SET "NODE_PATH=<dirs>"` (the branch where `NODE_PATH` is not set yet): `Some(None)`
/// without one. `None` (the `.cmd` goes through cmd.exe) for a value Fondation cannot read (a
/// `%` in it), or unless there is exactly one such line and one ELSE line that is exactly
/// `%NODE_PATH%;` followed by the same value.
#[cfg(any(windows, test))]
pub(crate) fn shim_node_path(text: &str) -> Option<Option<String>> {
    const ELSE: &str = "%node_path%;";
    let (mut first, mut appended) = (Vec::new(), Vec::new());
    for line in text.lines() {
        let l = line.trim();
        let l = l.strip_prefix('@').unwrap_or(l).trim();
        let head = l.get(.."set \"node_path=".len());
        if head.is_some_and(|h| h.eq_ignore_ascii_case("set \"node_path=")) {
            let value = node_path_value(l)?;
            match value.get(..ELSE.len()) {
                Some(head) if head.eq_ignore_ascii_case(ELSE) => {
                    appended.push(&value[ELSE.len()..])
                }
                _ => first.push(value),
            }
        }
    }
    match (first.as_slice(), appended.as_slice()) {
        ([], []) => Some(None),
        ([v], [a]) if v == a && !v.contains('%') => Some(Some(v.to_string())),
        _ => None,
    }
}

#[cfg(feature = "test-support")]
pub mod test_support;

#[cfg(test)]
mod tests {
    use super::*;

    /// The shim `npm install -g @anthropic-ai/claude-code` writes (cmd-shim).
    const CLAUDE_SHIM: &str = "@ECHO off\r\nGOTO start\r\n:find_dp0\r\nSET dp0=%~dp0\r\nEXIT /b\r\n:start\r\nSETLOCAL\r\nCALL :find_dp0\r\n\r\nIF EXIST \"%dp0%\\node.exe\" (\r\n  SET \"_prog=%dp0%\\node.exe\"\r\n) ELSE (\r\n  SET \"_prog=node\"\r\n  SET PATHEXT=%PATHEXT:;.JS;=;%\r\n)\r\n\r\nendLocal & goto #_undefined_# 2>NUL || title %COMSPEC% & \"%_prog%\"  \"%dp0%\\node_modules\\@anthropic-ai\\claude-code\\cli.js\" %*\r\n";

    /// The shim npm writes for a package whose bin is a native program (cmd-shim without a
    /// shebang): `@anthropic-ai/claude-code` 2.1 ships `bin\claude.exe`.
    const CLAUDE_EXE_SHIM: &str = "@ECHO off\r\nGOTO start\r\n:find_dp0\r\nSET dp0=%~dp0\r\nEXIT /b\r\n:start\r\nSETLOCAL\r\nCALL :find_dp0\r\n\"%dp0%\\node_modules\\@anthropic-ai\\claude-code\\bin\\claude.exe\"   %*\r\n";

    #[test]
    fn reads_the_program_of_an_npm_shim_of_a_native_bin() {
        assert_eq!(
            shim_exe(CLAUDE_EXE_SHIM).as_deref(),
            Some(r"node_modules\@anthropic-ai\claude-code\bin\claude.exe")
        );
        // The node shims are not this form, and this one is no node shim.
        assert_eq!(shim_exe(CLAUDE_SHIM), None);
        assert_eq!(shim_script(CLAUDE_EXE_SHIM), None);
        // Anything more than cmd-shim's own lines goes through cmd.exe.
        for bad in [
            CLAUDE_EXE_SHIM.replace("\"%dp0%\\", "call \"%dp0%\\"),
            CLAUDE_EXE_SHIM.replace("SETLOCAL", "SET X=1"),
            CLAUDE_EXE_SHIM.replace("claude.exe", "claude.bat"),
            CLAUDE_EXE_SHIM.replace("claude.exe", "%X%.exe"),
            CLAUDE_EXE_SHIM.replace("%*", "%* & calc"),
            // An early exit, and a shim that never sets dp0.
            "@echo off\r\nexit /b\r\n\"%dp0%\\probe.exe\" %*\r\n".to_string(),
            CLAUDE_EXE_SHIM.replace("SET dp0=%~dp0\r\n", ""),
            CLAUDE_EXE_SHIM.replace("GOTO start\r\n", ""),
            CLAUDE_EXE_SHIM.replace("\"%dp0%\\", "\"%~dp0\\"),
            format!("{CLAUDE_EXE_SHIM}\"%dp0%\\other.exe\" %*\r\n"),
        ] {
            assert_eq!(shim_exe(&bad), None, "{bad}");
        }
    }

    /// The npm shim of a native bin starts that program directly, without cmd.exe.
    #[cfg(windows)]
    #[test]
    fn resolves_an_npm_shim_of_a_native_bin_windows() {
        let tmp = tempfile::tempdir().unwrap();
        let npm = tmp.path().join("npm pr\u{e9}fixe");
        let bin = npm.join(r"node_modules\@anthropic-ai\claude-code\bin");
        std::fs::create_dir_all(&bin).unwrap();
        std::fs::write(bin.join("claude.exe"), "").unwrap();
        std::fs::write(npm.join("claude.cmd"), CLAUDE_EXE_SHIM).unwrap();
        let cmd = agent_command(&npm.join("claude.cmd"));
        assert_eq!(
            cmd.as_std().get_program(),
            bin.join("claude.exe").as_os_str()
        );
        assert_eq!(cmd.as_std().get_args().count(), 0);
        // A shim whose program is missing is left to cmd.exe.
        std::fs::remove_file(bin.join("claude.exe")).unwrap();
        let cmd = agent_command(&npm.join("claude.cmd"));
        assert_eq!(
            cmd.as_std().get_program(),
            npm.join("claude.cmd").as_os_str()
        );
    }

    #[test]
    fn reads_the_script_of_a_standard_npm_shim() {
        assert_eq!(
            shim_script(CLAUDE_SHIM).as_deref(),
            Some(r"node_modules\@anthropic-ai\claude-code\cli.js")
        );
        assert_eq!(shim_script("@echo off\r\nclaude.exe %*\r\n"), None);
        let other = CLAUDE_SHIM.replace("cli.js\" %*", "cli.js\" --flag %*");
        assert_eq!(shim_script(&other), None);
        assert_eq!(shim_node_path(CLAUDE_SHIM), Some(None));
    }

    /// pnpm's shim, with its `NODE_PATH`.
    const PNPM_SHIM: &str = "@SETLOCAL\r\n@IF NOT DEFINED NODE_PATH (\r\n  @SET \"NODE_PATH=C:\\Users\\Jean\\AppData\\Local\\pnpm\\global\\5\\node_modules\"\r\n) ELSE (\r\n  @SET \"NODE_PATH=%NODE_PATH%;C:\\Users\\Jean\\AppData\\Local\\pnpm\\global\\5\\node_modules\"\r\n)\r\n@IF EXIST \"%~dp0\\node.exe\" (\r\n  \"%~dp0\\node.exe\"  \"%~dp0\\..\\pnpm\\global\\5\\node_modules\\@openai\\codex\\bin\\codex.js\" %*\r\n) ELSE (\r\n  @SET PATHEXT=%PATHEXT:;.JS;=;%\r\n  node  \"%~dp0\\..\\pnpm\\global\\5\\node_modules\\@openai\\codex\\bin\\codex.js\" %*\r\n)\r\n";

    /// The older cmd-shim form (npm before 7, yarn).
    const OLD_SHIM: &str = "@IF EXIST \"%~dp0\\node.exe\" (\r\n  \"%~dp0\\node.exe\"  \"%~dp0\\node_modules\\yarn\\bin\\yarn.js\" %*\r\n) ELSE (\r\n  @SETLOCAL\r\n  @SET PATHEXT=%PATHEXT:;.JS;=;%\r\n  node  \"%~dp0\\node_modules\\yarn\\bin\\yarn.js\" %*\r\n)\r\n";

    /// A `.cmd` that sets something up before `node`, or a bare `node` without cmd-shim's own
    /// marks, is not a shim: it goes through cmd.exe, so what it sets up still happens.
    #[test]
    fn a_cmd_that_does_more_than_cmd_shim_is_not_a_shim() {
        for text in [
            "@set NODE_OPTIONS=--max-old-space-size=8192 & node \"%~dp0\\cli.js\" %*\r\n",
            "@node \"%~dp0\\cli.js\" %*\r\n",
            "@SETLOCAL\r\n@SET NODE_OPTIONS=--x\r\n@SET PATHEXT=%PATHEXT:;.JS;=;%\r\nnode  \"%~dp0\\cli.js\" %*\r\n",
            "@call \"%~dp0\\setup.cmd\"\r\n@IF EXIST \"%~dp0\\node.exe\" (\r\n  \"%~dp0\\node.exe\"  \"%~dp0\\cli.js\" %*\r\n)\r\n",
        ] {
            assert_eq!(shim_script(text), None, "{text}");
        }
        assert_eq!(
            shim_script(&OLD_SHIM.replace("@SETLOCAL\r\n", "@SETLOCAL\r\n  call x.cmd\r\n")),
            None
        );
        // pnpm's NODE_PATH lines: a command chained after either one, or an ELSE value that is
        // not the IF value, and cmd.exe runs the shim, so what it does still happens.
        let dir = r"C:\Users\Jean\AppData\Local\pnpm\global\5\node_modules";
        let if_line = format!("@SET \"NODE_PATH={dir}\"");
        let else_line = format!("@SET \"NODE_PATH=%NODE_PATH%;{dir}\"");
        let is_shim = |t: &str| shim_script(t).is_some() && shim_node_path(t).is_some();
        assert!(is_shim(PNPM_SHIM));
        // A chained line is not one of the shim's own lines: `shim_script` refuses it by the
        // character rule alone, even with both lines chained alike (equal values).
        let chain = r#"" & SET NODE_OPTIONS=--max-old-space-size=8192 & rem ""#;
        let chained_if = format!("@SET \"NODE_PATH={dir}{chain}");
        let chained_else = format!("@SET \"NODE_PATH=%NODE_PATH%;{dir}{chain}");
        for text in [
            PNPM_SHIM.replace(&if_line, &chained_if),
            PNPM_SHIM.replace(&else_line, &chained_else),
            PNPM_SHIM
                .replace(&if_line, &chained_if)
                .replace(&else_line, &chained_else),
        ] {
            assert_ne!(text, PNPM_SHIM);
            assert_eq!(shim_script(&text), None, "{text}");
            assert!(!is_shim(&text), "{text}");
        }
        let both = PNPM_SHIM
            .replace(&if_line, &chained_if)
            .replace(&else_line, &chained_else);
        assert_eq!(shim_node_path(&both), None);
        // An ELSE value that is not the IF value.
        let other = PNPM_SHIM.replace(
            &else_line,
            r#"@SET "NODE_PATH=%NODE_PATH%;C:\other\node_modules""#,
        );
        assert_ne!(other, PNPM_SHIM);
        assert!(!is_shim(&other));
        // Without the `@`, the line still sets NODE_PATH, as cmd.exe would.
        let plain = PNPM_SHIM.replace(&if_line, &if_line[1..]);
        assert_ne!(plain, PNPM_SHIM);
        assert!(shim_script(&plain).is_some());
        assert_eq!(shim_node_path(&plain), Some(Some(dir.to_string())));
    }

    #[test]
    fn reads_pnpm_yarn_and_older_cmd_shims() {
        assert_eq!(
            shim_script(PNPM_SHIM).as_deref(),
            Some(r"..\pnpm\global\5\node_modules\@openai\codex\bin\codex.js")
        );
        assert_eq!(
            shim_node_path(PNPM_SHIM),
            Some(Some(
                r"C:\Users\Jean\AppData\Local\pnpm\global\5\node_modules".to_string()
            ))
        );
        assert_eq!(
            shim_script(OLD_SHIM).as_deref(),
            Some(r"node_modules\yarn\bin\yarn.js")
        );
        assert_eq!(shim_node_path(OLD_SHIM), Some(None));
        // Another program before the script, or a value Fondation cannot read: not a shim.
        assert_eq!(
            shim_script(
                &OLD_SHIM
                    .replace("node  ", "deno  ")
                    .replace("\"%~dp0\\node.exe\"  ", "x ")
            ),
            None
        );
        assert_eq!(shim_node_path("@SET \"NODE_PATH=%APPDATA%\\x\"\r\n"), None);
    }

    #[test]
    fn reads_a_one_line_launcher_wrapper() {
        let text = "@\"C:\\Program Files\\Python313\\python.exe\" -3 \"%~dp0claude\" %*\r\n";
        assert_eq!(
            wrapper_parts(text),
            Some((
                r"C:\Program Files\Python313\python.exe".to_string(),
                vec!["-3".to_string()],
                "claude".to_string()
            ))
        );
        let bare = "@echo off\r\n\"C:\\py.exe\" \"%~dp0tool.py\" %*\r\n";
        assert_eq!(
            wrapper_parts(bare).map(|p| p.2),
            Some("tool.py".to_string())
        );
        for other in [
            "@\"C:\\py.exe\" \"%~dp0a\" %*\r\necho more\r\n",
            "@\"C:\\py.exe\" \"%~dp0a\" --x %*\r\n",
            "@\"C:\\py.exe\" %FOO% \"%~dp0a\" %*\r\n",
            "@C:\\py.exe \"%~dp0a\" %*\r\n",
        ] {
            assert_eq!(wrapper_parts(other), None, "{other}");
        }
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
        let t = npm_shim_target(&found).unwrap();
        assert_eq!(t.program, npm.join("node.exe"));
        assert_eq!(t.args, [pkg.join("cli.js")]);
        assert!(t.env.is_empty());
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

    /// The real npm makes a cmd-shim for a package whose bin is a node script (`npm install -g`
    /// of a local folder): `agent_command` starts `node.exe` on that script, without cmd.exe,
    /// and the arguments arrive as given. Needs `node` (with its npm) on `PATH`; skipped with a
    /// message otherwise.
    #[cfg(windows)]
    #[tokio::test]
    async fn a_real_npm_shim_starts_node_on_its_script_windows() {
        use fondation_platform::test_support::{OnCi, skip};
        let Some(node) = crate::resolve_binary("node") else {
            return skip(OnCi::Has, "node is not on PATH");
        };
        let npm_cli = node.with_file_name(r"node_modules\npm\bin\npm-cli.js");
        if !npm_cli.is_file() {
            return skip(OnCi::Has, &format!("no npm next to {}", node.display()));
        }
        let tmp = tempfile::tempdir().unwrap();
        let pkg = tmp.path().join("probe package");
        std::fs::create_dir_all(&pkg).unwrap();
        std::fs::write(
            pkg.join("package.json"),
            r#"{"name":"fondation-shim-probe","version":"1.0.0","bin":{"fondation-shim-probe":"cli.js"}}"#,
        )
        .unwrap();
        std::fs::write(
            pkg.join("cli.js"),
            "#!/usr/bin/env node\nconsole.log(JSON.stringify([process.execPath, ...process.argv.slice(1)]));\n",
        )
        .unwrap();
        let prefix = tmp.path().join("npm pr\u{e9}fixe");
        let out = std::process::Command::new(&node)
            .arg(&npm_cli)
            .args(["install", "-g", "--no-audit", "--no-fund", "--prefix"])
            .arg(&prefix)
            .arg(&pkg)
            .env("npm_config_cache", tmp.path().join("cache"))
            .env("npm_config_update_notifier", "false")
            .output()
            .unwrap();
        assert!(out.status.success(), "npm install: {out:?}");
        let shim = prefix.join("fondation-shim-probe.cmd");
        let text = std::fs::read_to_string(&shim).unwrap();
        assert!(text.contains("%_prog%"), "not a node cmd-shim:\n{text}");

        let mut cmd = agent_command(&shim);
        let script = prefix.join(r"node_modules\fondation-shim-probe\cli.js");
        assert_eq!(cmd.as_std().get_program(), node.as_os_str());
        let args: Vec<_> = cmd.as_std().get_args().collect();
        assert_eq!(args, [script.as_os_str()]);
        let given = ["two words", "100% \"sure\"", "%PATH%", "\u{e9}t\u{e9}"];
        let out = cmd.args(given).output().await.unwrap();
        assert!(out.status.success(), "{out:?}");
        let seen: Vec<String> = serde_json::from_slice(&out.stdout).unwrap();
        assert_eq!(std::path::Path::new(&seen[0]), node.as_path());
        assert_eq!(std::path::Path::new(&seen[1]), script.as_path());
        assert_eq!(&seen[2..], given);
    }

    /// A `.cmd` that is not an npm shim runs through `cmd.exe`: spaces and percent signs reach
    /// it as written and `%PATH%` is not expanded; a quote inside an argument arrives doubled
    /// (`""`), cmd's own escape, which std uses for batch files.
    #[cfg(windows)]
    #[tokio::test]
    async fn other_cmd_runs_through_cmd_with_its_arguments() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join("Zoé tools");
        std::fs::create_dir_all(&dir).unwrap();
        let bat = dir.join("agent.cmd");
        std::fs::write(&bat, "@echo off\r\necho [%~1] [%~2] [%~3]\r\n").unwrap();
        let mut cmd = agent_command(&bat);
        assert_eq!(cmd.as_std().get_program(), bat.as_os_str());
        let out = cmd
            .args(["two words", "100% \"sure\"", "%PATH%"])
            .output()
            .await
            .unwrap();
        assert!(out.status.success(), "{out:?}");
        let text = String::from_utf8_lossy(&out.stdout);
        assert_eq!(text.trim_end(), r#"[two words] [100% ""sure""] [%PATH%]"#);
    }

    /// cmd.exe started for a `.cmd` never takes a `node.bat` from the agent's working folder
    /// (the repository).
    #[cfg(windows)]
    #[tokio::test]
    async fn a_planted_node_bat_in_the_repo_is_not_run() {
        let tmp = tempfile::tempdir().unwrap();
        let (tools, repo) = (tmp.path().join("tools"), tmp.path().join("repo"));
        std::fs::create_dir_all(&tools).unwrap();
        std::fs::create_dir_all(&repo).unwrap();
        let shim = tools.join("agent.cmd");
        std::fs::write(&shim, "@echo off\r\nnode -v\r\n").unwrap();
        std::fs::write(repo.join("node.bat"), "@echo PLANTED node from repo\r\n").unwrap();
        let mut cmd = agent_command(&shim);
        cmd.current_dir(&repo);
        let out = cmd.output().await.unwrap();
        let text = String::from_utf8_lossy(&out.stdout);
        assert!(!text.contains("PLANTED"), "{text}");
        // Without the variable cmd.exe does take it: the test sees the hole it closes.
        let mut bare = Command::new(&shim);
        bare.current_dir(&repo)
            .env_remove("NoDefaultCurrentDirectoryInExePath");
        let out = bare.output().await.unwrap();
        assert!(String::from_utf8_lossy(&out.stdout).contains("PLANTED"));
    }

    /// A `.cmd` that matches no known form, given an argument cmd.exe cannot take (a new
    /// line), fails with a message that names the cause.
    #[cfg(windows)]
    #[test]
    fn a_batch_file_refused_by_std_says_why() {
        let tmp = tempfile::tempdir().unwrap();
        let bat = tmp.path().join("agent.cmd");
        std::fs::write(&bat, "@echo off\r\necho %*\r\n").unwrap();
        let rt = tokio::runtime::Runtime::new().unwrap();
        let _guard = rt.enter();
        let mut cmd = agent_command(&bat);
        cmd.arg("line one\nline two");
        let e = spawn_agent(&mut cmd)
            .err()
            .expect("std refuses the argument");
        assert_eq!(e.kind(), std::io::ErrorKind::InvalidInput);
        // Ours around std's own reason (whose text std does not promise).
        let text = e.to_string();
        let start = format!(
            "{} is a batch file and cmd.exe cannot be given these arguments safely (",
            bat.display()
        );
        assert!(text.starts_with(&start), "{text}");
        assert!(
            text.ends_with("); install the agent's .exe or its npm package"),
            "{text}"
        );
    }

    /// What the diagnostics measure is the agent, not the cmd.exe it was started through.
    #[cfg(windows)]
    #[tokio::test]
    async fn the_agent_behind_cmd_is_its_child_windows() {
        let tmp = tempfile::tempdir().unwrap();
        let bat = tmp.path().join("agent.cmd");
        std::fs::write(&bat, "@echo off\r\nping.exe -n 60 127.0.0.1\r\n").unwrap();
        let mut cmd = agent_command(&bat);
        cmd.stdout(std::process::Stdio::null());
        let (child, tree) = spawn_agent(&mut cmd).unwrap();
        let cmd_pid = child.id().unwrap();
        let t0 = std::time::Instant::now();
        while agent_pid(cmd_pid) == cmd_pid {
            assert!(t0.elapsed().as_secs() < 20, "cmd.exe has no child");
            tokio::time::sleep(std::time::Duration::from_millis(50)).await;
        }
        let image = fondation_platform::process::live_image(agent_pid(cmd_pid)).unwrap();
        let name = image.file_name().unwrap().to_ascii_lowercase();
        assert_eq!(name, "ping.exe");
        tree.finish(false);
        // Not an agent of ours: itself.
        assert_eq!(agent_pid(std::process::id()), std::process::id());
    }

    /// Spawns a script that starts a grandchild (`ping`), prints its pid and exits.
    #[cfg(windows)]
    async fn agent_with_grandchild() -> (Child, AgentTree, u32) {
        let mut cmd = Command::from(fondation_platform::shell::script_command(
            "$p = Start-Process -PassThru -WindowStyle Hidden ping.exe -ArgumentList '-n','60','127.0.0.1'; Write-Output $p.Id",
        ));
        cmd.stdout(std::process::Stdio::piped());
        let (mut child, tree) = spawn_agent(&mut cmd).unwrap();
        let mut out = tokio::io::BufReader::new(child.stdout.take().unwrap());
        let mut line = String::new();
        tokio::io::AsyncBufReadExt::read_line(&mut out, &mut line)
            .await
            .unwrap();
        (child, tree, line.trim().parse().unwrap())
    }

    #[cfg(windows)]
    async fn gone_within_10s(pid: u32) -> bool {
        let t0 = std::time::Instant::now();
        while fondation_platform::process::live_image(pid).is_some() {
            if t0.elapsed().as_secs() >= 10 {
                return false;
            }
            tokio::time::sleep(std::time::Duration::from_millis(50)).await;
        }
        true
    }

    /// A normal turn end leaves what the agent started running (a dev server), as on macOS
    /// and Linux; a failed one kills the whole tree.
    #[cfg(windows)]
    #[tokio::test]
    async fn turn_end_releases_or_kills_the_tree_windows() {
        let (mut child, tree, grandchild) = agent_with_grandchild().await;
        assert!(child.wait().await.unwrap().success());
        tree.finish(true);
        tokio::time::sleep(std::time::Duration::from_millis(500)).await;
        assert!(fondation_platform::process::live_image(grandchild).is_some());
        fondation_platform::process::signal_pid(grandchild, false).unwrap();

        let (mut child, tree, grandchild) = agent_with_grandchild().await;
        child.wait().await.unwrap();
        tree.finish(false);
        assert!(gone_within_10s(grandchild).await, "{grandchild} survived");
    }

    /// A short command (the health check's `--version`) that hangs is killed with its tree at
    /// the limit (Windows).
    #[cfg(windows)]
    #[tokio::test]
    async fn short_output_kills_a_hung_command_at_the_limit_windows() {
        let tmp = tempfile::tempdir().unwrap();
        let pid_file = tmp.path().join("grandchild.pid");
        let mut cmd = Command::from(fondation_platform::shell::script_command(&format!(
            "$p = Start-Process -PassThru -WindowStyle Hidden ping.exe -ArgumentList '-n','60','127.0.0.1'\nSet-Content -LiteralPath '{}' $p.Id\nStart-Sleep 60",
            pid_file.display()
        )));
        cmd.stdout(std::process::Stdio::piped());
        let t0 = std::time::Instant::now();
        let e = short_output(&mut cmd, std::time::Duration::from_secs(5))
            .await
            .unwrap_err();
        assert_eq!(e.kind(), std::io::ErrorKind::TimedOut);
        assert!(t0.elapsed().as_secs() < 15);
        let pid: u32 = std::fs::read_to_string(&pid_file)
            .unwrap()
            .trim()
            .parse()
            .unwrap();
        assert!(gone_within_10s(pid).await, "grandchild {pid} survived");
    }

    /// A stopped turn kills its tree at the end even when it then counts as normal.
    #[cfg(windows)]
    #[tokio::test]
    async fn a_stopped_turn_end_kills_the_tree_windows() {
        let (mut child, tree, grandchild) = agent_with_grandchild().await;
        let pid = child.id().unwrap_or(0);
        child.wait().await.unwrap();
        stop(pid, true).await;
        tree.finish(true);
        assert!(gone_within_10s(grandchild).await, "{grandchild} survived");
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
