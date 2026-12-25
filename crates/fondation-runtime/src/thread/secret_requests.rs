//! `request_secret` with (`packages/contracts/src/secretRequest.ts`,
//! `orchestratorMcp.ts` 998-1086, `orchestrationV2.ts` 2002-2031).
//!
//! A secret saved in a password manager is never typed: [`crate::secrets`] looks there first and
//! asks the user to approve its use. The card below is for a value no manager has.
//!
//! The agent's call waits until the card is answered, declined, or times out (default 10 min).
//! A saved value never reaches the timeline, the event log, or the logs:
//! - `delivery: "secretRef"` (default): a one-use `secretRef` the agent passes to a tool that
//!   accepts one (Fondation: `preview_act` `type`), never the value;
//! - `delivery: "file"`: an owner-only file per value, deleted after 24 hours or when the daemon
//!   stops ([`crate::secrets::SecretFiles`]).

use std::collections::{BTreeMap, HashMap};
use std::path::PathBuf;
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant};

use fondation_protocol::{
    CommandEnvelope, OrchestrationCommand, SecretRequestField, TurnItem, TurnItemKind,
};
use parking_lot::Mutex;
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::sync::oneshot;

use crate::secrets::{
    self, Ask, Destination, FieldKind, Outcome, Site, TYPED_TTL, ThreadApprover, WantedField,
};
use crate::{CoreRuntime, now_ms};

/// `SECRET_REQUEST_UNSAVED_NOTE`.
pub const NOTE_DECLINED: &str = "The user declined. Don't ask for it in chat or another way; say what's blocked and go on without it.";
pub const NOTE_CANCELLED: &str = "The card closed with the run. Ask again with a new clientRequestId only if the secret is still needed.";
pub const NOTE_TIMED_OUT: &str = "No answer in time. Don't ask in chat; ask again with a new clientRequestId only if it is still needed.";

/// `SECRET_REQUEST_FAILURE_MESSAGES`.
pub fn failure_message(reason: &str) -> &'static str {
    match reason {
        "load_failed" => "Could not load the secret request.",
        "not_found" => "This secret request no longer exists.",
        "already_answered" => "This secret request was already answered.",
        "fields_mismatch" => {
            "This request asks for different values. Update the app and try again."
        }
        "agent_stopped" => "The agent that asked has stopped, so this secret can't be used.",
        "store_failed" => "Could not store the secret.",
        "reference_unreadable" => "Could not read the secret from the secret provider.",
        "record_failed" => "Saved the secret, but could not update the request.",
        "invalid_ref" => "That secretRef is not valid.",
        "read_failed" => "Could not read the secret.",
        "ref_unavailable" => {
            "That secretRef was already used or does not exist. Ask the user again with request_secret."
        }
        "ref_expired" => "That secretRef expired. Ask the user again with request_secret.",
        "wrong_site" => {
            "That secretRef is for another site, or this page is not HTTPS. It was not typed."
        }
        "consume_failed" => "Could not use that secretRef. Try again.",
        "not_a_file_request" => {
            "The user did not save this secret for shell use. Ask again with request_secret and delivery: \"file\"."
        }
        _ => "Could not store the secret.",
    }
}

#[derive(Debug)]
pub enum Answer {
    Secret(String),
    Values(BTreeMap<String, String>),
    Declined,
}

impl Answer {
    /// Redacted for logs and Debug output.
    pub fn describe(&self) -> &'static str {
        match self {
            Answer::Secret(_) => "save(secret)",
            Answer::Values(_) => "save(values)",
            Answer::Declined => "decline",
        }
    }
}

struct Waiter {
    thread_id: String,
    fields: Vec<String>,
    tx: oneshot::Sender<Answer>,
}

fn waiters() -> &'static Mutex<HashMap<String, Waiter>> {
    static W: OnceLock<Mutex<HashMap<String, Waiter>>> = OnceLock::new();
    W.get_or_init(|| Mutex::new(HashMap::new()))
}

/// Request ids already answered, so a second answer gets `already_answered`.
fn answered() -> &'static Mutex<HashMap<String, Instant>> {
    static A: OnceLock<Mutex<HashMap<String, Instant>>> = OnceLock::new();
    A.get_or_init(|| Mutex::new(HashMap::new()))
}

