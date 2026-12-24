//! The account of an instance (`SettingsProviderAccountRow.swift`, `ProviderAccountEmail`), and the
//! line of an account (`SettingsAccounts.swift`).

use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use serde_json::Value;

use crate::logic::account::ProviderAccount;
use crate::logic::models::ProviderInfo;
use crate::logic::swift;

/// The file where the program of a provider keeps its account, under the home folder.
#[uniffi::export]
pub fn provider_email_file(driver: &str) -> Option<String> {
    match driver {
        "claude" => Some(".claude.json".into()),
        "codex" => Some(".codex/auth.json".into()),
        _ => None,
    }
}

/// The address in that file. Its tokens are not kept, nor given back.
#[uniffi::export]
pub fn provider_email(driver: &str, file: &str) -> Option<String> {
    let v: Value = serde_json::from_str(file).ok()?;
    let email = match driver {
        "claude" => v["oauthAccount"]["emailAddress"].as_str()?.to_string(),
        "codex" => {
            let claims = v["tokens"]["id_token"].as_str()?.split('.').nth(1)?;
            let claims = URL_SAFE_NO_PAD.decode(claims.trim_end_matches('=')).ok()?;
            let claims: Value = serde_json::from_slice(&claims).ok()?;
            claims["email"].as_str()?.to_string()
        }
        _ => return None,
    };
    Some(email).filter(|e| !e.is_empty())
}

/// `j•••••@example.com`: the first letter, and as many dots as letters, three at least.
#[uniffi::export]
pub fn masked_email(email: &str) -> String {
    match email.find('@') {
        None => "•".repeat(8),
        Some(at) => {
            let (local, domain) = email.split_at(at);
            let dots = swift::count(local).saturating_sub(1).max(3);
            format!("{}{}{domain}", swift::prefix(local, 1), "•".repeat(dots))
        }
    }
}

/// `a•••@example.com`, for the account bar: always three dots.
#[uniffi::export]
pub fn short_masked_email(email: &str) -> String {
    match email.find('@') {
        None => masked_email(email),
        Some(at) => format!("{}•••{}", swift::prefix(&email[..at], 1), &email[at..]),
    }
}

/// Somebody is signed in: an address was read, or the provider lists its models and asks nothing.
#[uniffi::export]
pub fn provider_signed_in(provider: ProviderInfo, has_email: bool) -> bool {
    let waits = matches!(
        provider.model_source.as_deref(),
        Some("signin" | "unresponsive")
    );
    has_email
        || provider.available
            && provider.auth_required.is_none()
            && !waits
            && !provider.models.is_empty()
}

/// The second line of an account: "Claude · Signed in · Max · Limited until 3:42 PM".
/// `limited_until`: `limited_until_ms` as the device writes a time.
#[uniffi::export]
pub fn provider_account_line(
    account: ProviderAccount,
    limited_until: Option<String>,
    now_ms: i64,
) -> String {
    let (name, signs_in) = match account.provider.as_str() {
        "codex" => ("Codex", true),
        "claude" => ("Claude", true),
        p => ("Replay", p != "replay"),
    };
    let mut parts = vec![name.to_string()];
    if signs_in {
        let state = if account.signed_in {
            "Signed in"
        } else {
            "Not signed in"
        };
        parts.push(state.into());
    }
    parts.extend(account.plan.filter(|p| !p.is_empty()));
    let limited = account.limited_until_ms.is_some_and(|t| t > now_ms);
    if let (true, Some(time)) = (limited, limited_until) {
        parts.push(format!("Limited until {time}"));
    }
    parts.join(" · ")
}
