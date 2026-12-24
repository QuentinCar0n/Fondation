//! Attachment and feedback MCP tools (`attachment` and `feedback` toolkits).
//! Dispatched from `mcp_bridge.rs`; `handles` lists exactly the tools `call_tool` runs.
//!
//! - `fondation_attachment_prepare_upload`: stores inline base64 or a local file in the BLAKE3 asset
//!   store (`rt.assets`), or describes the `POST /api/assets` route the daemon serves.
//! - `fondation_attachment_discard`: deletes a stored blob, only when nothing in the database names it.
//! - `fondation_thread_send_attachments`: sends a turn carrying stored assets (`SendTurn.attachments`,
//!   the same `AssetRef` list the apps send).
//! - `fondation_feedback`: opens a user input card on a thread (`ProviderRequestOpened` with a
//!   `UserInputRequest` item, like the questions agents ask) and waits for the answer.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

use fondation_protocol::{
    AssetRef, CommandEnvelope, OrchestrationCommand, RunState, TurnItem, TurnItemKind,
    UserInputQuestion,
};
use serde_json::{Value, json};

use crate::{FondationRuntime, now_ms};

/// Largest file `fondation_attachment_prepare_upload` stores directly (inline base64 or `path`).
const MAX_DIRECT_BYTES: u64 = 100 * 1024 * 1024;
/// Axum's default request body limit, which `POST /api/assets` keeps (no `DefaultBodyLimit`).
const HTTP_UPLOAD_MAX_BYTES: u64 = 2 * 1024 * 1024;
/// How often `fondation_feedback` looks at its card while it waits.
const FEEDBACK_POLL: Duration = Duration::from_millis(250);

pub fn handles(tool: &str) -> bool {
    matches!(
        tool,
        "fondation_attachment_prepare_upload"
            | "fondation_attachment_discard"
            | "fondation_thread_send_attachments"
            | "fondation_feedback"
    )
}

pub async fn call_tool(
    rt: &Arc<FondationRuntime>,
    tool: &str,
    args: &Value,
) -> Result<Value, String> {
    match tool {
        "fondation_attachment_prepare_upload" => prepare_upload(rt, args).await,
        "fondation_attachment_discard" => discard(rt, args).await,
        "fondation_thread_send_attachments" => send_attachments(rt, args),
        "fondation_feedback" => feedback(rt, args).await,
        _ => Err(format!("not_implemented: {tool}")),
    }
}

// ── Helpers ──

fn str_arg<'a>(args: &'a Value, keys: &[&str]) -> Option<&'a str> {
    keys.iter()
        .find_map(|k| args.get(*k).and_then(Value::as_str))
        .map(str::trim)
        .filter(|s| !s.is_empty())
}

fn asset_url(hash: &str) -> String {
    format!("/api/assets/{hash}")
}

/// MIME type from the file extension; `application/octet-stream` when unknown.
fn guess_mime(filename: &str) -> &'static str {
    let ext = Path::new(filename)
        .extension()
        .and_then(|e| e.to_str())
        .map(str::to_ascii_lowercase)
        .unwrap_or_default();
    match ext.as_str() {
        "png" => "image/png",
        "jpg" | "jpeg" => "image/jpeg",
        "gif" => "image/gif",
        "webp" => "image/webp",
        "heic" => "image/heic",
        "svg" => "image/svg+xml",
        "pdf" => "application/pdf",
        "json" => "application/json",
        "zip" => "application/zip",
        "txt" | "log" => "text/plain",
        "md" => "text/markdown",
        "csv" => "text/csv",
        "html" | "htm" => "text/html",
        "mp4" => "video/mp4",
        "mov" => "video/quicktime",
        "mp3" => "audio/mpeg",
        "m4a" => "audio/mp4",
        "wav" => "audio/wav",
        _ => "application/octet-stream",
    }
}

