//! Which saved items a request finds, and what an answer means for the next question.

use super::*;

/// The items a "which item" card shows for `ask`, or nothing when no card shows.
async fn offered(ask: &Ask, items: Vec<SavedItem>) -> Vec<String> {
    let user = Script::picks(Pick::NoAnswer);
    let out = broker(&[&FakeSource::with("fake", items)])
        .resolve(ask, &user)
        .await;
    let cards = user.cards.lock();
    if cards.is_empty() {
        assert_eq!(out, Outcome::NotFound);
        return vec![];
    }
    assert_eq!(cards[0].kind, "choose");
    cards[0].items.iter().map(|i| i.title.clone()).collect()
}

#[tokio::test]
async fn a_name_that_is_close_is_a_question() {
    let login = |t: &str, sites: &[&str]| item(t, t, ItemKind::Login, sites);
    let single = |t: &str| item(t, t, ItemKind::Single, &[]);
    // A sign-in page: the items that name its site and are saved without one.
    let page = login_ask("https://app.supabase.com/sign-in");
    let saved = vec![
        login("Supabase (Soma)", &[]),
        single("SUPABASE_PASSWORD"),
        login("Supabase (old)", &["https://supabase.example"]),
        login("Sign in with an app", &[]),
        login("Stripe", &[]),
    ];
    assert_eq!(
        offered(&page, saved).await,
        ["Supabase (Soma)", "SUPABASE_PASSWORD"]
    );
    // A token: every word that says which service is in the other name.
    let ask = token_ask("Supabase access token");
    assert_eq!(
        offered(&ask, vec![single("Supabase"), single("Supabase prod key")]).await,
        ["Supabase", "Supabase prod key"]
    );
    assert_eq!(
        offered(&ask, vec![login("Supabase", &["https://supabase.com"])]).await,
        ["Supabase"]
    );
    let ask = token_ask("Stripe live key");
    assert!(
        offered(&ask, vec![single("Stripe test key"), single("API key")])
            .await
            .is_empty()
    );
}

#[tokio::test]
async fn a_wrong_item_name_does_not_hide_the_item_of_the_site() {
    let mut ask = login_ask("https://app.supabase.com");
    ask.item = Some("Supabase prod".into());
    assert_eq!(offered(&ask, vec![supabase()]).await, ["Supabase (Soma)"]);
    // The named item exists, for another site: nothing else is proposed.
    let other = item("it_9", "Supabase prod", ItemKind::Login, &["other.test"]);
    let src = FakeSource::with("fake", vec![supabase(), other]);
    assert!(matches!(
        broker(&[&src]).resolve(&ask, &Script::default()).await,
        Outcome::OtherSite { .. }
    ));
    // The named item has no site: a doubt, allowed one use at a time.
    ask.item = Some("supabase soma".into());
    let bare = item("it_8", "Supabase Soma", ItemKind::Login, &[]);
    assert_eq!(offered(&ask, vec![bare]).await, ["Supabase Soma"]);
}

#[tokio::test]
async fn none_of_these_asks_for_a_locked_manager_before_the_entry_card() {
    let ask = login_ask("https://supabase.com");
    let known = FakeSource::with("fake", vec![item("a", "Supabase", ItemKind::Login, &[])]);
    let locked = FakeSource::failing("locked", "locked");
    let user = Script::picks(Pick::NoneOfThese);
    let out = broker(&[&known, &locked]).resolve(&ask, &user).await;
    assert!(matches!(out, Outcome::Unavailable { .. }), "{out:?}");
    let kinds: Vec<_> = user.cards.lock().iter().map(|c| c.kind).collect();
    assert_eq!(kinds, ["choose", "unlock"]);
}

#[tokio::test]
async fn a_no_holds_for_the_item_wherever_its_value_would_go() {
    let src = FakeSource::with("fake", vec![supabase()]);
    let b = broker(&[&src]);
    let page = login_ask("https://supabase.com");
    let user = Script::says([deny()]);
    assert_eq!(b.resolve(&page, &user).await, Outcome::Refused);
    let mut file = page.clone();
    file.destination = Destination::Process;
    assert_eq!(b.resolve(&file, &user).await, Outcome::Refused);
    assert_eq!(user.shown(), 1);
}

/// Turns its source off while the card is on screen.
struct TurnsOff(Arc<FakeSource>);

#[async_trait]
impl Approver for TurnsOff {
    async fn approve(&self, _: &SecretCard, _: Duration) -> Reply {
        self.0.on.store(false, Ordering::SeqCst);
        Reply::Decision(ApprovalDecision::ApproveAlways)
    }
}

#[tokio::test]
async fn a_source_turned_off_while_the_card_waits_gives_nothing() {
    let src = FakeSource::with("fake", vec![supabase()]);
    let b = broker(&[&src]);
    let ask = login_ask("https://supabase.com");
    let out = b.resolve(&ask, &TurnsOff(Arc::clone(&src))).await;
    assert!(
        matches!(&out, Outcome::Unavailable { status, .. } if status == "off"),
        "{out:?}"
    );
    assert_eq!(src.reads(), 0);
    assert!(b.always().is_empty());
}

#[tokio::test]
async fn a_no_to_one_locked_manager_names_the_next_one() {
    let first = FakeSource::failing("first", "locked");
    let second = FakeSource::failing("second", "locked");
    let user = Script::default();
    // Popped from the end: "Not now" for both.
    user.unlocks
        .lock()
        .extend([Reply::Decision(deny()), Reply::Decision(deny())]);
    let ask = login_ask("https://supabase.com");
    let out = broker(&[&first, &second]).resolve(&ask, &user).await;
    assert!(matches!(out, Outcome::Unavailable { .. }), "{out:?}");
    let named: Vec<_> = user.cards.lock().iter().map(|c| c.source.clone()).collect();
    assert_eq!(named, [Some("first".into()), Some("second".into())]);
}

#[tokio::test]
async fn none_of_these_then_not_now_types_the_value() {
    let known = FakeSource::with("fake", vec![item("a", "Supabase", ItemKind::Login, &[])]);
    let locked = FakeSource::failing("locked", "locked");
    let user = Script::picks(Pick::NoneOfThese);
    user.unlocks.lock().push(Reply::Decision(deny()));
    let ask = login_ask("https://supabase.com");
    let out = broker(&[&known, &locked]).resolve(&ask, &user).await;
    // The items the user passed on are not shown a second time.
    assert_eq!(out, Outcome::TypeIt);
    assert_eq!(user.shown(), 2);
}

/// The process of an extension ended while its request waited: nobody can use the answer.
#[tokio::test]
async fn the_request_of_an_extension_that_ended_goes_away() {
    let src = FakeSource::with(
        "fake",
        vec![item("v1", "DEPLOY_TOKEN", ItemKind::Single, &[])],
    );
    let (tx, mut live) = tokio::sync::broadcast::channel(16);
    let approvals = Arc::new(ExtensionApprovals::new(Some(tx)));
    let secrets = ExtensionSecrets::new(Arc::new(broker(&[&src])), Arc::clone(&approvals));
    let call = tokio::spawn(async move {
        let args = json!({ "label": "DEPLOY_TOKEN", "reason": "Deploy" });
        secrets.request("dev.x", &args).await
    });
    live.recv().await.unwrap();
    assert_eq!(approvals.pending().len(), 1);
    call.abort();
    assert!(call.await.unwrap_err().is_cancelled());
    assert_eq!(approvals.pending().len(), 0);
}
