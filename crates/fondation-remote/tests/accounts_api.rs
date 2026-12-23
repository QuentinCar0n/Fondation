//! Accounts API end to end, replay provider (`/api/accounts`): list, create with links, rename
//! and sharing, delete, sign-in command. `HOME` points to a temporary folder for the whole
//! binary: no test touches the user's own `~/.claude` or `~/.codex`.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant};

use fondation_auth::{AssetStore, HostIdentity};
use fondation_protocol::{
    CommandEnvelope, InteractionMode, OrchestrationCommand, ProviderInstanceConfig, RunState,
    RuntimeMode, TurnItemKind,
};
use fondation_providers::{ProviderRegistry, ReplayAdapter};
use fondation_remote::{FondationRuntime, build_router};
use fondation_store::FondationStore;
use serde_json::{Value, json};
use tokio::net::TcpListener;

/// A temporary `HOME`, set once before any runtime starts.
fn fake_home() -> &'static Path {
    static HOME: OnceLock<PathBuf> = OnceLock::new();
    HOME.get_or_init(|| {
        let dir = std::env::temp_dir().join(format!(
            "fu-accounts-home-{}",
            uuid::Uuid::now_v7().simple()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        // SAFETY: set once, before the first runtime of this test binary reads it.
        unsafe {
            std::env::set_var("HOME", &dir);
            std::env::remove_var("CODEX_HOME");
        }
        dir
    })
}

struct Server {
    base: String,
    rt: Arc<FondationRuntime>,
    dir: tempfile::TempDir,
    http: reqwest::Client,
}

/// A daemon on a temp data dir. `replay_only`: only the replay provider (the bench daemon);
/// otherwise a `claude-default` instance is registered too (no CLI is ever run).
async fn server(replay_only: bool) -> Server {
    fake_home();
    // The data dir path has a space, like `~/Library/Application Support`.
    let dir = tempfile::Builder::new()
        .prefix("fu accounts ")
        .tempdir()
        .unwrap();
    let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(&dir.path().join("data")).unwrap());
    let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
    let reg = Arc::new(ProviderRegistry::default());
    reg.register(Arc::new(ReplayAdapter::new("replay")));
    if !replay_only {
        reg.register_from_config(&ProviderInstanceConfig {
            instance_id: "claude-default".into(),
            label: "Claude".into(),
            driver_kind: "claude".into(),
            binary_path: Some("/nonexistent/claude".into()),
            args: vec![],
            default_model: None,
            enabled: true,
            appearance: Default::default(),
        });
    }
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let rt = FondationRuntime::new(id, store, assets, reg, port);
    let app = build_router(Arc::clone(&rt));
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let http = authed_client(&rt);
    Server {
        base: format!("http://127.0.0.1:{port}"),
        rt,
        dir,
        http,
    }
}

impl Server {
    fn data_dir(&self) -> PathBuf {
        self.rt.store.data_dir().to_path_buf()
    }

    async fn call(&self, method: reqwest::Method, path: &str, body: Option<Value>) -> (u16, Value) {
        let mut req = self.http.request(method, format!("{}{path}", self.base));
        if let Some(b) = body {
            req = req.json(&b);
        }
        let resp = req.send().await.unwrap();
        let status = resp.status().as_u16();
        let text = resp.text().await.unwrap();
        (
            status,
            serde_json::from_str(&text).unwrap_or(Value::String(text)),
        )
    }

    async fn accounts(&self) -> Vec<Value> {
        let (s, v) = self.call(reqwest::Method::GET, "/api/accounts", None).await;
        assert_eq!(s, 200, "{v}");
        v.as_array().unwrap().clone()
    }

    async fn create(&self, body: Value) -> Value {
        let (s, v) = self
            .call(reqwest::Method::POST, "/api/accounts", Some(body))
            .await;
        assert_eq!(s, 201, "{v}");
        v
    }

    fn dispatch(&self, key: &str, command: OrchestrationCommand) {
        self.rt
            .dispatch(CommandEnvelope {
                idempotency_key: key.into(),
                command,
            })
            .unwrap();
    }

