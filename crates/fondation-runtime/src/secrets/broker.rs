//! The one place that decides between "ask for an approval" and "ask for the value".

use std::collections::{BTreeMap, HashMap, HashSet};
use std::sync::Arc;
use std::time::{Duration, Instant};

use async_trait::async_trait;
use fondation_protocol::{ApprovalDecision, SECRET_APPROVAL_PREFIX};
use fondation_store::FondationStore;
use futures_util::future::join_all;
use parking_lot::{Mutex, RwLock};
use serde::Serialize;

use super::grants::{AlwaysGrant, Grants, ItemRef, Scope};
use super::matching::matches;
use super::site::hosts;
use super::types::{
    Ask, Destination, FieldKind, Outcome, Release, Requester, SavedItem, SecretSource,
    SourceFailure, WantedField,
};
use crate::sys::now_ms;

/// How long a source has to list its items (an unlock prompt may be on screen).
const LIST_TIMEOUT: Duration = Duration::from_secs(70);
/// Items shown on a "which one" card.
const MAX_CHOICES: usize = 12;
const SHOWN_CHARS: usize = 120;

/// The approval card of one use, the "which one" card, or the card that asks to unlock a source.
/// Names only, never a value.
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct SecretCard {
    /// `secapr_...`, also the `request_id` of the card in the chat.
    pub request_id: String,
    /// `approve`, `choose` or `unlock`.
    pub kind: &'static str,
    /// The chat, or `extension:<id>`.
    pub session: String,
    pub requester: Requester,
    pub title: String,
    pub detail: String,
    pub source: Option<String>,
    pub source_title: Option<String>,
    pub item: Option<String>,
    pub vault: Option<String>,
    /// Registrable domain or host of the page; `None` for a command.
    pub site: Option<String>,
    /// `page` or `process`.
    pub destination: &'static str,
    pub fields: Vec<String>,
    /// Answers to offer: `once`, `session`, `always`, `deny`, or `unlock`, `deny`.
    pub choices: Vec<&'static str>,
    /// Items to offer on a "which one" card, in order.
    pub items: Vec<CardItem>,
    pub created_ms: i64,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct CardItem {
    pub title: String,
    pub source: String,
    pub source_title: String,
    pub vault: Option<String>,
    pub account: Option<String>,
    /// Hosts of the sites saved with the item.
    pub site: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Reply {
    Decision(ApprovalDecision),
    /// Nobody answered in time, or the card closed with its turn.
    NoAnswer,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Pick {
    Item(usize),
    /// "None of these": the user types the value.
    NoneOfThese,
    Refused,
    NoAnswer,
    /// This caller has no place for a "which one" card.
    Unsupported,
}

/// Where a card is shown: the chat of the requester, or the apps for an extension.
#[async_trait]
pub trait Approver: Send + Sync {
    async fn approve(&self, card: &SecretCard, timeout: Duration) -> Reply;
    /// Any approval means "unlock it". By default nobody can be asked.
    async fn unlock(&self, _card: &SecretCard, _timeout: Duration) -> Reply {
        Reply::NoAnswer
    }
    async fn choose(&self, _card: &SecretCard, _timeout: Duration) -> Pick {
        Pick::Unsupported
    }
}

/// The cards of one request: all of them together last no longer than the request.
struct Within<'a> {
    approver: &'a dyn Approver,
    end: Instant,
}

impl Within<'_> {
    fn left(&self) -> Option<Duration> {
        let left = self.end.saturating_duration_since(Instant::now());
        (!left.is_zero()).then_some(left)
    }
}

#[async_trait]
impl Approver for Within<'_> {
    async fn approve(&self, card: &SecretCard, _: Duration) -> Reply {
        match self.left() {
            Some(t) => self.approver.approve(card, t).await,
            None => Reply::NoAnswer,
        }
    }
    async fn unlock(&self, card: &SecretCard, _: Duration) -> Reply {
        match self.left() {
            Some(t) => self.approver.unlock(card, t).await,
            None => Reply::NoAnswer,
        }
    }
    async fn choose(&self, card: &SecretCard, _: Duration) -> Pick {
        match self.left() {
            Some(t) => self.approver.choose(card, t).await,
            None => Pick::NoAnswer,
        }
    }
}

