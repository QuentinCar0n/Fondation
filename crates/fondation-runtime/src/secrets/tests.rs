//! The rule, with managers that exist only here: nothing reads a real one.

use std::collections::BTreeMap;
use std::io::Write;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::time::Duration;

use async_trait::async_trait;
use fondation_auth::{AssetStore, HostIdentity};
use fondation_orchestrator::Decision;
use fondation_protocol::{
    ApprovalDecision, CommandEnvelope, DomainEvent, InteractionMode, OrchestrationCommand,
    OutboxEffect, RuntimeMode, TurnItemKind, UserInputAnswer,
};
use fondation_providers::ProviderRegistry;
use fondation_store::{FondationStore, ForkCopy};
use parking_lot::Mutex;
use serde_json::{Value, json};

use super::*;
use crate::dispatch::{DispatchExecutor, DispatchNotes};
use crate::thread::secret_requests::{self, Answer, consume_ref, request_secret};
use crate::{CoreRuntime, ExtensionApprovals};

mod search;

const VALUE: &str = "hunter2-never-shown";
const USER: &str = "quill@example.test";
const THREAD: &str = "thr_1";

struct FakeSource {
    id: &'static str,
    on: AtomicBool,
    items: Mutex<Result<Vec<SavedItem>, SourceFailure>>,
    server: Option<&'static str>,
    reads: AtomicUsize,
}

impl FakeSource {
    fn with(id: &'static str, items: Vec<SavedItem>) -> Arc<Self> {
        Arc::new(Self {
            id,
            on: AtomicBool::new(true),
            items: Mutex::new(Ok(items)),
            server: None,
            reads: AtomicUsize::new(0),
        })
    }

    fn failing(id: &'static str, status: &str) -> Arc<Self> {
        let s = Self::with(id, vec![]);
        *s.items.lock() = Err(SourceFailure::new(status, "Unlock it, then try again."));
        s
    }

    fn reads(&self) -> usize {
        self.reads.load(Ordering::SeqCst)
    }
}

#[async_trait]
impl SecretSource for FakeSource {
    fn id(&self) -> &str {
        self.id
    }
    fn title(&self) -> &str {
        "FakePass"
    }
    fn enabled(&self) -> bool {
        self.on.load(Ordering::SeqCst)
    }
    fn release(&self) -> Release {
        match self.server {
            Some(s) => Release::Manager { server: s.into() },
            None => Release::Fondation,
        }
    }
    async fn items(&self) -> Result<Vec<SavedItem>, SourceFailure> {
        self.items.lock().clone()
    }
    async fn read(
        &self,
        item: &SavedItem,
        fields: &[WantedField],
        _ask: &Ask,
    ) -> Result<BTreeMap<String, SecretValue>, SourceFailure> {
        self.items.lock().clone()?;
        self.reads.fetch_add(1, Ordering::SeqCst);
        if item.kind == ItemKind::Single {
            return Ok(single_value_field(&item.title, fields)
                .map(|f| (f.name.clone(), SecretValue::new(VALUE.into())))
                .into_iter()
                .collect());
        }
        Ok(fields
            .iter()
            .filter_map(|f| {
                let v = match f.kind {
                    FieldKind::Username => USER,
                    FieldKind::Password | FieldKind::Token => VALUE,
                    _ => return None,
                };
                Some((f.name.clone(), SecretValue::new(v.into())))
            })
            .collect())
    }
}

fn item(id: &str, title: &str, kind: ItemKind, sites: &[&str]) -> SavedItem {
    SavedItem {
        id: id.into(),
        title: title.into(),
        vault: Some("Private".into()),
        account: None,
        sites: sites.iter().map(|s| s.to_string()).collect(),
        kind,
    }
}

fn supabase() -> SavedItem {
    item(
        "it_supa",
        "Supabase (Soma)",
        ItemKind::Login,
        &["https://supabase.com/dashboard"],
    )
}

/// Answers cards from a script and keeps what they showed.
#[derive(Default)]
struct Script {
    replies: Mutex<Vec<Reply>>,
    picks: Mutex<Vec<Pick>>,
    unlocks: Mutex<Vec<Reply>>,
    cards: Mutex<Vec<SecretCard>>,
}

impl Script {
    fn says(replies: impl IntoIterator<Item = ApprovalDecision>) -> Self {
        let mut r: Vec<_> = replies.into_iter().map(Reply::Decision).collect();
        r.reverse();
        Self {
            replies: Mutex::new(r),
            ..Default::default()
        }
    }
    fn picks(pick: Pick) -> Self {
        Self {
            picks: Mutex::new(vec![pick]),
            ..Default::default()
        }
    }
    fn shown(&self) -> usize {
        self.cards.lock().len()
    }
}

#[async_trait]
impl Approver for Script {
    async fn approve(&self, card: &SecretCard, _: Duration) -> Reply {
        self.cards.lock().push(card.clone());
        self.replies.lock().pop().expect("an unexpected card")
    }
    async fn choose(&self, card: &SecretCard, _: Duration) -> Pick {
        self.cards.lock().push(card.clone());
        self.picks.lock().pop().expect("an unexpected question")
    }
    async fn unlock(&self, card: &SecretCard, _: Duration) -> Reply {
        self.cards.lock().push(card.clone());
        self.unlocks.lock().pop().unwrap_or(Reply::NoAnswer)
    }
}

fn deny() -> ApprovalDecision {
    ApprovalDecision::Deny { feedback: None }
}

fn login_ask(url: &str) -> Ask {
    let site = Site::parse(url).unwrap();
    Ask {
        requester: Requester {
            key: "project:p1".into(),
            title: "an agent in Soma".into(),
        },
        session: THREAD.into(),
        run: Some("run_1".into()),
        names: vec!["Sign in".into()],
        reason: "Open the\nproject".into(),
        site: Some(site.clone()),
        item: None,
        fields: vec![
            WantedField::new("email", "Email", false),
            WantedField::new("password", "Password", true),
        ],
        destination: Destination::Page(site),
        timeout: Duration::from_secs(5),
    }
}

fn token_ask(label: &str) -> Ask {
    Ask {
        names: vec![label.into()],
        site: None,
        fields: vec![WantedField::new("secret", label, true)],
        destination: Destination::Process,
        ..login_ask("https://unused.test")
    }
}

fn broker(sources: &[&Arc<FakeSource>]) -> SecretBroker {
    let b = SecretBroker::new(None);
    b.set_sources(
        sources
            .iter()
            .map(|s| Arc::clone(s) as Arc<dyn SecretSource>)
            .collect(),
    );
    b
}

fn approved(o: &Outcome) -> bool {
    matches!(o, Outcome::Approved { .. })
}

