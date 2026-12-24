//! Apple Mail (`AppleMailConnector.swift`). The machine reads Mail and sends after an approval in
//! the chat. Its own app sets the connector up; the others show it.

use crate::logic::machine_words::words;
use std::collections::HashSet;
use std::sync::Arc;

use serde_json::json;

use super::settings::ConnectorStatus;
use crate::client::FondationClient;
use crate::logic::calls::{Answer, DaemonCalls};
use crate::logic::drivers::job;
use crate::logic::fields::Fields;
use crate::logic::swift;

pub(crate) const TOOLS: [&str; 4] = ["mail_accounts", "mail_search", "mail_read", "mail_send"];
pub(crate) const AGENT_READS: [&str; 4] = [
    "Accounts, mailboxes and unread counts",
    "Sender, recipients, date, subject and text of the messages agents search or open",
    "Attachment names, not their content",
    "Sending always asks you on an approval card in the chat (Allow or Not now)",
];

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MailAccount {
    pub id: String,
    /// "Gmail · me@example.com", or the one that is known.
    pub label: String,
    pub allowed: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MailConnector {
    pub enabled: bool,
    /// `ok`, `full_disk_access`, `no_mail` or `helper_unavailable`.
    pub status: String,
    pub all_accounts: bool,
    pub allowed_accounts: Vec<String>,
    pub accounts: Vec<MailAccount>,
    /// "All accounts (2 accounts)", "1 account of 2".
    pub accounts_summary: String,
    pub permission_line: String,
}

fn parse(body: &str) -> Option<MailConnector> {
    let o = swift::json_object(body)?;
    let f = Fields(&o);
    let all_accounts = f.flag("all_accounts")?;
    let status = f.text("status")?;
    let accounts = f.list("accounts", |f| {
        let name = f.text("name")?;
        let address = f.text("address").filter(|a| !a.is_empty() && *a != name);
        Some(MailAccount {
            id: f.text("id")?,
            label: address.map_or(name.clone(), |a| format!("{name} · {a}")),
            allowed: f.flag("allowed")?,
        })
    })?;
    let summary = match accounts.len() {
        0 if status == "ok" => "No account in Mail".into(),
        0 => "Accounts show once Mail is readable".into(),
        total => {
            let shared = accounts.iter().filter(|a| all_accounts || a.allowed);
            let what = match shared.count() {
                1 => "1 account".to_string(),
                n => format!("{n} accounts"),
            };
            if all_accounts {
                format!("All accounts ({what})")
            } else {
                format!("{what} of {total}")
            }
        }
    };
    Some(MailConnector {
        enabled: f.flag("enabled")?,
        permission_line: words(match status.as_str() {
            "ok" => "Full Disk Access is on for Fondation Computer Helper.",
            "full_disk_access" => "Fondation Computer Helper needs Full Disk Access to read Mail.",
            "no_mail" => "Apple Mail has no account on this Mac.",
            _ => "Fondation Computer Helper is not responding.",
        }),
        status,
        all_accounts,
        allowed_accounts: f.texts("allowed_accounts")?,
        accounts,
        accounts_summary: summary,
    })
}

/// The row in the settings. `on_machine`: this app is on the machine that has the mail; elsewhere
/// there is nothing to tap.
#[uniffi::export]
pub fn mail_connector_status(mail: Option<MailConnector>, on_machine: bool) -> ConnectorStatus {
    let unavailable = |reason: &str| ConnectorStatus::Unavailable {
        reason: reason.into(),
    };
    match mail.filter(|m| m.enabled).map(|m| m.status).as_deref() {
        None if on_machine => ConnectorStatus::Connect,
        None => ConnectorStatus::Off,
        Some("ok") => ConnectorStatus::Connected,
        Some("full_disk_access") if on_machine => ConnectorStatus::SetUp,
        Some("full_disk_access") => ConnectorStatus::NotAllowed,
        Some("no_mail") => unavailable(&words("Apple Mail is not set up on the Mac.")),
        Some(_) => unavailable(&words(
            "Fondation Computer Helper is not responding on the Mac.",
        )),
    }
}

/// A change of the connector, on the machine that has the mail.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum MailConnectorChange {
    SetEnabled {
        on: bool,
    },
    /// Every account, those to come too.
    AllAccounts,
    /// One account, from what `mail` shows now.
    SetAccount {
        mail: MailConnector,
        account_id: String,
        on: bool,
    },
}

