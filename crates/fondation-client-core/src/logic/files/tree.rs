//! The tree of the files panel (`SurfaceViews.swift`, `FilesExplorerView`): the app reads the
//! folders this asks for and draws the rows.

use std::collections::{BTreeSet, HashMap, VecDeque};
use std::sync::{Arc, Mutex, MutexGuard};

use fondation_protocol::FileEntry;

use super::previewers::{FileIcon, icon};
use crate::logic::plan::{CallPlan, read};

/// "Expand all" stops after this many folders.
const EXPAND_LIMIT: usize = 400;

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FileTreeRow {
    pub path: String,
    pub name: String,
    pub depth: u32,
    pub is_dir: bool,
    pub open: bool,
    pub selected: bool,
    /// A folder whose name starts with a period: drawn dimmed.
    pub dimmed: bool,
    pub size_bytes: u64,
    /// None for a folder.
    pub icon: Option<FileIcon>,
    /// A line under an open folder instead of an entry: "Loading folder…" or "This folder is
    /// empty.".
    pub note: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FileTreeView {
    pub rows: Vec<FileTreeRow>,
    /// Instead of the rows: "Loading files…" (`loading`) or "This folder is empty.".
    pub message: Option<String>,
    pub loading: bool,
    /// Every folder can be closed again.
    pub any_open: bool,
}

#[derive(Default)]
struct Tree {
    children: HashMap<String, Vec<FileEntry>>,
    open: BTreeSet<String>,
    expanding: Option<(VecDeque<String>, usize)>,
}

/// The tree of one project. Make a new one when the project changes.
#[derive(Default, uniffi::Object)]
pub struct FileTree {
    inner: Mutex<Tree>,
}

impl FileTree {
    fn lock(&self) -> MutexGuard<'_, Tree> {
        self.inner.lock().unwrap_or_else(|p| p.into_inner())
    }
}

/// `listDirectory`: folders first, then by name; an answer that cannot be read is an empty folder.
fn entries(json: &str) -> Vec<FileEntry> {
    let mut list: Vec<FileEntry> = read(json).unwrap_or_default();
    list.sort_by_cached_key(|e| (!e.is_dir, e.name.to_lowercase()));
    list
}

#[uniffi::export]
impl FileTree {
    /// Load the root ("") first.
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::default()
    }

    /// The answer of `ProjectFileCall::ReadFolder` for `path`, "" when there is none.
    pub fn loaded(&self, path: String, json: String) {
        self.lock().children.insert(path, entries(&json));
    }

    /// Opens or closes a folder. Answers whether its content has to be loaded.
    pub fn toggle(&self, path: String) -> bool {
        let mut t = self.lock();
        if t.open.remove(&path) {
            return false;
        }
        let load = !t.children.contains_key(&path);
        t.open.insert(path);
        load
    }

    /// Forgets what was read and gives the folders to load again, in order. The app then reads the
    /// open file again, and runs the search again.
    pub fn refresh(&self) -> Vec<String> {
        let mut t = self.lock();
        t.children.clear();
        std::iter::once(String::new())
            .chain(t.open.iter().cloned())
            .collect()
    }

    pub fn collapse_all(&self) {
        let mut t = self.lock();
        t.open.clear();
        t.expanding = None;
    }

    /// Opens every folder, the nearest first: call it again after each folder it asks to load,
    /// until it gives none.
    pub fn expand_all(&self) -> Option<String> {
        let mut t = self.lock();
        let (mut queue, mut visited) = t
            .expanding
            .take()
            .unwrap_or_else(|| (VecDeque::from([String::new()]), 0));
        while visited < EXPAND_LIMIT {
            let path = queue.pop_front()?;
            let Some(list) = t.children.get(&path) else {
                queue.push_front(path.clone());
                t.expanding = Some((queue, visited));
                return Some(path);
            };
            let dirs: Vec<String> = list
                .iter()
                .filter(|e| e.is_dir)
                .map(|e| e.path.clone())
                .collect();
            visited += dirs.len();
            queue.extend(dirs.iter().cloned());
            t.open.extend(dirs);
        }
        None
    }

    /// Opens a folder and each of its parents (a tap in the breadcrumbs). Answers the folders to
    /// load, in order. The app closes the preview and empties the search.
    pub fn browse(&self, dir: String) -> Vec<String> {
        let mut t = self.lock();
        let mut at = String::new();
        let mut load = Vec::new();
        for part in dir.split('/').filter(|p| !p.is_empty()) {
            if !at.is_empty() {
                at.push('/');
            }
            at.push_str(part);
            t.open.insert(at.clone());
            if !t.children.contains_key(&at) {
                load.push(at.clone());
            }
        }
        load
    }

    /// What to draw. `selected`: the file in the preview.
    pub fn view(&self, selected: Option<String>) -> FileTreeView {
        let t = self.lock();
        let mut rows = Vec::new();
        walk(&t, "", 0, selected.as_deref(), &mut rows);
        let loading = !t.children.contains_key("");
        FileTreeView {
            message: if loading {
                Some("Loading files…".into())
            } else {
                rows.is_empty().then(|| "This folder is empty.".into())
            },
            loading,
            any_open: !t.open.is_empty(),
            rows,
        }
    }
}