    fn thread_on(&self, thread: &str, instance: &str) {
        self.dispatch(
            &format!("p_{thread}"),
            OrchestrationCommand::CreateProject {
                project_id: format!("p_{thread}"),
                name: "Accounts".into(),
                root_path: self.dir.path().display().to_string(),
            },
        );
        self.dispatch(
            &format!("t_{thread}"),
            OrchestrationCommand::CreateThread {
                thread_id: thread.into(),
                project_id: format!("p_{thread}"),
                title: "On an account".into(),
                provider_instance_id: instance.into(),
                model_id: None,
                runtime_mode: RuntimeMode::Auto,
                interaction_mode: InteractionMode::Default,
                use_worktree: false,
                base_branch: None,
                parent_thread_id: None,
                link_origin: None,
                is_side_chat: false,
            },
        );
    }

    fn send(&self, thread: &str, run: &str, text: &str) {
        self.dispatch(
            run,
            OrchestrationCommand::SendTurn {
                sender: None,
                model_options: None,
                thread_id: thread.into(),
                run_id: run.into(),
                text: text.into(),
                attachments: vec![],
                model_id: None,
                provider_instance_id: None,
                runtime_mode: None,
                interaction_mode: None,
            },
        );
    }

    fn run_state(&self, thread: &str) -> RunState {
        self.rt.store.load_orchestrator_state().unwrap().threads[thread]
            .run_state
            .clone()
    }
}

