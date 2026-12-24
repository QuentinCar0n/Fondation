//! What the user already answered: approvals for a session or for always, and refusals.

use std::collections::HashSet;
use std::sync::Arc;
use std::time::{Duration, Instant};

use fondation_store::{FondationStore, KvList};
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};

use super::types::Ask;
use crate::sys::now_ms;

const KV_ALWAYS: &str = "secret_approvals.always";
/// How long a refusal holds when the request belongs to no turn.
const REFUSAL_WITHOUT_TURN: Duration = Duration::from_secs(10 * 60);
/// Destination of a refusal that is about a whole source.
const UNLOCK: &str = "unlock";
const REFUSAL_IN_TURN: Duration = Duration::from_secs(24 * 60 * 60);

/// An "Always allow" the user gave. Names only, never a value.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AlwaysGrant {
    pub id: String,
    /// `Requester::key`.
    pub requester: String,
    pub requester_title: String,
    pub source: String,
    pub source_title: String,
    pub item_id: String,
    pub item: String,
    /// `page:<registrable domain>`.
    pub destination: String,
    pub destination_title: String,
    pub fields: Vec<String>,
    pub created_ms: i64,
}

/// An item of a source.
#[derive(Debug, Clone, Copy)]
pub(super) struct ItemRef<'a> {
    pub source: &'a str,
    pub source_title: &'a str,
    pub id: &'a str,
    pub title: &'a str,
}

#[derive(PartialEq, Eq, Hash)]
struct SessionGrant {
    session: String,
    requester: String,
    source: String,
    item_id: String,
    destination: String,
    field: String,
}

struct Refusal {
    session: String,
    run: Option<String>,
    source: String,
    item_id: String,
    destination: String,
    until: Instant,
}

pub(super) struct Grants {
    /// Keeps the approvals this version cannot read. They allow nothing.
    saved: KvList,
    always: Mutex<Vec<AlwaysGrant>>,
    session: Mutex<HashSet<SessionGrant>>,
    refused: Mutex<Vec<Refusal>>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Scope {
    Session,
    Always,
}

fn field_keys(ask: &Ask) -> Vec<String> {
    let mut keys: Vec<String> = ask.fields.iter().map(|f| f.grant_key()).collect();
    keys.sort();
    keys.dedup();
    keys
}

impl Grants {
    pub fn new(store: Option<Arc<FondationStore>>) -> Self {
        let (saved, mut always) = KvList::open::<AlwaysGrant>(store, KV_ALWAYS);
        let before = always.len();
        // An earlier version kept approvals for "a command", which covered any command.
        always.retain(|g| g.destination.starts_with("page:"));
        let dropped = before - always.len();
        let grants = Self {
            saved,
            always: Mutex::new(always),
            session: Mutex::new(HashSet::new()),
            refused: Mutex::new(Vec::new()),
        };
        if dropped > 0 {
            tracing::info!(count = dropped, "secret_approvals_for_commands_dropped");
            grants.persist(&grants.always());
        }
        grants
    }

    fn persist(&self, list: &[AlwaysGrant]) {
        if let Err(e) = self.saved.save(list, now_ms()) {
            tracing::warn!(error = %e, "secret_approvals_save_failed");
        }
    }

    /// The approval that covers this exact item, requester, destination and every field.
    pub fn covering(&self, ask: &Ask, item: ItemRef<'_>) -> Option<Scope> {
        if !ask.destination.bound() {
            return None;
        }
        let destination = ask.destination.key();
        let fields = field_keys(ask);
        let always = self.always.lock().iter().any(|g| {
            g.requester == ask.requester.key
                && g.source == item.source
                && g.item_id == item.id
                && g.destination == destination
                && fields.iter().all(|f| g.fields.contains(f))
        });
        if always {
            return Some(Scope::Always);
        }
        let session = self.session.lock();
        fields
            .into_iter()
            .all(|field| {
                session.contains(&SessionGrant {
                    session: ask.session.clone(),
                    requester: ask.requester.key.clone(),
                    source: item.source.into(),
                    item_id: item.id.into(),
                    destination: destination.clone(),
                    field,
                })
            })
            .then_some(Scope::Session)
    }

