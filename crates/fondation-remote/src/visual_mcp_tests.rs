use fondation_auth::{AssetStore, HostIdentity};
use fondation_protocol::{
    CommandEnvelope, InteractionMode, OrchestrationCommand, RuntimeMode, TurnItemKind,
};
use fondation_providers::{ProviderRegistry, ReplayAdapter};
use fondation_store::FondationStore;
use tower::ServiceExt;

use super::*;

const THREAD: &str = "thr_vis_a";
const OTHER: &str = "thr_vis_b";

/// The header of a PNG: all the daemon reads.
fn png(w: u32, h: u32) -> Vec<u8> {
    let mut b = b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR".to_vec();
    b.extend(w.to_be_bytes());
    b.extend(h.to_be_bytes());
    b.extend([8, 6, 0, 0, 0, 0, 0, 0, 0]);
    b
}

/// A runtime with two chats of one project, whose folder holds `harbour.png`.
fn runtime(dir: &std::path::Path) -> Arc<FondationRuntime> {
    let root = dir.join("proj");
    std::fs::create_dir_all(&root).unwrap();
    std::fs::write(root.join("harbour.png"), png(640, 400)).unwrap();
    let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(&dir.join("db")).unwrap());
    let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
    let reg = Arc::new(ProviderRegistry::default());
    reg.register(Arc::new(ReplayAdapter::new("replay")));
    let rt = FondationRuntime::new(id, store, assets, reg, 0);
    let mut commands = vec![OrchestrationCommand::CreateProject {
        project_id: "p1".into(),
        name: "Soma".into(),
        root_path: root.display().to_string(),
    }];
    for thread in [THREAD, OTHER] {
        commands.push(OrchestrationCommand::CreateThread {
            thread_id: thread.into(),
            project_id: "p1".into(),
            title: "Pictures".into(),
            provider_instance_id: "replay".into(),
            model_id: None,
            runtime_mode: RuntimeMode::Supervised,
            interaction_mode: InteractionMode::Default,
            use_worktree: false,
            base_branch: None,
            // The second chat is a sub-agent of the first.
            parent_thread_id: (thread == OTHER).then(|| THREAD.into()),
            link_origin: None,
            is_side_chat: false,
        });
    }
    for (n, command) in commands.into_iter().enumerate() {
        rt.dispatch(CommandEnvelope {
            idempotency_key: format!("k{n}"),
            command,
        })
        .unwrap();
    }
    rt
}

async fn post_as(rt: &Arc<FondationRuntime>, chat: &str, method: &str, params: Value) -> Value {
    let body = json!({ "jsonrpc": "2.0", "id": 1, "method": method, "params": params });
    let req = axum::http::Request::post(format!("/mcp/visuals/{chat}"))
        .header("Host", "127.0.0.1")
        .header("Content-Type", "application/json")
        .header("Authorization", crate::agent_tokens::bearer_for(chat))
        .body(axum::body::Body::from(body.to_string()))
        .unwrap();
    let app = crate::build_router(Arc::clone(rt));
    let body = app.oneshot(req).await.unwrap().into_body();
    let bytes = axum::body::to_bytes(body, 1 << 20).await.unwrap();
    serde_json::from_slice(&bytes).unwrap()
}

/// What the tool said, and whether it is an error.
async fn tool(rt: &Arc<FondationRuntime>, chat: &str, name: &str, args: Value) -> (String, bool) {
    let params = json!({ "name": name, "arguments": args });
    let v = post_as(rt, chat, "tools/call", params).await;
    let text = v["result"]["content"][0]["text"].as_str().unwrap().into();
    (text, v["result"]["isError"].as_bool().unwrap())
}

/// What the chat shows, without its first row.
fn kinds(rt: &FondationRuntime, chat: &str) -> Vec<TurnItemKind> {
    let page = rt.store.get_thread_page(chat, None, 50).unwrap();
    let mut kinds: Vec<_> = page.items.into_iter().map(|i| i.kind).collect();
    kinds.retain(|k| !matches!(k, TurnItemKind::ThreadCreated { .. }));
    kinds
}

#[tokio::test]
async fn offers_the_tools_the_rules_name_and_no_other() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    let v = post_as(&rt, THREAD, "tools/list", json!({})).await;
    let tools = v["result"]["tools"].as_array().unwrap();
    let names: Vec<_> = tools.iter().map(|t| t["name"].as_str().unwrap()).collect();
    assert_eq!(
        names,
        ["html_render", "html_preview", "html_read", "media_send"]
    );
    for t in tools {
        assert_eq!(t["inputSchema"]["type"], "object", "{t}");
        assert_eq!(t["annotations"]["destructiveHint"], false, "{t}");
        assert!(DESIGN_RULES.contains(t["name"].as_str().unwrap()));
    }
    let (_, refused) = tool(&rt, THREAD, "fondation_thread_send", json!({})).await;
    assert!(refused);
}