type IdentityFn = dyn Fn(&str) -> Option<Requester> + Send + Sync;
type Gate = Arc<tokio::sync::Mutex<()>>;

pub struct SecretBroker {
    sources: RwLock<Vec<Arc<dyn SecretSource>>>,
    identity: RwLock<Option<Arc<IdentityFn>>>,
    grants: Grants,
    cards: Mutex<BTreeMap<String, SecretCard>>,
    /// One question at a time per session and destination.
    gates: Mutex<HashMap<(String, String), Gate>>,
}

struct Found {
    source: Arc<dyn SecretSource>,
    item: SavedItem,
}

impl Found {
    fn reference(&self) -> ItemRef<'_> {
        ItemRef {
            source: self.source.id(),
            source_title: self.source.title(),
            id: &self.item.id,
            title: &self.item.title,
        }
    }

    fn key(&self) -> (String, String) {
        (self.source.id().into(), self.item.id.clone())
    }

    /// The source was turned off while its card waited: it gives nothing.
    fn off(&self) -> Outcome {
        let e = SourceFailure::new("off", "It was turned off in Settings.");
        unavailable(self.source.as_ref(), e)
    }

    fn site(&self) -> Option<String> {
        let sites = self.item.parsed_sites();
        (!sites.is_empty()).then(|| shown(&hosts(&sites)))
    }
}

/// A locked source that may hold the item no other source has.
struct Locked {
    source: Arc<dyn SecretSource>,
    message: String,
}

/// What came of the card that asks to unlock a source.
#[derive(PartialEq, Eq)]
enum Unlock {
    Tried,
    Refused,
    NoAnswer,
}

/// Items the user looked at and did not want: `(source, item)`.
type Passed = HashSet<(String, String)>;

/// Removes the card from the pending list however the wait ends.
struct Shown<'a>(&'a SecretBroker, String);

impl Drop for Shown<'_> {
    fn drop(&mut self) {
        self.0.cards.lock().remove(&self.1);
    }
}

/// One line without control characters, short enough for a card.
fn shown(text: &str) -> String {
    let line = text
        .chars()
        .map(|c| if c.is_control() { ' ' } else { c })
        .collect::<String>()
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ");
    if line.chars().count() > SHOWN_CHARS {
        let cut: String = line.chars().take(SHOWN_CHARS).collect();
        format!("{cut}...")
    } else {
        line
    }
}

fn field_title(f: &WantedField) -> String {
    shown(&f.title())
}

impl SecretBroker {
    /// `store` keeps the "always" approvals; `None` keeps them in memory (tests).
    pub fn new(store: Option<Arc<FondationStore>>) -> Self {
        Self {
            sources: RwLock::new(Vec::new()),
            identity: RwLock::new(None),
            grants: Grants::new(store),
            cards: Mutex::new(BTreeMap::new()),
            gates: Mutex::new(HashMap::new()),
        }
    }

    /// The password managers, in the order they are named. Replaces the earlier list.
    pub fn set_sources(&self, sources: Vec<Arc<dyn SecretSource>>) {
        *self.sources.write() = sources;
    }

    /// Who a chat belongs to when it is not simply its project (a bot, an automation).
    pub fn set_identity(&self, f: impl Fn(&str) -> Option<Requester> + Send + Sync + 'static) {
        *self.identity.write() = Some(Arc::new(f));
    }

    pub(crate) fn identity(&self, thread_id: &str) -> Option<Requester> {
        let f = self.identity.read().clone();
        f.and_then(|f| f(thread_id))
    }

    /// Cards waiting for an answer, oldest first.
    pub fn pending(&self) -> Vec<SecretCard> {
        let mut cards: Vec<_> = self.cards.lock().values().cloned().collect();
        cards.sort_by_key(|c| c.created_ms);
        cards
    }

