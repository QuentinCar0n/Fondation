//! The central memory (#15) through the real `fondationd` binary and its HTTP API, on a made-up
//! home folder: files as Claude Code, Codex, Fondation and its bots write them are imported and
//! never written, and a chat still hears of a corrected memory after the daemon restarted.

#![cfg(unix)]

use std::collections::BTreeMap;
use std::net::TcpListener;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, SystemTime};

use serde_json::{Value, json};

/// Keeps the prompt of each turn, one JSON string a line, and answers.
const FAKE_CLAUDE: &str = r#"#!/usr/bin/env python3
import json, os, sys
if "--input-format" in sys.argv:
    said = json.loads(sys.stdin.readline())["message"]["content"]
    with open(os.path.join(os.environ["HOME"], "prompts"), "a") as f:
        f.write(json.dumps(json.dumps(said)) + "\n")
print(json.dumps({"type": "system", "subtype": "init", "session_id": "s1"}))
print(json.dumps({"type": "assistant", "message": {"content": [{"type": "text", "text": "Noted."}]}, "session_id": "s1"}))
print(json.dumps({"type": "result", "subtype": "success", "result": "Noted.", "session_id": "s1"}))
"#;

struct Home {
    dir: tempfile::TempDir,
    port: u16,
    daemon: Option<Child>,
    http: reqwest::Client,
}

impl Drop for Home {
    fn drop(&mut self) {
        self.stop();
    }
}

impl Home {
    async fn new() -> Self {
        let dir = tempfile::tempdir().unwrap();
        let bin = dir.path().join("bin");
        std::fs::create_dir_all(&bin).unwrap();
        std::fs::write(bin.join("claude"), FAKE_CLAUDE).unwrap();
        let run = std::fs::Permissions::from_mode(0o755);
        std::fs::set_permissions(bin.join("claude"), run).unwrap();
        let free = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = free.local_addr().unwrap().port();
        drop(free);
        let mut home = Self {
            dir,
            port,
            daemon: None,
            http: (reqwest::Client::builder().timeout(Duration::from_secs(20)))
                .build()
                .unwrap(),
        };
        home.start().await;
        home.call("PUT", "/api/memories/config", json!({ "extract": false }))
            .await;
        home
    }

    fn path(&self, name: &str) -> PathBuf {
        self.dir.path().join(name)
    }

    fn write(&self, name: &str, text: &str) {
        let p = self.path(name);
        std::fs::create_dir_all(p.parent().unwrap()).unwrap();
        std::fs::write(p, text).unwrap();
    }

    async fn start(&mut self) {
        let path = std::env::var("PATH").unwrap_or_default();
        let child = Command::new(env!("CARGO_BIN_EXE_fondationd"))
            .arg("--data-dir")
            .arg(self.path("data"))
            .args(["up", "--port", &self.port.to_string()])
            .env("HOME", self.dir.path())
            .env("PATH", format!("{}:{path}", self.path("bin").display()))
            .env("FONDATION_BOTS_ROOT", self.path("bots"))
            .env("FONDATION_DIRECT_DISABLED", "1")
            .env("FONDATION_MODEL_MANIFEST_REFRESH", "0")
            // The meaning model stays where it is: nothing is downloaded.
            .env("HTTPS_PROXY", "http://127.0.0.1:9")
            .env_remove("CLAUDE_CONFIG_DIR")
            .stdout(Stdio::null())
            .stderr(std::fs::File::create(self.path("daemon.log")).unwrap())
            .spawn()
            .expect("spawn fondationd");
        let daemon = self.daemon.insert(child);
        let token = self.dir.path().join("data/api-token");
        let url = format!("http://127.0.0.1:{}/api/shell", self.port);
        for _ in 0..800 {
            tokio::time::sleep(Duration::from_millis(25)).await;
            if let Some(status) = daemon.try_wait().unwrap() {
                let log = std::fs::read_to_string(self.dir.path().join("daemon.log")).unwrap();
                panic!("the daemon ended ({status}): {log}");
            }
            let shell = self.http.get(&url).send().await;
            if shell.is_ok_and(|r| r.status().is_success()) && token.exists() {
                return;
            }
        }
        panic!("the daemon never became ready");
    }

