//! The agent tool `fondation_environment_link`: an agent links another machine the way the Mac does.
//!
//! There is no tokenless link. The agent gives the other machine's pairing link
//! (`fondation://pair?env=...&endpoint=...&pk=...#secret=...`); this daemon redeems its secret at
//! that machine's `/api/pair/exchange` (`peer_tokens::exchange`, as `POST /api/peers` does for
//! the Mac's `upsertPeer`). When that machine asks its user to approve, the tool answers at once
//! with `status: "pending"`, the `request_id` and the code the other machine shows, and
//! nothing is saved yet. The agent calls the tool again with `request_id`: it asks again every
//! second until the user approves (the link and its token are saved through
//! `peer_tokens::upsert`), declines or lets the request expire (an error), or `wait_seconds`
//! pass (still pending).

use std::collections::HashMap;
use std::sync::OnceLock;
use std::time::{Duration, Instant};

use fondation_auth::PairingPayload;
use fondation_protocol::PeerLink;
use parking_lot::Mutex;
use serde_json::{Value, json};

use crate::peer_tokens::{Exchange, exchange, upsert};
use crate::{FondationRuntime, now_ms};

/// How long a call with `request_id` waits by default, and at most.
const DEFAULT_WAIT: Duration = Duration::from_secs(120);
const MAX_WAIT: Duration = Duration::from_secs(300);
const POLL: Duration = Duration::from_secs(1);
/// A pending link the agent never came back for is forgotten after this.
const PENDING_TTL_MS: i64 = 15 * 60 * 1000;

struct Pending {
    peer: PeerLink,
    secret: String,
    filed_ms: i64,
}

/// Links waiting for approval on the other machine, by the request id that machine gave.
fn pending() -> &'static Mutex<HashMap<String, Pending>> {
    static P: OnceLock<Mutex<HashMap<String, Pending>>> = OnceLock::new();
    P.get_or_init(Mutex::default)
}

fn arg<'a>(args: &'a Value, keys: &[&str]) -> Option<&'a str> {
    keys.iter()
        .find_map(|k| args.get(*k).and_then(Value::as_str))
        .map(str::trim)
        .filter(|s| !s.is_empty())
}

/// The link to create from the tool's arguments, and the pairing secret to redeem.
fn link_from_args(args: &Value) -> Result<(PeerLink, String), String> {
    let uri = arg(args, &["pairing_link", "pairing_uri", "uri", "link"]).ok_or_else(|| {
        "Give the other machine's pairing link (fondation://pair?...#secret=...) as \
         pairing_link. Ask the user to create one on that machine."
            .to_string()
    })?;
    let payload = PairingPayload::parse_uri(uri).map_err(|_| {
        "This is not a pairing link. It looks like fondation://pair?env=...&endpoint=...#secret=..."
            .to_string()
    })?;
    let endpoint = arg(args, &["endpoint"])
        .unwrap_or(&payload.endpoint)
        .trim_end_matches('/')
        .to_string();
    if crate::peer_link_map::peer_api_url(&endpoint).is_none() {
        return Err(format!(
            "{endpoint} is not an http(s) address. Pass the address this machine reaches the \
             other one at as endpoint."
        ));
    }
    let access = match arg(args, &["access"]) {
        Some(a) if crate::peer_link_map::ACCESS.contains(&a) => Some(a.to_string()),
        Some(a) => {
            return Err(format!(
                "Unknown access {a}. Use one of: {}.",
                crate::peer_link_map::ACCESS.join(", ")
            ));
        }
        None => None,
    };
    let name = arg(args, &["name", "hint"])
        .map(String::from)
        .or_else(|| {
            reqwest::Url::parse(&endpoint)
                .ok()
                .and_then(|u| u.host_str().map(String::from))
        })
        .unwrap_or_else(|| {
            // Another machine, of any kind.
            if cfg!(windows) {
                "Remote computer".into()
            } else {
                "Remote Mac".into()
            }
        });
    let peer = PeerLink {
        environment_id: payload.environment_id,
        name,
        endpoint,
        host_pubkey_b64: payload.host_pubkey_b64,
        status: "paired".into(),
        linked_at_ms: now_ms(),
        access,
    };
    Ok((peer, payload.secret))
}

fn waiting(peer: &PeerLink, request_id: &str, code: &str, again: bool) -> Value {
    let lead = if again {
        format!("Still waiting for approval on {}", peer.name)
    } else {
        format!("Waiting for approval on {}", peer.name)
    };
    json!({
        "status": "pending",
        "environment_id": peer.environment_id,
        "name": peer.name,
        "request_id": request_id,
        "verification_code": code,
        "message": format!(
            "{lead}, code {code}. Ask the user to approve this link on {} after checking that it \
             shows code {code}, then call fondation_environment_link again with this request_id to wait \
             for the answer.",
            peer.name
        ),
    })
}

