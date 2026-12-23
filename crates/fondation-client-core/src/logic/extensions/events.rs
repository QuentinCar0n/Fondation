//! The live events of the extensions, and what they want the user to see
//! (`FondationAPI+Extensions.swift`, `ExtensionStore.swift`, `ExtensionNotices.swift`,
//! `ProviderHookStatus.swift`).

use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard};

use serde::Deserialize;
use serde_json::json;

use super::catalog::ExtensionCatalog;
use crate::logic::notices::app_notice::{AppNotice, AppNoticeKind};
use crate::logic::plan::{CallPlan, is_ok, segment};
use crate::logic::swift::{self, str_of};

/// What an event the core does not handle asks for.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ExtensionEvent {
    /// Read `extensions_plan` again.
    pub reload: bool,
    /// Give it to `ExtensionNotices.event`.
    pub notice: bool,
    /// Among `stores`, the extensions that get it: those that are on.
    pub stores: Vec<String>,
}

/// `stores`: the extensions the app keeps something for. When the machine changes, each of them
/// forgets what it holds.
#[uniffi::export]
pub fn extension_event(
    json: String,
    stores: Vec<String>,
    catalog: &ExtensionCatalog,
) -> ExtensionEvent {
    let o = swift::json_object(&json).unwrap_or_default();
    let ty = str_of(&o, "type").unwrap_or("");
    ExtensionEvent {
        reload: ty.starts_with("extension.") || ty.starts_with("extensions."),
        notice: ty == "extension.notice",
        stores: stores
            .into_iter()
            .filter(|id| catalog.enabled(id))
            .collect(),
    }
}

// ---- Notices ----

/// For `AppNoticeCenter`: post it (its actions run), or withdraw it.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum ExtensionNoticeStep {
    Post {
        notice: AppNotice,
    },
    /// Answered on another device.
    Withdraw {
        notice_id: String,
    },
}

/// What the machine said of an answer.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ExtensionAnswer {
    Done,
    /// The request is gone: the notice shows it as expired.
    Expired,
    Failed,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
struct Request {
    request_id: String,
    extension_id: String,
    title: Option<String>,
    detail: Option<String>,
    created_at_ms: Option<i64>,
}

const APPROVAL: &str = "extension-approval:";

fn approval_id(request_id: &str) -> String {
    format!("{APPROVAL}{request_id}")
}

fn approval_notice(r: &Request, name: String, now_ms: i64) -> AppNotice {
    let title = match swift::trim(r.title.as_deref().unwrap_or("")) {
        "" => format!("{name} needs your OK"),
        title => title.into(),
    };
    let at = r.created_at_ms.filter(|t| *t > 0).unwrap_or(now_ms);
    AppNotice {
        body: r.detail.clone().unwrap_or_default(),
        source: Some(name),
        ..AppNotice::new(
            approval_id(&r.request_id),
            AppNoticeKind::ExtensionApproval,
            title,
            at,
        )
    }
}

fn stopped_notice(extension_id: &str, name: String, message: &str, now_ms: i64) -> AppNotice {
    AppNotice {
        body: match swift::trim(message) {
            "" => {
                "It stopped after crashing several times. Turn it on again in Settings > Extensions."
            }
            message => message,
        }
        .into(),
        source: Some(name.clone()),
        ..AppNotice::new(
            format!("extension-tripped:{extension_id}"),
            AppNoticeKind::ExtensionStopped,
            format!("{name} stopped"),
            now_ms,
        )
    }
}

/// The requests of the extensions that show as notices, and the extension of each.
#[derive(Default, uniffi::Object)]
pub struct ExtensionNotices {
    posted: Mutex<HashMap<String, String>>,
}

impl ExtensionNotices {
    fn lock(&self) -> MutexGuard<'_, HashMap<String, String>> {
        self.posted.lock().unwrap_or_else(|p| p.into_inner())
    }

    fn post(&self, r: Request, catalog: &ExtensionCatalog, now_ms: i64) -> ExtensionNoticeStep {
        let notice = approval_notice(&r, catalog.name(&r.extension_id), now_ms);
        self.lock().insert(r.request_id, r.extension_id);
        ExtensionNoticeStep::Post { notice }
    }
}