#[tokio::test]
async fn a_saved_login_asks_for_an_approval() {
    let src = FakeSource::with("fake", vec![supabase()]);
    let b = broker(&[&src]);
    let user = Script::says([ApprovalDecision::ApproveOnce]);
    let out = b
        .resolve(&login_ask("https://app.supabase.com/sign-in"), &user)
        .await;
    let Outcome::Approved { values, item, .. } = &out else {
        panic!("{out:?}");
    };
    assert_eq!(item, "Supabase (Soma)");
    assert_eq!(values["password"].expose(), VALUE);
    assert_eq!(values["email"].expose(), USER);
    let card = user.cards.lock()[0].clone();
    assert_eq!(
        card.title,
        "FakePass: Fondation would like to use \"Supabase (Soma)\" for app.supabase.com"
    );
    assert_eq!(
        card.detail,
        "Values: username, password\nVault: Private\nAsked by: an agent in Soma\nReason it gave: Open the project"
    );
    assert_eq!(card.choices, ["once", "session", "always", "deny"]);
    // Neither the card nor the debug text of the result holds the value.
    let printed = format!("{} {out:?}", serde_json::to_string(&card).unwrap());
    assert!(!printed.contains(VALUE) && !printed.contains(USER));
    assert!(b.pending().is_empty());
    // "Once" is once.
    let user = Script::says([deny()]);
    b.resolve(&login_ask("https://app.supabase.com"), &user)
        .await;
    assert_eq!(user.shown(), 1);
}

#[tokio::test]
async fn another_domain_is_not_a_match() {
    let src = FakeSource::with("fake", vec![supabase()]);
    let b = broker(&[&src]);
    for url in [
        "https://supabase.com.evil.example/",
        "https://supabase.example/",
        "https://notsupabase.com/",
    ] {
        let out = b.resolve(&login_ask(url), &Script::default()).await;
        assert_eq!(out, Outcome::NotFound, "{url}");
    }
    // Naming the item does not carry it to another site.
    let mut ask = login_ask("https://evil.example/");
    ask.item = Some("supabase (soma)".into());
    assert_eq!(
        b.resolve(&ask, &Script::default()).await,
        Outcome::OtherSite {
            item: "Supabase (Soma)".into()
        }
    );
    assert_eq!(src.reads(), 0);
}

#[tokio::test]
async fn a_saved_secret_is_not_offered_to_a_plain_http_page() {
    let src = FakeSource::with("fake", vec![supabase()]);
    let b = broker(&[&src]);
    let out = b
        .resolve(&login_ask("http://supabase.com"), &Script::default())
        .await;
    assert_eq!(out, Outcome::NotSecure);
    assert_eq!(src.reads(), 0);
}

#[tokio::test]
async fn a_refusal_holds_for_the_turn() {
    let src = FakeSource::with("fake", vec![supabase()]);
    let b = broker(&[&src]);
    let ask = login_ask("https://supabase.com");
    let user = Script::says([deny()]);
    assert_eq!(b.resolve(&ask, &user).await, Outcome::Refused);
    // Same turn: no second card, whatever name the agent asks under.
    let mut again = ask.clone();
    again.item = Some("it_supa".into());
    assert_eq!(b.resolve(&again, &user).await, Outcome::Refused);
    assert_eq!(user.shown(), 1);
    // The next turn may ask.
    let mut next = ask.clone();
    next.run = Some("run_2".into());
    let user = Script::says([ApprovalDecision::ApproveOnce]);
    assert!(approved(&b.resolve(&next, &user).await));
}

#[tokio::test]
async fn nobody_answering_is_not_an_approval() {
    let src = FakeSource::with("fake", vec![supabase()]);
    let b = broker(&[&src]);
    let user = Script {
        replies: Mutex::new(vec![Reply::NoAnswer]),
        ..Default::default()
    };
    assert_eq!(
        b.resolve(&login_ask("https://supabase.com"), &user).await,
        Outcome::TimedOut
    );
    assert_eq!(src.reads(), 0);
}

#[tokio::test]
async fn always_is_bound_to_item_requester_and_destination() {
    let dir = tempfile::tempdir().unwrap();
    let store = Arc::new(FondationStore::open(dir.path()).unwrap());
    let github = item(
        "it_gh",
        "GitHub",
        ItemKind::Login,
        &["github.com", "supabase.com"],
    );
    let src = FakeSource::with("fake", vec![supabase()]);
    let open = || {
        let b = SecretBroker::new(Some(Arc::clone(&store)));
        b.set_sources(vec![src.clone()]);
        b
    };
    let b = open();
    let ask = login_ask("https://supabase.com");
    let user = Script::says([ApprovalDecision::ApproveAlways]);
    assert!(approved(&b.resolve(&ask, &user).await));
    // Kept over a restart, for another chat of the same requester, without a card.
    let b = open();
    let mut later = login_ask("https://app.supabase.com");
    later.session = "thr_other".into();
    assert!(approved(&b.resolve(&later, &Script::default()).await));

    let asks_again = |name: &'static str, mut ask: Ask| {
        let b = &b;
        ask.run = Some(name.into());
        async move {
            let user = Script::says([deny()]);
            assert_eq!(b.resolve(&ask, &user).await, Outcome::Refused, "{name}");
            assert_eq!(user.shown(), 1, "{name}");
        }
    };
    let mut other = later.clone();
    other.requester.key = "bot:b1".into();
    asks_again("another requester", other).await;
    let mut other = later.clone();
    other.destination = Destination::Process;
    asks_again("another destination", other).await;
    let mut other = later.clone();
    other.fields.push(WantedField::new("pin", "PIN", true));
    asks_again("another field", other).await;
    *src.items.lock() = Ok(vec![github]);
    asks_again("another item", later.clone()).await;

    *src.items.lock() = Ok(vec![supabase()]);
    let grants = b.always();
    assert_eq!(grants.len(), 1);
    assert_eq!(grants[0].destination, "page:supabase.com");
    let kept = store.get_kv("secret_approvals.always").unwrap().unwrap();
    assert!(!kept.to_string().contains(VALUE));
    assert!(!b.revoke("sag_unknown"));
    assert!(b.revoke(&grants[0].id));
    later.run = Some("run_10".into());
    let user = Script::says([deny()]);
    open().resolve(&later, &user).await;
    assert_eq!(user.shown(), 1, "revoked for good");
}

/// A chat whose bot, automation or task cannot be named: one use at a time, and what the project
/// was allowed is not for it.
#[tokio::test]
async fn an_unknown_requester_is_approved_one_use_at_a_time() {
    let src = FakeSource::with("fake", vec![supabase()]);
    let b = broker(&[&src]);
    let ask = login_ask("https://supabase.com");
    let user = Script::says([ApprovalDecision::ApproveAlways]);
    assert!(approved(&b.resolve(&ask, &user).await));
    assert_eq!(b.always().len(), 1);
    let mut unknown = ask.clone();
    unknown.requester = Requester::unknown(THREAD);
    for answer in [
        ApprovalDecision::ApproveAlways,
        ApprovalDecision::ApproveSession,
        ApprovalDecision::ApproveOnce,
    ] {
        let user = Script::says([answer.clone()]);
        assert!(approved(&b.resolve(&unknown, &user).await));
        assert_eq!(user.shown(), 1, "{answer:?}: asked again");
        assert_eq!(user.cards.lock()[0].choices, ["once", "deny"]);
    }
    assert_eq!(b.always().len(), 1, "nothing was kept");
}

