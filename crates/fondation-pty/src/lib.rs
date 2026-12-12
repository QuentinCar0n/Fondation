use std::collections::{HashMap, VecDeque};
use std::io::{Read, Write};
use std::sync::Arc;

use fondation_protocol::{DirtyRow, TerminalSnapshot};
use parking_lot::Mutex;
use portable_pty::{native_pty_system, CommandBuilder, MasterPty, PtySize};
use thiserror::Error;
use tokio::sync::broadcast;
use vte::{Params, Parser, Perform};

const MAX_SCROLLBACK: usize = 2000;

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
}

impl ScreenGrid {
    fn new(cols: u16, rows: u16) -> Self {
        let c = cols.max(1) as usize;
        let r = rows.max(1) as usize;
        Self {
            cols: c,
            rows: r,
            cur_row: 0,
            cur_col: 0,
            cells: vec![vec![' '; c]; r],
            dirty: vec![true; r],
            scrollback: VecDeque::new(),
        }
    }

    fn resize(&mut self, cols: u16, rows: u16) {
        let c = cols.max(1) as usize;
        let r = rows.max(1) as usize;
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
    writer: Mutex<Box<dyn Write + Send>>,
    master: Mutex<Box<dyn MasterPty + Send>>,
    grid: Arc<Mutex<ScreenGrid>>,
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
        let pty_system = native_pty_system();
        let pair = pty_system
            .openpty(PtySize {
                rows,
                cols,
                pixel_width: 0,
                pixel_height: 0,
            })
            .map_err(|e| PtyError::Spawn(e.to_string()))?;

        let shell = std::env::var("SHELL").unwrap_or_else(|_| "/bin/zsh".into());
        let mut cmd = CommandBuilder::new(shell);
        if std::path::Path::new(cwd).is_dir() {
            cmd.cwd(cwd);
        }
        cmd.env("TERM", "xterm-256color");

        let _child = pair
            .slave
            .spawn_command(cmd)
            .map_err(|e| PtyError::Spawn(e.to_string()))?;
        drop(pair.slave);

        let mut reader = pair
            .master
            .try_clone_reader()
            .map_err(|e| PtyError::Spawn(e.to_string()))?;
        let writer = pair
            .master
            .take_writer()
            .map_err(|e| PtyError::Spawn(e.to_string()))?;

        let grid = Arc::new(Mutex::new(ScreenGrid::new(cols, rows)));
        let session = Arc::new(PtySession {
            writer: Mutex::new(writer),
            master: Mutex::new(pair.master),
            grid: grid.clone(),
        });
        self.sessions.lock().insert(terminal_id.clone(), session);

        let tx = self.updates_tx.clone();
        std::thread::spawn(move || {
            let mut parser = Parser::new();
            let mut buf = [0u8; 4096];
            while let Ok(n) = reader.read(&mut buf) {
                if n == 0 {
                    break;
                }
                let (c, r, cr, cc, dirty_rows) = {
                    let mut g = grid.lock();
                    parser.advance(&mut *g, &buf[..n]);
                    (
                        g.cols as u16,
                        g.rows as u16,
                        g.cur_row as u16,
                        g.cur_col as u16,
                        g.take_dirty_rows(),
                    )
                };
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

    pub fn close(&self, terminal_id: &str) {
        self.sessions.lock().remove(terminal_id);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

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
