//! A fake Telegram Bot API on `127.0.0.1:0`: routes `/bot<token>/<method>` (404 for any other
//! token, like Telegram), a queue of updates with the documented `offset` rules, a long poll of
//! at most 1 s, scripted failures and every call recorded.

use std::collections::{HashMap, VecDeque};
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use axum::Router;
use axum::body::Bytes;
use axum::extract::State;
use axum::http::{StatusCode, Uri};
use axum::response::{IntoResponse, Response};
use parking_lot::Mutex;
use serde_json::{Value, json};

/// Longest `sendMessage.text`, in UTF-16 code units (Bot API: 1-4096 characters).
const MAX_TEXT_UTF16: usize = 4096;

#[derive(Default)]
struct Inner {
    next_update_id: i64,
    next_message_id: i64,
    /// Updates not confirmed yet, in `update_id` order.
    updates: Vec<Value>,
    fail_next: HashMap<String, VecDeque<(u16, Value)>>,
    sent: Vec<(i64, String)>,
    get_updates_calls: Vec<Value>,
    /// `(method, body)` of every call made with the right token.
    calls: Vec<(String, Value)>,
}

struct Shared {
    token: String,
    state: Mutex<Inner>,
}

pub struct FakeTelegram {
    pub url: String,
    shared: Arc<Shared>,
}

fn now_secs() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_secs() as i64
}

fn reply(status: u16, body: Value) -> Response {
    (
        StatusCode::from_u16(status).unwrap(),
        [("content-type", "application/json")],
        body.to_string(),
    )
        .into_response()
}

fn ok(result: Value) -> Response {
    reply(200, json!({"ok": true, "result": result}))
}

fn bad_request(description: &str) -> Response {
    reply(
        400,
        json!({"ok": false, "error_code": 400, "description": description}),
    )
}

async fn answer(State(s): State<Arc<Shared>>, uri: Uri, body: Bytes) -> Response {
    let not_found = || {
        reply(
            404,
            json!({"ok": false, "error_code": 404, "description": "Not Found"}),
        )
    };
    let mut parts = uri.path().trim_start_matches('/').splitn(2, '/');
    let (Some(bot), Some(method)) = (parts.next(), parts.next()) else {
        return not_found();
    };
    if bot.strip_prefix("bot") != Some(s.token.as_str()) {
        return not_found();
    }
    let body: Value = serde_json::from_slice(&body).unwrap_or(json!({}));
    let failure = {
        let mut st = s.state.lock();
        st.calls.push((method.to_string(), body.clone()));
        if method == "getUpdates" {
            st.get_updates_calls.push(body.clone());
        }
        st.fail_next.get_mut(method).and_then(VecDeque::pop_front)
    };
    if let Some((status, body)) = failure {
        return reply(status, body);
    }
    match method {
        "getMe" => ok(json!({"id": 42, "is_bot": true, "first_name": "Fake",
                             "username": "fake_bot", "can_join_groups": true})),
        "getUpdates" => get_updates(&s, &body).await,
        "sendMessage" => send_message(&s, &body),
        _ => not_found(),
    }
}

