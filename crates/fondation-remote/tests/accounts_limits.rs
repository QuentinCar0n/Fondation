//! A thread that reaches its usage limit on account A, replay provider: offer (the thread
//! waits, A is marked limited), continue-with (the next turn runs on B), switch (automatic,
//! once per hour) and wait. `/usagelimit` makes the replay turn report a limit after 6 s.

use std::path::PathBuf;
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant};

use fondation_auth::{AssetStore, HostIdentity};
use fondation_protocol::{
    CommandEnvelope, InteractionMode, OrchestrationCommand, RunState, RuntimeMode, TurnItemKind,
};
use fondation_providers::{ProviderRegistry, ReplayAdapter};
use fondation_remote::accounts::limit_policy::LimitBook;
use fondation_remote::{FondationRuntime, build_router};
use fondation_store::FondationStore;
use serde_json::{Value, json};
use tokio::net::TcpListener;

fn fake_home() {
    static HOME: OnceLock<PathBuf> = OnceLock::new();
    HOME.get_or_init(|| {
        let dir =
            std::env::temp_dir().join(format!("fu-limits-home-{}", uuid::Uuid::now_v7().simple()));
        std::fs::create_dir_all(&dir).unwrap();
        // SAFETY: set once, before the first runtime of this test binary reads it.
        unsafe { std::env::set_var("HOME", &dir) };
        dir
    });
}

struct Bench {
    base: String,
    rt: Arc<FondationRuntime>,
    _dir: tempfile::TempDir,
    http: reqwest::Client,
    a: String,
    b: String,
}

async fn bench(action: &str) -> Bench {
    fake_home();
    let dir = tempfile::tempdir().unwrap();
    let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(&dir.path().join("data")).unwrap());
    let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
    let reg = Arc::new(ProviderRegistry::default());
    reg.register(Arc::new(ReplayAdapter::new("replay")));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let rt = FondationRuntime::new(id, store, assets, reg, port);
    let mut settings = rt.store.get_settings().unwrap();
    settings.account_limit_action = serde_json::from_value(json!(action)).unwrap();
    rt.store.save_settings(&settings, 1).unwrap();
    let app = build_router(Arc::clone(&rt));
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let http = authed_client(&rt);
    let mut b = Bench {
        base: format!("http://127.0.0.1:{port}"),
        rt,
        _dir: dir,
        http,
        a: String::new(),
        b: String::new(),
    };
    b.a = b.create("A").await;
    b.b = b.create("B").await;
    // The provider's main account (instance `replay`) is a candidate too, and the oldest one:
    // mark it limited so an automatic switch from A lands on B.
    let mut book = LimitBook::default();
    book.record("replay", now_ms() + 3_600_000, now_ms());
    b.rt.store
        .put_kv(
            "accounts.limit_book.v1",
            &serde_json::to_value(&book).unwrap(),
            now_ms(),
        )
        .unwrap();
    b
}

impl Bench {
    async fn create(&self, label: &str) -> String {
        let v: Value = self
            .http
            .post(format!("{}/api/accounts", self.base))
            .json(&json!({"provider": "replay", "label": label}))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        v["id"].as_str().unwrap().to_string()
    }

    async fn accounts(&self) -> Vec<Value> {
        self.http
            .get(format!("{}/api/accounts", self.base))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap()
    }

