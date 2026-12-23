//! A sign-in this app started, and the links that end it (`AccountPendingSignIn.swift`,
//! `AccountStore.authLinkAction`). A link can come from anywhere: it acts only when it answers a
//! sign-in under way, and never over an active session.

use serde::{Deserialize, Serialize};
use serde_json::json;

use crate::logic::percent::decode_or_raw;
use crate::logic::state::{DeviceState, StateError};

const KEY: &str = "fondation.account.pendingSignIn";

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, uniffi::Enum)]
#[serde(rename_all = "camelCase")]
pub enum PendingSignInKind {
    Github,
    /// GitHub added to the account that is signed in.
    GithubLink,
    /// The link sent by e-mail.
    Email,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PendingSignIn {
    pub kind: PendingSignInKind,
    pub created_at_ms: i64,
    /// 64 hexadecimal digits. Goes to the service as `app_state`, comes back as `state`.
    pub nonce: String,
}

impl PendingSignIn {
    /// 30 minutes for a mail, 10 for the few clicks of GitHub. A date in the future (the clock
    /// was moved back) is not trusted.
    fn is_expired(&self, now_ms: i64) -> bool {
        let minutes = match self.kind {
            PendingSignInKind::Email => 30,
            _ => 10,
        };
        now_ms < self.created_at_ms - 60_000 || now_ms >= self.created_at_ms + minutes * 60_000
    }
}

/// Records a sign-in before the browser or the mail opens: it must survive the end of the app.
#[uniffi::export]
pub fn begin_pending_sign_in(
    state: &DeviceState,
    kind: PendingSignInKind,
    now_ms: i64,
) -> Result<PendingSignIn, StateError> {
    let nonce = rand::random::<[u8; 32]>()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect::<String>();
    let json = json!({ "kind": kind, "created_at_ms": now_ms, "nonce": nonce });
    state.set_pref(KEY, json)?;
    Ok(PendingSignIn {
        kind,
        created_at_ms: now_ms,
        nonce,
    })
}

/// The sign-in under way; one that is too old is forgotten.
#[uniffi::export]
pub fn current_pending_sign_in(state: &DeviceState, now_ms: i64) -> Option<PendingSignIn> {
    #[derive(Deserialize)]
    struct Saved {
        kind: PendingSignInKind,
        created_at_ms: i64,
        nonce: String,
    }
    let saved: Saved = serde_json::from_value(state.pref(KEY)?).ok()?;
    let pending = PendingSignIn {
        kind: saved.kind,
        created_at_ms: saved.created_at_ms,
        nonce: saved.nonce,
    };
    if pending.is_expired(now_ms) {
        // It would be refused anyway: a disk that does not write changes nothing.
        let _ = state.remove_pref(KEY);
        return None;
    }
    Some(pending)
}

/// Before acting on a link, and at the end of a sign-in.
#[uniffi::export]
pub fn clear_pending_sign_in(state: &DeviceState) -> Result<(), StateError> {
    state.remove_pref(KEY)
}

/// The page that starts a GitHub sign-in, for the browser.
#[uniffi::export]
pub fn github_sign_in_url(service_url: String, pending: PendingSignIn) -> String {
    format!(
        "{}/v1/auth/github/start?app_state={}",
        service_url.trim_end_matches('/'),
        pending.nonce
    )
}

/// What a link opened by the system does. Each one but the first two forgets the pending sign-in
/// first.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum AuthLinkAction {
    /// Not a `fondation://auth/` link: another rule may take it.
    NotAuth,
    /// A link this app did not ask for: nothing happens, and nothing is shown.
    Ignore,
    /// Sign in with the token of the mail.
    VerifyEmail {
        token: String,
    },
    ExchangeGithub {
        code: String,
    },
    /// GitHub was added: load the profile again.
    Linked,
    /// Shown to the user.
    GithubError {
        message: String,
    },
}

