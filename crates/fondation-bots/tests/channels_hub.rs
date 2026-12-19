//! Channel hub (P3 Task 7): channel configuration, runners per bot, and the report sent back
//! through the channel a message came from. Telegram against the fake Bot API server on
//! 127.0.0.1, iMessage against the in-process fake helper.

mod support;

use std::collections::HashMap;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::time::{Duration, Instant};

use async_trait::async_trait;
use fondation_bots::channels::config::{ChannelState, telegram_secret_name};
use fondation_bots::channels::hub::{ChannelDeps, ChannelHub, IMessageInput, TelegramInput};
use fondation_bots::channels::{
    ChannelError, ChannelHealth, ChannelKind, InboxSink, SecretVault, TurnReplyHook,
};
use fondation_bots::computer::IMESSAGE_SEND;
use fondation_bots::{
    Bot, BotEngine, BotLimits, BotMode, BotPolicy, BotStatus, BotStore, BotWorkspace, InboxEntry,
    InboxOrigin, InboxSource, InboxState, TurnOutcome,
};
use fondation_store::FondationStore;
use parking_lot::Mutex;
use serde_json::json;
use support::fake_helper::FakeHelper;
use support::fake_telegram::FakeTelegram;

const TOKEN: &str = "123456:SECRETpart";
const ME: &str = "+33612345678";

type Pushed = (String, InboxSource, String, String);

#[derive(Default)]
struct RecordingSink {
    pushed: Mutex<Vec<Pushed>>,
}

#[async_trait]
impl InboxSink for RecordingSink {
    async fn push(
        &self,
        bot_id: &str,
        source: InboxSource,
        source_ref: String,
        body: String,
    ) -> Result<(), String> {
        self.pushed
            .lock()
            .push((bot_id.to_string(), source, source_ref, body));
        Ok(())
    }
}

#[derive(Default)]
struct MemoryVault {
    items: Mutex<HashMap<String, (String, String)>>,
    gets: AtomicUsize,
    /// `delete` sleeps this long (a slow Keychain), in ms.
    slow_delete_ms: AtomicU64,
}

impl SecretVault for MemoryVault {
    fn get(&self, name: &str) -> Result<Option<String>, String> {
        self.gets.fetch_add(1, Ordering::SeqCst);
        Ok(self.items.lock().get(name).map(|(v, _)| v.clone()))
    }
    fn put(&self, name: &str, value: &str, description: &str) -> Result<(), String> {
        self.items.lock().insert(
            name.to_string(),
            (value.to_string(), description.to_string()),
        );
        Ok(())
    }
    fn delete(&self, name: &str) -> Result<(), String> {
        let ms = self.slow_delete_ms.load(Ordering::SeqCst);
        if ms > 0 {
            std::thread::sleep(Duration::from_millis(ms));
        }
        self.items.lock().remove(name);
        Ok(())
    }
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

fn entry(bot_id: &str, source: InboxSource, source_ref: Option<&str>) -> InboxEntry {
    InboxEntry {
        id: "inb_1".into(),
        bot_id: bot_id.into(),
        source,
        source_ref: source_ref.map(str::to_string),
        coalesce_key: None,
        body: "b".into(),
        state: InboxState::Done,
        created_at: 1,
        started_at: Some(2),
        finished_at: Some(3),
        relaunch_of: None,
        origin: InboxOrigin::Local,
    }
}

fn done(report: &str) -> TurnOutcome {
    TurnOutcome::Done {
        report: report.into(),
    }
}

struct Rig {
    tg: FakeTelegram,
    helper: Arc<FakeHelper>,
    vault: Arc<MemoryVault>,
    sink: Arc<RecordingSink>,
    state: ChannelState,
    store: Arc<FondationStore>,
    hub: Arc<ChannelHub>,
    ops: Bot,
    _dir: tempfile::TempDir,
}

impl Rig {
    async fn new() -> Self {
        Self::with_imessage(true).await
    }

    async fn with_imessage(imessage_supported: bool) -> Self {
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(FondationStore::open(dir.path()).unwrap());
        let bots = BotStore::new(store.clone());
        let ops = bot("bot_b1", "Ops");
        bots.create_bot(&ops).unwrap();
        bots.create_bot(&bot("bot_b2", "Scout")).unwrap();
        let tg = FakeTelegram::start(TOKEN).await;
        let helper = Arc::new(FakeHelper::new());
        let vault = Arc::new(MemoryVault::default());
        let sink = Arc::new(RecordingSink::default());
        let hub = ChannelHub::new(ChannelDeps {
            store: store.clone(),
            sink: sink.clone(),
            vault: vault.clone(),
            helper: helper.clone(),
            telegram_api_url: tg.url.clone(),
            imessage_supported,
        });
        Self {
            tg,
            helper,
            vault,
            sink,
            state: ChannelState::new(store.clone()),
            store,
            hub,
            ops,
            _dir: dir,
        }
    }

    async fn telegram(&self, token: Option<&str>, ids: Vec<i64>) -> Result<(), ChannelError> {
        self.hub
            .configure_telegram(
                &self.ops,
                TelegramInput {
                    enabled: true,
                    token: token.map(str::to_string),
                    allowed_user_ids: ids,
                },
            )
            .await
            .map(|_| ())
    }

    async fn imessage(&self, b: &Bot, handles: &[&str]) -> Result<(), ChannelError> {
        self.hub
            .configure_imessage(
                b,
                IMessageInput {
                    enabled: true,
                    allowed_handles: handles.iter().map(|h| h.to_string()).collect(),
                },
            )
            .await
            .map(|_| ())
    }

