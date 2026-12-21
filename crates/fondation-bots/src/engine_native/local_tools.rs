//! The native engine's local tools: `shell`, `read_file`, `write_file` (plan decision 4).
//!
//! - `shell`: `/bin/zsh -f -c <command>` (Windows: `powershell.exe -NoProfile -NonInteractive
//!   -Command <command>`), stdin `/dev/null`, its own process tree
//!   (`fondation_platform::process`: a process group, a Job Object on Windows), stdout and stderr
//!   merged on one pipe in arrival order. The environment is an allow list (no API key, no
//!   token, no vault-derived variable is inherited; a kept variable whose value holds a secret is
//!   dropped too). Every chunk goes through a [`StreamRedactor`] before `on_chunk` sees it, and
//!   the result keeps the last [`SHELL_OUTPUT_TAIL`] bytes of the masked output. Time-out,
//!   cancel (a Stop, the turn's time limit) or the end of the call: SIGTERM to the group,
//!   SIGKILL 1.5 s later if a member is left, so no background child outlives its call (Windows:
//!   the tree is usually terminated at once, see `ProcessTree::interrupt`). A
//!   child that leaves the group (`setsid`) is not followed. `-f` keeps zsh from
//!   reading any startup file (`~/.zshenv` included), so nothing the user exports there reaches
//!   the shell; `PATH` comes from the daemon, or a default with Homebrew's folders (Windows: the
//!   system and PowerShell folders).
//! - `read_file` and `write_file` take the path the policy judged (`paths::resolve`, so free of
//!   links) and open it by walking from `/` one component at a time with `openat(O_NOFOLLOW)`:
//!   any symbolic link met at open time is refused, so a link swapped in after the decision
//!   cannot redirect the call. `read_file` uses that no-follow walk (no re-check by `F_GETPATH`).
//!   `write_file` writes a unique temporary file next to the target (mode 0600 for a new file,
//!   the old permission bits otherwise, without setuid, setgid or sticky), then `renameat` over
//!   it. A read-only file (no owner write bit) is only replaced when the caller allows it (Full
//!   access).
//! - Windows has no `openat`: each component is checked with `symlink_metadata` and any
//!   symbolic link or junction (`FILE_ATTRIBUTE_REPARSE_POINT`) is refused, the file itself is
//!   opened with `FILE_FLAG_OPEN_REPARSE_POINT` and checked on its handle, then read or written
//!   with `std::fs` (temporary file and rename). A folder swapped for a junction between the
//!   check and the open is not caught. A read-only file (the read-only attribute) follows the
//!   rule above and stays read-only once replaced; the new file takes the folder's inherited
//!   ACL.
//!
//! The text these tools return is not masked here, except the shell output: the caller passes
//! every tool result through the turn's `Redactor` (`redact.rs`).

use super::redact::{Redactor, StreamRedactor};
use fondation_platform::process::{ProcessTree, spawn_tree};
#[cfg(unix)]
use std::ffi::CString;
use std::ffi::{OsStr, OsString};
use std::io::{Read, Write};
#[cfg(unix)]
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
#[cfg(unix)]
use std::os::unix::ffi::{OsStrExt, OsStringExt};
#[cfg(unix)]
use std::os::unix::fs::PermissionsExt;
#[cfg(unix)]
use std::path::Component;
use std::path::Path;
use std::process::Stdio;
use std::time::{Duration, Instant};
#[cfg(unix)]
use tokio::io::AsyncReadExt;
use tokio_util::sync::CancellationToken;

pub const SHELL_DEFAULT_TIMEOUT: Duration = Duration::from_secs(120);
pub const SHELL_MAX_TIMEOUT: Duration = Duration::from_secs(600);
pub const SHELL_OUTPUT_TAIL: usize = 32 * 1024;
pub const READ_FILE_MAX: u64 = 256 * 1024;

/// SIGTERM to SIGKILL.
const KILL_GRACE: Duration = Duration::from_millis(1500);
/// After the shell exits, how long output from its leftover children is still read.
const DRAIN_GRACE: Duration = Duration::from_millis(250);
/// After a kill, how long the pipe is still read (keeps a stop within about 2 s).
const DRAIN_AFTER_KILL: Duration = Duration::from_millis(100);
/// Bytes read from the output pipe at once.
const PIPE_CHUNK: usize = 16 * 1024;
/// Folders appended to the shell's `PATH` when missing (launchd gives the daemon a bare one).
#[cfg(unix)]
const STANDARD_PATH_DIRS: [&str; 7] = [
    "/opt/homebrew/bin",
    "/opt/homebrew/sbin",
    "/usr/local/bin",
    "/usr/bin",
    "/bin",
    "/usr/sbin",
    "/sbin",
];
/// Folders under `%SystemRoot%` appended to the shell's `PATH` when missing (PowerShell and
/// the system tools).
#[cfg(windows)]
const STANDARD_PATH_DIRS: [&str; 3] = [r"System32", "", r"System32\WindowsPowerShell\v1.0"];
/// `write_file` counts the old file's lines up to this size; past it `removed` is `u32::MAX`.
const COUNT_LINES_MAX: u64 = 8 * 1024 * 1024;

