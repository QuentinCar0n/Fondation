//! Replay answer for the review guide prompt (`buildReviewGuidePrompt`).
//!
//! The replay agent cannot read code, so it builds a deterministic tour from the real diff of
//! the checkout it is given: one context stop, one stop per source file (tests last, the rest
//! grouped), excerpts on the first added run of each file, line notes, one attention callout and
//! one question. The JSON has the guide output shape (`{ "stops": [...] }`), so the daemon parses it
//! exactly like a real agent's answer.

use std::path::Path;
use std::process::Command;

use serde_json::{Value, json};

/// First words of the review guide prompt.
pub const REVIEW_GUIDE_PROMPT_PREFIX: &str = "You prepare a guided tour of change request #";
const PREFERENCES_HEADER: &str = "The maintainer's preferences for guides:";

pub fn is_review_guide_prompt(text: &str) -> bool {
    text.trim_start().starts_with(REVIEW_GUIDE_PROMPT_PREFIX)
}

/// The base commit named in "only the range <base>...HEAD belongs to it".
pub fn prompt_base(text: &str) -> Option<String> {
    let at = text.find("only the range ")? + "only the range ".len();
    let rest = &text[at..];
    let end = rest.find("...HEAD")?;
    Some(rest[..end].trim().to_string()).filter(|s| !s.is_empty())
}

