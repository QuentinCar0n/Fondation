use std::path::Path;

use fondation_auth::{AssetStore, HostIdentity};
use fondation_automations::model::{AutomationTemplate, CostSource, ItemStatus, RunItem};
use fondation_bots::{
    Bot, BotEngine, BotLimits, BotMode, BotPolicy, BotStatus, BotStore, BotWorkspace,
};
use fondation_orchestrator::DELEGATE_ORIGIN;
use fondation_protocol::{
    CommandEnvelope, InteractionMode, OrchestrationCommand, RunState, RuntimeMode, ScheduledTask,
};
use fondation_providers::ProviderRegistry;
use fondation_runtime::secrets::requester_of;
use fondation_store::{FondationStore, STARTED_BY_KEY};
use serde_json::json;

use super::*;
use crate::schedule_options::{ScheduleOptions, save};

struct Rig {
    rt: Arc<FondationRuntime>,
    dir: tempfile::TempDir,
}

fn rig() -> Rig {
    let dir = tempfile::tempdir().unwrap();
    let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(&dir.path().join("db")).unwrap());
    let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
    let rt = FondationRuntime::new(id, store, assets, Arc::new(ProviderRegistry::default()), 0);
    let weak = Arc::downgrade(&rt);
    rt.secrets
        .set_identity(move |thread_id| requester(&weak.upgrade()?, thread_id));
    let rig = Rig { rt, dir };
    rig.send(OrchestrationCommand::CreateProject {
        project_id: "p1".into(),
        name: "Soma".into(),
        root_path: rig.dir.path().display().to_string(),
    });
    rig
}

impl Rig {
    fn send(&self, command: OrchestrationCommand) {
        self.rt
            .dispatch(CommandEnvelope {
                idempotency_key: uuid::Uuid::new_v4().to_string(),
                command,
            })
            .unwrap();
    }

    fn chat(&self, id: &str, parent: Option<&str>, origin: Option<&str>) {
        self.send(OrchestrationCommand::CreateThread {
            thread_id: id.into(),
            project_id: "p1".into(),
            title: id.into(),
            provider_instance_id: "replay".into(),
            model_id: None,
            runtime_mode: RuntimeMode::Auto,
            interaction_mode: InteractionMode::Default,
            use_worktree: false,
            base_branch: None,
            parent_thread_id: parent.map(Into::into),
            link_origin: origin.map(Into::into),
            is_side_chat: false,
        });
    }

    fn key(&self, chat: &str) -> String {
        requester_of(self.rt.core(), chat).key
    }

    /// An automation whose running item works in `chat`. Its id.
    fn automation(&self, chat: &str) -> String {
        let _ = automations_glue::install(&self.rt);
        let art = automations_glue::runtime(&self.rt).unwrap();
        let template = AutomationTemplate::NightlyIssueFixer;
        let a = art.create(template, None, None, None, None).unwrap();
        art.store
            .insert_item(&RunItem {
                id: format!("item_{chat}"),
                run_id: "run".into(),
                automation_id: a.id.clone(),
                project_id: "p1".into(),
                project_name: "Soma".into(),
                number: 1,
                title: "An issue".into(),
                url: String::new(),
                status: ItemStatus::Running,
                tries: 1,
                started_at: Some(1),
                ended_at: None,
                duration_ms: None,
                cost_usd: 0.0,
                cost_source: CostSource::Estimate,
                branch: None,
                pr_url: None,
                report_path: None,
                thread_id: Some(chat.into()),
                summary: None,
                log: String::new(),
                reviewed: false,
            })
            .unwrap();
        a.id
    }

    fn task(&self, id: &str, options: &ScheduleOptions) {
        let task = ScheduledTask {
            id: id.into(),
            project_id: "p1".into(),
            title: "Nightly".into(),
            prompt: "Summarize the day".into(),
            provider_instance_id: "replay".into(),
            runtime_mode: RuntimeMode::Auto,
            interval_secs: 0,
            cron_expr: None,
            enabled: true,
            webhook_token: String::new(),
            last_run_at_ms: None,
            last_thread_id: None,
            run_count: 0,
        };
        self.rt.store.upsert_scheduled_task(&task, 1).unwrap();
        save(&self.rt.store, id, options);
    }
}

#[tokio::test]
async fn an_automation_asks_in_its_own_name() {
    let r = rig();
    r.chat("thr_auto", None, Some("automation"));
    let id = r.automation("thr_auto");
    let who = requester_of(r.rt.core(), "thr_auto");
    assert_eq!(who.key, format!("automation:{id}"));
    assert!(who.title.starts_with("the automation "), "{}", who.title);
}

#[tokio::test]
async fn what_an_agent_of_an_automation_starts_asks_for_the_automation() {
    let r = rig();
    r.chat("thr_auto", None, Some("automation"));
    let key = format!("automation:{}", r.automation("thr_auto"));
    r.chat("thr_child", Some("thr_auto"), Some(DELEGATE_ORIGIN));
    r.chat("thr_grandchild", Some("thr_child"), Some("created_by_tool"));
    r.chat("thr_launched", None, Some("mcp_launch"));
    r.rt.store
        .put_kv(
            &format!("{STARTED_BY_KEY}thr_launched"),
            &json!("thr_auto"),
            1,
        )
        .unwrap();
    for chat in ["thr_child", "thr_grandchild", "thr_launched"] {
        assert_eq!(r.key(chat), key, "{chat}");
    }
    // The user took these over: chats of their own.
    r.chat("thr_fork", Some("thr_auto"), Some("fork"));
    assert_eq!(r.key("thr_fork"), "project:p1");
}

