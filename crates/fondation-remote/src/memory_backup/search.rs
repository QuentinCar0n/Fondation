//! Full-text index of the backup clone (tantivy, the engine the daemon's thread search already
//! uses). The index lives in RAM, is built on the first search and kept in step by a cheap scan:
//! only files whose size or modification time changed are read again.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::time::SystemTime;

use serde::Serialize;
use tantivy::collector::TopDocs;
use tantivy::query::QueryParser;
use tantivy::schema::{STORED, STRING, Schema, TEXT, Value as _};
use tantivy::snippet::SnippetGenerator;
use tantivy::{Index, IndexWriter, Term, doc};

use super::render::{meta_of, rel};

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct MemoryHit {
    pub kind: String,
    pub thread_id: Option<String>,
    pub title: String,
    pub project: String,
    pub date: String,
    pub path: String,
    pub link: Option<String>,
    pub snippet: String,
    pub score: f32,
}

pub struct MemoryIndex {
    root: PathBuf,
    index: Index,
    writer: IndexWriter,
    f_path: tantivy::schema::Field,
    f_kind: tantivy::schema::Field,
    f_thread: tantivy::schema::Field,
    f_title: tantivy::schema::Field,
    f_project: tantivy::schema::Field,
    f_date: tantivy::schema::Field,
    f_body: tantivy::schema::Field,
    seen: HashMap<String, (u64, SystemTime)>,
}

/// Searchable files: thread files, project MEMORY.md, notes.
fn searchable(rel: &str) -> bool {
    rel.ends_with(".md")
        && (rel.starts_with("threads/")
            || rel.starts_with("projects/")
            || rel.starts_with("notes/"))
}

fn walk(root: &Path) -> Vec<PathBuf> {
    let mut out = Vec::new();
    let mut stack = vec![
        root.join("threads"),
        root.join("projects"),
        root.join("notes"),
    ];
    while let Some(d) = stack.pop() {
        let Ok(rd) = std::fs::read_dir(&d) else {
            continue;
        };
        for e in rd.flatten() {
            let p = e.path();
            if p.is_dir() {
                stack.push(p);
            } else if p.extension().is_some_and(|x| x == "md") {
                out.push(p);
            }
        }
    }
    out
}

/// Text after the YAML front matter (the snippet should show the conversation, not metadata).
fn body_of(text: &str) -> &str {
    text.strip_prefix("---\n")
        .and_then(|rest| rest.find("\n---\n").map(|i| rest[i + 5..].trim_start()))
        .unwrap_or(text)
}

impl MemoryIndex {
    pub fn open(root: &Path) -> Result<Self, String> {
        let mut sb = Schema::builder();
        let f_path = sb.add_text_field("path", STRING | STORED);
        let f_kind = sb.add_text_field("kind", STRING | STORED);
        let f_thread = sb.add_text_field("thread_id", STRING | STORED);
        let f_title = sb.add_text_field("title", TEXT | STORED);
        let f_project = sb.add_text_field("project", TEXT | STORED);
        let f_date = sb.add_text_field("date", STRING | STORED);
        let f_body = sb.add_text_field("body", TEXT | STORED);
        let index = Index::create_in_ram(sb.build());
        let writer = index.writer(15_000_000).map_err(|e| e.to_string())?;
        let mut me = Self {
            root: root.to_path_buf(),
            index,
            writer,
            f_path,
            f_kind,
            f_thread,
            f_title,
            f_project,
            f_date,
            f_body,
            seen: HashMap::new(),
        };
        me.refresh()?;
        Ok(me)
    }