fn body(change: MailConnectorChange) -> String {
    match change {
        MailConnectorChange::SetEnabled { on } => json!({"enabled": on}),
        MailConnectorChange::AllAccounts => json!({"all_accounts": true}),
        MailConnectorChange::SetAccount {
            mail,
            account_id,
            on,
        } => {
            let every: Vec<String> = mail.accounts.into_iter().map(|a| a.id).collect();
            let mut ids = if mail.all_accounts {
                every.clone()
            } else {
                mail.allowed_accounts
            };
            ids.retain(|id| on || *id != account_id);
            if on && !ids.contains(&account_id) {
                ids.push(account_id);
            }
            let same = ids.iter().collect::<HashSet<_>>() == every.iter().collect();
            if same {
                json!({"all_accounts": true})
            } else {
                json!({"accounts": ids})
            }
        }
    }
    .to_string()
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MailConnectorAnswer {
    pub mail: Option<MailConnector>,
    /// Keep what is shown, and say this.
    pub error: Option<String>,
}

fn read(answer: &Answer) -> MailConnectorAnswer {
    let mail = (answer.status == 200)
        .then(|| parse(&answer.body))
        .flatten();
    let error = match &mail {
        Some(_) => None,
        None if answer.status == 404 => Some(words(
            "This Mac's Fondation is too old for Apple Mail. Update it.",
        )),
        None => Some(words("The Mac did not answer.")),
    };
    MailConnectorAnswer { mail, error }
}

#[uniffi::export]
impl FondationClient {
    pub async fn mail_connector(self: Arc<Self>) -> MailConnectorAnswer {
        send(&self, "GET", None).await
    }

    pub async fn change_mail_connector(
        self: Arc<Self>,
        change: MailConnectorChange,
    ) -> MailConnectorAnswer {
        send(&self, "PUT", Some(body(change))).await
    }
}

async fn send(
    client: &Arc<FondationClient>,
    method: &'static str,
    body: Option<String>,
) -> MailConnectorAnswer {
    let path = "/api/device-connectors/apple-mail".to_string();
    let answer = job(client, |c| async move {
        c.call(method, path, body, 15_000).await
    });
    read(&answer.await.unwrap_or_default())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mail(enabled: bool, status: &str, ids: &[&str]) -> MailConnector {
        let accounts: Vec<_> = ids
            .iter()
            .map(|id| json!({"id": id, "name": id.to_uppercase(), "allowed": true}))
            .collect();
        parse(
            &json!({"enabled": enabled, "status": status, "all_accounts": true,
                "allowed_accounts": [], "accounts": accounts})
            .to_string(),
        )
        .unwrap()
    }

    #[test]
    fn decodes_the_daemons_overview() {
        let s = parse(
            r#"{"enabled":true,"status":"ok","all_accounts":false,"allowed_accounts":["ACC2"],
             "accounts":[{"id":"ACC1","name":"Gmail","address":"me@example.com","allowed":false},
                         {"id":"ACC2","name":"Work","address":null,"allowed":true}]}"#,
        )
        .unwrap();
        assert_eq!(s.accounts[0].label, "Gmail · me@example.com");
        assert_eq!(s.accounts[1].label, "Work");
        assert_eq!(s.accounts_summary, "1 account of 2");
        assert_eq!(
            mail_connector_status(Some(s), true),
            ConnectorStatus::Connected
        );
    }

    #[test]
    fn row_status_on_the_machine_and_elsewhere() {
        let st = |m: MailConnector, here| mail_connector_status(Some(m), here);
        assert_eq!(st(mail(false, "ok", &[]), true), ConnectorStatus::Connect);
        assert_eq!(st(mail(false, "ok", &[]), false), ConnectorStatus::Off);
        assert_eq!(
            st(mail(true, "full_disk_access", &[]), true),
            ConnectorStatus::SetUp
        );
        assert_eq!(
            st(mail(true, "full_disk_access", &[]), false),
            ConnectorStatus::NotAllowed
        );
        assert!(matches!(
            st(mail(true, "helper_unavailable", &[]), true),
            ConnectorStatus::Unavailable { .. }
        ));
        assert_eq!(mail_connector_status(None, false), ConnectorStatus::Off);
    }

    #[test]
    fn all_accounts_summary() {
        assert_eq!(
            mail(true, "ok", &["a", "b"]).accounts_summary,
            "All accounts (2 accounts)"
        );
        assert_eq!(
            mail(true, "full_disk_access", &[]).accounts_summary,
            "Accounts show once Mail is readable"
        );
    }

    /// Written from `toggle` and `apply`.
    #[test]
    fn one_account_starts_from_all_of_them() {
        let set = |mail, id: &str, on| {
            body(MailConnectorChange::SetAccount {
                mail,
                account_id: id.into(),
                on,
            })
        };
        let all = mail(true, "ok", &["a", "b"]);
        assert_eq!(set(all.clone(), "a", false), r#"{"accounts":["b"]}"#);
        let one = MailConnector {
            all_accounts: false,
            allowed_accounts: vec!["b".into()],
            ..all
        };
        assert_eq!(set(one, "a", true), r#"{"all_accounts":true}"#);
        assert!(
            read(&Answer::new(404, ""))
                .error
                .unwrap()
                .contains("too old")
        );
        assert_eq!(
            read(&Answer::none()).error.unwrap(),
            "The Mac did not answer."
        );
    }
}
