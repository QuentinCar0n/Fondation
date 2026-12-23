//! The cases of `CentralMemoryTests` and `ConversationMemoryTests`, then cases of the calls.

use serde_json::{Value, json};

use super::*;
use crate::logic::plan::CallPlan;
use crate::request::RequestMethod::{self, *};

const LIST: &str = r#"{"memories":[
  {"id":"m2","scope":"project:p1","kind":"procedural","text":"Run cargo test before commit","subject":"tests","source":"extraction",
   "status":"active","validFrom":1765706500000,"validTo":null,"supersededBy":null,"pinned":false,"createdAt":1765706500000,"updatedAt":1765706500000,"useCount":0},
  {"id":"m3","scope":"agent:b1","text":"Bot speaks briefly","source":"mcp","updatedAt":1},
  {"id":"m0","scope":"user","text":"Older","source":"user","updatedAt":9},
  {"id":"m4","scope":"user","text":"Newer","source":"","updatedAt":10},
  {"id":"m1","scope":"user","kind":"semantic","text":"Prefers French answers","subject":"language","source":"user",
   "status":"active","validFrom":1765706400000,"validTo":null,"supersededBy":null,"pinned":true,"createdAt":1,"updatedAt":1,"useCount":3}],
 "counts":{"active":5,"pending":2},
 "projects":{"p1":"Fondation"},
 "model":{"phase":{"state":"downloading","done":50,"total":200},"totalBytes":118346824},
 "config":{"inject":true,"budgetTokens":1500,"extract":false}}"#;

fn line(p: &CallPlan) -> (RequestMethod, &str) {
    (p.method, p.path.as_str())
}

fn body(p: &CallPlan) -> Value {
    serde_json::from_str(p.body.as_deref().unwrap_or("null")).unwrap()
}

#[test]
fn the_page_of_the_memories() {
    let m = central_memories(LIST.into()).unwrap();
    assert_eq!((m.active, m.pending, m.config.extract), (5, 2, false));
    assert_eq!(m.search.line, "Downloading the meaning model… 25%");
    assert!(m.search.downloading && !m.search.can_download && m.search.progress == Some(0.25));
    let groups: Vec<_> = m
        .groups
        .iter()
        .map(|g| (g.scope.as_str(), g.label.as_str()))
        .collect();
    assert_eq!(
        groups,
        [
            ("user", "You"),
            ("project:p1", "Project · Fondation"),
            ("agent:b1", "Agent")
        ]
    );
    let user: Vec<_> = m.groups[0].memories.iter().map(|m| m.id.as_str()).collect();
    assert_eq!(
        user,
        ["m1", "m4", "m0"],
        "the pinned first, then the newest"
    );
    let learned = &m.groups[1].memories[0];
    assert_eq!(
        (learned.source_label.as_str(), learned.history),
        ("Learned from a chat", false)
    );
    let agent = &m.groups[2].memories[0];
    assert_eq!(
        (agent.kind.as_str(), agent.source_label.as_str()),
        ("semantic", "Saved by an agent")
    );
    let label = |s: &str| central_memory_scope_label(s.into(), m.projects.clone());
    assert_eq!(
        (label("project:zz"), label("thread:t1")),
        ("Project".into(), "One chat".into())
    );
    assert_eq!(label("later:x"), "later:x");
    assert!(central_memories("no".into()).is_none());
}

#[test]
fn a_memory_that_cannot_be_read_empties_the_list() {
    let list = |v: Value| central_memory_list(json!({ "memories": v }).to_string());
    assert!(list(json!([{ "id": "a", "scope": "user", "text": "x" }, { "id": "b" }])).is_empty());
    let old = list(
        json!([{ "id": "a", "scope": "user", "text": "x", "status": "pending", "validTo": 5 }]),
    );
    assert!(old[0].pending && old[0].history);
}

#[test]
fn the_search_by_meaning_in_words() {
    let state = |phase: Value| {
        let model = json!({ "model": { "phase": phase, "totalBytes": 118_346_824 } });
        central_memory_state(model.to_string()).search.unwrap()
    };
    let on = state(json!({ "state": "ready" }));
    assert_eq!(
        (on.line.as_str(), on.can_download),
        ("Search by meaning is on, in every language.", false)
    );
    let missing = state(json!(null));
    assert!(missing.line.contains("118 MB") && missing.can_download);
    let failed = state(json!({ "state": "failed", "error": "offline" }));
    assert!(failed.line == "The model download failed: offline" && failed.can_download);
    assert_eq!(
        state(json!({ "state": "failed" })).line,
        "The model download failed."
    );
    assert!(!state(json!({ "state": "unavailable" })).can_download);
    assert_eq!(state(json!({ "state": "downloading" })).progress, None);
    let nothing = central_memory_state("{}".into());
    assert_eq!((nothing.config, nothing.search), (None, None));
}