/// Saves the link with the token the other machine gave, through the code `POST /api/peers` uses.
async fn save(rt: &FondationRuntime, peer: &PeerLink, token: String) -> Result<Value, String> {
    let (status, out) = upsert(rt, peer, Some(token), None, None).await;
    if !status.is_success() || out["credential"] != "saved" {
        tracing::warn!(status = status.as_u16(), "agent_peer_link_not_saved");
        return Err(format!(
            "{} approved the link, but this machine could not save it: {}",
            peer.name,
            out["detail"].as_str().unwrap_or("unknown error")
        ));
    }
    tracing::info!("agent_peer_linked");
    Ok(json!({
        "status": "linked",
        "environment_id": peer.environment_id,
        "name": peer.name,
        "endpoint": peer.endpoint,
        "access": peer.access,
        "message": format!("Linked to {}.", peer.name),
    }))
}

/// `fondation_environment_link`.
pub(crate) async fn call(rt: &FondationRuntime, args: &Value) -> Result<Value, String> {
    if let Some(id) = arg(args, &["request_id"]) {
        let wait = args
            .get("wait_seconds")
            .and_then(Value::as_u64)
            .map(Duration::from_secs)
            .unwrap_or(DEFAULT_WAIT)
            .min(MAX_WAIT);
        return wait_for(rt, id, wait).await;
    }
    let (peer, secret) = link_from_args(args)?;
    match exchange(&peer.endpoint, &secret, None).await {
        Exchange::Token(t) => save(rt, &peer, t).await,
        Exchange::Pending(v) => {
            let id = v["request_id"].as_str().unwrap_or_default().to_string();
            let code = v["verification_code"].as_str().unwrap_or_default();
            if id.is_empty() {
                return Err(format!("{} answered without a request id.", peer.name));
            }
            tracing::info!(request_id = %id, "agent_peer_link_waits_for_approval");
            let out = waiting(&peer, &id, code, false);
            let now = now_ms();
            let mut map = pending().lock();
            map.retain(|_, p| now - p.filed_ms < PENDING_TTL_MS);
            map.insert(
                id,
                Pending {
                    peer,
                    secret,
                    filed_ms: now,
                },
            );
            Ok(out)
        }
        Exchange::Refused(why) => Err(format!("{} refused the link: {why}", peer.name)),
    }
}

/// Asks the other machine again until its user answers or `wait` passes.
async fn wait_for(rt: &FondationRuntime, id: &str, wait: Duration) -> Result<Value, String> {
    let Some((peer, secret)) = pending()
        .lock()
        .get(id)
        .map(|p| (p.peer.clone(), p.secret.clone()))
    else {
        return Err(format!(
            "No link is waiting for approval with request_id {id}. Start again with the \
             pairing link."
        ));
    };
    let deadline = Instant::now() + wait;
    loop {
        match exchange(&peer.endpoint, &secret, Some(id)).await {
            Exchange::Token(t) => {
                pending().lock().remove(id);
                return save(rt, &peer, t).await;
            }
            Exchange::Refused(why) => {
                pending().lock().remove(id);
                tracing::warn!("agent_peer_link_refused");
                return Err(format!("{} did not approve the link: {why}", peer.name));
            }
            Exchange::Pending(v) => {
                if Instant::now() + POLL > deadline {
                    let code = v["verification_code"].as_str().unwrap_or_default();
                    return Ok(waiting(&peer, id, code, true));
                }
                tokio::time::sleep(POLL).await;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const LINK: &str =
        "fondation://pair?env=env_b&endpoint=http://10.0.0.2:7433&pk=pk_b#secret=tkt_1";

    #[test]
    fn a_link_needs_a_pairing_link() {
        let e = link_from_args(&json!({ "endpoint": "http://10.0.0.2:7433" })).unwrap_err();
        assert!(e.contains("pairing_link"), "{e}");
        assert!(link_from_args(&json!({ "pairing_link": "http://x" })).is_err());
    }

    #[test]
    fn the_pairing_link_gives_the_machine_and_its_secret() {
        let (peer, secret) =
            link_from_args(&json!({ "pairing_link": LINK, "access": "read-only" })).unwrap();
        assert_eq!(secret, "tkt_1");
        assert_eq!(peer.environment_id, "env_b");
        assert_eq!(peer.endpoint, "http://10.0.0.2:7433");
        assert_eq!(peer.host_pubkey_b64, "pk_b");
        assert_eq!(peer.name, "10.0.0.2");
        assert_eq!(peer.access.as_deref(), Some("read-only"));
        let (peer, _) = link_from_args(&json!({
            "pairing_link": LINK, "name": "Studio", "endpoint": "https://studio.ts.net/",
        }))
        .unwrap();
        assert_eq!(peer.name, "Studio");
        assert_eq!(peer.endpoint, "https://studio.ts.net");
        assert!(link_from_args(&json!({ "pairing_link": LINK, "access": "root" })).is_err());
        let quic = "fondation://pair?env=e&endpoint=quic://h:1&pk=p#secret=s";
        assert!(link_from_args(&json!({ "pairing_link": quic })).is_err());
    }
}