#[tokio::test]
async fn a_session_approval_stays_in_its_session() {
    let src = FakeSource::with("fake", vec![supabase()]);
    let b = broker(&[&src]);
    let ask = login_ask("https://supabase.com");
    let user = Script::says([ApprovalDecision::ApproveSession]);
    assert!(approved(&b.resolve(&ask, &user).await));
    assert!(approved(&b.resolve(&ask, &Script::default()).await));
    assert!(b.always().is_empty());
    let mut other = ask.clone();
    other.session = "thr_2".into();
    let user = Script::says([deny()]);
    b.resolve(&other, &user).await;
    assert_eq!(user.shown(), 1);
    // Turning the source off ends it.
    b.forget_source("fake");
    let user = Script::says([deny()]);
    b.resolve(&ask, &user).await;
    assert_eq!(user.shown(), 1);
}

/// An approval covers the value its card named, not another one under the same field name.
#[tokio::test]
async fn an_approval_covers_only_the_value_the_card_named() {
    let src = FakeSource::with("fake", vec![supabase()]);
    let b = broker(&[&src]);
    let ask = |name: &str, label: &str| {
        let mut ask = login_ask("https://supabase.com");
        ask.item = Some("it_supa".into());
        ask.fields = vec![WantedField::new(name, label, true)];
        ask
    };
    for (name, label, other) in [
        ("value", "Customer number", "Recovery number"),
        ("secret", "Read token", "Admin token"),
    ] {
        let user = Script::says([ApprovalDecision::ApproveSession]);
        assert!(approved(&b.resolve(&ask(name, label), &user).await));
        assert!(user.cards.lock()[0].detail.contains(label), "{label}");
        let again = b.resolve(&ask(name, label), &Script::default()).await;
        assert!(approved(&again), "{label}");
        let user = Script::says([ApprovalDecision::ApproveOnce]);
        assert!(approved(&b.resolve(&ask(name, other), &user).await));
        assert_eq!(user.shown(), 1, "{other}");
    }
}

/// Nobody can say which command will read the file: an approval is good for one use.
#[tokio::test]
async fn a_command_is_approved_one_use_at_a_time() {
    let src = FakeSource::with(
        "fake",
        vec![item("t1", "Deploy token", ItemKind::Token, &[])],
    );
    let b = broker(&[&src]);
    let ask = token_ask("Deploy token");
    for answer in [
        ApprovalDecision::ApproveAlways,
        ApprovalDecision::ApproveSession,
        ApprovalDecision::ApproveOnce,
    ] {
        let user = Script::says([answer.clone()]);
        assert!(approved(&b.resolve(&ask, &user).await));
        assert_eq!(user.shown(), 1, "{answer:?}: asked again");
        let card = user.cards.lock()[0].clone();
        assert_eq!(card.choices, ["once", "deny"]);
        assert_eq!(
            card.title,
            "FakePass: Fondation would like to use \"Deploy token\" for a command the agent runs"
        );
        assert!(b.always().is_empty());
    }
}

#[tokio::test]
async fn always_approvals_already_given_to_commands_stop_applying() {
    let dir = tempfile::tempdir().unwrap();
    let store = Arc::new(FondationStore::open(dir.path()).unwrap());
    let grant = |id: &str, item: &str, destination: &str| {
        json!({ "id": id, "requester": "project:p1", "requester_title": "an agent in Soma",
            "source": "fake", "source_title": "FakePass", "item_id": item, "item": item,
            "destination": destination, "destination_title": "a command",
            "fields": ["password", "token", "username"], "created_ms": 1 })
    };
    let kept = json!([
        grant("sag_command", "t1", "process"),
        grant("sag_page", "it_supa", "page:supabase.com"),
    ]);
    store.put_kv("secret_approvals.always", &kept, 1).unwrap();
    let src = FakeSource::with(
        "fake",
        vec![item("t1", "Deploy token", ItemKind::Token, &[]), supabase()],
    );
    let b = SecretBroker::new(Some(Arc::clone(&store)));
    b.set_sources(vec![src]);
    let user = Script::says([deny()]);
    let out = b.resolve(&token_ask("Deploy token"), &user).await;
    assert_eq!((out, user.shown()), (Outcome::Refused, 1));
    // The approval for a page stays; the other one is gone from the list and from the disk.
    let page = login_ask("https://supabase.com");
    assert!(approved(&b.resolve(&page, &Script::default()).await));
    let ids: Vec<String> = b.always().into_iter().map(|g| g.id).collect();
    assert_eq!(ids, ["sag_page"]);
    let stored = store.get_kv("secret_approvals.always").unwrap().unwrap();
    assert!(!stored.to_string().contains("sag_command"));
}

/// An approval that cannot be read allows nothing, is not erased by the next one, and goes when
/// the user takes the approvals back.
#[tokio::test]
async fn an_always_approval_that_cannot_be_read_is_no_approval() {
    let key = "secret_approvals.always";
    let unread = json!({ "id": "sag_later", "source": "fake", "item_id": "it_supa",
        "destination": "page:supabase.com", "created_ms": "from a later version" });
    let ask = login_ask("https://supabase.com");
    for (kept, saved_after) in [
        (json!([unread]), 2),
        (json!({ "all": true }), 0), // no list at all: left alone
    ] {
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(FondationStore::open(dir.path()).unwrap());
        store.put_kv(key, &kept, 1).unwrap();
        let b = SecretBroker::new(Some(Arc::clone(&store)));
        b.set_sources(vec![FakeSource::with("fake", vec![supabase()])]);
        let user = Script::says([deny()]);
        assert_eq!(b.resolve(&ask, &user).await, Outcome::Refused);
        assert_eq!(user.shown(), 1, "it asks");

        let mut other = ask.clone();
        other.session = "another".into();
        let always = Script::says([ApprovalDecision::ApproveAlways]);
        assert!(approved(&b.resolve(&other, &always).await));
        let now = store.get_kv(key).unwrap().unwrap();
        match now.as_array() {
            Some(list) => assert_eq!((list.len(), &list[1]), (saved_after, &unread)),
            None => assert_eq!(now, kept),
        }
        b.revoke_all();
        assert_eq!(store.get_kv(key).unwrap(), Some(json!([])));
    }
}

