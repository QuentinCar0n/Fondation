use std::collections::{HashMap, VecDeque};
use std::io::{Read, Write};
use std::sync::Arc;

use fondation_protocol::{DirtyRow, TerminalSnapshot};
use parking_lot::Mutex;
use portable_pty::{Child, CommandBuilder, MasterPty, PtySize, native_pty_system};
use std::sync::atomic::{AtomicBool, AtomicU8, Ordering};
use thiserror::Error;
use tokio::sync::broadcast;
use vte::{Params, Parser, Perform};

const MAX_SCROLLBACK: usize = 2000;

/// Largest terminal the daemon serves. The grid holds `rows x cols` cells, so a client size
/// of 65535 x 65535 would ask for about 17 GB; every size is clamped to these bounds.
pub const MAX_COLS: u16 = 1000;
pub const MAX_ROWS: u16 = 500;

/// `cols` and `rows` within `1..=MAX_COLS` and `1..=MAX_ROWS`.
pub fn clamp_size(cols: u16, rows: u16) -> (u16, u16) {
    (cols.clamp(1, MAX_COLS), rows.clamp(1, MAX_ROWS))
}

/// True when a client size needs no clamping above (0 still counts as in bounds: it means 1).
pub fn size_in_bounds(cols: u16, rows: u16) -> bool {
    cols <= MAX_COLS && rows <= MAX_ROWS
}

#[derive(Debug, Error)]
pub enum PtyError {
    #[error("pty spawn error: {0}")]
    Spawn(String),
    #[error("terminal not found: {0}")]
    NotFound(String),
    #[error("io error: {0}")]
    Io(#[from] std::io::Error),
}

#[derive(Debug, Clone)]
pub struct TerminalUpdate {
    pub terminal_id: String,
    pub cols: u16,
    pub rows: u16,
    pub cursor_row: u16,
    pub cursor_col: u16,
    pub dirty_rows: Vec<DirtyRow>,
}

struct ScreenGrid {
    cols: usize,
    rows: usize,
    cur_row: usize,
    cur_col: usize,
    cells: Vec<Vec<char>>,
    dirty: Vec<bool>,
    scrollback: VecDeque<String>,
    /// Replies owed to the application (answers to `CSI 6n`); the reader thread sends them.
    replies: Vec<u8>,
}

impl ScreenGrid {
    fn new(cols: u16, rows: u16) -> Self {
        let (cols, rows) = clamp_size(cols, rows);
        let (c, r) = (cols as usize, rows as usize);
        Self {
            cols: c,
            rows: r,
            cur_row: 0,
            cur_col: 0,
            cells: vec![vec![' '; c]; r],
            dirty: vec![true; r],
            scrollback: VecDeque::new(),
            replies: Vec::new(),
        }
    }

    fn resize(&mut self, cols: u16, rows: u16) {
        let (cols, rows) = clamp_size(cols, rows);
        let (c, r) = (cols as usize, rows as usize);
        self.cols = c;
        self.rows = r;
        self.cells.resize(r, vec![' '; c]);
        for row in &mut self.cells {
            row.resize(c, ' ');
        }
        self.dirty = vec![true; r];
        self.cur_row = self.cur_row.min(r - 1);
        self.cur_col = self.cur_col.min(c - 1);
    }

    fn clear(&mut self) {
        for row in &mut self.cells {
            row.fill(' ');
        }
        self.dirty.fill(true);
        self.cur_row = 0;
        self.cur_col = 0;
    }

    fn scroll_up(&mut self) {
        if self.rows > 1 {
            let evicted: String = self.cells[0]
                .iter()
                .collect::<String>()
                .trim_end()
                .to_string();
            if self.scrollback.len() >= MAX_SCROLLBACK {
                self.scrollback.pop_front();
            }
            self.scrollback.push_back(evicted);
            self.cells.rotate_left(1);
            if let Some(last) = self.cells.last_mut() {
                last.fill(' ');
            }
            self.dirty.fill(true);
        }
    }

    fn snapshot(&self, terminal_id: &str) -> TerminalSnapshot {
        let lines = self
            .cells
            .iter()
            .map(|r| r.iter().collect::<String>().trim_end().to_string())
            .collect();
        TerminalSnapshot {
            terminal_id: terminal_id.to_string(),
            cols: self.cols as u16,
            rows: self.rows as u16,
            cursor_row: self.cur_row as u16,
            cursor_col: self.cur_col as u16,
            lines,
        }
    }

