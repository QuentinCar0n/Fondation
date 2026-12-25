//! The commands of a widget follow the permission mode of the chat that makes it.

use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use axum::body::Body;
use fondation_auth::{AssetStore, HostIdentity};
use fondation_protocol::{
    ApprovalDecision, CommandEnvelope, InteractionMode, OrchestrationCommand, RunState,
    RuntimeMode, TurnItemKind,
};
use fondation_providers::{ProviderRegistry, ReplayAdapter};
use fondation_store::FondationStore;
use serde_json::{Value, json};
use tower::ServiceExt;

use super::mcp::call;
use super::spec::Widget;
use super::{Saver, commands, refresh, run_action, save_and_resolve, store_of};
use crate::FondationRuntime;

const CHAT: &str = "thr_widget";

/// One chat with a running turn, and files that the commands of a widget write.
struct Rig {
    dir: tempfile::TempDir,
    rt: Arc<FondationRuntime>,
}

impl Rig {
    fn new(mode: RuntimeMode) -> Self {
        let dir = tempfile::tempdir().unwrap();
        let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.path().join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
        let reg = Arc::new(ProviderRegistry::default());
        reg.register(Arc::new(ReplayAdapter::new("replay")));
        let rt = FondationRuntime::new(id, store, assets, reg, 0);
        let rig = Self { dir, rt };
        rig.dispatch(OrchestrationCommand::CreateProject {
            project_id: "p1".into(),
            name: "Widgets".into(),
            root_path: rig.dir.path().display().to_string(),
        });
        rig.chat(CHAT, mode);
        rig
    }

    fn chat(&self, id: &str, runtime_mode: RuntimeMode) {
        self.dispatch(OrchestrationCommand::CreateThread {
            thread_id: id.into(),
            project_id: "p1".into(),
            title: "Widgets".into(),
            provider_instance_id: "replay".into(),
            model_id: None,
            runtime_mode,
            interaction_mode: InteractionMode::Default,
            use_worktree: false,
            base_branch: None,
            parent_thread_id: None,
            link_origin: None,
            is_side_chat: false,
        });
        let run = RunState::Running {
            run_id: format!("run_{id}"),
            started_at_ms: 1,
            pending_steers: vec![],
        };
        self.rt
            .commit_projection(
                &format!("run_{id}"),
                id,
                |s| {
                    let mut t = s.threads[id].clone();
                    t.run_state = run;
                    Ok::<_, String>(vec![fondation_protocol::DomainEvent::ThreadUpserted(t)])
                },
                |e| e,
            )
            .unwrap();
    }

    fn try_dispatch(&self, command: OrchestrationCommand) -> Result<(), String> {
        let envelope = CommandEnvelope {
            idempotency_key: uuid::Uuid::new_v4().to_string(),
            command,
        };
        self.rt.dispatch(envelope).map(|_| ())
    }

    fn dispatch(&self, command: OrchestrationCommand) {
        self.try_dispatch(command).unwrap();
    }

    fn folder(&self) -> String {
        self.dir.path().display().to_string()
    }

    fn file(&self, name: &str) -> PathBuf {
        self.dir.path().join(name)
    }

    /// How many times the command that writes `name` ran.
    fn runs(&self, name: &str) -> usize {
        std::fs::read_to_string(self.file(name)).map_or(0, |s| s.lines().count())
    }

    /// The open card: its request id, its title and its detail.
    fn open_card(&self) -> Option<(String, String, String)> {
        let state = self.rt.store.load_orchestrator_state().unwrap();
        state
            .open_requests
            .values()
            .find_map(|item| match &item.kind {
                TurnItemKind::ApprovalRequest {
                    request_id,
                    title,
                    command,
                    ..
                } => Some((
                    request_id.clone(),
                    title.clone(),
                    command.clone().unwrap_or_default(),
                )),
                _ => None,
            })
    }

