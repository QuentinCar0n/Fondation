//! Saved logins in the driven browser.
//!
//! When a page asks for a password and the agent drives the tab, Fondation looks in the password
//! managers (`fondation_runtime::secrets`) before it shows the "Password needed" card. The user
//! approves the use, Fondation types the login, and the agent only reads the state in
//! `preview_status`. The card stays for a login no manager has.

use std::collections::HashMap;
use std::sync::{Arc, OnceLock};
use std::time::Duration;

use fondation_browser::Page;
use fondation_runtime::secrets::{
    Destination, Outcome, SecretValue, Site, ThreadApprover, WantedField, thread_ask,
};
use parking_lot::Mutex;
use serde_json::{Value, json};
use tokio::sync::mpsc;

use crate::FondationRuntime;
use crate::preview_browser::Session;
use crate::preview_control;

mod typed;
use typed::Typed;

const WAIT: Duration = Duration::from_secs(600);
/// Shorter values would hide ordinary words of a page.
const MIN_HIDDEN: usize = 4;

/// What one tab knows about its sign-in pages.
#[derive(Default)]
struct Tab {
    login: Value,
    /// Secrets typed in this tab, hidden in what the tools return. In memory only.
    typed: Vec<Typed>,
}

fn tabs() -> &'static Mutex<HashMap<String, Tab>> {
    static T: OnceLock<Mutex<HashMap<String, Tab>>> = OnceLock::new();
    T.get_or_init(|| Mutex::new(HashMap::new()))
}

pub(crate) fn forget(tab_id: &str) {
    tabs().lock().remove(tab_id);
}

/// Hides `value` in every later tool result of this tab.
pub(crate) fn note_typed(tab_id: &str, value: &str) {
    if value.chars().count() < MIN_HIDDEN {
        return;
    }
    let mut tabs = tabs().lock();
    let typed = &mut tabs.entry(tab_id.into()).or_default().typed;
    if !typed.iter().any(|t| t.is(value)) {
        typed.push(Typed::new(value));
    }
}

fn typed_in(tabs: &HashMap<String, Tab>) -> Vec<&Typed> {
    tabs.values().flat_map(|t| &t.typed).collect()
}

/// The address and the title of a page for its card, the tab list and the stored events. A form
/// can put what was typed in the address of the next page.
pub(crate) fn shown(url: &str, title: &str) -> (String, String) {
    let tabs = tabs().lock();
    let typed = typed_in(&tabs);
    (
        typed::address(&typed, url),
        typed::hide(&typed, title).into_owned(),
    )
}

/// `v` without the secrets typed in the tabs.
pub(crate) fn hidden(mut v: Value) -> Value {
    let tabs = tabs().lock();
    typed::hide_in(&typed_in(&tabs), &mut v);
    v
}

/// The result of a tool without the secrets typed in its tab, and with the state of the
/// sign-in. A page can show a typed secret, and an agent can read a field with a script.
pub(crate) fn clean(result: Result<Value, String>) -> Result<Value, String> {
    let tabs = tabs().lock();
    let typed = typed_in(&tabs);
    match result {
        Ok(mut v) => {
            typed::hide_in(&typed, &mut v);
            if let Some(login) = v["tabId"]
                .as_str()
                .and_then(|id| tabs.get(id))
                .map(|t| t.login.clone())
                .filter(|l| !l.is_null())
            {
                v["login"] = login;
            }
            Ok(v)
        }
        Err(e) => Err(typed::hide(&typed, &e).into_owned()),
    }
}

/// The address of the page a secret is about to be typed into.
pub(crate) async fn page_address(page: &Page) -> Result<String, String> {
    let v = page.evaluate("location.href", false).await?;
    Ok(v.as_str().unwrap_or_default().to_string())
}

/// Where the sign-in of one site stands.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Step {
    /// Looking in the managers, or waiting for the approval.
    Asking,
    Filled,
    /// The user said no, or nobody answered: no card, and the next page asks again.
    Stopped,
    /// A person has to sign in: the usual card.
    ByHand,
}