/// Variables a shell inherits from the daemon (plus every `LC_*`). Nothing else: the daemon's
/// environment may hold provider keys, tokens or values taken from the vault.
#[cfg(unix)]
const SHELL_ENV_ALLOW: [&str; 10] = [
    "PATH",
    "HOME",
    "USER",
    "LOGNAME",
    "SHELL",
    "TMPDIR",
    "LANG",
    "TZ",
    "TERM",
    "__CF_USER_TEXT_ENCODING",
];
/// Windows: the same rule, names compared without case. PowerShell and most programs need the
/// system folders (`SystemRoot`, `ProgramFiles`...) and the profile folders.
#[cfg(windows)]
const SHELL_ENV_ALLOW: [&str; 30] = [
    "PATH",
    "PATHEXT",
    "SystemRoot",
    "SystemDrive",
    "windir",
    "ComSpec",
    "TEMP",
    "TMP",
    "USERPROFILE",
    "USERNAME",
    "USERDOMAIN",
    "HOMEDRIVE",
    "HOMEPATH",
    "APPDATA",
    "LOCALAPPDATA",
    "ProgramData",
    "ProgramFiles",
    "ProgramFiles(x86)",
    "ProgramW6432",
    "CommonProgramFiles",
    "CommonProgramFiles(x86)",
    "CommonProgramW6432",
    "PUBLIC",
    "ALLUSERSPROFILE",
    "NUMBER_OF_PROCESSORS",
    "PROCESSOR_ARCHITECTURE",
    "OS",
    "LANG",
    "TZ",
    "TERM",
];

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ShellResult {
    pub exit_code: Option<i32>,
    pub output: String,
    pub duration_ms: u64,
    pub timed_out: bool,
    pub cancelled: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FileWrite {
    pub created: bool,
    pub added: u32,
    pub removed: u32,
}

/// Runs `command` in `cwd`. `timeout` is capped at [`SHELL_MAX_TIMEOUT`] (zero means
/// [`SHELL_DEFAULT_TIMEOUT`]). `redactor` masks the output and filters the environment.
pub async fn run_shell(
    command: &str,
    cwd: &Path,
    timeout: Duration,
    cancel: &CancellationToken,
    redactor: &Redactor,
    on_chunk: &mut (dyn FnMut(&[u8]) + Send),
) -> std::io::Result<ShellResult> {
    run_shell_with_env(
        command,
        cwd,
        timeout,
        cancel,
        redactor,
        on_chunk,
        // Collected first: `VarsOs` is not `Send`, and the future of a native turn must be.
        std::env::vars_os().collect::<Vec<_>>(),
    )
    .await
}

async fn run_shell_with_env(
    command: &str,
    cwd: &Path,
    timeout: Duration,
    cancel: &CancellationToken,
    redactor: &Redactor,
    on_chunk: &mut (dyn FnMut(&[u8]) + Send),
    base_env: impl IntoIterator<Item = (OsString, OsString)>,
) -> std::io::Result<ShellResult> {
    let started = Instant::now();
    let (reader, writer) = std::io::pipe()?;
    let writer_err = writer.try_clone()?;
    let mut cmd = shell_command(command);
    cmd.current_dir(cwd)
        .stdin(Stdio::null())
        .stdout(Stdio::from(writer))
        .stderr(Stdio::from(writer_err))
        .env_clear()
        .envs(shell_env(base_env, redactor));
    let (mut child, tree) = spawn_tree(&mut cmd)?;
    // The command keeps copies of the pipe's write end: drop them, or the read never ends.
    drop(cmd);
    let mut guard = TreeGuard(Some(tree));
    let mut rx = OutputPipe::new(reader)?;
    let mut out = Collector::new(redactor, on_chunk);
    let mut buf = vec![0u8; PIPE_CHUNK];
    let sleep = tokio::time::sleep(effective_timeout(timeout));
    tokio::pin!(sleep);
    let (mut timed_out, mut cancelled, mut eof) = (false, false, false);
    let mut status = None;
    while status.is_none() {
        tokio::select! {
            r = rx.read(&mut buf), if !eof => match r {
                Ok(0) | Err(_) => eof = true,
                Ok(n) => out.feed(&buf[..n]),
            },
            s = child.wait() => status = Some(s?),
            _ = &mut sleep => { timed_out = true; break; }
            _ = cancel.cancelled() => { cancelled = true; break; }
        }
    }
    if timed_out || cancelled {
        if let Some(tree) = &guard.0 {
            terminate_tree(tree, &mut child).await;
        }
        status = child.wait().await.ok();
    }
    // Output still in the pipe, and from children that outlive the shell, for a short while.
    let grace = if timed_out || cancelled {
        DRAIN_AFTER_KILL
    } else {
        DRAIN_GRACE
    };
    let drain_until = tokio::time::Instant::now() + grace;
    while !eof {
        match tokio::time::timeout_at(drain_until, rx.read(&mut buf)).await {
            Ok(Ok(0)) | Ok(Err(_)) | Err(_) => eof = true,
            Ok(Ok(n)) => out.feed(&buf[..n]),
        }
    }
    // Whatever the shell left in its group (`cmd &`, `nohup cmd &`) ends with the call.
    if let Some(tree) = &guard.0
        && tree.is_alive()
    {
        terminate_tree(tree, &mut child).await;
    }
    guard.0 = None;
    Ok(ShellResult {
        exit_code: status.and_then(|s| s.code()),
        output: out.finish(),
        duration_ms: u64::try_from(started.elapsed().as_millis()).unwrap_or(u64::MAX),
        timed_out,
        cancelled,
    })
}

/// `/bin/zsh -f -c <command>`.
#[cfg(unix)]
fn shell_command(command: &str) -> tokio::process::Command {
    let mut cmd = tokio::process::Command::new("/bin/zsh");
    cmd.arg("-f").arg("-c").arg(command);
    cmd
}

/// `powershell.exe -NoProfile -NonInteractive -Command <command>`.
#[cfg(windows)]
fn shell_command(command: &str) -> tokio::process::Command {
    tokio::process::Command::from(fondation_platform::shell::script_command(command))
}

/// The read end of the shell's output pipe.
#[cfg(unix)]
struct OutputPipe(tokio::net::unix::pipe::Receiver);

#[cfg(unix)]
impl OutputPipe {
    fn new(reader: std::io::PipeReader) -> std::io::Result<Self> {
        tokio::net::unix::pipe::Receiver::from_owned_fd(OwnedFd::from(reader)).map(Self)
    }

    async fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        self.0.read(buf).await
    }
}

/// The read end of the shell's output pipe. An anonymous pipe has no asynchronous read on
/// Windows: a thread reads it and hands the chunks over. The thread ends when every write end
/// is closed (the tree is gone; dropping the tree kills it), or at its next chunk once this side
/// is dropped.
#[cfg(windows)]
struct OutputPipe {
    rx: tokio::sync::mpsc::Receiver<Vec<u8>>,
    pending: Vec<u8>,
}

#[cfg(windows)]
impl OutputPipe {
    fn new(mut reader: std::io::PipeReader) -> std::io::Result<Self> {
        let (tx, rx) = tokio::sync::mpsc::channel::<Vec<u8>>(8);
        std::thread::Builder::new()
            .name("shell-output".into())
            .spawn(move || {
                let mut buf = vec![0u8; PIPE_CHUNK];
                loop {
                    match reader.read(&mut buf) {
                        Ok(0) | Err(_) => break,
                        Ok(n) => {
                            if tx.blocking_send(buf[..n].to_vec()).is_err() {
                                break;
                            }
                        }
                    }
                }
            })?;
        Ok(Self {
            rx,
            pending: Vec::new(),
        })
    }

    /// Cancel safe: `recv` is, and the rest does not wait.
    async fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        if self.pending.is_empty() {
            match self.rx.recv().await {
                Some(chunk) => self.pending = chunk,
                None => return Ok(0),
            }
        }
        let n = self.pending.len().min(buf.len());
        buf[..n].copy_from_slice(&self.pending[..n]);
        self.pending.drain(..n);
        Ok(n)
    }
}

/// Kills the tree if the future is dropped before the shell is done.
struct TreeGuard(Option<ProcessTree>);

impl Drop for TreeGuard {
    fn drop(&mut self) {
        if let Some(tree) = &self.0 {
            let _ = tree.kill();
        }
    }
}

