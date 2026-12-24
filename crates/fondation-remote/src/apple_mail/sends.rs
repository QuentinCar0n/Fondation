//! `mail_send` runs in its own task, because its client can go away while the person decides or
//! while Mail sends. A call that ends before the answer closes its card. A call that ends after
//! the yes still sends, and the next `mail_send` of the chat says what happened to that message:
//! it asks nothing and sends nothing, so an agent that tries again does not send twice.

use std::collections::HashMap;
use std::sync::{Arc, LazyLock};

use parking_lot::Mutex;
use serde_json::Value;
use tokio::task::JoinHandle;
use tokio_util::sync::{CancellationToken, DropGuard};

use super::tools::{self, MailCtx};
use super::{APPROVAL_WAIT, CardApprover, MailSettings};
use crate::FondationRuntime;

struct Done {
    text: String,
    is_error: bool,
    /// The person said yes, whatever Mail did next.
    allowed: bool,
}

/// By chat: the sends whose call ended before it could read their answer.
static UNREAD: LazyLock<Mutex<HashMap<String, Vec<JoinHandle<Done>>>>> =
    LazyLock::new(Default::default);

/// A call that waits for its send. Dropped before the answer, it leaves the send in [`UNREAD`].
struct Call {
    thread_id: String,
    send: Option<JoinHandle<Done>>,
    /// Closes the card that still waits, when the call goes away.
    _gone: Option<DropGuard>,
}

impl Call {
    async fn done(mut self) -> Option<Done> {
        let done = self.send.as_mut()?.await;
        self.send = None;
        done.inspect_err(|e| tracing::error!(error = %e, "apple_mail_send_task_failed"))
            .ok()
    }
}

impl Drop for Call {
    fn drop(&mut self) {
        if let Some(send) = self.send.take() {
            let mut unread = UNREAD.lock();
            unread.entry(self.thread_id.clone()).or_default().push(send);
        }
    }
}

/// What the ended calls of this chat did, for those the person allowed.
async fn unread(thread_id: &str) -> Vec<Done> {
    let sends = UNREAD.lock().remove(thread_id).unwrap_or_default();
    let calls: Vec<Call> = sends
        .into_iter()
        .map(|send| Call {
            thread_id: thread_id.into(),
            send: Some(send),
            _gone: None,
        })
        .collect();
    let mut allowed = Vec::new();
    for call in calls {
        allowed.extend(call.done().await.filter(|d| d.allowed));
    }
    allowed
}

pub(super) async fn send(
    rt: &Arc<FondationRuntime>,
    settings: MailSettings,
    thread_id: &str,
    args: &Value,
) -> (String, bool) {
    let earlier = unread(thread_id).await;
    if !earlier.is_empty() {
        let is_error = earlier.iter().any(|d| d.is_error);
        let texts: Vec<String> = earlier.into_iter().map(|d| d.text).collect();
        let text = format!(
            "This call sent nothing. Your last mail_send ended before you could read its answer, and the user had allowed that message: {}\nCall mail_send again only for another message.",
            texts.join(" ")
        );
        return (text, is_error);
    }
    let gone = CancellationToken::new();
    let task = run(
        Arc::clone(rt),
        settings,
        thread_id.to_string(),
        args.clone(),
        gone.clone(),
    );
    let call = Call {
        thread_id: thread_id.into(),
        send: Some(tokio::spawn(task)),
        _gone: Some(gone.drop_guard()),
    };
    match call.done().await {
        Some(done) => (done.text, done.is_error),
        None => (
            "Apple Mail stopped during this call. Look in the Sent mailbox before you try again."
                .into(),
            true,
        ),
    }
}

async fn run(
    rt: Arc<FondationRuntime>,
    settings: MailSettings,
    thread_id: String,
    args: Value,
    gone: CancellationToken,
) -> Done {
    let Some(bots) = rt.bots() else {
        return Done {
            text: super::mcp::NO_HELPER_TEXT.into(),
            is_error: true,
            allowed: false,
        };
    };
    let approver = CardApprover::new(Arc::clone(&rt), APPROVAL_WAIT, gone);
    let ctx = MailCtx {
        helper: bots.helper.as_ref(),
        settings: &settings,
        approver: &approver,
        thread_id: &thread_id,
    };
    let (text, is_error) = tools::call(&ctx, "mail_send", &args).await;
    Done {
        text,
        is_error,
        allowed: approver.allowed(),
    }
}