    fn take_dirty_rows(&mut self) -> Vec<DirtyRow> {
        let mut out = Vec::new();
        for (idx, is_dirty) in self.dirty.iter_mut().enumerate() {
            if *is_dirty {
                *is_dirty = false;
                let text: String = self.cells[idx]
                    .iter()
                    .collect::<String>()
                    .trim_end()
                    .to_string();
                out.push(DirtyRow {
                    row: idx as u16,
                    text,
                });
            }
        }
        out
    }
}

impl Perform for ScreenGrid {
    fn print(&mut self, c: char) {
        if self.cur_col >= self.cols {
            self.cur_col = 0;
            if self.cur_row + 1 >= self.rows {
                self.scroll_up();
            } else {
                self.cur_row += 1;
            }
        }
        self.cells[self.cur_row][self.cur_col] = c;
        self.dirty[self.cur_row] = true;
        self.cur_col += 1;
    }

    fn execute(&mut self, byte: u8) {
        match byte {
            b'\r' => self.cur_col = 0,
            b'\n' => {
                if self.cur_row + 1 >= self.rows {
                    self.scroll_up();
                } else {
                    self.cur_row += 1;
                }
            }
            b'\t' => {
                let next_tab = ((self.cur_col / 8) + 1) * 8;
                self.cur_col = next_tab.min(self.cols - 1);
            }
            0x08 => {
                self.cur_col = self.cur_col.saturating_sub(1);
            }
            _ => {}
        }
    }

    fn csi_dispatch(
        &mut self,
        params: &Params,
        _intermediates: &[u8],
        _ignore: bool,
        action: char,
    ) {
        let first_param = |default: usize| -> usize {
            params
                .iter()
                .next()
                .and_then(|p| p.first().copied())
                .map(|v| if v == 0 { default } else { v as usize })
                .unwrap_or(default)
        };
        match action {
            'H' | 'f' => {
                let mut iter = params.iter();
                let r = iter
                    .next()
                    .and_then(|p| p.first().copied())
                    .unwrap_or(1)
                    .saturating_sub(1) as usize;
                let c = iter
                    .next()
                    .and_then(|p| p.first().copied())
                    .unwrap_or(1)
                    .saturating_sub(1) as usize;
                self.cur_row = r.min(self.rows - 1);
                self.cur_col = c.min(self.cols - 1);
            }
            'A' => self.cur_row = self.cur_row.saturating_sub(first_param(1)),
            'B' => self.cur_row = (self.cur_row + first_param(1)).min(self.rows - 1),
            'C' => self.cur_col = (self.cur_col + first_param(1)).min(self.cols - 1),
            'D' => self.cur_col = self.cur_col.saturating_sub(first_param(1)),
            'J' => {
                let mode = params
                    .iter()
                    .next()
                    .and_then(|p| p.first().copied())
                    .unwrap_or(0);
                if mode == 2 || mode == 3 {
                    self.clear();
                } else {
                    for c in self.cur_col..self.cols {
                        self.cells[self.cur_row][c] = ' ';
                    }
                    self.dirty[self.cur_row] = true;
                    for r in (self.cur_row + 1)..self.rows {
                        self.cells[r].fill(' ');
                        self.dirty[r] = true;
                    }
                }
            }
            'n' if _intermediates.is_empty()
                && params.iter().next().and_then(|p| p.first().copied()) == Some(6) =>
            {
                // Device status report: the cursor position, 1-based.
                self.replies.extend_from_slice(
                    format!(
                        "\x1b[{};{}R",
                        self.cur_row + 1,
                        self.cur_col.min(self.cols - 1) + 1
                    )
                    .as_bytes(),
                );
            }
            'K' => {
                for c in self.cur_col..self.cols {
                    self.cells[self.cur_row][c] = ' ';
                }
                self.dirty[self.cur_row] = true;
            }
            _ => {}
        }
    }
}

struct PtySession {
    writer: Arc<Mutex<Box<dyn Write + Send>>>,
    master: Mutex<Box<dyn MasterPty + Send>>,
    grid: Arc<Mutex<ScreenGrid>>,
    child: Mutex<Box<dyn Child + Send + Sync>>,
    /// Reader state: STARTING until the shell prints, RUNNING after, ERROR on a read failure.
    phase: Arc<AtomicU8>,
    /// Set (under the `child` lock) once teardown starts. From then on only the teardown
    /// reaps the child, so the shell's pid stays reserved until its group has been signalled.
    closing: AtomicBool,
    /// Job Object holding the shell and everything it starts, detached processes included.
    /// Dropping it (with the session) kills whatever is still in it.
    #[cfg(windows)]
    tree: fondation_platform::process::ProcessTree,
}

const PHASE_STARTING: u8 = 0;
const PHASE_RUNNING: u8 = 1;
const PHASE_ERROR: u8 = 2;

/// Lifecycle of one terminal `TerminalSessionState.status` (`terminalMenu.ts`):
/// `starting` (spawned, no output yet), `running`, `exited` (the shell ended), `error` (the PTY failed).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TerminalStatus {
    pub terminal_id: String,
    pub status: &'static str,
    /// A foreground job other than the shell owns the PTY.
    pub has_running_subprocess: bool,
    pub exit_code: Option<u32>,
}