/// Query string value, percent encoded (RFC 3986 unreserved characters kept).
fn percent_encode(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for b in s.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

/// A BLAKE3 hash given by the agent, lowercased the way `AssetStore::put_bytes` names blobs.
fn parse_hash(raw: &str) -> Result<String, String> {
    let h = raw.trim().to_ascii_lowercase();
    if !fondation_auth::is_blake3_hex(&h) {
        return Err(format!("invalid_hash: {raw} is not a BLAKE3 hex digest"));
    }
    Ok(h)
}

/// Size of a stored blob, or an error when the store does not hold it.
fn stored_size(rt: &FondationRuntime, hash: &str) -> Result<u64, String> {
    let path = rt.assets.blob_path(hash);
    match std::fs::metadata(&path) {
        Ok(m) if m.is_file() => Ok(m.len()),
        _ => Err(format!("asset_not_found: {hash}")),
    }
}

/// The thread named in `args`, else the most recent active thread (as `request_secret` does).
fn thread_arg(rt: &FondationRuntime, args: &Value) -> Result<String, String> {
    str_arg(args, &["thread_id", "threadId"])
        .map(String::from)
        .or_else(|| {
            rt.store
                .get_shell_snapshot(rt.descriptor())
                .ok()
                .and_then(|s| s.active_threads.first().map(|t| t.id.clone()))
        })
        .ok_or_else(|| "missing thread_id".to_string())
}

// ── fondation_attachment_prepare_upload ──

async fn prepare_upload(rt: &Arc<FondationRuntime>, args: &Value) -> Result<Value, String> {
    let inline = str_arg(args, &["data_base64", "base64", "dataBase64"]);
    let path = str_arg(args, &["path", "file_path", "filePath"]);
    let given_name = str_arg(args, &["filename", "name"]).map(String::from);
    let given_mime = str_arg(args, &["mime", "mime_type", "mimeType"]).map(String::from);

    let (bytes, default_name) = match (inline, path) {
        (Some(_), Some(_)) => return Err("give either data_base64 or path, not both".into()),
        (Some(b64), None) => {
            use base64::Engine;
            let bytes = base64::engine::general_purpose::STANDARD
                .decode(b64.as_bytes())
                .map_err(|e| format!("invalid base64: {e}"))?;
            if bytes.len() as u64 > MAX_DIRECT_BYTES {
                return Err(format!("file too large: over {MAX_DIRECT_BYTES} bytes"));
            }
            (bytes, "attachment.bin".to_string())
        }
        (None, Some(p)) => {
            let p = PathBuf::from(p);
            if !p.is_absolute() {
                return Err("path must be absolute".into());
            }
            let name = p
                .file_name()
                .and_then(|n| n.to_str())
                .unwrap_or("attachment.bin")
                .to_string();
            let bytes = tokio::task::spawn_blocking(move || -> Result<Vec<u8>, String> {
                let meta = std::fs::metadata(&p).map_err(|e| format!("cannot read path: {e}"))?;
                if !meta.is_file() {
                    return Err("path is not a regular file".into());
                }
                if meta.len() > MAX_DIRECT_BYTES {
                    return Err(format!("file too large: over {MAX_DIRECT_BYTES} bytes"));
                }
                std::fs::read(&p).map_err(|e| format!("cannot read path: {e}"))
            })
            .await
            .map_err(|e| e.to_string())??;
            (bytes, name)
        }
        (None, None) => {
            // Nothing to store here: describe the route the daemon serves for uploads.
            let filename = given_name.unwrap_or_else(|| "attachment.bin".into());
            let mime = given_mime.unwrap_or_else(|| guess_mime(&filename).to_string());
            return Ok(json!({
                "stored": false,
                "upload": {
                    "method": "POST",
                    "path": format!(
                        "/api/assets?filename={}&mime={}",
                        percent_encode(&filename),
                        percent_encode(&mime)
                    ),
                    "body": "raw file bytes",
                    "max_bytes": HTTP_UPLOAD_MAX_BYTES,
                    "returns": "AssetRef JSON: hash_blake3, filename, mime, size_bytes",
                },
                "download_path": "/api/assets/{hash_blake3}",
                "note": "Larger files: call this tool again with an absolute `path` or `data_base64` to store them directly.",
            }));
        }
    };
    let filename = given_name.unwrap_or(default_name);
    let mime = given_mime.unwrap_or_else(|| guess_mime(&filename).to_string());
    let asset = rt
        .assets
        .put_bytes(&filename, &mime, &bytes)
        .map_err(|e| format!("store_failed: {e}"))?;
    let url = asset_url(&asset.hash_blake3);
    Ok(json!({ "stored": true, "asset": asset, "url": url }))
}

// ── fondation_attachment_discard ──

/// Tables (and columns) of the daemon database whose rows contain `hash`. Every column of every
/// ordinary table is searched byte for byte: rows are MessagePack or JSON, both keep strings
/// verbatim, so a turn item, queued turn, pending effect, event or draft naming the asset is
/// found. A false match (the hash typed in a message) only keeps the blob, never loses it.
pub(crate) fn find_references(db: &Path, hash: &str) -> Result<Vec<String>, String> {
    use rusqlite::{Connection, OpenFlags};
    let conn = Connection::open_with_flags(db, OpenFlags::SQLITE_OPEN_READ_ONLY)
        .map_err(|e| format!("cannot open database: {e}"))?;
    conn.busy_timeout(Duration::from_secs(5))
        .map_err(|e| e.to_string())?;
    let tables: Vec<String> = {
        let mut stmt = conn
            .prepare(
                "SELECT name FROM sqlite_master WHERE type = 'table' \
                 AND name NOT LIKE 'sqlite_%' AND sql NOT LIKE 'CREATE VIRTUAL%'",
            )
            .map_err(|e| e.to_string())?;
        let rows = stmt
            .query_map([], |r| r.get::<_, String>(0))
            .map_err(|e| e.to_string())?;
        rows.collect::<Result<_, _>>().map_err(|e| e.to_string())?
    };
    let quote = |id: &str| format!("\"{}\"", id.replace('"', "\"\""));
    let needle = hash.as_bytes().to_vec();
    let mut found = Vec::new();
    for table in tables {
        let columns: Vec<String> = {
            let mut stmt = conn
                .prepare(&format!("PRAGMA table_info({})", quote(&table)))
                .map_err(|e| e.to_string())?;
            let rows = stmt
                .query_map([], |r| r.get::<_, String>(1))
                .map_err(|e| e.to_string())?;
            rows.collect::<Result<_, _>>().map_err(|e| e.to_string())?
        };
        for col in columns {
            let sql = format!(
                "SELECT 1 FROM {} WHERE instr(CAST({} AS BLOB), ?1) > 0 LIMIT 1",
                quote(&table),
                quote(&col)
            );
            let hit = conn
                .prepare(&sql)
                .and_then(|mut s| s.exists([&needle]))
                .map_err(|e| format!("reference check failed on {table}.{col}: {e}"))?;
            if hit {
                found.push(format!("{table}.{col}"));
            }
        }
    }
    Ok(found)
}

async fn discard(rt: &Arc<FondationRuntime>, args: &Value) -> Result<Value, String> {
    let raw = str_arg(args, &["hash", "hash_blake3", "hashBlake3"])
        .or_else(|| {
            args.get("asset")
                .and_then(|a| a.get("hash_blake3"))
                .and_then(Value::as_str)
        })
        .ok_or_else(|| "missing hash".to_string())?;
    let hash = parse_hash(raw)?;
    let size = stored_size(rt, &hash)?;
    let db = rt.store.data_dir().join("state.sqlite");
    let blob = rt.assets.blob_path(&hash);
    let h = hash.clone();
    // The check and the delete run back to back on one blocking thread. A message sent with this
    // asset in the instant between them is not covered: callers discard only what they gave up.
    tokio::task::spawn_blocking(move || -> Result<(), String> {
        let refs = find_references(&db, &h)?;
        if !refs.is_empty() {
            return Err(format!(
                "asset_referenced: {h} is still used ({}); not deleted",
                refs.join(", ")
            ));
        }
        std::fs::remove_file(&blob).map_err(|e| format!("delete_failed: {e}"))
    })
    .await
    .map_err(|e| e.to_string())??;
    Ok(json!({ "discarded": true, "hash_blake3": hash, "bytes_freed": size }))
}

// ── fondation_thread_send_attachments ──

/// Attachments from `attachments` (hash strings or `{hash_blake3, filename, mime}` objects) or
/// `hashes`. Each must be stored; its size comes from the store, never from the agent.
fn parse_attachments(rt: &FondationRuntime, args: &Value) -> Result<Vec<AssetRef>, String> {
    let list = args
        .get("attachments")
        .or_else(|| args.get("hashes"))
        .or_else(|| args.get("assets"))
        .and_then(Value::as_array)
        .ok_or_else(|| "missing attachments".to_string())?;
    if list.is_empty() {
        return Err("attachments is empty".into());
    }
    if list.len() > fondation_protocol::USER_INPUT_MAX_ATTACHMENTS {
        return Err(format!(
            "too many attachments: at most {}",
            fondation_protocol::USER_INPUT_MAX_ATTACHMENTS
        ));
    }
    let mut out = Vec::with_capacity(list.len());
    for entry in list {
        let (raw, name, mime) = match entry {
            Value::String(h) => (h.as_str(), None, None),
            Value::Object(_) => (
                str_arg(entry, &["hash_blake3", "hash", "hashBlake3"])
                    .ok_or_else(|| "attachment without hash_blake3".to_string())?,
                str_arg(entry, &["filename", "name"]),
                str_arg(entry, &["mime", "mime_type", "mimeType"]),
            ),
            _ => return Err("each attachment is a hash or an object with hash_blake3".into()),
        };
        let hash = parse_hash(raw)?;
        let size_bytes = stored_size(rt, &hash)?;
        let filename = name
            .map(String::from)
            .unwrap_or_else(|| format!("attachment-{}", &hash[..8]));
        let mime = mime
            .map(String::from)
            .unwrap_or_else(|| guess_mime(&filename).to_string());
        out.push(AssetRef {
            hash_blake3: hash,
            filename,
            mime,
            size_bytes,
        });
    }
    Ok(out)
}

fn send_attachments(rt: &Arc<FondationRuntime>, args: &Value) -> Result<Value, String> {
    let tid = str_arg(args, &["thread_id", "threadId"])
        .ok_or_else(|| "missing thread_id".to_string())?
        .to_string();
    let text = args
        .get("text")
        .or_else(|| args.get("prompt"))
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    let attachments = parse_attachments(rt, args)?;
    let run_id = format!("run_{}", uuid::Uuid::now_v7().simple());
    // Same bot bookkeeping as `fondation_thread_send` (mcp_bridge.rs).
    if let Some(b) = crate::bots_glue::calling_bot() {
        crate::bots_glue::note_bot_run(rt, &b, &tid, Some(&run_id));
    }
    let receipt = rt.dispatch(CommandEnvelope {
        idempotency_key: format!("send_{run_id}"),
        command: OrchestrationCommand::SendTurn {
            // The chat that sends it, as `fondation_thread_send` says it.
            sender: str_arg(args, &["sender_thread_id"])
                .map(|sid| crate::mcp_bridge::agent_sender(rt, sid)),
            model_options: None,
            thread_id: tid.clone(),
            run_id: run_id.clone(),
            text,
            attachments: attachments.clone(),
            model_id: None,
            provider_instance_id: None,
            runtime_mode: None,
            interaction_mode: None,
        },
    })?;
    Ok(json!({
        "receipt": receipt,
        "thread_id": tid,
        "run_id": run_id,
        "attachments": attachments,
    }))
}

// ── fondation_feedback ──

fn parse_questions(args: &Value) -> Result<Vec<UserInputQuestion>, String> {
    let Some(v) = args.get("questions") else {
        return Ok(vec![]);
    };
    let qs: Vec<UserInputQuestion> =
        serde_json::from_value(v.clone()).map_err(|e| format!("invalid questions: {e}"))?;
    let mut seen = std::collections::HashSet::new();
    for q in &qs {
        if q.id.trim().is_empty() || q.question.trim().is_empty() {
            return Err("each question needs an id and a question".into());
        }
        if !seen.insert(q.id.clone()) {
            return Err(format!("duplicate question id: {}", q.id));
        }
    }
    Ok(qs)
}

async fn feedback(rt: &Arc<FondationRuntime>, args: &Value) -> Result<Value, String> {
    let questions = parse_questions(args)?;
    let prompt = str_arg(args, &["prompt", "question", "message", "title"])
        .map(String::from)
        .or_else(|| questions.first().map(|q| q.question.clone()))
        .ok_or_else(|| "missing prompt".to_string())?;
    let options: Vec<String> = match args.get("options") {
        None | Some(Value::Null) => vec![],
        Some(v) => serde_json::from_value(v.clone())
            .map_err(|_| "options must be a list of strings".to_string())?,
    };
    let multi_select = args
        .get("multi_select")
        .or_else(|| args.get("multiSelect"))
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let wait = args.get("wait").and_then(Value::as_bool).unwrap_or(true);
    let timeout_ms = args
        .get("timeoutMs")
        .or_else(|| args.get("timeout_ms"))
        .and_then(Value::as_u64)
        .unwrap_or(600_000)
        .clamp(1_000, 3_600_000);
    let tid = thread_arg(rt, args)?;

    let st = rt
        .store
        .load_orchestrator_state()
        .map_err(|e| e.to_string())?;
    let thread = st
        .threads
        .get(&tid)
        .ok_or_else(|| format!("thread not found: {tid}"))?;
    let ord = *st.next_ordinal.get(&tid).unwrap_or(&2);
    // As in `request_secret`: inside a live turn the card belongs to that run, otherwise it is a
    // standalone card that leaves the run state alone.
    let run_id = match &thread.run_state {
        RunState::Running { run_id, .. }
        | RunState::Starting { run_id, .. }
        | RunState::AwaitingInput { run_id, .. } => run_id.clone(),
        _ => fondation_orchestrator::STANDALONE_REQUEST_RUN_ID.to_string(),
    };
    let request_id = format!("fbk_{}", uuid::Uuid::now_v7().simple());
    let item = TurnItem {
        id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
        thread_id: tid.clone(),
        run_id: run_id.clone(),
        ordinal: ord,
        created_at_ms: now_ms(),
        updated_at_ms: now_ms(),
        kind: TurnItemKind::UserInputRequest {
            request_id: request_id.clone(),
            prompt,
            options,
            answer: None,
            answer_attachments: vec![],
            multi_select,
            questions,
            answers: Default::default(),
            // Feedback is optional: the user may close the card, and a timed out wait closes it.
            dismissible: true,
        },
    };
    let item_id = item.id.clone();
    rt.dispatch(CommandEnvelope {
        idempotency_key: format!("fbkreq_{request_id}"),
        command: OrchestrationCommand::ProviderRequestOpened {
            thread_id: tid.clone(),
            run_id,
            item,
        },
    })?;
    tracing::info!(request_id = %request_id, "feedback_request_opened");

    if !wait {
        return Ok(json!({
            "status": "pending",
            "request_id": request_id,
            "item_id": item_id,
            "thread_id": tid,
            "note": "The card is on the thread. Its answer shows on the thread item (fondation_thread_read).",
        }));
    }

    let deadline = Instant::now() + Duration::from_millis(timeout_ms);
    loop {
        if let Some(TurnItem {
            kind:
                TurnItemKind::UserInputRequest {
                    answer: Some(answer),
                    answers,
                    answer_attachments,
                    ..
                },
            ..
        }) = rt.store.get_item(&item_id).map_err(|e| e.to_string())?
        {
            let status = if answer == fondation_protocol::USER_INPUT_DISMISSED {
                "dismissed"
            } else {
                "answered"
            };
            return Ok(json!({
                "status": status,
                "request_id": request_id,
                "thread_id": tid,
                "answer": answer,
                "answers": answers,
                "attachments": answer_attachments,
            }));
        }
        // Closed without an answer (the turn stopped, the thread was removed).
        let still_open = rt
            .store
            .load_orchestrator_state()
            .map(|s| s.open_requests.contains_key(&request_id))
            .unwrap_or(true);
        if !still_open {
            return Ok(json!({
                "status": "closed",
                "request_id": request_id,
                "thread_id": tid,
                "note": "The card closed without an answer.",
            }));
        }
        if Instant::now() >= deadline {
            let dismissed = rt
                .dispatch(CommandEnvelope {
                    idempotency_key: format!("fbkdismiss_{request_id}"),
                    command: OrchestrationCommand::DismissUserInput {
                        thread_id: tid.clone(),
                        request_id: request_id.clone(),
                    },
                })
                .is_ok();
            return Ok(json!({
                "status": "timed_out",
                "request_id": request_id,
                "thread_id": tid,
                "card_closed": dismissed,
                "note": "No answer in time.",
            }));
        }
        tokio::time::sleep(FEEDBACK_POLL).await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use fondation_auth::{AssetStore, HostIdentity};
    use fondation_orchestrator::decide;
    use fondation_protocol::{InteractionMode, RuntimeMode};
    use fondation_providers::ProviderRegistry;
    use fondation_store::FondationStore;

    fn runtime(dir: &Path) -> Arc<FondationRuntime> {
        let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
        FondationRuntime::new(id, store, assets, Arc::new(ProviderRegistry::default()), 0)
    }

    fn commit(rt: &FondationRuntime, key: &str, cmd: OrchestrationCommand) {
        let st = rt.store.load_orchestrator_state().unwrap();
        let d = decide(&st, cmd, 100).unwrap();
        rt.store.commit_decision(key, &d, 100).unwrap();
    }

    /// Project p1 with an idle thread t1.
    fn seed(rt: &FondationRuntime) {
        commit(
            rt,
            "k1",
            OrchestrationCommand::CreateProject {
                project_id: "p1".into(),
                name: "Fondation".into(),
                root_path: "/tmp/f".into(),
            },
        );
        commit(
            rt,
            "k2",
            OrchestrationCommand::CreateThread {
                thread_id: "t1".into(),
                project_id: "p1".into(),
                title: "Attachments".into(),
                provider_instance_id: "replay".into(),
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

    #[test]
    fn handles_lists_the_four_tools() {
        for t in [
            "fondation_attachment_prepare_upload",
            "fondation_attachment_discard",
            "fondation_thread_send_attachments",
            "fondation_feedback",
        ] {
            assert!(handles(t));
        }
        assert!(!handles("fondation_thread_send"));
    }

    #[tokio::test]
    async fn prepare_upload_stores_inline_and_path_and_describes_the_route() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());

        // No content: the route the daemon serves.
        let r = call_tool(
            &rt,
            "fondation_attachment_prepare_upload",
            &json!({ "filename": "a b.png" }),
        )
        .await
        .unwrap();
        assert_eq!(r["stored"], false);
        assert_eq!(
            r["upload"]["path"],
            "/api/assets?filename=a%20b.png&mime=image%2Fpng"
        );

        // Inline base64.
        use base64::Engine;
        let b64 = base64::engine::general_purpose::STANDARD.encode(b"hello");
        let r = call_tool(
            &rt,
            "fondation_attachment_prepare_upload",
            &json!({ "data_base64": b64, "filename": "hi.txt" }),
        )
        .await
        .unwrap();
        let hash = r["asset"]["hash_blake3"].as_str().unwrap().to_string();
        assert_eq!(
            hash,
            rt.assets.put_bytes("x", "y", b"hello").unwrap().hash_blake3
        );
        assert_eq!(r["asset"]["mime"], "text/plain");
        assert_eq!(r["url"], format!("/api/assets/{hash}"));
        assert_eq!(rt.assets.get_bytes(&hash).unwrap(), b"hello");

        // A local file.
        let f = dir.path().join("note.md");
        std::fs::write(&f, b"# note").unwrap();
        let r = call_tool(
            &rt,
            "fondation_attachment_prepare_upload",
            &json!({ "path": f.display().to_string() }),
        )
        .await
        .unwrap();
        assert_eq!(r["asset"]["filename"], "note.md");
        assert_eq!(r["asset"]["size_bytes"], 6);

        let err = call_tool(
            &rt,
            "fondation_attachment_prepare_upload",
            &json!({ "path": "rel.txt" }),
        )
        .await
        .unwrap_err();
        assert!(err.contains("absolute"), "{err}");
    }

    #[tokio::test]
    async fn send_attachments_then_discard_is_refused_but_unreferenced_is_deleted() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        seed(&rt);
        let used = rt
            .assets
            .put_bytes("used.png", "image/png", b"used")
            .unwrap();
        let spare = rt.assets.put_bytes("spare.bin", "x/y", b"spare").unwrap();

        // A hash the store does not hold is refused before anything is sent.
        let err = call_tool(
            &rt,
            "fondation_thread_send_attachments",
            &json!({ "thread_id": "t1", "attachments": ["0".repeat(64)] }),
        )
        .await
        .unwrap_err();
        assert!(err.starts_with("asset_not_found"), "{err}");

        let r = call_tool(
            &rt,
            "fondation_thread_send_attachments",
            &json!({
                "thread_id": "t1",
                "text": "see this",
                "attachments": [{ "hash_blake3": used.hash_blake3, "filename": "shot.png" }],
            }),
        )
        .await
        .unwrap();
        assert_eq!(r["attachments"][0]["size_bytes"], 4);
        let items = rt.store.load_items("t1", None).unwrap();
        assert!(items.iter().any(|i| matches!(
            &i.kind,
            TurnItemKind::UserMessage { attachments, .. }
                if attachments.len() == 1 && attachments[0].hash_blake3 == used.hash_blake3
        )));

        let err = call_tool(
            &rt,
            "fondation_attachment_discard",
            &json!({ "hash": used.hash_blake3 }),
        )
        .await
        .unwrap_err();
        assert!(err.starts_with("asset_referenced"), "{err}");
        assert!(rt.assets.get_bytes(&used.hash_blake3).is_ok());

        let r = call_tool(
            &rt,
            "fondation_attachment_discard",
            &json!({ "hash": spare.hash_blake3.to_uppercase() }),
        )
        .await
        .unwrap();
        assert_eq!(r["discarded"], true);
        assert!(rt.assets.get_bytes(&spare.hash_blake3).is_err());

        let err = call_tool(
            &rt,
            "fondation_attachment_discard",
            &json!({ "hash": spare.hash_blake3 }),
        )
        .await
        .unwrap_err();
        assert!(err.starts_with("asset_not_found"), "{err}");
    }

    #[tokio::test]
    async fn feedback_opens_a_card_and_returns_the_answer() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        seed(&rt);

        let rt2 = Arc::clone(&rt);
        let call = tokio::spawn(async move {
            call_tool(
                &rt2,
                "fondation_feedback",
                &json!({ "thread_id": "t1", "prompt": "Good?", "options": ["yes", "no"] }),
            )
            .await
        });
        // Wait for the card, then answer it the way the apps do.
        let mut request_id = None;
        for _ in 0..100 {
            let st = rt.store.load_orchestrator_state().unwrap();
            if let Some(id) = st.open_requests.keys().find(|k| k.starts_with("fbk_")) {
                request_id = Some(id.clone());
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        let request_id = request_id.expect("feedback card opened");
        rt.dispatch(CommandEnvelope {
            idempotency_key: "answer".into(),
            command: OrchestrationCommand::RespondUserInput {
                thread_id: "t1".into(),
                request_id: request_id.clone(),
                answer: "yes".into(),
                attachments: vec![],
                answers: Default::default(),
            },
        })
        .unwrap();
        let r = call.await.unwrap().unwrap();
        assert_eq!(r["status"], "answered");
        assert_eq!(r["answer"], "yes");
        assert_eq!(r["request_id"], request_id);
    }

    #[tokio::test]
    async fn feedback_times_out_and_closes_the_card() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        seed(&rt);
        let r = call_tool(
            &rt,
            "fondation_feedback",
            &json!({ "thread_id": "t1", "prompt": "Anyone?", "timeoutMs": 1000 }),
        )
        .await
        .unwrap();
        assert_eq!(r["status"], "timed_out");
        assert_eq!(r["card_closed"], true);
        let st = rt.store.load_orchestrator_state().unwrap();
        assert!(st.open_requests.is_empty());

        let r = call_tool(
            &rt,
            "fondation_feedback",
            &json!({ "thread_id": "t1", "prompt": "Later", "wait": false }),
        )
        .await
        .unwrap();
        assert_eq!(r["status"], "pending");
        let err = call_tool(
            &rt,
            "fondation_feedback",
            &json!({ "thread_id": "nope", "prompt": "x" }),
        )
        .await
        .unwrap_err();
        assert!(err.contains("thread not found"), "{err}");
    }
}