    pub fn allow(&self, ask: &Ask, item: ItemRef<'_>, scope: Scope) {
        if !ask.destination.bound() {
            return;
        }
        let destination = ask.destination.key();
        if scope == Scope::Session {
            let mut session = self.session.lock();
            for field in field_keys(ask) {
                session.insert(SessionGrant {
                    session: ask.session.clone(),
                    requester: ask.requester.key.clone(),
                    source: item.source.into(),
                    item_id: item.id.into(),
                    destination: destination.clone(),
                    field,
                });
            }
            return;
        }
        let list = {
            let mut always = self.always.lock();
            always.push(AlwaysGrant {
                id: format!("sag_{}", uuid::Uuid::new_v4().simple()),
                requester: ask.requester.key.clone(),
                requester_title: ask.requester.title.clone(),
                source: item.source.into(),
                source_title: item.source_title.into(),
                item_id: item.id.into(),
                item: item.title.into(),
                destination,
                destination_title: ask.destination.title(),
                fields: field_keys(ask),
                created_ms: now_ms(),
            });
            always.clone()
        };
        self.persist(&list);
    }

    pub fn always(&self) -> Vec<AlwaysGrant> {
        self.always.lock().clone()
    }

    /// Forgets one "always" approval. Returns whether there was one.
    pub fn revoke_one(&self, id: &str) -> bool {
        let list = {
            let mut always = self.always.lock();
            let before = always.len();
            always.retain(|g| g.id != id);
            if always.len() == before {
                return false;
            }
            always.clone()
        };
        self.persist(&list);
        true
    }

    /// Forgets the "always" and session approvals that `gone` names. Returns how many "always"
    /// approvals went. Approvals that could not be read go too: one could be among them.
    pub fn revoke(
        &self,
        gone: impl Fn(&AlwaysGrant) -> bool,
        gone_session: impl Fn(&str, &str) -> bool,
    ) -> usize {
        self.session
            .lock()
            .retain(|g| !gone_session(&g.source, &g.item_id));
        let (removed, list) = {
            let mut always = self.always.lock();
            let before = always.len();
            always.retain(|g| !gone(g));
            (before - always.len(), always.clone())
        };
        if let Err(e) = self.saved.replace(&list, now_ms()) {
            tracing::warn!(error = %e, "secret_approvals_save_failed");
        }
        removed
    }

    pub fn refuse(&self, ask: &Ask, item: ItemRef<'_>) {
        self.refuse_for(ask, item.source, item.id, ask.destination.key());
    }

    /// The user said no to unlocking this source.
    pub fn refuse_unlock(&self, ask: &Ask, source: &str) {
        self.refuse_for(ask, source, "", UNLOCK.into());
    }

    fn refuse_for(&self, ask: &Ask, source: &str, item_id: &str, destination: String) {
        let now = Instant::now();
        let hold = if ask.run.is_some() {
            REFUSAL_IN_TURN
        } else {
            REFUSAL_WITHOUT_TURN
        };
        let mut refused = self.refused.lock();
        refused.retain(|r| r.until > now);
        refused.push(Refusal {
            session: ask.session.clone(),
            run: ask.run.clone(),
            source: source.into(),
            item_id: item_id.into(),
            destination,
            until: now + hold,
        });
    }

    /// The user already said no to this item for this destination in this turn.
    pub fn refused(&self, ask: &Ask, item: ItemRef<'_>) -> bool {
        self.refused_for(ask, item.source, item.id, &ask.destination.key())
    }

    pub fn unlock_refused(&self, ask: &Ask, source: &str) -> bool {
        self.refused_for(ask, source, "", UNLOCK)
    }

    fn refused_for(&self, ask: &Ask, source: &str, item_id: &str, destination: &str) -> bool {
        let now = Instant::now();
        self.refused.lock().iter().any(|r| {
            r.until > now
                && r.session == ask.session
                && r.run == ask.run
                && r.source == source
                && r.item_id == item_id
                && r.destination == destination
        })
    }
}