/// Where a `secretRef` may be typed.
#[derive(Debug, Clone)]
pub enum RefUse {
    /// The user typed the value for this use.
    Anywhere,
    /// From a password manager: a secure page of one of these sites only.
    Sites(Vec<Site>),
    /// From a password manager, for a page nobody named and an item without a site.
    SecurePage,
}

impl RefUse {
    /// The sites of a saved item, or any secure page when it has none.
    pub fn of_item(sites: Vec<Site>) -> Self {
        if sites.is_empty() {
            Self::SecurePage
        } else {
            Self::Sites(sites)
        }
    }
}

struct StoredRef {
    value: String,
    expires: Instant,
    to: RefUse,
}

fn refs() -> &'static Mutex<HashMap<String, StoredRef>> {
    static R: OnceLock<Mutex<HashMap<String, StoredRef>>> = OnceLock::new();
    R.get_or_init(|| Mutex::new(HashMap::new()))
}

const REF_TTL: Duration = Duration::from_secs(60 * 60);

/// For a value the user typed.
fn store_ref(value: String) -> String {
    store_ref_for(value, RefUse::Anywhere)
}

pub fn store_ref_for(value: String, to: RefUse) -> String {
    let r = format!("secretref_{}", uuid::Uuid::new_v4().simple());
    let mut refs = refs().lock();
    refs.retain(|_, stored| stored.expires >= Instant::now());
    refs.insert(
        r.clone(),
        StoredRef {
            value,
            expires: Instant::now() + REF_TTL,
            to,
        },
    );
    r
}

/// One use: the value is removed as it is read. `page` is the address of the page it is typed
/// into; a reference bound to another site stays unused. Errors carry a reason code.
pub fn consume_ref(r: &str, page: Option<&str>) -> Result<String, &'static str> {
    if !r.starts_with("secretref_") {
        return Err("invalid_ref");
    }
    let mut refs = refs().lock();
    let stored = refs.get(r).ok_or("ref_unavailable")?;
    let here = || page.and_then(Site::parse).filter(Site::secure);
    let allowed = match &stored.to {
        RefUse::Anywhere => true,
        RefUse::Sites(sites) => {
            here().is_some_and(|page| sites.iter().any(|site| page.same_as(site)))
        }
        RefUse::SecurePage => here().is_some(),
    };
    if !allowed {
        return Err("wrong_site");
    }
    let stored = refs.remove(r).ok_or("ref_unavailable")?;
    if stored.expires < Instant::now() {
        return Err("ref_expired");
    }
    Ok(stored.value)
}

/// Owner-only files by field name, for `ttl` or until the daemon stops.
pub(crate) fn write_files<'a>(
    delivery: &str,
    values: impl IntoIterator<Item = (&'a str, &'a str)>,
    ttl: Duration,
) -> Result<BTreeMap<String, PathBuf>, String> {
    secrets::files().write(delivery, values, ttl).map_err(|e| {
        tracing::warn!(error = %e, "secret_file_write_failed");
        failure_message("store_failed").to_string()
    })
}

fn valid_field_name(n: &str) -> bool {
    let mut c = n.chars();
    matches!(c.next(), Some(ch) if ch.is_ascii_alphabetic())
        && n.len() <= 32
        && c.all(|ch| ch.is_ascii_alphanumeric() || ch == '_')
}

/// `secretRequestPageUrl`: only an http(s) page with a host.
pub fn page_url(v: &str) -> Option<String> {
    let v = v.trim();
    let rest = v
        .strip_prefix("https://")
        .or_else(|| v.strip_prefix("http://"))?;
    let host = rest.split(['/', '?', '#']).next().unwrap_or("");
    (!host.is_empty()).then(|| v.to_string())
}

fn parse_fields(args: &Value) -> Result<Vec<SecretRequestField>, String> {
    let Some(arr) = args.get("fields") else {
        return Ok(vec![]);
    };
    let fields: Vec<SecretRequestField> =
        serde_json::from_value(arr.clone()).map_err(|e| format!("Invalid fields: {e}"))?;
    if fields.is_empty() || fields.len() > 8 {
        return Err("fields must have 1 to 8 entries.".into());
    }
    let mut seen = std::collections::HashSet::new();
    for f in &fields {
        if !valid_field_name(&f.name) {
            return Err(format!("Invalid field name: {}", f.name));
        }
        if f.label.trim().is_empty() {
            return Err("Each field needs a label.".into());
        }
        if !seen.insert(f.name.clone()) {
            return Err("Field names must be unique.".into());
        }
    }
    Ok(fields)
}