fn status_of(terminal_id: &str, s: &PtySession) -> TerminalStatus {
    let mut child = s.child.lock();
    if s.closing.load(Ordering::SeqCst) {
        return TerminalStatus {
            terminal_id: terminal_id.to_string(),
            status: "exited",
            has_running_subprocess: false,
            exit_code: None,
        };
    }
    let exited = child.try_wait().ok().flatten();
    if let Some(code) = exited {
        return TerminalStatus {
            terminal_id: terminal_id.to_string(),
            status: "exited",
            has_running_subprocess: false,
            exit_code: Some(code.exit_code()),
        };
    }
    let status = match s.phase.load(Ordering::Relaxed) {
        PHASE_STARTING => "starting",
        PHASE_ERROR => "error",
        _ => "running",
    };
    let busy = foreground_busy(s, &**child);
    TerminalStatus {
        terminal_id: terminal_id.to_string(),
        status,
        has_running_subprocess: status == "running" && busy,
        exit_code: None,
    }
}

/// The PTY's foreground process group differs from the shell's while a command runs.
#[cfg(unix)]
fn foreground_busy(s: &PtySession, child: &(dyn Child + Send + Sync)) -> bool {
    let leader = s.master.lock().process_group_leader();
    let shell = child.process_id();
    matches!((leader, shell), (Some(l), Some(p)) if l > 0 && l as u32 != p)
}

/// ConPTY has no foreground process group to ask: only the shell's exit is reported.
#[cfg(not(unix))]
fn foreground_busy(_s: &PtySession, _child: &(dyn Child + Send + Sync)) -> bool {
    false
}

/// How long the processes of a closed terminal get to exit on SIGHUP before SIGKILL.
#[cfg(unix)]
const CLOSE_GRACE: std::time::Duration = std::time::Duration::from_millis(1000);

#[cfg(unix)]
mod sig {
    /// Sends `signal` to every process of the group `pgid`. Groups 0 and 1 are never valid here.
    pub fn group(pgid: libc::pid_t, signal: libc::c_int) {
        if pgid > 1 {
            // SAFETY: kill(2) takes plain integers and touches no memory.
            unsafe { libc::kill(-pgid, signal) };
        }
    }

    /// False once no process is left in the group `pgid`.
    pub fn group_alive(pgid: libc::pid_t) -> bool {
        // SAFETY: as above, signal 0 only probes.
        let rc = unsafe { libc::kill(-pgid, 0) };
        rc == 0 || std::io::Error::last_os_error().raw_os_error() != Some(libc::ESRCH)
    }

    /// True once the child `pid` has exited. It is left unreaped (WNOWAIT), so the pid, and
    /// with it the process group id, cannot be reused before the caller's final `wait`.
    pub fn child_exited(pid: libc::pid_t) -> bool {
        // SAFETY: siginfo_t is plain data, all zeroes is a valid value, and waitid only
        // writes into the struct it is given.
        let mut info: libc::siginfo_t = unsafe { std::mem::zeroed() };
        let rc = unsafe {
            libc::waitid(
                libc::P_PID,
                pid as libc::id_t,
                &mut info,
                libc::WEXITED | libc::WNOHANG | libc::WNOWAIT,
            )
        };
        rc != 0 || info.si_signo == libc::SIGCHLD
    }
}

/// Ends a terminal that left the session map: hangs up the shell's process group and the
/// PTY's foreground job, then kills what is left after `CLOSE_GRACE` and reaps the shell.
///
/// portable-pty starts the shell with `setsid`, so its pid is also its group and session id.
/// An interactive shell puts each job in a group of its own, hence the separate foreground
/// group. The signals are sent before this returns; the grace wait and the reap run on a
/// dedicated thread, so an async caller is never parked. Once every process holding the slave
/// side is gone the reader thread sees EOF/EIO and ends, and the last `Arc` drop closes the
/// master and the writer.
#[cfg(unix)]
fn terminate(session: Arc<PtySession>) {
    let shell = {
        let mut child = session.child.lock();
        if session.closing.swap(true, Ordering::SeqCst) {
            return;
        }
        // A shell that was already reaped has released its pid: it may name another process
        // by now, so nothing is signalled by number.
        match child.try_wait() {
            Ok(None) => child.process_id().map(|p| p as libc::pid_t),
            _ => None,
        }
    };
    let Some(shell) = shell.filter(|&p| p > 1) else {
        return;
    };
    let foreground = session
        .master
        .lock()
        .process_group_leader()
        .filter(|&g| g > 1 && g != shell);
    // SIGCONT too: a stopped job only sees the hangup once it runs again.
    for group in foreground.into_iter().chain([shell]) {
        sig::group(group, libc::SIGHUP);
        sig::group(group, libc::SIGCONT);
    }
    let on_thread = session.clone();
    let spawned = std::thread::Builder::new()
        .name("pty-close".into())
        .spawn(move || reap(on_thread, shell, foreground, CLOSE_GRACE));
    if spawned.is_err() {
        // No thread to wait on: skip the grace period instead of leaking the processes.
        reap(session, shell, foreground, std::time::Duration::ZERO);
    }
}

