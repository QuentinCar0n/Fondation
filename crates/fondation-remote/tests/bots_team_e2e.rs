//! Bot team routes and the shared team room (bots P4 Task 4), through the real daemon router
//! (`build_router`, local guard and bots gate included) with `tower::ServiceExt::oneshot`.
//!
//! The bots runtime is installed with the repository's default helper (`none`, see
//! `.cargo/config.toml`); bots are written straight to the store, no provider runs.

use std::net::SocketAddr;
use std::path::Path;
use std::sync::Arc;

use axum::Router;
use axum::body::{Body, to_bytes};
use axum::extract::ConnectInfo;
use axum::http::Request;
use fondation_auth::{AssetStore, HostIdentity};
use fondation_bots::model::{
    Bot, BotEngine, BotLimits, BotMode, BotPolicy, BotStatus, BotWorkspace,
};
use fondation_bots::team::{RoomSettings, TeamHost};
use fondation_protocol::{CommandEnvelope, OrchestrationCommand, TurnItemKind};
use fondation_providers::ProviderRegistry;
use fondation_remote::bots_team_host::{ROOM_READ_ONLY, RuntimeTeamHost};
use fondation_remote::no_project::NO_PROJECT_ID;
use fondation_remote::{FondationRuntime, bots_glue, build_router, local_guard};
use fondation_store::FondationStore;
use serde_json::{Value, json};
use tower::ServiceExt;

const A: &str = "bot_alpha";
const B: &str = "bot_beta";
const C: &str = "bot_gamma";

struct Rig {
    _dir: tempfile::TempDir,
    rt: Arc<FondationRuntime>,
    token: String,
}

fn bot(id: &str, name: &str) -> Bot {
    Bot {
        id: id.into(),
        name: name.into(),
        avatar: "robot".into(),
        persona: String::new(),
        engine: BotEngine::Provider {
            provider_instance_id: "claude-default".into(),
            model: "m".into(),
        },
        mode: BotMode::Supervised,
        workspace: BotWorkspace::Session,
        policy: BotPolicy::default(),
        limits: BotLimits::default(),
        home_thread_id: format!("thr_home_{id}"),
        status: BotStatus::Idle,
        status_reason: None,
        created_at: 1,
        updated_at: 1,
    }
}

fn runtime(dir: &Path) -> Arc<FondationRuntime> {
    let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(&dir.join("db")).unwrap());
    let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
    FondationRuntime::new(
        id,
        store,
        assets,
        Arc::new(ProviderRegistry::default()),
        4321,
    )
}

async fn rig() -> Rig {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    let token = local_guard::ensure_token(rt.store.data_dir()).unwrap();
    let _ = bots_glue::install_with(&rt, None, Some(dir.path().join("bots")));
    let bots = rt.bots().expect("installed");
    for (id, name) in [(A, "Alpha"), (B, "Beta"), (C, "Gamma")] {
        bots.store.create_bot(&bot(id, name)).unwrap();
    }
    Rig {
        _dir: dir,
        rt,
        token,
    }
}

impl Rig {
    fn app(&self) -> Router {
        build_router(Arc::clone(&self.rt))
    }

    /// A loopback request, with the API token when `auth`, through the tunnel when `tunnel`.
    async fn send(
        &self,
        method: &str,
        path: &str,
        body: Option<Value>,
        auth: bool,
        tunnel: bool,
    ) -> (u16, Value) {
        let mut req = Request::builder()
            .method(method)
            .uri(path)
            .header("Host", "127.0.0.1");
        if auth {
            req = req.header("Authorization", format!("Bearer {}", self.token));
        }
        let body = match body {
            Some(b) => {
                req = req.header("content-type", "application/json");
                Body::from(b.to_string())
            }
            None => Body::empty(),
        };
        let mut req = req.body(body).unwrap();
        req.extensions_mut().insert(ConnectInfo(
            "127.0.0.1:50000".parse::<SocketAddr>().unwrap(),
        ));
        if tunnel {
            req.extensions_mut().insert(local_guard::TunnelPeer);
        }
        let resp = self.app().oneshot(req).await.unwrap();
        let status = resp.status().as_u16();
        let bytes = to_bytes(resp.into_body(), 1 << 20).await.unwrap();
        let v = serde_json::from_slice(&bytes)
            .unwrap_or_else(|_| Value::String(String::from_utf8_lossy(&bytes).into()));
        (status, v)
    }