/// Decides, for the watcher of a tab, whether the page's password is the user's to type.
pub(crate) struct Logins {
    rt: Arc<FondationRuntime>,
    session: Arc<Session>,
    steps: HashMap<String, Step>,
    done_tx: mpsc::UnboundedSender<(String, Step)>,
    done: mpsc::UnboundedReceiver<(String, Step)>,
}

impl Logins {
    pub fn new(rt: Arc<FondationRuntime>, session: Arc<Session>) -> Self {
        let (done_tx, done) = mpsc::unbounded_channel();
        Self {
            rt,
            session,
            steps: HashMap::new(),
            done_tx,
            done,
        }
    }

    /// Ends when a sign-in settled: the watcher looks at the card again. Safe to drop.
    pub async fn settled(&mut self) {
        // The sender lives in `self`: this never ends for another reason.
        if let Some((site, step)) = self.done.recv().await {
            self.steps.insert(site, step);
        }
    }

    /// The page just said that it asks for a password.
    pub fn page_asks(&mut self, url: &str) {
        let Some(site) = Site::parse(url).filter(Site::secure) else {
            return;
        };
        if preview_control::control_of(&self.session.tab_id).controller == "viewer" {
            return;
        }
        match self.steps.get(site.key()) {
            Some(Step::Asking | Step::ByHand) => return,
            // The site asks again after the saved login: it was not accepted.
            Some(Step::Filled) => {
                self.steps.insert(site.key().into(), Step::ByHand);
                return;
            }
            Some(Step::Stopped) | None => {}
        }
        self.steps.insert(site.key().into(), Step::Asking);
        let (rt, session, done) = (
            Arc::clone(&self.rt),
            Arc::clone(&self.session),
            self.done_tx.clone(),
        );
        tokio::spawn(async move {
            let key = site.key().to_string();
            let step = sign_in(&rt, &session, site).await;
            let _ = done.send((key, step));
        });
    }

    /// Whether the "Password needed" card shows for this page.
    pub fn by_hand(&self, url: &str) -> bool {
        Site::parse(url)
            .and_then(|s| self.steps.get(s.key()).copied())
            .is_none_or(|s| s == Step::ByHand)
    }
}

fn say(tab_id: &str, state: &str, note: &str) {
    if let Some(t) = tabs().lock().get_mut(tab_id) {
        t.login = json!({ "state": state, "note": note });
    }
}

