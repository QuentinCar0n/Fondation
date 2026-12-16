//! In-process fake of the Computer Helper's `imessage_*` requests, for the iMessage channel
//! tests. Answers like the real helper (`ChatDBReader.poll`): with `afterRowid` null, no rows
//! and `maxRowid = MAX(ROWID)`; otherwise the rows after it (at most `limit`), and `maxRowid`
//! the highest ROWID read, never below `afterRowid`. Nil fields are left out of the JSON (as
//! the first helper did; the current one sends `null`), so the daemon's defaults are exercised.

use std::collections::{HashMap, VecDeque};

use async_trait::async_trait;
use fondation_bots::channels::imessage::{IMessagePoll, IMessageRow};
use fondation_bots::computer::{
    HelperClient, HelperError, HelperRequest, HelperResponse, IMESSAGE_POLL, IMESSAGE_SEND,
};
use parking_lot::Mutex;
use serde_json::{Value, json};

#[derive(Default)]
pub struct FakeHelper {
    rows: Mutex<Vec<IMessageRow>>,
    /// `MAX(ROWID)` of the base beyond the rows given (rows deleted...).
    max_rowid: Mutex<i64>,
    /// Rows the helper reads but never sends (reactions, system rows): only `maxRowid`
    /// covers them.
    skipped: Mutex<Vec<i64>>,
    /// `dbId` sent with every poll (`None`: left out, as an older helper).
    db_id: Mutex<Option<String>>,
    /// Raw rows sent as they are, after the typed ones (malformed JSON on purpose).
    raw_rows: Mutex<Vec<Value>>,
    errors: Mutex<HashMap<String, VecDeque<HelperError>>>,
    calls: Mutex<Vec<HelperRequest>>,
}

impl FakeHelper {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn add_row(&self, row: IMessageRow) {
        self.rows.lock().push(row);
    }

    pub fn add_skipped(&self, rowid: i64) {
        self.skipped.lock().push(rowid);
    }

    pub fn set_db_id(&self, id: &str) {
        *self.db_id.lock() = Some(id.to_string());
    }

    /// A row as raw JSON (it may not decode); `rowid` decides whether a poll returns it.
    pub fn add_raw_row(&self, row: Value) {
        self.raw_rows.lock().push(row);
    }

    /// `chat.db` deleted and created again: no rows, a new identity.
    pub fn recreate(&self, new_id: &str) {
        self.rows.lock().clear();
        self.skipped.lock().clear();
        self.raw_rows.lock().clear();
        *self.max_rowid.lock() = 0;
        self.set_db_id(new_id);
    }

    pub fn set_max_rowid(&self, max: i64) {
        *self.max_rowid.lock() = max;
    }

    /// The next call of `tool` fails with `e` (queued, in order).
    pub fn fail_next(&self, tool: &str, e: HelperError) {
        self.errors
            .lock()
            .entry(tool.to_string())
            .or_default()
            .push_back(e);
    }

    pub fn calls(&self, tool: &str) -> Vec<HelperRequest> {
        self.calls
            .lock()
            .iter()
            .filter(|r| r.tool == tool)
            .cloned()
            .collect()
    }

    /// Arguments of every `imessage_send`, in order.
    pub fn sent(&self) -> Vec<Value> {
        self.calls(IMESSAGE_SEND)
            .into_iter()
            .map(|r| r.args)
            .collect()
    }

    fn poll(&self, args: &Value) -> Value {
        let rows = self.rows.lock();
        let skipped = self.skipped.lock();
        let base_max = rows
            .iter()
            .map(|r| r.rowid)
            .chain(skipped.iter().copied())
            .chain(
                self.raw_rows
                    .lock()
                    .iter()
                    .filter_map(|r| r["rowid"].as_i64()),
            )
            .max()
            .unwrap_or(0)
            .max(*self.max_rowid.lock());
        let Some(after) = args.get("afterRowid").and_then(Value::as_i64) else {
            return serde_json::to_value(IMessagePoll {
                max_rowid: base_max,
                rows: Vec::new(),
                db_max_rowid: Some(base_max),
                db_id: self.db_id.lock().clone(),
            })
            .unwrap();
        };
        let limit = args
            .get("limit")
            .and_then(Value::as_i64)
            .unwrap_or(200)
            .max(1) as usize;
        let mut picked: Vec<IMessageRow> =
            rows.iter().filter(|r| r.rowid > after).cloned().collect();
        picked.sort_by_key(|r| r.rowid);
        picked.truncate(limit);
        let max_rowid = picked
            .iter()
            .map(|r| r.rowid)
            .chain(skipped.iter().copied().filter(|&id| id > after))
            .max()
            .unwrap_or(after)
            .max(after);
        let mut out = serde_json::to_value(IMessagePoll {
            max_rowid,
            rows: picked,
            db_max_rowid: Some(base_max),
            db_id: self.db_id.lock().clone(),
        })
        .unwrap();
        let raw: Vec<Value> = self
            .raw_rows
            .lock()
            .iter()
            .filter(|r| r["rowid"].as_i64().is_none_or(|id| id > after))
            .cloned()
            .collect();
        let raw_max = raw.iter().filter_map(|r| r["rowid"].as_i64()).max();
        if let Some(m) = raw_max.filter(|&m| m > max_rowid) {
            out["maxRowid"] = json!(m);
        }
        out["rows"].as_array_mut().unwrap().extend(raw);
        out
    }
}

#[async_trait]
impl HelperClient for FakeHelper {
    async fn call(&self, req: HelperRequest) -> Result<HelperResponse, HelperError> {
        let id = req.id.clone();
        let tool = req.tool.clone();
        let args = req.args.clone();
        self.calls.lock().push(req);
        if let Some(e) = self
            .errors
            .lock()
            .get_mut(&tool)
            .and_then(VecDeque::pop_front)
        {
            return Err(e);
        }
        let result = match tool.as_str() {
            IMESSAGE_POLL => self.poll(&args),
            IMESSAGE_SEND => json!({}),
            _ => return Err(HelperError::InvalidArgs("unknown tool".into())),
        };
        Ok(HelperResponse {
            id,
            ok: true,
            result: Some(result),
            screenshot_jpeg_b64: None,
            thumb_jpeg_b64: None,
            duration_ms: Some(1),
            error: None,
        })
    }
}