    async fn call(&self, method: &str, path: &str, body: Option<Value>) -> (u16, Value) {
        self.send(method, path, body, true, false).await
    }

    fn room_threads(&self) -> Vec<String> {
        let state = self.rt.store.load_orchestrator_state().unwrap();
        state
            .threads
            .values()
            .filter(|t| t.project_id == NO_PROJECT_ID && t.title == "Team room")
            .map(|t| t.id.clone())
            .collect()
    }

    fn team(&self) -> Arc<fondation_bots::team::TeamService> {
        Arc::clone(&self.rt.bots().unwrap().team)
    }
}

/// Items of `thread` after its `ThreadCreated` item.
fn room_items(r: &Rig, thread: &str) -> Vec<fondation_protocol::TurnItem> {
    let page = r.rt.store.get_thread_page(thread, None, 50).unwrap();
    page.items
        .into_iter()
        .filter(|i| !matches!(i.kind, TurnItemKind::ThreadCreated { .. }))
        .collect()
}

fn send_turn(thread_id: &str, run_id: &str) -> OrchestrationCommand {
    send_text(thread_id, run_id, "hello room")
}

fn send_text(thread_id: &str, run_id: &str, text: &str) -> OrchestrationCommand {
    OrchestrationCommand::SendTurn {
        thread_id: thread_id.into(),
        run_id: run_id.into(),
        text: text.into(),
        attachments: vec![],
        model_id: None,
        provider_instance_id: None,
        runtime_mode: None,
        interaction_mode: None,
        model_options: None,
        sender: None,
    }
}

#[tokio::test]
async fn room_enable_creates_one_thread() {
    let r = rig().await;
    let (s, v) = r
        .call(
            "PUT",
            "/api/bots/room",
            Some(json!({"enabled": true, "members": []})),
        )
        .await;
    assert_eq!(s, 200, "{v}");
    let thread = v["threadId"].as_str().unwrap().to_string();
    assert_eq!(v["enabled"], true);
    assert_eq!(r.room_threads(), std::slice::from_ref(&thread));
    let state = r.rt.store.load_orchestrator_state().unwrap();
    let t = &state.threads[&thread];
    assert_eq!(t.runtime_mode, fondation_protocol::RuntimeMode::Supervised);
    assert!(t.worktree_path.is_none());

    let (s, v) = r
        .call(
            "PUT",
            "/api/bots/room",
            Some(json!({"enabled": true, "members": [A, "bot_unknown", A]})),
        )
        .await;
    assert_eq!(s, 200, "{v}");
    assert_eq!(v["threadId"], thread.as_str(), "same thread");
    assert_eq!(
        v["members"],
        json!([A]),
        "unknown and duplicate ids dropped"
    );
    assert_eq!(r.room_threads().len(), 1);
}

#[tokio::test]
async fn room_is_read_only() {
    let r = rig().await;
    let (_, v) = r
        .call(
            "PUT",
            "/api/bots/room",
            Some(json!({"enabled": true, "members": [A]})),
        )
        .await;
    let thread = v["threadId"].as_str().unwrap().to_string();
    for (key, command) in [
        ("room_send", send_turn(&thread, "run_room_1")),
        (
            "room_queue",
            OrchestrationCommand::QueueTurn {
                choices: Default::default(),
                thread_id: thread.clone(),
                run_id: "run_room_2".into(),
                text: "later".into(),
                attachments: vec![],
                sender: None,
            },
        ),
        // Review M3: a goal command is refused before the goal is stored.
        (
            "room_goal",
            send_text(&thread, "run_room_4", "/goal set Ship the release"),
        ),
        (
            "room_plan",
            OrchestrationCommand::ApprovePlan {
                thread_id: thread.clone(),
                item_id: "itm_plan".into(),
                approved: false,
                feedback: Some("do it differently".into()),
            },
        ),
        (
            "room_compact",
            OrchestrationCommand::TriggerCompaction {
                thread_id: thread.clone(),
                fork_session_id: "fork_x".into(),
            },
        ),
    ] {
        let env = CommandEnvelope {
            idempotency_key: key.into(),
            command,
        };
        let (s, v) = r
            .call(
                "POST",
                "/api/dispatch",
                Some(serde_json::to_value(&env).unwrap()),
            )
            .await;
        assert_eq!(
            (s, v["code"].as_str()),
            (409, Some("room_read_only")),
            "{key}: {v}"
        );
        assert_eq!(v["error"], ROOM_READ_ONLY, "{key}");
    }
    let (s, v) = r
        .call(
            "POST",
            &format!("/api/threads/{thread}/goal"),
            Some(json!({"command": "set", "objective": "Ship it"})),
        )
        .await;
    assert_eq!(
        (s, v["code"].as_str()),
        (409, Some("room_read_only")),
        "{v}"
    );
    let (s, v) = r
        .call("GET", &format!("/api/threads/{thread}/goal"), None)
        .await;
    assert_eq!(s, 200, "{v}");
    assert!(v["goal"].is_null(), "no goal stored: {v}");
    // In process too (any caller of dispatch).
    let err =
        r.rt.dispatch(CommandEnvelope {
            idempotency_key: "room_send_in_process".into(),
            command: send_turn(&thread, "run_room_3"),
        })
        .unwrap_err();
    assert_eq!(err, ROOM_READ_ONLY);
    let items = room_items(&r, &thread);
    assert!(items.is_empty(), "nothing written");
}