fn walk(t: &Tree, path: &str, depth: u32, selected: Option<&str>, rows: &mut Vec<FileTreeRow>) {
    for e in t.children.get(path).into_iter().flatten() {
        let open = e.is_dir && t.open.contains(&e.path);
        let row = FileTreeRow {
            path: e.path.clone(),
            name: e.name.clone(),
            depth,
            is_dir: e.is_dir,
            open,
            selected: selected == Some(&e.path),
            dimmed: e.is_dir && e.name.starts_with('.'),
            size_bytes: e.size_bytes,
            icon: (!e.is_dir).then(|| icon(&e.name)),
            note: None,
        };
        // A folder that holds itself (a damaged answer) must not loop.
        let inside = open && e.path.len() > path.len();
        let note = match t.children.get(&e.path) {
            _ if !inside => None,
            None => Some("Loading folder…"),
            Some(list) if list.is_empty() => Some("This folder is empty."),
            _ => None,
        };
        let note = note.map(|n| FileTreeRow {
            depth: depth + 1,
            note: Some(n.into()),
            open: false,
            selected: false,
            ..row.clone()
        });
        rows.push(row);
        rows.extend(note);
        if inside {
            walk(t, &e.path, depth + 1, selected, rows);
        }
    }
}

/// What a row gives to the clipboard and to the composer.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FileRowTexts {
    /// "Copy path": the absolute path, else the one in the project.
    pub path: String,
    pub relative_path: String,
    /// "Copy mention".
    pub mention: String,
    /// "Add to chat".
    pub chat_text: String,
    pub copy_path_failed: String,
    pub copy_mention_failed: String,
}

/// `root`: the folder of the project on the machine.
#[uniffi::export]
pub fn file_row_texts(path: String, root: Option<String>) -> FileRowTexts {
    FileRowTexts {
        path: project_absolute_path(root, path.clone()).unwrap_or_else(|| path.clone()),
        mention: format!("@{path}"),
        chat_text: format!("@{path} "),
        copy_path_failed: "Failed to copy path".into(),
        copy_mention_failed: "Failed to copy mention".into(),
        relative_path: path,
    }
}

/// Absolute path of a file of a project; none without the folder of the project. The machine may
/// be a PC: its separator is then used.
#[uniffi::export]
pub fn project_absolute_path(root: Option<String>, path: String) -> Option<String> {
    let root = root.filter(|r| !r.is_empty())?;
    if path.is_empty() {
        return Some(root);
    }
    let windows = root.as_bytes().get(1) == Some(&b':') || root.starts_with("\\\\");
    Some(if windows {
        format!(
            r"{}\{}",
            root.trim_end_matches(['/', '\\']),
            path.replace('/', "\\")
        )
    } else {
        format!(
            "{}/{}",
            root.trim_end_matches('/'),
            path.trim_start_matches('/')
        )
    })
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum ProjectFileCall {
    ReadFolder {
        path: String,
    },
    Read {
        path: String,
    },
    /// The bytes, for the previews (`FondationClient::request_bytes`); a refusal is no file.
    ReadRaw {
        path: String,
    },
    /// Read the file again afterwards, then the diff of the open thread.
    Save {
        path: String,
        content: String,
    },
    /// By name, 200 at most. Nothing to ask for a blank text.
    Search {
        query: String,
    },
}

#[uniffi::export]
pub fn project_file_plan(project_id: String, call: ProjectFileCall) -> CallPlan {
    let route = |what: &str| format!("/api/projects/{project_id}/{what}");
    match call {
        ProjectFileCall::ReadFolder { path } => CallPlan::get(route("files")).query("path", path),
        ProjectFileCall::Read { path } => CallPlan::get(route("file")).query("path", path),
        ProjectFileCall::ReadRaw { path } => CallPlan::get(route("file/raw")).query("path", path),
        ProjectFileCall::Save { path, content } => {
            CallPlan::new(crate::request::RequestMethod::Put, route("file"))
                .body(serde_json::json!({ "path": path, "content": content }))
        }
        ProjectFileCall::Search { query } => CallPlan::get(route("files/search"))
            .query("q", query)
            .query("limit", crate::logic::search::FILE_SEARCH_LIMIT.to_string()),
    }
}