fn deliver(request_id: &str, delivery: &str, answer: Answer) -> Result<Value, String> {
    match (delivery, answer) {
        (_, Answer::Declined) => Ok(json!({ "status": "declined", "note": NOTE_DECLINED })),
        ("file", Answer::Secret(v)) => {
            let files = write_files(request_id, [("secret", v.as_str())], TYPED_TTL)?;
            Ok(json!({ "status": "saved", "file": files["secret"] }))
        }
        ("file", Answer::Values(vals)) => {
            let vals = vals.iter().map(|(k, v)| (k.as_str(), v.as_str()));
            let files = write_files(request_id, vals, TYPED_TTL)?;
            Ok(json!({ "status": "saved", "files": files }))
        }
        (_, Answer::Secret(v)) => Ok(json!({ "status": "saved", "secretRef": store_ref(v) })),
        // Fondation: a multi-value card with secretRef delivery returns one ref per field.
        (_, Answer::Values(vals)) => {
            let mut out = serde_json::Map::new();
            for (k, v) in vals {
                out.insert(k, json!(store_ref(v)));
            }
            Ok(json!({ "status": "saved", "secretRefs": out }))
        }
    }
}

fn active_thread(rt: &CoreRuntime, args: &Value) -> Result<String, String> {
    args.get("thread_id")
        .or_else(|| args.get("threadId"))
        .and_then(Value::as_str)
        .map(String::from)
        .or_else(|| {
            rt.store
                .get_shell_snapshot(rt.descriptor())
                .ok()
                .and_then(|s| s.active_threads.first().map(|t| t.id.clone()))
        })
        .ok_or_else(|| "missing thread_id".to_string())
}

fn set_status(rt: &Arc<CoreRuntime>, item: &TurnItem, status: &str, delivered_via: &str) {
    let tid = item.thread_id.clone();
    let req_id = match &item.kind {
        TurnItemKind::SecretRequest { request_id, .. } => request_id.clone(),
        _ => return,
    };
    // Moves the thread out of AwaitingInput and marks the card answered.
    let _ = rt.dispatch(CommandEnvelope {
        idempotency_key: format!("secret_{req_id}"),
        command: OrchestrationCommand::RespondSecret {
            thread_id: tid,
            request_id: req_id.clone(),
            delivered_via: delivered_via.into(),
        },
    });
    let mut done = item.clone();
    if let TurnItemKind::SecretRequest {
        answered,
        status: st,
        ..
    } = &mut done.kind
    {
        *answered = true;
        *st = status.into();
    }
    done.updated_at_ms = now_ms();
    let _ = rt.dispatch(CommandEnvelope {
        idempotency_key: format!("secret_status_{req_id}"),
        command: OrchestrationCommand::ProviderItemUpserted { item: done },
    });
}

/// What a request asks for, whoever makes it.
pub(crate) struct Wanted {
    pub label: String,
    pub reason: String,
    pub url: Option<String>,
    /// Title or id of the saved item, when the requester knows it.
    pub item: Option<String>,
    pub fields: Vec<SecretRequestField>,
    pub timeout: Duration,
}

impl Wanted {
    pub fn parse(args: &Value) -> Result<Self, String> {
        let text = |key: &str| {
            args.get(key)
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(String::from)
        };
        Ok(Self {
            label: text("label").unwrap_or_else(|| "Secret".into()),
            reason: text("reason").unwrap_or_default(),
            url: match args.get("url").and_then(Value::as_str) {
                Some(u) => Some(page_url(u).ok_or("url must be an http(s) URL")?),
                None => None,
            },
            item: text("item"),
            fields: parse_fields(args)?,
            timeout: Duration::from_millis(
                args.get("timeoutMs")
                    .and_then(Value::as_u64)
                    .unwrap_or(600_000)
                    .clamp(1_000, 3_600_000),
            ),
        })
    }

    pub fn site(&self) -> Option<Site> {
        self.url.as_deref().and_then(Site::parse)
    }

    /// The fields, or the one value the label names.
    pub fn wanted_fields(&self) -> Vec<WantedField> {
        if self.fields.is_empty() {
            return vec![WantedField {
                name: secrets::SINGLE.into(),
                label: self.label.clone(),
                kind: FieldKind::of(&self.label),
                secret: true,
            }];
        }
        self.fields
            .iter()
            .map(|f| WantedField::new(&f.name, &f.label, f.secret.unwrap_or(true)))
            .collect()
    }
}