    /// The answer the card `request_id` really gives: "for this session" and "always" count as
    /// once when the card does not offer them, whatever the app sent.
    pub(crate) fn narrow(&self, request_id: &str, decision: ApprovalDecision) -> ApprovalDecision {
        let choice = match decision {
            ApprovalDecision::ApproveSession => "session",
            ApprovalDecision::ApproveAlways => "always",
            _ => return decision,
        };
        let offered = !request_id.starts_with(SECRET_APPROVAL_PREFIX)
            || self
                .cards
                .lock()
                .get(request_id)
                .is_some_and(|c| c.choices.contains(&choice));
        if offered {
            decision
        } else {
            ApprovalDecision::ApproveOnce
        }
    }

    pub fn always(&self) -> Vec<AlwaysGrant> {
        self.grants.always()
    }

    /// Forgets one "always" approval. False when there is none with this id.
    pub fn revoke(&self, id: &str) -> bool {
        self.grants.revoke_one(id)
    }

    pub fn revoke_all(&self) -> usize {
        self.grants.revoke(|_| true, |_, _| true)
    }

    /// The source was turned off: approvals to use it do not come back with it.
    pub fn forget_source(&self, source: &str) {
        self.grants
            .revoke(|g| g.source == source, |s, _| s == source);
    }

    pub fn forget_item(&self, source: &str, item_id: &str) {
        self.grants.revoke(
            |g| g.source == source && g.item_id == item_id,
            |s, i| s == source && i == item_id,
        );
    }

    fn gate(&self, ask: &Ask) -> Gate {
        let mut gates = self.gates.lock();
        gates.retain(|_, g| Arc::strong_count(g) > 1);
        Arc::clone(
            gates
                .entry((ask.session.clone(), ask.destination.key()))
                .or_default(),
        )
    }

    /// Looks for the item in every source that is on and settles its use with the user.
    pub async fn resolve(&self, ask: &Ask, approver: &dyn Approver) -> Outcome {
        let mut ask = ask.clone();
        ask.fields.retain(|f| f.kind != FieldKind::OneTimeCode);
        if !ask.fields.iter().any(|f| f.secret) {
            return Outcome::NotFound;
        }
        let approver = &Within {
            approver,
            end: Instant::now() + ask.timeout,
        };
        let gate = self.gate(&ask);
        let Ok(_one_at_a_time) = tokio::time::timeout(ask.timeout, gate.lock()).await else {
            return Outcome::TimedOut;
        };
        ask.timeout = approver.left().unwrap_or_default();
        let mut still_locked = None;
        let mut passed = Passed::new();
        let outcome = loop {
            let locked = match self.settle(&ask, &mut passed, approver).await {
                Ok(outcome) => break outcome,
                Err(locked) => locked,
            };
            let again = still_locked.replace(locked.source.id().to_string());
            let again = again.as_deref() == Some(locked.source.id());
            // After a "no", another locked source may still have the item.
            if self.ask_unlock(&ask, &locked, again, approver).await == Unlock::NoAnswer {
                break locked.outcome();
            }
            ask.timeout = approver.left().unwrap_or_default();
        };
        tracing::info!(
            requester = ask.requester.key.split(':').next().unwrap_or(""),
            outcome = outcome_name(&outcome),
            "secret_use_settled"
        );
        outcome
    }