#[cfg(unix)]
fn reap(
    session: Arc<PtySession>,
    shell: libc::pid_t,
    foreground: Option<libc::pid_t>,
    grace: std::time::Duration,
) {
    let deadline = std::time::Instant::now() + grace;
    let mut foreground_alive = foreground.is_some_and(sig::group_alive);
    while (foreground_alive || !sig::child_exited(shell)) && std::time::Instant::now() < deadline {
        std::thread::sleep(std::time::Duration::from_millis(20));
        foreground_alive = foreground.is_some_and(sig::group_alive);
    }
    if let Some(group) = foreground.filter(|_| foreground_alive) {
        sig::group(group, libc::SIGKILL);
    }
    // The shell is still unreaped (see `closing`), so its group id cannot have been reused.
    sig::group(shell, libc::SIGKILL);
    let _ = session.child.lock().wait();
}

/// Windows: kills the shell's process tree (its Job Object, so detached grandchildren too), falls
/// back to the shell's pid and then the child handle, then reaps the shell on a thread. Dropping
/// the last `Arc` closes the pseudoconsole and the job.
#[cfg(windows)]
fn terminate(session: Arc<PtySession>) {
    let pid = {
        let mut child = session.child.lock();
        if session.closing.swap(true, Ordering::SeqCst) {
            return;
        }
        match child.try_wait() {
            Ok(None) => child.process_id(),
            _ => None,
        }
    };
    // Even when the shell has exited, processes it started may still be in the job.
    let tree_killed = session.tree.kill().is_ok();
    if !tree_killed
        && let Some(pid) = pid
        && fondation_platform::process::signal_pid(pid, false).is_err()
    {
        let _ = session.child.lock().kill();
    }
    let on_thread = session.clone();
    let spawned = std::thread::Builder::new()
        .name("pty-close".into())
        .spawn(move || {
            let _ = on_thread.child.lock().wait();
        });
    if spawned.is_err() {
        let _ = session.child.lock().wait();
    }
}

/// Shell for new terminals on Windows: `FONDATION_PTY_SHELL`, else `pwsh.exe` when it is on
/// the `PATH`, else `powershell.exe`, else `%COMSPEC%`.
#[cfg(windows)]
fn default_shell() -> String {
    if let Some(s) = std::env::var_os("FONDATION_PTY_SHELL").filter(|s| !s.is_empty()) {
        return s.to_string_lossy().into_owned();
    }
    let on_path = |exe: &str| {
        std::env::var_os("PATH").is_some_and(|p| {
            std::env::split_paths(&p).any(|d| !d.as_os_str().is_empty() && d.join(exe).is_file())
        })
    };
    if on_path("pwsh.exe") {
        "pwsh.exe".into()
    } else if on_path("powershell.exe") {
        "powershell.exe".into()
    } else {
        std::env::var("COMSPEC").unwrap_or_else(|_| "cmd.exe".into())
    }
}

/// Shell for new terminals: `SHELL`, else the one of this system (a Linux service has no `SHELL`,
/// and often no zsh).
#[cfg(not(windows))]
fn default_shell() -> String {
    std::env::var("SHELL")
        .unwrap_or_else(|_| fondation_platform::shell::posix_shell().program.into())
}

pub struct PtyManager {
    sessions: Mutex<HashMap<String, Arc<PtySession>>>,
    updates_tx: broadcast::Sender<TerminalUpdate>,
}

impl Default for PtyManager {
    fn default() -> Self {
        let (updates_tx, _) = broadcast::channel(512);
        Self {
            sessions: Mutex::new(HashMap::new()),
            updates_tx,
        }
    }
}

impl PtyManager {
    pub fn subscribe(&self) -> broadcast::Receiver<TerminalUpdate> {
        self.updates_tx.subscribe()
    }

    pub fn list_ids(&self) -> Vec<String> {
        let mut ids: Vec<String> = self.sessions.lock().keys().cloned().collect();
        ids.sort();
        ids
    }

    pub fn count(&self) -> usize {
        self.sessions.lock().len()
    }

