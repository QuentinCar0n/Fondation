//! Import (read only) and the encrypted backup file.

use std::path::Path;
use std::sync::Arc;

use fondation_auth::{AssetStore, HostIdentity};
use fondation_memory::{Kind, ListFilter, NewMemory, Status};
use fondation_protocol::{CommandEnvelope, OrchestrationCommand};
use fondation_providers::ProviderRegistry;
use fondation_store::FondationStore;

use super::{backup, import, shared};
use crate::FondationRuntime;

fn runtime(dir: &Path) -> Arc<FondationRuntime> {
    let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(&dir.join("db")).unwrap());
    let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
    FondationRuntime::new(id, store, assets, Arc::new(ProviderRegistry::default()), 0)
}

pub(super) fn write(p: &Path, text: &str) {
    std::fs::create_dir_all(p.parent().unwrap()).unwrap();
    std::fs::write(p, text).unwrap();
}

#[test]
fn frontmatter_and_bullets_parse() {
    let (fm, body) = import::frontmatter(
        "---\nname: reply-language\ndescription: d\nmetadata:\n  type: feedback\n---\n\nAnswer in French.\n\n**Why:** asked.\n",
    );
    assert_eq!(fm["name"], "reply-language");
    assert_eq!(fm["type"], "feedback");
    assert!(body.starts_with("Answer in French."));
    let b = import::bullets(
        "# T\n- Use cargo nextest for tests.\n* **Never** push to main directly.\n- short\ntext",
    );
    assert_eq!(
        b,
        vec![
            "Use cargo nextest for tests.",
            "Never push to main directly."
        ]
    );
    assert_eq!(
        import::claude_folder("/Users/q/Dev App/x_y"),
        "-Users-q-Dev-App-x-y"
    );
}

#[tokio::test]
async fn imports_claude_memory_and_project_files_once_and_never_writes_them() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(&dir.path().join("data"));
    let home = dir.path().join("home");
    let proj = dir.path().join("proj one");
    std::fs::create_dir_all(&proj).unwrap();
    rt.dispatch(CommandEnvelope {
        idempotency_key: "cp".into(),
        command: OrchestrationCommand::CreateProject {
            project_id: "prj_1".into(),
            name: "one".into(),
            root_path: proj.to_string_lossy().into(),
        },
    })
    .unwrap();
    let folder = import::claude_folder(&proj.to_string_lossy());
    let mem = home.join(".claude/projects").join(&folder).join("memory");
    write(&mem.join("MEMORY.md"), "- [x](x.md) index\n");
    write(
        &mem.join("lang.md"),
        "---\nname: reply-language\nmetadata:\n  type: feedback\n---\n\nAnswer in French, always.\n",
    );
    write(
        &mem.join("build.md"),
        "---\nname: build\nmetadata:\n  type: project\n---\n\nBuild with make release on this project.\n",
    );
    write(
        &mem.join("hr.md"),
        "---\nname: hr\nmetadata:\n  type: user\n---\n\nResting heart rate is 50.\n",
    );
    write(
        &home.join(".claude/CLAUDE.md"),
        "- Never use the em dash character anywhere.\n",
    );
    write(
        &proj.join("AGENTS.md"),
        "- Run cargo fmt before every commit.\n",
    );
    let before: Vec<_> = [
        mem.join("lang.md"),
        proj.join("AGENTS.md"),
        home.join(".claude/CLAUDE.md"),
    ]
    .iter()
    .map(|p| std::fs::read(p).unwrap())
    .collect();

    let preview = import::run_in(&rt, false, &[], &home).unwrap();
    assert_eq!(preview.added, 0);
    assert_eq!(preview.candidates.len(), 4, "{:?}", preview.candidates);
    assert_eq!(preview.refused, 1, "health stays out");
    let c = shared(&rt).unwrap();
    assert!(
        c.store.list(&ListFilter::default()).unwrap().is_empty(),
        "preview writes nothing"
    );

    let done = import::run_in(&rt, true, &[], &home).unwrap();
    assert_eq!(done.added, 4);
    let all = c.store.list(&ListFilter::default()).unwrap();
    let lang = all.iter().find(|m| m.text.contains("French")).unwrap();
    assert_eq!((lang.scope.as_str(), lang.kind), ("user", Kind::Procedural));
    assert_eq!(lang.source, "import:claude-memory");
    let build = all
        .iter()
        .find(|m| m.text.contains("make release"))
        .unwrap();
    assert_eq!(build.scope, "project:prj_1");
    assert!(
        all.iter()
            .any(|m| m.scope == "project:prj_1" && m.text.contains("cargo fmt"))
    );
    assert!(all.iter().all(|m| m.status == Status::Active));

    let again = import::run_in(&rt, true, &[], &home).unwrap();
    assert_eq!(again.added, 0);
    assert_eq!(again.already, 4);
    let after: Vec<_> = [
        mem.join("lang.md"),
        proj.join("AGENTS.md"),
        home.join(".claude/CLAUDE.md"),
    ]
    .iter()
    .map(|p| std::fs::read(p).unwrap())
    .collect();
    assert_eq!(before, after, "sources are never written");
}

#[test]
fn sealed_backup_round_trips_and_refuses_another_key() {
    let k1 = [7u8; 32];
    let k2 = [8u8; 32];
    let s = backup::seal(b"{\"memories\":[]}", &k1).unwrap();
    assert!(
        !String::from_utf8_lossy(&s).contains("memories"),
        "the file is not plain text"
    );
    assert_eq!(backup::open(&s, &k1).unwrap(), b"{\"memories\":[]}");
    assert!(backup::open(&s, &k2).is_err());
}

#[tokio::test]
async fn backup_file_restores_on_another_store() {
    let dir = tempfile::tempdir().unwrap();
    let repo = dir.path().join("repo");
    let a = runtime(&dir.path().join("a"));
    shared(&a)
        .unwrap()
        .write(NewMemory::new("user", Kind::Semantic, "Prefers dark mode."))
        .unwrap();
    backup::sync_repo(&a, &repo);
    let sealed = std::fs::read(repo.join(backup::FILE)).unwrap();
    assert!(!String::from_utf8_lossy(&sealed).contains("dark mode"));
    // Same data again: the file is not rewritten (no commit at every sync).
    backup::sync_repo(&a, &repo);
    assert_eq!(std::fs::read(repo.join(backup::FILE)).unwrap(), sealed);
    let b = runtime(&dir.path().join("b"));
    backup::sync_repo(&b, &repo);
    let got = shared(&b)
        .unwrap()
        .store
        .list(&ListFilter::default())
        .unwrap();
    assert_eq!(got.len(), 1);
    assert_eq!(got[0].text, "Prefers dark mode.");
}
