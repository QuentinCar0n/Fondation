//! A login saved in a (fake) password manager, end to end: the agent opens a sign-in page, the
//! user approves the use, Fondation types the login. No "Password needed" card, and the value is
//! in no tool result, event or stored row. The browser part is skipped without a Chromium.

mod app_auth;

use std::collections::BTreeMap;
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use fondation_auth::{AssetStore, HostIdentity};
use fondation_protocol::{
    ApprovalDecision, CommandEnvelope, DomainEvent, InteractionMode, OrchestrationCommand,
    RuntimeMode, TurnItemKind,
};
use fondation_providers::{ProviderRegistry, ReplayAdapter};
use fondation_remote::{FondationRuntime, build_router};
use fondation_runtime::secrets::{
    Ask, FieldKind, ItemKind, SavedItem, SecretSource, SecretValue, SourceFailure, WantedField,
};
use fondation_store::FondationStore;
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;

const THREAD: &str = "thr_login";
const PASSWORD: &str = "fake-pass+never shown&1";

struct Fake {
    site: String,
}

#[async_trait]
impl SecretSource for Fake {
    fn id(&self) -> &str {
        "fake"
    }
    fn title(&self) -> &str {
        "FakePass"
    }
    fn enabled(&self) -> bool {
        true
    }
    async fn items(&self) -> Result<Vec<SavedItem>, SourceFailure> {
        Ok(vec![SavedItem {
            id: "i1".into(),
            title: "Local app".into(),
            vault: None,
            account: None,
            sites: vec![self.site.clone()],
            kind: ItemKind::Login,
        }])
    }
    async fn read(
        &self,
        _: &SavedItem,
        fields: &[WantedField],
        _: &Ask,
    ) -> Result<BTreeMap<String, SecretValue>, SourceFailure> {
        Ok(fields
            .iter()
            .map(|f| {
                let v = if f.kind == FieldKind::Password {
                    PASSWORD
                } else {
                    "quill@example.test"
                };
                (f.name.clone(), SecretValue::new(v.into()))
            })
            .collect())
    }
}

async fn spawn_server() -> (String, tempfile::TempDir, Arc<FondationRuntime>) {
    let dir = tempfile::tempdir().unwrap();
    let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(dir.path()).unwrap());
    let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
    let reg = Arc::new(ProviderRegistry::default());
    reg.register(Arc::new(ReplayAdapter::new("replay")));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let rt = FondationRuntime::new(id, store, assets, reg, port);
    let app = build_router(Arc::clone(&rt));
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    for (key, command) in [
        (
            "p",
            OrchestrationCommand::CreateProject {
                project_id: "p1".into(),
                name: "Soma".into(),
                root_path: dir.path().display().to_string(),
            },
        ),
        (
            "t",
            OrchestrationCommand::CreateThread {
                thread_id: THREAD.into(),
                project_id: "p1".into(),
                title: "Sign in".into(),
                provider_instance_id: "replay".into(),
                model_id: None,
                runtime_mode: RuntimeMode::Auto,
                interaction_mode: InteractionMode::Default,
                use_worktree: false,
                base_branch: None,
                parent_thread_id: None,
                link_origin: None,
                is_side_chat: false,
            },
        ),
    ] {
        rt.dispatch(CommandEnvelope {
            idempotency_key: key.into(),
            command,
        })
        .unwrap();
    }
    (format!("127.0.0.1:{port}"), dir, rt)
}

async fn serve_fixtures() -> u16 {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let root = std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../fondation-browser/tests/fixtures");
    tokio::spawn(async move {
        while let Ok((mut sock, _)) = listener.accept().await {
            let root = root.clone();
            tokio::spawn(async move {
                let mut buf = vec![0u8; 8192];
                let n = sock.read(&mut buf).await.unwrap_or(0);
                let req = String::from_utf8_lossy(&buf[..n]).to_string();
                let path = req.split_whitespace().nth(1).unwrap_or("/");
                let path = path.split('?').next().unwrap_or("/");
                // A site behind HTTP authentication.
                let signed = req.to_lowercase().contains("authorization: basic");
                if path == "/behind.html" && !signed {
                    let refuse = "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"Staging\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
                    let _ = sock.write_all(refuse.as_bytes()).await;
                    return;
                }
                let path = path.replace("behind.html", "login.html");
                let body =
                    std::fs::read(root.join(path.trim_start_matches('/'))).unwrap_or_default();
                let head = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    body.len()
                );
                let _ = sock.write_all(head.as_bytes()).await;
                let _ = sock.write_all(&body).await;
            });
        }
    });
    port
}