    /// Status of every open terminal, sorted by id (`GET /api/terminals/status`).
    pub fn statuses(&self) -> Vec<TerminalStatus> {
        let sessions: Vec<(String, Arc<PtySession>)> = self
            .sessions
            .lock()
            .iter()
            .map(|(k, v)| (k.clone(), v.clone()))
            .collect();
        let mut out: Vec<TerminalStatus> =
            sessions.iter().map(|(id, s)| status_of(id, s)).collect();
        out.sort_by(|a, b| a.terminal_id.cmp(&b.terminal_id));
        out
    }

    pub fn open(
        &self,
        terminal_id: String,
        cwd: &str,
        cols: u16,
        rows: u16,
    ) -> Result<(), PtyError> {
        if self.sessions.lock().contains_key(&terminal_id) {
            return Ok(());
        }
        let (cols, rows) = clamp_size(cols, rows);
        let pty_system = native_pty_system();
        let pair = pty_system
            .openpty(PtySize {
                rows,
                cols,
                pixel_width: 0,
                pixel_height: 0,
            })
            .map_err(|e| PtyError::Spawn(e.to_string()))?;

        let mut cmd = CommandBuilder::new(default_shell());
        if std::path::Path::new(cwd).is_dir() {
            cmd.cwd(cwd);
        }
        cmd.env("TERM", "xterm-256color");

        #[cfg_attr(not(windows), allow(unused_mut))]
        let mut child = pair
            .slave
            .spawn_command(cmd)
            .map_err(|e| PtyError::Spawn(e.to_string()))?;
        drop(pair.slave);
        // Put the shell in a Job Object right away, so whatever it starts (detached processes
        // included) can be killed with it.
        #[cfg(windows)]
        let tree = {
            let adopted = child
                .process_id()
                .ok_or_else(|| std::io::Error::other("shell has no pid"))
                .and_then(fondation_platform::process::ProcessTree::adopt);
            match adopted {
                Ok(tree) => tree,
                Err(e) => {
                    let _ = child.kill();
                    let _ = child.wait();
                    return Err(PtyError::Spawn(format!("process tree: {e}")));
                }
            }
        };

        let mut reader = pair
            .master
            .try_clone_reader()
            .map_err(|e| PtyError::Spawn(e.to_string()))?;
        let writer = pair
            .master
            .take_writer()
            .map_err(|e| PtyError::Spawn(e.to_string()))?;

        let grid = Arc::new(Mutex::new(ScreenGrid::new(cols, rows)));
        let phase = Arc::new(AtomicU8::new(PHASE_STARTING));
        let session = Arc::new(PtySession {
            writer: Arc::new(Mutex::new(writer)),
            master: Mutex::new(pair.master),
            grid: grid.clone(),
            child: Mutex::new(child),
            phase: phase.clone(),
            closing: AtomicBool::new(false),
            #[cfg(windows)]
            tree,
        });
        #[cfg(windows)]
        let session_writer = session.writer.clone();
        // Two racing opens of one id: the loser must not leak its shell.
        let replaced = self.sessions.lock().insert(terminal_id.clone(), session);
        if let Some(old) = replaced {
            terminate(old);
        }

        let tx = self.updates_tx.clone();
        #[cfg(windows)]
        let writer_for_replies = session_writer;
        std::thread::spawn(move || {
            let mut parser = Parser::new();
            let mut buf = [0u8; 4096];
            loop {
                let n = match reader.read(&mut buf) {
                    Ok(0) => break,
                    Ok(n) => n,
                    // EIO is how a PTY reports that the shell closed its side: not a failure.
                    Err(e) if e.raw_os_error() == Some(5) => break,
                    // ERROR_BROKEN_PIPE: the pseudoconsole was closed, the Windows equivalent.
                    #[cfg(windows)]
                    Err(e) if e.raw_os_error() == Some(109) => break,
                    Err(_) => {
                        phase.store(PHASE_ERROR, Ordering::Relaxed);
                        break;
                    }
                };
                let _ = phase.compare_exchange(
                    PHASE_STARTING,
                    PHASE_RUNNING,
                    Ordering::Relaxed,
                    Ordering::Relaxed,
                );
                let (c, r, cr, cc, dirty_rows, replies) = {
                    let mut g = grid.lock();
                    parser.advance(&mut *g, &buf[..n]);
                    let replies = std::mem::take(&mut g.replies);
                    (
                        g.cols as u16,
                        g.rows as u16,
                        g.cur_row as u16,
                        g.cur_col as u16,
                        g.take_dirty_rows(),
                        replies,
                    )
                };
                // ConPTY asks for the cursor position at startup and sends nothing more until
                // it is answered. Unix terminals are left as they were (no replies).
                #[cfg(windows)]
                if !replies.is_empty() {
                    let mut w = writer_for_replies.lock();
                    let _ = w.write_all(&replies).and_then(|_| w.flush());
                }
                #[cfg(not(windows))]
                let _ = replies;
                if !dirty_rows.is_empty() {
                    let _ = tx.send(TerminalUpdate {
                        terminal_id: terminal_id.clone(),
                        cols: c,
                        rows: r,
                        cursor_row: cr,
                        cursor_col: cc,
                        dirty_rows,
                    });
                }
            }
        });

        Ok(())
    }