#[tokio::test]
async fn room_post_shows_bot_as_sender() {
    let r = rig().await;
    let room = r.team().set_room(true, vec![A.into()]).await.unwrap();
    let thread = room.thread_id.unwrap();
    let host = RuntimeTeamHost::new(&r.rt);
    assert!(host.thread_exists(&thread).await);
    host.post_to_room(&thread, &bot(A, "Alpha"), "All done.")
        .await
        .unwrap();
    host.post_notice(&thread, "bot_chain_halted", "Chain stopped.")
        .await
        .unwrap();
    let items = room_items(&r, &thread);
    assert_eq!(items.len(), 2);
    match &items[0].kind {
        TurnItemKind::UserMessage { text, sender, .. } => {
            assert_eq!(text, "All done.");
            let sender = sender.as_ref().expect("sender");
            assert_eq!(sender.attribution, "agent");
            assert_eq!(sender.label.as_deref(), Some("Alpha"));
            assert_eq!(sender.thread_id.as_deref(), Some("thr_home_bot_alpha"));
        }
        other => panic!("{other:?}"),
    }
    assert_eq!(items[0].run_id, "bot_room");
    match &items[1].kind {
        TurnItemKind::SystemNotice { level, message } => {
            assert_eq!(level, "bot_chain_halted");
            assert_eq!(message, "Chain stopped.");
        }
        other => panic!("{other:?}"),
    }
    assert!(items[1].ordinal > items[0].ordinal);
}

#[tokio::test]
async fn finished_turn_report_lands_in_the_room() {
    let r = rig().await;
    let team = r.team();
    let room = team.set_room(true, vec![A.into()]).await.unwrap();
    let thread = room.thread_id.unwrap();
    let entry =
        r.rt.bots()
            .unwrap()
            .store
            .push_inbox(
                fondation_bots::NewInboxEntry {
                    bot_id: A.into(),
                    source: fondation_bots::InboxSource::App,
                    source_ref: None,
                    coalesce_key: None,
                    body: "go".into(),
                    origin: fondation_bots::InboxOrigin::Local,
                },
                1,
            )
            .unwrap()
            .entry()
            .clone();
    team.after_turn(
        &bot(A, "Alpha"),
        &entry,
        &fondation_bots::TurnOutcome::Done {
            report: "Report.".into(),
        },
    )
    .await;
    team.after_turn(
        &bot(B, "Beta"),
        &entry,
        &fondation_bots::TurnOutcome::Done {
            report: "Not a member.".into(),
        },
    )
    .await;
    let items = room_items(&r, &thread);
    assert_eq!(items.len(), 1);
    assert!(matches!(&items[0].kind, TurnItemKind::UserMessage { text, .. } if text == "Report."));
}