async fn sign_in(rt: &Arc<FondationRuntime>, s: &Session, site: Site) -> Step {
    let tab = s.tab_id.as_str();
    tabs().lock().entry(tab.into()).or_default();
    // A form that creates an account, or changes a password, is not a sign-in.
    let form = match s.page.login_form().await {
        Ok(Some(f)) => f,
        _ => return Step::ByHand,
    };
    if !Site::parse(&form.origin).is_some_and(|now| now.same_as(&site)) {
        return Step::ByHand;
    }
    say(
        tab,
        "asking",
        "Fondation is asking the user to approve a saved login for this page. Wait and call preview_status again. Don't type a password and don't ask for one.",
    );
    let mut fields = vec![WantedField::new("password", "Password", true)];
    if form.username {
        fields.insert(0, WantedField::new("username", "User name", false));
    }
    let ask = thread_ask(
        rt.core(),
        &s.thread_id,
        vec![site.key().to_string(), site.host.clone()],
        Some(site.clone()),
        fields,
        Destination::Page(site),
        WAIT,
    );
    // No tool call waits for the answer: the agent can end its turn, and the user answers later.
    let approver = ThreadApprover {
        rt: Arc::clone(rt.core()),
        thread_id: s.thread_id.clone(),
        standalone: true,
    };
    match rt.secrets.resolve(&ask, &approver).await {
        Outcome::Approved { values, .. } => {
            let Some(password) = values.get("password") else {
                say(
                    tab,
                    "by_hand",
                    "The saved item has no password. The user signs in on the page.",
                );
                return Step::ByHand;
            };
            note_typed(tab, password.expose());
            let username = values.get("username").map(SecretValue::expose);
            match s.page.fill_login(&form, username, password.expose()).await {
                Ok(()) => {
                    tracing::info!(tab_id = %s.tab_id, "browser_login_filled");
                    say(
                        tab,
                        "filled",
                        "The saved login is in the form. Submit the form.",
                    );
                    Step::Filled
                }
                Err(_) => {
                    tracing::info!(tab_id = %s.tab_id, "browser_login_form_gone");
                    say(
                        tab,
                        "form_changed",
                        "The page changed before the login was typed. Open the sign-in page again.",
                    );
                    Step::Stopped
                }
            }
        }
        Outcome::Refused => {
            say(
                tab,
                "declined",
                "The user refused the use of the saved login. Don't ask again in this turn; say what's blocked and go on without it.",
            );
            Step::Stopped
        }
        Outcome::TimedOut => {
            say(
                tab,
                "timed_out",
                "Nobody answered in time. Say what's blocked and go on without it.",
            );
            Step::Stopped
        }
        Outcome::InManager { server, .. } => {
            say(
                tab,
                "use_manager",
                &format!(
                    "The login is saved in a manager that approves and delivers by itself. Look at the {server} MCP tools, or let the user sign in on the page."
                ),
            );
            Step::ByHand
        }
        Outcome::Unavailable { source, .. } => {
            say(
                tab,
                "source_unavailable",
                &format!(
                    "{source} can't answer now, so the login may be saved there. The user can unlock it, or sign in on the page."
                ),
            );
            Step::ByHand
        }
        Outcome::NotFound
        | Outcome::NotSecure
        | Outcome::TypeIt
        | Outcome::ChooseItem { .. }
        | Outcome::OtherSite { .. } => {
            say(
                tab,
                "by_hand",
                "No saved login for this page. The user signs in on the page.",
            );
            Step::ByHand
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn typed_secrets_leave_every_tool_result() {
        note_typed("tab_clean", "fake-typed-secret");
        note_typed("tab_clean", "abc");
        say("tab_clean", "filled", "Submit the form.");
        let out = clean(Ok(json!({
            "tabId": "tab_clean",
            "tree": [{ "value": "fake-typed-secret" }],
            "visibleText": "Hello fake-typed-secret, abc"
        })))
        .unwrap();
        assert_eq!(out["tree"][0]["value"], "••••");
        assert_eq!(out["visibleText"], "Hello ••••, abc");
        assert_eq!(out["login"]["state"], "filled");
        assert_eq!(
            clean(Err("threw fake-typed-secret".into())).unwrap_err(),
            "threw ••••"
        );
        forget("tab_clean");
        assert!(clean(Ok(json!({ "tabId": "tab_clean" }))).unwrap()["login"].is_null());
    }

    /// A form with the GET method puts what was typed in the address of the next page.
    #[test]
    fn an_address_with_a_typed_secret_is_shown_without_it() {
        note_typed("tab_address", "fake pass+1&2");
        let url = "https://a.test/in?user=q&pass=fake+pass%2B1%262";
        assert_eq!(
            shown(url, &format!("Loading {url}")),
            (
                "https://a.test/in".into(),
                "Loading https://a.test/in?user=q&pass=••••".into()
            )
        );
        let network = json!([{ "method": "GET", "url": url, "status": 200 }]);
        let out = clean(Ok(json!({ "url": url, "network": network }))).unwrap();
        let masked = "https://a.test/in?user=q&pass=••••";
        assert_eq!(out["url"], masked);
        assert_eq!(out["network"][0]["url"], masked);
        assert_eq!(hidden(json!({ "url": url }))["url"], masked);
        forget("tab_address");
    }
}
