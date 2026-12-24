//! Saved logins in the driven browser.
//!
//! When a page asks for a password and the agent drives the tab, Fondation looks in the password
//! managers (`fondation_runtime::secrets`) before it shows the "Password needed" card. The user
//! approves the use, Fondation types the login, and the agent only reads the state in
//! `preview_status`. The card stays for a login no manager has.

use std::collections::HashMap;
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant};

use fondation_browser::Page;
use fondation_browser::page::{DialogInfo, InterventionInfo};
use fondation_runtime::secrets::{
    Destination, Outcome, SecretValue, Site, ThreadApprover, WantedField, thread_ask,
};
use parking_lot::Mutex;
use serde_json::{Value, json};
use tokio::sync::mpsc;

use crate::FondationRuntime;
use crate::preview_browser::Session;
use crate::preview_control;

mod steps;
mod typed;
use steps::{Back, Next, Step, Steps};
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
    fondation_runtime::secrets::note_given(value);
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

/// Decides, for the watcher of a tab, whether the page's password is the user's to type.
pub(crate) struct Logins {
    rt: Arc<FondationRuntime>,
    session: Arc<Session>,
    steps: Steps,
    /// The key of the sign-in dialog that is open.
    dialog: Option<String>,
    done_tx: mpsc::UnboundedSender<(String, Step)>,
    done: mpsc::UnboundedReceiver<(String, Step)>,
}

impl Logins {
    pub fn new(rt: Arc<FondationRuntime>, session: Arc<Session>) -> Self {
        let (done_tx, done) = mpsc::unbounded_channel();
        Self {
            rt,
            session,
            steps: Steps::default(),
            dialog: None,
            done_tx,
            done,
        }
    }

    /// Ends when a sign-in settled: the watcher looks at the card again. Safe to drop.
    pub async fn settled(&mut self) {
        // The sender lives in `self`: this never ends for another reason.
        if let Some((key, step)) = self.done.recv().await {
            self.steps.settle(key, step);
        }
    }

    /// The page said what it needs.
    pub fn page_needs(&mut self, i: &InterventionInfo, url: &str) {
        if i.reasons.iter().any(|r| r == "password") {
            let back = Back {
                anew: i.loaded || i.submitted,
                opened: i.opened,
            };
            self.asks(url, back, None);
        } else if self.steps.free(Instant::now())
            && let Some(t) = tabs().lock().get_mut(&self.session.tab_id)
        {
            t.login = Value::Null;
        }
    }

    /// A dialog opened or closed. The page itself can ask for a user name and a password in one.
    pub fn dialog(&mut self, d: Option<&DialogInfo>) {
        self.dialog = None;
        if let Some(d) = d
            && let Some(origin) = &d.page_origin
        {
            // Each dialog of a site is a new request: the site refused what the last one got.
            let back = Back {
                anew: true,
                opened: false,
            };
            self.dialog = self.asks(origin, back, Some(d.dialog_id.clone()));
        }
    }

    /// Returns the key of the step. `dialog`: the id of the sign-in dialog, else the page has a form.
    fn asks(&mut self, url: &str, back: Back, dialog: Option<String>) -> Option<String> {
        let tab = self.session.tab_id.as_str();
        let site = Site::parse(url)?;
        if preview_control::control_of(tab).controller == "viewer" {
            return None;
        }
        tabs().lock().entry(tab.into()).or_default();
        if !site.secure() {
            say(
                tab,
                "by_hand",
                "The page is not HTTPS, so Fondation doesn't type a saved password there. The user signs in on the page.",
            );
            return None;
        }
        let key = step_key(site.key(), dialog.is_some());
        match self.steps.asks(&key, back, Instant::now()) {
            Next::Keep => {}
            Next::Refused => say(
                tab,
                "by_hand",
                "The site did not accept the saved login. The user signs in on the page, and can correct the saved item.",
            ),
            Next::Look => {
                let (rt, session, done) = (
                    Arc::clone(&self.rt),
                    Arc::clone(&self.session),
                    self.done_tx.clone(),
                );
                let key = key.clone();
                tokio::spawn(async move {
                    let step = match dialog {
                        Some(id) => answer_dialog(&rt, &session, site, &id).await,
                        None => sign_in(&rt, &session, site).await,
                    };
                    let _ = done.send((key, step));
                });
            }
        }
        Some(key)
    }

    /// The reasons of the "This website needs you" card, from what the page asks for.
    pub fn reasons(&self, reasons: Vec<String>, url: &str, dialog_open: bool) -> Vec<String> {
        let site = Site::parse(url);
        let form = site.and_then(|s| self.steps.get(&step_key(s.key(), false)));
        let dialog = self.dialog.as_ref().and_then(|key| self.steps.get(key));
        card_reasons(reasons, form, dialog_open.then_some(dialog))
    }
}

/// `form`, `dialog`: the step of the sign-in form, and of the dialog when one is open.
fn card_reasons(
    mut reasons: Vec<String>,
    form: Option<Step>,
    dialog: Option<Option<Step>>,
) -> Vec<String> {
    let asks = reasons.iter().any(|r| r == "password");
    if asks && !by_hand(form) {
        reasons.retain(|r| r != "password");
    }
    if dialog.is_some_and(by_hand) {
        reasons.push("dialog".into());
    }
    if asks && form == Some(Step::InManager) || dialog == Some(Some(Step::InManager)) {
        reasons.push(ONEPASS.into());
    }
    reasons
}

/// The reason that says where the login is: OnePass is the only manager that delivers by itself.
const ONEPASS: &str = "onepass";

