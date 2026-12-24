//! Guest links, on the side of the owner (`FondationAPI+GuestShare.swift`): make or end a link,
//! and let the messages of the guest through.

use std::collections::HashSet;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use serde_json::json;
use tokio_util::sync::CancellationToken;

use crate::client::{FondationClient, lock};
use crate::logic::calls::{Answer, DaemonCalls};
use crate::logic::drivers::{Attached, job};
use crate::logic::fields::Fields;
use crate::logic::{percent, plan, swift};

const TIMEOUT_MS: u64 = 20_000;

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct GuestAttachment {
    pub hash_blake3: String,
    pub filename: String,
    pub mime: String,
    pub size_bytes: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct GuestMessage {
    pub id: String,
    pub text: String,
    /// `pending`, `sent` or `dismissed`.
    pub status: String,
    pub created_at_ms: i64,
    pub attachments: Vec<GuestAttachment>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct GuestShare {
    pub id: String,
    pub thread_id: String,
    pub created_at_ms: i64,
    pub expires_at_ms: i64,
    pub guest_name: Option<String>,
    pub messages: Vec<GuestMessage>,
}

fn share(f: Fields) -> Option<GuestShare> {
    let attachment = |f: Fields| {
        Some(GuestAttachment {
            hash_blake3: f.text("hash_blake3")?,
            filename: f.text("filename")?,
            mime: f.text("mime")?,
            size_bytes: f.int("size_bytes")?.try_into().ok()?,
        })
    };
    // A list that is there must be readable; one left out is empty.
    let message = |f: Fields| {
        Some(GuestMessage {
            id: f.text("id")?,
            text: f.text("text")?,
            status: f.text("status")?,
            created_at_ms: f.int("created_at_ms").unwrap_or(0),
            attachments: match f.get("attachments") {
                None => vec![],
                Some(_) => f.list("attachments", attachment)?,
            },
        })
    };
    Some(GuestShare {
        id: f.text("id")?,
        thread_id: f.text("thread_id")?,
        created_at_ms: f.int("created_at_ms")?,
        expires_at_ms: f.int("expires_at_ms")?,
        guest_name: f.text("guest_name"),
        messages: f.list("messages", message)?,
    })
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct GuestShareView {
    /// "Ada is a guest", "Guest link active", "Guest link expired".
    pub status: String,
    /// "5h left", "12m left", "Expired".
    pub time_left: String,
    pub expired: bool,
    /// Messages that wait for the owner.
    pub pending: Vec<GuestMessage>,
}

#[uniffi::export]
pub fn guest_share_view(share: GuestShare, now_ms: i64) -> GuestShareView {
    let left = share.expires_at_ms - now_ms;
    let expired = left <= 0;
    let minutes = (left / 60_000).max(1);
    GuestShareView {
        status: match share.guest_name {
            _ if expired => "Guest link expired".into(),
            Some(name) => format!("{name} is a guest"),
            None => "Guest link active".into(),
        },
        time_left: match minutes {
            _ if expired => "Expired".into(),
            60.. => format!("{}h left", minutes / 60),
            _ => format!("{minutes}m left"),
        },
        expired,
        pending: share
            .messages
            .into_iter()
            .filter(|m| m.status == "pending")
            .collect(),
    }
}

fn path(thread_id: &str) -> String {
    format!(
        "/api/threads/{}/guest-share",
        percent::encode(thread_id, "-._~")
    )
}

/// The text of a refusal, else "HTTP <status>".
fn refusal(a: &Answer) -> String {
    plan::refusal(&a.body, &format!("HTTP {}", a.status))
}

/// `Some(None)`: the thread has no link. `None`: no answer to read.
async fn read(c: &dyn DaemonCalls, thread_id: &str) -> Option<Option<GuestShare>> {
    let a = c.call("GET", path(thread_id), None, TIMEOUT_MS).await;
    if !a.ok() {
        return None;
    }
    let v = serde_json::from_str::<serde_json::Value>(&a.body).ok()?;
    if v.is_null() {
        return Some(None);
    }
    share(Fields::of(&v)?).map(Some)
}

/// A new link. Its address is shown once.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct GuestLink {
    pub url: Option<String>,
    pub share: Option<GuestShare>,
    pub error: Option<String>,
}

/// Labs > Guest links.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct GuestShareSettings {
    pub enabled: bool,
    pub connect_linked: bool,
    pub active: u32,
}

fn settings(a: &Answer) -> Option<GuestShareSettings> {
    let o = swift::json_object(&a.body).filter(|_| a.ok())?;
    let f = Fields(&o);
    Some(GuestShareSettings {
        enabled: f.flag("enabled")?,
        connect_linked: f.flag("connect_linked")?,
        active: f.int("active")?.try_into().ok()?,
    })
}

#[uniffi::export]
impl FondationClient {
    /// `None`: no answer, or an older machine.
    pub async fn guest_share_settings(self: Arc<Self>) -> Option<GuestShareSettings> {
        let path = "/api/guest-shares/settings".to_string();
        let ask = job(&self, |c| async move {
            c.call("GET", path, None, TIMEOUT_MS).await
        });
        settings(&ask.await?)
    }

    /// Off ends every guest link. `None`: not changed.
    pub async fn set_guest_share_enabled(self: Arc<Self>, on: bool) -> Option<GuestShareSettings> {
        let path = "/api/guest-shares/settings".to_string();
        let body = Some(json!({"enabled": on}).to_string());
        let ask = job(&self, |c| async move {
            c.call("POST", path, body, TIMEOUT_MS).await
        });
        settings(&ask.await?)
    }
}

#[uniffi::export(with_foreign)]
pub trait GuestShareObserver: Send + Sync {
    fn on_change(&self);
}

#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct GuestShareState {
    pub share: Option<GuestShare>,
    /// Messages being answered: their buttons are off.
    pub busy: Vec<String>,
    pub error: Option<String>,
}

