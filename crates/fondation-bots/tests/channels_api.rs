//! Channel routes (P3 Task 8): `bots_router` on a runtime whose channel hub talks to the fake
//! Bot API on 127.0.0.1 and the in-process fake helper. The token gate of these routes lives
//! in `fondation-remote` (`bots_glue`); here every request is already past it.

mod support;

use std::collections::HashMap;
use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use axum::body::Body;
use axum::http::{Request, StatusCode, header};
use fondation_bots::api::RuntimeInboxSink;
use fondation_bots::channels::SecretVault;
use fondation_bots::channels::config::{channels_key, telegram_secret_name};
use fondation_bots::channels::hub::{ChannelDeps, ChannelHub};
use fondation_bots::engine_native::cost::CostLedger;
use fondation_bots::{
    Approvals, Bot, BotEngine, BotEvent, BotHost, BotLimits, BotMode, BotPaths, BotPolicy,
    BotStatus, BotStore, BotSupervisor, BotWorkspace, BotsRuntime, CardAnswer, CardRequest,
    HomeTurn, McpTokens, ScreenSlots, SupervisorConfig, TurnPoll, bots_router,
};
use fondation_store::FondationStore;
use parking_lot::Mutex;
use serde_json::{Value, json};
use support::fake_helper::FakeHelper;
use support::fake_telegram::FakeTelegram;
use tower::ServiceExt;

/// The shape of a real token (digits, `:`, 35 characters), as the routes check it.
const TOKEN: &str = "123456789:AAH-fake_secret_part_0123456789abcdef";
const OPS: &str = "bot_b1";
const SCOUT: &str = "bot_b2";

#[derive(Default)]
struct MemoryVault {
    items: Mutex<HashMap<String, String>>,
    broken: AtomicBool,
}

impl SecretVault for MemoryVault {
    fn get(&self, name: &str) -> Result<Option<String>, String> {
        if self.broken.load(Ordering::SeqCst) {
            return Err("vault unavailable".into());
        }
        Ok(self.items.lock().get(name).cloned())
    }
    fn put(&self, name: &str, value: &str, _description: &str) -> Result<(), String> {
        if self.broken.load(Ordering::SeqCst) {
            return Err("vault unavailable".into());
        }
        self.items
            .lock()
            .insert(name.to_string(), value.to_string());
        Ok(())
    }
    fn delete(&self, name: &str) -> Result<(), String> {
        self.items.lock().remove(name);
        Ok(())
    }
}

/// A host that does nothing: these tests never run a turn.
struct NullHost;

impl BotHost for NullHost {
    fn create_home_thread(&self, _bot: &Bot, _work_dir: &Path) -> Result<String, String> {
        Ok("thread".into())
    }
    fn set_thread_engine(&self, _: &str, _: BotMode, _: &BotEngine) -> Result<(), String> {
        Ok(())
    }
    fn archive_thread(&self, _thread_id: &str) -> Result<(), String> {
        Ok(())
    }
    fn start_home_turn(&self, _turn: HomeTurn) -> Result<(), String> {
        Err("no turns here".into())
    }
    fn poll_turn(&self, _thread_id: &str, _run_id: &str) -> TurnPoll {
        TurnPoll::Done { report: None }
    }
    fn current_run_id(&self, _thread_id: &str) -> Option<String> {
        None
    }
    fn cancel_turn(&self, _thread_id: &str) {}
    fn post_report(&self, _thread_id: &str, _text: &str) {}
    fn open_card(&self, _card: &CardRequest) -> Result<(), String> {
        Err("no cards here".into())
    }
    fn close_card(&self, _thread_id: &str, _request_id: &str, _answer: CardAnswer) {}
    fn publish(&self, _ev: BotEvent) {}
}

fn bot(id: &str, name: &str) -> Bot {
    Bot {
        id: id.into(),
        name: name.into(),
        avatar: "O".into(),
        persona: "p".into(),
        engine: BotEngine::Provider {
            provider_instance_id: "claude".into(),
            model: "m".into(),
        },
        mode: BotMode::Supervised,
        workspace: BotWorkspace::Session,
        policy: BotPolicy::default(),
        limits: BotLimits::default(),
        home_thread_id: format!("thread_{id}"),
        status: BotStatus::Idle,
        status_reason: None,
        created_at: 1,
        updated_at: 1,
    }
}