#[tokio::test]
async fn archived_room_thread_disables_the_room() {
    let r = rig().await;
    let team = r.team();
    let first = team.set_room(true, vec![A.into()]).await.unwrap();
    let thread = first.thread_id.clone().unwrap();
    r.rt.dispatch(CommandEnvelope {
        idempotency_key: "archive_room".into(),
        command: OrchestrationCommand::ArchiveThread {
            thread_id: thread.clone(),
            archived: true,
        },
    })
    .unwrap();
    let entry =
        r.rt.bots()
            .unwrap()
            .store
            .push_inbox(
                fondation_bots::NewInboxEntry {
                    bot_id: A.into(),
                    source: fondation_bots::InboxSource::App,
                    source_ref: None,
                    coalesce_key: None,
                    body: "go".into(),
                    origin: fondation_bots::InboxOrigin::Local,
                },
                1,
            )
            .unwrap()
            .entry()
            .clone();
    team.after_turn(
        &bot(A, "Alpha"),
        &entry,
        &fondation_bots::TurnOutcome::Done {
            report: "Report.".into(),
        },
    )
    .await;
    let (s, v) = r.call("GET", "/api/bots/room", None).await;
    assert_eq!(s, 200);
    let room: RoomSettings = serde_json::from_value(v).unwrap();
    assert!(!room.enabled);
    assert!(room.thread_id.is_none());
    // A new activation makes a fresh thread.
    let (_, v) = r
        .call(
            "PUT",
            "/api/bots/room",
            Some(json!({"enabled": true, "members": [A]})),
        )
        .await;
    assert_ne!(v["threadId"], thread.as_str());
    assert_eq!(r.room_threads().len(), 2);
    // Review M6: the old room, unarchived, stays read-only.
    r.rt.dispatch(CommandEnvelope {
        idempotency_key: "unarchive_room".into(),
        command: OrchestrationCommand::ArchiveThread {
            thread_id: thread.clone(),
            archived: false,
        },
    })
    .unwrap();
    let env = CommandEnvelope {
        idempotency_key: "old_room_send".into(),
        command: send_turn(&thread, "run_old_room"),
    };
    let (s, v) = r
        .call(
            "POST",
            "/api/dispatch",
            Some(serde_json::to_value(&env).unwrap()),
        )
        .await;
    assert_eq!(
        (s, v["code"].as_str()),
        (409, Some("room_read_only")),
        "{v}"
    );
}

/// Review I1: posts from several members at the same time all land, each on its own ordinal.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn concurrent_room_posts_all_land() {
    let r = rig().await;
    let room = r
        .team()
        .set_room(true, vec![A.into(), B.into()])
        .await
        .unwrap();
    let thread = room.thread_id.unwrap();
    let host = Arc::new(RuntimeTeamHost::new(&r.rt));
    let start = Arc::new(tokio::sync::Barrier::new(8));
    let mut tasks = Vec::new();
    for i in 0..8 {
        let (host, start, thread) = (host.clone(), start.clone(), thread.clone());
        tasks.push(tokio::spawn(async move {
            let author = if i % 2 == 0 {
                bot(A, "Alpha")
            } else {
                bot(B, "Beta")
            };
            start.wait().await;
            if i % 4 == 3 {
                host.post_notice(&thread, "bot_chain_halted", "Chain stopped.")
                    .await
            } else {
                host.post_to_room(&thread, &author, &format!("report {i}"))
                    .await
            }
        }));
    }
    for t in tasks {
        t.await.unwrap().unwrap();
    }
    let items = room_items(&r, &thread);
    assert_eq!(items.len(), 8, "{items:?}");
    let mut ordinals: Vec<u64> = items.iter().map(|i| i.ordinal).collect();
    ordinals.dedup();
    assert_eq!(ordinals.len(), 8);
}

#[tokio::test]
async fn room_route_wins_over_bot_id() {
    let r = rig().await;
    let (s, v) = r.call("GET", "/api/bots/room", None).await;
    assert_eq!(s, 200, "{v}");
    assert_eq!(
        v,
        json!({"enabled": false, "threadId": null, "members": []})
    );
    // SEC1: bot reads are admin reads, the token is needed on loopback too.
    let (s, _) = r.send("GET", "/api/bots/room", None, false, false).await;
    assert_eq!(s, 401);
}