/// What the password managers gave for a request.
enum Saved {
    /// Nothing to type: the final answer.
    Settled(Value),
    /// Values delivered so far (may be none) and the names still to type.
    ToType(serde_json::Map<String, Value>),
}

/// Looks for the request in the password managers until `end`, with an approval of the user.
async fn from_managers(
    rt: &Arc<CoreRuntime>,
    thread_id: &str,
    wanted: &Wanted,
    delivery: &str,
    end: Instant,
) -> Result<Saved, String> {
    let as_file = delivery == "file";
    let site = wanted.site();
    let fields = wanted.wanted_fields();
    let approver = ThreadApprover {
        standalone: false,
        rt: Arc::clone(rt),
        thread_id: thread_id.to_string(),
    };
    let ask_for = |names: Vec<String>, fields: Vec<WantedField>| Ask {
        reason: wanted.reason.clone(),
        item: wanted.item.clone(),
        ..secrets::thread_ask(
            rt,
            thread_id,
            names,
            site.clone(),
            fields,
            match (&site, as_file) {
                (_, true) => Destination::Process,
                (Some(s), false) => Destination::Page(s.clone()),
                (None, false) => Destination::AnyPage,
            },
            end.saturating_duration_since(Instant::now()),
        )
    };
    let whole = rt
        .secrets
        .resolve(
            &ask_for(vec![wanted.label.clone()], fields.clone()),
            &approver,
        )
        .await;
    let mut settled = vec![whole];
    // Several values nobody saved together may each be saved under their own name.
    if settled[0] == Outcome::NotFound
        && site.is_none()
        && wanted.item.is_none()
        && fields.len() > 1
    {
        settled.clear();
        for f in fields.iter().filter(|f| f.secret) {
            let names = vec![f.name.clone(), f.label.clone()];
            let one = rt
                .secrets
                .resolve(&ask_for(names, vec![f.clone()]), &approver)
                .await;
            let stop = secrets::stopped(&one).is_some();
            settled.push(one);
            if stop {
                break;
            }
        }
    }
    let mut values = BTreeMap::new();
    let mut from = Vec::new();
    let mut stop = None;
    for outcome in settled {
        if let Some(answer) = secrets::stopped(&outcome) {
            stop = Some(answer);
        } else if let Outcome::Approved {
            source,
            item,
            sites,
            values: v,
        } = outcome
            && !v.is_empty()
        {
            from.push((source, item));
            let sites = site.clone().map_or(sites, |s| vec![s]);
            values.extend(v.into_iter().map(|(name, v)| (name, (v, sites.clone()))));
        }
    }
    let mut out = serde_json::Map::new();
    if let Some(answer) = stop.take_if(|_| values.is_empty()) {
        return Ok(Saved::Settled(answer));
    }
    if values.is_empty() {
        return Ok(Saved::ToType(out));
    }
    let missing: Vec<&str> = fields
        .iter()
        .map(|f| f.name.as_str())
        .filter(|n| !values.contains_key(*n))
        .collect();
    out.insert("status".into(), json!("approved"));
    if let [(source, item)] = &from[..] {
        out.insert("source".into(), json!(source));
        out.insert("item".into(), json!(item));
    }
    if !missing.is_empty() {
        out.insert("missing".into(), json!(missing));
    }
    let nothing_left = missing.is_empty();
    out.extend(secrets::deliver(values, as_file)?);
    if let Some(answer) = stop {
        return Ok(Saved::Settled(merge(out, answer)));
    }
    Ok(if nothing_left {
        Saved::Settled(Value::Object(out))
    } else {
        Saved::ToType(out)
    })
}

/// Adds what the user typed for the missing fields to what the managers gave.
fn merge(mut saved: serde_json::Map<String, Value>, typed: Value) -> Value {
    if saved.is_empty() {
        return typed;
    }
    if typed["status"] != "saved" {
        // The approved values stay usable; `missing` still names the others.
        saved.insert("missing_status".into(), typed["status"].clone());
        saved.insert("missing_note".into(), typed["note"].clone());
        return Value::Object(saved);
    }
    saved.remove("missing");
    for key in ["files", "secretRefs"] {
        if let (Some(Value::Object(have)), Some(more)) =
            (saved.get_mut(key), typed[key].as_object())
        {
            have.extend(more.clone());
        }
    }
    Value::Object(saved)
}