#[test]
fn an_import_says_where_from() {
    let json =
        r#"{"byOrigin":{"claude-memory":4,"agents-md":2},"added":0,"already":7,"refused":1}"#;
    let r = central_memory_import(json.into()).unwrap();
    assert_eq!((r.total, r.already, r.refused), (6, 7, 1));
    assert!(r.origins.contains(&CentralMemoryOrigin {
        label: "Claude Code memory".into(),
        count: 4
    }));
}

#[test]
fn calls_of_the_memories() {
    use CentralMemoryCall::*;
    let plan = |c| central_memory_plan(c).unwrap();
    let query = |p: CallPlan| -> Vec<String> {
        p.query
            .into_iter()
            .map(|q| format!("{}={}", q.name, q.value))
            .collect()
    };
    let search = |q: &str| query(plan(Search { query: q.into() }));
    assert_eq!(search("  "), ["status=active", "limit=300"]);
    assert_eq!(search(" été "), ["status=active", "limit=300", "q=été"]);
    let add = |text: &str| {
        central_memory_plan(Add {
            text: text.into(),
            scope: "user".into(),
            pinned: true,
        })
    };
    assert!(add(" \n").is_none());
    assert_eq!(
        body(&add(" x ").unwrap()),
        json!({ "scope": "user", "text": "x", "pinned": true })
    );
    let edit = |text: &str| {
        central_memory_plan(Edit {
            id: "m".into(),
            text: text.into(),
            current: "x".into(),
        })
    };
    assert!(edit(" x ").is_none() && edit("").is_none());
    let p = edit("y").unwrap();
    assert_eq!(
        (line(&p), body(&p), p.timeout_ms),
        ((Patch, "/api/memories/m"), json!({ "text": "y" }), 60_000)
    );
    let p = plan(Approve { id: "m".into() });
    assert_eq!(
        (line(&p), body(&p)),
        ((Post, "/api/memories/m/approve"), json!({}))
    );
    assert_eq!(body(&plan(ApplyImport)), json!({ "apply": true }));
    let error = |c, status, b: &str| central_memory_error(c, status, b.into());
    let refused = r#"{"error":"too long"}"#;
    let new = || Add {
        text: "x".into(),
        scope: "user".into(),
        pinned: false,
    };
    assert_eq!(error(new(), 400, refused).as_deref(), Some("too long"));
    assert_eq!(
        error(new(), 0, "").as_deref(),
        Some("The memory could not be saved.")
    );
    assert_eq!(error(new(), 200, ""), None);
    let pin = Pin {
        id: "m".into(),
        pinned: true,
    };
    assert_eq!(
        error(pin, 400, refused).as_deref(),
        Some("The memory could not be changed.")
    );
    assert_eq!(error(Pending, 0, ""), None);
}

// ---- Backup ----

const BACKUP: &str = r#"{"config":{"enabled":true,"remoteUrl":"https://github.com/me/fondation-memory.git","repoFullName":"me/fondation-memory",
 "webUrl":"https://github.com/me/fondation-memory","visibilityChecked":true,"branch":"main","intervalMinutes":5,
 "includeJson":false,"excludeSensitiveConnectors":true,"excludedProjects":[],"excludedThreads":["t_1"],
 "agentMemory":true,"injectMemory":false},
 "state":{"lastSyncMs":1765706400000,"lastPushMs":1765706400000,"lastAttemptMs":1765706400000,"lastCommit":"abc",
  "lastError":null,"offline":false,"pendingCommits":0,"threadsInBackup":3,"lastBackupThreads":1,"importedExistingAtMs":null},
 "dirtyThreads":0,"repoReady":true,"localPath":"/tmp/x","defaultRepoName":"fondation-memory",
 "github":{"signedIn":true,"login":"me","fallback":{"kind":"gh"}},
 "accessLog":[{"atMs":1765706400000,"threadId":"t_2","tool":"memory_search","detail":"zstd","results":2}]}"#;

const PUSHED: i64 = 1_765_706_400_000;

fn backup() -> MemoryBackup {
    memory_backup(200, BACKUP.into()).unwrap()
}

#[test]
fn the_state_of_the_backup() {
    let b = backup();
    assert_eq!(
        (b.config.interval_minutes, b.state.threads_in_backup),
        (5, 3)
    );
    assert_eq!(
        (b.github.login.as_deref(), b.config.excluded_threads.len()),
        (Some("me"), 1)
    );
    assert!(memory_backup(500, BACKUP.into()).is_none());
    let log = memory_access_line(b.access_log[0].clone(), PUSHED + 200_000);
    assert_eq!(log.text, "memory_search · 2 results · 3 min. ago");
    assert_eq!(log.symbol, "magnifyingglass");
}