    /// Waits until no reply is in flight.
    async fn settle(&self) {
        wait_until("replies settled", || self.hub.replies_in_flight() == 0).await;
    }
}

async fn wait_until(what: &str, mut f: impl FnMut() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(10);
    while Instant::now() < deadline {
        if f() {
            return;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    panic!("timed out waiting for {what}");
}

#[tokio::test]
async fn telegram_round_trip_reply_goes_back_to_the_origin_chat() {
    let r = Rig::new().await;
    r.telegram(Some(TOKEN), vec![7]).await.unwrap();
    // The first poll skips the backlog; then a message from 7 reaches the sink.
    wait_until("first poll", || !r.tg.get_updates_calls().is_empty()).await;
    wait_until("connected", || {
        r.hub.view("bot_b1").telegram.unwrap().status.health == ChannelHealth::Connected
    })
    .await;
    r.tg.push_text(7, "private", "What time is it?");
    wait_until("pushed", || !r.sink.pushed.lock().is_empty()).await;
    let (bot_id, source, source_ref, body) = r.sink.pushed.lock()[0].clone();
    assert_eq!(bot_id, "bot_b1");
    assert_eq!(source, InboxSource::Telegram);
    assert_eq!(source_ref, "7");
    assert!(body.contains("What time is it?"));

    let started = Instant::now();
    r.hub
        .on_turn_end(
            &r.ops,
            &entry("bot_b1", InboxSource::Telegram, Some("7")),
            &done("It is 9:00."),
        )
        .await;
    // The turn end does not wait for the reply.
    assert!(started.elapsed() < Duration::from_millis(500));
    r.settle().await;
    assert_eq!(r.tg.sent(), vec![(7, "It is 9:00.".to_string())]);
    r.hub.shutdown();
}

#[tokio::test]
async fn imessage_reply_goes_back_through_the_helper() {
    let r = Rig::new().await;
    r.imessage(&r.ops, &["+33 6 12 34 56 78"]).await.unwrap();
    r.hub
        .on_turn_end(
            &r.ops,
            &entry("bot_b1", InboxSource::Imessage, Some(ME)),
            &done("It is 9:00."),
        )
        .await;
    r.settle().await;
    assert_eq!(
        r.helper.sent(),
        vec![json!({"handle": ME, "text": "It is 9:00."})]
    );
    let view = r.hub.view("bot_b1");
    assert_eq!(view.imessage.unwrap().allowed_handles, vec![ME.to_string()]);
    r.hub.shutdown();
}

#[tokio::test]
async fn failed_and_interrupted_turns_send_their_report_text() {
    let r = Rig::new().await;
    r.imessage(&r.ops, &[ME]).await.unwrap();
    let e = entry("bot_b1", InboxSource::Imessage, Some(ME));
    r.hub
        .on_turn_end(
            &r.ops,
            &e,
            &TurnOutcome::Failed {
                error: "no network".into(),
            },
        )
        .await;
    r.settle().await;
    r.hub
        .on_turn_end(&r.ops, &e, &TurnOutcome::Interrupted)
        .await;
    r.settle().await;
    let texts: Vec<String> = r
        .helper
        .sent()
        .iter()
        .map(|v| v["text"].as_str().unwrap().to_string())
        .collect();
    assert_eq!(
        texts,
        vec![
            "The turn failed: no network".to_string(),
            "Turn interrupted.".to_string()
        ]
    );
    r.hub.shutdown();
}

#[tokio::test]
async fn app_entry_gets_no_channel_reply() {
    let r = Rig::new().await;
    r.telegram(Some(TOKEN), vec![7]).await.unwrap();
    r.imessage(&r.ops, &[ME]).await.unwrap();
    for e in [
        entry("bot_b1", InboxSource::App, Some("7")),
        entry("bot_b1", InboxSource::Schedule, Some("7")),
        // A channel entry without a conversation reference has nowhere to go.
        entry("bot_b1", InboxSource::Telegram, None),
        entry("bot_b1", InboxSource::Imessage, None),
    ] {
        r.hub.on_turn_end(&r.ops, &e, &done("x")).await;
    }
    assert_eq!(r.hub.replies_in_flight(), 0);
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert!(r.tg.sent().is_empty());
    assert!(r.helper.calls(IMESSAGE_SEND).is_empty());
    r.hub.shutdown();
}

#[tokio::test]
async fn reply_skipped_when_sender_no_longer_allowed() {
    let r = Rig::new().await;
    r.telegram(Some(TOKEN), vec![7]).await.unwrap();
    // 7 is removed from the list while the turn runs.
    r.telegram(None, vec![]).await.unwrap();
    r.hub
        .on_turn_end(
            &r.ops,
            &entry("bot_b1", InboxSource::Telegram, Some("7")),
            &done("secret report"),
        )
        .await;
    r.settle().await;
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert!(r.tg.sent().is_empty());

    // Same for iMessage, and for a reference that was never on the list.
    r.imessage(&r.ops, &[ME]).await.unwrap();
    r.imessage(&r.ops, &[]).await.unwrap();
    for e in [
        entry("bot_b1", InboxSource::Imessage, Some(ME)),
        entry("bot_b1", InboxSource::Imessage, Some("+14155550100")),
        entry("bot_b1", InboxSource::Telegram, Some("8")),
    ] {
        r.hub.on_turn_end(&r.ops, &e, &done("secret report")).await;
    }
    r.settle().await;
    assert!(r.helper.calls(IMESSAGE_SEND).is_empty());
    assert!(r.tg.sent().is_empty());
    r.hub.shutdown();
}

#[tokio::test]
async fn reply_skipped_when_the_channel_is_disabled() {
    let r = Rig::new().await;
    r.telegram(Some(TOKEN), vec![7]).await.unwrap();
    r.hub.disable("bot_b1", ChannelKind::Telegram).await;
    r.hub
        .on_turn_end(
            &r.ops,
            &entry("bot_b1", InboxSource::Telegram, Some("7")),
            &done("x"),
        )
        .await;
    r.settle().await;
    assert!(r.tg.sent().is_empty());
    r.hub.shutdown();
}

/// A reply waiting on a 429 when the sender is removed from the list is dropped, never sent.
#[tokio::test]
async fn reply_in_flight_is_cancelled_when_the_sender_is_removed() {
    let r = Rig::new().await;
    r.telegram(Some(TOKEN), vec![7, 8]).await.unwrap();
    r.tg.fail_next(
        "sendMessage",
        429,
        json!({"ok": false, "error_code": 429, "description": "Too Many Requests",
               "parameters": {"retry_after": 2}}),
    );
    r.hub
        .on_turn_end(
            &r.ops,
            &entry("bot_b1", InboxSource::Telegram, Some("7")),
            &done("late report"),
        )
        .await;
    wait_until("429 seen", || {
        r.tg.methods().iter().any(|m| m == "sendMessage")
    })
    .await;
    assert_eq!(r.hub.replies_in_flight(), 1);
    r.telegram(None, vec![8]).await.unwrap();
    r.settle().await;
    tokio::time::sleep(Duration::from_millis(2500)).await;
    assert!(r.tg.sent().is_empty());
    r.hub.shutdown();
}

#[tokio::test]
async fn shutdown_cancels_replies_and_runners() {
    let r = Rig::new().await;
    r.telegram(Some(TOKEN), vec![7]).await.unwrap();
    r.tg.fail_next(
        "sendMessage",
        429,
        json!({"ok": false, "error_code": 429, "description": "Too Many Requests",
               "parameters": {"retry_after": 2}}),
    );
    r.hub
        .on_turn_end(
            &r.ops,
            &entry("bot_b1", InboxSource::Telegram, Some("7")),
            &done("late report"),
        )
        .await;
    wait_until("429 seen", || {
        r.tg.methods().iter().any(|m| m == "sendMessage")
    })
    .await;
    r.hub.shutdown();
    r.settle().await;
    let polls = r.tg.get_updates_calls().len();
    tokio::time::sleep(Duration::from_millis(2500)).await;
    assert!(r.tg.sent().is_empty());
    assert_eq!(r.tg.get_updates_calls().len(), polls);
    // Nothing starts after a shutdown.
    r.hub
        .on_turn_end(
            &r.ops,
            &entry("bot_b1", InboxSource::Telegram, Some("7")),
            &done("x"),
        )
        .await;
    assert_eq!(r.hub.replies_in_flight(), 0);
}

#[tokio::test]
async fn failed_reply_sets_last_error_and_is_not_retried() {
    let r = Rig::new().await;
    r.imessage(&r.ops, &[ME]).await.unwrap();
    r.helper.fail_next(
        IMESSAGE_SEND,
        fondation_bots::computer::HelperError::PermissionMissing("automation_messages".into()),
    );
    r.hub
        .on_turn_end(
            &r.ops,
            &entry("bot_b1", InboxSource::Imessage, Some(ME)),
            &done("report"),
        )
        .await;
    r.settle().await;
    assert_eq!(r.helper.calls(IMESSAGE_SEND).len(), 1);
    let status = r.hub.view("bot_b1").imessage.unwrap().status;
    // A missing permission keeps its own code, so the apps can say how to fix it.
    assert_eq!(
        status.last_error_code.as_deref(),
        Some("automation_messages")
    );
    let err = status.last_error.expect("last_error set");
    assert!(!err.contains("report"));
    assert!(!err.contains(ME));
    r.hub.shutdown();
}

#[tokio::test]
async fn invalid_token_is_rejected_and_not_stored() {
    let r = Rig::new().await;
    r.tg.fail_next(
        "getMe",
        401,
        json!({"ok": false, "error_code": 401, "description": "Unauthorized"}),
    );
    match r.telegram(Some(TOKEN), vec![7]).await {
        Err(ChannelError::Config(text)) => assert_eq!(text, "Telegram refused this token."),
        other => panic!("{other:?}"),
    }
    assert!(r.vault.items.lock().is_empty());
    assert!(r.state.config("bot_b1").telegram.is_none());
    // Enabling without any token asks for one.
    match r.telegram(None, vec![7]).await {
        Err(ChannelError::Config(text)) => {
            assert_eq!(text, "Add the bot token from @BotFather.")
        }
        other => panic!("{other:?}"),
    }
    assert!(r.state.config("bot_b1").telegram.is_none());
    r.hub.shutdown();
}

#[tokio::test]
async fn token_never_appears_in_view() {
    let r = Rig::new().await;
    r.telegram(Some(TOKEN), vec![7]).await.unwrap();
    let view = r.hub.view("bot_b1");
    let text = serde_json::to_string(&view).unwrap();
    assert!(!text.contains(TOKEN));
    assert!(!text.contains("SECRETpart"));
    let tg = view.telegram.unwrap();
    assert!(tg.has_token);
    assert_eq!(tg.bot_username.as_deref(), Some("fake_bot"));
    assert_eq!(tg.allowed_user_ids, vec![7]);
    // Stored under the daemon's own name, with the bot's name in the description.
    let items = r.vault.items.lock().clone();
    let (value, description) = items.get(&telegram_secret_name("bot_b1")).unwrap();
    assert_eq!(value, TOKEN);
    assert_eq!(description, "Telegram token of bot Ops");
    // camelCase JSON.
    let v = serde_json::to_value(r.hub.view("bot_b1")).unwrap();
    assert_eq!(v["telegram"]["hasToken"], true);
    assert_eq!(v["telegram"]["allowedUserIds"], json!([7]));
    r.hub.shutdown();
}

#[tokio::test]
async fn new_token_resets_the_offset_and_disable_clears_the_token() {
    let r = Rig::new().await;
    r.state.set_telegram_offset("bot_b1", 5000).unwrap();
    r.telegram(Some(TOKEN), vec![7]).await.unwrap();
    // The stored offset was erased: the first poll skips the backlog (offset -1).
    wait_until("first poll", || !r.tg.get_updates_calls().is_empty()).await;
    assert_eq!(r.tg.get_updates_calls()[0]["offset"], -1);
    let view = r.hub.disable("bot_b1", ChannelKind::Telegram).await;
    let tg = view.telegram.unwrap();
    assert!(!tg.enabled);
    assert!(!tg.has_token);
    assert_eq!(tg.status.health, ChannelHealth::Disabled);
    assert!(r.vault.items.lock().is_empty());
    r.hub.shutdown();
}

#[tokio::test]
async fn imessage_handle_belongs_to_one_bot() {
    let r = Rig::new().await;
    r.imessage(&r.ops, &[ME]).await.unwrap();
    let scout = bot("bot_b2", "Scout");
    match r.imessage(&scout, &["+33 6 12 34 56 78"]).await {
        Err(e @ ChannelError::SenderTaken(_)) => {
            let text = e.to_string();
            assert_eq!(text, "This sender already talks to another bot (Ops).");
            assert!(!text.contains(ME));
        }
        other => panic!("{other:?}"),
    }
    assert!(r.state.config("bot_b2").imessage.is_none());
    // A bad handle is refused with fixed text, never echoed.
    match r.imessage(&scout, &["0612"]).await {
        Err(ChannelError::Config(text)) => assert!(!text.contains("0612")),
        other => panic!("{other:?}"),
    }
    // Once Ops lets it go, Scout can take it.
    r.hub.disable("bot_b1", ChannelKind::Imessage).await;
    r.imessage(&scout, &[ME]).await.unwrap();
    r.hub.shutdown();
}

#[tokio::test]
async fn imessage_runner_follows_the_routes() {
    let r = Rig::new().await;
    r.imessage(&r.ops, &[ME]).await.unwrap();
    wait_until("polling", || {
        !r.helper
            .calls(fondation_bots::computer::IMESSAGE_POLL)
            .is_empty()
    })
    .await;
    // No route left: the global runner stops.
    r.hub.disable("bot_b1", ChannelKind::Imessage).await;
    tokio::time::sleep(Duration::from_millis(200)).await;
    let polls = r
        .helper
        .calls(fondation_bots::computer::IMESSAGE_POLL)
        .len();
    tokio::time::sleep(Duration::from_millis(2500)).await;
    assert_eq!(
        r.helper
            .calls(fondation_bots::computer::IMESSAGE_POLL)
            .len(),
        polls
    );
    assert_eq!(
        r.hub.view("bot_b1").imessage.unwrap().status.health,
        ChannelHealth::Disabled
    );
    r.hub.shutdown();
}

#[tokio::test]
async fn imessage_needs_macos() {
    let r = Rig::with_imessage(false).await;
    match r.imessage(&r.ops, &[ME]).await {
        Err(ChannelError::Config(text)) => assert_eq!(text, "iMessage needs macOS."),
        other => panic!("{other:?}"),
    }
    r.hub.shutdown();
}

#[tokio::test]
async fn remove_bot_stops_polling_and_deletes_token() {
    let r = Rig::new().await;
    r.telegram(Some(TOKEN), vec![7]).await.unwrap();
    r.imessage(&r.ops, &[ME]).await.unwrap();
    wait_until("polling", || r.tg.get_updates_calls().len() >= 2).await;
    r.hub.remove_bot("bot_b1").await;
    let polls = r.tg.get_updates_calls().len();
    tokio::time::sleep(Duration::from_millis(2500)).await;
    assert_eq!(r.tg.get_updates_calls().len(), polls);
    assert_eq!(r.vault.get(&telegram_secret_name("bot_b1")).unwrap(), None);
    assert_eq!(r.state.config("bot_b1"), Default::default());
    let view = r.hub.view("bot_b1");
    assert!(view.telegram.is_none() && view.imessage.is_none());
    // Its handle is free again.
    r.imessage(&bot("bot_b2", "Scout"), &[ME]).await.unwrap();
    r.hub.shutdown();
}

#[tokio::test]
async fn start_all_restarts_enabled_channels() {
    let r = Rig::new().await;
    r.telegram(Some(TOKEN), vec![7]).await.unwrap();
    r.hub.shutdown();
    let polls = r.tg.get_updates_calls().len();
    // A new hub on the same store and vault, as after a daemon restart.
    let hub = ChannelHub::new(ChannelDeps {
        store: r.store.clone(),
        sink: r.sink.clone(),
        vault: r.vault.clone(),
        helper: r.helper.clone(),
        telegram_api_url: r.tg.url.clone(),
        imessage_supported: true,
    });
    hub.start_all(&["bot_b1".to_string(), "bot_b2".to_string()])
        .await;
    wait_until("polling again", || r.tg.get_updates_calls().len() > polls).await;
    hub.shutdown();
}

#[tokio::test]
async fn send_test_uses_first_allowed_sender() {
    let r = Rig::new().await;
    r.telegram(Some(TOKEN), vec![7, 8]).await.unwrap();
    r.hub
        .send_test(&r.ops, ChannelKind::Telegram, None)
        .await
        .unwrap();
    assert_eq!(
        r.tg.sent(),
        vec![(7, "Test message from Ops (Fondation).".to_string())]
    );
    // An explicit target must be on the list; else the first allowed one is used.
    r.hub
        .send_test(&r.ops, ChannelKind::Telegram, Some("8".into()))
        .await
        .unwrap();
    r.hub
        .send_test(&r.ops, ChannelKind::Telegram, Some("99".into()))
        .await
        .unwrap();
    let chats: Vec<i64> = r.tg.sent().iter().map(|(c, _)| *c).collect();
    assert_eq!(chats, vec![7, 8, 7]);
    // No allowed sender: nothing to send to.
    r.imessage(&r.ops, &[]).await.unwrap();
    match r.hub.send_test(&r.ops, ChannelKind::Imessage, None).await {
        Err(ChannelError::Config(text)) => assert_eq!(text, "Add an allowed sender first."),
        other => panic!("{other:?}"),
    }
    r.hub.shutdown();
}

fn tg_entry(chat: &str) -> InboxEntry {
    entry("bot_b1", InboxSource::Telegram, Some(chat))
}

fn too_many_requests(secs: u64) -> serde_json::Value {
    json!({"ok": false, "error_code": 429, "description": "Too Many Requests",
           "parameters": {"retry_after": secs}})
}

/// I1: `disable` writes the settings before it cancels. A turn that ends while `disable` is
/// still deleting the token (a slow Keychain) reads the channel off and sends nothing.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn turn_ending_during_disable_sends_nothing() {
    let r = Rig::new().await;
    r.telegram(Some(TOKEN), vec![7]).await.unwrap();
    r.vault.slow_delete_ms.store(800, Ordering::SeqCst);
    let hub = r.hub.clone();
    let disabling = tokio::spawn(async move { hub.disable("bot_b1", ChannelKind::Telegram).await });
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert!(!disabling.is_finished());
    r.hub
        .on_turn_end(&r.ops, &tg_entry("7"), &done("after disable"))
        .await;
    disabling.await.unwrap();
    r.settle().await;
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert!(r.tg.sent().is_empty(), "{:?}", r.tg.sent());
    r.hub.shutdown();
}

/// I1, same for a deleted bot.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn turn_ending_during_remove_bot_sends_nothing() {
    let r = Rig::new().await;
    r.telegram(Some(TOKEN), vec![7]).await.unwrap();
    r.vault.slow_delete_ms.store(800, Ordering::SeqCst);
    let hub = r.hub.clone();
    let removing = tokio::spawn(async move { hub.remove_bot("bot_b1").await });
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert!(!removing.is_finished());
    r.hub
        .on_turn_end(&r.ops, &tg_entry("7"), &done("after remove"))
        .await;
    removing.await.unwrap();
    r.settle().await;
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert!(r.tg.sent().is_empty(), "{:?}", r.tg.sent());
    r.hub.shutdown();
}

/// M2: replies to one chat never interleave: a split report goes out whole before the next
/// reply starts.
#[tokio::test]
async fn replies_to_one_conversation_go_one_after_the_other() {
    let r = Rig::new().await;
    r.telegram(Some(TOKEN), vec![7]).await.unwrap();
    let long = format!("{}\n\n{}", "a".repeat(3000), "b".repeat(3000));
    r.hub
        .on_turn_end(&r.ops, &tg_entry("7"), &done(&long))
        .await;
    r.hub
        .on_turn_end(&r.ops, &tg_entry("7"), &done("short"))
        .await;
    r.settle().await;
    let texts: Vec<String> = r.tg.sent().into_iter().map(|(_, t)| t).collect();
    assert_eq!(
        texts,
        vec!["a".repeat(3000), "b".repeat(3000), "short".into()]
    );
    r.hub.shutdown();
}

/// M2: at most `MAX_REPLIES_PER_BOT` in flight per bot: the oldest waiting ones are dropped
/// and counted; the turn end never waits.
#[tokio::test]
async fn replies_in_flight_are_capped_per_bot() {
    let r = Rig::new().await;
    r.telegram(Some(TOKEN), vec![7]).await.unwrap();
    r.tg.fail_next("sendMessage", 429, too_many_requests(2));
    for i in 1..=6 {
        let started = Instant::now();
        r.hub
            .on_turn_end(&r.ops, &tg_entry("7"), &done(&format!("r{i}")))
            .await;
        assert!(started.elapsed() < Duration::from_millis(500));
        if i == 1 {
            wait_until("first reply sending", || {
                r.tg.methods().iter().any(|m| m == "sendMessage")
            })
            .await;
        }
    }
    assert_eq!(r.hub.replies_dropped(), 2);
    r.settle().await;
    let texts: Vec<String> = r.tg.sent().into_iter().map(|(_, t)| t).collect();
    assert_eq!(texts, vec!["r1", "r4", "r5", "r6"]);
    r.hub.shutdown();
}

/// M3: `view` never reads the vault, and a reply that is not allowed is refused before any
/// vault read.
#[tokio::test]
async fn view_and_refused_replies_never_read_the_vault() {
    let r = Rig::new().await;
    r.telegram(Some(TOKEN), vec![7]).await.unwrap();
    r.hub.disable("bot_b1", ChannelKind::Telegram).await;
    let before = r.vault.gets.load(Ordering::SeqCst);
    for _ in 0..3 {
        let _ = r.hub.view("bot_b1");
    }
    r.hub.on_turn_end(&r.ops, &tg_entry("7"), &done("x")).await;
    r.hub.on_turn_end(&r.ops, &tg_entry("99"), &done("x")).await;
    r.settle().await;
    assert_eq!(r.vault.gets.load(Ordering::SeqCst), before);
    assert!(!r.hub.view("bot_b1").telegram.unwrap().has_token);
    r.hub.shutdown();
}

/// M4: a test message needs the channel on, and `disable` cancels one on its way.
#[tokio::test]
async fn send_test_needs_the_channel_on_and_disable_cancels_it() {
    let r = Rig::new().await;
    r.imessage(&r.ops, &[ME]).await.unwrap();
    r.hub.disable("bot_b1", ChannelKind::Imessage).await;
    match r.hub.send_test(&r.ops, ChannelKind::Imessage, None).await {
        Err(ChannelError::Config(text)) => assert_eq!(text, "Turn the channel on first."),
        other => panic!("{other:?}"),
    }
    assert!(r.helper.calls(IMESSAGE_SEND).is_empty());

    r.telegram(Some(TOKEN), vec![7]).await.unwrap();
    r.tg.fail_next("sendMessage", 429, too_many_requests(2));
    let hub = r.hub.clone();
    let ops = r.ops.clone();
    let test = tokio::spawn(async move { hub.send_test(&ops, ChannelKind::Telegram, None).await });
    wait_until("test sending", || {
        r.tg.methods().iter().any(|m| m == "sendMessage")
    })
    .await;
    r.hub.disable("bot_b1", ChannelKind::Telegram).await;
    assert!(test.await.unwrap().is_err());
    tokio::time::sleep(Duration::from_millis(2500)).await;
    assert!(r.tg.sent().is_empty());
    r.hub.shutdown();
}

/// M5: settings that cannot be read fail closed: no reply, no rewrite, the error shown.
#[tokio::test]
async fn unreadable_settings_fail_closed() {
    let r = Rig::new().await;
    r.telegram(Some(TOKEN), vec![7]).await.unwrap();
    let key = fondation_bots::channels::config::channels_key("bot_b1");
    let garbage = json!("garbage");
    r.store.put_kv(&key, &garbage, 1).unwrap();
    r.hub.on_turn_end(&r.ops, &tg_entry("7"), &done("x")).await;
    assert_eq!(r.hub.replies_in_flight(), 0);
    let view = r.hub.view("bot_b1");
    let tg = view.telegram.unwrap();
    assert_eq!(tg.status.health, ChannelHealth::Error);
    assert_eq!(
        tg.status.last_error.as_deref(),
        Some("Could not read the channel settings.")
    );
    assert_eq!(tg.status.last_error_code.as_deref(), Some("channel_failed"));
    assert!(matches!(
        r.imessage(&r.ops, &[ME]).await,
        Err(ChannelError::Local(_))
    ));
    assert!(matches!(
        r.telegram(None, vec![7]).await,
        Err(ChannelError::Local(_))
    ));
    r.hub.disable("bot_b1", ChannelKind::Imessage).await;
    r.hub.disable("bot_b1", ChannelKind::Telegram).await;
    // Never rewritten, and the token stays (the settings still point at it).
    assert_eq!(r.store.get_kv(&key).unwrap(), Some(garbage));
    assert!(
        r.vault
            .get(&telegram_secret_name("bot_b1"))
            .unwrap()
            .is_some()
    );
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert!(r.tg.sent().is_empty());
    // Another bot cannot take a handle while this bot's settings are unreadable.
    assert!(matches!(
        r.imessage(&bot("bot_b2", "Scout"), &[ME]).await,
        Err(ChannelError::Local(_))
    ));
    r.hub.shutdown();
}

/// M1: a new token stops the old poll before the offset is erased: the next poll starts from
/// the backlog (`-1`), never from an offset the old poll wrote.
#[tokio::test]
async fn new_token_poll_starts_from_the_backlog() {
    let r = Rig::new().await;
    r.telegram(Some(TOKEN), vec![7]).await.unwrap();
    wait_until("connected", || {
        r.hub.view("bot_b1").telegram.unwrap().status.health == ChannelHealth::Connected
    })
    .await;
    r.tg.push_text(7, "private", "one");
    wait_until("pushed", || !r.sink.pushed.lock().is_empty()).await;
    assert!(r.state.telegram_offset("bot_b1").unwrap() > 0);
    let before = r.tg.get_updates_calls().len();
    r.telegram(Some(TOKEN), vec![7]).await.unwrap();
    wait_until("polled from the backlog", || {
        r.tg.get_updates_calls()[before..]
            .iter()
            .any(|c| c["offset"] == -1)
    })
    .await;
    r.hub.shutdown();
}

const ME2: &str = "+33698765432";

/// An incoming 1:1 iMessage from `handle`, dated `age_ms` before now.
fn imessage_row(
    rowid: i64,
    handle: &str,
    text: &str,
    age_ms: i64,
) -> fondation_bots::channels::imessage::IMessageRow {
    fondation_bots::channels::imessage::IMessageRow {
        rowid,
        guid: format!("g{rowid}"),
        handle: Some(handle.to_string()),
        chat_guid: Some(format!("iMessage;-;{handle}")),
        is_group: false,
        is_from_me: false,
        service: Some("iMessage".into()),
        text: Some(text.to_string()),
        date_ms: chrono::Utc::now().timestamp_millis() - age_ms,
    }
}

fn imessage_polls(r: &Rig) -> usize {
    r.helper
        .calls(fondation_bots::computer::IMESSAGE_POLL)
        .len()
}

/// Waits for two more `imessage_poll` calls than `before`: the first poll after a start, then
/// one that reads rows from the cursor.
async fn two_more_polls(r: &Rig, before: usize) {
    wait_until("two more polls", || imessage_polls(r) >= before + 2).await;
}

/// Final I1: iMessage turned off then on again starts from the base's end. A message the
/// listed contact wrote while the channel was off is never pushed; one written after is.
#[tokio::test]
async fn imessage_turned_on_again_skips_what_came_while_off() {
    let r = Rig::new().await;
    r.imessage(&r.ops, &[ME]).await.unwrap();
    wait_until("cursor saved", || r.state.imessage_cursor().is_some()).await;
    r.hub.disable("bot_b1", ChannelKind::Imessage).await;
    r.helper.add_row(imessage_row(
        10,
        ME,
        "written while the channel was off",
        3_600_000,
    ));
    let before = imessage_polls(&r);
    r.imessage(&r.ops, &[ME]).await.unwrap();
    two_more_polls(&r, before).await;
    assert!(
        r.sink.pushed.lock().is_empty(),
        "pushed after re-enable: {:?}",
        r.sink.pushed.lock()
    );
    assert_eq!(r.state.imessage_cursor(), Some(10));
    r.helper.add_row(imessage_row(11, ME, "written after", 0));
    wait_until("pushed", || !r.sink.pushed.lock().is_empty()).await;
    let pushed = r.sink.pushed.lock().clone();
    assert_eq!(pushed.len(), 1);
    assert!(pushed[0].3.contains("written after"));
    r.hub.shutdown();
}

/// Final I1: the first route of another bot, after the shared poll had stopped, starts from
/// the base's end too.
#[tokio::test]
async fn imessage_first_route_of_another_bot_skips_the_backlog() {
    let r = Rig::new().await;
    r.imessage(&r.ops, &[ME]).await.unwrap();
    wait_until("cursor saved", || r.state.imessage_cursor().is_some()).await;
    r.hub.disable("bot_b1", ChannelKind::Imessage).await;
    r.helper.add_row(imessage_row(
        20,
        ME2,
        "sent to the user, not to a bot",
        60_000,
    ));
    let before = imessage_polls(&r);
    r.imessage(&bot("bot_b2", "Scout"), &[ME2]).await.unwrap();
    two_more_polls(&r, before).await;
    assert!(r.sink.pushed.lock().is_empty());
    r.hub.shutdown();
}

/// Final I1: a daemon restart keeps the saved cursor: a message that came while the daemon
/// was down is still pushed (at most once, nothing lost).
#[tokio::test]
async fn imessage_daemon_restart_resumes_from_the_saved_cursor() {
    let r = Rig::new().await;
    r.imessage(&r.ops, &[ME]).await.unwrap();
    wait_until("cursor saved", || r.state.imessage_cursor().is_some()).await;
    r.hub.shutdown();
    tokio::time::sleep(Duration::from_millis(200)).await;
    r.helper.add_row(imessage_row(
        30,
        ME,
        "written while the daemon was down",
        60_000,
    ));
    let hub = ChannelHub::new(ChannelDeps {
        store: r.store.clone(),
        sink: r.sink.clone(),
        vault: r.vault.clone(),
        helper: r.helper.clone(),
        telegram_api_url: r.tg.url.clone(),
        imessage_supported: true,
    });
    hub.start_all(&["bot_b1".to_string(), "bot_b2".to_string()])
        .await;
    wait_until("pushed after restart", || !r.sink.pushed.lock().is_empty()).await;
    assert!(
        r.sink.pushed.lock()[0]
            .3
            .contains("while the daemon was down")
    );
    hub.shutdown();
}

async fn telegram_enabled(r: &Rig, enabled: bool) {
    r.hub
        .configure_telegram(
            &r.ops,
            TelegramInput {
                enabled,
                token: None,
                allowed_user_ids: vec![7],
            },
        )
        .await
        .unwrap();
}

/// Final minor 1: Telegram turned off with `PUT enabled:false` and on again restarts from the
/// backlog (`offset = -1`): an update sent while it was off is never pushed.
#[tokio::test]
async fn telegram_turned_on_again_forgets_the_offset() {
    let r = Rig::new().await;
    r.telegram(Some(TOKEN), vec![7]).await.unwrap();
    wait_until("connected", || {
        r.hub.view("bot_b1").telegram.unwrap().status.health == ChannelHealth::Connected
    })
    .await;
    r.tg.push_text(7, "private", "one");
    wait_until("pushed", || !r.sink.pushed.lock().is_empty()).await;
    telegram_enabled(&r, false).await;
    r.tg.push_text(7, "private", "sent while off");
    let before = r.tg.get_updates_calls().len();
    telegram_enabled(&r, true).await;
    wait_until("polled from the backlog", || {
        r.tg.get_updates_calls()[before..]
            .iter()
            .any(|c| c["offset"] == -1)
    })
    .await;
    wait_until("polled again", || {
        r.tg.get_updates_calls().len() >= before + 2
    })
    .await;
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert_eq!(r.sink.pushed.lock().len(), 1);
    r.tg.push_text(7, "private", "sent after");
    wait_until("pushed after", || r.sink.pushed.lock().len() == 2).await;
    assert!(r.sink.pushed.lock()[1].3.contains("sent after"));
    r.hub.shutdown();
}

/// Final minor 1: a daemon restart keeps the Telegram offset.
#[tokio::test]
async fn telegram_daemon_restart_keeps_the_offset() {
    let r = Rig::new().await;
    r.telegram(Some(TOKEN), vec![7]).await.unwrap();
    wait_until("connected", || {
        r.hub.view("bot_b1").telegram.unwrap().status.health == ChannelHealth::Connected
    })
    .await;
    r.tg.push_text(7, "private", "one");
    wait_until("pushed", || !r.sink.pushed.lock().is_empty()).await;
    r.hub.shutdown();
    tokio::time::sleep(Duration::from_millis(200)).await;
    let saved = r.state.telegram_offset("bot_b1").unwrap();
    assert!(saved > 0);
    let before = r.tg.get_updates_calls().len();
    let hub = ChannelHub::new(ChannelDeps {
        store: r.store.clone(),
        sink: r.sink.clone(),
        vault: r.vault.clone(),
        helper: r.helper.clone(),
        telegram_api_url: r.tg.url.clone(),
        imessage_supported: true,
    });
    hub.start_all(&["bot_b1".to_string()]).await;
    wait_until("polling again", || r.tg.get_updates_calls().len() > before).await;
    assert_eq!(r.tg.get_updates_calls()[before]["offset"], saved);
    hub.shutdown();
}

fn queue(r: &Rig, source: InboxSource, source_ref: &str) -> String {
    BotStore::new(r.store.clone())
        .push_inbox(
            fondation_bots::NewInboxEntry {
                bot_id: "bot_b1".into(),
                source,
                source_ref: Some(source_ref.into()),
                coalesce_key: None,
                body: "order".into(),
                origin: InboxOrigin::Local,
            },
            1,
        )
        .unwrap()
        .entry()
        .clone()
        .id
}

fn inbox_state(r: &Rig, id: &str) -> InboxState {
    BotStore::new(r.store.clone())
        .get_inbox(id)
        .unwrap()
        .unwrap()
        .state
}

/// Final minor 2: turning a channel off drops its entries not yet started; an entry already
/// running and the entries of other sources stay.
#[tokio::test]
async fn disable_drops_the_channel_entries_not_yet_started() {
    let r = Rig::new().await;
    r.telegram(Some(TOKEN), vec![7]).await.unwrap();
    r.imessage(&r.ops, &[ME]).await.unwrap();
    let running = queue(&r, InboxSource::Telegram, "7");
    BotStore::new(r.store.clone())
        .mark_running(&running, 2)
        .unwrap();
    let waiting = queue(&r, InboxSource::Telegram, "7");
    let imessage = queue(&r, InboxSource::Imessage, ME);
    let app = queue(&r, InboxSource::App, "a1");
    r.hub.disable("bot_b1", ChannelKind::Telegram).await;
    assert_eq!(inbox_state(&r, &waiting), InboxState::Failed);
    assert_eq!(inbox_state(&r, &running), InboxState::Running);
    assert_eq!(inbox_state(&r, &imessage), InboxState::Pending);
    assert_eq!(inbox_state(&r, &app), InboxState::Pending);
    r.hub.disable("bot_b1", ChannelKind::Imessage).await;
    assert_eq!(inbox_state(&r, &imessage), InboxState::Failed);
    assert_eq!(inbox_state(&r, &app), InboxState::Pending);
    r.hub.shutdown();
}

/// Final minor 2: removing a sender drops that sender's entries not yet started; the other
/// senders' stay. `PUT enabled:false` drops the channel's too.
#[tokio::test]
async fn removed_sender_entries_are_dropped() {
    let r = Rig::new().await;
    r.imessage(&r.ops, &[ME, ME2]).await.unwrap();
    r.telegram(Some(TOKEN), vec![7, 8]).await.unwrap();
    let kept = queue(&r, InboxSource::Imessage, ME);
    let gone = queue(&r, InboxSource::Imessage, ME2);
    let tg_kept = queue(&r, InboxSource::Telegram, "7");
    let tg_gone = queue(&r, InboxSource::Telegram, "8");
    r.imessage(&r.ops, &[ME]).await.unwrap();
    assert_eq!(inbox_state(&r, &kept), InboxState::Pending);
    assert_eq!(inbox_state(&r, &gone), InboxState::Failed);
    r.telegram(None, vec![7]).await.unwrap();
    assert_eq!(inbox_state(&r, &tg_kept), InboxState::Pending);
    assert_eq!(inbox_state(&r, &tg_gone), InboxState::Failed);
    telegram_enabled(&r, false).await;
    assert_eq!(inbox_state(&r, &tg_kept), InboxState::Failed);
    assert_eq!(inbox_state(&r, &kept), InboxState::Pending);
    r.hub.shutdown();
}

/// Makes every delete of `key` (a KV key, without the `kv:` prefix) fail from now on: a store
/// that can still write the settings but cannot erase a cursor or an offset.
fn refuse_delete(r: &Rig, key: &str) {
    let conn = rusqlite::Connection::open(r._dir.path().join("state.sqlite")).unwrap();
    conn.execute_batch(&format!(
        "CREATE TRIGGER refuse_delete BEFORE DELETE ON kv_settings \
         WHEN old.key = 'kv:{key}' BEGIN SELECT RAISE(ABORT, 'refused'); END;"
    ))
    .unwrap();
}

/// Final fix minor 2: Telegram turned on again erases the offset before the settings are
/// written. An erase that fails leaves the channel saved as off, so a daemon restart cannot
/// resume from the old offset and push what came while it was off.
#[tokio::test]
async fn telegram_reset_failure_leaves_the_channel_off() {
    let r = Rig::new().await;
    r.telegram(Some(TOKEN), vec![7]).await.unwrap();
    wait_until("connected", || {
        r.hub.view("bot_b1").telegram.unwrap().status.health == ChannelHealth::Connected
    })
    .await;
    r.tg.push_text(7, "private", "one");
    wait_until("pushed", || !r.sink.pushed.lock().is_empty()).await;
    telegram_enabled(&r, false).await;
    refuse_delete(
        &r,
        &fondation_bots::channels::config::telegram_offset_key("bot_b1"),
    );
    let res = r
        .hub
        .configure_telegram(
            &r.ops,
            TelegramInput {
                enabled: true,
                token: None,
                allowed_user_ids: vec![7],
            },
        )
        .await;
    assert!(matches!(res, Err(ChannelError::Local(_))));
    let tg = r.state.config("bot_b1").telegram.unwrap();
    assert!(
        !tg.enabled,
        "saved as on although the offset was not erased"
    );
    assert!(!r.hub.view("bot_b1").telegram.unwrap().enabled);
    r.hub.shutdown();
}

/// Final fix minor 2: same for iMessage: a cursor that cannot be erased leaves the channel
/// saved as off and the poll stopped.
#[tokio::test]
async fn imessage_reset_failure_leaves_the_channel_off() {
    let r = Rig::new().await;
    r.imessage(&r.ops, &[ME]).await.unwrap();
    wait_until("cursor saved", || r.state.imessage_cursor().is_some()).await;
    r.hub.disable("bot_b1", ChannelKind::Imessage).await;
    refuse_delete(&r, fondation_bots::channels::config::KV_IMESSAGE_CURSOR);
    assert!(matches!(
        r.imessage(&r.ops, &[ME]).await,
        Err(ChannelError::Local(_))
    ));
    let im = r.state.config("bot_b1").imessage.unwrap();
    assert!(
        !im.enabled,
        "saved as on although the cursor was not erased"
    );
    let before = imessage_polls(&r);
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(imessage_polls(&r), before, "the poll started");
    r.hub.shutdown();
}

/// Holds every push until released, then writes the entry to the bots' inbox: a batch still
/// on its way while the channel is turned off.
struct HoldingSink {
    store: Arc<FondationStore>,
    entered: tokio::sync::Notify,
    release: tokio::sync::Notify,
    pushed: AtomicUsize,
}

#[async_trait]
impl InboxSink for HoldingSink {
    async fn push(
        &self,
        bot_id: &str,
        source: InboxSource,
        source_ref: String,
        body: String,
    ) -> Result<(), String> {
        self.entered.notify_one();
        self.release.notified().await;
        BotStore::new(self.store.clone())
            .push_inbox(
                fondation_bots::NewInboxEntry {
                    bot_id: bot_id.into(),
                    source,
                    source_ref: Some(source_ref),
                    coalesce_key: None,
                    body,
                    origin: InboxOrigin::Local,
                },
                1,
            )
            .map_err(|e| e.to_string())?;
        self.pushed.fetch_add(1, Ordering::SeqCst);
        Ok(())
    }
}

/// A hub whose Telegram poll (allowed: `ids`) is connected and whose first push from `from`
/// is held in a [`HoldingSink`].
async fn hub_with_a_held_push(
    r: &Rig,
    ids: Vec<i64>,
    from: i64,
) -> (Arc<ChannelHub>, Arc<HoldingSink>) {
    let sink = Arc::new(HoldingSink {
        store: r.store.clone(),
        entered: tokio::sync::Notify::new(),
        release: tokio::sync::Notify::new(),
        pushed: AtomicUsize::new(0),
    });
    let hub = ChannelHub::new(ChannelDeps {
        store: r.store.clone(),
        sink: sink.clone(),
        vault: r.vault.clone(),
        helper: r.helper.clone(),
        telegram_api_url: r.tg.url.clone(),
        imessage_supported: true,
    });
    hub.configure_telegram(
        &r.ops,
        TelegramInput {
            enabled: true,
            token: Some(TOKEN.into()),
            allowed_user_ids: ids,
        },
    )
    .await
    .unwrap();
    wait_until("connected", || {
        hub.view("bot_b1").telegram.unwrap().status.health == ChannelHealth::Connected
    })
    .await;
    r.tg.push_text(from, "private", "order");
    tokio::time::timeout(Duration::from_secs(10), sink.entered.notified())
        .await
        .expect("push started");
    (hub, sink)
}

/// Final fix minor 1: an entry pushed by a batch still on its way when the channel is turned
/// off is dropped too: the queue is emptied once the poll has stopped.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn disable_drops_an_entry_pushed_while_the_poll_stops() {
    let r = Rig::new().await;
    let (hub, sink) = hub_with_a_held_push(&r, vec![7], 7).await;
    let disabling = {
        let hub = hub.clone();
        tokio::spawn(async move { hub.disable("bot_b1", ChannelKind::Telegram).await })
    };
    tokio::time::sleep(Duration::from_millis(300)).await;
    sink.release.notify_one();
    disabling.await.unwrap();
    assert_eq!(sink.pushed.load(Ordering::SeqCst), 1);
    let pending = BotStore::new(r.store.clone()).pending("bot_b1").unwrap();
    assert!(
        pending.is_empty(),
        "an entry pushed while the poll stopped is still pending"
    );
    hub.shutdown();
}

/// Final fix minor 1: a sender removed while the poll keeps running: an entry its batch was
/// pushing at that moment does not stay queued either.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn removed_sender_entry_pushed_meanwhile_is_dropped() {
    let r = Rig::new().await;
    let (hub, sink) = hub_with_a_held_push(&r, vec![7, 8], 8).await;
    let configuring = {
        let hub = hub.clone();
        let ops = r.ops.clone();
        tokio::spawn(async move {
            hub.configure_telegram(
                &ops,
                TelegramInput {
                    enabled: true,
                    token: None,
                    allowed_user_ids: vec![7],
                },
            )
            .await
            .map(|_| ())
        })
    };
    tokio::time::sleep(Duration::from_millis(300)).await;
    sink.release.notify_one();
    configuring.await.unwrap().unwrap();
    wait_until("push done", || sink.pushed.load(Ordering::SeqCst) == 1).await;
    let pending = BotStore::new(r.store.clone()).pending("bot_b1").unwrap();
    assert!(
        pending.is_empty(),
        "an entry of the removed sender is still pending"
    );
    hub.shutdown();
}