#[tokio::test]
async fn a_locked_manager_asks_to_be_unlocked_then_goes_on() {
    let src = FakeSource::failing("fake", "locked");
    let b = broker(&[&src]);
    let ask = login_ask("https://app.supabase.com");

    // Unlock pressed while it stays locked: a second card says so, then "Not now".
    let user = Script {
        unlocks: Mutex::new(vec![
            Reply::Decision(deny()),
            Reply::Decision(ApprovalDecision::ApproveOnce),
        ]),
        ..Default::default()
    };
    let out = b.resolve(&ask, &user).await;
    assert!(
        matches!(&out, Outcome::Unavailable { status, .. } if status == "locked"),
        "{out:?}"
    );
    let cards = user.cards.lock().clone();
    assert_eq!(cards.len(), 2);
    assert_eq!(cards[0].kind, "unlock");
    assert_eq!(cards[0].title, "FakePass is locked");
    assert_eq!(
        cards[0].detail,
        "Needed for: app.supabase.com\nValues: username, password\nAsked by: an agent in Soma\nReason it gave: Open the project"
    );
    assert_eq!(cards[0].choices, ["unlock", "deny"]);
    assert!(cards[0].request_id.starts_with("secapr_unlock_"));
    assert!(
        cards[1]
            .detail
            .starts_with("Still locked: Unlock it, then try again.\n")
    );
    // Refused: no other card in this turn, for any page or command.
    let user = Script::default();
    let out = b.resolve(&token_ask("Deploy token"), &user).await;
    assert!(matches!(out, Outcome::Unavailable { .. }));
    assert_eq!(user.shown(), 0);

    // The next turn: unlocked by the time the user answers, the usual approval follows.
    struct Unlocks(Arc<FakeSource>, Script);
    #[async_trait]
    impl Approver for Unlocks {
        async fn approve(&self, card: &SecretCard, t: Duration) -> Reply {
            self.1.approve(card, t).await
        }
        async fn unlock(&self, card: &SecretCard, _: Duration) -> Reply {
            self.1.cards.lock().push(card.clone());
            *self.0.items.lock() = Ok(vec![supabase()]);
            Reply::Decision(ApprovalDecision::ApproveOnce)
        }
    }
    let mut next = ask.clone();
    next.run = Some("run_2".into());
    let user = Unlocks(
        Arc::clone(&src),
        Script::says([ApprovalDecision::ApproveOnce]),
    );
    assert!(approved(&b.resolve(&next, &user).await));
    let kinds: Vec<_> = user.1.cards.lock().iter().map(|c| c.kind).collect();
    assert_eq!(kinds, ["unlock", "approve"]);
}

/// The manager locks itself while the approval card waits: one more card to unlock it, not a
/// second approval.
#[tokio::test]
async fn a_manager_that_locks_during_the_approval_keeps_the_answer() {
    struct LocksItself(Arc<FakeSource>, Script);
    #[async_trait]
    impl Approver for LocksItself {
        async fn approve(&self, card: &SecretCard, t: Duration) -> Reply {
            *self.0.items.lock() = Err(SourceFailure::new("locked", "FakePass is locked."));
            self.1.approve(card, t).await
        }
        async fn unlock(&self, card: &SecretCard, t: Duration) -> Reply {
            let reply = self.1.unlock(card, t).await;
            if !matches!(reply, Reply::Decision(ApprovalDecision::Deny { .. })) {
                *self.0.items.lock() = Ok(vec![supabase()]);
            }
            reply
        }
    }
    let ask = login_ask("https://supabase.com");
    for answer in [ApprovalDecision::ApproveOnce, deny()] {
        let src = FakeSource::with("fake", vec![supabase()]);
        let mut script = Script::says([ApprovalDecision::ApproveOnce]);
        script.unlocks = Mutex::new(vec![Reply::Decision(answer.clone())]);
        let user = LocksItself(Arc::clone(&src), script);
        let out = broker(&[&src]).resolve(&ask, &user).await;
        let shown: Vec<_> = user.1.cards.lock().iter().map(|c| c.kind).collect();
        assert_eq!(shown, ["approve", "unlock"]);
        if answer == ApprovalDecision::ApproveOnce {
            assert!(approved(&out), "{out:?}");
        } else {
            assert!(matches!(&out, Outcome::Unavailable { status, .. } if status == "locked"));
            assert_eq!(src.reads(), 0);
        }
    }
}

#[tokio::test]
async fn only_a_lock_that_hides_the_item_asks_to_be_unlocked() {
    let ask = login_ask("https://supabase.com");
    for status in ["approve", "integration_off", "error"] {
        let user = Script::default();
        broker(&[&FakeSource::failing("fake", status)])
            .resolve(&ask, &user)
            .await;
        assert_eq!(user.shown(), 0, "{status}");
    }
    let locked = FakeSource::failing("locked", "locked");
    let ok = FakeSource::with("fake", vec![supabase()]);
    let user = Script::says([ApprovalDecision::ApproveOnce]);
    broker(&[&locked, &ok]).resolve(&ask, &user).await;
    assert_eq!(user.cards.lock()[0].kind, "approve");
}

#[tokio::test]
async fn a_page_nobody_named_is_approved_one_use_at_a_time() {
    let src = FakeSource::with("fake", vec![supabase()]);
    let b = broker(&[&src]);
    let mut ask = token_ask("Password");
    ask.item = Some("Supabase (Soma)".into());
    ask.destination = Destination::AnyPage;
    let user = Script::says([
        ApprovalDecision::ApproveAlways,
        ApprovalDecision::ApproveOnce,
    ]);
    assert!(approved(&b.resolve(&ask, &user).await));
    assert_eq!(user.cards.lock()[0].choices, ["once", "deny"]);
    assert!(b.always().is_empty());
    b.resolve(&ask, &user).await;
    assert_eq!(user.shown(), 2);
}

#[tokio::test]
async fn several_items_are_a_question_never_a_guess() {
    let second = item("it_2", "Supabase (Lab)", ItemKind::Login, &["supabase.com"]);
    let src = FakeSource::with("fake", vec![supabase(), second]);
    let b = broker(&[&src]);
    let ask = login_ask("https://supabase.com");
    let user = Script::picks(Pick::Item(1));
    let out = b.resolve(&ask, &user).await;
    assert!(matches!(&out, Outcome::Approved { item, .. } if item == "Supabase (Lab)"));
    let card = user.cards.lock()[0].clone();
    assert_eq!(card.kind, "choose");
    assert_eq!(card.items.len(), 2);
    assert_eq!(
        b.resolve(&ask, &Script::picks(Pick::NoneOfThese)).await,
        Outcome::TypeIt
    );
    // The right name without any site is a doubt too, even alone.
    *src.items.lock() = Ok(vec![item("it_3", "Sign in", ItemKind::Login, &[])]);
    let user = Script::picks(Pick::Refused);
    assert_eq!(b.resolve(&ask, &user).await, Outcome::Refused);
    assert_eq!(user.shown(), 1);
}