    pub fn snapshot(&self, terminal_id: &str) -> Result<TerminalSnapshot, PtyError> {
        let s = self
            .sessions
            .lock()
            .get(terminal_id)
            .cloned()
            .ok_or_else(|| PtyError::NotFound(terminal_id.to_string()))?;
        let snap = s.grid.lock().snapshot(terminal_id);
        Ok(snap)
    }

    pub fn clear(&self, terminal_id: &str) -> Result<(), PtyError> {
        let s = self
            .sessions
            .lock()
            .get(terminal_id)
            .cloned()
            .ok_or_else(|| PtyError::NotFound(terminal_id.to_string()))?;
        let (c, r, dirty) = {
            let mut g = s.grid.lock();
            g.clear();
            (g.cols as u16, g.rows as u16, g.take_dirty_rows())
        };
        let _ = self.updates_tx.send(TerminalUpdate {
            terminal_id: terminal_id.to_string(),
            cols: c,
            rows: r,
            cursor_row: 0,
            cursor_col: 0,
            dirty_rows: dirty,
        });
        Ok(())
    }

    pub fn write(&self, terminal_id: &str, data: &[u8]) -> Result<(), PtyError> {
        let s = self
            .sessions
            .lock()
            .get(terminal_id)
            .cloned()
            .ok_or_else(|| PtyError::NotFound(terminal_id.to_string()))?;
        let mut w = s.writer.lock();
        w.write_all(data)?;
        w.flush()?;
        Ok(())
    }

    pub fn resize(&self, terminal_id: &str, cols: u16, rows: u16) -> Result<(), PtyError> {
        let s = self
            .sessions
            .lock()
            .get(terminal_id)
            .cloned()
            .ok_or_else(|| PtyError::NotFound(terminal_id.to_string()))?;
        let (cols, rows) = clamp_size(cols, rows);
        s.master
            .lock()
            .resize(PtySize {
                rows,
                cols,
                pixel_width: 0,
                pixel_height: 0,
            })
            .map_err(|e| PtyError::Spawn(e.to_string()))?;
        s.grid.lock().resize(cols, rows);
        Ok(())
    }

    /// Forgets the terminal and ends its processes (shell and foreground job). Returns at
    /// once: SIGHUP is sent here, the grace wait, SIGKILL and the reap happen on a thread.
    pub fn close(&self, terminal_id: &str) {
        let removed = self.sessions.lock().remove(terminal_id);
        if let Some(session) = removed {
            terminate(session);
        }
    }
}

impl Drop for PtyManager {
    fn drop(&mut self) {
        for (_, session) in self.sessions.get_mut().drain() {
            terminate(session);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(unix)]
    fn wait_for(m: &PtyManager, id: &str, want: &str) -> TerminalStatus {
        for _ in 0..200 {
            let st = m
                .statuses()
                .into_iter()
                .find(|s| s.terminal_id == id)
                .unwrap();
            if st.status == want {
                return st;
            }
            std::thread::sleep(std::time::Duration::from_millis(25));
        }
        panic!("terminal {id} never reached {want}");
    }

    #[cfg(unix)]
    #[test]
    fn statuses_follow_the_shell_lifecycle() {
        let m = PtyManager::default();
        m.open("t_status".into(), ".", 40, 10).unwrap();
        let st = m.statuses();
        assert_eq!(st.len(), 1);
        assert!(st[0].status == "starting" || st[0].status == "running");
        m.write("t_status", b"echo ready\r").unwrap();
        let running = wait_for(&m, "t_status", "running");
        assert_eq!(running.exit_code, None);
        m.write("t_status", b"sleep 2\r").unwrap();
        let mut busy = false;
        for _ in 0..80 {
            if m.statuses()[0].has_running_subprocess {
                busy = true;
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(25));
        }
        assert!(busy, "a foreground job shows as a running task");
        m.write("t_status", b"\x03").unwrap();
        m.write("t_status", b"exit 3\r").unwrap();
        let exited = wait_for(&m, "t_status", "exited");
        assert_eq!(exited.exit_code, Some(3));
        assert!(!exited.has_running_subprocess);
        m.close("t_status");
        assert!(m.statuses().is_empty());
    }

    /// Starts `command` in a fresh terminal and returns (shell pid, foreground job group id).
    #[cfg(unix)]
    fn start_job(m: &PtyManager, id: &str, command: &[u8]) -> (libc::pid_t, libc::pid_t) {
        m.open(id.into(), ".", 40, 10).unwrap();
        m.write(id, b"echo ready\r").unwrap();
        wait_for(m, id, "running");
        m.write(id, command).unwrap();
        let session = m.sessions.lock().get(id).cloned().unwrap();
        let shell = session.child.lock().process_id().unwrap() as libc::pid_t;
        for _ in 0..400 {
            let leader = session.master.lock().process_group_leader();
            if let Some(job) = leader.filter(|&g| g > 1 && g != shell) {
                return (shell, job);
            }
            std::thread::sleep(std::time::Duration::from_millis(25));
        }
        panic!("terminal {id} never ran a foreground job");
    }

    /// True once `kill(pid, 0)` reports ESRCH, polled for `secs` seconds.
    #[cfg(unix)]
    fn gone_within(pid: libc::pid_t, secs: u64) -> bool {
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(secs);
        loop {
            // SAFETY: signal 0 only probes for the process.
            let rc = unsafe { libc::kill(pid, 0) };
            if rc != 0 && std::io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH) {
                return true;
            }
            if std::time::Instant::now() >= deadline {
                return false;
            }
            std::thread::sleep(std::time::Duration::from_millis(25));
        }
    }

