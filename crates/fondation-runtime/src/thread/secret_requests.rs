//! `request_secret` with (`packages/contracts/src/secretRequest.ts`,
//! `orchestratorMcp.ts` 998-1086, `orchestrationV2.ts` 2002-2031).
//!
//! The agent's call waits until the card is answered, declined, or times out (default 10 min).
//! A saved value never reaches the timeline, the event log, or the logs:
//! - `delivery: "secretRef"` (default): a one-use `secretRef` the agent passes to a tool that
//!   accepts one (Fondation: `preview_act` `type`), never the value;
//! - `delivery: "file"`: an owner-only file per value, deleted after 24 hours.

use std::collections::{BTreeMap, HashMap};
use std::path::PathBuf;
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant};

use fondation_protocol::{
    CommandEnvelope, OrchestrationCommand, RunState, SecretRequestField, TurnItem, TurnItemKind,
};
use parking_lot::Mutex;
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::sync::oneshot;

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

struct StoredRef {
    value: String,
    expires: Instant,
}

fn refs() -> &'static Mutex<HashMap<String, StoredRef>> {
    static R: OnceLock<Mutex<HashMap<String, StoredRef>>> = OnceLock::new();
    R.get_or_init(|| Mutex::new(HashMap::new()))
}

const REF_TTL: Duration = Duration::from_secs(60 * 60);
const FILE_TTL: Duration = Duration::from_secs(24 * 60 * 60);

pub fn store_ref(value: String) -> String {
    let r = format!("secretref_{}", uuid::Uuid::new_v4().simple());
    refs().lock().insert(
        r.clone(),
        StoredRef {
            value,
            expires: Instant::now() + REF_TTL,
        },
    );
    r
}

/// One use: the value is removed as it is read. Errors carry a reason code.
pub fn consume_ref(r: &str) -> Result<String, &'static str> {
    if !r.starts_with("secretref_") {
        return Err("invalid_ref");
    }
    let stored = refs().lock().remove(r).ok_or("ref_unavailable")?;
    if stored.expires < Instant::now() {
        return Err("ref_expired");
    }
    Ok(stored.value)
}

fn secrets_dir() -> PathBuf {
    std::env::temp_dir().join("fondation-secrets")
}

#[cfg(windows)]
fn write_private(dir: &std::path::Path, name: &str, value: &str) -> Result<PathBuf, String> {
    std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
    let _ = fondation_platform::secret_file::restrict(dir);
    let path = dir.join(name);
    fondation_platform::secret_file::write_private(&path, value.as_bytes())
        .map_err(|e| e.to_string())?;
    Ok(path)
}

#[cfg(unix)]
fn write_private(dir: &std::path::Path, name: &str, value: &str) -> Result<PathBuf, String> {
    use std::io::Write;
    std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700));
    }
    let path = dir.join(name);
    let mut opts = std::fs::OpenOptions::new();
    opts.write(true).create(true).truncate(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let mut f = opts.open(&path).map_err(|e| e.to_string())?;
    f.write_all(value.as_bytes()).map_err(|e| e.to_string())?;
    Ok(path)
}

fn schedule_delete(dir: PathBuf) {
    if let Ok(h) = tokio::runtime::Handle::try_current() {
        h.spawn(async move {
            tokio::time::sleep(FILE_TTL).await;
            let _ = std::fs::remove_dir_all(dir);
        });
    }
}