#[test]
fn the_line_of_the_backup() {
    use MemoryBackupTone::*;
    let line = |f: fn(&mut MemoryBackup), busy: Option<&str>, now| {
        let mut b = backup();
        f(&mut b);
        let l = memory_backup_line(Some(b), busy.map(Into::into), now);
        (l.text, l.tone)
    };
    let is = |s: &str, tone| (s.to_string(), tone);
    assert_eq!(memory_backup_line(None, None, 0).text, "Loading…");
    assert_eq!(
        line(|_| (), None, PUSHED + 44_000),
        is("Backed up just now", Ok)
    );
    for (s, text) in [
        (50, "50 sec."),
        (180, "3 min."),
        (7_200, "2 hr."),
        (86_400, "1 day"),
        (3 * 86_400, "3 days"),
        (15 * 86_400, "2 wk."),
        (65 * 86_400, "2 mo."),
        (800 * 86_400, "2 yr."),
    ] {
        assert_eq!(
            line(|_| (), None, PUSHED + s * 1000).0,
            format!("Backed up {text} ago")
        );
    }
    let offline: fn(&mut MemoryBackup) = |b| {
        b.state.offline = true;
        b.state.pending_commits = 2;
    };
    assert_eq!(
        line(offline, None, PUSHED),
        is("2 commits waiting for the network", Pending)
    );
    assert_eq!(
        line(offline, Some("Backing up…"), PUSHED),
        is("Backing up…", Pending)
    );
    let failed: fn(&mut MemoryBackup) = |b| b.state.last_error = Some("x".into());
    assert_eq!(line(failed, None, PUSHED), is("Last backup failed", Failed));
    let first: fn(&mut MemoryBackup) =
        |b| (b.state.last_push_ms, b.state.last_sync_ms) = (None, None);
    assert_eq!(
        line(first, None, PUSHED),
        is("Waiting for the first backup", Pending)
    );
    assert_eq!(
        line(|b| b.config.enabled = false, Some("x"), PUSHED),
        is("Not set up", Idle)
    );
}

#[test]
fn calls_of_the_backup() {
    use MemoryBackupCall::*;
    let p = memory_backup_plan(ConnectRemote {
        url: "git@host:me/m.git".into(),
    });
    assert_eq!(
        (line(&p), p.timeout_ms),
        ((Post, "/api/memory/connect"), 300_000)
    );
    assert_eq!(body(&p), json!({ "remoteUrl": "git@host:me/m.git" }));
    assert_eq!(
        memory_backup_busy_label(BackUpNow).as_deref(),
        Some("Backing up…")
    );
    assert_eq!(memory_backup_busy_label(Read), None);
    let p = memory_backup_plan(SetExcludedThreads { thread_ids: vec![] });
    assert_eq!(
        (line(&p), body(&p)),
        (
            (Put, "/api/memory/config"),
            json!({ "excludedThreads": [] })
        )
    );
    let p = memory_backup_plan(ExcludeThread {
        thread_id: "t_1".into(),
        excluded: true,
    });
    assert_eq!(
        (line(&p), p.timeout_ms),
        ((Post, "/api/memory/threads/t_1/exclude"), 90_000)
    );
    let p = memory_backup_plan(SaveProjectMemory {
        project_id: "p".into(),
        text: "x".into(),
    });
    assert_eq!(line(&p), (Put, "/api/memory/projects/p/memory"));
}

#[test]
fn answers_of_the_backup() {
    let ok = memory_backup_answer(200, BACKUP.into());
    assert!(ok.backup.is_some() && ok.error.is_none() && !ok.refresh);
    let warned = BACKUP.replacen('{', r#"{"syncError":"no push","#, 1);
    assert_eq!(
        memory_backup_answer(200, warned).error.as_deref(),
        Some("no push")
    );
    let text = |status, b: &str| memory_backup_answer(status, b.into()).error.unwrap();
    assert_eq!(text(0, ""), "The server could not be reached.");
    assert_eq!(
        text(409, r#"{"error":"public repository"}"#),
        "public repository"
    );
    assert_eq!(text(200, "{}"), "The request failed.");
    let repos = r#"{"repos":[{"fullName":"me/a","private":true,"webUrl":"u"},{"x":1},{"fullName":"me/b"}]}"#;
    let repos: Vec<_> = memory_repositories(repos.into())
        .into_iter()
        .map(|r| (r.full_name, r.is_private))
        .collect();
    assert_eq!(repos, [("me/a".into(), true), ("me/b".into(), false)]);
    assert_eq!(
        project_memory(200, r#"{"text":"x","path":"/p"}"#.into())
            .unwrap()
            .path
            .as_deref(),
        Some("/p")
    );
    assert_eq!(project_memory(404, "{}".into()), None);
}