async fn wait_for<T>(mut f: impl FnMut() -> Option<T>) -> T {
    let deadline = Instant::now() + Duration::from_secs(20);
    loop {
        if let Some(v) = f() {
            return v;
        }
        assert!(Instant::now() < deadline, "condition not met in 20 s");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

fn is_link(p: &Path) -> bool {
    std::fs::symlink_metadata(p).is_ok_and(|m| m.file_type().is_symlink())
}

/// Every file of a tree with its content.
fn tree(root: &Path) -> BTreeMap<String, String> {
    fn walk(base: &Path, p: &Path, out: &mut BTreeMap<String, String>) {
        let rel = p.strip_prefix(base).unwrap().display().to_string();
        let m = std::fs::symlink_metadata(p).unwrap();
        if m.is_dir() {
            out.insert(rel, "dir".into());
            for e in std::fs::read_dir(p).unwrap() {
                walk(base, &e.unwrap().path(), out);
            }
        } else {
            out.insert(rel, std::fs::read_to_string(p).unwrap_or_default());
        }
    }
    let mut out = BTreeMap::new();
    if root.exists() {
        walk(root, root, &mut out);
    }
    out
}

#[tokio::test]
async fn a_new_data_dir_lists_main_only_and_writes_nothing() {
    let s = server(true).await;
    let list = s.accounts().await;
    assert_eq!(
        list.iter()
            .map(|a| a["kind"].as_str().unwrap())
            .collect::<Vec<_>>(),
        vec!["main"]
    );
    assert_eq!(list[0]["id"], "main-replay");
    assert_eq!(list[0]["label"], "Main");
    assert!(!s.data_dir().join("accounts").exists());
}

#[tokio::test]
async fn create_links_shared_items_and_registers_the_instance() {
    let s = server(true).await;
    let a = s.create(json!({"provider":"replay","label":"  B  "})).await;
    assert_eq!(a["label"], "B");
    assert_eq!(a["kind"], "managed");
    let dir = PathBuf::from(a["config_dir"].as_str().unwrap());
    assert!(dir.starts_with(s.data_dir().join("accounts")));
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(
            std::fs::metadata(&dir).unwrap().permissions().mode() & 0o777,
            0o700
        );
    }
    #[cfg(windows)]
    assert!(fondation_platform::secret_file::is_private(&dir).unwrap());
    assert!(is_link(&dir.join("projects")));
    assert!(is_link(&dir.join("CLAUDE.md")));
    assert!(!is_link(&dir.join(".claude.json")));
    assert!(
        s.rt.providers
            .get(a["instance_id"].as_str().unwrap())
            .is_some()
    );
    assert_eq!(a["color"], "#3b82f6");
    let b = s.create(json!({"provider":"replay","label":"C"})).await;
    assert_eq!(b["color"], "#22c55e");
    assert_eq!(s.accounts().await.len(), 3);
    let (code, _) = s
        .call(
            reqwest::Method::POST,
            "/api/accounts",
            Some(json!({"provider":"opencode","label":"X"})),
        )
        .await;
    assert_eq!(code, 400);
    let (code, _) = s
        .call(
            reqwest::Method::POST,
            "/api/accounts",
            Some(json!({"provider":"replay","label":"   "})),
        )
        .await;
    assert_eq!(code, 400);
}

#[tokio::test]
async fn claude_accounts_get_their_config_dir_arg() {
    let s = server(false).await;
    let a = s.create(json!({"provider":"claude","label":"Work"})).await;
    let dir = a["config_dir"].as_str().unwrap().to_string();
    let cfg =
        s.rt.store
            .list_provider_configs()
            .unwrap()
            .into_iter()
            .find(|c| c.instance_id == a["instance_id"].as_str().unwrap())
            .unwrap();
    assert_eq!(cfg.driver_kind, "claude");
    assert_eq!(cfg.args, vec![format!("CLAUDE_CONFIG_DIR={dir}")]);
    assert_eq!(a["signed_in"], false);
    // Replay accounts are refused outside the bench daemon.
    let (code, _) = s
        .call(
            reqwest::Method::POST,
            "/api/accounts",
            Some(json!({"provider":"replay","label":"X"})),
        )
        .await;
    assert_eq!(code, 400);
    // The main folder got the missing shared items, valid for Claude.
    assert_eq!(
        std::fs::read_to_string(fake_home().join(".claude/settings.json")).unwrap(),
        "{}\n"
    );
}

#[tokio::test]
async fn existing_extra_instances_are_listed_as_external() {
    let s = server(false).await;
    let ext = fake_home().join(".claude-extra");
    std::fs::create_dir_all(&ext).unwrap();
    std::fs::write(ext.join("keep.txt"), "mine").unwrap();
    s.rt.store
        .upsert_provider_config(
            &ProviderInstanceConfig {
                instance_id: "claude-extra".into(),
                label: "Extra".into(),
                driver_kind: "claude".into(),
                binary_path: None,
                args: vec![format!("CLAUDE_CONFIG_DIR={}", ext.display())],
                default_model: None,
                enabled: true,
                appearance: Default::default(),
            },
            1,
        )
        .unwrap();
    let list = s.accounts().await;
    let e = list.iter().find(|a| a["id"] == "claude-extra").unwrap();
    assert_eq!(e["kind"], "external");
    assert_eq!(e["label"], "Extra");
    let (code, _) = s
        .call(
            reqwest::Method::PATCH,
            "/api/accounts/claude-extra",
            Some(json!({"shared": []})),
        )
        .await;
    assert_eq!(code, 400);
    let (code, v) = s
        .call(
            reqwest::Method::PATCH,
            "/api/accounts/claude-extra",
            Some(json!({"label": "Team"})),
        )
        .await;
    assert_eq!(code, 200, "{v}");
    assert_eq!(v["label"], "Team");
    let (code, _) = s
        .call(reqwest::Method::DELETE, "/api/accounts/claude-extra", None)
        .await;
    assert_eq!(code, 200);
    assert_eq!(
        std::fs::read_to_string(ext.join("keep.txt")).unwrap(),
        "mine"
    );
    assert!(s.rt.providers.get("claude-extra").is_none());
}

#[tokio::test]
async fn unshare_then_reshare_needs_confirmation() {
    let s = server(true).await;
    let main = s.data_dir().join("replay-main");
    let a = s.create(json!({"provider":"replay","label":"B"})).await;
    let id = a["id"].as_str().unwrap().to_string();
    let dir = PathBuf::from(a["config_dir"].as_str().unwrap());
    std::fs::write(main.join("projects/note.md"), "shared").unwrap();
    let path = format!("/api/accounts/{id}");
    let (code, v) = s
        .call(
            reqwest::Method::PATCH,
            &path,
            Some(json!({"shared": ["instructions", "mcp", "skills", "settings"]})),
        )
        .await;
    assert_eq!(code, 200, "{v}");
    assert!(!is_link(&dir.join("projects")));
    assert_eq!(
        std::fs::read_to_string(dir.join("projects/note.md")).unwrap(),
        "shared"
    );
    let all = json!({"shared": ["instructions", "memory", "mcp", "skills", "settings"]});
    let (code, v) = s
        .call(reqwest::Method::PATCH, &path, Some(all.clone()))
        .await;
    assert_eq!(code, 409, "{v}");
    assert_eq!(v["needs_confirmation"], json!(["memory"]));
    assert!(!is_link(&dir.join("projects")));
    let mut confirmed = all.clone();
    confirmed["confirm_reshare"] = json!(true);
    let (code, v) = s.call(reqwest::Method::PATCH, &path, Some(confirmed)).await;
    assert_eq!(code, 200, "{v}");
    assert!(is_link(&dir.join("projects")));
}

#[tokio::test]
async fn main_accepts_rename_and_color_only() {
    let s = server(true).await;
    let (code, _) = s
        .call(
            reqwest::Method::PATCH,
            "/api/accounts/main-replay",
            Some(json!({"shared": []})),
        )
        .await;
    assert_eq!(code, 400);
    let (code, v) = s
        .call(
            reqwest::Method::PATCH,
            "/api/accounts/main-replay",
            Some(json!({"label": "Home", "color": "#EF4444"})),
        )
        .await;
    assert_eq!(code, 200, "{v}");
    assert_eq!(v["label"], "Home");
    assert_eq!(v["color"], "#ef4444");
}

#[tokio::test]
async fn delete_removes_folder_and_instance_and_never_touches_main() {
    let s = server(true).await;
    let main = s.data_dir().join("replay-main");
    std::fs::create_dir_all(main.join("projects/p")).unwrap();
    std::fs::write(main.join("projects/p/memory.md"), "keep me").unwrap();
    let a = s.create(json!({"provider":"replay","label":"B"})).await;
    let before = tree(&main);
    let id = a["id"].as_str().unwrap();
    let (code, v) = s
        .call(
            reqwest::Method::DELETE,
            &format!("/api/accounts/{id}"),
            None,
        )
        .await;
    assert_eq!(code, 200, "{v}");
    assert!(!PathBuf::from(a["config_dir"].as_str().unwrap()).exists());
    assert!(s.rt.providers.get(id).is_none());
    assert_eq!(tree(&main), before);
    assert_eq!(s.accounts().await.len(), 1);
}

/// The account goes, and the answer says that its sign-in was not ended.
#[tokio::test]
async fn delete_tells_when_the_cli_could_not_sign_out() {
    // SAFETY: only the sign-out reads this variable; the other tests of this binary delete replay
    // accounts and do not look at the warning.
    unsafe {
        std::env::set_var(
            "FONDATION_PROVIDER_SIGN_OUT_COMMAND",
            "fondation-no-such-cli",
        )
    };
    let s = server(false).await;
    let a = s.create(json!({"provider":"claude","label":"Work"})).await;
    let id = a["id"].as_str().unwrap();
    let (code, v) = s
        .call(
            reqwest::Method::DELETE,
            &format!("/api/accounts/{id}"),
            None,
        )
        .await;
    assert_eq!(code, 200, "{v}");
    assert_eq!(v["deleted"], id);
    let warning = v["warning"].as_str().unwrap();
    assert!(warning.contains("could not be signed out"), "{warning}");
}

#[tokio::test]
async fn main_cannot_be_deleted() {
    let s = server(true).await;
    let (code, v) = s
        .call(reqwest::Method::DELETE, "/api/accounts/main-replay", None)
        .await;
    assert_eq!(code, 400);
    assert_eq!(v["error"], "The main account cannot be deleted.");
}

#[tokio::test]
async fn delete_is_refused_while_a_thread_runs_on_the_account() {
    let s = server(true).await;
    let a = s.create(json!({"provider":"replay","label":"B"})).await;
    let id = a["id"].as_str().unwrap().to_string();
    s.thread_on("thr_run", &id);
    s.send("thr_run", "run_long", "work /longturn 20");
    wait_for(|| matches!(s.run_state("thr_run"), RunState::Running { .. }).then_some(())).await;
    let (code, v) = s
        .call(
            reqwest::Method::DELETE,
            &format!("/api/accounts/{id}"),
            None,
        )
        .await;
    assert_eq!(code, 409, "{v}");
    assert_eq!(
        v["error"],
        "Stop the running threads of this account first."
    );
    s.dispatch(
        "cancel",
        OrchestrationCommand::CancelRun {
            thread_id: "thr_run".into(),
            reason: "test".into(),
        },
    );
}

#[tokio::test]
async fn login_command_quotes_the_folder() {
    let s = server(false).await;
    let a = s.create(json!({"provider":"claude","label":"Work"})).await;
    let dir = a["config_dir"].as_str().unwrap();
    assert!(dir.contains(' '), "{dir}");
    let (code, v) = s
        .call(
            reqwest::Method::POST,
            &format!("/api/accounts/{}/login", a["id"].as_str().unwrap()),
            Some(json!({})),
        )
        .await;
    assert_eq!(code, 200, "{v}");
    let command = v["command"].as_str().unwrap().to_string();
    if cfg!(windows) {
        // PowerShell; the CLI is named `claude.cmd` where npm installed it.
        let start = format!("$env:CLAUDE_CONFIG_DIR='{dir}'; claude");
        assert!(command.starts_with(&start), "{command}");
        assert!(command.ends_with(" auth login"), "{command}");
        // It runs as written: the variable reaches the next command.
        let probe = command.replace(
            command.split_once("; ").unwrap().1,
            "$env:CLAUDE_CONFIG_DIR",
        );
        let out = std::process::Command::new("powershell.exe")
            .args(["-NoProfile", "-Command", &probe])
            .output()
            .unwrap();
        assert_eq!(String::from_utf8_lossy(&out.stdout).trim(), dir);
    } else {
        assert_eq!(
            command,
            format!("CLAUDE_CONFIG_DIR='{dir}' claude auth login")
        );
    }
    let (code, v) = s
        .call(
            reqwest::Method::POST,
            "/api/accounts/main-claude/login",
            Some(json!({})),
        )
        .await;
    assert_eq!(code, 200, "{v}");
    let command = v["command"].as_str().unwrap();
    assert_eq!(command.replace(".cmd", ""), "claude auth login");
}

#[tokio::test]
async fn replay_accounts_have_no_sign_in() {
    let s = server(true).await;
    let (code, v) = s
        .call(
            reqwest::Method::POST,
            "/api/accounts/main-replay/login",
            Some(json!({})),
        )
        .await;
    assert_eq!(code, 400);
    assert_eq!(v["error"], "This provider has no sign-in.");
}

#[tokio::test]
async fn a_thread_on_a_deleted_account_runs_on_another_account_with_a_handoff_line() {
    // Issue #6: the turn used to fail with "Unknown provider instance", and every Retry with it.
    let s = server(true).await;
    let a = s.create(json!({"provider":"replay","label":"B"})).await;
    let id = a["id"].as_str().unwrap().to_string();
    s.thread_on("thr_gone", &id);
    let (code, _) = s
        .call(
            reqwest::Method::DELETE,
            &format!("/api/accounts/{id}"),
            None,
        )
        .await;
    assert_eq!(code, 200);
    s.send("thr_gone", "run_gone", "hello");
    wait_for(|| {
        let st = s.rt.store.load_orchestrator_state().unwrap();
        let t = &st.threads["thr_gone"];
        (t.provider_instance_id != id).then_some(())
    })
    .await;
    let st = s.rt.store.load_orchestrator_state().unwrap();
    let now_on = st.threads["thr_gone"].provider_instance_id.clone();
    assert!(
        s.rt.providers.get(&now_on).is_some(),
        "{now_on} is registered"
    );
    let page = s.rt.store.get_thread_page("thr_gone", None, 50).unwrap();
    assert!(
        page.items.iter().any(|i| matches!(&i.kind,
            TurnItemKind::Handoff { from_provider, .. } if *from_provider == id)),
        "{:?}",
        page.items
    );
    assert!(
        !page.items.iter().any(|i| matches!(&i.kind,
            TurnItemKind::Error { code, .. } if code == "provider_not_found")),
        "{:?}",
        page.items
    );
}

/// The daemon's API token on every request, like the apps send it.
fn authed_client(rt: &FondationRuntime) -> reqwest::Client {
    let token = fondation_remote::local_guard::ensure_token(rt.store.data_dir()).unwrap();
    let mut headers = reqwest::header::HeaderMap::new();
    headers.insert(
        reqwest::header::AUTHORIZATION,
        format!("Bearer {token}").parse().unwrap(),
    );
    reqwest::Client::builder()
        .default_headers(headers)
        .build()
        .unwrap()
}