struct Watch {
    thread_id: String,
    state: Mutex<(GuestShareState, HashSet<String>)>,
    observer: Arc<dyn GuestShareObserver>,
}

impl Watch {
    fn change(&self, f: impl FnOnce(&mut GuestShareState, &mut HashSet<String>)) {
        let changed = {
            let mut s = lock(&self.state);
            let before = s.0.clone();
            let (state, busy) = &mut *s;
            f(state, busy);
            state.busy = busy.iter().cloned().collect();
            state.busy.sort_unstable();
            before != s.0
        };
        if changed {
            self.observer.on_change();
        }
    }

    async fn refresh(&self, c: &dyn DaemonCalls) -> bool {
        // An error reads as no link, as on the Mac: the next look tells.
        let share = read(c, &self.thread_id).await.flatten();
        let there = share.is_some();
        self.change(|s, _| s.share = share);
        there
    }

    async fn stop(&self, c: &dyn DaemonCalls) {
        let ok = c
            .call("DELETE", path(&self.thread_id), None, TIMEOUT_MS)
            .await
            .ok();
        self.change(|s, _| {
            if ok {
                s.share = None;
            } else {
                s.error = Some("Could not stop sharing".into());
            }
        });
    }

    async fn resolve(&self, c: &dyn DaemonCalls, id: String, send: bool) {
        self.change(|_, busy| {
            busy.insert(id.clone());
        });
        // Also when the caller goes away before the answer.
        let _busy = Busy(self, &id);
        let path = format!(
            "{}/messages/{}",
            path(&self.thread_id),
            percent::encode(&id, "-._~")
        );
        let decision = if send { "send" } else { "dismiss" };
        let body = json!({"decision": decision}).to_string();
        let ok = c.call("POST", path, Some(body), TIMEOUT_MS).await.ok();
        if !ok {
            let error = if send {
                "Could not send guest message"
            } else {
                "Could not dismiss guest message"
            };
            self.change(|s, _| s.error = Some(error.into()));
        }
        self.refresh(c).await;
    }
}

struct Busy<'a>(&'a Watch, &'a str);

impl Drop for Busy<'_> {
    fn drop(&mut self) {
        self.0.change(|_, busy| {
            busy.remove(self.1);
        });
    }
}

/// The guest of the open thread, read again every 3 s with a link and every 15 s without. Make one
/// when a thread opens, drop it when it closes.
#[derive(uniffi::Object)]
pub struct GuestShareMonitor {
    client: Arc<FondationClient>,
    watch: Arc<Watch>,
    stop: CancellationToken,
}

#[uniffi::export]
impl GuestShareMonitor {
    #[uniffi::constructor]
    pub fn new(
        client: Arc<FondationClient>,
        thread_id: String,
        observer: Arc<dyn GuestShareObserver>,
    ) -> Self {
        let watch = Arc::new(Watch {
            thread_id,
            state: Mutex::default(),
            observer,
        });
        let stop = CancellationToken::new();
        if let Some(rt) = client.runtime.as_ref() {
            let (w, c, end) = (Arc::clone(&watch), Attached::new(&client), stop.clone());
            rt.spawn(async move {
                let work = async {
                    loop {
                        let wait = if w.refresh(&c).await { 3 } else { 15 };
                        tokio::time::sleep(Duration::from_secs(wait)).await;
                    }
                };
                tokio::select! {
                    _ = end.cancelled() => {}
                    _ = work => {}
                }
            });
        }
        GuestShareMonitor {
            client,
            watch,
            stop,
        }
    }

    pub fn state(&self) -> GuestShareState {
        lock(&self.watch.state).0.clone()
    }

    pub async fn refresh(&self) {
        let w = Arc::clone(&self.watch);
        job(&self.client, |c| async move { w.refresh(&c).await }).await;
    }

