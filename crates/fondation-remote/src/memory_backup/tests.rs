//! Conversation backup against local bare repositories (never GitHub): incremental sync, rebase
//! when another machine pushed, offline catch-up, secret masking end to end, and the
//! `fondation-memory` MCP tools.

use std::path::Path;
use std::process::Command;
use std::sync::Arc;

use fondation_orchestrator::Decision;
use fondation_protocol::{
    DomainEvent, InteractionMode, Project, RunState, RuntimeMode, ThreadSummary, TurnItem,
    TurnItemKind,
};
use fondation_store::FondationStore;
use serde_json::{Value, json};

use super::*;

const T0: i64 = 1_765_706_400_000;

fn project() -> Project {
    Project {
        id: "p1".into(),
        name: "Fondation Ultra".into(),
        monogram: "FU".into(),
        root_path: "/tmp/fu".into(),
        default_branch: Some("main".into()),
        default_runtime_mode: RuntimeMode::Auto,
        default_provider_instance_id: "replay".into(),
        default_model_id: None,
        setup_script: None,
        auto_pull: false,
        updated_at_ms: T0,
    }
}

fn thread(id: &str, title: &str) -> ThreadSummary {
    ThreadSummary {
        id: id.into(),
        project_id: "p1".into(),
        parent_thread_id: None,
        link_origin: None,
        title: title.into(),
        branch: Some("main".into()),
        worktree_path: None,
        provider_instance_id: "replay".into(),
        model_id: Some("replay-v1".into()),
        provider_session_id: None,
        runtime_mode: RuntimeMode::Auto,
        interaction_mode: InteractionMode::Default,
        run_state: RunState::Idle,
        settled_at_ms: None,
        snoozed_until_ms: None,
        pinned: false,
        group_name: None,
        is_side_chat: false,
        queued_turns: 0,
        pin_order: None,
        active_order: None,
        auto_settle_disabled_at_ms: None,
        user_unsettled_at_ms: None,
        archived_at_ms: None,
        last_seq: 0,
        pending_approvals: 0,
        pending_request_kind: None,
        request_expired: false,
        mode: Default::default(),
        diff_added: 0,
        diff_removed: 0,
        updated_at_ms: T0,
    }
}

fn item(thread_id: &str, ord: u64, kind: TurnItemKind) -> TurnItem {
    TurnItem {
        id: format!("{thread_id}_i{ord}"),
        thread_id: thread_id.into(),
        run_id: "r1".into(),
        ordinal: ord,
        created_at_ms: T0 + ord as i64 * 1000,
        updated_at_ms: T0 + ord as i64 * 1000,
        kind,
    }
}

fn user(t: &str, ord: u64, text: &str) -> TurnItem {
    item(
        t,
        ord,
        TurnItemKind::UserMessage {
            text: text.into(),
            attachments: vec![],
            is_steer: false,
            sender: None,
        },
    )
}

fn assistant(t: &str, ord: u64, text: &str) -> TurnItem {
    item(
        t,
        ord,
        TurnItemKind::AssistantMessage {
            text: text.into(),
            streaming: false,
        },
    )
}

fn commit(store: &FondationStore, key: &str, events: Vec<DomainEvent>) {
    let d = Decision {
        events,
        effects: vec![],
        affected_thread_id: None,
    };
    store.commit_decision(key, &d, T0).unwrap();
}

fn git(dir: &Path, args: &[&str]) -> String {
    let o = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(args)
        .output()
        .unwrap();
    assert!(
        o.status.success(),
        "git {args:?}: {}",
        String::from_utf8_lossy(&o.stderr)
    );
    String::from_utf8_lossy(&o.stdout).trim().to_string()
}

fn bare(dir: &Path) -> std::path::PathBuf {
    let b = dir.join("remote.git");
    let o = Command::new("git")
        .args(["init", "--bare", "--quiet", "-b", "main"])
        .arg(&b)
        .output()
        .unwrap();
    assert!(o.status.success());
    b
}

/// A store with project p1 and one thread, backup configured on `remote`.
fn setup(dir: &Path, remote: &Path) -> (Arc<FondationStore>, Arc<MemoryBackup>) {
    std::fs::create_dir_all(dir).unwrap();
    let store = Arc::new(FondationStore::open(dir).unwrap());
    commit(
        &store,
        "proj",
        vec![DomainEvent::ProjectUpserted(project())],
    );
    let svc = MemoryBackup::new(Arc::clone(&store), dir.join("memory-backup"));
    svc.save_config(&BackupConfig {
        enabled: true,
        remote_url: remote.display().to_string(),
        ..Default::default()
    });
    (store, svc)
}

