//! `mail_send` over HTTP: the person takes minutes, or the client goes away. A made-up Mail.

use std::sync::atomic::{AtomicUsize, Ordering};

use axum::body::{Body, to_bytes};
use axum::response::Response;
use fondation_auth::{AssetStore, HostIdentity};
use fondation_bots::computer::{HelperClient, HelperError, HelperRequest, HelperResponse};
use fondation_protocol::{
    ApprovalDecision, CommandEnvelope, InteractionMode, OrchestrationCommand, RunState, RuntimeMode,
};
use fondation_providers::{ProviderRegistry, ReplayAdapter};
use fondation_store::FondationStore;
use tokio::time::timeout;
use tower::ServiceExt;

use super::*;

/// Takes 5 seconds for each send and counts them.
#[derive(Default)]
struct Mail {
    started: AtomicUsize,
    sent: AtomicUsize,
}

#[async_trait]
impl HelperClient for Mail {
    async fn call(&self, req: HelperRequest) -> Result<HelperResponse, HelperError> {
        let result = if req.tool == tools::SEND {
            self.started.fetch_add(1, Ordering::SeqCst);
            tokio::time::sleep(Duration::from_secs(5)).await;
            self.sent.fetch_add(1, Ordering::SeqCst);
            json!({ "sent": true })
        } else {
            json!({ "accounts": [{ "id": "ACC1", "name": "Test", "address": "me@example.com" }] })
        };
        Ok(HelperResponse {
            id: String::new(),
            ok: true,
            result: Some(result),
            screenshot_jpeg_b64: None,
            thumb_jpeg_b64: None,
            duration_ms: None,
            error: None,
        })
    }
}

/// One chat with a running turn.
struct Rig {
    _dir: tempfile::TempDir,
    rt: Arc<FondationRuntime>,
    mail: Arc<Mail>,
    thread: String,
}

impl Rig {
    fn new(thread: &str) -> Self {
        Self::in_mode(thread, RuntimeMode::Auto)
    }

    fn in_mode(thread: &str, runtime_mode: RuntimeMode) -> Self {
        let dir = tempfile::tempdir().unwrap();
        let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.path().join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
        let reg = Arc::new(ProviderRegistry::default());
        reg.register(Arc::new(ReplayAdapter::new("replay")));
        let rt = FondationRuntime::new(id, store, assets, reg, 0);
        let mail = Arc::new(Mail::default());
        let helper: Arc<dyn HelperClient> = mail.clone();
        drop(crate::bots_glue::install_with(
            &rt,
            Some(helper),
            Some(dir.path().join("bots")),
        ));
        let on = MailSettings {
            enabled: true,
            accounts: None,
        };
        save(&rt, &on);
        let rig = Self {
            _dir: dir,
            rt,
            mail,
            thread: thread.into(),
        };
        rig.dispatch(OrchestrationCommand::CreateProject {
            project_id: "p1".into(),
            name: "Mail".into(),
            root_path: rig._dir.path().display().to_string(),
        });
        rig.dispatch(OrchestrationCommand::CreateThread {
            thread_id: thread.into(),
            project_id: "p1".into(),
            title: "Mail".into(),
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
            run_id: "r1".into(),
            started_at_ms: 1,
            pending_steers: vec![],
        };
        rig.rt
            .commit_projection(
                "run",
                thread,
                |s| {
                    let mut t = s.threads[thread].clone();
                    t.run_state = run;
                    Ok::<_, String>(vec![fondation_protocol::DomainEvent::ThreadUpserted(t)])
                },
                |e| e,
            )
            .unwrap();
        rig
    }

    fn dispatch(&self, command: OrchestrationCommand) {
        self.try_dispatch(command).unwrap();
    }

    fn try_dispatch(&self, command: OrchestrationCommand) -> Result<(), String> {
        let idempotency_key = uuid::Uuid::new_v4().to_string();
        let envelope = CommandEnvelope {
            idempotency_key,
            command,
        };
        self.rt.dispatch(envelope).map(|_| ())
    }

    /// The call as Claude Code makes it.
    fn call(&self, subject: &str) -> impl Future<Output = Response> + Send + use<> {
        let body = json!({ "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {
            "name": "mail_send",
            "arguments": { "to": ["ann@example.com"], "subject": subject, "body": "Hello" },
        } });
        let request = axum::http::Request::post(format!("/mcp/mail/{}", self.thread))
            .header("Content-Type", "application/json")
            .header("Accept", "application/json, text/event-stream")
            .header(
                "Authorization",
                crate::agent_tokens::bearer_for(&self.thread),
            )
            .body(Body::from(body.to_string()))
            .unwrap();
        let app = apple_mail_router(Arc::clone(&self.rt));
        async move { app.oneshot(request).await.unwrap() }
    }

    fn open_card(&self) -> Option<String> {
        let state = self.rt.store.load_orchestrator_state().unwrap();
        state.open_requests.keys().next().cloned()
    }