    /// `Err`: a locked source hides whether the item exists.
    async fn settle(
        &self,
        ask: &Ask,
        passed: &mut Passed,
        approver: &dyn Approver,
    ) -> Result<Outcome, Locked> {
        let sources: Vec<_> = self
            .sources
            .read()
            .iter()
            .filter(|s| s.enabled())
            .cloned()
            .collect();
        let lists = join_all(sources.iter().map(|s| async move {
            tokio::time::timeout(LIST_TIMEOUT.min(ask.timeout), s.items())
                .await
                .unwrap_or_else(|_| Err(SourceFailure::new("locked", "No answer in time.")))
        }))
        .await;
        let mut found = Vec::new();
        let mut blocked = None;
        let mut locked = None;
        for (source, list) in sources.iter().zip(lists) {
            match list {
                Ok(items) => found.extend(items.into_iter().map(|item| Found {
                    source: Arc::clone(source),
                    item,
                })),
                Err(e) if e.absent() => {}
                Err(e) => {
                    tracing::info!(source = source.id(), status = %e.status, "secret_source_unavailable");
                    if e.locked()
                        && locked.is_none()
                        && !self.grants.unlock_refused(ask, source.id())
                    {
                        locked = Some(Locked {
                            source: Arc::clone(source),
                            message: e.message.clone(),
                        });
                    }
                    blocked.get_or_insert_with(|| unavailable(source.as_ref(), e));
                }
            }
        }
        let items: Vec<&SavedItem> = found.iter().map(|f| &f.item).collect();
        let mut matched = matches(ask, &items);
        let refused = |i: &usize| self.grants.refused(ask, found[*i].reference());
        // A "no" is not asked again under another card.
        if matched.certain.iter().any(refused) {
            return Ok(Outcome::Refused);
        }
        let doubts = matched.doubtful.len();
        matched.doubtful.retain(|i| !refused(i));
        if matched.certain.is_empty() && doubts > 0 && matched.doubtful.is_empty() {
            return Ok(Outcome::Refused);
        }
        for list in [&mut matched.certain, &mut matched.doubtful] {
            list.retain(|i| !passed.contains(&found[*i].key()));
        }
        let certain = !matched.certain.is_empty();
        let candidates = if certain {
            matched.certain
        } else {
            matched.doubtful
        };
        if candidates.is_empty() {
            if let Some(item) = matched.other_site {
                return Ok(Outcome::OtherSite { item });
            }
            return match locked {
                Some(l) => Err(l),
                // The user saw the items, and was asked to unlock the rest.
                None if !passed.is_empty() => Ok(Outcome::TypeIt),
                None => Ok(blocked.unwrap_or(Outcome::NotFound)),
            };
        }
        if matches!(&ask.destination, Destination::Page(s) if !s.secure()) {
            return Ok(Outcome::NotSecure);
        }
        let candidates: Vec<&Found> = candidates.into_iter().map(|i| &found[i]).collect();
        let mut allowed = candidates
            .iter()
            .filter_map(|f| self.grants.covering(ask, f.reference()).map(|s| (*f, s)));
        if let Some((one, scope)) = allowed.next()
            && allowed.next().is_none()
        {
            tracing::info!(source = one.source.id(), scope = ?scope, "secret_use_allowed_before");
            return Ok(self.read(ask, one, approver).await);
        }
        if certain && candidates.len() == 1 {
            return Ok(self.ask_use(ask, candidates[0], approver).await);
        }
        let outcome = self.ask_which(ask, &candidates, approver).await;
        match (&outcome, locked) {
            (Outcome::TypeIt, Some(l)) => {
                passed.extend(candidates.iter().map(|f| f.key()));
                Err(l)
            }
            _ => Ok(outcome),
        }
    }

    /// Asks to unlock the source, and starts its unlock. `again`: the last attempt left it locked.
    async fn ask_unlock(
        &self,
        ask: &Ask,
        locked: &Locked,
        again: bool,
        approver: &dyn Approver,
    ) -> Unlock {
        let source = locked.source.as_ref();
        if ask.timeout.is_zero() {
            return Unlock::NoAnswer;
        }
        if self.grants.unlock_refused(ask, source.id()) {
            return Unlock::Refused;
        }
        let mut lines = Vec::new();
        if again {
            lines.push(format!("Still locked: {}", shown(&locked.message)));
        }
        lines.push(format!("Needed for: {}", destination_title(ask)));
        lines.push(values_line(ask));
        lines.extend(common_lines(ask));
        let title = format!("{} is locked", source.title());
        let mut card = self.card(ask, "unlock", title, lines.join("\n"));
        card.request_id = format!(
            "{SECRET_APPROVAL_PREFIX}unlock_{}",
            uuid::Uuid::new_v4().simple()
        );
        card.source = Some(source.id().into());
        card.source_title = Some(source.title().into());
        card.choices = vec!["unlock", "deny"];
        let shown = self.show(&card);
        let reply = approver.unlock(&card, ask.timeout).await;
        drop(shown);
        match reply {
            Reply::NoAnswer => Unlock::NoAnswer,
            Reply::Decision(ApprovalDecision::Deny { .. }) => {
                self.grants.refuse_unlock(ask, source.id());
                Unlock::Refused
            }
            Reply::Decision(_) => {
                // What is left of the request, when the manager waits longer than that.
                let _ = tokio::time::timeout(ask.timeout, source.unlock()).await;
                Unlock::Tried
            }
        }
    }