fn valid_field_name(n: &str) -> bool {
    let mut c = n.chars();
    matches!(c.next(), Some(ch) if ch.is_ascii_alphabetic())
        && n.len() <= 32
        && c.all(|ch| ch.is_ascii_alphanumeric() || ch == '_')
        // It names the file of the value: not `NUL` on Windows.
        && fondation_platform::drive_path::is_plain_name(n)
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
            let dir = secrets_dir().join(request_id);
            let p = write_private(&dir, "secret", &v)
                .map_err(|_| failure_message("store_failed").to_string())?;
            schedule_delete(dir);
            Ok(json!({ "status": "saved", "file": p.display().to_string() }))
        }
        ("file", Answer::Values(vals)) => {
            let dir = secrets_dir().join(request_id);
            let mut files = serde_json::Map::new();
            for (k, v) in vals {
                let p = write_private(&dir, &k, &v)
                    .map_err(|_| failure_message("store_failed").to_string())?;
                files.insert(k, json!(p.display().to_string()));
            }
            schedule_delete(dir);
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

/// The `request_secret` MCP tool. Waits for the answer.
pub async fn request_secret(rt: &Arc<CoreRuntime>, args: &Value) -> Result<Value, String> {
    let delivery = args
        .get("delivery")
        .and_then(Value::as_str)
        .unwrap_or("secretRef");
    let delivery = match delivery {
        "file" => "file",
        "secretRef" | "env" | "" => "secretRef",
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
    let label = args
        .get("label")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("Secret")
        .to_string();
    let reason = args
        .get("reason")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim()
        .to_string();
    let url = match args.get("url").and_then(Value::as_str) {
        Some(u) => Some(page_url(u).ok_or("url must be an http(s) URL")?),
        None => None,
    };
    let fields = parse_fields(args)?;
    let timeout_ms = args
        .get("timeoutMs")
        .and_then(Value::as_u64)
        .unwrap_or(600_000)
        .clamp(1_000, 3_600_000);
    let tid = active_thread(rt, args)?;
    let req_id = match args.get("clientRequestId").and_then(Value::as_str) {
        Some(c) => format!("sec_{}", blake_like(&format!("{tid}:{c}"))),
        None => format!("sec_{}", uuid::Uuid::now_v7().simple()),
    };
    if answered().lock().contains_key(&req_id) {
        return Err(failure_message("already_answered").into());
    }
    let st = rt.store.load_orchestrator_state().unwrap_or_default();
    let ord = *st.next_ordinal.get(&tid).unwrap_or(&2);
    // Inside a live turn (also one already waiting on another card) the card belongs to that run.
    // Outside any turn it is a standalone card (B11): shown and counted, the run state untouched,
    // so the thread can still take messages and a checkpoint never wipes it.
    let run_id = match st.threads.get(&tid).map(|t| &t.run_state) {
        Some(RunState::Running { run_id, .. })
        | Some(RunState::Starting { run_id, .. })
        | Some(RunState::AwaitingInput { run_id, .. }) => run_id.clone(),
        _ => fondation_orchestrator::STANDALONE_REQUEST_RUN_ID.to_string(),
    };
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
    let outcome = tokio::time::timeout(Duration::from_millis(timeout_ms), rx).await;
    waiters().lock().remove(&req_id);
    answered().lock().insert(req_id.clone(), Instant::now());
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
            res
        }
        Ok(Err(_)) => {
            set_status(rt, &item, "cancelled", "declined");
            Ok(json!({ "status": "cancelled", "note": NOTE_CANCELLED }))
        }
        Err(_) => {
            set_status(rt, &item, "cancelled", "declined");
            Ok(json!({ "status": "timed_out", "note": NOTE_TIMED_OUT }))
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
        assert_eq!(consume_ref(&r).unwrap(), "hunter2");
        assert_eq!(consume_ref(&r).unwrap_err(), "ref_unavailable");
        assert_eq!(consume_ref("nope").unwrap_err(), "invalid_ref");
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
        assert!(valid_field_name("user_1") && !valid_field_name("../x"));
        assert_eq!(valid_field_name("NUL"), cfg!(unix));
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
        #[cfg(windows)]
        assert!(fondation_platform::secret_file::is_private(std::path::Path::new(&p)).unwrap());
        let _ = std::fs::remove_dir_all(secrets_dir().join(&rid));
        assert_eq!(page_url("javascript:alert(1)"), None);
        assert!(page_url("https://accounts.example.com/login").is_some());
    }
}
