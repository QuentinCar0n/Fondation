//! What a requester gets back: a path or a one-use reference, never the value.

use std::collections::BTreeMap;
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use serde_json::{Map, Value, json};

use super::broker::{Approver, Reply, SecretBroker, SecretCard};
use super::files::SHORT_TTL;
use super::site::Site;
use super::types::{Ask, Destination, FieldKind, Outcome, Requester, SecretValue};
use crate::ExtensionApprovals;
use crate::thread::secret_requests::{self as typed, RefUse};

/// Field name of a request for a single value.
pub(crate) const SINGLE: &str = "secret";

const NOTE_REFUSED: &str = "The user refused the use of this saved secret. Don't ask again in this turn, in chat or another way; say what's blocked and go on without it.";
const NOTE_UNAVAILABLE: &str = "A password manager that is on can't answer, so the secret may be saved there. Tell the user what to do in that app, then ask again. Don't ask the user to type or paste the value.";
const NOTE_OTHER_SITE: &str = "This item is saved for another site and was not used. Check the page address before you ask again.";
const NOTE_NOT_SECURE: &str = "The secret is saved, but this page is not HTTPS, so it is not typed there. Open the HTTPS address of the site and ask again. Don't ask the user to type it.";
const NOTE_CHOOSE: &str =
    "Several saved items could be the one. Ask again with item set to one of these titles.";
const NOTE_NOT_FOUND: &str = "No password manager that is on has this item. The user can add it to the Fondation vault in Settings > Connectors > Passwords.";

fn in_manager_note(server: &str) -> String {
    format!(
        "The item exists. Use it through the {server} MCP tools: that app asks the user for the approval and delivers the value itself. Don't ask the user to type it."
    )
}

/// The answer to give when there is nothing to deliver. `None` when the value has to be typed,
/// or was approved.
pub(crate) fn stopped(outcome: &Outcome) -> Option<Value> {
    Some(match outcome {
        Outcome::NotFound | Outcome::TypeIt | Outcome::Approved { .. } => return None,
        Outcome::InManager {
            source,
            server,
            item,
        } => {
            json!({ "status": "use_manager", "source": source, "server": server, "item": item, "note": in_manager_note(server) })
        }
        Outcome::ChooseItem { candidates } => {
            json!({ "status": "choose_item", "items": candidates, "note": NOTE_CHOOSE })
        }
        Outcome::OtherSite { item } => {
            json!({ "status": "site_mismatch", "item": item, "note": NOTE_OTHER_SITE })
        }
        Outcome::NotSecure => json!({ "status": "insecure_page", "note": NOTE_NOT_SECURE }),
        Outcome::Refused => json!({ "status": "declined", "note": NOTE_REFUSED }),
        Outcome::TimedOut => json!({ "status": "timed_out", "note": typed::NOTE_TIMED_OUT }),
        Outcome::Unavailable {
            source,
            status,
            message,
        } => {
            json!({ "status": "source_unavailable", "source": source, "state": status, "message": message, "note": NOTE_UNAVAILABLE })
        }
    })
}

/// An approved value and the sites a reference to it is for.
pub(crate) type SiteValue = (SecretValue, Vec<Site>);

/// Puts approved values where the requester can use them and says where, under the same names as
/// a typed secret (`secretRef`, `secretRefs`, `file`, `files`).
pub(crate) fn deliver(
    values: BTreeMap<String, SiteValue>,
    as_file: bool,
) -> Result<Map<String, Value>, String> {
    let single = values.len() == 1 && values.contains_key(SINGLE);
    let mut out = Map::new();
    if as_file {
        let id = format!("mgr_{}", uuid::Uuid::new_v4().simple());
        let values = values
            .iter()
            .map(|(name, (v, _))| (name.as_str(), v.expose()));
        let files = typed::write_files(&id, values, SHORT_TTL)?;
        if single {
            out.insert("file".into(), json!(files[SINGLE]));
        } else {
            out.insert("files".into(), json!(files));
        }
        return Ok(out);
    }
    let refs: Map<String, Value> = values
        .into_iter()
        .map(|(name, (v, sites))| {
            let to = RefUse::of_item(sites);
            (name, json!(typed::store_ref_for(v.into_inner(), to)))
        })
        .collect();
    if single {
        out.insert("secretRef".into(), refs[SINGLE].clone());
    } else {
        out.insert("secretRefs".into(), json!(refs));
    }
    Ok(out)
}