    /// Reads the values of an approved use. A manager can lock itself while the card waits: it asks
    /// to be unlocked, and the approval already given still counts.
    async fn read(&self, ask: &Ask, found: &Found, approver: &dyn Approver) -> Outcome {
        if let Release::Manager { server } = found.source.release() {
            return Outcome::InManager {
                source: found.source.id().into(),
                server,
                item: found.item.title.clone(),
            };
        }
        let mut again = false;
        loop {
            let e = match found.source.read(&found.item, &ask.fields, ask).await {
                Ok(mut values) => {
                    values.retain(|k, v| {
                        !v.expose().is_empty() && ask.fields.iter().any(|f| &f.name == k)
                    });
                    return Outcome::Approved {
                        source: found.source.id().into(),
                        item: found.item.title.clone(),
                        sites: found.item.parsed_sites(),
                        values,
                    };
                }
                Err(e) => e,
            };
            tracing::info!(source = found.source.id(), status = %e.status, "secret_read_failed");
            let locked = Locked {
                source: Arc::clone(&found.source),
                message: e.message.clone(),
            };
            if !e.locked() || self.ask_unlock(ask, &locked, again, approver).await != Unlock::Tried
            {
                return unavailable(found.source.as_ref(), e);
            }
            again = true;
        }
    }

    fn card(&self, ask: &Ask, kind: &'static str, title: String, detail: String) -> SecretCard {
        SecretCard {
            request_id: format!("{SECRET_APPROVAL_PREFIX}{}", uuid::Uuid::new_v4().simple()),
            kind,
            session: ask.session.clone(),
            requester: Requester {
                key: ask.requester.key.clone(),
                title: shown(&ask.requester.title),
            },
            title,
            detail,
            source: None,
            source_title: None,
            item: None,
            vault: None,
            site: match &ask.destination {
                Destination::Page(s) => Some(s.host.clone()),
                _ => ask.site.as_ref().map(|s| s.host.clone()),
            },
            destination: match ask.destination {
                Destination::Process => "process",
                _ => "page",
            },
            fields: ask.fields.iter().map(field_title).collect(),
            choices: Vec::new(),
            items: Vec::new(),
            created_ms: now_ms(),
        }
    }