    async fn until(&self, what: &str, f: impl Fn(&Self) -> bool) {
        for _ in 0..400 {
            if f(self) {
                return;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        panic!("not reached: {what}");
    }

    async fn card(&self) -> String {
        self.until("a card", |r| r.open_card().is_some()).await;
        self.open_card().unwrap()
    }

    fn allow(&self, card: &str) -> Result<(), String> {
        self.try_dispatch(OrchestrationCommand::RespondApproval {
            thread_id: self.thread.clone(),
            request_id: card.into(),
            decision: ApprovalDecision::ApproveOnce,
        })
    }

    fn sent(&self) -> usize {
        self.mail.sent.load(Ordering::SeqCst)
    }
}

/// The text of the tool's answer, from a stream or from plain JSON.
async fn text(response: Response) -> String {
    let body = to_bytes(response.into_body(), 1 << 20).await.unwrap();
    let body = String::from_utf8(body.to_vec()).unwrap();
    let last = body.lines().rfind(|l| l.starts_with("data: "));
    let v: Value = serde_json::from_str(last.map_or(&body, |l| &l[6..])).unwrap();
    v["result"]["content"][0]["text"].as_str().unwrap().into()
}

const SENT: &str = "Sent with Apple Mail to 1 recipient(s).";
/// Claude Code ends a call whose answer does not start in this time.
const START: Duration = Duration::from_secs(60);

#[tokio::test(start_paused = true)]
async fn a_yes_after_a_minute_is_sent_and_reported() {
    let rig = Rig::new("thr_mail_late");
    let response = timeout(START, rig.call("Thursday")).await;
    let response = response.expect("the answer starts within 60 s");
    let (answer, ()) = tokio::join!(text(response), async {
        let card = rig.card().await;
        tokio::time::sleep(Duration::from_secs(180)).await;
        rig.allow(&card).unwrap();
    });
    assert_eq!(answer, SENT);
    assert_eq!(rig.sent(), 1);
}

/// Full access changes nothing here: a message leaves only after the person's yes.
#[tokio::test(start_paused = true)]
async fn a_message_asks_in_full_access_too() {
    let rig = Rig::in_mode("thr_mail_full", RuntimeMode::FullAccess);
    let call = rig.call("Thursday");
    let (answer, ()) = tokio::join!(async { text(call.await).await }, async {
        let card = rig.card().await;
        assert_eq!(rig.sent(), 0);
        rig.allow(&card).unwrap();
    });
    assert_eq!(answer, SENT);
    assert_eq!(rig.sent(), 1);
}

#[tokio::test(start_paused = true)]
async fn a_call_that_ends_closes_its_card() {
    let rig = Rig::new("thr_mail_gone");
    let call = rig.call("Thursday");
    let call = tokio::spawn(async move { text(call.await).await });
    let card = rig.card().await;
    call.abort();
    rig.until("a closed card", |r| r.open_card().is_none())
        .await;
    assert!(rig.allow(&card).is_err(), "a closed card takes no answer");

    // The next call asks again.
    let call = rig.call("Thursday");
    let (answer, ()) = tokio::join!(async { text(call.await).await }, async {
        let again = rig.card().await;
        assert_ne!(again, card);
        rig.allow(&again).unwrap();
    });
    assert_eq!(answer, SENT);
    assert_eq!(rig.sent(), 1);
}

/// Ends the call once `cut_when` holds after the yes: the message goes once, and the next call
/// says so instead of asking and sending again.
async fn cut_after_the_yes(rig: Rig, cut_when: impl Fn(&Rig) -> bool) {
    let call = rig.call("Thursday");
    let call = tokio::spawn(async move { text(call.await).await });
    let card = rig.card().await;
    rig.allow(&card).unwrap();
    rig.until("the moment of the cut", cut_when).await;
    call.abort();
    assert!(call.await.unwrap_err().is_cancelled());

    let next = rig.call("Thursday");
    let next = async { text(next.await).await };
    let answer = timeout(START, next).await.expect("no second card");
    assert!(answer.contains(SENT), "{answer}");
    assert!(rig.open_card().is_none());
    assert_eq!(rig.sent(), 1);

    // It is said once: the call after that one is a new message.
    let call = rig.call("Friday");
    let (answer, ()) = tokio::join!(async { text(call.await).await }, async {
        let card = rig.card().await;
        rig.allow(&card).unwrap();
    });
    assert_eq!(answer, SENT);
    assert_eq!(rig.sent(), 2);
}

#[tokio::test(start_paused = true)]
async fn a_call_that_ends_while_mail_sends_is_not_sent_twice() {
    let rig = Rig::new("thr_mail_sending");
    cut_after_the_yes(rig, |r| r.mail.started.load(Ordering::SeqCst) == 1).await;
}

#[tokio::test(start_paused = true)]
async fn a_call_that_ends_with_the_yes_is_not_sent_twice() {
    let rig = Rig::new("thr_mail_same_time");
    cut_after_the_yes(rig, |_| true).await;
}