#[tokio::test]
async fn sources_that_cannot_answer_say_so() {
    let ask = login_ask("https://supabase.com");
    for status in ["locked", "approve", "integration_off", "error"] {
        let src = FakeSource::failing("fake", status);
        let out = broker(&[&src]).resolve(&ask, &Script::default()).await;
        assert!(
            matches!(&out, Outcome::Unavailable { status: s, .. } if s == status),
            "{out:?}"
        );
        // Off: not asked at all.
        src.on.store(false, Ordering::SeqCst);
        assert_eq!(
            broker(&[&src]).resolve(&ask, &Script::default()).await,
            Outcome::NotFound
        );
    }
    for status in ["not_installed", "cli_missing"] {
        let src = FakeSource::failing("fake", status);
        assert_eq!(
            broker(&[&src]).resolve(&ask, &Script::default()).await,
            Outcome::NotFound
        );
    }
    // A locked manager does not hide what another one has.
    let locked = FakeSource::failing("locked", "locked");
    let ok = FakeSource::with("fake", vec![supabase()]);
    let user = Script::says([ApprovalDecision::ApproveOnce]);
    assert!(approved(
        &broker(&[&locked, &ok]).resolve(&ask, &user).await
    ));
}

#[tokio::test]
async fn a_manager_with_its_own_approval_gets_no_second_card() {
    let src = Arc::new(FakeSource {
        id: "own",
        on: AtomicBool::new(true),
        items: Mutex::new(Ok(vec![supabase()])),
        server: Some("own-mcp"),
        reads: AtomicUsize::new(0),
    });
    let out = broker(&[&src])
        .resolve(&login_ask("https://supabase.com"), &Script::default())
        .await;
    assert!(matches!(out, Outcome::InManager { server, .. } if server == "own-mcp"));
    assert_eq!(src.reads(), 0);
}

#[tokio::test]
async fn one_time_codes_are_typed() {
    let src = FakeSource::with(
        "fake",
        vec![item("v1", "Verification code", ItemKind::Single, &[])],
    );
    let out = broker(&[&src])
        .resolve(&token_ask("Verification code"), &Script::default())
        .await;
    assert_eq!(out, Outcome::NotFound);
}

// ── In a chat ──

struct Exec;
impl DispatchExecutor for Exec {
    fn begin(
        &self,
        _: &fondation_orchestrator::OrchestratorState,
        _: &CommandEnvelope,
    ) -> Result<DispatchNotes, String> {
        Ok(Box::new(()))
    }
    fn committed(&self, _: &Decision, _: Option<&ForkCopy>) {}
    fn after(&self, effects: Vec<OutboxEffect>, _: DispatchNotes) {
        for e in effects {
            if let OutboxEffect::ResolveProviderRequest {
                request_id,
                approved,
                text,
                answers,
                ..
            } = e
            {
                resolve_card(&request_id, approved, text.as_deref(), &answers);
            }
        }
    }
}

