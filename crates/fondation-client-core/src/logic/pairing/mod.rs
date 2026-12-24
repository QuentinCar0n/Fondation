//! PAIRING: links, what a paired connection may do, the devices paired with a machine
//! (`PairedClientAuth.swift`, `FondationAPI+ClientPairing.swift`). The exchange itself is in
//! `crate::pairing`.

use crate::logic::machine_words::words;
use serde::Deserialize;

use super::error::LogicError;
use super::percent::decode_or_raw;
use super::plan::{CallPlan, read, segment};
use super::swift;
use crate::request::RequestMethod;

/// A complete `fondation://pair?env=&endpoint=&pk=#secret=` link. The secret stays in the link,
/// which goes as it is to `FondationClient::pair`; never show or log it.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PairingLinkInfo {
    pub environment_id: String,
    pub endpoint: String,
    pub public_key: Option<String>,
}

/// None for anything incomplete: a truncated copy, no secret, an address that is not http or
/// https. Say `pairing_link_incomplete` then.
#[uniffi::export]
pub fn parse_pairing_link(text: String) -> Option<PairingLinkInfo> {
    let link = swift::trim(&text).strip_prefix("fondation://pair?")?;
    let (query, secret) = link.split_once('#')?;
    let secret = secret.strip_prefix("secret=").unwrap_or(secret);
    // Swift keeps the last one of two values with a name.
    let value = |name: &str| {
        let items = query.split('&').rev().filter_map(|i| i.split_once('='));
        let mut found = items.filter(|(k, v)| *k == name && !v.is_empty());
        found.next().map(|(_, v)| decode_or_raw(v))
    };
    let environment_id = value("env")?;
    let endpoint = value("endpoint")?;
    let (scheme, rest) = endpoint.split_once("://")?;
    let place = rest.split(['/', '?', '#']).next().unwrap_or("");
    let host = place.rsplit('@').next().unwrap_or("");
    let host = host
        .strip_prefix('[')
        .unwrap_or(host.split(':').next().unwrap_or(""));
    let web = scheme.eq_ignore_ascii_case("http") || scheme.eq_ignore_ascii_case("https");
    let plain = !endpoint.contains(|c: char| c.is_whitespace() || c.is_control());
    (web && plain && !host.is_empty() && !secret.is_empty()).then(|| PairingLinkInfo {
        public_key: value("pk"),
        environment_id,
        endpoint,
    })
}

/// The texts around a pairing.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PairingTexts {
    /// The link is not whole.
    pub link_incomplete: String,
    /// The machine did not say yes or no.
    pub no_answer: String,
    pub canceled: String,
    /// The machine refused the link and gave no reason (401, 403).
    pub link_refused: String,
    /// An answer 200 this app cannot read.
    pub unreadable: String,
    /// A 401 on a paired device.
    pub device_removed: String,
    /// How often to ask while the user approves the device on the machine.
    pub approval_poll_ms: u32,
}

#[uniffi::export]
pub fn pairing_texts() -> PairingTexts {
    PairingTexts {
        link_incomplete: words(
            "This pairing link is incomplete. Copy the whole link from the Mac, or scan its QR code.",
        ),
        no_answer: words("The Mac did not answer the approval request. Try again."),
        canceled: "Pairing was cancelled.".into(),
        link_refused: words(
            "This pairing link is invalid, expired or already used. Create a new link on the Mac.",
        ),
        unreadable: words("The Mac sent an answer this app does not understand."),
        device_removed: words("This device was removed from the Mac. Pair it again."),
        approval_poll_ms: 2_000,
    }
}

/// What the connection may do.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ConnectionRights {
    /// None: not known (an older machine, or not asked yet). Every action stays available and the
    /// machine refuses what it does not allow.
    pub scopes: Option<Vec<String>>,
    /// Send messages, answer approvals, change threads.
    pub can_operate_threads: bool,
}

/// Asked after each connection.
#[uniffi::export]
pub fn connection_scopes_plan() -> CallPlan {
    CallPlan::get("/api/connection/scopes")
}

/// `status` and `body`: the answer of `connection_scopes_plan`, while the same machine is
/// attached; none before. `paired`: what the machine granted when this device was paired, if the
/// app kept it.
#[uniffi::export]
pub fn connection_rights(
    status: Option<u16>,
    body: String,
    paired: Option<Vec<String>>,
) -> ConnectionRights {
    #[derive(Deserialize)]
    struct Answer {
        scopes: Vec<String>,
    }
    let asked = (status == Some(200)).then(|| read::<Answer>(&body).ok());
    let scopes = asked.flatten().map(|a| a.scopes).or(paired);
    ConnectionRights {
        can_operate_threads: scopes
            .as_ref()
            .is_none_or(|s| s.iter().any(|s| s == "orchestration:operate")),
        scopes,
    }
}

/// Whether one more right is granted; yes when the rights are not known.
#[uniffi::export]
pub fn connection_allows(rights: ConnectionRights, scope: String) -> bool {
    rights.scopes.is_none_or(|s| s.contains(&scope))
}