    async fn continue_with(&self, thread: &str, account: &str) -> (u16, Value) {
        let r = self
            .http
            .post(format!("{}/api/threads/{thread}/continue-with", self.base))
            .json(&json!({"account_id": account}))
            .send()
            .await
            .unwrap();
        (r.status().as_u16(), r.json().await.unwrap_or(Value::Null))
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
                name: "Limits".into(),
                root_path: self._dir.path().display().to_string(),
            },
        );
        self.dispatch(
            &format!("t_{thread}"),
            OrchestrationCommand::CreateThread {
                thread_id: thread.into(),
                project_id: format!("p_{thread}"),
                title: "Limited".into(),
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

    fn thread(&self, thread: &str) -> (String, RunState) {
        let s = self.rt.store.load_orchestrator_state().unwrap();
        let t = &s.threads[thread];
        (t.provider_instance_id.clone(), t.run_state.clone())
    }

    fn notices(&self, thread: &str) -> Vec<String> {
        self.rt
            .store
            .get_thread_page(thread, None, 100)
            .unwrap()
            .items
            .into_iter()
            .filter_map(|i| match i.kind {
                TurnItemKind::SystemNotice { message, .. } => Some(message),
                _ => None,
            })
            .collect()
    }

    async fn limited_until(&self, account: &str) -> Option<i64> {
        self.accounts()
            .await
            .into_iter()
            .find(|a| a["id"] == account)
            .and_then(|a| a["limited_until_ms"].as_i64())
    }
}

async fn wait_for<T>(secs: u64, mut f: impl FnMut() -> Option<T>) -> T {
    let deadline = Instant::now() + Duration::from_secs(secs);
    loop {
        if let Some(v) = f() {
            return v;
        }
        assert!(Instant::now() < deadline, "condition not met in {secs} s");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

fn paused(s: &RunState) -> bool {
    matches!(s, RunState::PausedUsageLimit { .. })
}

fn completed(s: &RunState) -> bool {
    matches!(s, RunState::Completed { .. })
}

fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_millis() as i64
}

#[tokio::test]
async fn offer_leaves_the_thread_paused_and_marks_the_account_limited() {
    let b = bench("offer").await;
    b.thread_on("t1", &b.a);
    b.send("t1", "r1", "work /usagelimit");
    wait_for(20, || paused(&b.thread("t1").1).then_some(())).await;
    // The limit is recorded once the pause is reported.
    let deadline = Instant::now() + Duration::from_secs(5);
    let mut until = None;
    while until.is_none() && Instant::now() < deadline {
        until = b.limited_until(&b.a).await;
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert!(until.expect("A limited") > now_ms());
    assert_eq!(b.limited_until(&b.b).await, None);
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(b.thread("t1").0, b.a);
    assert!(paused(&b.thread("t1").1));
}

#[tokio::test]
async fn continue_with_moves_the_thread_and_runs_the_next_turn_on_b() {
    let b = bench("offer").await;
    b.thread_on("t1", &b.a);
    b.send("t1", "r1", "work /usagelimit");
    wait_for(20, || paused(&b.thread("t1").1).then_some(())).await;
    let (code, v) = b.continue_with("t1", &b.b).await;
    assert_eq!(code, 202, "{v}");
    assert!(v["run_id"].as_str().is_some());
    wait_for(20, || {
        let (inst, state) = b.thread("t1");
        (inst == b.b && completed(&state)).then_some(())
    })
    .await;
    assert!(
        b.notices("t1")
            .contains(&"Continued with B (A reached its limit)".to_string()),
        "{:?}",
        b.notices("t1")
    );
    // B's account row records its use.
    let row = b.rt.store.get_account(&b.b).unwrap().unwrap();
    assert!(row.last_used_at_ms.is_some());
}

#[tokio::test]
async fn switch_continues_automatically_once_per_hour() {
    let b = bench("switch").await;
    b.thread_on("t1", &b.a);
    b.send("t1", "r1", "work /usagelimit");
    wait_for(25, || {
        let (inst, state) = b.thread("t1");
        (inst == b.b && completed(&state)).then_some(())
    })
    .await;
    assert!(
        b.notices("t1")
            .contains(&"Continued with B (A reached its limit)".to_string())
    );
    // B reaches its limit too: the guard keeps the thread on B, and A is still limited.
    b.send("t1", "r2", "again /usagelimit");
    wait_for(20, || paused(&b.thread("t1").1).then_some(())).await;
    tokio::time::sleep(Duration::from_millis(800)).await;
    let (inst, state) = b.thread("t1");
    assert_eq!(inst, b.b);
    assert!(paused(&state));
}

#[tokio::test]
async fn wait_resumes_on_the_same_account() {
    let b = bench("wait").await;
    b.thread_on("t1", &b.a);
    b.send("t1", "r1", "work /usagelimit");
    wait_for(20, || paused(&b.thread("t1").1).then_some(())).await;
    tokio::time::sleep(Duration::from_millis(800)).await;
    let (inst, state) = b.thread("t1");
    assert_eq!(inst, b.a);
    assert!(matches!(
        state,
        RunState::PausedUsageLimit {
            auto_resume: true,
            ..
        }
    ));
}

#[tokio::test]
async fn continue_with_refuses_a_running_thread_and_another_provider() {
    let b = bench("offer").await;
    b.thread_on("t1", &b.a);
    b.send("t1", "r1", "work /longturn 10");
    wait_for(20, || {
        matches!(b.thread("t1").1, RunState::Running { .. }).then_some(())
    })
    .await;
    let (code, v) = b.continue_with("t1", &b.b).await;
    assert_eq!(code, 409, "{v}");
    let (code, _) = b.continue_with("t1", &b.a).await;
    assert_eq!(code, 400);
    let (code, _) = b.continue_with("t1", "acc_unknown").await;
    assert_eq!(code, 404);
    b.dispatch(
        "cancel",
        OrchestrationCommand::CancelRun {
            thread_id: "t1".into(),
            reason: "test".into(),
        },
    );
}

#[tokio::test]
async fn a_running_thread_on_the_limited_account_is_not_touched() {
    let b = bench("switch").await;
    b.thread_on("t1", &b.a);
    b.thread_on("t2", &b.a);
    b.send("t1", "r1", "long /longturn 15");
    wait_for(20, || {
        matches!(b.thread("t1").1, RunState::Running { .. }).then_some(())
    })
    .await;
    b.send("t2", "r2", "work /usagelimit");
    wait_for(25, || {
        let (inst, state) = b.thread("t2");
        (inst == b.b && completed(&state)).then_some(())
    })
    .await;
    let (inst, state) = b.thread("t1");
    assert_eq!(inst, b.a);
    assert!(matches!(state, RunState::Running { .. }));
    b.dispatch(
        "cancel",
        OrchestrationCommand::CancelRun {
            thread_id: "t1".into(),
            reason: "test".into(),
        },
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