    fn show<'a>(&'a self, card: &SecretCard) -> Shown<'a> {
        self.cards
            .lock()
            .insert(card.request_id.clone(), card.clone());
        Shown(self, card.request_id.clone())
    }

    async fn ask_use(&self, ask: &Ask, found: &Found, approver: &dyn Approver) -> Outcome {
        // The manager shows its own approval.
        if matches!(found.source.release(), Release::Manager { .. }) {
            return self.read(ask, found, approver).await;
        }
        let title = format!(
            "{}: Fondation would like to use \"{}\" for {}",
            found.source.title(),
            shown(&found.item.title),
            destination_title(ask)
        );
        let mut lines = vec![values_line(ask)];
        if let Some(v) = &found.item.vault {
            lines.push(format!("Vault: {}", shown(v)));
        }
        // The request names no page: the value is only for the site of the item.
        let site = match ask.destination {
            Destination::AnyPage => found.site(),
            _ => None,
        };
        if let Some(s) = &site {
            lines.push(format!("Site: {s}"));
        }
        lines.extend(common_lines(ask));
        let mut card = self.card(ask, "approve", title, lines.join("\n"));
        card.source = Some(found.source.id().into());
        card.source_title = Some(found.source.title().into());
        card.item = Some(shown(&found.item.title));
        card.vault = found.item.vault.as_deref().map(shown);
        card.site = card.site.or(site);
        card.choices = if ask.destination.bound() {
            vec!["once", "session", "always", "deny"]
        } else {
            vec!["once", "deny"]
        };
        let shown = self.show(&card);
        let reply = approver.approve(&card, ask.timeout).await;
        drop(shown);
        match reply {
            Reply::NoAnswer => Outcome::TimedOut,
            Reply::Decision(ApprovalDecision::Deny { .. }) => {
                self.grants.refuse(ask, found.reference());
                Outcome::Refused
            }
            Reply::Decision(_) if !found.source.enabled() => found.off(),
            Reply::Decision(decision) => {
                match decision {
                    ApprovalDecision::ApproveSession => {
                        self.grants.allow(ask, found.reference(), Scope::Session)
                    }
                    ApprovalDecision::ApproveAlways => {
                        self.grants.allow(ask, found.reference(), Scope::Always)
                    }
                    _ => {}
                }
                self.read(ask, found, approver).await
            }
        }
    }

    /// Picking an item allows this one use of it.
    async fn ask_which(&self, ask: &Ask, found: &[&Found], approver: &dyn Approver) -> Outcome {
        let found = &found[..found.len().min(MAX_CHOICES)];
        let title = format!(
            "Which item should Fondation use for {}?",
            destination_title(ask)
        );
        let mut card = self.card(ask, "choose", title, common_lines(ask).join("\n"));
        card.items = found
            .iter()
            .map(|f| CardItem {
                title: shown(&f.item.title),
                source: f.source.id().into(),
                source_title: f.source.title().into(),
                vault: f.item.vault.as_deref().map(shown),
                account: f.item.account.as_deref().map(shown),
                site: f.site(),
            })
            .collect();
        let shown_card = self.show(&card);
        let pick = approver.choose(&card, ask.timeout).await;
        drop(shown_card);
        match pick {
            Pick::Item(i) => match found.get(i) {
                Some(f) if !f.source.enabled() => f.off(),
                Some(f) => self.read(ask, f, approver).await,
                None => Outcome::TimedOut,
            },
            Pick::NoneOfThese => Outcome::TypeIt,
            Pick::NoAnswer => Outcome::TimedOut,
            Pick::Refused => {
                for f in found {
                    self.grants.refuse(ask, f.reference());
                }
                Outcome::Refused
            }
            Pick::Unsupported => {
                let mut seen = HashSet::new();
                Outcome::ChooseItem {
                    candidates: found
                        .iter()
                        .map(|f| f.item.title.clone())
                        .filter(|t| seen.insert(t.clone()))
                        .collect(),
                }
            }
        }
    }
}

/// An extension reads its file itself: the card names it instead of a command.
fn destination_title(ask: &Ask) -> String {
    match ask.destination {
        Destination::Process if ask.requester.key.starts_with("extension:") => {
            shown(&ask.requester.title)
        }
        _ => ask.destination.title(),
    }
}

fn values_line(ask: &Ask) -> String {
    let fields: Vec<_> = ask.fields.iter().map(field_title).collect();
    format!("Values: {}", fields.join(", "))
}

fn common_lines(ask: &Ask) -> Vec<String> {
    let mut lines = Vec::new();
    if let (Destination::Process, Some(site)) = (&ask.destination, &ask.site) {
        lines.push(format!("Site: {}", site.host));
    }
    lines.push(format!("Asked by: {}", shown(&ask.requester.title)));
    let reason = shown(&ask.reason);
    if !reason.is_empty() {
        lines.push(format!("Reason it gave: {reason}"));
    }
    lines
}

impl Locked {
    fn outcome(&self) -> Outcome {
        let e = SourceFailure::new("locked", self.message.clone());
        unavailable(self.source.as_ref(), e)
    }
}

fn unavailable(source: &dyn SecretSource, e: SourceFailure) -> Outcome {
    Outcome::Unavailable {
        source: source.title().into(),
        status: e.status,
        message: shown(&e.message),
    }
}

fn outcome_name(o: &Outcome) -> &'static str {
    match o {
        Outcome::NotFound => "not_found",
        Outcome::TypeIt => "type_it",
        Outcome::Approved { .. } => "approved",
        Outcome::InManager { .. } => "in_manager",
        Outcome::ChooseItem { .. } => "choose_item",
        Outcome::OtherSite { .. } => "other_site",
        Outcome::NotSecure => "not_secure",
        Outcome::Refused => "refused",
        Outcome::TimedOut => "timed_out",
        Outcome::Unavailable { .. } => "unavailable",
    }
}