/// `request_secret` of an extension: approvals go to the apps like its other approvals, and a
/// secret nobody saved is an answer, not a field to fill.
pub struct ExtensionSecrets {
    broker: Arc<SecretBroker>,
    approvals: Arc<ExtensionApprovals>,
}

struct ExtensionApprover<'a> {
    approvals: &'a ExtensionApprovals,
    ext_id: &'a str,
}

/// Takes the notice back when nobody waits for its answer any more: its time is over, or the
/// process of the extension ended.
struct Withdraw<'a> {
    from: &'a ExtensionApprover<'a>,
    request_id: &'a str,
    answered: bool,
}

impl Drop for Withdraw<'_> {
    fn drop(&mut self) {
        if !self.answered {
            let ExtensionApprover { approvals, ext_id } = self.from;
            approvals.withdraw(ext_id, self.request_id);
        }
    }
}

#[async_trait]
impl Approver for ExtensionApprover<'_> {
    async fn approve(&self, card: &SecretCard, timeout: Duration) -> Reply {
        let answer = self
            .approvals
            .ask(self.ext_id, &card.request_id, &card.title, &card.detail);
        let mut notice = Withdraw {
            from: self,
            request_id: &card.request_id,
            answered: false,
        };
        let answer = tokio::time::timeout(timeout, answer).await;
        notice.answered = answer.is_ok();
        match answer {
            Ok(Ok(decision)) => Reply::Decision(decision),
            _ => Reply::NoAnswer,
        }
    }
}

impl ExtensionSecrets {
    pub fn new(broker: Arc<SecretBroker>, approvals: Arc<ExtensionApprovals>) -> Self {
        Self { broker, approvals }
    }

    #[cfg(test)]
    pub(super) fn broker(&self) -> &SecretBroker {
        &self.broker
    }

    /// `args`: `label`, `reason`, `url`, `item`, `fields` and `timeoutMs`, as `request_secret`.
    pub async fn request(&self, ext_id: &str, args: &Value) -> Result<Value, String> {
        let wanted = typed::Wanted::parse(args)?;
        let ask = Ask {
            requester: Requester {
                key: format!("extension:{ext_id}"),
                title: format!("the extension {ext_id}"),
            },
            session: format!("extension:{ext_id}"),
            run: None,
            names: vec![wanted.label.clone()],
            reason: wanted.reason.clone(),
            site: wanted.site(),
            item: wanted.item.clone(),
            fields: wanted.wanted_fields(),
            destination: Destination::Process,
            timeout: wanted.timeout,
        };
        match self
            .broker
            .resolve(
                &ask,
                &ExtensionApprover {
                    approvals: &self.approvals,
                    ext_id,
                },
            )
            .await
        {
            Outcome::Approved {
                source,
                item,
                values,
                ..
            } => {
                let missing: Vec<&str> = ask
                    .fields
                    .iter()
                    .filter(|f| f.kind != FieldKind::OneTimeCode)
                    .map(|f| f.name.as_str())
                    .filter(|n| !values.contains_key(*n))
                    .collect();
                if values.is_empty() {
                    return Ok(json!({ "status": "not_found", "note": NOTE_NOT_FOUND }));
                }
                let mut out = Map::from_iter([
                    ("status".to_string(), json!("approved")),
                    ("source".to_string(), json!(source)),
                    ("item".to_string(), json!(item)),
                ]);
                if !missing.is_empty() {
                    out.insert("missing".into(), json!(missing));
                }
                let values = values.into_iter().map(|(name, v)| (name, (v, vec![])));
                out.extend(deliver(values.collect(), true)?);
                Ok(Value::Object(out))
            }
            other => Ok(stopped(&other)
                .unwrap_or_else(|| json!({ "status": "not_found", "note": NOTE_NOT_FOUND }))),
        }
    }
}