fn chat(dir: &std::path::Path, sources: &[&Arc<FakeSource>]) -> Arc<CoreRuntime> {
    let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(&dir.join("db")).unwrap());
    let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
    let rt = Arc::new(CoreRuntime::new(
        id,
        store,
        assets,
        Arc::new(ProviderRegistry::default()),
        0,
    ));
    rt.set_dispatch_executor(Arc::new(Exec));
    rt.secrets.set_sources(
        sources
            .iter()
            .map(|s| Arc::clone(s) as Arc<dyn SecretSource>)
            .collect(),
    );
    for (key, command) in [
        (
            "p",
            OrchestrationCommand::CreateProject {
                project_id: "p1".into(),
                name: "Soma".into(),
                root_path: "/tmp/p1".into(),
            },
        ),
        (
            "t",
            OrchestrationCommand::CreateThread {
                thread_id: THREAD.into(),
                project_id: "p1".into(),
                title: "Chat".into(),
                provider_instance_id: "replay".into(),
                model_id: None,
                runtime_mode: RuntimeMode::default(),
                interaction_mode: InteractionMode::default(),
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
    rt
}

/// The next card opened in the chat.
async fn next_card(
    events: &mut tokio::sync::broadcast::Receiver<(u64, DomainEvent)>,
) -> TurnItemKind {
    loop {
        let (_, ev) = tokio::time::timeout(Duration::from_secs(5), events.recv())
            .await
            .expect("a card")
            .unwrap();
        if let DomainEvent::TurnItemUpserted(item) = ev
            && matches!(
                &item.kind,
                TurnItemKind::ApprovalRequest { decision: None, .. }
                    | TurnItemKind::UserInputRequest { answer: None, .. }
                    | TurnItemKind::SecretRequest {
                        answered: false,
                        ..
                    }
            )
        {
            return item.kind;
        }
    }
}

fn respond(rt: &CoreRuntime, card: &TurnItemKind, decision: ApprovalDecision) {
    let TurnItemKind::ApprovalRequest { request_id, .. } = card else {
        panic!("not an approval: {card:?}");
    };
    rt.dispatch(CommandEnvelope {
        idempotency_key: format!("answer_{request_id}"),
        command: OrchestrationCommand::RespondApproval {
            thread_id: THREAD.into(),
            request_id: request_id.clone(),
            decision,
        },
    })
    .unwrap();
}

fn ask_in_chat(
    rt: &Arc<CoreRuntime>,
    mut args: Value,
) -> tokio::task::JoinHandle<Result<Value, String>> {
    args["thread_id"] = json!(THREAD);
    let rt = Arc::clone(rt);
    tokio::spawn(async move { request_secret(&rt, &args).await })
}

#[derive(Clone, Default)]
struct Logs(Arc<Mutex<Vec<u8>>>);
impl Write for Logs {
    fn write(&mut self, b: &[u8]) -> std::io::Result<usize> {
        self.0.lock().extend_from_slice(b);
        Ok(b.len())
    }
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

#[tokio::test]
async fn found_in_a_manager_shows_an_approval_and_no_entry_card() {
    let logs = Logs::default();
    let writer = logs.clone();
    // With a second dispatcher alive, tests on other threads (which have none) no longer decide
    // whether an event is recorded here.
    let _second = tracing::Dispatch::new(tracing_subscriber::registry());
    let _guard = tracing::subscriber::set_default(
        tracing_subscriber::fmt()
            .with_max_level(tracing::Level::TRACE)
            .with_writer(move || writer.clone())
            .finish(),
    );
    let dir = tempfile::tempdir().unwrap();
    let src = FakeSource::with("fake", vec![supabase()]);
    let rt = chat(dir.path(), &[&src]);
    let mut events = rt.events_tx.subscribe();
    let mut all = rt.events_tx.subscribe();
    let call = ask_in_chat(
        &rt,
        json!({ "label": "Supabase password", "reason": "Sign in", "url": "https://app.supabase.com" }),
    );
    let card = next_card(&mut events).await;
    let TurnItemKind::ApprovalRequest {
        request_id, title, ..
    } = &card
    else {
        panic!("{card:?}");
    };
    assert!(request_id.starts_with("secapr_"));
    assert!(title.contains("\"Supabase (Soma)\" for app.supabase.com"));
    let pending = rt.secrets.pending();
    assert_eq!(pending.len(), 1);
    assert_eq!(&pending[0].request_id, request_id);
    respond(&rt, &card, ApprovalDecision::ApproveSession);
    let out = call.await.unwrap().unwrap();
    assert_eq!(out["status"], "approved");
    assert_eq!(out["item"], "Supabase (Soma)");
    let r = out["secretRef"].as_str().unwrap();

    // The reference works on this site only, and a refusal does not burn it.
    for page in [
        None,
        Some("https://evil.example/"),
        Some("http://supabase.com/"),
    ] {
        assert_eq!(consume_ref(r, page), Err("wrong_site"), "{page:?}");
    }
    assert_eq!(
        consume_ref(r, Some("https://supabase.com/login")).unwrap(),
        VALUE
    );

    // Approved for the session: no other card.
    let again = ask_in_chat(
        &rt,
        json!({ "label": "Supabase password", "url": "https://supabase.com" }),
    );
    assert_eq!(again.await.unwrap().unwrap()["status"], "approved");
    assert!(rt.secrets.pending().is_empty());

    // The value is in no event, stored row, log line or answer.
    let mut told = out.to_string();
    while let Ok((_, ev)) = all.try_recv() {
        assert!(!matches!(
            &ev,
            DomainEvent::TurnItemUpserted(i) if matches!(i.kind, TurnItemKind::SecretRequest { .. })
        ));
        told.push_str(&serde_json::to_string(&ev).unwrap());
    }
    let page = rt.store.get_thread_page(THREAD, None, 100).unwrap();
    told.push_str(&serde_json::to_string(&page).unwrap());
    let logged = String::from_utf8(logs.0.lock().clone()).unwrap();
    assert!(logged.contains("secret_use_settled"));
    assert!(!logged.contains("Supabase (Soma)"));
    told.push_str(&logged);
    assert!(!told.contains(VALUE));
}

#[tokio::test]
async fn not_found_keeps_the_entry_card() {
    let dir = tempfile::tempdir().unwrap();
    let src = FakeSource::with("fake", vec![supabase()]);
    let rt = chat(dir.path(), &[&src]);
    let mut events = rt.events_tx.subscribe();
    let call = ask_in_chat(
        &rt,
        json!({ "label": "Stripe API key", "reason": "Deploy" }),
    );
    let card = next_card(&mut events).await;
    let TurnItemKind::SecretRequest { request_id, .. } = &card else {
        panic!("{card:?}");
    };
    secret_requests::answer(THREAD, request_id, Answer::Secret("typed".into())).unwrap();
    let out = call.await.unwrap().unwrap();
    assert_eq!(out["status"], "saved");
    // A typed value is not tied to a site.
    assert_eq!(
        consume_ref(out["secretRef"].as_str().unwrap(), None).unwrap(),
        "typed"
    );
}

#[tokio::test]
async fn refused_or_locked_never_falls_back_to_the_entry_card() {
    let dir = tempfile::tempdir().unwrap();
    let src = FakeSource::with("fake", vec![supabase()]);
    let rt = chat(dir.path(), &[&src]);
    let mut events = rt.events_tx.subscribe();
    let args = json!({ "label": "Supabase password", "url": "https://supabase.com" });
    let call = ask_in_chat(&rt, args.clone());
    let card = next_card(&mut events).await;
    respond(&rt, &card, deny());
    assert_eq!(call.await.unwrap().unwrap()["status"], "declined");
    // Asked again: the same answer at once.
    let again = ask_in_chat(&rt, args.clone()).await.unwrap().unwrap();
    assert_eq!(again["status"], "declined");

    *src.items.lock() = Err(SourceFailure::new("locked", "FakePass is locked."));
    let call = ask_in_chat(&rt, args);
    let card = next_card(&mut events).await;
    let TurnItemKind::ApprovalRequest {
        request_id, title, ..
    } = &card
    else {
        panic!("{card:?}");
    };
    assert!(request_id.starts_with("secapr_unlock_"));
    assert_eq!(title, "FakePass is locked");
    respond(&rt, &card, deny());
    let out = call.await.unwrap().unwrap();
    assert_eq!(out["status"], "source_unavailable");
    assert_eq!(out["state"], "locked");
    assert_eq!(out["source"], "FakePass");
    let page = rt.store.get_thread_page(THREAD, None, 100).unwrap();
    let shown = serde_json::to_string(&page).unwrap();
    assert!(!shown.contains("secret_request"), "{shown}");
}

/// An app that still offers more than the card does: the answer is kept, and shown, as once.
#[tokio::test]
async fn an_answer_the_card_does_not_offer_is_stored_as_once() {
    let dir = tempfile::tempdir().unwrap();
    let src = FakeSource::with(
        "fake",
        vec![item("t1", "Deploy token", ItemKind::Token, &[])],
    );
    let rt = chat(dir.path(), &[&src]);
    let mut events = rt.events_tx.subscribe();
    let answers = [
        ApprovalDecision::ApproveAlways,
        ApprovalDecision::ApproveSession,
    ];
    for (n, answer) in answers.into_iter().enumerate() {
        let call = ask_in_chat(&rt, json!({ "label": "Deploy token", "delivery": "file" }));
        let card = next_card(&mut events).await;
        respond(&rt, &card, answer);
        let out = call.await.unwrap().unwrap();
        assert_eq!(out["status"], "approved");
        let file = std::path::PathBuf::from(out["file"].as_str().unwrap());
        let _ = std::fs::remove_dir_all(file.parent().unwrap());
        let page = rt.store.get_thread_page(THREAD, None, 100).unwrap();
        let shown = serde_json::to_string(&page).unwrap();
        assert_eq!(shown.matches("\"approve_once\"").count(), n + 1, "{shown}");
        assert!(!shown.contains("approve_always") && !shown.contains("approve_session"));
    }
    assert!(rt.secrets.always().is_empty());
}

#[tokio::test]
async fn an_unanswered_card_closes_and_allows_nothing() {
    let dir = tempfile::tempdir().unwrap();
    let src = FakeSource::with("fake", vec![supabase()]);
    let rt = chat(dir.path(), &[&src]);
    let out = ask_in_chat(
        &rt,
        json!({ "label": "Supabase password", "url": "https://supabase.com", "timeoutMs": 1000 }),
    )
    .await
    .unwrap()
    .unwrap();
    assert_eq!(out["status"], "timed_out");
    assert_eq!(src.reads(), 0);
    let st = rt.store.load_orchestrator_state().unwrap();
    assert!(st.open_requests.is_empty());
}

fn start_turn(rt: &CoreRuntime) {
    for command in [
        OrchestrationCommand::SendTurn {
            sender: None,
            model_options: None,
            thread_id: THREAD.into(),
            run_id: "run_1".into(),
            text: "Go".into(),
            attachments: vec![],
            model_id: None,
            provider_instance_id: None,
            runtime_mode: None,
            interaction_mode: None,
        },
        OrchestrationCommand::ProviderTurnStarted {
            thread_id: THREAD.into(),
            run_id: "run_1".into(),
        },
    ] {
        send(rt, command);
    }
}

fn end_turn(rt: &CoreRuntime) {
    send(
        rt,
        OrchestrationCommand::ProviderTurnCompleted {
            thread_id: THREAD.into(),
            run_id: "run_1".into(),
        },
    );
}

fn send(rt: &CoreRuntime, command: OrchestrationCommand) {
    rt.dispatch(CommandEnvelope {
        idempotency_key: uuid::Uuid::new_v4().to_string(),
        command,
    })
    .unwrap();
}

/// The end of the turn is no answer of the user: nothing is remembered as refused.
#[tokio::test]
async fn a_card_closed_with_its_turn_is_not_a_refusal() {
    let dir = tempfile::tempdir().unwrap();
    let src = FakeSource::with("fake", vec![supabase()]);
    let rt = chat(dir.path(), &[&src]);
    start_turn(&rt);
    let mut events = rt.events_tx.subscribe();
    let args = json!({ "label": "Supabase password", "url": "https://supabase.com" });
    let asked = ask_in_chat(&rt, args);
    next_card(&mut events).await;
    end_turn(&rt);
    let out = asked.await.unwrap().unwrap();
    assert_eq!(out["status"], "timed_out", "{out}");
}

/// A card that belongs to no turn is still there, and can be answered, after the turn.
#[tokio::test]
async fn a_standalone_card_is_answered_after_the_turn() {
    let dir = tempfile::tempdir().unwrap();
    let src = FakeSource::with("fake", vec![supabase()]);
    let rt = chat(dir.path(), &[&src]);
    start_turn(&rt);
    let mut events = rt.events_tx.subscribe();
    let asked = tokio::spawn({
        let rt = Arc::clone(&rt);
        async move {
            let approver = ThreadApprover {
                rt: Arc::clone(&rt),
                thread_id: THREAD.into(),
                standalone: true,
            };
            let ask = login_ask("https://supabase.com/login");
            rt.secrets.resolve(&ask, &approver).await
        }
    });
    let card = next_card(&mut events).await;
    end_turn(&rt);
    respond(&rt, &card, ApprovalDecision::ApproveOnce);
    assert!(approved(&asked.await.unwrap()));
}

#[tokio::test]
async fn the_question_card_answers_with_the_picked_item() {
    let dir = tempfile::tempdir().unwrap();
    let second = item("it_2", "Supabase (Lab)", ItemKind::Login, &["supabase.com"]);
    let src = FakeSource::with("fake", vec![supabase(), second]);
    let rt = chat(dir.path(), &[&src]);
    let mut events = rt.events_tx.subscribe();
    let call = ask_in_chat(
        &rt,
        json!({ "label": "Supabase password", "url": "https://supabase.com", "delivery": "file" }),
    );
    let card = next_card(&mut events).await;
    let TurnItemKind::UserInputRequest {
        request_id,
        questions,
        ..
    } = &card
    else {
        panic!("{card:?}");
    };
    assert_eq!(questions[0].options.len(), 3);
    assert_eq!(questions[0].allow_custom_answer, Some(false));
    let answer = |text: &str| CommandEnvelope {
        idempotency_key: format!("a_{text}"),
        command: OrchestrationCommand::RespondUserInput {
            thread_id: THREAD.into(),
            request_id: request_id.clone(),
            answer: String::new(),
            attachments: vec![],
            answers: BTreeMap::from([("item".into(), UserInputAnswer::Text(text.into()))]),
        },
    };
    assert!(
        rt.dispatch(answer("my password")).is_err(),
        "no free text on this card"
    );
    rt.dispatch(answer("1")).unwrap();
    let out = call.await.unwrap().unwrap();
    assert_eq!(out["item"], "Supabase (Lab)");
    let file = std::path::PathBuf::from(out["file"].as_str().unwrap());
    assert_eq!(std::fs::read_to_string(&file).unwrap(), VALUE);
    let _ = std::fs::remove_dir_all(file.parent().unwrap());
}

#[tokio::test]
async fn values_saved_apart_are_found_and_only_the_rest_is_typed() {
    let dir = tempfile::tempdir().unwrap();
    let src = FakeSource::with(
        "fake",
        vec![item("v1", "SUPABASE_KEY", ItemKind::Single, &[])],
    );
    let rt = chat(dir.path(), &[&src]);
    let mut events = rt.events_tx.subscribe();
    let call = ask_in_chat(
        &rt,
        json!({ "label": "Backend", "delivery": "secretRef", "fields": [
            { "name": "SUPABASE_KEY", "label": "Supabase key" },
            { "name": "STRIPE_KEY", "label": "Stripe key" }
        ] }),
    );
    let card = next_card(&mut events).await;
    respond(&rt, &card, ApprovalDecision::ApproveOnce);
    let card = next_card(&mut events).await;
    let TurnItemKind::SecretRequest {
        request_id, fields, ..
    } = &card
    else {
        panic!("{card:?}");
    };
    assert_eq!(fields.len(), 1);
    assert_eq!(fields[0].name, "STRIPE_KEY");
    let typed = BTreeMap::from([("STRIPE_KEY".to_string(), "typed".to_string())]);
    secret_requests::answer(THREAD, request_id, Answer::Values(typed)).unwrap();
    let out = call.await.unwrap().unwrap();
    assert_eq!(out["status"], "approved");
    assert!(out.get("missing").is_none());
    assert_eq!(out["secretRefs"].as_object().unwrap().len(), 2);
}

fn login_by_name() -> Value {
    json!({ "label": "Supabase (Soma)", "fields": [{ "name": "password", "label": "Password" }] })
}

#[tokio::test]
async fn a_reference_asked_without_a_page_is_for_the_site_of_the_item() {
    let dir = tempfile::tempdir().unwrap();
    let src = FakeSource::with("fake", vec![supabase()]);
    let rt = chat(dir.path(), &[&src]);
    let mut events = rt.events_tx.subscribe();
    let call = ask_in_chat(&rt, login_by_name());
    let card = next_card(&mut events).await;
    let TurnItemKind::ApprovalRequest { command, .. } = &card else {
        panic!("{card:?}");
    };
    let detail = command.as_deref().unwrap();
    assert!(detail.contains("\nSite: supabase.com\n"), "{detail}");
    let site = rt.secrets.pending()[0].site.clone();
    assert_eq!(site.as_deref(), Some("supabase.com"));
    respond(&rt, &card, ApprovalDecision::ApproveOnce);
    let out = call.await.unwrap().unwrap();
    let r = out["secretRefs"]["password"].as_str().unwrap();
    let other = Some("https://other.example/");
    assert_eq!(consume_ref(r, other), Err("wrong_site"));
    let here = Some("https://app.supabase.com/");
    assert_eq!(consume_ref(r, here).unwrap(), VALUE);
}

#[tokio::test]
async fn the_question_card_tells_two_items_apart() {
    let dir = tempfile::tempdir().unwrap();
    let mut second = supabase();
    second.id = "it_2".into();
    second.account = Some("work@example.test".into());
    let src = FakeSource::with("fake", vec![supabase(), second]);
    let rt = chat(dir.path(), &[&src]);
    let mut events = rt.events_tx.subscribe();
    let call = ask_in_chat(
        &rt,
        json!({ "label": "Supabase password", "url": "https://supabase.com" }),
    );
    let card = next_card(&mut events).await;
    let TurnItemKind::UserInputRequest { questions, .. } = &card else {
        panic!("{card:?}");
    };
    let told: Vec<_> = questions[0].options[..2]
        .iter()
        .map(|o| o.description.clone().unwrap())
        .collect();
    assert_eq!(
        told,
        [
            "FakePass, vault Private, supabase.com",
            "FakePass, vault Private, work@example.test, supabase.com"
        ]
    );
    call.abort();
}

#[tokio::test]
async fn a_request_ends_at_the_time_its_caller_gave() {
    let dir = tempfile::tempdir().unwrap();
    let src = FakeSource::with("fake", vec![supabase()]);
    let rt = chat(dir.path(), &[&src]);
    let mut events = rt.events_tx.subscribe();
    let args = json!({ "label": "Supabase password", "url": "https://supabase.com" });
    let first = ask_in_chat(&rt, args.clone());
    next_card(&mut events).await;
    // The first card is still open: the second request waits for it, not longer than its own time.
    let mut second = args;
    second["timeoutMs"] = json!(1000);
    let out = tokio::time::timeout(Duration::from_secs(4), ask_in_chat(&rt, second))
        .await
        .expect("an answer in time")
        .unwrap()
        .unwrap();
    assert_eq!(out["status"], "timed_out");
    first.abort();
}

#[tokio::test]
async fn a_value_already_approved_is_kept_when_the_next_one_is_refused() {
    let dir = tempfile::tempdir().unwrap();
    let src = FakeSource::with(
        "fake",
        vec![
            item("v1", "SUPABASE_KEY", ItemKind::Single, &[]),
            item("v2", "STRIPE_KEY", ItemKind::Single, &[]),
        ],
    );
    let rt = chat(dir.path(), &[&src]);
    let mut events = rt.events_tx.subscribe();
    // `env` is a file too: the value is for a command.
    let call = ask_in_chat(
        &rt,
        json!({ "label": "Backend", "delivery": "env", "fields": [
            { "name": "SUPABASE_KEY", "label": "Supabase key" },
            { "name": "STRIPE_KEY", "label": "Stripe key" }
        ] }),
    );
    let card = next_card(&mut events).await;
    respond(&rt, &card, ApprovalDecision::ApproveOnce);
    let card = next_card(&mut events).await;
    respond(&rt, &card, deny());
    let out = call.await.unwrap().unwrap();
    assert_eq!(out["status"], "approved", "{out}");
    assert_eq!(out["missing"], json!(["STRIPE_KEY"]));
    assert_eq!(out["missing_status"], "declined");
    let file = std::path::PathBuf::from(out["files"]["SUPABASE_KEY"].as_str().unwrap());
    assert_eq!(std::fs::read_to_string(&file).unwrap(), VALUE);
    let _ = std::fs::remove_dir_all(file.parent().unwrap());
}

#[tokio::test]
async fn a_card_closes_when_nobody_waits_for_its_answer() {
    let dir = tempfile::tempdir().unwrap();
    let src = FakeSource::with("fake", vec![supabase()]);
    let rt = chat(dir.path(), &[&src]);
    let mut events = rt.events_tx.subscribe();
    let open = || {
        rt.store
            .load_orchestrator_state()
            .unwrap()
            .open_requests
            .len()
    };
    for args in [
        json!({ "label": "Supabase password", "url": "https://supabase.com" }),
        json!({ "label": "Stripe API key" }),
    ] {
        let call = ask_in_chat(&rt, args);
        next_card(&mut events).await;
        assert_eq!(open(), 1);
        call.abort();
        assert!(call.await.unwrap_err().is_cancelled());
        assert_eq!(open(), 0);
    }
    assert!(rt.secrets.pending().is_empty());
}

// ── For an extension ──

#[tokio::test]
async fn an_extension_gets_an_approval_or_an_answer_never_a_field() {
    let src = FakeSource::with(
        "fake",
        vec![item("v1", "DEPLOY_TOKEN", ItemKind::Single, &[])],
    );
    let b = Arc::new(broker(&[&src]));
    let (tx, mut live) = tokio::sync::broadcast::channel(16);
    let approvals = Arc::new(ExtensionApprovals::new(Some(tx)));
    let secrets = Arc::new(ExtensionSecrets::new(b, Arc::clone(&approvals)));
    let ask = |label: &str| {
        let (s, args) = (
            Arc::clone(&secrets),
            json!({ "label": label, "reason": "Deploy" }),
        );
        tokio::spawn(async move { s.request("dev.x", &args).await.unwrap() })
    };
    assert_eq!(ask("OTHER_TOKEN").await.unwrap()["status"], "not_found");

    let call = ask("DEPLOY_TOKEN");
    let (_, ev) = live.recv().await.unwrap();
    let ev = serde_json::to_value(ev).unwrap();
    assert_eq!(ev["source"], "approval_request");
    assert_eq!(
        ev["message"],
        "FakePass: Fondation would like to use \"DEPLOY_TOKEN\" for the extension dev.x"
    );
    let id = ev["request_id"].as_str().unwrap().to_string();
    assert!(approvals.resolve("dev.x", &id, true).is_some());
    assert!(approvals.answer_waiting(&id, ApprovalDecision::ApproveSession));
    let out = call.await.unwrap();
    assert_eq!(out["status"], "approved");
    assert!(!out.to_string().contains(VALUE));
    let file = std::path::PathBuf::from(out["file"].as_str().unwrap());
    assert_eq!(std::fs::read_to_string(&file).unwrap(), VALUE);
    let _ = std::fs::remove_dir_all(file.parent().unwrap());
    // One use: the next one asks again, whatever the first answer was.
    let call = ask("DEPLOY_TOKEN");
    let id = loop {
        let ev = serde_json::to_value(live.recv().await.unwrap().1).unwrap();
        if ev["source"] == "approval_request" {
            break ev["request_id"].as_str().unwrap().to_string();
        }
    };
    assert!(approvals.answer_waiting(&id, ApprovalDecision::ApproveOnce));
    let out = call.await.unwrap();
    assert_eq!(out["status"], "approved");
    let file = std::path::PathBuf::from(out["file"].as_str().unwrap());
    let _ = std::fs::remove_dir_all(file.parent().unwrap());

    // Several items: titles to choose from.
    *src.items.lock() = Ok(vec![
        item("v1", "DEPLOY_TOKEN", ItemKind::Single, &[]),
        item("t2", "Deploy token", ItemKind::Token, &[]),
    ]);
    b_forget(&secrets);
    let out = ask("DEPLOY_TOKEN").await.unwrap();
    assert_eq!(out["status"], "choose_item");
    assert_eq!(out["items"], json!(["DEPLOY_TOKEN", "Deploy token"]));
}

fn b_forget(s: &ExtensionSecrets) {
    s.broker().forget_source("fake");
}