/// The chat is the one of the path, whatever the arguments say.
#[tokio::test]
async fn a_picture_goes_to_the_chat_of_its_path() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    let args = json!({
        "files": [{ "path": "harbour.png", "alt": "The harbour" }],
        "thread_id": OTHER, "threadId": OTHER,
    });
    let (said, refused) = tool(&rt, THREAD, "media_send", args).await;
    assert!(!refused, "{said}");
    let sent = kinds(&rt, THREAD);
    let [TurnItemKind::Media { media, .. }] = sent.as_slice() else {
        panic!("one card: {sent:?}");
    };
    assert_eq!((media[0].width, media[0].height), (Some(640), Some(400)));
    assert_eq!(media[0].alt.as_deref(), Some("The harbour"));
    assert!(kinds(&rt, OTHER).is_empty());

    // A sub-agent shows its card in its own chat.
    let (said, refused) = tool(&rt, OTHER, "media_send", json!({ "path": "harbour.png" })).await;
    assert!(!refused, "{said}");
    assert_eq!((kinds(&rt, OTHER).len(), kinds(&rt, THREAD).len()), (1, 1));
}

#[tokio::test]
async fn a_file_the_chat_may_not_send_is_refused() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    let root = dir.path().join("proj");
    for folder in [dir.path(), &dir.path().join("db")] {
        std::fs::write(folder.join("private.png"), png(4, 4)).unwrap();
    }
    std::os::unix::fs::symlink(dir.path().join("private.png"), root.join("link.png")).unwrap();
    std::os::unix::fs::symlink(dir.path().join("db"), root.join("db")).unwrap();
    for path in [
        "../private.png".to_string(),
        "link.png".into(),
        "db/private.png".into(),
        dir.path().join("private.png").display().to_string(),
        dir.path().join("db/private.png").display().to_string(),
        "/etc/hosts".into(),
    ] {
        let args = json!({ "files": ["harbour.png", { "path": path }] });
        let (said, refused) = tool(&rt, THREAD, "media_send", args).await;
        assert!(
            refused && said.contains("outside the project"),
            "{path}: {said}"
        );
    }
    assert!(kinds(&rt, THREAD).is_empty());
}

#[tokio::test]
async fn a_page_is_changed_in_place_and_by_its_own_chat_only() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    let page = |id: Option<&str>, html: &str| {
        let mut args = json!({ "title": "Focus", "kind": "report", "html": html });
        if let Some(id) = id {
            args["artifact_id"] = json!(id);
        }
        args
    };
    let (said, refused) = tool(&rt, THREAD, "html_render", page(None, "<p>One</p>")).await;
    assert!(!refused, "{said}");
    let made: Value = serde_json::from_str(&said).unwrap();
    let id = made["artifact_id"].as_str().unwrap();

    let read = json!({ "artifact_id": id });
    let (source, refused) = tool(&rt, THREAD, "html_read", read.clone()).await;
    assert!(!refused && source.contains("One"), "{source}");
    let (said, refused) = tool(&rt, THREAD, "html_render", page(Some(id), "<p>Two</p>")).await;
    assert!(!refused, "{said}");
    let changed: Value = serde_json::from_str(&said).unwrap();
    assert_eq!(changed["version"], 2);
    assert_eq!(kinds(&rt, THREAD).len(), 1, "the same card");

    assert!(tool(&rt, OTHER, "html_read", read).await.1);
    let theirs = page(Some(id), "<p>Three</p>");
    assert!(tool(&rt, OTHER, "html_render", theirs).await.1);
}

/// The server and the rules come together; a native bot turn has no session.
#[tokio::test]
async fn a_session_gets_the_server_with_the_rules() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    let mut ctx = TurnCtx {
        thread_id: THREAD.into(),
        http_port: 50338,
        ..Default::default()
    };
    let session = session_for(&rt, &ctx);
    assert_eq!(session.servers[0].name, "fondation-visuals");
    assert_eq!(
        session.servers[0].url,
        format!("http://127.0.0.1:50338/mcp/visuals/{THREAD}")
    );
    assert_eq!(session.notes, [DESIGN_RULES]);
    ctx.native = true;
    assert!(session_for(&rt, &ctx).is_empty());
}