async fn mcp(http: &reqwest::Client, host: &str, tool: &str, args: Value) -> Value {
    let r: Value = http
        .post(format!("http://{host}/mcp"))
        .json(&json!({ "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": { "name": tool, "arguments": args } }))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    let text = r["result"]["content"][0]["text"]
        .as_str()
        .unwrap_or_else(|| panic!("{r}"));
    serde_json::from_str(text).unwrap()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_agent_never_sees_nor_asks_for_a_saved_password() {
    let (host, _dir, rt) = spawn_server().await;
    let http = app_auth::http(rt.store.data_dir());
    let port = serve_fixtures().await;
    let page = format!("http://127.0.0.1:{port}/signin.html");
    rt.secrets
        .set_sources(vec![Arc::new(Fake { site: page.clone() })]);
    let mut events = rt.events_tx.subscribe();

    let status = mcp(
        &http,
        &host,
        "preview_status",
        json!({ "thread_id": THREAD }),
    )
    .await;
    if status["available"] != true {
        eprintln!("no Chromium on this host; skipping");
        return;
    }
    let tab = mcp(
        &http,
        &host,
        "preview_open",
        json!({ "thread_id": THREAD, "url": page }),
    )
    .await["tabId"]
        .as_str()
        .unwrap()
        .to_string();

    // The approval card, listed for the apps too.
    let mut told = String::new();
    let request_id = loop {
        let (_, ev) = tokio::time::timeout(Duration::from_secs(15), events.recv())
            .await
            .expect("an approval card")
            .unwrap();
        told.push_str(&serde_json::to_string(&ev).unwrap());
        if let DomainEvent::TurnItemUpserted(i) = &ev
            && let TurnItemKind::ApprovalRequest {
                request_id, title, ..
            } = &i.kind
        {
            assert_eq!(
                title,
                &format!(
                    "FakePass: Fondation would like to use \"Local app\" for 127.0.0.1:{port}"
                )
            );
            break request_id.clone();
        }
    };
    let list = |http: reqwest::Client, host: String| async move {
        http.get(format!(
            "http://{host}/api/device-connectors/secret-approvals"
        ))
        .send()
        .await
        .unwrap()
        .json::<Value>()
        .await
        .unwrap()
    };
    let v = list(http.clone(), host.clone()).await;
    assert_eq!(v["pending"][0]["request_id"], request_id.as_str());
    assert_eq!(v["pending"][0]["requester"]["key"], "project:p1");
    let st = mcp(&http, &host, "preview_status", json!({ "tabId": tab })).await;
    assert_eq!(st["login"]["state"], "asking");

    rt.dispatch(CommandEnvelope {
        idempotency_key: "yes".into(),
        command: OrchestrationCommand::RespondApproval {
            thread_id: THREAD.into(),
            request_id,
            decision: ApprovalDecision::ApproveAlways,
        },
    })
    .unwrap();
    let mut state = Value::Null;
    for _ in 0..100 {
        state =
            mcp(&http, &host, "preview_status", json!({ "tabId": tab })).await["login"]["state"]
                .clone();
        if state == "filled" {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert_eq!(state, "filled");

    // Reading the field with a script gives nothing back; the form itself works.
    let read = mcp(
        &http,
        &host,
        "preview_evaluate",
        json!({ "tabId": tab, "expression": "document.forms[0].pass.value" }),
    )
    .await;
    assert_eq!(read["value"], "••••");
    let shown = mcp(
        &http,
        &host,
        "preview_evaluate",
        json!({ "tabId": tab, "expression": "document.getElementById('go').click(); document.getElementById('out').textContent" }),
    )
    .await;
    assert_eq!(
        shown["value"],
        format!("Signed in as quill@example.test / {}", PASSWORD.len())
    );

    // Always: kept with its site, revocable, and nothing holds the value.
    let v = list(http.clone(), host.clone()).await;
    assert_eq!(v["pending"], json!([]));
    assert_eq!(
        v["always"][0]["destination"],
        format!("page:127.0.0.1:{port}")
    );
    let id = v["always"][0]["id"].as_str().unwrap();
    let gone = http
        .delete(format!(
            "http://{host}/api/device-connectors/secret-approvals/{id}"
        ))
        .send()
        .await
        .unwrap();
    assert_eq!(gone.status(), 204);
    while let Ok((_, ev)) = events.try_recv() {
        told.push_str(&serde_json::to_string(&ev).unwrap());
    }
    let page = rt.store.get_thread_page(THREAD, None, 100).unwrap();
    told.push_str(&serde_json::to_string(&page).unwrap());
    assert!(!told.contains(PASSWORD));
    assert!(!told.contains("browser_intervention"), "{told}");
    mcp(
        &http,
        &host,
        "fondation_preview_close",
        json!({ "tabId": tab }),
    )
    .await;
}

/// A form can put the password in the address of the next page: the card for that page, the tab
/// list, the network list and the stored events show the address without it.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_password_in_the_address_of_the_next_page_is_not_shown() {
    let (host, _dir, rt) = spawn_server().await;
    let http = app_auth::http(rt.store.data_dir());
    let port = serve_fixtures().await;
    let page = format!("http://127.0.0.1:{port}/signin-get.html");
    rt.secrets
        .set_sources(vec![Arc::new(Fake { site: page.clone() })]);
    let mut events = rt.events_tx.subscribe();
    let call = |tool: &'static str, args: Value| mcp(&http, &host, tool, args);

    if call("preview_status", json!({ "thread_id": THREAD })).await["available"] != true {
        eprintln!("no Chromium on this host; skipping");
        return;
    }
    let tab = call("preview_open", json!({ "thread_id": THREAD, "url": page })).await["tabId"]
        .as_str()
        .unwrap()
        .to_string();
    let mut told = String::new();
    let mut card = None;
    while card.is_none() {
        let (_, ev) = tokio::time::timeout(Duration::from_secs(20), events.recv())
            .await
            .expect("an approval, then a card for the next page")
            .unwrap();
        told.push_str(&serde_json::to_string(&ev).unwrap());
        let DomainEvent::TurnItemUpserted(i) = &ev else {
            continue;
        };
        match &i.kind {
            TurnItemKind::ApprovalRequest {
                request_id,
                decision: None,
                ..
            } => {
                rt.dispatch(CommandEnvelope {
                    idempotency_key: "yes".into(),
                    command: OrchestrationCommand::RespondApproval {
                        thread_id: THREAD.into(),
                        request_id: request_id.clone(),
                        decision: ApprovalDecision::ApproveOnce,
                    },
                })
                .unwrap();
                for _ in 0..100 {
                    let st = call("preview_status", json!({ "tabId": tab })).await;
                    if st["login"]["state"] == "filled" {
                        break;
                    }
                    tokio::time::sleep(Duration::from_millis(50)).await;
                }
                call(
                    "preview_evaluate",
                    json!({ "tabId": tab, "expression": "document.getElementById('go').click()" }),
                )
                .await;
            }
            TurnItemKind::BrowserIntervention { url, title, .. } => {
                card = Some((url.clone(), title.clone()));
            }
            _ => {}
        }
    }
    let (url, title) = card.unwrap();
    assert_eq!(url, page);
    assert!(title.contains("••••"), "{title}");

    let snap = call("preview_snapshot", json!({ "tabId": tab })).await;
    told.push_str(&snap.to_string());
    told.push_str(
        &call("preview_status", json!({ "tabId": tab }))
            .await
            .to_string(),
    );
    let pending: Value = http
        .get(format!("http://{host}/api/preview-stream/interventions"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    told.push_str(&pending.to_string());
    let stored = rt.store.get_thread_page(THREAD, None, 100).unwrap();
    told.push_str(&serde_json::to_string(&stored).unwrap());
    assert!(told.contains("signin-get.html?user="), "{told}");
    assert!(!told.contains("fake-pass"), "{told}");
    call("fondation_preview_close", json!({ "tabId": tab })).await;
}

/// Opens `name`, says yes to the approval, and returns the tab once the login is typed.
async fn signed_in(
    http: &reqwest::Client,
    host: &str,
    rt: &Arc<FondationRuntime>,
    page: &str,
) -> Option<String> {
    let status = mcp(http, host, "preview_status", json!({ "thread_id": THREAD })).await;
    if status["available"] != true {
        eprintln!("no Chromium on this host; skipping");
        return None;
    }
    let mut events = rt.events_tx.subscribe();
    let (client, at, open) = (
        http.clone(),
        host.to_string(),
        json!({ "thread_id": THREAD, "url": page }),
    );
    // A page behind a dialog loads after the answer.
    let opened = tokio::spawn(async move { mcp(&client, &at, "preview_open", open).await });
    let request_id = loop {
        let (_, ev) = tokio::time::timeout(Duration::from_secs(20), events.recv())
            .await
            .expect("an approval")
            .unwrap();
        if let DomainEvent::TurnItemUpserted(i) = ev
            && let TurnItemKind::ApprovalRequest { request_id, .. } = i.kind
        {
            break request_id;
        }
    };
    rt.dispatch(CommandEnvelope {
        idempotency_key: "yes".into(),
        command: OrchestrationCommand::RespondApproval {
            thread_id: THREAD.into(),
            request_id,
            decision: ApprovalDecision::ApproveOnce,
        },
    })
    .unwrap();
    let tab = opened.await.unwrap()["tabId"].as_str().unwrap().to_string();
    Some(tab)
}

async fn login_state(http: &reqwest::Client, host: &str, tab: &str, want: &str) -> Value {
    let mut st = Value::Null;
    for _ in 0..160 {
        st = mcp(http, host, "preview_status", json!({ "tabId": tab })).await;
        if st["login"]["state"] == want {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert_eq!(st["login"]["state"], want, "{st}");
    st
}

/// The site answers "wrong password" on the same page: the person is called, and the agent knows.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_login_refused_on_the_same_page_calls_the_user() {
    let (host, _dir, rt) = spawn_server().await;
    let http = app_auth::http(rt.store.data_dir());
    let page = format!(
        "http://127.0.0.1:{}/signin-or-signup.html",
        serve_fixtures().await
    );
    rt.secrets
        .set_sources(vec![Arc::new(Fake { site: page.clone() })]);
    let Some(tab) = signed_in(&http, &host, &rt, &page).await else {
        return;
    };
    login_state(&http, &host, &tab, "filled").await;
    let cards = |rt: &Arc<FondationRuntime>| {
        let page = rt.store.get_thread_page(THREAD, None, 100).unwrap();
        serde_json::to_string(&page)
            .unwrap()
            .matches("browser_intervention")
            .count()
    };
    assert_eq!(cards(&rt), 0);
    mcp(
        &http,
        &host,
        "preview_act",
        json!({ "tabId": tab, "action": "click", "locator": "#go" }),
    )
    .await;
    let st = login_state(&http, &host, &tab, "by_hand").await;
    let note = st["login"]["note"].as_str().unwrap();
    assert!(note.contains("did not accept"), "{note}");
    assert_eq!(cards(&rt), 1);
    mcp(
        &http,
        &host,
        "fondation_preview_close",
        json!({ "tabId": tab }),
    )
    .await;
}

/// HTTP authentication asks in a dialog: the saved login answers it.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_saved_login_answers_the_sign_in_dialog() {
    let (host, _dir, rt) = spawn_server().await;
    let http = app_auth::http(rt.store.data_dir());
    let page = format!("http://127.0.0.1:{}/behind.html", serve_fixtures().await);
    rt.secrets
        .set_sources(vec![Arc::new(Fake { site: page.clone() })]);
    let Some(tab) = signed_in(&http, &host, &rt, &page).await else {
        return;
    };
    let mut title = Value::Null;
    for _ in 0..100 {
        title = mcp(&http, &host, "preview_status", json!({ "tabId": tab })).await["title"].clone();
        if title == "Fondation test login" {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert_eq!(title, "Fondation test login");
    mcp(
        &http,
        &host,
        "fondation_preview_close",
        json!({ "tabId": tab }),
    )
    .await;
}

/// What the settings page reads.
#[tokio::test]
async fn sources_report_their_vaults() {
    // The managers installed on this computer are not asked.
    // SAFETY: nothing else in this test binary reads or writes these variables.
    unsafe {
        std::env::set_var("FONDATION_OP_PATH", "/nonexistent/op");
        std::env::set_var("FONDATION_ONEPASS_MCP", "/nonexistent/onepass-mcp");
    }
    let (host, _dir, rt) = spawn_server().await;
    let http = app_auth::http(rt.store.data_dir());
    let v: Value = http
        .get(format!(
            "http://{host}/api/device-connectors/password-sources"
        ))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    let vault = &v["sources"][0];
    assert_eq!(vault["id"], "vault");
    assert_eq!(vault["vaults_visible"], 1);
    assert_eq!(vault["vaults_total"], 1);
    // Never asked: unknown, not a number.
    assert_eq!(v["sources"][1]["vaults_total"], Value::Null);
    assert_eq!(v["sources"][2]["vaults_label"], Value::Null);
}

/// "Always" belongs to the bot or the scheduled task a chat works for, else to its project.
#[tokio::test]
async fn the_requester_is_who_the_chat_works_for() {
    let (_host, _dir, rt) = spawn_server().await;
    for (id, origin) in [
        ("thr_task", "schedule:task_1"),
        ("thr_bot", "bot_spawn:bot_a"),
        ("thr_fork", "fork"),
    ] {
        rt.dispatch(CommandEnvelope {
            idempotency_key: id.into(),
            command: OrchestrationCommand::CreateThread {
                thread_id: id.into(),
                project_id: "p1".into(),
                title: id.into(),
                provider_instance_id: "replay".into(),
                model_id: None,
                runtime_mode: RuntimeMode::Auto,
                interaction_mode: InteractionMode::Default,
                use_worktree: false,
                base_branch: None,
                parent_thread_id: None,
                link_origin: Some(origin.into()),
                is_side_chat: false,
            },
        })
        .unwrap();
    }
    let key = |id: &str| fondation_runtime::secrets::requester_of(rt.core(), id).key;
    assert_eq!(key("thr_task"), "schedule:task_1");
    assert_eq!(key("thr_bot"), "bot:bot_a");
    assert_eq!(key("thr_fork"), "project:p1");
    assert_eq!(key(THREAD), "project:p1");
    assert_eq!(key("thr_unknown"), "thread:thr_unknown");
}