fn add_thread(
    store: &FondationStore,
    svc: &MemoryBackup,
    id: &str,
    title: &str,
    items: Vec<TurnItem>,
) {
    let mut ev = vec![DomainEvent::ThreadUpserted(thread(id, title))];
    ev.extend(items.into_iter().map(DomainEvent::TurnItemUpserted));
    commit(store, &format!("{id}_{}", uuid::Uuid::now_v7()), ev);
    svc.mark_dirty(id);
}

fn remote_file(remote: &Path, path: &str) -> String {
    git(remote, &["show", &format!("main:{path}")])
}

fn remote_files(remote: &Path) -> Vec<String> {
    git(remote, &["ls-tree", "-r", "--name-only", "main"])
        .lines()
        .map(String::from)
        .collect()
}

#[test]
fn incremental_sync_writes_only_changed_threads() {
    let tmp = tempfile::tempdir().unwrap();
    let remote = bare(tmp.path());
    let (store, svc) = setup(&tmp.path().join("a"), &remote);
    add_thread(
        &store,
        &svc,
        "thr_a1",
        "Fix login",
        vec![
            user("thr_a1", 1, "Fix the login flow"),
            assistant("thr_a1", 2, "Done, the redirect was wrong."),
        ],
    );
    add_thread(
        &store,
        &svc,
        "thr_b2",
        "Ship release",
        vec![
            user("thr_b2", 1, "Ship 1.2"),
            assistant("thr_b2", 2, "Tagged v1.2."),
        ],
    );

    let r = svc
        .sync_blocking(SyncMode::Incremental, &Auth::default())
        .unwrap();
    assert_eq!(r.threads_written, 2);
    assert!(r.pushed);
    assert_eq!(r.pending_commits, 0);
    let files = remote_files(&remote);
    assert!(
        files.contains(&"INDEX.md".to_string()) && files.contains(&"index.json".to_string()),
        "{files:?}"
    );
    let a = files
        .iter()
        .find(|f| f.ends_with("-fix-login-thra1.md") || f.contains("fix-login"))
        .unwrap()
        .clone();
    assert!(
        a.starts_with("threads/fondation-ultra/2025-12/2025-12-14-fix-login-"),
        "{a}"
    );
    assert_eq!(
        git(&remote, &["log", "-1", "--format=%s", "main"]),
        "Backup 2 threads"
    );
    assert_eq!(
        git(&remote, &["log", "-1", "--format=%an <%ae>", "main"]),
        "Fondation <backup@fondation.local>"
    );

    // Nothing dirty: no new commit.
    let head = git(&remote, &["rev-parse", "main"]);
    let r = svc
        .sync_blocking(SyncMode::Incremental, &Auth::default())
        .unwrap();
    assert_eq!(r.threads_written, 0);
    assert_eq!(git(&remote, &["rev-parse", "main"]), head);

    // One more message in one thread: one file (plus the index when its metadata moved) changes.
    commit(
        &store,
        "more",
        vec![DomainEvent::TurnItemUpserted(user(
            "thr_a1",
            3,
            "Also add a test",
        ))],
    );
    svc.mark_dirty("thr_a1");
    let r = svc
        .sync_blocking(SyncMode::Incremental, &Auth::default())
        .unwrap();
    assert_eq!(r.threads_written, 1);
    assert_eq!(
        git(&remote, &["log", "-1", "--format=%s", "main"]),
        "Backup 1 thread"
    );
    let changed = git(&remote, &["diff", "--name-only", &head, "main"]);
    assert!(
        changed
            .lines()
            .all(|l| l == a || l == "index.json" || l == "INDEX.md"),
        "{changed}"
    );
    assert!(remote_file(&remote, &a).contains("Also add a test"));
}

