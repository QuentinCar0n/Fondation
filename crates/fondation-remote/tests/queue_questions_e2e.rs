//! Bout en bout, provider replay : une question à plusieurs volets (T3 `pendingUserInput.questions`,
//! `multiSelect`, `minSelections`) bloque le tour, un message envoyé pendant ce tour part dans la
//! file (T3 `ThreadQueueControl`), puis la réponse validée termine le tour et la file se vide.

mod app_auth;

use std::collections::BTreeMap;
use std::sync::Arc;
use std::time::{Duration, Instant};

use fondation_auth::{AssetStore, HostIdentity};
use fondation_protocol::{
    CommandEnvelope, InteractionMode, OrchestrationCommand, RunState, RuntimeMode, TurnItemKind,
    UserInputAnswer,
};
use fondation_providers::{ProviderRegistry, ReplayAdapter};
use fondation_remote::{FondationRuntime, build_router};
use fondation_store::FondationStore;
use tokio::net::TcpListener;

async fn server() -> (String, tempfile::TempDir, Arc<FondationRuntime>) {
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
    (format!("http://127.0.0.1:{port}"), dir, rt)
}

fn dispatch(
    rt: &Arc<FondationRuntime>,
    key: &str,
    command: OrchestrationCommand,
) -> Result<(), String> {
    rt.dispatch(CommandEnvelope {
        idempotency_key: key.into(),
        command,
    })
    .map(|_| ())
}

fn setup(rt: &Arc<FondationRuntime>, dir: &std::path::Path, tid: &str) {
    dispatch(
        rt,
        &format!("p_{tid}"),
        OrchestrationCommand::CreateProject {
            project_id: format!("p_{tid}"),
            name: "Queue".into(),
            root_path: dir.display().to_string(),
        },
    )
    .unwrap();
    dispatch(
        rt,
        &format!("t_{tid}"),
        OrchestrationCommand::CreateThread {
            thread_id: tid.into(),
            project_id: format!("p_{tid}"),
            title: "Questions".into(),
            provider_instance_id: "replay".into(),
            model_id: Some("replay-v1".into()),
            runtime_mode: RuntimeMode::Auto,
            interaction_mode: InteractionMode::Default,
            use_worktree: false,
            base_branch: None,
            parent_thread_id: None,
            link_origin: None,
            is_side_chat: false,
        },
    )
    .unwrap();
}

fn send(rt: &Arc<FondationRuntime>, tid: &str, run: &str, text: &str) {
    dispatch(
        rt,
        run,
        OrchestrationCommand::SendTurn {
            sender: None,
            model_options: None,
            thread_id: tid.into(),
            run_id: run.into(),
            text: text.into(),
            attachments: vec![],
            model_id: None,
            provider_instance_id: None,
            runtime_mode: None,
            interaction_mode: None,
        },
    )
    .unwrap();
}

async fn wait_for<T>(mut f: impl FnMut() -> Option<T>) -> T {
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        if let Some(v) = f() {
            return v;
        }
        assert!(Instant::now() < deadline, "condition not met in 5 s");
        tokio::time::sleep(Duration::from_millis(30)).await;
    }
}

fn open_request(rt: &FondationRuntime) -> Option<String> {
    rt.store
        .load_orchestrator_state()
        .unwrap()
        .open_requests
        .keys()
        .next()
        .cloned()
}

fn request_item(rt: &FondationRuntime, tid: &str) -> Option<TurnItemKind> {
    rt.store
        .get_thread_page(tid, None, 80)
        .unwrap()
        .items
        .into_iter()
        .find(|i| matches!(i.kind, TurnItemKind::UserInputRequest { .. }))
        .map(|i| i.kind)
}