#[uniffi::export]
impl ExtensionNotices {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::default()
    }

    /// An event `extension.notice`.
    pub fn event(
        &self,
        json: String,
        catalog: &ExtensionCatalog,
        now_ms: i64,
    ) -> Option<ExtensionNoticeStep> {
        #[derive(Deserialize)]
        struct Event {
            extension_id: String,
            source: String,
            message: Option<String>,
            request_id: Option<String>,
            detail: Option<String>,
        }
        let e: Event = serde_json::from_str(&json).ok()?;
        match e.source.as_str() {
            "extension_tripped" => {
                let name = catalog.name(&e.extension_id);
                let message = e.message.unwrap_or_default();
                Some(ExtensionNoticeStep::Post {
                    notice: stopped_notice(&e.extension_id, name, &message, now_ms),
                })
            }
            "approval_request" => {
                let request = Request {
                    request_id: e.request_id?,
                    extension_id: e.extension_id,
                    title: e.message,
                    detail: e.detail,
                    created_at_ms: None,
                };
                Some(self.post(request, catalog, now_ms))
            }
            "approval_resolved" => {
                let request_id = e.request_id?;
                self.lock().remove(&request_id);
                Some(ExtensionNoticeStep::Withdraw {
                    notice_id: approval_id(&request_id),
                })
            }
            _ => None,
        }
    }

    /// The answer of `extension_requests_plan`, at each connection: what waits now, and what was
    /// answered elsewhere since. An older machine has no such route: nothing.
    pub fn pending(
        &self,
        status: u16,
        body: String,
        catalog: &ExtensionCatalog,
        now_ms: i64,
    ) -> Vec<ExtensionNoticeStep> {
        #[derive(Deserialize)]
        struct Listed {
            approvals: Vec<Request>,
        }
        let list = (status == 200).then(|| serde_json::from_str::<Listed>(&body).ok());
        let Some(list) = list.flatten() else {
            return vec![];
        };
        let list = list.approvals;
        let mut steps = Vec::new();
        self.lock().retain(|id, _| {
            let waits = list.iter().any(|r| r.request_id == *id);
            if !waits {
                steps.push(ExtensionNoticeStep::Withdraw {
                    notice_id: approval_id(id),
                });
            }
            waits
        });
        steps.extend(list.into_iter().map(|r| self.post(r, catalog, now_ms)));
        steps
    }

    /// The call for the action `approve` or `deny` of a notice. None: another action, or a notice
    /// that is not of an extension.
    pub fn answer_plan(&self, notice_id: String, action: String) -> Option<CallPlan> {
        let approved = match action.as_str() {
            "approve" => true,
            "deny" => false,
            _ => return None,
        };
        let request = notice_id.strip_prefix(APPROVAL)?;
        let extension = self.lock().get(request)?.clone();
        let route = format!(
            "/api/extensions/{}/approvals/{}",
            segment(&extension),
            segment(request)
        );
        Some(CallPlan::post(route, json!({ "approved": approved })))
    }

    /// Its answer. `Expired`: withdraw the notice as expired.
    pub fn answered(&self, notice_id: String, status: u16) -> ExtensionAnswer {
        match status {
            404 => {
                let request = notice_id.strip_prefix(APPROVAL).unwrap_or("");
                self.lock().remove(request);
                ExtensionAnswer::Expired
            }
            s if is_ok(s) => ExtensionAnswer::Done,
            _ => ExtensionAnswer::Failed,
        }
    }
}

#[uniffi::export]
pub fn extension_requests_plan() -> CallPlan {
    CallPlan::get("/api/extensions/approvals")
}

// ---- Hooks ----

#[uniffi::export]
pub fn provider_status_plan(thread_id: String) -> CallPlan {
    CallPlan::get(format!(
        "/api/threads/{}/extension-statuses",
        segment(&thread_id)
    ))
}

/// The Claude hook that runs now, "Running Stop hook", from the answer of `provider_status_plan`.
/// The Working row does not spell it out: it says the turn is busy already.
#[uniffi::export]
pub fn provider_hook_text(json: String) -> Option<String> {
    #[derive(Deserialize)]
    struct Status {
        key: String,
        text: String,
    }
    let all: Vec<Status> = serde_json::from_str(&json).ok()?;
    let hook = |s: &Status| s.key == "claude_hook" && !s.text.is_empty();
    all.into_iter().find(hook).map(|s| s.text)
}