struct Rig {
    tg: FakeTelegram,
    vault: Arc<MemoryVault>,
    fs: Arc<FondationStore>,
    rt: BotsRuntime,
    _dir: tempfile::TempDir,
}

impl Rig {
    async fn new(imessage_supported: bool) -> Self {
        let dir = tempfile::tempdir().unwrap();
        let fs = Arc::new(FondationStore::open(dir.path()).unwrap());
        let store = Arc::new(BotStore::new(fs.clone()));
        store.create_bot(&bot(OPS, "Ops")).unwrap();
        store.create_bot(&bot(SCOUT, "Scout")).unwrap();
        let tg = FakeTelegram::start(TOKEN).await;
        let helper = Arc::new(FakeHelper::new());
        let vault = Arc::new(MemoryVault::default());
        let approvals = Arc::new(Approvals::new());
        let host: Arc<dyn BotHost> = Arc::new(NullHost);
        let paths = BotPaths::new(dir.path().join("bots"));
        let supervisor = BotSupervisor::new(
            store.clone(),
            helper.clone(),
            host.clone(),
            approvals.clone(),
            paths.clone(),
            HashMap::new(),
            SupervisorConfig {
                keep_awake: Arc::new(|| None),
                ..SupervisorConfig::default()
            },
        );
        let channels = ChannelHub::new(ChannelDeps {
            store: fs.clone(),
            sink: Arc::new(RuntimeInboxSink::from_parts(store.clone(), &supervisor)),
            vault: vault.clone(),
            helper: helper.clone(),
            telegram_api_url: tg.url.clone(),
            imessage_supported,
        });
        supervisor.set_reply_hook(channels.clone());
        let team = Arc::new(fondation_bots::team::TeamService::new(
            fs.clone(),
            store.clone(),
            Arc::new(fondation_bots::team::DetachedTeamHost),
        ));
        supervisor.set_team(team.clone());
        let rt = BotsRuntime {
            store,
            helper,
            supervisor,
            engines: HashMap::new(),
            host,
            paths,
            mcp_tokens: Arc::new(McpTokens::new()),
            approvals,
            screens: Arc::new(ScreenSlots::new()),
            ledger: Arc::new(CostLedger::new(fs.clone())),
            channels,
            team,
        };
        Self {
            tg,
            vault,
            fs,
            rt,
            _dir: dir,
        }
    }

    /// One request; the answer's status and raw body.
    async fn raw(&self, method: &str, uri: &str, body: Option<String>) -> (StatusCode, String) {
        let mut req = Request::builder().method(method).uri(uri);
        let body = match body {
            Some(b) => {
                req = req.header(header::CONTENT_TYPE, "application/json");
                Body::from(b)
            }
            None => Body::empty(),
        };
        let resp = bots_router(self.rt.clone())
            .oneshot(req.body(body).unwrap())
            .await
            .unwrap();
        let status = resp.status();
        let bytes = axum::body::to_bytes(resp.into_body(), usize::MAX)
            .await
            .unwrap();
        (status, String::from_utf8_lossy(&bytes).into_owned())
    }

    async fn call(&self, method: &str, uri: &str, body: Option<Value>) -> (StatusCode, Value) {
        let (s, text) = self.raw(method, uri, body.map(|b| b.to_string())).await;
        (s, serde_json::from_str(&text).unwrap_or(Value::Null))
    }

    async fn put_telegram(&self, bot_id: &str, token: Option<&str>) -> (StatusCode, String) {
        let mut body = json!({"enabled": true, "allowedUserIds": [7]});
        if let Some(t) = token {
            body["token"] = json!(t);
        }
        self.raw(
            "PUT",
            &format!("/api/bots/{bot_id}/channels/telegram"),
            Some(body.to_string()),
        )
        .await
    }

    fn get_me_calls(&self) -> usize {
        self.tg.methods().iter().filter(|m| *m == "getMe").count()
    }
}