    #[cfg(unix)]
    #[test]
    fn close_ends_the_foreground_job_and_reaps_the_shell() {
        let m = PtyManager::default();
        let (shell, job) = start_job(&m, "t_close", b"sleep 300\r");
        m.close("t_close");
        assert!(m.statuses().is_empty());
        assert!(gone_within(job, 5), "the foreground job outlived close()");
        // ESRCH for our own child means it was reaped, not left as a zombie.
        assert!(gone_within(shell, 5), "the shell outlived close()");
    }

    #[cfg(unix)]
    #[test]
    fn close_kills_a_job_that_ignores_sighup() {
        let m = PtyManager::default();
        let (shell, job) = start_job(&m, "t_nohup", b"sh -c \"trap '' HUP; exec sleep 300\"\r");
        // Let `sh` install its trap and exec, so the hangup really is ignored.
        std::thread::sleep(std::time::Duration::from_millis(500));
        m.close("t_nohup");
        assert!(gone_within(job, 8), "a SIGHUP-immune job outlived close()");
        assert!(gone_within(shell, 8), "the shell outlived close()");
    }

    #[cfg(unix)]
    #[test]
    fn dropping_the_manager_ends_its_terminals() {
        let m = PtyManager::default();
        let (shell, job) = start_job(&m, "t_drop", b"sleep 300\r");
        drop(m);
        assert!(
            gone_within(job, 5),
            "the foreground job outlived the manager"
        );
        assert!(gone_within(shell, 5), "the shell outlived the manager");
    }

    #[test]
    fn sizes_are_clamped_to_the_bounds() {
        assert_eq!(clamp_size(0, 0), (1, 1));
        assert_eq!(clamp_size(100, 28), (100, 28));
        assert_eq!(clamp_size(u16::MAX, u16::MAX), (MAX_COLS, MAX_ROWS));
        assert!(size_in_bounds(0, 0));
        assert!(size_in_bounds(MAX_COLS, MAX_ROWS));
        assert!(!size_in_bounds(MAX_COLS + 1, 10));
        assert!(!size_in_bounds(10, MAX_ROWS + 1));
        // The grid never allocates past the bounds, at creation or on resize.
        let mut g = ScreenGrid::new(u16::MAX, u16::MAX);
        assert_eq!((g.cols, g.rows), (MAX_COLS as usize, MAX_ROWS as usize));
        assert_eq!(g.cells.len(), MAX_ROWS as usize);
        g.resize(80, 24);
        assert_eq!((g.cols, g.rows), (80, 24));
        g.resize(u16::MAX, u16::MAX);
        assert_eq!(g.cells.len(), MAX_ROWS as usize);
        assert!(g.cells.iter().all(|r| r.len() == MAX_COLS as usize));
    }