/// The maintainer's preferences block, when the prompt carries one.
pub fn prompt_preferences(text: &str) -> Option<String> {
    let at = text.find(PREFERENCES_HEADER)? + PREFERENCES_HEADER.len();
    let rest = text[at..].trim_start_matches('\n');
    let end = rest.find("\n\nFollow these for tone").unwrap_or(rest.len());
    Some(rest[..end].trim().to_string()).filter(|s| !s.is_empty())
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DiffLine {
    /// ' ', '+' or '-'.
    pub kind: char,
    pub old: Option<u32>,
    pub new: Option<u32>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DiffHunk {
    pub lines: Vec<DiffLine>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DiffFile {
    pub path: String,
    pub deleted: bool,
    pub hunks: Vec<DiffHunk>,
}

/// Parses `git diff` unified output into files, hunks and numbered lines.
pub fn parse_unified_diff(diff: &str) -> Vec<DiffFile> {
    let mut files: Vec<DiffFile> = Vec::new();
    let (mut old_at, mut new_at) = (0u32, 0u32);
    for line in diff.lines() {
        if let Some(rest) = line.strip_prefix("diff --git ") {
            let path = rest.rsplit(" b/").next().unwrap_or(rest).to_string();
            files.push(DiffFile {
                path,
                deleted: false,
                hunks: Vec::new(),
            });
        } else if line.starts_with("deleted file mode") {
            if let Some(f) = files.last_mut() {
                f.deleted = true;
            }
        } else if let Some(rest) = line.strip_prefix("+++ ") {
            if let (Some(f), Some(p)) = (files.last_mut(), rest.strip_prefix("b/")) {
                f.path = p.to_string();
            }
        } else if line.starts_with("--- ") {
        } else if let Some(rest) = line.strip_prefix("@@ ") {
            let mut parts = rest.split_whitespace();
            let start = |s: Option<&str>, sign: char| -> u32 {
                s.and_then(|s| s.strip_prefix(sign))
                    .and_then(|s| s.split(',').next())
                    .and_then(|s| s.parse().ok())
                    .unwrap_or(0)
            };
            old_at = start(parts.next(), '-');
            new_at = start(parts.next(), '+');
            if let Some(f) = files.last_mut() {
                f.hunks.push(DiffHunk { lines: Vec::new() });
            }
        } else if let Some(h) = files.last_mut().and_then(|f| f.hunks.last_mut()) {
            match line.chars().next() {
                Some('+') => {
                    h.lines.push(DiffLine {
                        kind: '+',
                        old: None,
                        new: Some(new_at),
                    });
                    new_at += 1;
                }
                Some('-') => {
                    h.lines.push(DiffLine {
                        kind: '-',
                        old: Some(old_at),
                        new: None,
                    });
                    old_at += 1;
                }
                Some(' ') | None => {
                    h.lines.push(DiffLine {
                        kind: ' ',
                        old: Some(old_at),
                        new: Some(new_at),
                    });
                    old_at += 1;
                    new_at += 1;
                }
                _ => {}
            }
        }
    }
    files
}

/// First run of added (or, for a deletion, removed) lines inside one hunk: (side, start, end).
pub fn first_run(file: &DiffFile) -> Option<(&'static str, u32, u32)> {
    let (kind, side) = if file.deleted
        || !file
            .hunks
            .iter()
            .any(|h| h.lines.iter().any(|l| l.kind == '+'))
    {
        ('-', "old")
    } else {
        ('+', "new")
    };
    for h in &file.hunks {
        let mut run: Option<(u32, u32)> = None;
        for l in &h.lines {
            let n = if side == "new" { l.new } else { l.old };
            if l.kind == kind {
                let n = n?;
                run = Some(match run {
                    Some((s, _)) => (s, n),
                    None => (n, n),
                });
                if let Some((s, e)) = run
                    && e - s + 1 >= 25
                {
                    break;
                }
            } else if run.is_some() {
                break;
            }
        }
        if let Some((s, e)) = run {
            return Some((side, s, e));
        }
    }
    None
}

fn is_test(path: &str) -> bool {
    let p = path.to_lowercase();
    p.contains("test") || p.contains("spec")
}

fn file_name(path: &str) -> &str {
    path.rsplit('/').next().unwrap_or(path)
}

fn stem(path: &str) -> &str {
    let name = file_name(path);
    name.split('.')
        .next()
        .filter(|s| !s.is_empty())
        .unwrap_or(name)
}

/// Builds the deterministic guide from parsed files and the commit count.
pub fn build_guide(files: &[DiffFile], commits: usize, preferences: Option<&str>) -> Value {
    let mut ordered: Vec<&DiffFile> = files.iter().filter(|f| !is_test(&f.path)).collect();
    ordered.sort_by(|a, b| a.path.cmp(&b.path));
    let mut tests: Vec<&DiffFile> = files.iter().filter(|f| is_test(&f.path)).collect();
    tests.sort_by(|a, b| a.path.cmp(&b.path));

    let mut summary = format!(
        "This change touches {} file{} across {} commit{}. The tour starts with the code that carries the idea, then its callers, and ends with the tests that prove it.",
        files.len(),
        if files.len() == 1 { "" } else { "s" },
        commits,
        if commits == 1 { "" } else { "s" }
    );
    if let Some(p) = preferences {
        let first = p.lines().next().unwrap_or(p).trim();
        summary.push_str(&format!(" Preferences applied: {first}"));
    }
    let mut stops = vec![json!({
        "title": "What this change sets out to do",
        "summary": summary,
        "attention": null,
        "excerpts": [],
        "files": [],
        "notes": [],
        "questions": [],
    })];

    let file_stop = |f: &DiffFile, first: bool| -> Value {
        let mut excerpts = Vec::new();
        let mut notes = Vec::new();
        let mut files_entry = Vec::new();
        if let Some((side, start, end)) = first_run(f) {
            excerpts.push(json!({
                "path": f.path, "side": side, "start": start, "end": end,
                "caption": if side == "old" { format!("What {} removes", file_name(&f.path)) } else { format!("The new code in {}", file_name(&f.path)) },
            }));
            notes.push(json!({
                "path": f.path, "line": start,
                "title": "Where to start reading",
                "body": "The rest of this stop follows from this line: it is the first one the change adds here.",
            }));
        } else {
            files_entry
                .push(json!({ "path": f.path, "note": "Mode or rename only, no line changes." }));
        }
        json!({
            "title": format!("{} changes shape", stem(&f.path)),
            "summary": format!("Before this change `{}` worked the old way; after it, the excerpt below is the new behavior the next stops rely on.", file_name(&f.path)),
            "attention": if first { json!({ "kind": "contract", "note": format!("`{}` is used outside this diff. Check that its callers still get what they expect.", file_name(&f.path)) }) } else { Value::Null },
            "excerpts": excerpts,
            "files": files_entry,
            "notes": notes,
            "questions": if first { json!(["Why change this file rather than add a new one?"]) } else { json!([]) },
        })
    };

    let (head, rest): (Vec<&DiffFile>, Vec<&DiffFile>) = if ordered.len() > 5 {
        (ordered[..5].to_vec(), ordered[5..].to_vec())
    } else {
        (ordered.clone(), Vec::new())
    };
    for (i, f) in head.iter().enumerate() {
        stops.push(file_stop(f, i == 0));
    }
    if !rest.is_empty() {
        stops.push(json!({
            "title": "The mechanical rest",
            "summary": format!("{} more files follow the same pattern as the stops above. Each was checked; none changes behavior on its own.", rest.len()),
            "attention": null,
            "excerpts": [],
            "files": rest.iter().map(|f| json!({ "path": f.path, "note": "" })).collect::<Vec<_>>(),
            "notes": [],
            "questions": [],
        }));
    }
    if !tests.is_empty() {
        let first = tests[0];
        let mut excerpts = Vec::new();
        if let Some((side, start, end)) = first_run(first) {
            excerpts.push(json!({ "path": first.path, "side": side, "start": start, "end": end, "caption": "" }));
        }
        let files_entry: Vec<Value> = tests
            .iter()
            .skip(if excerpts.is_empty() { 0 } else { 1 })
            .map(|f| json!({ "path": f.path, "note": "Test updated with the change." }))
            .collect();
        stops.push(json!({
            "title": "Tests prove the new behavior",
            "summary": "The tests move with the code: they exercise the path the earlier stops introduce.",
            "attention": null,
            "excerpts": excerpts,
            "files": files_entry,
            "notes": [],
            "questions": [],
        }));
    }
    json!({ "stops": stops })
}

fn git(cwd: &Path, args: &[&str]) -> Option<String> {
    let out = Command::new("git")
        .current_dir(cwd)
        .args(args)
        .output()
        .ok()?;
    out.status
        .success()
        .then(|| String::from_utf8_lossy(&out.stdout).into_owned())
}

/// The replay agent's whole answer to a review guide prompt run in `cwd`.
pub fn replay_review_guide(cwd: &Path, prompt: &str) -> Result<String, String> {
    let preferences = prompt_preferences(prompt);
    if preferences.as_deref().is_some_and(|p| p.contains("/fail")) {
        return Err("Replay agent: simulated review guide failure".into());
    }
    let base = prompt_base(prompt).ok_or("Replay agent: the prompt names no base commit")?;
    let range = format!("{base}...HEAD");
    let diff = git(cwd, &["diff", "--no-color", "--no-ext-diff", "-U3", &range])
        .ok_or_else(|| format!("Replay agent: git diff {range} failed in {}", cwd.display()))?;
    let commits = git(cwd, &["log", "--oneline", &format!("{base}..HEAD")])
        .map(|s| s.lines().count())
        .unwrap_or(0);
    let files = parse_unified_diff(&diff);
    Ok(build_guide(&files, commits, preferences.as_deref()).to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    const DIFF: &str = "diff --git a/Sources/Vault/Unlock.swift b/Sources/Vault/Unlock.swift\n--- a/Sources/Vault/Unlock.swift\n+++ b/Sources/Vault/Unlock.swift\n@@ -1,4 +1,6 @@\n import Foundation\n+import AuthenticationServices\n \n struct Unlock {\n-    func run() {}\n+    func run() { passkey() }\n+    func passkey() {}\n }\ndiff --git a/Tests/UnlockTests.swift b/Tests/UnlockTests.swift\n--- a/Tests/UnlockTests.swift\n+++ b/Tests/UnlockTests.swift\n@@ -1,3 +1,3 @@\n import XCTest\n-final class UnlockTests: XCTestCase {  \n+final class UnlockTests: XCTestCase {\n     func testRun() { Unlock().run() }\n";

    #[test]
    fn prompt_parts_are_found() {
        let p = "You prepare a guided tour of change request #42 for a maintainer.\nIts head is checked out. It is measured against `main` at commit abc123; only the range abc123...HEAD belongs to it.\n\nThe maintainer's preferences for guides:\nTests first.\n\nFollow these for tone, emphasis.";
        assert!(is_review_guide_prompt(p));
        assert_eq!(prompt_base(p).as_deref(), Some("abc123"));
        assert_eq!(prompt_preferences(p).as_deref(), Some("Tests first."));
        assert!(!is_review_guide_prompt("hello"));
    }

    #[test]
    fn diff_lines_are_numbered() {
        let files = parse_unified_diff(DIFF);
        assert_eq!(files.len(), 2);
        assert_eq!(files[0].path, "Sources/Vault/Unlock.swift");
        assert_eq!(first_run(&files[0]), Some(("new", 2, 2)));
        assert_eq!(first_run(&files[1]), Some(("new", 2, 2)));
    }

    #[test]
    fn guide_is_deterministic_and_covers_every_file() {
        let files = parse_unified_diff(DIFF);
        let a = build_guide(&files, 2, Some("Tests first."));
        assert_eq!(a, build_guide(&files, 2, Some("Tests first.")));
        let stops = a["stops"].as_array().unwrap();
        assert_eq!(stops.len(), 3);
        assert!(
            stops[0]["summary"]
                .as_str()
                .unwrap()
                .contains("Preferences applied: Tests first.")
        );
        assert_eq!(stops[1]["attention"]["kind"], "contract");
        assert_eq!(stops[1]["excerpts"][0]["start"], 2);
        assert_eq!(stops[2]["title"], "Tests prove the new behavior");
    }
}