/// A device paired with the machine through a link.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct PairedClient {
    pub id: String,
    pub label: String,
    pub scopes: Vec<String>,
    pub created_at_ms: i64,
    pub last_used_ms: Option<i64>,
    /// "Full access", "Read only" or "3 permissions". Computed by the core.
    #[serde(skip)]
    pub access: String,
}

fn access(scopes: &[String]) -> String {
    let has = |s: &str| scopes.iter().any(|x| x == s);
    if !has("orchestration:operate") {
        "Read only".into()
    } else if has("settings:write") && has("access:write") {
        "Full access".into()
    } else {
        format!("{} permissions", scopes.len())
    }
}

#[uniffi::export]
pub fn paired_clients_plan() -> CallPlan {
    CallPlan::get("/api/pair/clients")
}

/// The answer 200 of `paired_clients_plan`. Another status: an older machine, or a connection
/// that may not manage pairing.
#[uniffi::export]
pub fn paired_clients(json: String) -> Result<Vec<PairedClient>, LogicError> {
    #[derive(Deserialize)]
    struct Answer {
        clients: Vec<PairedClient>,
    }
    let mut list = read::<Answer>(&json)?.clients;
    for c in &mut list {
        c.access = access(&c.scopes);
    }
    Ok(list)
}

/// Its next request is refused, and it must pair again. Done on 200 only.
#[uniffi::export]
pub fn revoke_paired_client_plan(id: String) -> CallPlan {
    CallPlan::new(
        RequestMethod::Delete,
        format!("/api/pair/clients/{}", segment(&id)),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    const LINK: &str =
        "fondation://pair?env=env_01&endpoint=http://127.0.0.1:47930&pk=abc#secret=tkt_0123";

    #[test]
    fn links_are_parsed_strictly() {
        let l = parse_pairing_link(format!("  {LINK}\n")).unwrap();
        assert_eq!(l.environment_id, "env_01");
        assert_eq!(l.endpoint, "http://127.0.0.1:47930");
        assert_eq!(l.public_key.as_deref(), Some("abc"));
        for bad in [
            "fondation://pair?env=env_01",
            "fondation://pair?env=env_01&endpoint=http://127.0.0.1:47930&pk=abc",
            "fondation://pair?env=env_01&endpoint=http://127.0.0.1:47930#secret=",
            "fondation://pair?env=env_01&endpoint=file:///etc#secret=tkt_1",
            "fondation://pair?env=env_01&endpoint=http://:80#secret=tkt_1",
            "fondation://pair?env=&endpoint=http://a#secret=tkt_1",
            "https://example.com/pair?env=x#secret=y",
        ] {
            assert_eq!(parse_pairing_link(bad.into()), None, "{bad}");
        }
        let encoded = "fondation://pair?env=e&endpoint=HTTPS%3A%2F%2Fmac.ts.net%3A443%2F#tkt";
        let l = parse_pairing_link(encoded.into()).unwrap();
        assert_eq!(
            (l.endpoint.as_str(), l.public_key),
            ("HTTPS://mac.ts.net:443/", None)
        );
        let v6 = "fondation://pair?env=e&endpoint=http://[::1]:80#secret=t";
        assert!(parse_pairing_link(v6.into()).is_some());
    }

    #[test]
    fn unknown_rights_keep_every_action() {
        let list = |s: &[&str]| s.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        let unknown = connection_rights(None, String::new(), None);
        assert!(unknown.can_operate_threads);
        assert!(connection_allows(unknown, "access:write".into()));
        // What the machine says now wins over what it granted at the pairing.
        let read_only = r#"{"scopes":["orchestration:read"]}"#;
        let paired = || Some(list(&["orchestration:operate"]));
        let r = connection_rights(Some(200), read_only.into(), paired());
        assert!(!r.can_operate_threads && !connection_allows(r, "access:write".into()));
        for status in [Some(404), None] {
            assert!(connection_rights(status, read_only.into(), paired()).can_operate_threads);
        }
    }

    #[test]
    fn paired_client_summary() {
        let of = |s: &[&str]| access(&s.iter().map(|s| s.to_string()).collect::<Vec<_>>());
        assert_eq!(
            of(&["orchestration:operate", "settings:write", "access:write"]),
            "Full access"
        );
        assert_eq!(of(&["orchestration:read"]), "Read only");
        assert_eq!(of(&["orchestration:operate", "a", "b"]), "3 permissions");
        let json = r#"{"clients":[{"id":"c","label":"iPhone","scopes":[],"created_at_ms":1}]}"#;
        let list = paired_clients(json.into()).unwrap();
        assert_eq!(
            (list[0].access.as_str(), list[0].last_used_ms),
            ("Read only", None)
        );
        assert_eq!(
            revoke_paired_client_plan("c/1".into()).path,
            "/api/pair/clients/c%2F1"
        );
    }
}