#[tokio::test]
async fn an_automation_that_cannot_be_named_is_never_the_project() {
    let r = rig();
    r.chat("thr_auto", None, Some("automation"));
    r.chat("thr_child", Some("thr_auto"), Some(DELEGATE_ORIGIN));
    // The extension is not there, then its item has no row for this chat.
    assert_eq!(r.key("thr_auto"), "unknown:thr_auto");
    r.automation("thr_other");
    assert_eq!(r.key("thr_auto"), "unknown:thr_auto");
    assert_eq!(r.key("thr_child"), "unknown:thr_child");
    // The chat that delegated the work is gone.
    r.send(OrchestrationCommand::DeleteThread {
        thread_id: "thr_auto".into(),
    });
    let left = r.rt.store.load_orchestrator_state().unwrap();
    assert!(!left.threads.contains_key("thr_auto"));
    if left.threads.contains_key("thr_child") {
        assert_eq!(r.key("thr_child"), "unknown:thr_child");
    }
}

#[tokio::test]
async fn the_first_turn_of_a_scheduled_task_or_a_webhook_is_the_tasks() {
    let r = rig();
    r.task("s1", &ScheduleOptions::default());
    let chat = r.rt.trigger_scheduled_task_with("s1", None).unwrap();
    assert_eq!(r.key(&chat), "schedule:s1");
    let request = json!({ "body": {}, "headers": {}, "query": {} });
    let hook = r.rt.trigger_webhook_run("s1", request, None).unwrap();
    assert_ne!(hook.thread_id, chat);
    let who = requester_of(r.rt.core(), &hook.thread_id);
    assert_eq!(who.key, "schedule:s1");
    assert_eq!(who.title, "the scheduled task Nightly");
    r.chat("thr_child", Some(chat.as_str()), Some(DELEGATE_ORIGIN));
    assert_eq!(r.key("thr_child"), "schedule:s1");
}

/// A task can write in a chat of the user. Its turn is the task's, the user's next one is not.
#[tokio::test]
async fn a_task_in_a_chat_of_the_user_asks_for_the_task() {
    let r = rig();
    r.chat("thr_user", None, None);
    assert_eq!(r.key("thr_user"), "project:p1");
    r.task(
        "s1",
        &ScheduleOptions {
            thread_mode: "continue".into(),
            thread_id: Some("thr_user".into()),
            ..Default::default()
        },
    );
    let chat = r.rt.trigger_scheduled_task_with("s1", None).unwrap();
    assert_eq!(chat, "thr_user");
    assert_eq!(r.key("thr_user"), "schedule:s1");
    // No provider here: the turn fails by itself.
    for _ in 0..100 {
        let state = r.rt.store.load_orchestrator_state().unwrap();
        if matches!(state.threads["thr_user"].run_state, RunState::Failed { .. }) {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    }
    r.send(OrchestrationCommand::SendTurn {
        sender: None,
        model_options: None,
        thread_id: "thr_user".into(),
        run_id: "run_user".into(),
        text: "Thanks".into(),
        attachments: vec![],
        model_id: None,
        provider_instance_id: None,
        runtime_mode: None,
        interaction_mode: None,
    });
    assert_eq!(r.key("thr_user"), "project:p1");
}

fn a_bot(home: &str) -> Bot {
    Bot {
        id: "bot_a".into(),
        name: "Ops".into(),
        avatar: "O".into(),
        persona: "p".into(),
        engine: BotEngine::Provider {
            provider_instance_id: "replay".into(),
            model: "m1".into(),
        },
        mode: BotMode::Auto,
        workspace: BotWorkspace::Session,
        policy: BotPolicy::default(),
        limits: BotLimits::default(),
        home_thread_id: home.into(),
        status: BotStatus::Idle,
        status_reason: None,
        created_at: 1,
        updated_at: 1,
    }
}

#[tokio::test]
async fn a_bot_asks_in_its_own_name() {
    let r = rig();
    let root: &Path = r.dir.path();
    BotStore::new(Arc::clone(&r.rt.store))
        .set_stopped(true, 1)
        .unwrap();
    let _ = bots_glue::install_with(&r.rt, None, Some(root.join("bots")));
    let bots = r.rt.bots().unwrap();
    let home = bots
        .host
        .create_home_thread(&a_bot("pending"), &root.join("work"))
        .unwrap();
    // Its chat is there before its row.
    assert_eq!(r.key(&home), "bot:bot_a");
    bots.store.create_bot(&a_bot(&home)).unwrap();
    let who = requester_of(r.rt.core(), &home);
    assert_eq!(
        (who.key.as_str(), who.title.as_str()),
        ("bot:bot_a", "the bot Ops")
    );
    let spawned = bots_glue::spawn_origin("bot_a");
    r.chat("thr_spawned", None, Some(spawned.as_str()));
    r.chat("thr_child", Some("thr_spawned"), Some(DELEGATE_ORIGIN));
    let made = format!("schedule:{}", bots_glue::bot_task_id("bot_a"));
    r.chat("thr_task", None, Some(made.as_str()));
    for chat in ["thr_spawned", "thr_child", "thr_task"] {
        assert_eq!(r.key(chat), "bot:bot_a", "{chat}");
    }
}