    /// Re-reads changed files and drops deleted ones. Returns how many documents changed.
    pub fn refresh(&mut self) -> Result<usize, String> {
        let mut present = HashMap::new();
        let mut changed = 0;
        for p in walk(&self.root) {
            let r = rel(&self.root, &p);
            if !searchable(&r) {
                continue;
            }
            let Ok(md) = std::fs::metadata(&p) else {
                continue;
            };
            let sig = (md.len(), md.modified().unwrap_or(SystemTime::UNIX_EPOCH));
            present.insert(r.clone(), sig);
            if self.seen.get(&r) == Some(&sig) {
                continue;
            }
            self.writer
                .delete_term(Term::from_field_text(self.f_path, &r));
            if let Ok(text) = std::fs::read_to_string(&p) {
                self.add(&r, &text);
            }
            changed += 1;
        }
        for gone in self
            .seen
            .keys()
            .filter(|k| !present.contains_key(*k))
            .cloned()
            .collect::<Vec<_>>()
        {
            self.writer
                .delete_term(Term::from_field_text(self.f_path, &gone));
            changed += 1;
        }
        self.seen = present;
        if changed > 0 {
            self.writer.commit().map_err(|e| e.to_string())?;
        }
        Ok(changed)
    }

    fn add(&mut self, path: &str, text: &str) {
        let (kind, thread, title, project, date) = if let Some(m) = meta_of(text, path) {
            (
                "thread",
                m.id,
                m.title,
                m.project,
                m.created.get(..10).unwrap_or("").to_string(),
            )
        } else {
            let kind = if path.starts_with("notes/") {
                "note"
            } else {
                "memory"
            };
            let title = text
                .lines()
                .find_map(|l| l.strip_prefix("# "))
                .map(str::to_string)
                .unwrap_or_else(|| path.rsplit('/').next().unwrap_or(path).to_string());
            let project = if kind == "memory" {
                path.split('/').nth(1).unwrap_or("").to_string()
            } else {
                String::new()
            };
            (kind, String::new(), title, project, String::new())
        };
        let _ = self.writer.add_document(doc!(
            self.f_path => path,
            self.f_kind => kind,
            self.f_thread => thread,
            self.f_title => title,
            self.f_project => project,
            self.f_date => date,
            self.f_body => body_of(text),
        ));
    }

    /// Lenient query (typos and stray quotes never fail); `project` filters by name or slug.
    pub fn search(
        &mut self,
        query: &str,
        project: Option<&str>,
        limit: usize,
    ) -> Result<Vec<MemoryHit>, String> {
        self.refresh()?;
        let reader = self.index.reader().map_err(|e| e.to_string())?;
        reader.reload().map_err(|e| e.to_string())?;
        let searcher = reader.searcher();
        let mut parser = QueryParser::for_index(&self.index, vec![self.f_title, self.f_body]);
        parser.set_field_boost(self.f_title, 2.0);
        let (q, _) = parser.parse_query_lenient(query);
        let want = limit.clamp(1, 50);
        let top = searcher
            .search(
                &q,
                &TopDocs::with_limit(if project.is_some() { want * 5 } else { want })
                    .order_by_score(),
            )
            .map_err(|e| e.to_string())?;
        let mut snippets =
            SnippetGenerator::create(&searcher, &q, self.f_body).map_err(|e| e.to_string())?;
        snippets.set_max_num_chars(220);
        let pf = project.map(|p| super::render::slug(p, 40));
        let mut hits = Vec::new();
        for (score, addr) in top {
            let d: tantivy::TantivyDocument = searcher.doc(addr).map_err(|e| e.to_string())?;
            let get = |f| {
                d.get_first(f)
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string()
            };
            let path = get(self.f_path);
            let proj = get(self.f_project);
            if let Some(pf) = &pf {
                let folder = path.split('/').nth(1).unwrap_or("");
                if super::render::slug(&proj, 40) != *pf && folder != pf {
                    continue;
                }
            }
            let thread = get(self.f_thread);
            let snip = snippets.snippet_from_doc(&d);
            let mut snippet = snip
                .fragment()
                .split_whitespace()
                .collect::<Vec<_>>()
                .join(" ");
            if snippet.is_empty() {
                snippet = get(self.f_body).chars().take(220).collect();
            }
            hits.push(MemoryHit {
                kind: get(self.f_kind),
                link: (!thread.is_empty()).then(|| format!("fondation://thread/{thread}")),
                thread_id: (!thread.is_empty()).then_some(thread),
                title: get(self.f_title),
                project: proj,
                date: get(self.f_date),
                path,
                snippet,
                score,
            });
            if hits.len() >= want {
                break;
            }
        }
        Ok(hits)
    }
}