#[tokio::test]
async fn put_telegram_then_get_shows_status_without_token() {
    let r = Rig::new(false).await;
    let (s, body) = r.put_telegram(OPS, Some(TOKEN)).await;
    assert_eq!(s, StatusCode::OK, "{body}");
    assert!(!body.contains("fake_secret"), "{body}");
    let (s, v) = r
        .call("GET", &format!("/api/bots/{OPS}/channels"), None)
        .await;
    assert_eq!(s, StatusCode::OK);
    let tg = &v["telegram"];
    assert_eq!(tg["enabled"], true);
    assert_eq!(tg["hasToken"], true);
    assert_eq!(tg["botUsername"], "fake_bot");
    assert_eq!(tg["allowedUserIds"], json!([7]));
    assert!(!v.to_string().contains("fake_secret"));
    assert!(v.get("secretName").is_none() && tg.get("secretName").is_none());
    // The daemon chose the vault name: the client never names it.
    assert_eq!(
        r.vault
            .items
            .lock()
            .get(&telegram_secret_name(OPS))
            .cloned(),
        Some(TOKEN.to_string())
    );
}

#[tokio::test]
async fn the_client_never_picks_the_vault_name() {
    let r = Rig::new(false).await;
    r.vault
        .items
        .lock()
        .insert("BOT_ANTHROPIC_API_KEY".into(), "sk-ant-keep".into());
    let body = json!({
        "enabled": true,
        "token": TOKEN,
        "allowedUserIds": [7],
        "secretName": "BOT_ANTHROPIC_API_KEY",
    });
    let (s, _) = r
        .raw(
            "PUT",
            &format!("/api/bots/{OPS}/channels/telegram"),
            Some(body.to_string()),
        )
        .await;
    assert_eq!(s, StatusCode::OK);
    let items = r.vault.items.lock().clone();
    assert_eq!(items["BOT_ANTHROPIC_API_KEY"], "sk-ant-keep");
    assert_eq!(items[&telegram_secret_name(OPS)], TOKEN);
}

#[tokio::test]
async fn a_malformed_token_is_400_and_never_echoed() {
    let r = Rig::new(false).await;
    for bad in [
        "123456789:short_SECRET",
        "nodigits:AAH-fake_secret_part_0123456789abcdef",
        "123456789:AAH fake_SECRET_part_0123456789abcdef",
        "123456789/AAH-fake_SECRET_part_0123456789abcdef",
    ] {
        let (s, body) = r.put_telegram(OPS, Some(bad)).await;
        assert_eq!(s, StatusCode::BAD_REQUEST, "{bad}");
        let v: Value = serde_json::from_str(&body).unwrap();
        assert_eq!(v["code"], "bad_telegram_token");
        assert!(!body.contains("SECRET"), "{body}");
    }
    assert_eq!(r.get_me_calls(), 0, "nothing reached Telegram");
    assert!(r.vault.items.lock().is_empty());
}