    fn stop(&mut self) {
        if let Some(mut c) = self.daemon.take() {
            let _ = c.kill();
            let _ = c.wait();
        }
    }

    fn url(&self, path: &str) -> String {
        format!("http://127.0.0.1:{}{path}", self.port)
    }

    async fn call(&self, method: &str, path: &str, body: Value) -> Value {
        let token = std::fs::read_to_string(self.path("data/api-token")).unwrap();
        let method = reqwest::Method::from_bytes(method.as_bytes()).unwrap();
        let mut req = (self.http.request(method, self.url(path))).bearer_auth(token.trim());
        if !body.is_null() {
            req = req.json(&body);
        }
        let r = req.send().await.unwrap();
        let status = r.status();
        let text = r.text().await.unwrap();
        assert!(status.is_success(), "{path}: {status} {text}");
        serde_json::from_str(&text).unwrap_or(Value::Null)
    }

    async fn dispatch(&self, command: Value) {
        let body =
            json!({ "idempotency_key": format!("k_{}", uuid::Uuid::new_v4()), "command": command });
        self.call("POST", "/api/dispatch", body).await;
    }

    async fn project(&self) {
        std::fs::create_dir_all(self.path("dev/web_shop")).unwrap();
        self.dispatch(json!({ "type": "create_project", "project_id": "prj_shop",
            "name": "Web Shop", "root_path": self.path("dev/web_shop") }))
            .await;
    }

    async fn import(&self, apply: bool) -> Value {
        self.call("POST", "/api/memories/import", json!({ "apply": apply }))
            .await
    }

    /// The live memories, each as `scope kind source: text`.
    async fn memories(&self) -> Vec<String> {
        let v = self
            .call("GET", "/api/memories?status=active", Value::Null)
            .await;
        let mut out: Vec<String> = (v["memories"].as_array().unwrap().iter())
            .map(|m| {
                let s = |k: &str| m[k].as_str().unwrap();
                let scope = s("scope").split(':').next().unwrap();
                format!("{scope} {} {}: {}", s("kind"), s("source"), s("text"))
            })
            .collect();
        out.sort();
        out
    }

    /// Runs a turn and gives the prompt the agent got, `n` counting from 1.
    async fn turn(&self, n: usize, text: &str) -> String {
        self.dispatch(json!({ "type": "send_turn", "thread_id": "thr_shop",
            "run_id": format!("run_{n}"), "text": text, "attachments": [] }))
            .await;
        for _ in 0..600 {
            tokio::time::sleep(Duration::from_millis(50)).await;
            let sent = std::fs::read_to_string(self.path("prompts")).unwrap_or_default();
            let shell = self.call("GET", "/api/shell", Value::Null).await;
            let run = &shell["active_threads"][0]["run_state"];
            if let Some(line) = sent.lines().nth(n - 1)
                && run["run_id"] == format!("run_{n}")
                && run["kind"] == "completed"
            {
                return serde_json::from_str(line).unwrap();
            }
        }
        let shell = self.call("GET", "/api/shell", Value::Null).await;
        panic!("turn {n} did not end: {shell}");
    }
}

/// Every file under `dir` with its text and its date.
fn files(dir: &Path) -> BTreeMap<PathBuf, (Vec<u8>, SystemTime)> {
    let mut out = BTreeMap::new();
    let mut left = vec![dir.to_path_buf()];
    while let Some(d) = left.pop() {
        for e in std::fs::read_dir(d).unwrap().flatten() {
            let p = e.path();
            if p.is_dir() {
                left.push(p);
            } else {
                let date = e.metadata().unwrap().modified().unwrap();
                out.insert(p.clone(), (std::fs::read(&p).unwrap(), date));
            }
        }
    }
    out
}

const GLOBAL_CLAUDE_MD: &str = "\
# Global instructions

@RTK.md

## Context
- Language: answer in French unless asked otherwise
- Stack: Swift, Rust and TypeScript

## Rules
- **Never force push.** Open a new branch
  instead, and say so.
- Allowed package managers:
  - pnpm for the web app
  - cargo for the daemon

```sh
- this line is code, not a rule
```