#[tokio::test]
async fn team_settings_round_trip() {
    let r = rig().await;
    let path = format!("/api/bots/{A}/team");
    let (s, v) = r.call("GET", &path, None).await;
    assert_eq!(s, 200, "{v}");
    assert_eq!(v, json!({"reachable": []}));
    let (s, v) = r
        .call(
            "PUT",
            &path,
            Some(json!({"reachable": [B, A, "bot_unknown", B, C]})),
        )
        .await;
    assert_eq!(s, 200, "{v}");
    assert_eq!(v, json!({"reachable": [B, C]}));
    let (_, v) = r.call("GET", &path, None).await;
    assert_eq!(v, json!({"reachable": [B, C]}));

    let (s, v) = r.call("GET", "/api/bots/bot_missing/team", None).await;
    assert_eq!((s, v["code"].as_str()), (404, Some("not_found")), "{v}");
    let (s, v) = r
        .call(
            "PUT",
            "/api/bots/bot_missing/team",
            Some(json!({"reachable": []})),
        )
        .await;
    assert_eq!((s, v["code"].as_str()), (404, Some("not_found")), "{v}");
    let (s, v) = r.call("GET", "/api/bots/not-a-bot/team", None).await;
    assert_eq!(
        (s, v["code"].as_str()),
        (400, Some("invalid_bot_id")),
        "{v}"
    );
    let (s, v) = r
        .call("PUT", &path, Some(json!({"reachable": "nope"})))
        .await;
    assert_eq!(v["code"], "bad_request", "{s} {v}");
    assert!(!v.to_string().contains("nope"), "body never echoed: {v}");
    let many: Vec<String> = (0..300).map(|i| format!("bot_{i}")).collect();
    let (s, v) = r.call("PUT", &path, Some(json!({"reachable": many}))).await;
    assert_eq!((s, v["code"].as_str()), (400, Some("bad_request")), "{v}");
}

/// Team writes are guarded writes: the local API token, or the Fondation Connect tunnel.
#[tokio::test]
async fn team_writes_need_the_token() {
    let r = rig().await;
    let team_path = format!("/api/bots/{A}/team");
    let writes = [
        ("/api/bots/room", json!({"enabled": false, "members": []})),
        (team_path.as_str(), json!({"reachable": [B]})),
    ];
    for (path, body) in &writes {
        let (s, v) = r.send("PUT", path, Some(body.clone()), false, false).await;
        assert_eq!(
            (s, v["code"].as_str()),
            (401, Some("local_token_required")),
            "{path}: {v}"
        );
        let (s, v) = r.send("PUT", path, Some(body.clone()), false, true).await;
        assert_eq!(s, 200, "{path} through the tunnel: {v}");
        let (s, v) = r.send("PUT", path, Some(body.clone()), true, false).await;
        assert_eq!(s, 200, "{path} with the token: {v}");
    }
}

/// `bots.team.*` and `bots.room` are written by the bots code only, never through `/api/kv`.
#[tokio::test]
async fn team_keys_are_refused_through_kv() {
    let r = rig().await;
    for key in ["bots.room", "bots.room.retired", "bots.team.bot_alpha"] {
        assert!(bots_glue::kv_write_refused(key).is_some(), "{key}");
        assert!(!bots_glue::CLIENT_BOTS_KV_KEYS.contains(&key), "{key}");
        let (s, v) = r
            .call(
                "PUT",
                &format!("/api/kv/{key}"),
                Some(json!({"enabled": true})),
            )
            .await;
        assert_eq!(s, 403, "{key}: {v}");
    }
    assert!(r.rt.store.get_kv("bots.room").unwrap().is_none());
}

/// Deleting a bot takes it out of the other bots' reachable lists and of the room.
#[tokio::test]
async fn deleted_bot_leaves_team_and_room() {
    let r = rig().await;
    let (s, _) = r
        .call(
            "PUT",
            &format!("/api/bots/{A}/team"),
            Some(json!({"reachable": [B, C]})),
        )
        .await;
    assert_eq!(s, 200);
    let (s, _) = r
        .call(
            "PUT",
            "/api/bots/room",
            Some(json!({"enabled": true, "members": [A, B]})),
        )
        .await;
    assert_eq!(s, 200);
    let (s, v) = r.call("DELETE", &format!("/api/bots/{B}"), None).await;
    assert_eq!(s, 204, "{v}");
    let stored =
        r.rt.store
            .get_kv(&format!("bots.team.{A}"))
            .unwrap()
            .unwrap();
    assert_eq!(stored, json!({"reachable": [C]}));
    let (_, v) = r.call("GET", "/api/bots/room", None).await;
    assert_eq!(v["members"], json!([A]));
}