    /// A new link; the one before ends.
    pub async fn create(&self) -> GuestLink {
        let w = Arc::clone(&self.watch);
        let answer = job(&self.client, |c| async move {
            c.call("POST", path(&w.thread_id), None, TIMEOUT_MS).await
        })
        .await
        .unwrap_or_default();
        let made = swift::json_object(&answer.body)
            .filter(|_| answer.ok())
            .and_then(|o| {
                let f = Fields(&o);
                Some((f.text("url")?, f.object("share").and_then(share)?))
            });
        match made {
            Some((url, share)) => {
                self.watch.change(|s, _| s.share = Some(share.clone()));
                GuestLink {
                    url: Some(url),
                    share: Some(share),
                    error: None,
                }
            }
            None => GuestLink {
                url: None,
                share: None,
                error: Some(refusal(&answer)),
            },
        }
    }

    /// "Stop sharing": the link and the guest's session end at once.
    pub async fn stop_sharing(&self) {
        let w = Arc::clone(&self.watch);
        job(&self.client, |c| async move { w.stop(&c).await }).await;
    }

    /// Gives a message of the guest to the agent, or dismisses it.
    pub async fn resolve(&self, message_id: String, send: bool) {
        let w = Arc::clone(&self.watch);
        job(&self.client, |c| async move {
            w.resolve(&c, message_id, send).await
        })
        .await;
    }

    pub fn dismiss_error(&self) {
        self.watch.change(|s, _| s.error = None);
    }
}

impl Drop for GuestShareMonitor {
    fn drop(&mut self) {
        self.stop.cancel();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::logic::calls::testing::Script;

    const SHARE: &str = r#"{"id":"gs0123456789abcdef","thread_id":"t1","created_at_ms":1000,"expires_at_ms":9000000,
     "guest_name":"Ada","messages":[
       {"id":"gm1","text":"Run the tests","status":"pending","created_at_ms":2000,
        "attachments":[{"hash_blake3":"abc","filename":"log.txt","mime":"text/plain","size_bytes":5}]},
       {"id":"gm2","text":"old","status":"sent","created_at_ms":1500}]}"#;

    fn sample() -> GuestShare {
        let o = swift::json_object(SHARE).unwrap();
        share(Fields(&o)).unwrap()
    }

    #[test]
    fn decodes_the_share_and_its_waiting_messages() {
        let s = sample();
        assert!(s.messages[1].attachments.is_empty());
        let v = guest_share_view(s, 0);
        assert_eq!(v.pending.len(), 1);
        assert_eq!(v.pending[0].attachments[0].filename, "log.txt");
        assert_eq!(v.status, "Ada is a guest");
    }

    #[test]
    fn formats_time_left() {
        let s = sample();
        let left = |seconds: i64| {
            let v = guest_share_view(s.clone(), s.expires_at_ms - seconds * 1000);
            (v.time_left, v.status)
        };
        assert_eq!(left(5 * 3600 + 59 * 60).0, "5h left");
        assert_eq!(left(59 * 60 + 10).0, "59m left");
        assert_eq!(left(10).0, "1m left");
        assert_eq!(left(-1), ("Expired".into(), "Guest link expired".into()));
    }

    /// Written from `GuestShareMonitor`.
    #[tokio::test]
    async fn answers_and_failures() {
        struct Quiet;
        impl GuestShareObserver for Quiet {
            fn on_change(&self) {}
        }
        let w = Watch {
            thread_id: "t1".into(),
            state: Mutex::default(),
            observer: Arc::new(Quiet),
        };
        const GET: &str = "GET /api/threads/t1/guest-share";
        assert!(w.refresh(&Script::new([(GET, 200, SHARE.into())])).await);
        let s = Script::new([
            (
                "POST /api/threads/t1/guest-share/messages/gm1",
                500,
                String::new(),
            ),
            (GET, 200, SHARE.into()),
        ]);
        w.resolve(&s, "gm1".into(), true).await;
        s.done();
        assert_eq!(
            s.bodies.lock().unwrap()[0].as_deref(),
            Some(r#"{"decision":"send"}"#)
        );
        let state = lock(&w.state).0.clone();
        assert_eq!(state.error.as_deref(), Some("Could not send guest message"));
        assert!(state.busy.is_empty() && state.share.is_some());
        const DELETE: &str = "DELETE /api/threads/t1/guest-share";
        w.stop(&Script::new([(DELETE, 0, String::new())])).await;
        assert_eq!(
            lock(&w.state).0.error.as_deref(),
            Some("Could not stop sharing")
        );
        w.stop(&Script::new([(DELETE, 204, String::new())])).await;
        assert_eq!(lock(&w.state).0.share, None);
        assert!(!w.refresh(&Script::new([(GET, 200, "null".into())])).await);
    }
}