/// An entry card on screen. It closes when the caller is gone: nobody would use the answer.
struct OpenEntry<'a> {
    rt: &'a Arc<CoreRuntime>,
    item: &'a TurnItem,
    request_id: &'a str,
    waits: bool,
}

impl Drop for OpenEntry<'_> {
    fn drop(&mut self) {
        waiters().lock().remove(self.request_id);
        answered()
            .lock()
            .insert(self.request_id.to_string(), Instant::now());
        if self.waits {
            set_status(self.rt, self.item, "cancelled", "declined");
        }
    }
}

/// The `request_secret` MCP tool. Waits for the answer.
pub async fn request_secret(rt: &Arc<CoreRuntime>, args: &Value) -> Result<Value, String> {
    let delivery = args
        .get("delivery")
        .and_then(Value::as_str)
        .unwrap_or("secretRef");
    let delivery = match delivery {
        // An environment variable is read from the file by the command that needs it.
        "file" | "env" => "file",
        "secretRef" | "" => "secretRef",
        other => return Err(format!("delivery must be secretRef or file, not {other}")),
    };
    // Pasted in this thread: no card.
    if let Some(v) = args.get("value").and_then(Value::as_str) {
        if v.is_empty() {
            return Err("value must be a non-empty string".into());
        }
        let rid = format!("sec_{}", uuid::Uuid::now_v7().simple());
        return deliver(&rid, delivery, Answer::Secret(v.to_string()));
    }
    let wanted = Wanted::parse(args)?;
    let tid = active_thread(rt, args)?;
    let req_id = match args.get("clientRequestId").and_then(Value::as_str) {
        Some(c) => format!("sec_{}", blake_like(&format!("{tid}:{c}"))),
        None => format!("sec_{}", uuid::Uuid::now_v7().simple()),
    };
    if answered().lock().contains_key(&req_id) {
        return Err(failure_message("already_answered").into());
    }
    let end = Instant::now() + wanted.timeout;
    let saved = match from_managers(rt, &tid, &wanted, delivery, end).await? {
        Saved::Settled(answer) => return Ok(answer),
        Saved::ToType(saved) => saved,
    };
    let Wanted {
        label,
        reason,
        url,
        mut fields,
        ..
    } = wanted;
    let timed_out = || json!({ "status": "timed_out", "note": NOTE_TIMED_OUT });
    if end <= Instant::now() {
        return Ok(merge(saved, timed_out()));
    }
    if let Some(missing) = saved.get("missing").and_then(Value::as_array) {
        fields.retain(|f| missing.iter().any(|m| m == f.name.as_str()));
    }
    let (run_id, ord) = secrets::card_place(rt, &tid);
    let item = TurnItem {
        id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
        thread_id: tid.clone(),
        run_id: run_id.clone(),
        ordinal: ord,
        created_at_ms: now_ms(),
        updated_at_ms: now_ms(),
        kind: TurnItemKind::SecretRequest {
            request_id: req_id.clone(),
            label,
            delivery: delivery.into(),
            answered: false,
            reason,
            url,
            placeholder: args
                .get("placeholder")
                .and_then(Value::as_str)
                .map(String::from),
            fields: fields.clone(),
            status: "pending".into(),
        },
    };
    let (tx, rx) = oneshot::channel();
    waiters().lock().insert(
        req_id.clone(),
        Waiter {
            thread_id: tid.clone(),
            fields: fields.iter().map(|f| f.name.clone()).collect(),
            tx,
        },
    );
    if let Err(e) = rt.dispatch(CommandEnvelope {
        idempotency_key: format!("secreq_{req_id}"),
        command: OrchestrationCommand::ProviderRequestOpened {
            thread_id: tid,
            run_id,
            item: item.clone(),
        },
    }) {
        waiters().lock().remove(&req_id);
        return Err(e);
    }
    tracing::info!(request_id = %req_id, "secret_request_opened");
    let mut open = OpenEntry {
        rt,
        item: &item,
        request_id: &req_id,
        waits: true,
    };
    let outcome = tokio::time::timeout_at(end.into(), rx).await;
    open.waits = false;
    drop(open);
    match outcome {
        Ok(Ok(answer)) => {
            tracing::info!(request_id = %req_id, answer = answer.describe(), "secret_request_answered");
            let (status, via) = match &answer {
                Answer::Declined => ("declined", "declined"),
                _ => (
                    "saved",
                    if delivery == "file" {
                        "file"
                    } else {
                        "secretRef"
                    },
                ),
            };
            let res = deliver(&req_id, delivery, answer);
            set_status(
                rt,
                &item,
                if res.is_ok() { status } else { "cancelled" },
                via,
            );
            res.map(|typed| merge(saved, typed))
        }
        Ok(Err(_)) => {
            set_status(rt, &item, "cancelled", "declined");
            Ok(merge(
                saved,
                json!({ "status": "cancelled", "note": NOTE_CANCELLED }),
            ))
        }
        Err(_) => {
            set_status(rt, &item, "cancelled", "declined");
            Ok(merge(saved, timed_out()))
        }
    }
}