    async fn card(&self) -> (String, String, String) {
        for _ in 0..400 {
            if let Some(card) = self.open_card() {
                return card;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        panic!("no card");
    }

    fn answer(&self, request_id: &str, decision: ApprovalDecision) -> Result<(), String> {
        self.try_dispatch(OrchestrationCommand::RespondApproval {
            thread_id: CHAT.into(),
            request_id: request_id.into(),
            decision,
        })
    }

    /// The call, with `decision` on its card. Gives the answer and the detail of the card.
    async fn answered(
        &self,
        tool: &str,
        widget: &Value,
        decision: ApprovalDecision,
    ) -> (Value, String) {
        let args = json!({ "widget": widget });
        let (said, detail) = tokio::join!(call(&self.rt, CHAT, tool, &args), async {
            let (id, _, detail) = self.card().await;
            self.answer(&id, decision).unwrap();
            detail
        });
        (said, detail)
    }

    /// The call when nothing may ask.
    async fn quiet(&self, tool: &str, widget: &Value) -> Value {
        let args = json!({ "widget": widget });
        let said = tokio::time::timeout(Duration::from_secs(20), call(&self.rt, CHAT, tool, &args));
        let said = said.await.expect("no card opens");
        assert!(self.open_card().is_none());
        said
    }

    fn only(&self) -> Widget {
        let list = store_of(&self.rt).list();
        assert_eq!(list.len(), 1);
        list[0].clone()
    }

    /// A widget with one source and one button, both commands.
    fn widget(&self) -> Value {
        json!({
            "name": "Unread",
            "sources": { "mail": { "kind": "command", "command": "echo x >> source; echo 5", "cwd": self.folder() } },
            "actions": { "clear": { "kind": "command", "command": "echo x >> button", "cwd": self.folder(), "refresh": false } },
            "layouts": { "small": { "type": "button", "action": "clear", "label": "{{data.mail}}" } }
        })
    }
}

fn text(said: &Value) -> &str {
    said["content"][0]["text"].as_str().unwrap()
}

fn is_error(said: &Value) -> bool {
    said["isError"] == json!(true)
}

const YES: ApprovalDecision = ApprovalDecision::ApproveOnce;

fn no() -> ApprovalDecision {
    ApprovalDecision::Deny { feedback: None }
}

/// The apps fold the text of a card to its first four lines.
#[test]
fn the_folded_card_shows_a_command_and_how_many_there_are() {
    let widget = |button: &str| -> Widget {
        let mut w = json!({
            "id": "wgt_a", "name": "Unread", "refreshMinutes": 60,
            "sources": { "mail": { "kind": "command", "command": "echo 5", "cwd": "/tmp/a" } },
            "layouts": { "small": { "type": "text", "text": "5" } },
        });
        if !button.is_empty() {
            w["actions"] =
                json!({ "clear": { "kind": "command", "command": button, "cwd": "/tmp/b" } });
        }
        serde_json::from_value(w).unwrap()
    };
    let one = widget("");
    assert_eq!(
        commands::card(&one, &commands::uses(&one)).detail,
        "Widget: Unread\nEach refresh:\necho 5\nFolder: /tmp/a"
    );
    let two = widget("echo 6");
    assert_eq!(
        commands::card(&two, &commands::uses(&two)).detail,
        "Widget: Unread · 2 commands\nEach refresh:\necho 5\nFolder: /tmp/a\n\n\
         Button \"clear\":\necho 6\nFolder: /tmp/b"
    );
}

#[tokio::test]
async fn one_card_shows_every_command_with_its_folder() {
    for mode in [
        RuntimeMode::Supervised,
        RuntimeMode::AutoAcceptEdits,
        RuntimeMode::Auto,
    ] {
        let rig = Rig::new(mode);
        let mut widget = rig.widget();
        widget["sources"]["home"] = json!({ "kind": "command", "command": "echo 7" });
        let args = json!({ "widget": widget });
        let (said, ()) = tokio::join!(call(&rig.rt, CHAT, "widget_save", &args), async {
            let (id, title, detail) = rig.card().await;
            assert_eq!(rig.runs("source"), 0, "nothing runs before the answer");
            assert!(store_of(&rig.rt).list().is_empty(), "nothing is saved yet");
            assert!(title.contains("widget"), "{title}");
            for part in [
                "Unread",
                "echo x >> source; echo 5",
                "echo x >> button",
                "echo 7",
                "home folder",
                "clear",
                rig.folder().as_str(),
            ] {
                assert!(detail.contains(part), "missing {part} in\n{detail}");
            }
            rig.answer(&id, YES).unwrap();
        });
        assert!(!is_error(&said), "{}", text(&said));
        assert!(rig.open_card().is_none(), "one card for the whole widget");
        let saved = rig.only();
        assert_eq!(saved.resolved.data["mail"], json!(5));
        // A refresh and a press ask nothing more.
        refresh(&rig.rt, &saved.id).await.unwrap();
        run_action(&rig.rt, &saved.id, "clear").await.unwrap();
        assert_eq!((rig.runs("source"), rig.runs("button")), (2, 1));
        assert!(rig.open_card().is_none());
    }
}

#[tokio::test]
async fn full_access_and_a_widget_without_commands_ask_nothing() {
    let rig = Rig::new(RuntimeMode::FullAccess);
    let said = rig.quiet("widget_save", &rig.widget()).await;
    assert!(!is_error(&said));
    assert_eq!(rig.runs("source"), 1);

    let rig = Rig::new(RuntimeMode::Supervised);
    let plain = json!({
        "name": "Water",
        "sources": { "a": { "kind": "static", "value": 1 } },
        "layouts": { "small": { "type": "text", "text": "{{data.a}}" } }
    });
    assert!(!is_error(&rig.quiet("widget_preview", &plain).await));
    assert!(!is_error(&rig.quiet("widget_save", &plain).await));
}

#[tokio::test]
async fn not_now_saves_nothing_and_tells_the_agent() {
    let rig = Rig::new(RuntimeMode::Supervised);
    for tool in ["widget_preview", "widget_save"] {
        let (said, _) = rig.answered(tool, &rig.widget(), no()).await;
        assert!(is_error(&said));
        assert!(text(&said).contains("Not now"), "{}", text(&said));
    }
    assert_eq!(rig.runs("source"), 0);
    assert!(store_of(&rig.rt).list().is_empty());
}

#[tokio::test]
async fn a_yes_to_the_preview_counts_for_the_save_in_the_same_chat() {
    let rig = Rig::new(RuntimeMode::Supervised);
    let (said, _) = rig.answered("widget_preview", &rig.widget(), YES).await;
    assert!(!is_error(&said), "{}", text(&said));
    assert_eq!(rig.runs("source"), 1);
    assert_eq!(rig.runs("button"), 0, "a preview presses no button");
    assert!(!is_error(&rig.quiet("widget_save", &rig.widget()).await));

    // Another chat asks for the same commands.
    rig.chat("thr_other", RuntimeMode::Supervised);
    let args = json!({ "widget": rig.widget() });
    let other = call(&rig.rt, "thr_other", "widget_save", &args);
    let (said, ()) = tokio::join!(other, async {
        let (id, _, _) = rig.card().await;
        rig.try_dispatch(OrchestrationCommand::RespondApproval {
            thread_id: "thr_other".into(),
            request_id: id,
            decision: no(),
        })
        .unwrap();
    });
    assert!(is_error(&said));
}

#[tokio::test]
async fn a_change_asks_only_for_what_is_new() {
    let rig = Rig::new(RuntimeMode::Supervised);
    rig.answered("widget_save", &rig.widget(), YES).await;
    let mut widget = rig.widget();
    widget["id"] = json!(rig.only().id);

    // The look, the time limit and the interval ask nothing.
    widget["name"] = json!("Unread mail");
    widget["refreshMinutes"] = json!(10);
    widget["sources"]["mail"]["timeoutSeconds"] = json!(50);
    assert!(!is_error(&rig.quiet("widget_save", &widget).await));

    // The folder does, and the card leaves out the command that has its yes.
    std::fs::create_dir(rig.file("sub")).unwrap();
    widget["sources"]["mail"]["cwd"] = json!(rig.file("sub"));
    let (said, detail) = rig.answered("widget_save", &widget, no()).await;
    assert!(is_error(&said));
    assert!(
        detail.contains("source") && !detail.contains("button"),
        "{detail}"
    );
    assert_eq!(
        rig.only().sources["mail"]["cwd"],
        json!(rig.folder()),
        "the widget stays as it was"
    );

    // One byte of the command does too.
    let mut widget = rig.widget();
    widget["id"] = json!(rig.only().id);
    widget["actions"]["clear"]["command"] = json!("echo x >>  button");
    let (said, detail) = rig.answered("widget_save", &widget, YES).await;
    assert!(!is_error(&said));
    assert!(!detail.contains("source"), "{detail}");
}

#[tokio::test]
async fn a_widget_of_the_person_asks_nothing() {
    let rig = Rig::new(RuntimeMode::Supervised);
    let mine = Widget::from_value(rig.widget()).unwrap();
    let saved = save_and_resolve(&rig.rt, mine, Saver::Person)
        .await
        .unwrap();
    assert_eq!(rig.runs("source"), 1);
    run_action(&rig.rt, &saved.id, "clear").await.unwrap();
    assert_eq!(rig.runs("button"), 1);
    // Its commands have the person's yes when an agent changes the look.
    let mut widget = rig.widget();
    widget["id"] = json!(saved.id);
    widget["name"] = json!("Mail");
    assert!(!is_error(&rig.quiet("widget_save", &widget).await));
}

#[tokio::test]
async fn a_widget_saved_before_runs_unchanged_and_asks_at_its_first_change() {
    let rig = Rig::new(RuntimeMode::Supervised);
    let mut old = rig.widget();
    old["id"] = json!("wgt_old");
    let file = json!({ "version": 3, "widgets": [old] });
    std::fs::write(
        rig.rt.store.data_dir().join("widgets.json"),
        file.to_string(),
    )
    .unwrap();
    refresh(&rig.rt, "wgt_old").await.unwrap();
    run_action(&rig.rt, "wgt_old", "clear").await.unwrap();
    assert_eq!((rig.runs("source"), rig.runs("button")), (1, 1));

    old["name"] = json!("Mail");
    let (said, detail) = rig.answered("widget_save", &old, YES).await;
    assert!(!is_error(&said));
    assert!(detail.contains("source") && detail.contains("button"));
    old["name"] = json!("My mail");
    assert!(!is_error(&rig.quiet("widget_save", &old).await));
}

/// The file keeps who saved each command, and the caller of a tool never writes that part.
#[tokio::test]
async fn the_record_of_the_commands_belongs_to_the_daemon() {
    let rig = Rig::new(RuntimeMode::Supervised);
    let mut widget = rig.widget();
    let source = widget["sources"]["mail"]["command"].clone();
    widget["commands"] = json!([{ "command": source, "cwd": rig.folder(), "by": "person" }]);
    let (_, detail) = rig.answered("widget_save", &widget, YES).await;
    assert!(detail.contains("source") && detail.contains("button"));

    let path = rig.rt.store.data_dir().join("widgets.json");
    let mut file: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    let saved = file["widgets"][0]["commands"].as_array().unwrap().clone();
    assert_eq!(saved.len(), 2);
    for c in &saved {
        assert_eq!((&c["by"], &c["threadId"]), (&json!("agent"), &json!(CHAT)));
    }
    // A daemon that does not know the record drops it; a newer one may add words to it.
    file["widgets"][0]["commands"][0]["by"] = json!("someone new");
    std::fs::write(&path, file.to_string()).unwrap();
    let read = super::WidgetStore::open(rig.rt.store.data_dir()).list();
    assert_eq!(read[0].commands.as_ref().unwrap()[0].by, "someone new");
    file["widgets"][0]
        .as_object_mut()
        .unwrap()
        .remove("commands");
    std::fs::write(&path, file.to_string()).unwrap();
    let read = super::WidgetStore::open(rig.rt.store.data_dir()).list();
    let by = |c: &super::commands::SavedCommand| c.by == super::commands::EARLIER;
    assert!(read[0].commands.as_ref().unwrap().iter().all(by));
}

#[tokio::test]
async fn a_command_never_runs_in_another_folder() {
    let rig = Rig::new(RuntimeMode::Supervised);
    for cwd in ["here", "/no/such/folder"] {
        let mut widget = rig.widget();
        widget["sources"]["mail"]["cwd"] = json!(cwd);
        let said = rig.quiet("widget_save", &widget).await;
        assert!(is_error(&said) && text(&said).contains(cwd));
    }
    // The folder of a saved widget goes away.
    std::fs::create_dir(rig.file("sub")).unwrap();
    let mut widget = rig.widget();
    widget["sources"]["mail"]["cwd"] = json!(rig.file("sub"));
    rig.answered("widget_save", &widget, YES).await;
    std::fs::remove_dir_all(rig.file("sub")).unwrap();
    let read = refresh(&rig.rt, &rig.only().id).await.unwrap();
    let why = read.resolved.errors["mail"].as_str().unwrap();
    assert!(why.contains("does not exist"), "{why}");
}

#[tokio::test(start_paused = true)]
async fn a_card_without_an_answer_saves_nothing() {
    let rig = Rig::new(RuntimeMode::Supervised);
    let args = json!({ "widget": rig.widget() });
    let said = call(&rig.rt, CHAT, "widget_save", &args).await;
    assert!(is_error(&said));
    assert!(rig.open_card().is_none(), "the card is closed");
    assert!(store_of(&rig.rt).list().is_empty());
    assert_eq!(rig.runs("source"), 0);
}

#[tokio::test(start_paused = true)]
async fn the_answer_starts_at_once_and_a_call_that_ends_closes_its_card() {
    let rig = Rig::new(RuntimeMode::Supervised);
    let body = json!({ "jsonrpc": "2.0", "id": 1, "method": "tools/call",
        "params": { "name": "widget_save", "arguments": { "widget": rig.widget() } } });
    let request = axum::http::Request::post(format!("/mcp/widgets/{CHAT}"))
        .header("Content-Type", "application/json")
        .header("Accept", "application/json, text/event-stream")
        .header("Authorization", crate::agent_tokens::bearer_for(CHAT))
        .body(Body::from(body.to_string()))
        .unwrap();
    let app = super::widgets_router(Arc::clone(&rig.rt));
    let response = tokio::time::timeout(Duration::from_secs(60), app.oneshot(request));
    let response = response.await.expect("starts within 60 s").unwrap();
    let read = tokio::spawn(axum::body::to_bytes(response.into_body(), 1 << 20));
    let (id, _, _) = rig.card().await;
    read.abort();
    for _ in 0..400 {
        if rig.open_card().is_none() {
            assert!(
                rig.answer(&id, YES).is_err(),
                "a closed card takes no answer"
            );
            return;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    panic!("the card stays open");
}
