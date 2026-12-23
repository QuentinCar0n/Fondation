//! The one place that decides between "ask for an approval" and "ask for the value".

use std::collections::{BTreeMap, HashMap, HashSet};
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use fondation_protocol::{ApprovalDecision, SECRET_APPROVAL_PREFIX};
use fondation_store::FondationStore;
use futures_util::future::join_all;
use parking_lot::{Mutex, RwLock};
use serde::Serialize;

use super::grants::{AlwaysGrant, Grants, ItemRef, Scope};
use super::matching::matches;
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

/// The approval card of one use, or the "which one" card. Names only, never a value.
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct SecretCard {
    /// `secapr_...`, also the `request_id` of the card in the chat.
    pub request_id: String,
    /// `approve` or `choose`.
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
    /// Answers to offer on an approval card: `once`, `session`, `always`, `deny`.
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
    async fn choose(&self, _card: &SecretCard, _timeout: Duration) -> Pick {
        Pick::Unsupported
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
}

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
    match f.kind {
        FieldKind::Username => "username".into(),
        FieldKind::Password => "password".into(),
        FieldKind::Token => "API token".into(),
        FieldKind::OneTimeCode => "one-time code".into(),
        FieldKind::Named => shown(&f.label),
    }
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

    pub fn always(&self) -> Vec<AlwaysGrant> {
        self.grants.always()
    }

    /// Forgets one "always" approval. False when there is none with this id.
    pub fn revoke(&self, id: &str) -> bool {
        self.grants.revoke(|g| g.id == id, |_, _| false) > 0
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
        let gate = self.gate(&ask);
        let _one_at_a_time = gate.lock().await;
        let outcome = self.settle(&ask, approver).await;
        tracing::info!(
            requester = ask.requester.key.split(':').next().unwrap_or(""),
            outcome = outcome_name(&outcome),
            "secret_use_settled"
        );
        outcome
    }

    async fn settle(&self, ask: &Ask, approver: &dyn Approver) -> Outcome {
        let sources: Vec<_> = self
            .sources
            .read()
            .iter()
            .filter(|s| s.enabled())
            .cloned()
            .collect();
        let lists = join_all(sources.iter().map(|s| async move {
            tokio::time::timeout(LIST_TIMEOUT, s.items())
                .await
                .unwrap_or_else(|_| Err(SourceFailure::new("locked", "No answer in time.")))
        }))
        .await;
        let mut found = Vec::new();
        let mut blocked = None;
        for (source, list) in sources.iter().zip(lists) {
            match list {
                Ok(items) => found.extend(items.into_iter().map(|item| Found {
                    source: Arc::clone(source),
                    item,
                })),
                Err(e) if e.absent() => {}
                Err(e) => {
                    tracing::info!(source = source.id(), status = %e.status, "secret_source_unavailable");
                    blocked.get_or_insert_with(|| unavailable(source.as_ref(), e));
                }
            }
        }
        let items: Vec<&SavedItem> = found.iter().map(|f| &f.item).collect();
        let matched = matches(ask, &items);
        let certain = !matched.certain.is_empty();
        let candidates = if certain {
            matched.certain
        } else {
            matched.doubtful
        };
        if candidates.is_empty() {
            if let Some(item) = matched.other_site {
                return Outcome::OtherSite { item };
            }
            return blocked.unwrap_or(Outcome::NotFound);
        }
        if matches!(&ask.destination, Destination::Page(s) if !s.secure()) {
            return Outcome::NotSecure;
        }
        let candidates: Vec<&Found> = candidates.into_iter().map(|i| &found[i]).collect();
        // A "no" is not asked again under another card.
        if candidates
            .iter()
            .any(|f| self.grants.refused(ask, f.reference()))
        {
            return Outcome::Refused;
        }
        let mut allowed = candidates
            .iter()
            .filter_map(|f| self.grants.covering(ask, f.reference()).map(|s| (*f, s)));
        if let Some((one, scope)) = allowed.next()
            && allowed.next().is_none()
        {
            tracing::info!(source = one.source.id(), scope = ?scope, "secret_use_allowed_before");
            return self.read(ask, one).await;
        }
        if certain && candidates.len() == 1 {
            return self.ask_use(ask, candidates[0], approver).await;
        }
        self.ask_which(ask, &candidates, approver).await
    }

    async fn read(&self, ask: &Ask, found: &Found) -> Outcome {
        if let Release::Manager { server } = found.source.release() {
            return Outcome::InManager {
                source: found.source.id().into(),
                server,
                item: found.item.title.clone(),
            };
        }
        match found.source.read(&found.item, &ask.fields, ask).await {
            Ok(mut values) => {
                values.retain(|k, v| {
                    !v.expose().is_empty() && ask.fields.iter().any(|f| &f.name == k)
                });
                Outcome::Approved {
                    source: found.source.id().into(),
                    item: found.item.title.clone(),
                    values,
                }
            }
            Err(e) => {
                tracing::info!(source = found.source.id(), status = %e.status, "secret_read_failed");
                unavailable(found.source.as_ref(), e)
            }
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
            return self.read(ask, found).await;
        }
        let title = format!(
            "{}: Fondation would like to use \"{}\" for {}",
            found.source.title(),
            shown(&found.item.title),
            ask.destination.title()
        );
        let mut lines = vec![format!(
            "Values: {}",
            ask.fields
                .iter()
                .map(field_title)
                .collect::<Vec<_>>()
                .join(", ")
        )];
        if let Some(v) = &found.item.vault {
            lines.push(format!("Vault: {}", shown(v)));
        }
        lines.extend(common_lines(ask));
        let mut card = self.card(ask, "approve", title, lines.join("\n"));
        card.source = Some(found.source.id().into());
        card.source_title = Some(found.source.title().into());
        card.item = Some(shown(&found.item.title));
        card.vault = found.item.vault.as_deref().map(shown);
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
                self.read(ask, found).await
            }
        }
    }

    /// Picking an item allows this one use of it.
    async fn ask_which(&self, ask: &Ask, found: &[&Found], approver: &dyn Approver) -> Outcome {
        let found = &found[..found.len().min(MAX_CHOICES)];
        let title = format!(
            "Which item should Fondation use for {}?",
            ask.destination.title()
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
            })
            .collect();
        let shown_card = self.show(&card);
        let pick = approver.choose(&card, ask.timeout).await;
        drop(shown_card);
        match pick {
            Pick::Item(i) => match found.get(i) {
                Some(f) => self.read(ask, f).await,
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