fn blake_like(s: &str) -> String {
    use sha2::{Digest, Sha256};
    let h = Sha256::digest(s.as_bytes());
    h.iter().take(12).map(|b| format!("{b:02x}")).collect()
}

/// Body of `POST /api/threads/{thread_id}/requests/{request_id}/secret`. Accepts the
/// `SecretRequestAnswerInput.answer` shape and Fondation's earlier `{ value, declined }`.
#[derive(Deserialize, Default)]
pub struct SecretAnswerBody {
    #[serde(default)]
    pub answer: Option<Value>,
    #[serde(default)]
    pub value: Option<String>,
    #[serde(default)]
    pub declined: bool,
}

impl std::fmt::Debug for SecretAnswerBody {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("SecretAnswerBody { <redacted> }")
    }
}

pub fn parse_answer(body: SecretAnswerBody) -> Result<Answer, &'static str> {
    if let Some(a) = body.answer {
        return match a.get("type").and_then(Value::as_str) {
            Some("decline") => Ok(Answer::Declined),
            Some("save") => {
                if let Some(s) = a.get("secret").and_then(Value::as_str) {
                    if s.trim().is_empty() {
                        return Err("store_failed");
                    }
                    Ok(Answer::Secret(s.to_string()))
                } else if let Some(obj) = a.get("values").and_then(Value::as_object) {
                    let mut out = BTreeMap::new();
                    for (k, v) in obj {
                        let s = v.as_str().ok_or("fields_mismatch")?;
                        if s.trim().is_empty() {
                            return Err("fields_mismatch");
                        }
                        out.insert(k.clone(), s.to_string());
                    }
                    Ok(Answer::Values(out))
                } else {
                    Err("store_failed")
                }
            }
            // Only servers advertising `secretRequestReferences` accept a reference answer.
            Some("reference") => Err("reference_unreadable"),
            _ => Err("store_failed"),
        };
    }
    if body.declined {
        return Ok(Answer::Declined);
    }
    match body.value {
        Some(v) if !v.trim().is_empty() => Ok(Answer::Secret(v)),
        _ => Err("store_failed"),
    }
}

pub enum Delivered {
    /// Answered an MCP `request_secret` call that is waiting.
    Waiter,
    /// No waiter: a provider-originated request (legacy memory vault path).
    NoWaiter(Answer),
}