#[test]
fn secrets_never_reach_the_remote() {
    let tmp = tempfile::tempdir().unwrap();
    let remote = bare(tmp.path());
    let (store, svc) = setup(&tmp.path().join("a"), &remote);
    add_thread(
        &store,
        &svc,
        "thr_s1",
        "Deploy keys",
        vec![
            user(
                "thr_s1",
                1,
                "Use OPENAI_API_KEY=sk-proj-abcDEF1234567890abcdef1234 and AKIAIOSFODNN7EXAMPLE",
            ),
            item(
                "thr_s1",
                2,
                TurnItemKind::CommandExecution {
                    command_id: "c".into(),
                    command: "curl -H 'Authorization: Bearer abcdefgh12345678' https://api".into(),
                    cwd: None,
                    exit_code: Some(0),
                    duration_ms: Some(10),
                    background: false,
                },
            ),
            item(
                "thr_s1",
                3,
                TurnItemKind::DynamicTool {
                    name: "health_summary".into(),
                    summary: "Resting HR 52 bpm".into(),
                    status: "completed".into(),
                    server: Some("fondation-device".into()),
                    app_html: None,
                },
            ),
            assistant(
                "thr_s1",
                4,
                "Pushed with ghp_1234567890abcdefghijABCDEFGHIJ123456.\n-----BEGIN RSA PRIVATE KEY-----\nMIIEow\n-----END RSA PRIVATE KEY-----",
            ),
        ],
    );
    svc.sync_blocking(SyncMode::Incremental, &Auth::default())
        .unwrap();
    let all = git(&remote, &["log", "-p", "--all"]);
    for leak in [
        "sk-proj-abc",
        "AKIAIOSFODNN7EXAMPLE",
        "abcdefgh12345678",
        "Resting HR",
        "ghp_1234",
        "MIIEow",
    ] {
        assert!(!all.contains(leak), "{leak} reached the remote");
    }
    assert!(all.contains("[REDACTED]"));
}

#[test]
fn rebase_when_another_machine_pushed() {
    let tmp = tempfile::tempdir().unwrap();
    let remote = bare(tmp.path());
    let (sa, a) = setup(&tmp.path().join("a"), &remote);
    let (sb, b) = setup(&tmp.path().join("b"), &remote);
    // B cloned the remote before A pushed; A pushes first.
    Repo::ensure(
        &b.repo_dir(),
        &remote.display().to_string(),
        "main",
        &Auth::default(),
    )
    .unwrap();
    add_thread(
        &sa,
        &a,
        "thr_mac",
        "On the Mac",
        vec![user("thr_mac", 1, "hello from the mac")],
    );
    a.sync_blocking(SyncMode::Incremental, &Auth::default())
        .unwrap();
    // B's own commit diverges from A's: the sync rebases on it and pushes.
    add_thread(
        &sb,
        &b,
        "thr_vps",
        "On the VPS",
        vec![user("thr_vps", 1, "hello from the vps")],
    );
    // The same thread written on both sides: the local copy wins, the sync does not fail.
    add_thread(
        &sb,
        &b,
        "thr_mac",
        "On the Mac",
        vec![user("thr_mac", 1, "hello from the mac, edited on the vps")],
    );
    let r = b
        .sync_blocking(SyncMode::Incremental, &Auth::default())
        .unwrap();
    assert!(r.pushed, "{r:?}");
    assert!(r.remote_changes);
    let files = remote_files(&remote);
    assert!(
        files.iter().any(|f| f.contains("on-the-mac"))
            && files.iter().any(|f| f.contains("on-the-vps")),
        "{files:?}"
    );
    let idx: Value = serde_json::from_str(&remote_file(&remote, "index.json")).unwrap();
    assert_eq!(idx["threads"].as_array().unwrap().len(), 2, "{idx}");
    let mac = files.iter().find(|f| f.contains("on-the-mac")).unwrap();
    assert!(remote_file(&remote, mac).contains("edited on the vps"));
    // History is linear (rebase, no merge commit).
    assert_eq!(
        git(&remote, &["rev-list", "--merges", "--count", "main"]),
        "0"
    );
    // A catches up on its next sync.
    let r = a
        .sync_blocking(SyncMode::Incremental, &Auth::default())
        .unwrap();
    assert!(r.remote_changes || r.pending_commits == 0);
    assert!(a.threads().iter().any(|m| m.id == "thr_vps"));
}