    #[cfg(windows)]
    fn snapshot_has_line(m: &PtyManager, id: &str, want: &str) -> bool {
        for _ in 0..400 {
            if m.snapshot(id).unwrap().lines.iter().any(|l| l == want) {
                return true;
            }
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
        false
    }

    #[cfg(windows)]
    #[test]
    fn pty_echo_roundtrip() {
        let m = PtyManager::default();
        m.open("w_echo".into(), ".", 80, 24).unwrap();
        m.write("w_echo", b"echo hi\r").unwrap();
        assert!(
            snapshot_has_line(&m, "w_echo", "hi"),
            "{:?}",
            m.snapshot("w_echo").unwrap().lines
        );
        m.close("w_echo");
    }

    #[cfg(windows)]
    #[test]
    fn pty_resize_ok() {
        let m = PtyManager::default();
        m.open("w_resize".into(), ".", 80, 24).unwrap();
        m.resize("w_resize", 100, 30).unwrap();
        let snap = m.snapshot("w_resize").unwrap();
        assert_eq!((snap.cols, snap.rows), (100, 30));
        m.close("w_resize");
    }

    #[cfg(windows)]
    #[test]
    fn pty_kill_ends_session() {
        let m = PtyManager::default();
        m.open("w_kill".into(), ".", 80, 24).unwrap();
        m.write("w_kill", b"echo ready\r").unwrap();
        assert!(snapshot_has_line(&m, "w_kill", "ready"));
        let session = m.sessions.lock().get("w_kill").cloned().unwrap();
        let pid = session.child.lock().process_id().unwrap();
        m.close("w_kill");
        assert!(m.statuses().is_empty());
        assert!(
            session.closing.load(Ordering::SeqCst),
            "close marks the session as closing"
        );
        // The shell is really gone, not just forgotten.
        let mut gone = false;
        for _ in 0..200 {
            if session.child.lock().try_wait().ok().flatten().is_some() {
                gone = true;
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(25));
        }
        assert!(gone, "shell {pid} outlived close()");
    }

    /// True while `pid` names a process that has not exited.
    #[cfg(windows)]
    fn pid_running(pid: u32) -> bool {
        use windows_sys::Win32::Foundation::{CloseHandle, STILL_ACTIVE};
        use windows_sys::Win32::System::Threading::{
            GetExitCodeProcess, OpenProcess, PROCESS_QUERY_LIMITED_INFORMATION,
        };
        // SAFETY: the handle is checked for null and closed before returning.
        unsafe {
            let h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
            if h.is_null() {
                return false;
            }
            let mut code = 0u32;
            let ok = GetExitCodeProcess(h, &mut code);
            CloseHandle(h);
            ok != 0 && code == STILL_ACTIVE as u32
        }
    }

    #[cfg(windows)]
    #[test]
    fn pty_close_kills_detached_grandchild() {
        let m = PtyManager::default();
        m.open("w_detached".into(), ".", 120, 24).unwrap();
        m.write("w_detached", b"echo ready\r").unwrap();
        assert!(snapshot_has_line(&m, "w_detached", "ready"));
        m.write(
            "w_detached",
            b"Start-Process -PassThru -WindowStyle Hidden ping -ArgumentList '-n','120','127.0.0.1' | % { 'GC=' + $_.Id }\r",
        )
        .unwrap();
        let mut grandchild = None;
        for _ in 0..400 {
            grandchild = m
                .snapshot("w_detached")
                .unwrap()
                .lines
                .iter()
                .find_map(|l| l.trim().strip_prefix("GC=")?.parse::<u32>().ok());
            if grandchild.is_some() {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
        let grandchild = grandchild.unwrap_or_else(|| {
            panic!(
                "no grandchild pid: {:?}",
                m.snapshot("w_detached").unwrap().lines
            )
        });
        assert!(pid_running(grandchild));
        m.close("w_detached");
        let mut gone = false;
        for _ in 0..200 {
            if !pid_running(grandchild) {
                gone = true;
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(25));
        }
        assert!(gone, "detached grandchild {grandchild} outlived close()");
    }

    #[cfg(unix)]
    #[test]
    fn manager_clamps_open_and_resize() {
        let m = PtyManager::default();
        m.open("t_big".into(), ".", u16::MAX, u16::MAX).unwrap();
        let snap = m.snapshot("t_big").unwrap();
        assert_eq!((snap.cols, snap.rows), (MAX_COLS, MAX_ROWS));
        m.resize("t_big", 0, u16::MAX).unwrap();
        let snap = m.snapshot("t_big").unwrap();
        assert_eq!((snap.cols, snap.rows), (1, MAX_ROWS));
        m.close("t_big");
    }

    #[test]
    fn vt_grid_emits_only_dirty_rows_and_snapshots() {
        let mut parser = Parser::new();
        let mut g = ScreenGrid::new(40, 5);
        let _ = g.take_dirty_rows();
        parser.advance(&mut g, b"hello fondation\r\nsecond line");
        let dirty = g.take_dirty_rows();
        assert_eq!(dirty.len(), 2);
        assert_eq!(dirty[0].text, "hello fondation");
        assert_eq!(dirty[1].text, "second line");
        assert!(g.take_dirty_rows().is_empty());
        let snap = g.snapshot("term_1");
        assert_eq!(snap.lines[0], "hello fondation");
        assert_eq!(snap.cursor_row, 1);
    }
}