/// Hands the answer to the waiting `request_secret` call. Errors carry reason codes.
pub fn answer(
    thread_id: &str,
    request_id: &str,
    answer: Answer,
) -> Result<Delivered, &'static str> {
    let mut w = waiters().lock();
    let Some(waiter) = w.get(request_id) else {
        if answered().lock().contains_key(request_id) {
            return Err("already_answered");
        }
        return Ok(Delivered::NoWaiter(answer));
    };
    if waiter.thread_id != thread_id {
        return Err("not_found");
    }
    let ok = match &answer {
        Answer::Declined => true,
        Answer::Secret(_) => waiter.fields.is_empty(),
        Answer::Values(v) => {
            !waiter.fields.is_empty()
                && v.len() == waiter.fields.len()
                && waiter.fields.iter().all(|f| v.contains_key(f))
        }
    };
    if !ok {
        return Err("fields_mismatch");
    }
    let waiter = w.remove(request_id).ok_or("not_found")?;
    answered()
        .lock()
        .insert(request_id.to_string(), Instant::now());
    waiter.tx.send(answer).map_err(|_| "agent_stopped")?;
    Ok(Delivered::Waiter)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn refs_are_one_use() {
        let r = store_ref("hunter2".into());
        assert_eq!(consume_ref(&r, None).unwrap(), "hunter2");
        assert_eq!(consume_ref(&r, None).unwrap_err(), "ref_unavailable");
        assert_eq!(consume_ref("nope", None).unwrap_err(), "invalid_ref");
    }

    /// A reference nobody used does not stay in memory after its time.
    #[test]
    fn a_reference_past_its_time_is_dropped() {
        let old = "secretref_past_its_time".to_string();
        refs().lock().insert(
            old.clone(),
            StoredRef {
                value: "fake-old".into(),
                expires: Instant::now(),
                to: RefUse::Anywhere,
            },
        );
        std::thread::sleep(Duration::from_millis(5));
        store_ref("fake-new".into());
        assert!(!refs().lock().contains_key(&old));
    }

    #[test]
    fn answers_parse_current_shapes_and_legacy() {
        let a = parse_answer(SecretAnswerBody {
            answer: Some(
                json!({ "type": "save", "values": { "email": "a@b.c", "password": "x" } }),
            ),
            ..Default::default()
        })
        .unwrap();
        assert!(matches!(a, Answer::Values(ref v) if v.len() == 2));
        assert!(matches!(
            parse_answer(SecretAnswerBody {
                answer: Some(json!({ "type": "decline" })),
                ..Default::default()
            })
            .unwrap(),
            Answer::Declined
        ));
        assert_eq!(
            parse_answer(SecretAnswerBody {
                answer: Some(json!({ "type": "reference", "reference": {} })),
                ..Default::default()
            })
            .unwrap_err(),
            "reference_unreadable"
        );
        assert!(matches!(
            parse_answer(SecretAnswerBody {
                value: Some("v".into()),
                ..Default::default()
            })
            .unwrap(),
            Answer::Secret(_)
        ));
        let dbg = format!(
            "{:?}",
            SecretAnswerBody {
                value: Some("topsecret".into()),
                ..Default::default()
            }
        );
        assert!(!dbg.contains("topsecret"));
    }

    #[test]
    fn fields_validation_and_mismatch() {
        assert!(parse_fields(&json!({ "fields": [{ "name": "1bad", "label": "x" }] })).is_err());
        assert!(
            parse_fields(
                &json!({ "fields": [{ "name": "a", "label": "x" }, { "name": "a", "label": "y" }] })
            )
            .is_err()
        );
        let (tx, mut rx) = oneshot::channel();
        waiters().lock().insert(
            "sec_t1".into(),
            Waiter {
                thread_id: "th".into(),
                fields: vec!["email".into(), "password".into()],
                tx,
            },
        );
        assert_eq!(
            answer("th", "sec_t1", Answer::Secret("x".into())).err(),
            Some("fields_mismatch")
        );
        let mut one = BTreeMap::new();
        one.insert("email".to_string(), "a".to_string());
        assert_eq!(
            answer("th", "sec_t1", Answer::Values(one)).err(),
            Some("fields_mismatch")
        );
        let mut both = BTreeMap::new();
        both.insert("email".to_string(), "a".to_string());
        both.insert("password".to_string(), "b".to_string());
        assert!(matches!(
            answer("th", "sec_t1", Answer::Values(both)),
            Ok(Delivered::Waiter)
        ));
        assert!(matches!(rx.try_recv(), Ok(Answer::Values(_))));
        assert_eq!(
            answer("th", "sec_t1", Answer::Declined).err(),
            Some("already_answered")
        );
    }

    #[test]
    fn file_delivery_is_owner_only() {
        let mut vals = BTreeMap::new();
        vals.insert("token".to_string(), "abc".to_string());
        let rid = format!("sec_filetest_{}", uuid::Uuid::now_v7().simple());
        let r = deliver(&rid, "file", Answer::Values(vals)).unwrap();
        let p = r["files"]["token"].as_str().unwrap().to_string();
        assert_eq!(std::fs::read_to_string(&p).unwrap(), "abc");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                std::fs::metadata(&p).unwrap().permissions().mode() & 0o777,
                0o600
            );
        }
        let _ = std::fs::remove_dir_all(PathBuf::from(&p).parent().unwrap());
        assert_eq!(page_url("javascript:alert(1)"), None);
        assert!(page_url("https://accounts.example.com/login").is_some());
    }
}