/// SIGTERM to the group, then SIGKILL after [`KILL_GRACE`] if any member is left (Windows:
/// Ctrl+Break or an immediate termination, then the same wait).
async fn terminate_tree(tree: &ProcessTree, child: &mut tokio::process::Child) {
    let _ = tree.interrupt();
    let deadline = Instant::now() + KILL_GRACE;
    loop {
        // Reap the shell so it does not count as a member while a zombie.
        let _ = child.try_wait();
        if !tree.is_alive() {
            return;
        }
        if Instant::now() >= deadline {
            let _ = tree.kill();
            return;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
}

/// Masks the stream, forwards it, keeps its tail.
struct Collector<'a> {
    stream: Option<StreamRedactor<'a>>,
    on_chunk: &'a mut (dyn FnMut(&[u8]) + Send),
    tail: Vec<u8>,
    dropped: usize,
}

impl<'a> Collector<'a> {
    fn new(redactor: &'a Redactor, on_chunk: &'a mut (dyn FnMut(&[u8]) + Send)) -> Self {
        Self {
            stream: Some(redactor.stream()),
            on_chunk,
            tail: Vec::new(),
            dropped: 0,
        }
    }

    fn feed(&mut self, bytes: &[u8]) {
        let safe = self
            .stream
            .as_mut()
            .map(|s| s.push(bytes))
            .unwrap_or_default();
        self.keep(&safe);
    }

    fn keep(&mut self, safe: &[u8]) {
        if safe.is_empty() {
            return;
        }
        (self.on_chunk)(safe);
        self.tail.extend_from_slice(safe);
        if self.tail.len() > 2 * SHELL_OUTPUT_TAIL {
            let excess = self.tail.len() - SHELL_OUTPUT_TAIL;
            self.tail.drain(..excess);
            self.dropped += excess;
        }
    }

    fn finish(mut self) -> String {
        let rest = self
            .stream
            .take()
            .map(StreamRedactor::finish)
            .unwrap_or_default();
        self.keep(&rest);
        if self.tail.len() > SHELL_OUTPUT_TAIL {
            let excess = self.tail.len() - SHELL_OUTPUT_TAIL;
            self.tail.drain(..excess);
            self.dropped += excess;
        }
        if self.dropped == 0 {
            return String::from_utf8_lossy(&self.tail).into_owned();
        }
        // Do not start in the middle of a UTF-8 character.
        let start = self
            .tail
            .iter()
            .position(|&b| b & 0b1100_0000 != 0b1000_0000)
            .unwrap_or(self.tail.len());
        format!(
            "[output truncated: {} earlier bytes not shown]\n{}",
            self.dropped + start,
            String::from_utf8_lossy(&self.tail[start..])
        )
    }
}

/// The shell's environment: [`SHELL_ENV_ALLOW`] and `LC_*` only, minus any value that holds a
/// secret. `PATH` keeps the daemon's folders first, then gets the missing
/// [`STANDARD_PATH_DIRS`].
fn shell_env(
    base: impl IntoIterator<Item = (OsString, OsString)>,
    redactor: &Redactor,
) -> Vec<(OsString, OsString)> {
    let mut env: Vec<(OsString, OsString)> = base
        .into_iter()
        .filter(|(name, value)| {
            let allowed = name
                .to_str()
                .is_some_and(|n| env_allowed(n) || n.starts_with("LC_"));
            allowed && !redactor.contains(value.as_encoded_bytes())
        })
        .collect();
    let inherited = env
        .iter()
        .position(|(name, _)| is_path_var(name))
        .map(|i| env.remove(i).1);
    #[cfg(unix)]
    let path = with_standard_dirs(inherited.as_deref());
    #[cfg(windows)]
    let path = {
        let root = env
            .iter()
            .find(|(name, _)| name.eq_ignore_ascii_case("SystemRoot"))
            .map_or_else(|| OsString::from(r"C:\Windows"), |(_, v)| v.clone());
        with_standard_dirs(inherited.as_deref(), Path::new(&root))
    };
    env.insert(0, (OsString::from("PATH"), path));
    env
}

#[cfg(unix)]
fn env_allowed(name: &str) -> bool {
    SHELL_ENV_ALLOW.contains(&name)
}

/// Windows variable names have no case (`Path` is `PATH`).
#[cfg(windows)]
fn env_allowed(name: &str) -> bool {
    SHELL_ENV_ALLOW.iter().any(|a| a.eq_ignore_ascii_case(name))
}

fn is_path_var(name: &OsStr) -> bool {
    if cfg!(windows) {
        name.eq_ignore_ascii_case("PATH")
    } else {
        name == "PATH"
    }
}

/// `path`'s folders in their order, then each missing [`STANDARD_PATH_DIRS`] entry. Empty
/// entries (the current folder) and repeats are dropped.
#[cfg(unix)]
fn with_standard_dirs(path: Option<&OsStr>) -> OsString {
    let mut dirs: Vec<&[u8]> = Vec::new();
    let inherited = path.map(OsStrExt::as_bytes).unwrap_or_default();
    let standard = STANDARD_PATH_DIRS.iter().map(|d| d.as_bytes());
    for dir in inherited.split(|&b| b == b':').chain(standard) {
        if !dir.is_empty() && !dirs.contains(&dir) {
            dirs.push(dir);
        }
    }
    OsString::from_vec(dirs.join(&b':'))
}

/// `path`'s folders in their order, then each missing [`STANDARD_PATH_DIRS`] entry under
/// `system_root`. Empty entries and repeats (compared without case) are dropped.
#[cfg(windows)]
fn with_standard_dirs(path: Option<&OsStr>, system_root: &Path) -> OsString {
    use fondation_platform::path_list;
    let mut dirs: Vec<std::path::PathBuf> = Vec::new();
    let inherited = path.map(path_list::split).unwrap_or_default();
    let standard = STANDARD_PATH_DIRS.iter().map(|d| {
        if d.is_empty() {
            system_root.to_path_buf()
        } else {
            system_root.join(d)
        }
    });
    for dir in inherited.into_iter().chain(standard) {
        let dir_os = dir.as_os_str();
        if !dir_os.is_empty()
            && !dirs
                .iter()
                .any(|d| d.as_os_str().eq_ignore_ascii_case(dir_os))
        {
            dirs.push(dir);
        }
    }
    path_list::join(&dirs)
}

fn effective_timeout(timeout: Duration) -> Duration {
    if timeout.is_zero() {
        SHELL_DEFAULT_TIMEOUT
    } else {
        timeout.min(SHELL_MAX_TIMEOUT)
    }
}

/// Reads a UTF-8 text file of at most [`READ_FILE_MAX`] bytes, opened without following any link.
#[cfg(unix)]
pub fn read_file(path: &Path) -> Result<String, String> {
    let (dir, name) = open_parent(path, false)?;
    let fd = openat(
        &dir,
        &name,
        libc::O_RDONLY | libc::O_NOFOLLOW | libc::O_NONBLOCK,
        0,
    )
    .map_err(|e| open_error(&dir, &name, &e, "the file"))?;
    let mut file = std::fs::File::from(fd);
    let meta = file
        .metadata()
        .map_err(|e| format!("cannot read the file: {}", e.kind()))?;
    if !meta.is_file() {
        return Err("not a regular file".into());
    }
    if meta.len() > READ_FILE_MAX {
        return Err(format!(
            "the file has {} bytes, more than the {} KiB read_file returns",
            meta.len(),
            READ_FILE_MAX / 1024
        ));
    }
    let mut bytes = Vec::with_capacity(meta.len() as usize);
    (&mut file)
        .take(READ_FILE_MAX + 1)
        .read_to_end(&mut bytes)
        .map_err(|e| format!("cannot read the file: {}", e.kind()))?;
    if bytes.len() as u64 > READ_FILE_MAX {
        return Err(format!(
            "the file is larger than {} KiB",
            READ_FILE_MAX / 1024
        ));
    }
    String::from_utf8(bytes).map_err(|_| "the file is not UTF-8 text".to_string())
}

/// Writes `content` to `path` (creating missing parent folders, mode 0700) through a temporary
/// file and a rename, never following a link. An existing file without the owner write bit is
/// refused unless `overwrite_read_only` (pass `true` in Full access only).
#[cfg(unix)]
pub fn write_file(
    path: &Path,
    content: &str,
    overwrite_read_only: bool,
) -> Result<FileWrite, String> {
    let (dir, name) = open_parent(path, true)?;
    let (created, removed, mode) = match openat(
        &dir,
        &name,
        libc::O_RDONLY | libc::O_NOFOLLOW | libc::O_NONBLOCK,
        0,
    ) {
        Ok(fd) => {
            let file = std::fs::File::from(fd);
            let meta = file
                .metadata()
                .map_err(|e| format!("cannot read the old file: {}", e.kind()))?;
            if !meta.is_file() {
                return Err("the path exists and is not a regular file".into());
            }
            let mode = meta.permissions().mode();
            if mode & 0o200 == 0 && !overwrite_read_only {
                return Err("refused: the file is read-only".into());
            }
            let removed = if meta.len() > COUNT_LINES_MAX {
                u32::MAX
            } else {
                count_lines_in(file)?
            };
            // Permission bits only: never carry setuid, setgid or sticky to the new file.
            (false, removed, mode & 0o777)
        }
        Err(e) if e.raw_os_error() == Some(libc::ENOENT) => (true, 0, 0o600),
        Err(e) => return Err(open_error(&dir, &name, &e, "the file")),
    };
    let tmp = CString::new(format!(
        ".fondation-write-{}.tmp",
        uuid::Uuid::new_v4().simple()
    ))
    .map_err(|_| "temporary name".to_string())?;
    let fd = openat(
        &dir,
        &tmp,
        libc::O_WRONLY | libc::O_CREAT | libc::O_EXCL | libc::O_NOFOLLOW,
        0o600,
    )
    .map_err(|e| format!("cannot create a temporary file: {}", e.kind()))?;
    let mut file = std::fs::File::from(fd);
    let written = file
        .write_all(content.as_bytes())
        .and_then(|()| file.set_permissions(std::fs::Permissions::from_mode(mode)))
        .and_then(|()| file.sync_all())
        .and_then(|()| renameat(&dir, &tmp, &name));
    if let Err(e) = written {
        unlinkat(&dir, &tmp);
        return Err(format!("cannot write the file: {}", e.kind()));
    }
    Ok(FileWrite {
        created,
        added: count_lines(content.as_bytes()),
        removed,
    })
}

/// Lines of a text: line feeds, plus one for a last line without one.
fn count_lines(bytes: &[u8]) -> u32 {
    let feeds = bytes.iter().filter(|&&b| b == b'\n').count();
    let partial = usize::from(bytes.last().is_some_and(|&b| b != b'\n'));
    u32::try_from(feeds + partial).unwrap_or(u32::MAX)
}

/// Lines of the old file, read up to [`COUNT_LINES_MAX`] bytes (`u32::MAX` past it: the file
/// grew after its size was checked).
fn count_lines_in(file: std::fs::File) -> Result<u32, String> {
    let mut file = file.take(COUNT_LINES_MAX + 1);
    let mut buf = vec![0u8; 64 * 1024];
    let (mut feeds, mut last, mut total) = (0usize, None, 0u64);
    loop {
        let n = file
            .read(&mut buf)
            .map_err(|e| format!("cannot read the old file: {}", e.kind()))?;
        if n == 0 {
            break;
        }
        total += n as u64;
        if total > COUNT_LINES_MAX {
            return Ok(u32::MAX);
        }
        feeds += buf[..n].iter().filter(|&&b| b == b'\n').count();
        last = Some(buf[n - 1]);
    }
    let partial = usize::from(last.is_some_and(|b| b != b'\n'));
    Ok(u32::try_from(feeds + partial).unwrap_or(u32::MAX))
}

/// Opens the parent folder of `path` by walking from `/` with `O_DIRECTORY | O_NOFOLLOW` on each
/// component (creating missing ones with mode 0700 when `create`). Returns it and the file name.
#[cfg(unix)]
fn open_parent(path: &Path, create: bool) -> Result<(OwnedFd, CString), String> {
    if !path.is_absolute() {
        return Err("the path must be absolute".into());
    }
    let mut names: Vec<&OsStr> = Vec::new();
    for c in path.components() {
        match c {
            Component::RootDir | Component::CurDir => {}
            Component::Normal(n) => names.push(n),
            Component::ParentDir | Component::Prefix(_) => {
                return Err("the path must be resolved (no ..)".into());
            }
        }
    }
    let file = names.pop().ok_or("the path names no file")?;
    let root = CString::new("/").map_err(|_| "root".to_string())?;
    // SAFETY: valid NUL-terminated path; the result is checked.
    let fd = unsafe {
        libc::open(
            root.as_ptr(),
            libc::O_RDONLY | libc::O_DIRECTORY | libc::O_CLOEXEC,
        )
    };
    if fd < 0 {
        return Err("cannot open /".into());
    }
    // SAFETY: `fd` was just opened and is owned here.
    let mut dir = unsafe { OwnedFd::from_raw_fd(fd) };
    for name in names {
        let name = c_name(name)?;
        let flags = libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW;
        dir = match openat(&dir, &name, flags, 0) {
            Ok(next) => next,
            Err(e) if create && e.raw_os_error() == Some(libc::ENOENT) => {
                // SAFETY: valid fd and NUL-terminated name.
                let rc = unsafe { libc::mkdirat(dir.as_raw_fd(), name.as_ptr(), 0o700) };
                if rc != 0 {
                    let e = std::io::Error::last_os_error();
                    if e.raw_os_error() != Some(libc::EEXIST) {
                        return Err(format!("cannot create a folder: {}", e.kind()));
                    }
                }
                openat(&dir, &name, flags, 0)
                    .map_err(|e| open_error(&dir, &name, &e, "a folder of the path"))?
            }
            Err(e) => return Err(open_error(&dir, &name, &e, "a folder of the path")),
        };
    }
    Ok((dir, c_name(file)?))
}

#[cfg(unix)]
fn c_name(name: &OsStr) -> Result<CString, String> {
    CString::new(name.as_bytes()).map_err(|_| "the path contains a NUL byte".to_string())
}

#[cfg(unix)]
fn openat(
    dir: &OwnedFd,
    name: &CString,
    flags: i32,
    mode: libc::c_uint,
) -> std::io::Result<OwnedFd> {
    // SAFETY: valid fd and NUL-terminated name; the result is checked.
    let fd: RawFd = unsafe {
        libc::openat(
            dir.as_raw_fd(),
            name.as_ptr(),
            flags | libc::O_CLOEXEC,
            mode,
        )
    };
    if fd < 0 {
        return Err(std::io::Error::last_os_error());
    }
    // SAFETY: `fd` was just opened and is owned here.
    Ok(unsafe { OwnedFd::from_raw_fd(fd) })
}

#[cfg(unix)]
fn renameat(dir: &OwnedFd, from: &CString, to: &CString) -> std::io::Result<()> {
    // SAFETY: valid fds and NUL-terminated names.
    let rc =
        unsafe { libc::renameat(dir.as_raw_fd(), from.as_ptr(), dir.as_raw_fd(), to.as_ptr()) };
    if rc != 0 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(())
}

#[cfg(unix)]
fn unlinkat(dir: &OwnedFd, name: &CString) {
    // SAFETY: valid fd and NUL-terminated name.
    unsafe { libc::unlinkat(dir.as_raw_fd(), name.as_ptr(), 0) };
}

/// Names a refused link plainly; other errors by kind only.
#[cfg(unix)]
fn open_error(dir: &OwnedFd, name: &CString, e: &std::io::Error, what: &str) -> String {
    if is_link_at(dir, name) {
        return format!(
            "refused: {what} is a symbolic link (pass the resolved path, and no link may be swapped in)"
        );
    }
    format!("cannot open {what}: {}", e.kind())
}

#[cfg(unix)]
fn is_link_at(dir: &OwnedFd, name: &CString) -> bool {
    // SAFETY: zeroed stat is a valid out-buffer; valid fd and NUL-terminated name.
    let mut st: libc::stat = unsafe { std::mem::zeroed() };
    let rc = unsafe {
        libc::fstatat(
            dir.as_raw_fd(),
            name.as_ptr(),
            &mut st,
            libc::AT_SYMLINK_NOFOLLOW,
        )
    };
    rc == 0 && (st.st_mode & libc::S_IFMT) == libc::S_IFLNK
}

/// Reads a UTF-8 text file of at most [`READ_FILE_MAX`] bytes, refusing any link or junction on
/// the way.
#[cfg(windows)]
pub fn read_file(path: &Path) -> Result<String, String> {
    let (dir, name) = win_files::checked_parent(path, false)?;
    let target = dir.join(&name);
    let mut file = win_files::open_no_follow(&target)
        .map_err(|e| win_files::open_error(&target, &e, "the file"))?;
    let meta = file
        .metadata()
        .map_err(|e| format!("cannot read the file: {}", e.kind()))?;
    if win_files::is_reparse(&meta) {
        return Err(win_files::link_refused("the file"));
    }
    if !meta.is_file() {
        return Err("not a regular file".into());
    }
    if meta.len() > READ_FILE_MAX {
        return Err(format!(
            "the file has {} bytes, more than the {} KiB read_file returns",
            meta.len(),
            READ_FILE_MAX / 1024
        ));
    }
    let mut bytes = Vec::with_capacity(meta.len() as usize);
    (&mut file)
        .take(READ_FILE_MAX + 1)
        .read_to_end(&mut bytes)
        .map_err(|e| format!("cannot read the file: {}", e.kind()))?;
    if bytes.len() as u64 > READ_FILE_MAX {
        return Err(format!(
            "the file is larger than {} KiB",
            READ_FILE_MAX / 1024
        ));
    }
    String::from_utf8(bytes).map_err(|_| "the file is not UTF-8 text".to_string())
}

/// Writes `content` to `path` byte for byte (line endings kept), creating missing parent
/// folders, through a temporary file and a rename, refusing any link or junction on the way.
/// An existing read-only file is refused unless `overwrite_read_only` (pass `true` in Full
/// access only); once replaced it is read-only again.
#[cfg(windows)]
pub fn write_file(
    path: &Path,
    content: &str,
    overwrite_read_only: bool,
) -> Result<FileWrite, String> {
    let (dir, name) = win_files::checked_parent(path, true)?;
    let target = dir.join(&name);
    let (created, removed, read_only) = match win_files::open_no_follow(&target) {
        Ok(file) => {
            let meta = file
                .metadata()
                .map_err(|e| format!("cannot read the old file: {}", e.kind()))?;
            if win_files::is_reparse(&meta) {
                return Err(win_files::link_refused("the file"));
            }
            if !meta.is_file() {
                return Err("the path exists and is not a regular file".into());
            }
            let read_only = meta.permissions().readonly();
            if read_only && !overwrite_read_only {
                return Err("refused: the file is read-only".into());
            }
            let removed = if meta.len() > COUNT_LINES_MAX {
                u32::MAX
            } else {
                count_lines_in(file)?
            };
            (false, removed, read_only)
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => (true, 0, false),
        Err(e) => return Err(win_files::open_error(&target, &e, "the file")),
    };
    let tmp = dir.join(format!(
        ".fondation-write-{}.tmp",
        uuid::Uuid::new_v4().simple()
    ));
    let mut file = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&tmp)
        .map_err(|e| format!("cannot create a temporary file: {}", e.kind()))?;
    let written = file
        .write_all(content.as_bytes())
        .and_then(|()| file.sync_all());
    drop(file);
    let replaced = written.and_then(|()| win_files::replace(&tmp, &target, read_only));
    if let Err(e) = replaced {
        let _ = std::fs::remove_file(&tmp);
        return Err(format!("cannot write the file: {}", e.kind()));
    }
    if read_only {
        win_files::set_read_only(&target, true).map_err(|e| {
            format!(
                "the file was written but is no longer read-only: {}",
                e.kind()
            )
        })?;
    }
    Ok(FileWrite {
        created,
        added: count_lines(content.as_bytes()),
        removed,
    })
}

/// Windows half of `read_file` and `write_file`: no `openat`, so each component is checked
/// before use and the file itself on its handle.
#[cfg(windows)]
mod win_files {
    use std::ffi::OsString;
    use std::os::windows::fs::{MetadataExt, OpenOptionsExt};
    use std::path::{Component, Path, PathBuf};

    const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x0400;
    const FILE_FLAG_OPEN_REPARSE_POINT: u32 = 0x0020_0000;
    const FILE_FLAG_BACKUP_SEMANTICS: u32 = 0x0200_0000;

    pub(super) fn is_reparse(meta: &std::fs::Metadata) -> bool {
        meta.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT != 0
    }

    pub(super) fn link_refused(what: &str) -> String {
        format!(
            "refused: {what} is a symbolic link (pass the resolved path, and no link may be swapped in)"
        )
    }

    /// Names a refused link or junction plainly; other errors by kind only.
    pub(super) fn open_error(path: &Path, e: &std::io::Error, what: &str) -> String {
        if std::fs::symlink_metadata(path).is_ok_and(|m| is_reparse(&m)) {
            return link_refused(what);
        }
        format!("cannot open {what}: {}", e.kind())
    }

    /// Opens `path` for reading without following a final link or junction (a folder opens
    /// too, so the caller can tell it apart from a file).
    pub(super) fn open_no_follow(path: &Path) -> std::io::Result<std::fs::File> {
        std::fs::OpenOptions::new()
            .read(true)
            .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS)
            .open(path)
    }

    /// The parent folder of `path` and its file name. Every folder from the drive root down is
    /// checked: a link or junction is refused, a missing folder is created when `create`.
    pub(super) fn checked_parent(path: &Path, create: bool) -> Result<(PathBuf, OsString), String> {
        if !path.is_absolute() {
            return Err("the path must be absolute".into());
        }
        let mut dir = PathBuf::new();
        let mut names: Vec<&std::ffi::OsStr> = Vec::new();
        for c in path.components() {
            match c {
                Component::Prefix(p) => dir.push(p.as_os_str()),
                Component::RootDir => dir.push(c.as_os_str()),
                Component::CurDir => {}
                Component::Normal(n) => names.push(n),
                Component::ParentDir => {
                    return Err("the path must be resolved (no ..)".into());
                }
            }
        }
        let file = names.pop().ok_or("the path names no file")?;
        for name in names {
            dir.push(name);
            let what = "a folder of the path";
            let meta = match std::fs::symlink_metadata(&dir) {
                Err(e) if create && e.kind() == std::io::ErrorKind::NotFound => {
                    if let Err(e) = std::fs::create_dir(&dir)
                        && e.kind() != std::io::ErrorKind::AlreadyExists
                    {
                        return Err(format!("cannot create a folder: {}", e.kind()));
                    }
                    std::fs::symlink_metadata(&dir)
                }
                other => other,
            }
            .map_err(|e| format!("cannot open {what}: {}", e.kind()))?;
            if is_reparse(&meta) {
                return Err(link_refused(what));
            }
            if !meta.is_dir() {
                return Err(format!(
                    "cannot open {what}: {}",
                    std::io::ErrorKind::NotADirectory
                ));
            }
        }
        Ok((dir, file.to_os_string()))
    }

    pub(super) fn set_read_only(path: &Path, read_only: bool) -> std::io::Result<()> {
        let mut perms = std::fs::metadata(path)?.permissions();
        perms.set_readonly(read_only);
        std::fs::set_permissions(path, perms)
    }

    /// Renames `tmp` over `target`. A read-only target cannot be replaced: its attribute is
    /// cleared first, and put back if the rename fails.
    pub(super) fn replace(tmp: &Path, target: &Path, read_only: bool) -> std::io::Result<()> {
        if read_only {
            set_read_only(target, false)?;
        }
        let renamed = std::fs::rename(tmp, target);
        if renamed.is_err() && read_only {
            let _ = set_read_only(target, true);
        }
        renamed
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use crate::engine_native::redact::REDACTED;
    use std::fs;
    use std::os::unix::fs::{PermissionsExt, symlink};
    use std::path::PathBuf;
    use std::sync::{Arc, Mutex};

    const KEY: &str = "sk-ant-api03-Zx9Qw7Lm2Pa5Tr8-0123456789abcdef";

    /// A temp dir by its resolved path (`write_file` and `read_file` refuse any link).
    fn canon_dir() -> (tempfile::TempDir, PathBuf) {
        let dir = tempfile::tempdir().unwrap();
        let real = fs::canonicalize(dir.path()).unwrap();
        (dir, real)
    }

    /// A minimal environment for test shells: no user `~/.zshenv` (HOME is a temp dir).
    fn test_env(home: &Path, extra: &[(&str, &str)]) -> Vec<(OsString, OsString)> {
        let mut env = vec![
            (
                OsString::from("PATH"),
                OsString::from("/usr/bin:/bin:/usr/sbin:/sbin"),
            ),
            (OsString::from("HOME"), home.as_os_str().to_owned()),
        ];
        env.extend(
            extra
                .iter()
                .map(|(k, v)| (OsString::from(k), OsString::from(v))),
        );
        env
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
            test_env(cwd, &[]),
        )
        .await
        .unwrap()
    }

    #[tokio::test]
    async fn shell_runs_in_cwd_and_reports_exit() {
        let (_d, dir) = canon_dir();
        let r = sh("pwd; exit 3", &dir, SHELL_DEFAULT_TIMEOUT).await;
        assert_eq!(r.exit_code, Some(3));
        assert!(r.output.contains(dir.to_str().unwrap()), "{}", r.output);
        assert!(!r.timed_out && !r.cancelled);
    }

    #[tokio::test]
    async fn shell_merges_stdout_and_stderr_in_order() {
        let (_d, dir) = canon_dir();
        let r = sh(
            "echo one; echo two >&2; echo three",
            &dir,
            SHELL_DEFAULT_TIMEOUT,
        )
        .await;
        assert_eq!(r.output, "one\ntwo\nthree\n");
        assert_eq!(r.exit_code, Some(0));
    }

    #[tokio::test]
    async fn shell_env_has_no_vendor_keys() {
        let (_d, dir) = canon_dir();
        let env = test_env(
            &dir,
            &[
                ("OPENAI_API_KEY", "sk-env-leak-openai"),
                ("ANTHROPIC_API_KEY", "sk-env-leak-anthropic"),
                ("XAI_API_KEY", "sk-env-leak-xai"),
                ("BOT_ANTHROPIC_API_KEY", "sk-env-leak-bot"),
                ("GITHUB_TOKEN", "ghp-env-leak-vault"),
                ("MY_VAULT_ENTRY", "env-leak-vault-derived"),
                ("LANG", "en_US.UTF-8"),
            ],
        );
        let r = run_shell_with_env(
            "env",
            &dir,
            SHELL_DEFAULT_TIMEOUT,
            &CancellationToken::new(),
            &Redactor::new([KEY]),
            &mut |_| {},
            env,
        )
        .await
        .unwrap();
        assert!(!r.output.contains("env-leak"), "{}", r.output);
        assert!(r.output.contains("LANG=en_US.UTF-8"));
        assert!(r.output.contains("PATH="));
    }

    #[test]
    fn shell_env_keeps_an_allow_list_and_drops_values_holding_the_key() {
        let base = vec![
            (OsString::from("PATH"), OsString::from("/usr/bin:/bin")),
            (OsString::from("LC_ALL"), OsString::from(format!("x{KEY}"))),
            (OsString::from("LC_CTYPE"), OsString::from("UTF-8")),
            (OsString::from("OPENAI_API_KEY"), OsString::from("sk-x")),
            (OsString::from("CLAUDECODE"), OsString::from("1")),
        ];
        let env = shell_env(base, &Redactor::new([KEY]));
        let names: Vec<&str> = env.iter().map(|(k, _)| k.to_str().unwrap()).collect();
        assert_eq!(names, ["PATH", "LC_CTYPE"]);
        // No PATH at all: the standard folders.
        let env = shell_env(Vec::new(), &Redactor::default());
        assert_eq!(env[0].0, "PATH");
        assert_eq!(env[0].1, STANDARD_PATH_DIRS.join(":").as_str());
    }

    #[test]
    fn shell_path_keeps_its_order_and_gains_the_missing_standard_dirs() {
        let path = |p: &str| {
            with_standard_dirs(Some(OsStr::new(p)))
                .into_string()
                .unwrap()
        };
        // launchd's bare PATH.
        assert_eq!(
            path("/usr/bin:/bin:/usr/sbin:/sbin"),
            "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin"
        );
        // The user's own folders stay first; repeats and empty entries go.
        assert_eq!(
            path("/Users/q/.cargo/bin:/opt/homebrew/bin::/usr/bin:/Users/q/.cargo/bin"),
            "/Users/q/.cargo/bin:/opt/homebrew/bin:/usr/bin:/opt/homebrew/sbin:/usr/local/bin:\
             /bin:/usr/sbin:/sbin"
        );
        assert_eq!(
            with_standard_dirs(None),
            STANDARD_PATH_DIRS.join(":").as_str()
        );
        // A shell started under a bare PATH sees Homebrew's folder.
        let env = shell_env(
            [(OsString::from("PATH"), OsString::from("/usr/bin:/bin"))],
            &Redactor::default(),
        );
        assert!(env[0].1.to_str().unwrap().contains("/opt/homebrew/bin"));
    }

    #[tokio::test]
    async fn shell_output_and_chunks_are_redacted() {
        let (_d, dir) = canon_dir();
        let (a, b) = KEY.split_at(10);
        let chunks = Arc::new(Mutex::new(Vec::<u8>::new()));
        let sink = chunks.clone();
        let mut on_chunk = move |c: &[u8]| sink.lock().unwrap().extend_from_slice(c);
        // Split across two writes, on two lines, base64 and folded.
        let command = format!(
            "printf '{a}'; sleep 0.2; printf '{b}\\n'; printf '{a}\\n{b}\\n'; \
             printf '%s' 'token={KEY}' | base64; printf '{KEY}' | fold -w 7; echo"
        );
        let r = run_shell_with_env(
            &command,
            &dir,
            SHELL_DEFAULT_TIMEOUT,
            &CancellationToken::new(),
            &Redactor::new([KEY]),
            &mut on_chunk,
            test_env(&dir, &[]),
        )
        .await
        .unwrap();
        let streamed = String::from_utf8(chunks.lock().unwrap().clone()).unwrap();
        for text in [&r.output, &streamed] {
            assert!(!text.contains(a) || !text.contains(b), "{text}");
            assert!(!text.contains(&KEY[..16]), "{text}");
            assert_eq!(text.matches(REDACTED).count(), 4, "{text}");
        }
        assert_eq!(r.output, streamed);
    }

    #[tokio::test]
    async fn shell_timeout_kills() {
        let (_d, dir) = canon_dir();
        let r = sh("sleep 30", &dir, Duration::from_millis(300)).await;
        assert!(r.timed_out, "{r:?}");
        assert!(r.duration_ms < 3_000, "{r:?}");
        assert!(!r.cancelled);
    }

    #[test]
    fn timeout_is_capped_at_the_maximum() {
        assert_eq!(
            effective_timeout(Duration::from_secs(3600)),
            SHELL_MAX_TIMEOUT
        );
        assert_eq!(
            effective_timeout(Duration::from_secs(5)),
            Duration::from_secs(5)
        );
        assert_eq!(effective_timeout(Duration::ZERO), SHELL_DEFAULT_TIMEOUT);
    }

    fn alive(pid: i32) -> bool {
        // SAFETY: signal 0 only checks that the process exists.
        unsafe { libc::kill(pid, 0) == 0 }
    }

    #[tokio::test]
    async fn shell_cancel_kills_process_group() {
        let (_d, dir) = canon_dir();
        let tok = CancellationToken::new();
        let cancel = tok.clone();
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(200)).await;
            cancel.cancel();
        });
        let r = run_shell_with_env(
            "sleep 60 & echo $! > child.pid; wait",
            &dir,
            SHELL_DEFAULT_TIMEOUT,
            &tok,
            &Redactor::default(),
            &mut |_| {},
            test_env(&dir, &[]),
        )
        .await
        .unwrap();
        assert!(r.cancelled, "{r:?}");
        assert!(r.duration_ms < 2_000, "{r:?}");
        let pid: i32 = fs::read_to_string(dir.join("child.pid"))
            .unwrap()
            .trim()
            .parse()
            .unwrap();
        // The orphaned child is reaped by launchd shortly after it dies.
        let mut gone = false;
        for _ in 0..50 {
            if !alive(pid) {
                gone = true;
                break;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        assert!(gone, "background child {pid} survived the cancel");
    }

    #[tokio::test]
    async fn shell_output_keeps_tail() {
        let (_d, dir) = canon_dir();
        let r = sh("yes x | head -c 100000", &dir, SHELL_DEFAULT_TIMEOUT).await;
        assert!(
            r.output.len() <= SHELL_OUTPUT_TAIL + 100,
            "{}",
            r.output.len()
        );
        assert!(r.output.len() >= SHELL_OUTPUT_TAIL);
        assert!(r.output.starts_with("[output truncated"));
        assert!(r.output.ends_with("x\n"));
    }

    #[test]
    fn read_file_limits() {
        let (_d, dir) = canon_dir();
        fs::write(dir.join("big.txt"), "a".repeat(READ_FILE_MAX as usize + 1)).unwrap();
        fs::write(dir.join("max.txt"), "a".repeat(READ_FILE_MAX as usize)).unwrap();
        fs::write(dir.join("bin"), [0xff, 0xfe, 0x00, 0x80]).unwrap();
        fs::write(dir.join("ok.md"), "hello\n").unwrap();
        assert!(read_file(&dir.join("big.txt")).is_err());
        assert_eq!(
            read_file(&dir.join("max.txt")).unwrap().len(),
            READ_FILE_MAX as usize
        );
        assert!(read_file(&dir.join("bin")).unwrap_err().contains("UTF-8"));
        assert_eq!(read_file(&dir.join("ok.md")).unwrap(), "hello\n");
        assert!(read_file(&dir.join("missing")).is_err());
        assert!(read_file(&dir).is_err());
    }

    #[test]
    fn read_file_never_follows_a_link() {
        let (_d, dir) = canon_dir();
        fs::create_dir_all(dir.join("real")).unwrap();
        fs::write(dir.join("real/f.txt"), "secret").unwrap();
        symlink(dir.join("real"), dir.join("linkdir")).unwrap();
        symlink(dir.join("real/f.txt"), dir.join("link.txt")).unwrap();
        for p in [dir.join("linkdir/f.txt"), dir.join("link.txt")] {
            let e = read_file(&p).unwrap_err();
            assert!(e.contains("symbolic link"), "{e}");
        }
        assert!(read_file(&dir.join("real/../real/f.txt")).is_err());
        assert!(read_file(Path::new("real/f.txt")).is_err());
    }

    #[test]
    fn read_file_of_a_fifo_does_not_block() {
        let (_d, dir) = canon_dir();
        let fifo = dir.join("pipe");
        let c = std::ffi::CString::new(fifo.to_str().unwrap()).unwrap();
        // SAFETY: valid NUL-terminated path.
        assert_eq!(unsafe { libc::mkfifo(c.as_ptr(), 0o600) }, 0);
        assert!(read_file(&fifo).unwrap_err().contains("regular file"));
    }

    #[test]
    fn read_file_result_is_redacted_as_a_tool_result() {
        let (_d, dir) = canon_dir();
        fs::write(dir.join(".env"), format!("ANTHROPIC_API_KEY={KEY}\n")).unwrap();
        let text = read_file(&dir.join(".env")).unwrap();
        let shown = Redactor::new([KEY]).redact(&text).into_owned();
        assert_eq!(shown, "ANTHROPIC_API_KEY=[redacted]\n");
    }

    #[test]
    fn write_file_creates_parents_and_counts() {
        let (_d, dir) = canon_dir();
        let w = write_file(&dir.join("a/b/MEMORY.md"), "l1\nl2\n", false).unwrap();
        assert_eq!((w.created, w.added, w.removed), (true, 2, 0));
        let w = write_file(&dir.join("a/b/MEMORY.md"), "l1\n", false).unwrap();
        assert_eq!((w.created, w.added, w.removed), (false, 1, 2));
        assert_eq!(
            fs::read_to_string(dir.join("a/b/MEMORY.md")).unwrap(),
            "l1\n"
        );
        let w = write_file(&dir.join("a/b/MEMORY.md"), "no newline", false).unwrap();
        assert_eq!((w.added, w.removed), (1, 1));
        // No temporary file is left behind.
        let names: Vec<_> = fs::read_dir(dir.join("a/b")).unwrap().collect();
        assert_eq!(names.len(), 1);
    }

    #[test]
    fn write_file_modes() {
        let (_d, dir) = canon_dir();
        let mode = |p: &Path| fs::metadata(p).unwrap().permissions().mode() & 0o777;
        write_file(&dir.join("new/x.txt"), "x", false).unwrap();
        assert_eq!(mode(&dir.join("new/x.txt")), 0o600);
        assert_eq!(mode(&dir.join("new")), 0o700);
        fs::write(dir.join("shared.txt"), "old").unwrap();
        fs::set_permissions(dir.join("shared.txt"), fs::Permissions::from_mode(0o644)).unwrap();
        write_file(&dir.join("shared.txt"), "new", false).unwrap();
        assert_eq!(mode(&dir.join("shared.txt")), 0o644);
    }

    #[test]
    fn write_file_refuses_every_link() {
        let (_d, dir) = canon_dir();
        let outside = dir.join("outside");
        fs::create_dir_all(&outside).unwrap();
        fs::create_dir_all(dir.join("bot")).unwrap();
        fs::write(outside.join("target.txt"), "keep").unwrap();
        symlink(outside.join("target.txt"), dir.join("bot/MEMORY.md")).unwrap();
        symlink(outside.join("new.txt"), dir.join("bot/dangling")).unwrap();
        symlink(&outside, dir.join("bot/out")).unwrap();
        for rel in [
            "bot/MEMORY.md",
            "bot/dangling",
            "bot/out/x.txt",
            "bot/out/sub/x.txt",
        ] {
            let e = write_file(&dir.join(rel), "pwned", false).unwrap_err();
            assert!(e.contains("symbolic link"), "{rel}: {e}");
        }
        assert_eq!(
            fs::read_to_string(outside.join("target.txt")).unwrap(),
            "keep"
        );
        assert!(!outside.join("new.txt").exists());
        assert!(!outside.join("x.txt").exists() && !outside.join("sub").exists());
        // `..` and relative paths: the caller must pass the resolved path.
        assert!(write_file(&dir.join("bot/../bot/a.txt"), "x", false).is_err());
        assert!(write_file(Path::new("bot/a.txt"), "x", false).is_err());
        assert!(write_file(&dir.join("bot"), "x", false).is_err());
    }

    #[test]
    fn write_file_refuses_an_unresolved_temp_path() {
        // macOS temp dirs sit behind `/var` or `/tmp`, both links to `/private/...`.
        let d = tempfile::tempdir().unwrap();
        if fs::canonicalize(d.path()).unwrap() == d.path() {
            return;
        }
        let e = write_file(&d.path().join("x.txt"), "x", false).unwrap_err();
        assert!(e.contains("symbolic link"), "{e}");
    }
    #[tokio::test]
    async fn shell_tail_starts_on_a_utf8_boundary() {
        let (_d, dir) = canon_dir();
        // One ASCII byte then 20000 three-byte characters (60001 bytes). The tail starts 27233
        // bytes in, on the second byte of a `€`: two bytes are skipped.
        let r = sh(
            "printf a; for i in {1..20000}; do printf '\\342\\202\\254'; done",
            &dir,
            SHELL_DEFAULT_TIMEOUT,
        )
        .await;
        let (header, body) = r.output.split_once('\n').unwrap();
        assert!(header.starts_with("[output truncated"), "{header}");
        assert!(!body.contains('\u{FFFD}'));
        assert!(body.chars().all(|c| c == '\u{20ac}'), "{}", &body[..12]);
        assert_eq!(body.len(), SHELL_OUTPUT_TAIL - 2);
        assert_eq!(header, "[output truncated: 27235 earlier bytes not shown]");
    }

    #[tokio::test]
    async fn shell_ignoring_sigterm_gets_sigkill() {
        let (_d, dir) = canon_dir();
        let r = run_shell_with_env(
            "trap '' TERM; sleep 30 & echo $! > child.pid; wait; sleep 30",
            &dir,
            Duration::from_millis(200),
            &CancellationToken::new(),
            &Redactor::default(),
            &mut |_| {},
            test_env(&dir, &[]),
        )
        .await
        .unwrap();
        assert!(r.timed_out, "{r:?}");
        // 200 ms, then 1.5 s of grace before SIGKILL, then a short drain.
        assert!(r.duration_ms >= 1_600, "{r:?}");
        assert!(r.duration_ms < 2_500, "{r:?}");
        let pid: i32 = fs::read_to_string(dir.join("child.pid"))
            .unwrap()
            .trim()
            .parse()
            .unwrap();
        assert!(gone_soon(pid), "child {pid} survived SIGKILL");
    }

    fn gone_soon(pid: i32) -> bool {
        for _ in 0..50 {
            if !alive(pid) {
                return true;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        false
    }

    fn pid_in(dir: &Path, name: &str) -> i32 {
        fs::read_to_string(dir.join(name))
            .unwrap()
            .trim()
            .parse()
            .unwrap()
    }

    #[tokio::test]
    async fn background_children_die_when_the_shell_exits() {
        let (_d, dir) = canon_dir();
        let r = run_shell_with_env(
            "sleep 300 & echo $! > a.pid; \
             nohup sleep 300 >/dev/null 2>&1 & echo $! > b.pid; \
             (trap '' TERM; exec sleep 300) >/dev/null 2>&1 & echo $! > c.pid; \
             echo started",
            &dir,
            SHELL_DEFAULT_TIMEOUT,
            &CancellationToken::new(),
            &Redactor::default(),
            &mut |_| {},
            test_env(&dir, &[]),
        )
        .await
        .unwrap();
        assert_eq!(r.exit_code, Some(0), "{r:?}");
        assert!(!r.timed_out && !r.cancelled, "{r:?}");
        assert!(r.output.contains("started"), "{r:?}");
        // The drain, SIGTERM, then 1.5 s of grace for the child that ignores it.
        assert!(r.duration_ms < 3_000, "{r:?}");
        for name in ["a.pid", "b.pid", "c.pid"] {
            let pid = pid_in(&dir, name);
            assert!(gone_soon(pid), "{name}: child {pid} outlived the call");
        }
    }

    #[tokio::test]
    async fn background_child_dies_on_stop() {
        let (_d, dir) = canon_dir();
        let tok = CancellationToken::new();
        let cancel = tok.clone();
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(300)).await;
            cancel.cancel();
        });
        let r = run_shell_with_env(
            "sleep 300 & echo $! > a.pid; sleep 30",
            &dir,
            SHELL_DEFAULT_TIMEOUT,
            &tok,
            &Redactor::default(),
            &mut |_| {},
            test_env(&dir, &[]),
        )
        .await
        .unwrap();
        assert!(r.cancelled, "{r:?}");
        let pid = pid_in(&dir, "a.pid");
        assert!(gone_soon(pid), "child {pid} survived the stop");
    }

    #[tokio::test]
    async fn dropping_the_future_kills_the_group() {
        let (_d, dir) = canon_dir();
        let pid_file = dir.join("child.pid");
        let r = Redactor::default();
        let tok = CancellationToken::new();
        let mut sink = |_: &[u8]| {};
        let fut = run_shell_with_env(
            "sleep 60 & echo $! > child.pid; wait",
            &dir,
            SHELL_DEFAULT_TIMEOUT,
            &tok,
            &r,
            &mut sink,
            test_env(&dir, &[]),
        );
        // The future is dropped when the time-out fires.
        let res = tokio::time::timeout(Duration::from_millis(500), fut).await;
        assert!(res.is_err());
        let pid: i32 = fs::read_to_string(&pid_file)
            .unwrap()
            .trim()
            .parse()
            .unwrap();
        assert!(gone_soon(pid), "child {pid} survived the drop");
    }

    #[tokio::test]
    async fn shell_reads_no_startup_file() {
        let (_d, dir) = canon_dir();
        fs::write(
            dir.join(".zshenv"),
            format!("export LEAKED_FROM_ZSHENV={KEY}\n"),
        )
        .unwrap();
        fs::write(dir.join(".zshrc"), "export LEAKED_FROM_ZSHRC=1\n").unwrap();
        let r = sh("env", &dir, SHELL_DEFAULT_TIMEOUT).await;
        assert!(!r.output.contains("LEAKED_FROM"), "{}", r.output);
    }

    #[test]
    fn write_file_clears_special_bits_and_guards_read_only_files() {
        let (_d, dir) = canon_dir();
        let mode = |p: &Path| fs::metadata(p).unwrap().permissions().mode() & 0o7777;
        let special = dir.join("special.sh");
        fs::write(&special, "old").unwrap();
        fs::set_permissions(&special, fs::Permissions::from_mode(0o6755)).unwrap();
        write_file(&special, "new", false).unwrap();
        assert_eq!(mode(&special), 0o755);
        let ro = dir.join("ro.txt");
        fs::write(&ro, "keep").unwrap();
        fs::set_permissions(&ro, fs::Permissions::from_mode(0o444)).unwrap();
        let e = write_file(&ro, "x", false).unwrap_err();
        assert!(e.contains("read-only"), "{e}");
        assert_eq!(fs::read_to_string(&ro).unwrap(), "keep");
        // Full access may replace it; the mode is kept.
        write_file(&ro, "x", true).unwrap();
        assert_eq!(fs::read_to_string(&ro).unwrap(), "x");
        assert_eq!(mode(&ro), 0o444);
    }

    #[test]
    fn write_file_refuses_a_fifo_without_blocking() {
        let (_d, dir) = canon_dir();
        let fifo = dir.join("pipe");
        let c = std::ffi::CString::new(fifo.to_str().unwrap()).unwrap();
        // SAFETY: valid NUL-terminated path.
        assert_eq!(unsafe { libc::mkfifo(c.as_ptr(), 0o600) }, 0);
        assert!(
            write_file(&fifo, "x", false)
                .unwrap_err()
                .contains("regular file")
        );
    }

    #[test]
    fn write_file_caps_the_old_line_count() {
        let (_d, dir) = canon_dir();
        let big = dir.join("big.log");
        let f = fs::File::create(&big).unwrap();
        // Sparse: no 9 MiB actually written.
        f.set_len(COUNT_LINES_MAX + 1).unwrap();
        drop(f);
        let w = write_file(&big, "short\n", false).unwrap();
        assert_eq!((w.created, w.added, w.removed), (false, 1, u32::MAX));
    }
}

#[cfg(all(test, windows))]
mod windows_tests {
    use super::*;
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

    #[tokio::test]
    async fn shell_tool_timeout_kills_tree() {
        let (_d, dir) = temp_dir();
        let script = "$p = Start-Process -FilePath powershell.exe \
            -ArgumentList '-NoProfile','-Command','Start-Sleep 120' -PassThru -WindowStyle Hidden; \
            Set-Content -Path child.pid -Value $p.Id; Start-Sleep 120";
        let started = Instant::now();
        let r = sh(script, &dir, Duration::from_secs(8)).await;
        assert!(r.timed_out);
        assert!(
            started.elapsed() < Duration::from_secs(15),
            "{:?}",
            started.elapsed()
        );
        let pid: u32 = fs::read_to_string(dir.join("child.pid"))
            .expect("the child pid was written before the time-out")
            .trim()
            .parse()
            .unwrap();
        let deadline = Instant::now() + Duration::from_secs(5);
        while pid_alive(pid) && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(100));
        }
        assert!(!pid_alive(pid), "grandchild {pid} outlived the call");
    }
}
