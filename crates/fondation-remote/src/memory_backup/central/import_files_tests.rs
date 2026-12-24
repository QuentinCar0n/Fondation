//! What an import keeps of each file, and what a second one does (#15).

use std::path::Path;
use std::sync::Arc;

use fondation_memory::{ListFilter, Memory, MemoryPatch};

use super::import::{self, ImportReport};
use super::import_tests::write;
use super::inject_tests::{runtime, thread};
use super::shared;
use crate::FondationRuntime;

struct Place {
    dir: tempfile::TempDir,
    rt: Arc<FondationRuntime>,
}

impl Place {
    fn new() -> Self {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(&dir.path().join("data"));
        std::fs::create_dir_all(dir.path().join("proj")).unwrap();
        thread(&rt, &dir.path().join("proj"), "prj_a", "thr_files");
        Self { dir, rt }
    }
    fn home(&self) -> std::path::PathBuf {
        self.dir.path().join("home")
    }
    fn proj(&self, name: &str) -> std::path::PathBuf {
        self.dir.path().join("proj").join(name)
    }
    fn import(&self, apply: bool) -> ImportReport {
        import::run_in(&self.rt, apply, &[], &self.home()).unwrap()
    }
    fn live(&self) -> Vec<Memory> {
        let c = shared(&self.rt).unwrap();
        c.store.list(&ListFilter::default()).unwrap()
    }
    fn texts(&self) -> Vec<String> {
        let mut v: Vec<String> = self.live().into_iter().map(|m| m.text).collect();
        v.sort();
        v
    }
}

fn claude_file(home: &Path, folder: &str, name: &str, ty: &str, body: &str) {
    let p = home.join(".claude/projects").join(folder).join("memory");
    let text = format!("---\nname: {name}\nmetadata:\n  type: {ty}\n---\n\n{body}\n");
    write(&p.join(format!("{name}.md")), &text);
}

#[test]
fn a_bullet_keeps_all_its_lines_and_a_list_keeps_its_heading_line() {
    let b = import::bullets(
        "- Deploy only from the release branch. Never\n  deploy on Friday.\n\n\
         - Allowed package managers:\n  - pnpm for the web app\n  - cargo for the daemon\n\
         - Run the linter first.\nA paragraph.\n```\n- not a rule, some code\n```\n",
    );
    assert_eq!(
        b,
        [
            "Deploy only from the release branch. Never deploy on Friday.",
            "Allowed package managers: pnpm for the web app",
            "Allowed package managers: cargo for the daemon",
            "Run the linter first.",
        ]
    );
}

#[tokio::test]
async fn a_whole_claude_file_is_kept_and_a_long_one_is_split() {
    let p = Place::new();
    let folder = import::claude_folder(&p.proj("").to_string_lossy().trim_end_matches('/'));
    claude_file(
        &p.home(),
        &folder,
        "release",
        "project",
        "# Release steps\n\nTag the commit.\n\nBuild the archive.\n\nSend it to the team.",
    );
    let long: Vec<String> = (0..60)
        .map(|n| format!("Step number {n} of the long guide is here."))
        .collect();
    claude_file(&p.home(), &folder, "guide", "project", &long.join(" "));
    p.import(true);
    let all = p.texts().join("\n");
    for part in [
        "Tag the commit.",
        "Build the archive.",
        "Send it to the team.",
    ] {
        assert!(all.contains(part), "{part} is missing");
    }
    for part in &long {
        assert!(all.contains(part), "{part} is missing");
    }
    assert!(!all.contains('…'), "nothing is cut");
}

#[tokio::test]
async fn the_file_of_an_unknown_project_is_skipped_and_counted() {
    let p = Place::new();
    claude_file(
        &p.home(),
        "-Users-x-client-x",
        "api",
        "project",
        "The API base is https://client-x.example.",
    );
    claude_file(
        &p.home(),
        "-Users-x-client-x",
        "tone",
        "feedback",
        "Answer in short sentences.",
    );
    let r = p.import(true);
    assert_eq!((r.added, r.skipped), (1, 1));
    assert_eq!(p.texts(), ["Answer in short sentences."]);
}

#[tokio::test]
async fn an_edited_line_takes_the_place_of_the_old_one() {
    let p = Place::new();
    let file = p.proj("CLAUDE.md");
    write(
        &file,
        "- Run the tests with A.\n- Keep the changelog short.\n- Use tabs in Go files.\n",
    );
    assert_eq!(p.import(true).added, 3);
    // The person reworded one of them on the page: it is theirs.
    let c = shared(&p.rt).unwrap();
    let mine = p
        .live()
        .into_iter()
        .find(|m| m.text.contains("tabs"))
        .unwrap();
    let patch = MemoryPatch {
        text: Some("Use tabs in Go and C files.".into()),
        ..Default::default()
    };
    c.store.update(&mine.id, &patch, 5).unwrap();
    write(
        &file,
        "- Run the tests with B.\n- Keep the changelog short.\n",
    );
    assert_eq!(p.import(false).closed, 1);
    assert_eq!(p.live().len(), 3, "a check changes nothing");
    let r = p.import(true);
    assert_eq!((r.added, r.closed), (1, 1));
    let want = [
        "Keep the changelog short.",
        "Run the tests with B.",
        "Use tabs in Go and C files.",
    ];
    assert_eq!(p.texts(), want);
    // The line comes back as it was.
    write(
        &file,
        "- Run the tests with A.\n- Keep the changelog short.\n",
    );
    p.import(true);
    assert!(p.texts().contains(&"Run the tests with A.".to_string()));
    assert!(!p.texts().contains(&"Run the tests with B.".to_string()));
}

#[tokio::test]
async fn a_line_in_two_files_is_new_once_and_stays_deleted() {
    let p = Place::new();
    for f in ["CLAUDE.md", "AGENTS.md"] {
        write(&p.proj(f), "- Run cargo fmt before every commit.\n");
    }
    assert_eq!(p.import(false).by_origin.values().sum::<u32>(), 1);
    assert_eq!(p.import(true).added, 1);
    assert_eq!(p.import(false).by_origin.len(), 0);
    let c = shared(&p.rt).unwrap();
    c.store.delete(&p.live()[0].id).unwrap();
    assert_eq!(p.import(true).added, 0);
    assert!(p.live().is_empty());
}