| Command | What it does |
|---------|--------------|
| `make`  | builds       |
";

const CODEX_AGENTS_MD: &str = "\
<!-- written by hand -->
# Agent rules

* Write commit messages in the imperative mood
* I take metformin for my diabetes
";

const SHOP_CLAUDE_MD: &str = "\
@AGENTS.md

## Commands

- Build with `make build`, never with npm
";

const SHOP_AGENTS_MD: &str = "\
# Repository guidelines

1. Numbered lines are not read.

- Build with `make build`, never with npm
- The daemon listens on port 4100 in the tests
";

/// As Claude Code writes them now: the type is under `metadata`.
const NOTE_RELEASE: &str = "\
---
name: release-day
description: When releases go out
metadata:
  type: project
---

Releases go out on Tuesdays. See [[release-checklist]].

**Why:** support is complete that day.
";

/// As older versions wrote them.
const NOTE_ROLE: &str = "\
---
name: User role
description: What the user does
type: user
---
The user designs mobile apps.
";

const NOTE_TESTS: &str = "\
---
name: tests-first
metadata:
  type: feedback
---

Write the failing test before the fix.
";

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_home_folder_is_imported_once_and_its_files_are_only_read() {
    let mut home = Home::new().await;
    home.project().await;
    let bot = home
        .call(
            "POST",
            "/api/bots",
            json!({ "name": "Scout", "avatar": "S", "mode": "supervised", "template": "empty",
                "engine": { "kind": "provider", "providerInstanceId": "claude", "model": "m" } }),
        )
        .await;
    let bot = bot["id"].as_str().unwrap().to_string();

    let shop = home.path("dev/web_shop").display().to_string();
    let folder: String = (shop.chars())
        .map(|c| if c.is_ascii_alphanumeric() { c } else { '-' })
        .collect();
    let notes = format!(".claude/projects/{folder}/memory");
    let key = format!("ghp_{}", "a1B2".repeat(9));
    let with_a_key = format!("{GLOBAL_CLAUDE_MD}\n- Registry token: {key}\n");
    home.write(".claude/CLAUDE.md", &with_a_key);
    home.write(".codex/AGENTS.md", CODEX_AGENTS_MD);
    home.write("dev/web_shop/CLAUDE.md", SHOP_CLAUDE_MD);
    home.write("dev/web_shop/AGENTS.md", SHOP_AGENTS_MD);
    let index = "- [Release day](release-day.md): when releases go out\n";
    home.write(&format!("{notes}/MEMORY.md"), index);
    home.write(&format!("{notes}/release-day.md"), NOTE_RELEASE);
    home.write(&format!("{notes}/user_role.md"), NOTE_ROLE);
    home.write(&format!("{notes}/tests-first.md"), NOTE_TESTS);
    let elsewhere = ".claude/projects/-somewhere-else/memory/release-day.md";
    home.write(elsewhere, NOTE_RELEASE);
    let kept = "data/memory-backup/repo";
    let shop_memory = "# Web Shop\n\n- Prices are stored in cents\n";
    home.write(&format!("{kept}/projects/web-shop/MEMORY.md"), shop_memory);
    let note = "# Release plan\n\nWe agreed to ship the cart first.\n";
    home.write(&format!("{kept}/notes/2026-12-01-release-plan.md"), note);
    let bot_memory = format!("bots/{bot}/MEMORY.md");
    let memory = "# Memory\n\n- The weekly report goes to the team channel\n";
    home.write(&bot_memory, memory);

    let read = [".claude", ".codex", "dev", kept, "bots"];
    let before: Vec<_> = read.iter().map(|d| files(&home.path(d))).collect();

    let by_origin = json!({
        "claude-md": 6, "agents-md": 2, "claude-memory": 3,
        "fondation-memory-md": 1, "fondation-notes": 1, "bot-memory": 1,
    });
    let preview = home.import(false).await;
    assert_eq!(preview["byOrigin"], by_origin, "{preview}");
    assert_eq!(preview["refused"], 2, "a token and a health line");
    assert_eq!(preview["skipped"], 1, "a folder of an unknown project");
    assert!(home.memories().await.is_empty(), "a preview writes nothing");

    let done = home.import(true).await;
    assert_eq!(done["byOrigin"], by_origin, "{done}");
    assert_eq!(done["added"], 14, "{done}");
    let memories = home.memories().await;
    let expected = [
        "agent semantic import:bot-memory: The weekly report goes to the team channel",
        "project semantic import:agents-md: The daemon listens on port 4100 in the tests",
        "project semantic import:claude-md: Build with `make build`, never with npm",
        "project semantic import:claude-memory: Releases go out on Tuesdays. See \
         [[release-checklist]]. **Why:** support is complete that day.",
        "project semantic import:fondation-memory-md: Prices are stored in cents",
        "user episodic import:fondation-notes: Release plan: We agreed to ship the cart first.",
        "user procedural import:claude-memory: Write the failing test before the fix.",
        "user semantic import:agents-md: Write commit messages in the imperative mood",
        "user semantic import:claude-md: Allowed package managers: cargo for the daemon",
        "user semantic import:claude-md: Allowed package managers: pnpm for the web app",
        "user semantic import:claude-md: Language: answer in French unless asked otherwise",
        "user semantic import:claude-md: Never force push. Open a new branch instead, and say so.",
        "user semantic import:claude-md: Stack: Swift, Rust and TypeScript",
        "user semantic import:claude-memory: The user designs mobile apps.",
    ];
    assert_eq!(memories, expected);

    // A second import, after a restart of the daemon too, finds nothing new.
    home.stop();
    home.start().await;
    let again = home.import(true).await;
    assert_eq!((&again["added"], &again["closed"]), (&json!(0), &json!(0)));
    assert_eq!(home.memories().await, expected);
    let after: Vec<_> = read.iter().map(|d| files(&home.path(d))).collect();
    for ((dir, was), is) in read.iter().zip(&before).zip(&after) {
        for (path, text) in was {
            assert_eq!(is.get(path), Some(text), "{dir}: {}", path.display());
        }
    }

    // An edited line takes the place of the old one.
    let moved = SHOP_AGENTS_MD.replace("4100", "4200");
    home.write("dev/web_shop/AGENTS.md", &moved);
    let edited = home.import(true).await;
    assert_eq!(
        (&edited["added"], &edited["closed"]),
        (&json!(1), &json!(1))
    );
    let memories = home.memories().await;
    assert_eq!(memories.len(), expected.len());
    assert!(
        memories[1].ends_with("port 4200 in the tests"),
        "{memories:?}"
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_chat_hears_of_a_corrected_and_of_a_deleted_memory_after_a_restart() {
    let mut home = Home::new().await;
    home.project().await;
    home.dispatch(json!({ "type": "create_thread", "thread_id": "thr_shop",
        "project_id": "prj_shop", "title": "Staging", "provider_instance_id": "claude",
        "model_id": null, "runtime_mode": "auto", "interaction_mode": "default",
        "use_worktree": false }))
        .await;
    let mut ids = Vec::new();
    for text in ["Staging deploys on Friday.", "Staging runs in Dublin."] {
        let body = json!({ "scope": "project:prj_shop", "text": text });
        let made = home.call("POST", "/api/memories", body).await;
        ids.push(made["memory"]["id"].as_str().unwrap().to_string());
    }
    let first = home.turn(1, "When does staging deploy?").await;
    assert!(
        first.contains("Friday") && first.contains("Dublin"),
        "{first}"
    );

    home.stop();
    home.start().await;
    let same = home.turn(2, "Thanks, and staging again?").await;
    assert!(!same.contains("fondation-memory"), "nothing new: {same}");

    home.stop();
    home.start().await;
    let edit = json!({ "text": "Staging deploys on Monday." });
    home.call("PATCH", &format!("/api/memories/{}", ids[0]), edit)
        .await;
    home.call("DELETE", &format!("/api/memories/{}", ids[1]), Value::Null)
        .await;
    let told = home.turn(3, "Fix the typo in the title.").await;
    assert!(told.contains("Staging deploys on Monday."), "{told}");
    assert!(told.contains(&ids[1]), "the deleted one, by its id: {told}");
    assert!(!told.contains("Dublin"), "{told}");
}