#[tokio::test]
async fn an_unreadable_body_is_coded_and_never_echoed() {
    let r = Rig::new(false).await;
    let (s, body) = r
        .raw(
            "PUT",
            &format!("/api/bots/{OPS}/channels/telegram"),
            Some(r#"{"enabled": true, "token": "123:SECRET_IN_BODY"#.into()),
        )
        .await;
    assert_eq!(s, StatusCode::BAD_REQUEST);
    assert!(!body.contains("SECRET_IN_BODY"), "{body}");
    let v: Value = serde_json::from_str(&body).unwrap();
    assert_eq!(v["code"], "bad_request");
    let (s, body) = r
        .raw(
            "PUT",
            &format!("/api/bots/{OPS}/channels/telegram"),
            Some(r#"{"enabled": "yes", "token": "123:SECRET_IN_BODY"}"#.into()),
        )
        .await;
    assert_eq!(s, StatusCode::BAD_REQUEST);
    assert!(!body.contains("SECRET_IN_BODY"), "{body}");
}

#[tokio::test]
async fn one_token_on_two_bots_is_409() {
    let r = Rig::new(false).await;
    assert_eq!(r.put_telegram(OPS, Some(TOKEN)).await.0, StatusCode::OK);
    let calls = r.get_me_calls();
    let (s, body) = r.put_telegram(SCOUT, Some(&format!(" {TOKEN} "))).await;
    assert_eq!(s, StatusCode::CONFLICT, "{body}");
    let v: Value = serde_json::from_str(&body).unwrap();
    assert_eq!(v["code"], "telegram_token_in_use");
    assert_eq!(
        v["error"],
        "This token is already used by another bot (Ops)."
    );
    assert!(!body.contains("fake_secret"));
    assert_eq!(r.get_me_calls(), calls, "refused before Telegram is asked");
    assert!(
        !r.vault
            .items
            .lock()
            .contains_key(&telegram_secret_name(SCOUT))
    );
    // The same bot saving its own token again is fine.
    assert_eq!(r.put_telegram(OPS, Some(TOKEN)).await.0, StatusCode::OK);
}

#[tokio::test]
async fn a_vault_failure_is_503_vault_unavailable() {
    let r = Rig::new(false).await;
    r.vault.broken.store(true, Ordering::SeqCst);
    let (s, body) = r.put_telegram(OPS, Some(TOKEN)).await;
    assert_eq!(s, StatusCode::SERVICE_UNAVAILABLE, "{body}");
    let v: Value = serde_json::from_str(&body).unwrap();
    assert_eq!(v["code"], "vault_unavailable");
    assert!(!body.contains("fake_secret"));
}

#[tokio::test]
async fn unknown_bot_is_404() {
    let r = Rig::new(false).await;
    let (s, v) = r.call("GET", "/api/bots/bot_ff/channels", None).await;
    assert_eq!(s, StatusCode::NOT_FOUND);
    assert_eq!(v["code"], "not_found");
    assert_eq!(
        r.put_telegram("bot_ff", Some(TOKEN)).await.0,
        StatusCode::NOT_FOUND
    );
    let (s, _) = r
        .call("POST", &format!("/api/bots/{OPS}/channels/fax/test"), None)
        .await;
    assert_eq!(s, StatusCode::NOT_FOUND);
}

#[tokio::test]
async fn put_imessage_with_local_number_is_400() {
    let r = Rig::new(true).await;
    let (s, v) = r
        .call(
            "PUT",
            &format!("/api/bots/{OPS}/channels/imessage"),
            Some(json!({"enabled": true, "allowedHandles": ["0612345678"]})),
        )
        .await;
    assert_eq!(s, StatusCode::BAD_REQUEST);
    assert_eq!(
        v,
        json!({"error": "Use the international format, like +33612345678.", "code": "bad_request"})
    );
}

#[tokio::test]
async fn put_imessage_off_macos_is_400() {
    let r = Rig::new(false).await;
    let (s, v) = r
        .call(
            "PUT",
            &format!("/api/bots/{OPS}/channels/imessage"),
            Some(json!({"enabled": true, "allowedHandles": ["+33612345678"]})),
        )
        .await;
    assert_eq!(s, StatusCode::BAD_REQUEST);
    assert_eq!(v["error"], "iMessage needs macOS.");
}

#[tokio::test]
async fn put_imessage_taken_handle_is_409() {
    let r = Rig::new(true).await;
    let (s, _) = r
        .call(
            "PUT",
            &format!("/api/bots/{OPS}/channels/imessage"),
            Some(json!({"enabled": true, "allowedHandles": ["+33612345678"]})),
        )
        .await;
    assert_eq!(s, StatusCode::OK);
    // Another form of the same number.
    let (s, body) = r
        .raw(
            "PUT",
            &format!("/api/bots/{SCOUT}/channels/imessage"),
            Some(json!({"enabled": true, "allowedHandles": ["tel:+33 6 12 34 56 78"]}).to_string()),
        )
        .await;
    assert_eq!(s, StatusCode::CONFLICT, "{body}");
    let v: Value = serde_json::from_str(&body).unwrap();
    assert_eq!(
        v,
        json!({"error": "This sender already talks to another bot (Ops).", "code": "sender_in_use"})
    );
    assert!(!body.contains("612345678"));
}

#[tokio::test]
async fn too_many_senders_is_400() {
    let r = Rig::new(true).await;
    let ids: Vec<i64> = (1..=51).collect();
    let (s, _) = r
        .call(
            "PUT",
            &format!("/api/bots/{OPS}/channels/telegram"),
            Some(json!({"enabled": false, "allowedUserIds": ids})),
        )
        .await;
    assert_eq!(s, StatusCode::BAD_REQUEST);
    let (s, _) = r
        .call(
            "PUT",
            &format!("/api/bots/{OPS}/channels/telegram"),
            Some(json!({"enabled": false, "allowedUserIds": [0]})),
        )
        .await;
    assert_eq!(s, StatusCode::BAD_REQUEST);
}

#[tokio::test]
async fn test_route_sends_test_message() {
    let r = Rig::new(false).await;
    assert_eq!(r.put_telegram(OPS, Some(TOKEN)).await.0, StatusCode::OK);
    let (s, body) = r
        .raw(
            "POST",
            &format!("/api/bots/{OPS}/channels/telegram/test"),
            Some(json!({"to": "7"}).to_string()),
        )
        .await;
    assert_eq!(s, StatusCode::NO_CONTENT, "{body}");
    assert_eq!(
        r.tg.sent(),
        vec![(7, "Test message from Ops (Fondation).".to_string())]
    );
    // An empty body sends to the first allowed sender.
    let (s, _) = r
        .raw(
            "POST",
            &format!("/api/bots/{OPS}/channels/telegram/test"),
            None,
        )
        .await;
    assert_eq!(s, StatusCode::NO_CONTENT);
    assert_eq!(r.tg.sent().len(), 2);
}

#[tokio::test]
async fn test_route_on_a_channel_off_is_400_and_a_failed_send_502() {
    let r = Rig::new(false).await;
    let (s, v) = r
        .call(
            "POST",
            &format!("/api/bots/{OPS}/channels/telegram/test"),
            None,
        )
        .await;
    assert_eq!(s, StatusCode::BAD_REQUEST);
    assert_eq!(v["error"], "Turn the channel on first.");
    assert_eq!(r.put_telegram(OPS, Some(TOKEN)).await.0, StatusCode::OK);
    r.tg.fail_next(
        "sendMessage",
        500,
        json!({"ok": false, "error_code": 500, "description": "boom 7 fake_secret"}),
    );
    let (s, body) = r
        .raw(
            "POST",
            &format!("/api/bots/{OPS}/channels/telegram/test"),
            None,
        )
        .await;
    assert_eq!(s, StatusCode::BAD_GATEWAY, "{body}");
    let v: Value = serde_json::from_str(&body).unwrap();
    assert_eq!(v["code"], "channel_failed");
    assert!(
        !body.contains("boom") && !body.contains("fake_secret"),
        "{body}"
    );
}

#[tokio::test]
async fn delete_telegram_turns_it_off_and_drops_the_token() {
    let r = Rig::new(false).await;
    assert_eq!(r.put_telegram(OPS, Some(TOKEN)).await.0, StatusCode::OK);
    let (s, v) = r
        .call(
            "DELETE",
            &format!("/api/bots/{OPS}/channels/telegram"),
            None,
        )
        .await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(v["telegram"]["enabled"], false);
    assert_eq!(v["telegram"]["hasToken"], false);
    assert_eq!(v["telegram"]["status"]["health"], "disabled");
    assert!(r.vault.items.lock().is_empty());
}

#[tokio::test]
async fn inbox_route_refuses_channel_sources() {
    let r = Rig::new(false).await;
    for source in ["telegram", "imessage"] {
        let (s, v) = r
            .call(
                "POST",
                &format!("/api/bots/{OPS}/inbox"),
                Some(json!({"body": "hi", "source": source, "sourceRef": "7"})),
            )
            .await;
        assert_eq!(s, StatusCode::BAD_REQUEST, "{source}");
        assert_eq!(v["code"], "bad_request");
    }
    assert!(r.rt.store.pending(OPS).unwrap().is_empty());
    let (s, _) = r
        .call(
            "POST",
            &format!("/api/bots/{OPS}/inbox"),
            Some(json!({"body": "hi", "source": "app"})),
        )
        .await;
    assert_eq!(s, StatusCode::ACCEPTED);
}

#[tokio::test]
async fn delete_bot_removes_channels() {
    let r = Rig::new(false).await;
    assert_eq!(r.put_telegram(OPS, Some(TOKEN)).await.0, StatusCode::OK);
    // The poll runs.
    for _ in 0..50 {
        if !r.tg.get_updates_calls().is_empty() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert!(!r.tg.get_updates_calls().is_empty());
    let (s, _) = r.call("DELETE", &format!("/api/bots/{OPS}"), None).await;
    assert_eq!(s, StatusCode::NO_CONTENT);
    let (s, _) = r
        .call("GET", &format!("/api/bots/{OPS}/channels"), None)
        .await;
    assert_eq!(s, StatusCode::NOT_FOUND);
    assert!(r.vault.items.lock().is_empty(), "the token left the vault");
    let polls = r.tg.get_updates_calls().len();
    tokio::time::sleep(Duration::from_millis(1500)).await;
    assert_eq!(r.tg.get_updates_calls().len(), polls, "no more getUpdates");
}

/// `DELETE /api/bots/{id}` removes the channels, then deletes the bot from the store. A
/// configuration or a test arriving in between (the bot is still in the store) is refused
/// with 404: no `getMe`, no poll, no vault write, no message.
#[tokio::test]
async fn configure_after_remove_is_404() {
    let r = Rig::new(true).await;
    r.rt.channels.remove_bot(OPS).await;
    assert!(
        r.rt.store.get_bot(OPS).unwrap().is_some(),
        "still in the store"
    );
    let (s, body) = r.put_telegram(OPS, Some(TOKEN)).await;
    assert_eq!(s, StatusCode::NOT_FOUND, "{body}");
    let v: Value = serde_json::from_str(&body).unwrap();
    assert_eq!(v["code"], "not_found");
    let (s, v) = r
        .call(
            "PUT",
            &format!("/api/bots/{OPS}/channels/imessage"),
            Some(json!({"enabled": true, "allowedHandles": ["+33612345678"]})),
        )
        .await;
    assert_eq!(s, StatusCode::NOT_FOUND);
    assert_eq!(v["code"], "not_found");
    for kind in ["telegram", "imessage"] {
        let (s, v) = r
            .call(
                "POST",
                &format!("/api/bots/{OPS}/channels/{kind}/test"),
                None,
            )
            .await;
        assert_eq!(s, StatusCode::NOT_FOUND, "{kind}");
        assert_eq!(v["code"], "not_found");
    }
    assert!(r.tg.methods().is_empty(), "{:?}", r.tg.methods());
    assert!(r.tg.sent().is_empty());
    assert!(r.vault.items.lock().is_empty());
    let view = r.rt.channels.view(OPS);
    assert!(view.telegram.is_none() && view.imessage.is_none());
    // The other bot is untouched.
    assert_eq!(r.put_telegram(SCOUT, Some(TOKEN)).await.0, StatusCode::OK);
}

/// DELETE /api/bots/{id} whose store delete fails (rereview minor 1): the route answers the
/// error, the bot stays listed, and its channels answer again instead of `not_found`. What the
/// hub erased first (settings, token) stays erased: both channels are off.
#[tokio::test]
async fn failed_bot_delete_leaves_the_channels_usable() {
    let r = Rig::new(false).await;
    assert_eq!(r.put_telegram(OPS, Some(TOKEN)).await.0, StatusCode::OK);
    // `delete_bot` clears the bot's journal before the bot: without the table it fails.
    rusqlite::Connection::open(r._dir.path().join("state.sqlite"))
        .unwrap()
        .execute_batch("ALTER TABLE bot_journal RENAME TO bot_journal_gone;")
        .unwrap();
    let (s, v) = r.call("DELETE", &format!("/api/bots/{OPS}"), None).await;
    assert_eq!(s, StatusCode::INTERNAL_SERVER_ERROR, "{v}");
    assert_eq!(v["code"], "internal");
    assert!(r.rt.store.get_bot(OPS).unwrap().is_some(), "still listed");
    let view = r.rt.channels.view(OPS);
    assert!(view.telegram.is_none() && view.imessage.is_none(), "erased");
    assert!(r.vault.items.lock().is_empty(), "the token left the vault");
    let (s, body) = r.put_telegram(OPS, Some(TOKEN)).await;
    assert_eq!(s, StatusCode::OK, "configurable again: {body}");
    let (s, v) = r
        .call("GET", &format!("/api/bots/{OPS}/channels"), None)
        .await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(v["telegram"]["hasToken"], true);
}

/// Turning a channel off in the same window (after `remove_bot`, before the bot leaves the
/// store) writes nothing: no settings are left behind the deleted bot.
#[tokio::test]
async fn disable_after_remove_writes_nothing() {
    let r = Rig::new(true).await;
    assert_eq!(r.put_telegram(OPS, Some(TOKEN)).await.0, StatusCode::OK);
    r.rt.channels.remove_bot(OPS).await;
    assert_eq!(r.fs.get_kv(&channels_key(OPS)).unwrap(), None);
    for kind in ["telegram", "imessage"] {
        let (s, v) = r
            .call("DELETE", &format!("/api/bots/{OPS}/channels/{kind}"), None)
            .await;
        assert_eq!(s, StatusCode::OK, "{kind}");
        assert!(v["telegram"].is_null() && v["imessage"].is_null(), "{v}");
    }
    assert_eq!(r.fs.get_kv(&channels_key(OPS)).unwrap(), None);
    assert!(r.vault.items.lock().is_empty());
}