/// `pending`: `current_pending_sign_in`. Never put the link in a log.
#[uniffi::export]
pub fn auth_link_action(
    url: String,
    pending: Option<PendingSignIn>,
    signed_in: bool,
    now_ms: i64,
) -> AuthLinkAction {
    use AuthLinkAction::*;
    let Some((path, query)) = auth_link(&url) else {
        return NotAuth;
    };
    let value = |name: &str| {
        let mut items = query.split('&').filter(|i| !i.is_empty());
        items.find_map(|item| {
            let (key, value) = item.split_once('=').unwrap_or((item, ""));
            (decode_or_raw(key) == name).then(|| decode_or_raw(value))
        })
    };
    let live = pending.filter(|p| !p.is_expired(now_ms));
    let kind = live.as_ref().map(|p| p.kind);
    match path {
        "/email" => match value("token") {
            Some(token)
                if !token.is_empty() && !signed_in && kind == Some(PendingSignInKind::Email) =>
            {
                VerifyEmail { token }
            }
            _ => Ignore,
        },
        "/github" => {
            if let Some(code) = value("code") {
                // The nonce must come back: a link with the code of someone else would sign this
                // app into their account.
                let ours = kind == Some(PendingSignInKind::Github)
                    && value("state") == live.map(|p| p.nonce);
                return if ours && !signed_in && !code.is_empty() {
                    ExchangeGithub { code }
                } else {
                    Ignore
                };
            }
            if value("linked").is_some() {
                return if signed_in && kind == Some(PendingSignInKind::GithubLink) {
                    Linked
                } else {
                    Ignore
                };
            }
            match (value("error"), kind) {
                (Some(error), Some(PendingSignInKind::Github | PendingSignInKind::GithubLink)) => {
                    GithubError {
                        message: if error == "already_linked" {
                            "This GitHub account belongs to another Fondation account."
                        } else {
                            "GitHub sign-in did not finish."
                        }
                        .into(),
                    }
                }
                _ => Ignore,
            }
        }
        _ => Ignore,
    }
}

/// Path and query of a `fondation://auth/...` link.
fn auth_link(url: &str) -> Option<(&str, &str)> {
    let (scheme, rest) = url.split_once("://")?;
    let rest = rest.split('#').next().unwrap_or(rest);
    let (place, query) = rest.split_once('?').unwrap_or((rest, ""));
    let at = place.find('/').unwrap_or(place.len());
    let (host, path) = place.split_at(at);
    (scheme.eq_ignore_ascii_case("fondation") && host.eq_ignore_ascii_case("auth"))
        .then_some((path, query))
}

/// The errors of a passkey, which the system's own window does not say.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum PasskeyFailure {
    /// The service gave options that miss something.
    NotAvailable,
    SignInNotFinished,
    NotSaved,
}

#[uniffi::export]
pub fn passkey_failure_text(failure: PasskeyFailure) -> String {
    match failure {
        PasskeyFailure::NotAvailable => "Passkeys are not available yet.",
        PasskeyFailure::SignInNotFinished => "The passkey sign-in did not finish.",
        PasskeyFailure::NotSaved => "The passkey was not saved.",
    }
    .into()
}

#[cfg(test)]
mod tests {
    use super::*;
    use PendingSignInKind::*;

    const T0: i64 = 1_000_000_000;
    const MINUTE: i64 = 60_000;
    const EMAIL: &str = "fondation://auth/email?token=tok_1";
    const GITHUB: &str = "fondation://auth/github?code=code_1&state=n";

    fn pending(kind: PendingSignInKind, at: i64) -> Option<PendingSignIn> {
        Some(PendingSignIn {
            kind,
            created_at_ms: at,
            nonce: "n".into(),
        })
    }
    fn action(url: &str, p: Option<PendingSignIn>, signed_in: bool) -> AuthLinkAction {
        auth_link_action(url.into(), p, signed_in, T0)
    }
    fn verify() -> AuthLinkAction {
        AuthLinkAction::VerifyEmail {
            token: "tok_1".into(),
        }
    }

    #[test]
    fn no_pending_sign_in_ignores_the_link() {
        assert_eq!(action(EMAIL, None, false), AuthLinkAction::Ignore);
        assert_eq!(action(GITHUB, None, false), AuthLinkAction::Ignore);
    }

