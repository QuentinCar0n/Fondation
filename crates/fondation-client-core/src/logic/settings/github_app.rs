//! The "Sign in" row of the GitHub App (`GitHubAppSignIn.swift`). The daemon runs the whole
//! device code flow; no token reaches the app, and the sign-in ends on the machine even when the
//! app is closed.

use std::sync::{Mutex, MutexGuard};
use std::time::Duration;

use serde::Deserialize;
use serde_json::json;

use crate::logic::calls::{Answer, DaemonCalls};
use crate::logic::swift;

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
#[serde(rename_all = "camelCase")]
pub struct GitHubPrompt {
    pub user_code: String,
    pub verification_uri: String,
    pub expires_at: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct GitHubFailure {
    pub reason: String,
    pub detail: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct GitHubFallback {
    pub kind: String,
    pub detail: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
#[serde(rename_all = "camelCase")]
pub struct GitHubAppStatus {
    pub configured: bool,
    pub config_source: Option<String>,
    pub app_name: String,
    pub slug: String,
    pub client_id: String,
    pub host: String,
    pub install_url: Option<String>,
    pub revoke_url: String,
    pub verification_uri: String,
    pub signed_in: bool,
    pub login: Option<String>,
    pub pending: Option<GitHubPrompt>,
    pub last_failure: Option<GitHubFailure>,
    pub fallback: Option<GitHubFallback>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct GitHubAlert {
    pub title: String,
    pub message: String,
}

/// What the card and the row show.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct GitHubAppView {
    pub status: Option<GitHubAppStatus>,
    /// The code to type on github.com. Copy it when it appears after `sign_in`.
    pub prompt: Option<GitHubPrompt>,
    pub starting: bool,
    pub alert: Option<GitHubAlert>,
    /// Right label of the settings row.
    pub row_value: String,
    /// Right label of the card: the same, or `Not configured`.
    pub card_value: String,
    /// What GitHub requests use until the app is configured.
    pub fallback_text: String,
}

pub const NOT_CONFIGURED: &str = "GitHub App not configured";
const START_FAILED: &str = "Could not start the sign-in";
const UNREACHABLE: &str = "The server could not be reached.";
const REQUEST_FAILED: &str = "The request failed.";

#[derive(Default)]
struct State {
    status: Option<GitHubAppStatus>,
    prompt: Option<GitHubPrompt>,
    starting: bool,
    alert: Option<GitHubAlert>,
    /// Bumped by every new wait and by `cancel`: an older wait ends without touching the state.
    wait: u64,
}

impl State {
    fn alert(&mut self, title: &str, message: impl Into<String>) {
        self.alert = Some(GitHubAlert {
            title: title.into(),
            message: message.into(),
        });
    }

    fn row_value(&self) -> String {
        if self.status.as_ref().is_some_and(|s| s.signed_in) {
            "Signed in".into()
        } else if self.starting {
            "Starting…".into()
        } else if let Some(p) = &self.prompt {
            format!("Enter {}", p.user_code)
        } else {
            "Sign in".into()
        }
    }
}

/// The model behind the row. `sign_in` and `load` say when to run `wait`.
#[derive(Default)]
pub struct GitHubApp {
    state: Mutex<State>,
}

const TIMEOUT_MS: u64 = 60_000;

fn decode<T: for<'a> Deserialize<'a>>(a: &Answer) -> Option<T> {
    (a.status == 200)
        .then(|| serde_json::from_str(&a.body).ok())
        .flatten()
}

impl GitHubApp {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|p| p.into_inner())
    }

    pub fn view(&self) -> GitHubAppView {
        let s = self.state();
        let row_value = s.row_value();
        let configured = s.status.as_ref().is_none_or(|x| x.configured);
        let fallback = s.status.as_ref().and_then(|x| x.fallback.as_ref());
        GitHubAppView {
            card_value: if configured {
                row_value.clone()
            } else {
                "Not configured".into()
            },
            fallback_text: match fallback.map(|f| f.kind.as_str()) {
                Some("token") => "the personal token (GH_TOKEN)",
                Some("gh") => "the GitHub CLI login",
                _ => "no credential",
            }
            .into(),
            row_value,
            status: s.status.clone(),
            prompt: s.prompt.clone(),
            starting: s.starting,
            alert: s.alert.clone(),
        }
    }

    pub fn dismiss_alert(&self) {
        self.state().alert = None;
    }

    async fn take_status(&self, calls: &dyn DaemonCalls, method: &'static str, path: &str) -> bool {
        let answer = calls.call(method, path.into(), None, TIMEOUT_MS).await;
        match decode::<GitHubAppStatus>(&answer) {
            Some(s) => {
                self.state().status = Some(s);
                true
            }
            None => false,
        }
    }

    /// Reads the status. `true`: a sign-in started elsewhere (another device, or before a
    /// relaunch) is under way, run `wait`.
    pub async fn load(&self, calls: &dyn DaemonCalls) -> bool {
        if !self.take_status(calls, "GET", "/api/github-app").await {
            return false;
        }
        let mut s = self.state();
        let pending = s.status.as_ref().and_then(|x| x.pending.clone());
        if pending.is_some() && s.prompt.is_none() {
            s.prompt = pending;
            return true;
        }
        false
    }

    /// The setup guide, Markdown.
    pub async fn guide(&self, calls: &dyn DaemonCalls) -> Option<String> {
        let a = calls
            .call("GET", "/api/github-app/guide".into(), None, TIMEOUT_MS)
            .await;
        (a.status == 200).then_some(a.body)
    }

    /// `true`: a code is shown, copy it and run `wait`.
    pub async fn sign_in(&self, calls: &dyn DaemonCalls) -> bool {
        {
            let mut s = self.state();
            if s.starting || s.prompt.is_some() {
                return false;
            }
            s.starting = true;
        }
        // The caller may go away before the answer: "Starting…" must not stay.
        struct Starting<'a>(&'a GitHubApp);
        impl Drop for Starting<'_> {
            fn drop(&mut self) {
                self.0.state().starting = false;
            }
        }
        let starting = Starting(self);
        let a = calls
            .call("POST", "/api/github-app/sign-in".into(), None, 30_000)
            .await;
        drop(starting);
        let mut s = self.state();
        if a.status == 0 {
            s.alert(START_FAILED, UNREACHABLE);
            return false;
        }
        if let Some(p) = decode::<GitHubPrompt>(&a) {
            s.prompt = Some(p);
            return true;
        }
        let failure = serde_json::from_str::<GitHubFailure>(&a.body).ok();
        s.alert(
            START_FAILED,
            failure.map_or_else(|| REQUEST_FAILED.into(), |f| f.detail),
        );
        false
    }

    /// Follows the sign-in to its end, 25 s at a time.
    pub async fn wait(&self, calls: &dyn DaemonCalls) {
        let mine = {
            let mut s = self.state();
            s.wait += 1;
            s.wait
        };
        loop {
            {
                let s = self.state();
                if s.wait != mine || s.prompt.is_none() {
                    return;
                }
            }
            let body = json!({ "timeoutSecs": 25 }).to_string();
            let a = calls
                .call(
                    "POST",
                    "/api/github-app/sign-in/wait".into(),
                    Some(body),
                    40_000,
                )
                .await;
            if a.status == 0 {
                tokio::time::sleep(Duration::from_secs(2)).await;
                continue;
            }
            let pending = a.status == 200
                && swift::json_object(&a.body)
                    .is_some_and(|o| swift::str_of(&o, "status") == Some("pending"));
            {
                let mut s = self.state();
                if s.wait != mine {
                    return;
                }
                if pending {
                    continue;
                }
                s.prompt = None;
                if a.status != 200
                    && let Ok(f) = serde_json::from_str::<GitHubFailure>(&a.body)
                    && f.reason != "cancelled"
                {
                    s.alert("Sign-in did not finish", f.detail);
                }
            }
            self.take_status(calls, "GET", "/api/github-app").await;
            return;
        }
    }

    pub async fn cancel(&self, calls: &dyn DaemonCalls) {
        {
            let mut s = self.state();
            s.wait += 1;
            s.prompt = None;
        }
        self.take_status(calls, "POST", "/api/github-app/sign-in/cancel")
            .await;
    }

    pub async fn sign_out(&self, calls: &dyn DaemonCalls) {
        self.take_status(calls, "POST", "/api/github-app/sign-out")
            .await;
    }

    /// Saves the app's identity on the machine. `None` on success, else the text to show.
    pub async fn save_config(
        &self,
        calls: &dyn DaemonCalls,
        client_id: &str,
        slug: &str,
        app_name: &str,
    ) -> Option<String> {
        let body = json!({ "clientId": client_id, "slug": slug, "appName": app_name });
        let a = calls
            .call(
                "PUT",
                "/api/github-app/config".into(),
                Some(body.to_string()),
                TIMEOUT_MS,
            )
            .await;
        if a.status == 0 {
            return Some(UNREACHABLE.into());
        }
        if let Some(s) = decode::<GitHubAppStatus>(&a) {
            self.state().status = Some(s);
            return None;
        }
        Some(
            swift::json_object(&a.body)
                .and_then(|o| swift::str_of(&o, "error").map(Into::into))
                .unwrap_or_else(|| REQUEST_FAILED.into()),
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::logic::calls::testing::Script;

    const PROMPT: &str = r#"{"userCode":"ABCD-1234","verificationUri":"https://github.com/login/device","expiresAt":1}"#;

    fn status(signed_in: bool, pending: &str) -> String {
        format!(
            r#"{{"configured":true,"configSource":"file","appName":"Fondation for GitHub","slug":"fondation-for-github","clientId":"Iv23x",
         "host":"github.com","installUrl":"https://github.com/apps/fondation-for-github/installations/new",
         "revokeUrl":"https://github.com/settings/apps/authorizations","verificationUri":"https://github.com/login/device",
         "guidePath":"docs/github-app.md","signedIn":{signed_in},"login":"octo","accessTokenExpiresAt":null,"pending":{pending},"lastFailure":null,
         "fallback":{{"kind":"gh","detail":"GitHub CLI login"}}}}"#
        )
    }

    #[test]
    fn row_value_is_stable() {
        let m = GitHubApp::default();
        let row = || m.view().row_value;
        assert_eq!(row(), "Sign in");
        m.state().starting = true;
        assert_eq!(row(), "Starting…");
        m.state().starting = false;
        m.state().prompt = serde_json::from_str(PROMPT).ok();
        assert_eq!(row(), "Enter ABCD-1234");
        m.state().status = serde_json::from_str(&status(true, "null")).ok();
        assert_eq!(row(), "Signed in");
        let v = m.view();
        assert_eq!(v.fallback_text, "the GitHub CLI login");
        assert_eq!(
            v.status.unwrap().install_url.as_deref(),
            Some("https://github.com/apps/fondation-for-github/installations/new")
        );
    }

    #[tokio::test(start_paused = true)]
    async fn sign_in_waits_until_the_daemon_ends_it() {
        let m = GitHubApp::default();
        let calls = Script::new([
            ("POST /api/github-app/sign-in", 200, PROMPT.to_string()),
            (
                "POST /api/github-app/sign-in/wait",
                200,
                r#"{"status":"pending"}"#.into(),
            ),
            ("POST /api/github-app/sign-in/wait", 0, String::new()),
            (
                "POST /api/github-app/sign-in/wait",
                200,
                r#"{"status":"signedIn"}"#.into(),
            ),
            ("GET /api/github-app", 200, status(true, "null")),
        ]);
        assert!(m.sign_in(&calls).await);
        // A second tap does nothing while the code is shown.
        assert!(!m.sign_in(&calls).await);
        m.wait(&calls).await;
        assert_eq!(m.view().row_value, "Signed in");
        assert_eq!((m.view().prompt, m.view().alert), (None, None));
        calls.done();
    }

    /// The screen closes before the answer: the next tap starts again.
    #[tokio::test]
    async fn a_sign_in_whose_caller_goes_away_is_not_starting_for_ever() {
        let m = GitHubApp::default();
        let calls = Script::new([("POST /api/github-app/sign-in", 0, String::new())]);
        assert!(futures_util::FutureExt::now_or_never(m.sign_in(&calls)).is_none());
        assert!(!m.view().starting);
    }

    #[tokio::test]
    async fn failures_say_why() {
        let m = GitHubApp::default();
        let start = |code, body: &str| {
            Script::new([("POST /api/github-app/sign-in", code, body.to_string())])
        };
        let message = || m.view().alert.unwrap().message;
        m.sign_in(&start(0, "")).await;
        assert_eq!(message(), "The server could not be reached.");
        m.sign_in(&start(500, "x")).await;
        assert_eq!(message(), "The request failed.");
        m.sign_in(&start(409, r#"{"reason":"config","detail":"No app."}"#))
            .await;
        assert_eq!(message(), "No app.");
        assert_eq!(m.view().alert.unwrap().title, "Could not start the sign-in");
        m.dismiss_alert();

        for (reason, shown) in [("cancelled", None), ("expired", Some("Too late."))] {
            let calls = Script::new([
                ("GET /api/github-app", 200, status(false, PROMPT)),
                (
                    "POST /api/github-app/sign-in/wait",
                    410,
                    format!(r#"{{"reason":"{reason}","detail":"Too late."}}"#),
                ),
                ("GET /api/github-app", 200, status(false, "null")),
            ]);
            // A sign-in begun elsewhere is taken over.
            assert!(m.load(&calls).await);
            m.wait(&calls).await;
            assert_eq!(m.view().alert.map(|a| a.message).as_deref(), shown);
            assert_eq!(m.view().row_value, "Sign in");
        }
    }

    #[tokio::test]
    async fn config_errors_come_back_as_text() {
        let m = GitHubApp::default();
        let put = |code, body: &str| {
            Script::new([("PUT /api/github-app/config", code, body.to_string())])
        };
        let save = async |c: &Script| m.save_config(c, "id", "slug", "name").await;
        assert_eq!(
            save(&put(0, "")).await.as_deref(),
            Some("The server could not be reached.")
        );
        assert_eq!(
            save(&put(400, r#"{"error":"Bad slug"}"#)).await.as_deref(),
            Some("Bad slug")
        );
        assert_eq!(
            save(&put(500, "")).await.as_deref(),
            Some("The request failed.")
        );
        assert_eq!(save(&put(200, &status(false, "null"))).await, None);
        assert!(m.view().status.is_some());
    }
}