async fn get_updates(s: &Shared, body: &Value) -> Response {
    let offset = body["offset"].as_i64();
    let limit = body["limit"].as_u64().unwrap_or(100).clamp(1, 100) as usize;
    let timeout = body["timeout"].as_u64().unwrap_or(0).min(1);
    let deadline = Instant::now() + Duration::from_secs(timeout);
    {
        let mut st = s.state.lock();
        match offset {
            // "All previous updates will be forgotten": keep the `-offset` last ones.
            Some(o) if o < 0 => {
                let keep = o.unsigned_abs() as usize;
                let len = st.updates.len();
                if len > keep {
                    st.updates.drain(..len - keep);
                }
            }
            // Confirms every update with an `update_id` below the offset.
            Some(o) => st
                .updates
                .retain(|u| u["update_id"].as_i64().unwrap_or(0) >= o),
            None => {}
        }
    }
    loop {
        let found: Vec<Value> = s.state.lock().updates.iter().take(limit).cloned().collect();
        if !found.is_empty() || Instant::now() >= deadline {
            return ok(Value::Array(found));
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
}

fn send_message(s: &Shared, body: &Value) -> Response {
    let Some(chat_id) = body["chat_id"].as_i64() else {
        return bad_request("Bad Request: chat_id is empty");
    };
    let text = body["text"].as_str().unwrap_or_default();
    if text.is_empty() {
        return bad_request("Bad Request: message text is empty");
    }
    if text.encode_utf16().count() > MAX_TEXT_UTF16 {
        return bad_request("Bad Request: message is too long");
    }
    let mut st = s.state.lock();
    st.next_message_id += 1;
    let message_id = st.next_message_id;
    st.sent.push((chat_id, text.to_string()));
    ok(json!({"message_id": message_id, "date": now_secs(),
              "chat": {"id": chat_id, "type": "private"}, "text": text}))
}

impl FakeTelegram {
    /// Serves the Bot API for `token` on a fresh local port.
    pub async fn start(token: &str) -> Self {
        let shared = Arc::new(Shared {
            token: token.to_string(),
            state: Mutex::new(Inner {
                next_update_id: 1000,
                ..Inner::default()
            }),
        });
        let app = Router::new().fallback(answer).with_state(shared.clone());
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        tokio::spawn(async move {
            axum::serve(listener, app).await.unwrap();
        });
        Self {
            url: format!("http://{addr}"),
            shared,
        }
    }

    /// Queues an update whose `message` is `message` (no `message_id` or `date` added).
    fn push_message(&self, mut message: Value) -> i64 {
        let mut st = self.shared.state.lock();
        st.next_update_id += 1;
        st.next_message_id += 1;
        let id = st.next_update_id;
        message["message_id"] = json!(st.next_message_id);
        message["date"] = json!(now_secs());
        st.updates
            .push(json!({"update_id": id, "message": message}));
        id
    }

    fn chat(from_id: i64, chat_type: &str) -> Value {
        // A group chat has its own negative id; a private chat's id is the user's.
        let chat_id = if chat_type == "private" {
            from_id
        } else {
            -1_000_000 - from_id
        };
        json!({"id": chat_id, "type": chat_type, "first_name": format!("User{from_id}")})
    }

    fn user(from_id: i64) -> Value {
        json!({"id": from_id, "is_bot": false, "first_name": format!("User{from_id}"),
               "language_code": "en"})
    }

    /// A text message from `from_id`; returns its `update_id`.
    pub fn push_text(&self, from_id: i64, chat_type: &str, text: &str) -> i64 {
        self.push_message(json!({
            "from": Self::user(from_id),
            "chat": Self::chat(from_id, chat_type),
            "text": text,
        }))
    }

    /// A photo without caption in a private chat; returns its `update_id`.
    pub fn push_photo(&self, from_id: i64) -> i64 {
        self.push_message(json!({
            "from": Self::user(from_id),
            "chat": Self::chat(from_id, "private"),
            "photo": [{"file_id": "f1", "file_unique_id": "u1", "width": 90, "height": 90}],
        }))
    }

    /// An update with any `extra` fields (a message of an unexpected shape, say); returns its
    /// `update_id`.
    pub fn push_raw(&self, mut extra: Value) -> i64 {
        let mut st = self.shared.state.lock();
        st.next_update_id += 1;
        let id = st.next_update_id;
        extra["update_id"] = json!(id);
        st.updates.push(extra);
        id
    }

    /// The next call of `method` answers `status` with `body` (queued per method).
    pub fn fail_next(&self, method: &str, status: u16, body: Value) {
        self.shared
            .state
            .lock()
            .fail_next
            .entry(method.to_string())
            .or_default()
            .push_back((status, body));
    }

    /// `(chat_id, text)` of every `sendMessage` accepted.
    pub fn sent(&self) -> Vec<(i64, String)> {
        self.shared.state.lock().sent.clone()
    }

    /// Parameters of every `getUpdates` call.
    pub fn get_updates_calls(&self) -> Vec<Value> {
        self.shared.state.lock().get_updates_calls.clone()
    }

    /// Methods called with the right token, in order.
    pub fn methods(&self) -> Vec<String> {
        self.shared
            .state
            .lock()
            .calls
            .iter()
            .map(|(m, _)| m.clone())
            .collect()
    }

    /// Body of the last call of `method`.
    pub fn last_body(&self, method: &str) -> Option<Value> {
        self.shared
            .state
            .lock()
            .calls
            .iter()
            .rev()
            .find(|(m, _)| m == method)
            .map(|(_, b)| b.clone())
    }
}