    #[test]
    fn matching_pending_sign_in_proceeds() {
        assert_eq!(action(EMAIL, pending(Email, T0), false), verify());
        let code = "code_1".to_string();
        assert_eq!(
            action(GITHUB, pending(Github, T0), false),
            AuthLinkAction::ExchangeGithub { code }
        );
        // As the system may write it.
        assert_eq!(
            action(
                "FONDATION://Auth/email?a&token=tok%5F1#x",
                pending(Email, T0),
                false
            ),
            verify()
        );
    }

    #[test]
    fn github_code_needs_this_attempts_nonce() {
        for url in [
            "fondation://auth/github?code=code_1",
            "fondation://auth/github?code=code_1&state=other",
            "fondation://auth/github?code=code_1&state=",
        ] {
            assert_eq!(
                action(url, pending(Github, T0), false),
                AuthLinkAction::Ignore
            );
        }
    }

    #[test]
    fn other_kind_is_ignored() {
        for (url, kind) in [(EMAIL, Github), (GITHUB, Email), (GITHUB, GithubLink)] {
            assert_eq!(
                action(url, pending(kind, T0), false),
                AuthLinkAction::Ignore
            );
        }
    }

    #[test]
    fn active_session_is_never_replaced() {
        for (url, kind) in [(EMAIL, Email), (GITHUB, Github)] {
            assert_eq!(action(url, pending(kind, T0), true), AuthLinkAction::Ignore);
        }
    }

    #[test]
    fn expiry() {
        let at = |url: &str, kind, minutes| {
            auth_link_action(url.into(), pending(kind, T0), false, T0 + minutes * MINUTE)
        };
        assert_eq!(at(EMAIL, Email, 29), verify());
        assert_eq!(at(EMAIL, Email, 31), AuthLinkAction::Ignore);
        assert_eq!(at(GITHUB, Github, 11), AuthLinkAction::Ignore);
        assert!(pending(Github, T0 + 60 * MINUTE).unwrap().is_expired(T0));
    }

    #[test]
    fn link_result_needs_a_pending_link() {
        let linked = "fondation://auth/github?linked=1";
        assert_eq!(
            action(linked, pending(GithubLink, T0), true),
            AuthLinkAction::Linked
        );
        assert_eq!(action(linked, None, true), AuthLinkAction::Ignore);
        let error = "fondation://auth/github?error=expired";
        let message = "GitHub sign-in did not finish.".to_string();
        assert_eq!(
            action(error, pending(Github, T0), false),
            AuthLinkAction::GithubError { message }
        );
        assert_eq!(action(error, None, false), AuthLinkAction::Ignore);
        let taken = "fondation://auth/github?error=already_linked";
        let message = "This GitHub account belongs to another Fondation account.".to_string();
        assert_eq!(
            action(taken, pending(GithubLink, T0), true),
            AuthLinkAction::GithubError { message }
        );
    }

    #[test]
    fn other_urls_are_not_auth() {
        for url in [
            "fondation://thread/thr_1",
            "https://example.com/auth/email?token=x",
            "fondation:auth",
        ] {
            assert_eq!(action(url, None, false), AuthLinkAction::NotAuth);
        }
    }

    #[test]
    fn persists_across_launches_and_clears() {
        let state = DeviceState::in_memory();
        assert_eq!(current_pending_sign_in(&state, T0), None);
        let p = begin_pending_sign_in(&state, Email, T0).unwrap();
        assert_eq!(current_pending_sign_in(&state, T0), Some(p.clone()));
        clear_pending_sign_in(&state).unwrap();
        assert_eq!(current_pending_sign_in(&state, T0), None);
        // One that is too old is dropped when it is read.
        begin_pending_sign_in(&state, Github, T0 - 60 * MINUTE).unwrap();
        assert_eq!(current_pending_sign_in(&state, T0), None);
        assert_eq!(state.pref(KEY), None);
        let url = github_sign_in_url("https://account/".into(), p.clone());
        assert_eq!(
            url,
            format!("https://account/v1/auth/github/start?app_state={}", p.nonce)
        );
    }

    #[test]
    fn nonce_is_random() {
        let state = DeviceState::in_memory();
        let nonce = || begin_pending_sign_in(&state, Email, T0).unwrap().nonce;
        let (a, b) = (nonce(), nonce());
        assert_eq!(a.len(), 64);
        assert_ne!(a, b);
    }
}