#[test]
fn offline_commits_wait_and_catch_up() {
    let tmp = tempfile::tempdir().unwrap();
    let remote = bare(tmp.path());
    let (store, svc) = setup(&tmp.path().join("a"), &remote);
    add_thread(
        &store,
        &svc,
        "thr_o1",
        "First",
        vec![user("thr_o1", 1, "one")],
    );
    svc.sync_blocking(SyncMode::Incremental, &Auth::default())
        .unwrap();

    // The remote disappears (no network).
    let away = tmp.path().join("away.git");
    std::fs::rename(&remote, &away).unwrap();
    add_thread(
        &store,
        &svc,
        "thr_o2",
        "Second",
        vec![user("thr_o2", 1, "two")],
    );
    let r = svc
        .sync_blocking(SyncMode::Incremental, &Auth::default())
        .unwrap();
    assert!(r.offline && !r.pushed);
    assert_eq!(r.pending_commits, 1);
    let st = svc.state();
    assert!(st.offline);
    assert_eq!(st.pending_commits, 1);
    assert!(st.last_error.unwrap().starts_with("Offline."));
    add_thread(
        &store,
        &svc,
        "thr_o3",
        "Third",
        vec![user("thr_o3", 1, "three")],
    );
    let r = svc
        .sync_blocking(SyncMode::Incremental, &Auth::default())
        .unwrap();
    assert_eq!(r.pending_commits, 2);

    // Back online: everything goes out in one push.
    std::fs::rename(&away, &remote).unwrap();
    let r = svc
        .sync_blocking(SyncMode::Incremental, &Auth::default())
        .unwrap();
    assert!(r.pushed && !r.offline);
    assert_eq!(r.pending_commits, 0);
    assert!(svc.state().last_error.is_none());
    assert_eq!(
        remote_files(&remote)
            .iter()
            .filter(|f| f.starts_with("threads/"))
            .count(),
        3
    );
}

#[test]
fn excluded_thread_and_project_leave_the_backup() {
    let tmp = tempfile::tempdir().unwrap();
    let remote = bare(tmp.path());
    let (store, svc) = setup(&tmp.path().join("a"), &remote);
    add_thread(
        &store,
        &svc,
        "thr_x1",
        "Private chat",
        vec![user("thr_x1", 1, "keep me out")],
    );
    add_thread(
        &store,
        &svc,
        "thr_x2",
        "Public chat",
        vec![user("thr_x2", 1, "fine")],
    );
    svc.sync_blocking(SyncMode::Incremental, &Auth::default())
        .unwrap();
    assert_eq!(svc.threads().len(), 2);
    let mut c = svc.config();
    c.excluded_threads.push("thr_x1".into());
    svc.save_config(&c);
    svc.mark_dirty("thr_x1");
    svc.sync_blocking(SyncMode::Incremental, &Auth::default())
        .unwrap();
    let files = remote_files(&remote);
    assert!(
        !files.iter().any(|f| f.contains("private-chat")),
        "{files:?}"
    );
    // A whole project.
    let mut c = svc.config();
    c.excluded_projects.push("p1".into());
    svc.save_config(&c);
    svc.sync_blocking(SyncMode::All, &Auth::default()).unwrap();
    assert!(
        !remote_files(&remote)
            .iter()
            .any(|f| f.starts_with("threads/"))
    );
    assert!(svc.state().imported_existing_at_ms.is_some());
}

async fn call(svc: &Arc<MemoryBackup>, id: u64, method: &str, params: Value) -> Value {
    mcp::rpc(
        svc,
        "thr_caller",
        json!({ "jsonrpc": "2.0", "id": id, "method": method, "params": params }),
    )
    .await
    .unwrap()
}

fn tool_text(v: &Value) -> String {
    v["result"]["content"][0]["text"]
        .as_str()
        .unwrap()
        .to_string()
}