#[tokio::test]
async fn multi_question_request_validates_answers_and_drains_the_queue() {
    let (base, dir, rt) = server().await;
    setup(&rt, dir.path(), "tq");
    send(&rt, "tq", "r_form", "Prépare la version /question form");
    let req = wait_for(|| open_request(&rt)).await;

    // La demande porte deux questions, la première en choix multiple d'au moins 2 options.
    match request_item(&rt, "tq").unwrap() {
        TurnItemKind::UserInputRequest {
            questions,
            dismissible,
            ..
        } => {
            assert_eq!(questions.len(), 2);
            assert!(questions[0].multi_select);
            assert_eq!(questions[0].min_selections, Some(2));
            assert_eq!(
                questions[1].options[0].description.as_deref(),
                Some("Testeurs internes, sans revue.")
            );
            assert!(dismissible);
        }
        other => panic!("{other:?}"),
    }

    // La liste montre « Input » et non « Approval » (T3 thread-list-v2-items).
    let st = rt.store.load_orchestrator_state().unwrap();
    assert_eq!(
        st.threads["tq"].pending_request_kind.as_deref(),
        Some("user_input")
    );

    // Pendant le tour, un message part dans la file (T3 "Queue") et se liste en HTTP.
    dispatch(
        &rt,
        "q1",
        OrchestrationCommand::QueueTurn {
            thread_id: "tq".into(),
            run_id: "r_next".into(),
            text: "Ensuite, écris les notes de version".into(),
            attachments: vec![],
            sender: None,
        },
    )
    .unwrap();
    let http = app_auth::http(rt.store.data_dir());
    let listed: serde_json::Value = http
        .get(format!("{base}/api/threads/tq/queue"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(
        listed["queued"].as_array().map(|a| a.len()),
        Some(1),
        "{listed}"
    );

    let respond =
        |answers: BTreeMap<String, UserInputAnswer>| OrchestrationCommand::RespondUserInput {
            thread_id: "tq".into(),
            request_id: req.clone(),
            answer: String::new(),
            attachments: vec![],
            answers,
        };
    let mut answers = BTreeMap::new();
    answers.insert(
        "platforms".to_string(),
        UserInputAnswer::Choices(vec!["iOS".into()]),
    );
    answers.insert(
        "channel".to_string(),
        UserInputAnswer::Text("App Store".into()),
    );
    // Une seule plateforme : sous le minimum, refusé par HTTP comme par dispatch.
    let refused = http
        .post(format!("{base}/api/dispatch"))
        .json(&serde_json::json!({
            "idempotency_key": "bad",
            "command": {"type": "respond_user_input", "thread_id": "tq", "request_id": req,
                         "answer": "", "answers": {"platforms": ["iOS"], "channel": "App Store"}}
        }))
        .send()
        .await
        .unwrap();
    assert_eq!(refused.status(), 400);
    assert!(refused.text().await.unwrap().contains("at least 2"));
    assert!(dispatch(&rt, "bad2", respond(answers.clone())).is_err());

    answers.insert(
        "platforms".to_string(),
        UserInputAnswer::Choices(vec!["iOS".into(), "macOS".into()]),
    );
    dispatch(&rt, "good", respond(answers)).unwrap();

    // La réponse est gardée par question et l'agent lit un bloc par question.
    match request_item(&rt, "tq").unwrap() {
        TurnItemKind::UserInputRequest {
            answers, answer, ..
        } => {
            assert_eq!(
                answers["platforms"],
                UserInputAnswer::Choices(vec!["iOS".into(), "macOS".into()])
            );
            assert!(answer.unwrap().contains("iOS, macOS"));
        }
        other => panic!("{other:?}"),
    }
    let st = rt.store.load_orchestrator_state().unwrap();
    assert_eq!(st.threads["tq"].pending_request_kind, None);
    // Le tour se termine, puis la file part toute seule : le message en attente devient un tour.
    wait_for(|| {
        rt.store
            .list_queued_turns("tq")
            .unwrap()
            .is_empty()
            .then_some(())
    })
    .await;
    let page = rt.store.get_thread_page("tq", None, 80).unwrap();
    assert!(page.items.iter().any(|i| matches!(&i.kind,
        TurnItemKind::UserMessage { text, .. } if text.contains("notes de version"))));
}

#[tokio::test]
async fn a_dismissible_question_can_be_dismissed() {
    let (_base, dir, rt) = server().await;
    setup(&rt, dir.path(), "td");
    send(&rt, "td", "r_d", "/question form");
    let req = wait_for(|| open_request(&rt)).await;
    dispatch(
        &rt,
        "dismiss",
        OrchestrationCommand::DismissUserInput {
            thread_id: "td".into(),
            request_id: req,
        },
    )
    .unwrap();
    // The turn is over, checkpoint included: the next `send` would hit a busy thread before.
    wait_for(|| {
        let st = rt.store.load_orchestrator_state().unwrap();
        matches!(
            st.threads["td"].run_state,
            RunState::Idle
                | RunState::Completed { .. }
                | RunState::Cancelled { .. }
                | RunState::Failed { .. }
        )
        .then_some(())
    })
    .await;
    match request_item(&rt, "td").unwrap() {
        TurnItemKind::UserInputRequest { answer, .. } => {
            assert_eq!(
                answer.as_deref(),
                Some(fondation_orchestrator::USER_INPUT_DISMISSED)
            );
        }
        other => panic!("{other:?}"),
    }

    // Une question simple (non refusable) ne se ferme pas sans réponse.
    send(&rt, "td", "r_s", "/question");
    let req = wait_for(|| open_request(&rt)).await;
    assert!(
        dispatch(
            &rt,
            "dismiss2",
            OrchestrationCommand::DismissUserInput {
                thread_id: "td".into(),
                request_id: req,
            }
        )
        .is_err()
    );
}