fn step_key(site: &str, dialog: bool) -> String {
    format!("{}{site}", if dialog { "dialog:" } else { "" })
}

/// A person has to sign in.
fn by_hand(step: Option<Step>) -> bool {
    matches!(
        step,
        None | Some(Step::ByHand | Step::NotAccepted | Step::InManager)
    )
}

fn say(tab_id: &str, state: &str, note: &str) {
    if let Some(t) = tabs().lock().get_mut(tab_id) {
        t.login = json!({ "state": state, "note": note });
    }
}

/// Types the saved login into the form of the page.
async fn sign_in(rt: &Arc<FondationRuntime>, s: &Session, site: Site) -> Step {
    let tab = s.tab_id.as_str();
    // A form that creates an account, or changes a password, is not a sign-in.
    let form = match s.page.login_form().await {
        Ok(Some(f)) if Site::parse(&f.origin).is_some_and(|now| now.same_as(&site)) => f,
        _ => {
            say(
                tab,
                "by_hand",
                "Fondation did not look for a saved login: the page has no single sign-in form (a new password, several forms, or a form in a frame of another site). The user signs in on the page.",
            );
            return Step::ByHand;
        }
    };
    let (username, password) = match saved_login(rt, s, site, form.username).await {
        Ok(login) => login,
        Err(step) => return step,
    };
    let username = username.as_ref().map(SecretValue::expose);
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

/// Answers the sign-in dialog `id` with the saved login.
async fn answer_dialog(rt: &Arc<FondationRuntime>, s: &Session, site: Site, id: &str) -> Step {
    let (username, password) = match saved_login(rt, s, site, true).await {
        Ok(login) => login,
        Err(step) => return step,
    };
    let open = s
        .page
        .state
        .lock()
        .dialog
        .as_ref()
        .map(|d| d.dialog_id.clone());
    let answered = open.as_deref() == Some(id)
        && s.page
            .dialog(
                true,
                None,
                username.as_ref().map(SecretValue::expose),
                Some(password.expose()),
            )
            .await
            .is_ok();
    if answered {
        tracing::info!(tab_id = %s.tab_id, "browser_login_dialog_answered");
        say(
            &s.tab_id,
            "filled",
            "The saved login answered the sign-in dialog. Read the page.",
        );
        Step::Filled
    } else {
        say(
            &s.tab_id,
            "form_changed",
            "The sign-in dialog closed before the login was typed. Open the page again.",
        );
        Step::Stopped
    }
}

/// The user name and the password of the approved item, or the step when there is none.
async fn saved_login(
    rt: &Arc<FondationRuntime>,
    s: &Session,
    site: Site,
    username: bool,
) -> Result<(Option<SecretValue>, SecretValue), Step> {
    let say = |state: &str, note: &str| say(&s.tab_id, state, note);
    say(
        "asking",
        "Fondation is asking the user to approve a saved login for this page. Wait and call preview_status again. Don't type a password and don't ask for one.",
    );
    let mut fields = vec![WantedField::new("password", "Password", true)];
    if username {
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
        Outcome::Approved { mut values, .. } => {
            let Some(password) = values.remove("password") else {
                say(
                    "by_hand",
                    "The saved item has no password. The user signs in on the page.",
                );
                return Err(Step::ByHand);
            };
            note_typed(&s.tab_id, password.expose());
            Ok((values.remove("username"), password))
        }
        Outcome::Refused => {
            say(
                "declined",
                "The user refused the use of the saved login. Don't ask again in this turn; say what's blocked and go on without it.",
            );
            Err(Step::Stopped)
        }
        Outcome::TimedOut => {
            say(
                "timed_out",
                "Nobody answered in time. Say what's blocked and go on without it.",
            );
            Err(Step::Stopped)
        }
        Outcome::InManager { .. } => {
            say(
                "use_manager",
                "The login is saved in OnePass, and OnePass can't fill this page. The user signs in on the page. Don't read the password with the OnePass tools, and don't ask for it in the chat.",
            );
            Err(Step::InManager)
        }
        Outcome::Unavailable { source, .. } => {
            say(
                "source_unavailable",
                &format!(
                    "{source} can't answer now, so the login may be saved there. Tell the user: they can unlock it, then you open the page again, or they take control of the page and sign in."
                ),
            );
            Err(Step::Stopped)
        }
        Outcome::NotFound
        | Outcome::NotSecure
        | Outcome::TypeIt
        | Outcome::ChooseItem { .. }
        | Outcome::OtherSite { .. } => {
            say(
                "by_hand",
                "No saved login for this page. The user signs in on the page.",
            );
            Err(Step::ByHand)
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

    #[test]
    fn the_card_calls_a_person_only_when_one_is_needed() {
        let card = |step| card_reasons(vec!["captcha".into(), "password".into()], step, None);
        for step in [Step::Asking, Step::Filled, Step::Stopped] {
            assert_eq!(card(Some(step)), ["captcha"], "{step:?}");
        }
        for step in [None, Some(Step::ByHand), Some(Step::NotAccepted)] {
            assert_eq!(card(step), ["captcha", "password"], "{step:?}");
        }
        // The card says where the login is.
        assert_eq!(
            card(Some(Step::InManager)),
            ["captcha", "password", "onepass"]
        );
        let dialog = |step| card_reasons(vec![], None, Some(step));
        assert_eq!(dialog(None), ["dialog"]);
        assert!(dialog(Some(Step::Asking)).is_empty());
        assert_eq!(dialog(Some(Step::NotAccepted)), ["dialog"]);
        assert_eq!(dialog(Some(Step::InManager)), ["dialog", "onepass"]);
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