#[tokio::test]
async fn memory_mcp_tools() {
    let tmp = tempfile::tempdir().unwrap();
    let remote = bare(tmp.path());
    let (store, svc) = setup(&tmp.path().join("a"), &remote);
    add_thread(
        &store,
        &svc,
        "thr_m1",
        "Postgres migration",
        vec![
            user("thr_m1", 1, "Why did we pick zstd for the event log?"),
            assistant(
                "thr_m1",
                2,
                "Because zstd level 3 halves the database with no measurable latency.",
            ),
        ],
    );
    add_thread(
        &store,
        &svc,
        "thr_m2",
        "Theme work",
        vec![user("thr_m2", 1, "Make the Liquid Glass sidebar lighter")],
    );
    svc.sync_blocking(SyncMode::Incremental, &Auth::default())
        .unwrap();

    let init = call(
        &svc,
        1,
        "initialize",
        json!({ "protocolVersion": "2025-06-18" }),
    )
    .await;
    assert_eq!(init["result"]["serverInfo"]["name"], "fondation-memory");
    let tools = call(&svc, 2, "tools/list", json!({})).await;
    let names: Vec<&str> = tools["result"]["tools"]
        .as_array()
        .unwrap()
        .iter()
        .map(|t| t["name"].as_str().unwrap())
        .collect();
    assert_eq!(
        names,
        [
            "memory_search",
            "memory_get",
            "memory_recent",
            "memory_note",
            "memory_recall",
            "memory_remember",
            "memory_forget"
        ]
    );

    let s = call(
        &svc,
        3,
        "tools/call",
        json!({ "name": "memory_search", "arguments": { "query": "zstd latency" } }),
    )
    .await;
    assert_eq!(s["result"]["isError"], false, "{s}");
    let hits: Value = serde_json::from_str(&tool_text(&s)).unwrap();
    let first = &hits["hits"][0];
    assert_eq!(first["threadId"], "thr_m1");
    assert_eq!(first["title"], "Postgres migration");
    assert_eq!(first["date"], "2025-12-14");
    assert_eq!(first["link"], "fondation://thread/thr_m1");
    assert!(
        first["snippet"].as_str().unwrap().contains("zstd"),
        "{first}"
    );

    let filtered = call(
        &svc,
        4,
        "tools/call",
        json!({ "name": "memory_search", "arguments": { "query": "zstd", "project": "Other" } }),
    )
    .await;
    let none: Value = serde_json::from_str(&tool_text(&filtered)).unwrap();
    assert!(none["hits"].as_array().unwrap().is_empty());

    let g = call(
        &svc,
        5,
        "tools/call",
        json!({ "name": "memory_get", "arguments": { "thread_id": "thr_m1" } }),
    )
    .await;
    assert!(tool_text(&g).contains("halves the database"));
    let bad = call(
        &svc,
        6,
        "tools/call",
        json!({ "name": "memory_get", "arguments": { "path": "../../etc/passwd" } }),
    )
    .await;
    assert_eq!(bad["result"]["isError"], true);

    let r = call(
        &svc,
        7,
        "tools/call",
        json!({ "name": "memory_recent", "arguments": { "n": 1 } }),
    )
    .await;
    let recent: Value = serde_json::from_str(&tool_text(&r)).unwrap();
    assert_eq!(recent["threads"].as_array().unwrap().len(), 1);

    let n = call(&svc, 8, "tools/call", json!({ "name": "memory_note", "arguments": { "title": "DB choice", "text": "SQLite + zstd. token=ghp_1234567890abcdefghijABCDEFGHIJ123456" } })).await;
    assert_eq!(n["result"]["isError"], false, "{n}");
    svc.sync_blocking(SyncMode::Incremental, &Auth::default())
        .unwrap();
    let note = remote_files(&remote)
        .into_iter()
        .find(|f| f.starts_with("notes/"))
        .unwrap();
    let body = remote_file(&remote, &note);
    assert!(body.starts_with("# DB choice"));
    assert!(!body.contains("ghp_1234"));
    // The note is searchable.
    let s = call(
        &svc,
        9,
        "tools/call",
        json!({ "name": "memory_search", "arguments": { "query": "SQLite" } }),
    )
    .await;
    assert!(tool_text(&s).contains("\"kind\": \"note\""), "{s}");

    let log = svc.access_log();
    assert!(
        log.iter().any(|e| e.tool == "memory_search"
            && e.detail.contains("zstd latency")
            && e.results >= 1)
    );
    assert!(
        log.iter()
            .any(|e| e.tool == "memory_get" && e.thread_id == "thr_caller")
    );

    // Memory for agents off: tools answer with an error.
    let mut c = svc.config();
    c.agent_memory = false;
    svc.save_config(&c);
    let off = call(
        &svc,
        10,
        "tools/call",
        json!({ "name": "memory_recent", "arguments": {} }),
    )
    .await;
    assert_eq!(off["result"]["isError"], true);
}

#[test]
fn project_memory_file_round_trips_masked() {
    let tmp = tempfile::tempdir().unwrap();
    let remote = bare(tmp.path());
    let (_store, svc) = setup(&tmp.path().join("a"), &remote);
    svc.sync_blocking(SyncMode::Incremental, &Auth::default())
        .unwrap();
    svc.write_project_memory(
        "Fondation Ultra",
        "- Daemon port 50338\n- password: hunter2-long",
    )
    .unwrap();
    let text = svc.read_project_memory("Fondation Ultra");
    assert!(text.contains("Daemon port 50338"));
    assert!(!text.contains("hunter2"));
    svc.sync_blocking(SyncMode::Incremental, &Auth::default())
        .unwrap();
    assert!(remote_files(&remote).contains(&"projects/fondation-ultra/MEMORY.md".to_string()));
}
